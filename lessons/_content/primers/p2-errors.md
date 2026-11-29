---
id: primers/p2
title: Errors in depth
slug: errors
estimated_time: 20 min
concepts:
  - error sets & ||
  - inferred error sets
  - errdefer ordering
  - error return traces
  - -errno → error set
  - diagnostics out-params
used_in_stages:
  - 01-xray/00
  - 01-xray/01
  - 01-xray/02
  - 01-xray/03
  - 01-xray/04
  - 01-xray/05
---

# Errors in depth

You already know the basics: `!T`, `try`, `catch`. This primer covers the parts that matter once you're writing a systems library: how error sets combine and get inferred, exactly when `defer` and `errdefer` run, how error return traces work, how to turn a raw Linux syscall's `-errno` into a Zig error (you'll do this in stage 01), when to use `unreachable` instead, and what to do about the fact that **Zig errors carry no data**.

Examples live in `examples/p2_errors.zig`, `examples/p2_trace.zig` and `examples/p2_exercises.zig`:

```sh
cd lessons/_content/primers/examples
zig test p2_errors.zig
zig run p2_trace.zig     # exits with status 1 on purpose
```

## TL;DR

- An **error set** is a set of names. Every `error.Foo` in the whole program gets one global integer (a `u16` by default), so `error.InvalidPort` in one set equals `error.InvalidPort` in any other. `A || B` is set union, and a subset coerces to a superset for free.
- `!T` without a named set asks the compiler to **infer** the set. That works well for internal functions. For public APIs, mutual recursion and function pointers, spell the set out.
- `defer` and `errdefer` run in **reverse order of declaration** when the scope exits. `errdefer` runs only if the scope exits *by returning an error*. It's how you release partly acquired resources, as in `Ring.init` in stage 02.
- Raw Linux syscalls return a `usize` whose top 4095 values are `-errno`. Decode it with `std.os.linux.errno(rc)`, then `switch` to map each errno you care about onto a named error, and treat the ones that mean "my bug" as `unreachable`.
- Errors carry no payload. When the caller needs details (which line, which item, which errno), pass a **diagnostics out-parameter**, or return a tagged union if failure is a normal result.

## Error sets are just sets

```zig
// examples/p2_errors.zig
const ParseError = error{ InvalidPort, Empty };
const NetError = error{ ConnectionRefused, Timeout };
const ProxyError = ParseError || NetError; // union of the two sets

fn dial(s: []const u8) ProxyError!u16 {
    const port = try parsePort(s); // ParseError coerces into ProxyError
    try connectTo(port); // so does NetError
    return port;
}
```

You'll write this exact shape in stage 00: `ParsePortsError = error{InvalidPort} || std.mem.Allocator.Error`. And again in stage 05, where `fileio.Error = sys.Error || error{ SubmissionQueueFull, ShortRead, WriteZero, DirectIoUnsupported }`.

A few facts that are easy to miss:

- **Names are global.** `error.InvalidPort` has the same integer value everywhere, so `const a: ParseError = error.InvalidPort; const b: ProxyError = error.InvalidPort; a == b` is `true`. Two libraries can't define "different" `error.Timeout`s.
- **`anyerror`** is the set of every error in the program. Anything coerces *to* it. Going the other way (or from any superset to a subset) needs `@errorCast`, which is safety-checked: casting `error.Timeout` into `error{Empty, InvalidPort}` panics with `invalid error code` in Debug.
- **Size.** `@sizeOf(anyerror) == 2`. An error union `error{A}!u32` is 8 bytes on 64-bit: the `u32`, a 2-byte error code, and padding. Errors are cheap to return.

```zig
// examples/p2_errors.zig
const narrow: ParseError = error.Empty;
const wide: anyerror = narrow; // always fine
const back: ParseError = @errorCast(wide); // checked at runtime
```

## Inferred error sets

Write `!T` with nothing before the `!` and the compiler collects every error the function can return:

```zig
// examples/p2_errors.zig
fn parseBoth(a: []const u8, b: []const u8) ![2]u16 {
    return .{ try parsePort(a), try parsePort(b) };
}
// The inferred set is exactly error{ InvalidPort, Empty }.
```

That's great for internal helpers: add a `try` and the set grows with it. But inferred sets have limits:

- **Public API.** The set *is* part of your function's type, and an inferred one changes whenever any callee changes. Callers that `switch` exhaustively on it break without warning. The course's stage signatures name their sets (`sys.Error!u32`, `Io.Writer.Error!void`) for this reason.
- **Mutual recursion.** If `even` calls `odd` and `odd` calls `even`, each one's inferred set depends on the other's:

  ```text
  error: dependency loop with length 2
      note: function 'rec2.even' uses inferred error set of function 'rec2.odd' here
  ```

  (A function that just `try`s itself recursively *is* fine in 0.16, but one that `switch`es on its own inferred set fails with `function 'nest' uses its own inferred error set here`.) The fix is to name the set:

  ```zig
  // examples/p2_errors.zig
  const WalkError = error{TooDeep};
  fn even(n: u8) WalkError!bool {
      if (n > 100) return error.TooDeep;
      return if (n == 0) true else odd(n - 1);
  }
  fn odd(n: u8) WalkError!bool {
      return if (n == 0) false else even(n - 1);
  }
  ```

- **Function pointers and vtables** need a concrete type, so their error sets are always explicit. That's why every `Io.Writer` vtable function returns `Io.Writer.Error!usize`, and that set is just `error{WriteFailed}` (see the diagnostics section for why it's so small).

## Handling errors: the five tools

```zig
// examples/p2_errors.zig
// 1. try: propagate (sugar for `catch |e| return e`)
const port = try parsePort(s);

// 2. catch with a default value
const p1 = parsePort("") catch 8080;

// 3. catch with an exhaustive switch
const p2 = parsePort("nope") catch |err| switch (err) {
    error.Empty => 80,
    error.InvalidPort => 443,
};

// 4. if / else with captures
if (parsePort("9000")) |port| {
    // use port
} else |err| {
    std.debug.print("unexpected: {s}\n", .{@errorName(err)});
}

// 5. @errorName / {t} for humans
const s = try std.fmt.bufPrint(&buf, "failed: {t}", .{err}); // "failed: ConnectionRefused"
```

The `switch` in (3) is exhaustive over the *named* set: add an error to `ParseError` and this code stops compiling until you handle it. That's another reason to name sets. With `anyerror` you're forced into an `else =>` prong and lose that check.

`@errorName(err)` returns the name as a `[:0]const u8`. The `{t}` format specifier does the same inside `print` (it works for enums and tagged unions too).

## `defer`, `errdefer` and the order of things

The rules:

1. `defer X` and `errdefer X` are **registered** when execution reaches them.
2. When the enclosing **block** exits, the registered ones run **last-in, first-out**.
3. `errdefer` runs only when the block exits **because a function returns an error** (via `return error.X` or `try`).
4. Anything not yet reached is never registered.

```zig
// examples/p2_errors.zig
fn setupRing(log: *Log, fail_at: u8) error{Boom}!void {
    log.add("fd ");
    errdefer log.add("close-fd ");
    if (fail_at == 1) return error.Boom;

    log.add("map ");
    errdefer log.add("unmap ");
    defer log.add("tmp-free ");
    if (fail_at == 2) return error.Boom;

    log.add("ok ");
}
```

| `fail_at` | log |
|---|---|
| 0 (success) | `fd map ok tmp-free ` |
| 1 | `fd close-fd ` |
| 2 | `fd map tmp-free unmap close-fd ` |

```diagram
 registered (top to bottom)          runs on `return error.Boom` at fail_at == 2
 ─────────────────────────           ─────────────────────────────────────────────
 errdefer close-fd    ①                    ③  close-fd
 errdefer unmap       ②                    ②  unmap
 defer    tmp-free    ③   ── LIFO ──▶      ①  tmp-free     (runs first: registered last)
```

This is the shape of stage 02's `Ring.init`: `setup` (fd) → `errdefer close`, `mmap` SQ ring → `errdefer munmap`, `mmap` SQEs → `errdefer munmap`, and so on. If the third step fails, the first two are undone in reverse, and on success nothing is undone. The test "many rings can be created and destroyed" (200 × init/deinit) catches a leak on any path.

The allocation version, which stage 00's `parsePorts` depends on:

```zig
// examples/p2_errors.zig
fn allocTwo(gpa: std.mem.Allocator, fail: bool) ![]u8 {
    const a = try gpa.alloc(u8, 16);
    errdefer gpa.free(a);
    const b = try gpa.alloc(u8, 16);
    defer gpa.free(b); // b is scratch: always freed
    if (fail) return error.Unlucky;
    return a; // caller owns `a`
}
```

Delete the `errdefer` and `std.testing.allocator` fails the test with a leak report pointing at the `alloc` line. Stage 00's `"80,abc"` test is designed to catch exactly that.

`errdefer` can also capture the error, which is useful for logging or recording *why* you're cleaning up:

```zig
// examples/p2_errors.zig
errdefer |err| out.* = err;
```

> [!NOTE]
> `defer` belongs to a **block**, not a function. A `defer` inside a `while` body runs at the end of *every iteration*. An `errdefer` inside an inner block `{ … }` only fires if the error leaves *that* block. Exercise 2 below tests this.

## Error return traces

A stack trace shows where you *are*. An error return trace shows **the path the error took** to get to where it was handled. In Debug builds, every `return error.X` and every `try` that passes an error along records its location:

```zig
// examples/p2_trace.zig
fn setup(entries: u32) SetupError!u32 {
    if (entries == 0) return error.InvalidArgument; // the error is born here
    return entries;
}

fn initRing(entries: u32) !u32 {
    const n = try setup(entries); // ...passes through here
    return n * 2;
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    const cq = try initRing(0); // ...and here, then main returns it
    std.debug.print("cq_entries={d}\n", .{cq});
}
```

```text
$ zig run p2_trace.zig
error: InvalidArgument
p2_trace.zig:8:23: 0x102d627ff in setup (p2_trace)
    if (entries == 0) return error.InvalidArgument; // the error is born here
                      ^
p2_trace.zig:13:15: 0x102d5d9f7 in initRing (p2_trace)
    const n = try setup(entries); // ...passes through here
              ^
p2_trace.zig:19:16: 0x102d5db2f in main (p2_trace)
    const cq = try initRing(0); // ...and here, then main returns it
               ^
```

Notes:

- It works in **Debug** only by default. In ReleaseSafe and ReleaseFast the same program prints just `error: InvalidArgument`.
- Recording costs a few instructions per hop, with no allocation (it's a fixed-size ring of return addresses).
- If you `catch` an error and return a *different* one, the trace keeps the original path, so the real root cause stays visible.
- `@errorReturnTrace()` gives you the trace as `?*std.builtin.StackTrace` if you want to dump it yourself (`std.debug.dumpErrorReturnTrace`).
- In this course, `QUEST_TRACE=1 ./quest test NN` prints these traces for failing tests. When `unwrap` returns `error.BadFileDescriptor` five calls deep, this is how you find out which call it was.

## From `-errno` to a Zig error (stage 01)

Linux syscalls don't use `errno` as a global variable at the ABI level. That's a libc invention. The raw syscall returns **one register**: a success value, or a negated error number.

```diagram
   usize returned by a raw syscall (64-bit)
   0x0000_0000_0000_0000 ───────────────────────────────▶ 0xFFFF_FFFF_FFFF_F000 ─▶ 0xFFFF_FFFF_FFFF_FFFF
   │◀──────────────── success: fd, byte count, address… ─────────────▶│◀─ -4095 … -1 ─▶│
                                                                       ▲                 = -errno
                                                    -4096 (0x…F000) is still SUCCESS
                                                    (a valid, page-aligned mmap address!)
```

`std.os.linux.errno` decodes it:

```zig
// std/os/linux.zig
pub fn errno(r: usize) E {
    const signed_r: isize = @bitCast(r);
    const int = if (signed_r > -4096 and signed_r < 0) -signed_r else 0;
    return @enumFromInt(int);
}
```

`E` is a non-exhaustive `enum(u16)` with `.SUCCESS = 0`, `.PERM = 1`, …, `.INVAL = 22`, …. Note the window: **only `-4095..-1`** are errors. Stage 01's test `errnoOf: success values decode to 0` feeds in `-4096` and `0x8000_0000_0000_0000` to catch the "every negative is an error" shortcut.

```zig
// examples/p2_errors.zig
fn fakeFailure(e: linux.E) usize {
    return @bitCast(-@as(isize, @intFromEnum(e)));
}

const rc = fakeFailure(.INVAL);
// rc == 0xffff_ffff_ffff_ffea   (-22 as usize)
// linux.errno(rc) == .INVAL
// linux.errno(3)  == .SUCCESS   (an fd)
```

> [!NOTE]
> `std.os.linux.E` and `errno` are plain Zig, so these tests run on your Mac even though no Linux syscall is made. Don't confuse them with `std.posix.E`, which is the *host* OS's numbering. On macOS `EAGAIN` is 35. On Linux it's 11.

### Mapping errno onto your own error set

`std.posix` wraps syscalls with one exhaustive `switch` per call. Here's `std.posix.mmap`, abridged:

```zig
// std/posix.zig (abridged)
switch (err) {
    .SUCCESS => unreachable,
    .ACCES => return error.AccessDenied,
    .PERM => return error.PermissionDenied,
    .AGAIN => return error.LockedMemoryLimitExceeded,
    .BADF => unreachable, // Always a race condition.
    .INVAL => unreachable, // Invalid parameters to mmap()
    .NOMEM => return error.OutOfMemory,
    else => return unexpectedErrno(err),
}
```

Here's the same pattern for an imaginary "open a socket" call with a small error set:

```zig
// examples/p2_errors.zig
const SocketError = error{ AccessDenied, ProcessFdQuotaExceeded, AddressFamilyNotSupported, Unexpected };

fn socketResult(rc: usize) SocketError!i32 {
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .ACCES, .PERM => error.AccessDenied,
        .MFILE => error.ProcessFdQuotaExceeded,
        .AFNOSUPPORT => error.AddressFamilyNotSupported,
        .FAULT => unreachable, // we never pass a bad pointer: that's our bug, not the world's
        else => error.Unexpected,
    };
}
```

Stage 01's `sys.unwrap` is this function with a different table (the one documented on `sys.Error`), returning `usize` so every wrapper (`setup`, `enter`, `mmapShared`) can share it. One design choice in the course differs from `std.posix`: `sys.Error` maps `EINVAL` and `EFAULT` to real errors (`InvalidArgument`, `BadAddress`) instead of `unreachable`. That's because the tests *provoke* them on purpose (`setup(0)` must return `error.InvalidArgument`), and while you're learning a new ABI, a readable error beats a panic.

### The same convention, inside a CQE

io_uring completions report results in `cqe.res: i32`, with the same `-errno` convention but in 32 bits. To reuse a `usize` decoder you have to **sign-extend**:

```zig
// examples/p2_errors.zig
const res: i32 = -9; // EBADF
const wrong: usize = @as(u32, @bitCast(res)); // zero-extended: 0x00000000_fffffff7
const right: usize = @bitCast(@as(isize, res)); // sign-extended
// linux.errno(wrong) == .SUCCESS   <- looks like success!
// linux.errno(right) == .BADF
```

That's the "i32 `res` not sign-extended" gotcha in stage 03's `cqeResult`.

## `unreachable` or an error?

`unreachable` is a promise to the compiler: *this can't happen*. In Debug and ReleaseSafe, breaking the promise panics with a stack trace. In ReleaseFast it's **undefined behaviour**: the optimizer assumes the branch is dead and may delete the checks around it.

Use this to decide:

| The condition means… | Use |
|---|---|
| The outside world did something (file missing, peer reset, out of fds, kernel too old) | **an error**: the caller can react |
| *Your own code* broke an invariant (index past `entries`, double `deinit`, a `user_data` tag you never encoded) | **`unreachable`** or `std.debug.assert` |
| An errno that "can't happen" because of how you call the syscall (`EFAULT` when you pass `&local`, `EBADF` on an fd you own) | `unreachable`, as `std.posix` does, *if* you're sure; otherwise map it to `Unexpected` |

`std.debug.assert(cond)` is just `if (!cond) unreachable;`, which is why assertions are free in ReleaseFast and *also* act as optimizer hints there. `ring.zig` has natural candidates: `assert(std.math.isPowerOfTwo(entries))` after `setup`, or `assert(self.sqe_tail -% head <= entries)`.

> [!INSIGHT]
> A handy test: "would I want to show this to a user?" `error.ConnectionRefused` is a message for the user. "The SQ indirection array disagrees with sqe_tail" is a message for *you*, at 2 a.m., with a stack trace. Errors are for the first kind. Assertions are for the second.

## Errors carry no payload: diagnostics

A Zig error is a `u16`. It can't carry "line 3, column 7" or "errno 22 from `io_uring_enter`". That's deliberate: errors stay cheap, never allocate, and always fit in a register. When the caller needs more, the API provides a place to put it.

**Pattern 1: an optional diagnostics out-parameter.**

```zig
// examples/p2_errors.zig
const Diagnostics = struct {
    /// 0-based index of the bad item in the list.
    index: usize = 0,
    /// The offending text (points into the caller's input).
    item: []const u8 = "",
};

fn parsePortList(
    gpa: std.mem.Allocator,
    csv: []const u8,
    diag: ?*Diagnostics,
) (ParseError || std.mem.Allocator.Error)![]u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, csv, ',');
    var i: usize = 0;
    while (it.next()) |raw| : (i += 1) {
        const item = std.mem.trim(u8, raw, " ");
        const port = parsePort(item) catch |err| {
            if (diag) |d| d.* = .{ .index = i, .item = item };
            return err;
        };
        try list.append(gpa, port);
    }
    return list.toOwnedSlice(gpa);
}
```

```zig
// examples/p2_errors.zig
var diag: Diagnostics = .{};
try testing.expectError(error.InvalidPort, parsePortList(gpa, "80, 443, 8o8o, 9000", &diag));
// diag.index == 2, diag.item == "8o8o"
```

`std` does this in several places: `std.json.Diagnostics` (line and column of a parse error), `std.zon.parse.Diagnostics`, and the build system's error bundles.

**Pattern 2: details on the stateful object.** `Io.Writer.Error` is just `error{WriteFailed}`. Its doc comment says *"See the `Writer` implementation for detailed diagnostics."* For example, `Io.File.Writer` keeps the underlying OS error in a field (`err`), and the stream reader does the same. The interface stays tiny and non-generic, and the implementation that knows the details records them. Your own `Ring` could do the same with a `last_errno: u16` field.

**Pattern 3: make failure a value.** If "failure" is an ordinary result (a probe that finds a closed port, a CQE that says `-ECONNREFUSED`), it isn't exceptional, so don't model it as an error:

```zig
// examples/p2_errors.zig
const Probe = union(enum) {
    open: u16,
    closed: struct { port: u16, errno: linux.E },
};
```

Stage 06 and 07 make this choice all the time. A `-ECONNRESET` on a RECV is not a reason to unwind `Proxy.run`. It's an event for that one session's state machine to handle. Use `try` for "this function can't continue", and a value for "this connection is done".

## Try it

### Exercise 1: retry on `EINTR`

Write `retryIntr(comptime f: anytype, args: anytype) usize` that calls a raw-syscall-style function (returning `usize`) and repeats the call while it fails with `EINTR`. Stage 03's `submitAndWait` needs this behaviour for `io_uring_enter`. Test it with a fake syscall that fails twice before succeeding.

### Answer

```zig
// examples/p2_exercises.zig
fn retryIntr(comptime f: anytype, args: anytype) usize {
    while (true) {
        const rc = @call(.auto, f, args);
        if (linux.errno(rc) != .INTR) return rc;
    }
}

var calls: u32 = 0;
fn flakySyscall(x: usize) usize {
    calls += 1;
    if (calls < 3) return @bitCast(-@as(isize, @intFromEnum(linux.E.INTR)));
    return x;
}
// retryIntr(flakySyscall, .{@as(usize, 7)}) == 7, calls == 3
```

Note that it retries **before** decoding into your error set. Once `EINTR` has become `error.Interrupted`, the retry logic would need to sit in every caller instead.

### Exercise 2: predict the output

What does `mark` record for `puzzle(false)` and for `puzzle(true)`?

```zig
// examples/p2_exercises.zig
fn puzzle(fail: bool) !void {
    defer mark('A');
    errdefer mark('B');
    {
        defer mark('C');
        mark('D');
    }
    errdefer mark('E');
    if (fail) return error.Nope;
    mark('F');
}
```

### Answer

- `puzzle(false)` → **`DCFA`**. The inner block's `defer` runs when *that block* ends (`D` then `C`). Then `F`, then the function-level `defer` `A`. No `errdefer` runs.
- `puzzle(true)` → **`DCEBA`**. Same `DC`, then the error return unwinds in LIFO order: `E` (registered last), `B`, `A`.

## Pitfalls

> [!GOTCHA]
> **Every "negative" usize is an error.** Only `-4095..-1` are. A high address returned by `mmap` can have its top bit set. Use `std.os.linux.errno` or a check with exactly those bounds.

> [!GOTCHA]
> **Forgetting `errdefer` after a successful acquire.** The pattern is *acquire → `errdefer` release → next step*, one pair per resource, in that order. Put the `errdefer` *before* a fallible step and it can release something you never acquired. Skip it and you leak fds, mappings or memory, which the course's leak-checking allocator and the 200-ring test will catch.

> [!GOTCHA]
> **`catch unreachable` as a shortcut.** `parseInt(...) catch unreachable` on user input is a crash in Debug and undefined behaviour in ReleaseFast. Only use it when you can say *why* it can't fail (for example a comptime-known literal).

> [!GOTCHA]
> **Swallowing errors with `catch {}`.** It's fine on a best-effort `flush` in a `defer` (as in `main.zig`), but almost never anywhere else. If you really mean "ignore", leave a comment explaining why.

> [!GOTCHA]
> **Zero- versus sign-extension of `cqe.res`.** `@as(usize, @as(u32, @bitCast(res)))` turns `-9` into a huge "success". Go through `isize`.

## Further reading

- Zig Language Reference (0.16.0): **Errors** → *Error Set Type*, *The Global Error Set*, *Error Union Type*, *catch*, *try*, *errdefer*, *Merging Error Sets*, *Inferred Error Sets*, *Error Return Traces*; plus **unreachable**, **@errorName**, **@errorCast**, **@errorReturnTrace**. https://ziglang.org/documentation/0.16.0/#Errors
- std source (local):
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/os/linux.zig`: `errno()` and the per-arch `E` enum
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/posix.zig`: `mmap`, `munmap`, `unexpectedErrno`; dozens of errno → error-set switches to compare with yours
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/json/Scanner.zig` and `std/zon/parse.zig`: `Diagnostics` out-parameters
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/Io/Writer.zig`: `Error = error{WriteFailed}` and the "see the implementation for diagnostics" convention
- `man 2 syscall` (the "Return value" section), `man 3 errno` and `man 2 io_uring_enter` ("Errors") for the kernel side of the convention.
