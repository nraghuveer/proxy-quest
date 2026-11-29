---
id: 01-xray/00
title: "Zig 0.16 catch-up"
slug: 00-zig-catchup
project: "X-Ray"
stage: 0
estimated_time: "45–60 min"
chips:
  - std.process.Init
  - std.Io interface
  - Io.Writer + flush()
  - unmanaged ArrayList
  - build.zig root_module
  - cross-compiling + Docker
---

# Stage 00: Zig 0.16 catch-up

Welcome to Proxy Quest. Over five projects you'll build a reverse proxy on io_uring, first
from raw syscalls and later all the way down to NVMe passthrough. Before any of that, we
need your Zig to be current.

If you last wrote Zig around 0.14, a lot of what you know still holds: allocators, error
unions, `defer`/`errdefer`, comptime, slices. Two releases later, though, the standard
library has a new idea of what I/O *is*, and a handful of everyday APIs changed shape.
This stage covers exactly those changes. Three small functions, nine tests, and by the
end the `xray` CLI will greet you.

---

## Concept

### Why this stage exists

Zig 0.15 and 0.16 rebuilt I/O in the standard library. Three changes matter for this
course:

1. **I/O is an interface (0.16).** `std.Io` is a value you pass around, a `{ userdata,
   vtable }` pair, like `std.mem.Allocator`. Files, sockets, sleeping, timers, mutexes,
   async/await and cancellation all go through it. Your code says *what* I/O to do, and
   whoever holds the `Io` decides *how*: a thread pool, kqueue, Grand Central Dispatch,
   or io_uring.
2. **Readers and writers were redesigned (0.15, "Writergate").** `std.Io.Writer` and
   `std.Io.Reader` are concrete structs with the buffer *inside the interface*. The old
   `GenericWriter`/`AnyWriter`/`BufferedWriter`/`getStdOut()` family is gone.
3. **Containers are unmanaged by default (0.15 and 0.16).** `std.ArrayList(T)` no longer
   stores an allocator. You pass one on every call that can allocate or free.

Why care in an io_uring course? Because the new I/O design is the same design you're
about to build by hand. A `std.Io.Writer` is a buffer you fill cheaply, plus a `drain`
call that hands the bytes to someone else. An io_uring submission queue is a buffer of
requests you fill cheaply, plus an `io_uring_enter` that hands them to the kernel. In
both cases batching is the point, and in both cases nothing happens until you say
"go". Once `flush()` feels natural, `io_uring_enter` will too.

> [!NOTE]
> **Foreshadowing.** `std.Io` has more than one backend. In
> `lib/std/Io.zig`, `std.Io.Evented` is defined as `Uring` on Linux, `Kqueue` on the
> BSDs and `Dispatch` on Apple platforms, and `std/Io/Uring.zig` is an `Io`
> implementation built on `std.os.linux.IoUring`. We will **not** use it in Project 1.
> You'll write your own ring from `io_uring_setup`, `mmap` and `io_uring_enter`, which
> is the whole point. Still, it's good to know the standard library's authors arrived at
> the same place: io_uring is just one more way to implement "do this I/O".

### 1. Juicy main: `std.process.Init`

In 0.14, `main` took no arguments and you went looking for everything: a
`GeneralPurposeAllocator` you set up yourself, `std.process.argsAlloc`, `std.io.getStdOut()`.
In 0.16, `main` can ask the runtime to hand it all of that:

```zig
// src/main.zig (pre-supplied, excerpt)
pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [16 * 1024]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};
    // ...
    if (eql(cmd, "hello")) return cmdHello(init.gpa, out, rest);
```

What's in the box (from `lib/std/process.zig`, `pub const Init`):

| field | type | what it is |
|---|---|---|
| `init.io` | `std.Io` | the default I/O implementation. In `start.zig` it's a `std.Io.Threaded`. |
| `init.gpa` | `std.mem.Allocator` | general-purpose allocator. In Debug builds it's a `DebugAllocator` with leak checking. |
| `init.arena` | `*std.heap.ArenaAllocator` | process-lifetime arena, freed at exit, thread-safe. Call `.allocator()` on it. |
| `init.minimal.args` | `std.process.Args` | command-line args. `toSlice(arena)` gives `[]const [:0]const u8`. |
| `init.minimal.environ` | `std.process.Environ` | the raw environment |
| `init.environ_map` | `*Environ.Map` | the environment parsed into a map |
| `init.preopens` | `Preopens` | named files from the parent process (mostly for WASI) |

You don't have to take the whole thing. `start.zig` checks your signature: `pub fn main()`
still works, and `pub fn main(init: std.process.Init.Minimal)` gets only `args` and
`environ` and skips setting up the allocators and `Io`. The course's own test runner
(`tests/runner.zig`) uses the `Minimal` form.

The *why*: args and the environment are no longer globals in 0.16, and I/O needs an `Io`
instance. Instead of every program writing the same ten lines of setup, the runtime
builds the defaults and passes them in. Your code receives its capabilities as values,
which keeps it testable. The tests in this stage pass your functions a fake writer, and
your functions can't tell the difference.

### 2. The new `std.Io.Writer`: the interface lives in the buffer

Here's the entire state of a `std.Io.Writer` (`lib/std/Io/Writer.zig`):

```zig
// lib/std/Io/Writer.zig (excerpt)
vtable: *const VTable,
/// If this has length zero, the writer is unbuffered, and `flush` is a no-op.
buffer: []u8,
/// In `buffer` before this are buffered bytes, after this is `undefined`.
end: usize = 0,
```

A buffer, a fill level, and a vtable whose main entry is
`drain(w, data, splat)`: "send `buffer[0..end]`, then these slices, somewhere." The hot
path (`print`, `writeAll`, `writeByte`) just copies bytes into `buffer` and bumps `end`.
No virtual call, no syscall. `drain` only runs when the bytes don't fit, or when you call
`flush()`.

Before, buffering was something you wrapped around a writer
(`std.io.bufferedWriter(file.writer())`). Now the buffer is part of the interface and
you have to supply it, and that's deliberate. You choose the buffer's size and where it
lives (stack, static, heap), and every layer of code that receives a `*std.Io.Writer`
can use the fast path without knowing what's underneath.

To get a writer for a file you create the *implementation* (`std.Io.File.Writer`) and
take a pointer to its `interface` field:

```zig
// how main.zig gets stdout
var out_buf: [16 * 1024]u8 = undefined;                              // you own the buffer
var out_file: Io.File.Writer = .init(.stdout(), init.io, &out_buf);  // the implementation
const out = &out_file.interface;                                     // *Io.Writer: pass this around
defer out.flush() catch {};                                          // don't forget!
```

Methods you'll actually use (all verified in `Io/Writer.zig`, all return
`std.Io.Writer.Error!void`, where `Error = error{WriteFailed}`):

| method | does |
|---|---|
| `w.print(comptime fmt, args)` | formatted output, same placeholders as `std.fmt` |
| `w.writeAll(bytes)` | all of `bytes` |
| `w.writeByte(b)` | one byte |
| `w.splatByteAll(b, n)` | byte `b`, `n` times (great for `====` rules) |
| `w.splatBytesAll(bytes, n)` | the slice `bytes`, `n` times |
| `w.flush()` | drain everything buffered to the sink |
| `w.buffered()` | the bytes not yet drained (`buffer[0..end]`) |

And some ready-made writers:

- `std.Io.Writer.fixed(&buf)` writes into a fixed buffer and returns `error.WriteFailed`
  when it's full. Its `flush` does nothing. The banner tests use it and read the result
  back with `w.buffered()`.
- `std.Io.Writer.Allocating.init(gpa)` grows on the heap. Use `aw.writer` for the
  interface, `aw.written()` for the bytes, and `aw.deinit()` when done.
- `std.Io.Writer.Discarding`, and `.failing`, which fails every write.

Format string changes since 0.14 that will bite you:

- A slice needs a specifier: `{s}` for strings, `{any}` for anything. Plain `{}` on a
  `[]const u8` is now a compile error: *"cannot format slice without a specifier (i.e.
  {s}, {x}, {b64}, or {any})"*.
- `{f}` calls a type's `format` method, whose signature is now
  `pub fn format(self: T, w: *std.Io.Writer) std.Io.Writer.Error!void`. No format
  string, no options.
- `{t}` prints an enum tag or error name (`error.InvalidPort` prints `InvalidPort`).
- Padding works as before: `{d:0>2}` means fill with `0`, right-align (`>`), width 2.
  So `3` becomes `03` and `12` stays `12`.

Reading is the mirror image: `std.Io.File.Reader.init(.stdin(), io, &buf)`, then
`&reader.interface` is a `*std.Io.Reader` with `takeDelimiter('\n')`, `takeByte()`,
`peek(n)`, `take(n)` and friends. You won't need a Reader in this stage, but the stretch
goal uses one.

> [!INSIGHT]
> **Under the hood: a writer in 30 lines.** Open `tests/harness.zig` and find
> `SinkWriter`. It's a complete `std.Io.Writer` implementation: a struct with a
> `writer: std.Io.Writer` field, a vtable with just `.drain`, and a `drain` that copies
> `w.buffer[0..w.end]` and then `data` (repeating the last slice `splat` times) into a
> 4 KiB "sink" array, then resets `w.end = 0`. It recovers its own struct with
> `@fieldParentPtr("writer", w)`. That's how every implementation works, including
> `File.Writer`, whose `drain` does a `writev`. The tests give your `writeReport` a
> `SinkWriter` with a 64-byte buffer, so they can see exactly which bytes made it out of
> the buffer and which are still sitting in it.

### 3. Unmanaged `std.ArrayList` is the default

In 0.14, `std.ArrayList(T)` stored its allocator and `std.ArrayListUnmanaged(T)` didn't.
Now `std.ArrayList(T)` *is* the unmanaged one (`array_list.Aligned(T, null)`).
`std.ArrayListUnmanaged` is a deprecated alias for it, and the old managed version
survives as the deprecated `std.array_list.Managed`.

```zig
// the 0.16 shape (this exact pattern is in main.zig's cmdHello)
var list: std.ArrayList([]const u8) = .empty;   // not .init(gpa)
defer list.deinit(gpa);                         // allocator passed in
try list.append(gpa, "accept");                 // allocator passed in
const owned = try list.toOwnedSlice(gpa);       // caller now owns `owned`
```

The rules from `array_list.zig`:

- Start from `.empty` (or `try .initCapacity(gpa, n)`). The source says *"Default
  initialization of this struct is deprecated; use `.empty` instead."*
- Pass the allocator to anything that may allocate or free: `append`, `appendSlice`,
  `ensureTotalCapacity`, `deinit`, `toOwnedSlice`, and so on. Read-only access needs no
  allocator. `list.items` is a plain field you index directly.
- **Use the same allocator for the list's whole life.** Nothing checks this for you
  anymore.
- `toOwnedSlice(gpa)` gives you a slice of exactly `items.len` elements (it remaps the
  allocation down to that size, or copies into a fresh one) and resets the list to
  `.empty`. A later `deinit` is then harmless.

Why the change: a struct that holds an allocator costs 16 extra bytes per container and
hides where allocation happens. A struct of ten lists stores the same allocator ten
times. Unmanaged containers make every allocating call visible at the call site, which
is exactly what you want in code that sits on a hot I/O path.

### 4. build.zig in 0.16

Open `projects/01-xray/build.zig`. Things that look different from 0.14:

```zig
// build.zig (excerpt)
const target = b.standardTargetOptions(.{});      // gives you -Dtarget=...
const optimize = b.standardOptimizeOption(.{});   // gives you -Doptimize=...

const xray_mod = b.addModule("xray", .{           // public module: @import("xray")
    .root_source_file = b.path("src/root.zig"),
    .target = target,
    .optimize = optimize,
});

const exe = b.addExecutable(.{
    .name = "xray",
    .root_module = b.createModule(.{              // private module for the exe's root
        .root_source_file = b.path("src/main.zig"),
        .target = target,
        .optimize = optimize,
        .imports = &.{.{ .name = "xray", .module = xray_mod }},
    }),
});
```

- **`root_module` is required.** `ExecutableOptions` has no `root_source_file`, `target`
  or `optimize` fields anymore. You build a `*Module` and hand it over. (0.16 removed the
  deprecated "implicit root module" path.) Target and optimize mode now belong to
  modules, not artifacts.
- **`b.addModule` vs `b.createModule`.** Both make a module. `addModule` also *exports*
  it under a name, so packages that depend on yours can import it. `createModule` is
  private to this build.
- **`.imports`** wires names to modules, which is how the tests can say
  `@import("xray")` and `@import("harness")`.
- **Custom test runner.** `b.addTest(.{ .root_module = mod, .test_runner = .{ .path =
  b.path("tests/runner.zig"), .mode = .simple } })` swaps Zig's default runner for ours,
  which prints the ✓/✗ lines and turns `TODO` panics into friendly messages.
- **Project options.** `b.option(u8, "upto", ...)` adds `-Dupto=N`. The `tests` step
  installs `stage00..stageNN` into `zig-out/tests/`, and `test-NN` steps build and run a
  single stage (Linux only).

Run `zig build -l` inside `projects/01-xray` to see every step.

#### Cross-compiling to `aarch64-linux-musl`

io_uring is a Linux API, and you're (probably) on a Mac. Zig cross-compiles out of the
box. `standardTargetOptions` reads `-Dtarget`, and Zig ships its own musl libc and
linker, so there's no toolchain to install:

```terminal
$ cd projects/01-xray
$ zig build -Dtarget=aarch64-linux-musl
$ file zig-out/bin/xray
zig-out/bin/xray: ELF 64-bit LSB executable, ARM aarch64, version 1 (SYSV), statically linked, with debug_info, not stripped
```

*Statically linked* is why we pick musl. The binary depends on nothing in the container,
so it runs in a bare `alpine:3.20`. `./quest` chooses `aarch64` or `x86_64` from
`uname -m`, so Docker on an Apple Silicon Mac runs it natively in the Linux VM, with no
emulation.

#### Why Docker, and why `seccomp=unconfined`

On macOS, `./quest` runs each test binary like this:

```terminal
docker run --rm --security-opt seccomp=unconfined -v <zig-out/tests>:/quest:ro -w /tmp alpine:3.20 timeout 120 /quest/stage00
```

Docker Desktop runs containers in a small Linux VM, so you get a real Linux kernel with
real io_uring. Docker also applies a seccomp filter that allows only certain syscalls,
and recent Docker Engine releases (25.0 and later) block `io_uring_setup`,
`io_uring_enter` and `io_uring_register` in that default profile. io_uring has had a
long run of kernel CVEs, so many sandboxes (Docker, ChromeOS, Android, some cloud
kernels via the `kernel.io_uring_disabled` sysctl) turn it off. A blocked call fails with
`EPERM`, which looks like *your* bug. `seccomp=unconfined` removes the filter for our
throwaway test container. `./quest doctor` tells you whether your Docker's default profile
would have blocked it. On a Linux machine, `./quest` skips Docker and runs the binaries
directly.

---

## Goal

Implement three functions in `projects/01-xray/src/catchup.zig`:

- `writeBanner`: one formatted line through a `*std.Io.Writer`, **without** flushing.
- `writeReport`: numbered lines plus a footer, **then flush**.
- `parsePorts`: parse `"8080, 9000,9001"` into a caller-owned `[]u16` using an
  unmanaged `std.ArrayList`, leaking nothing on any path.

When you're done, `./quest test 00` shows 9 green checks and `./quest run -- hello a b c`
prints a banner and a numbered list.

---

## Your task

Everything lives in **`projects/01-xray/src/catchup.zig`**. Each function currently
`@panic`s with a `TODO(stage 00)` message. Replace the whole body, including the
`_ = x;` lines (Zig will complain about pointless discards once you use the parameters).
The tests are in `projects/01-xray/tests/stage00.zig`. Read them, they're short.

### `writeBanner`

```zig
// src/catchup.zig
pub fn writeBanner(w: *Io.Writer, project: []const u8, stage: u8, title: []const u8) Io.Writer.Error!void
```

Write exactly one line:

```
== Proxy Quest :: <project> :: stage <NN> :: <title> ==\n
```

`NN` is `stage` zero-padded to two digits. **Do not flush.** The caller decides when bytes
leave the buffer. In `xray hello`, the banner and the report go out together in one flush.

The tests check:

| test | input | expected |
|---|---|---|
| writeBanner prints the exact banner line | `(w, "X-Ray", 3, "First light: NOP")` | `== Proxy Quest :: X-Ray :: stage 03 :: First light: NOP ==\n` |
| writeBanner does not pad two-digit stages further | `(w, "Gremlin", 12, "Chaos")` | `== Proxy Quest :: Gremlin :: stage 12 :: Chaos ==\n` |

Both use a `std.Io.Writer.fixed(&buf)` writer and compare `w.buffered()`, so every
character counts: two `=` on each side, spaces around every `::`, and a trailing `\n`.

### `writeReport`

```zig
// src/catchup.zig
pub fn writeReport(w: *Io.Writer, lines: []const []const u8) Io.Writer.Error!void
```

For each line write `"<n>. <line>\n"`, with `n` starting at **1**. Then write
`"-- <count> items --\n"`, where count is the number of lines (yes, `1 items`, it's a
machine, not a poet). Then **`flush()`** so every byte reaches the sink before you return.

The tests check:

| test | writer | expected bytes at the sink |
|---|---|---|
| writeReport numbers lines and flushes them to the sink | `SinkWriter` with a **64-byte** buffer, lines `accept, recv, send` | `1. accept\n2. recv\n3. send\n-- 3 items --\n` |
| writeReport with a tiny buffer still delivers every byte | **8-byte** buffer, one line longer than the buffer | `1. a fairly long line that overflows the buffer\n2. x\n-- 2 items --\n` |
| writeReport with no lines | 16-byte buffer, `&.{}` | `-- 0 items --\n` |

The 64-byte case is the trap. The whole report fits in the buffer, so if you skip the
flush, `drain` never runs and the sink receives **nothing**.

### `parsePorts`

```zig
// src/catchup.zig
pub const ParsePortsError = error{InvalidPort} || Allocator.Error;
pub fn parsePorts(gpa: Allocator, csv: []const u8) ParsePortsError![]u16
```

Parse a comma-separated list of TCP ports:

- Split on `,`.
- Trim spaces and tabs around each item.
- Skip items that are empty after trimming (`"80,,81,"` gives `{80, 81}`).
- Each remaining item must be a decimal integer in **1..65535**. Anything else is
  `error.InvalidPort`.
- Return a slice the **caller owns** and frees with `gpa.free`. Build it with an
  unmanaged `std.ArrayList(u16)`.

The tests check (all with `std.testing.allocator`, which fails a test on any leak or bad
free):

| test | input | expected |
|---|---|---|
| parsePorts parses a clean list | `"8080,9000,9001"` | `{8080, 9000, 9001}` |
| parsePorts trims whitespace and skips empty items | `" 8080 ,, 9000,\t9001 ,"` | `{8080, 9000, 9001}` |
| parsePorts of an empty string is an empty slice | `""` | `len == 0`, and `gpa.free` on it must be fine |
| parsePorts rejects bad ports without leaking | `"80,abc"`, `"0"`, `"70000"`, `"80,-1"`, `"8080,9000,x"` | `error.InvalidPort` every time, and **no leak** |

Look closely at the bad inputs. `"80,abc"` and `"8080,9000,x"` fail *after* you've
already appended good ports, so memory is allocated when the error happens. `"0"` parses
fine as a `u16` but isn't a valid port. `"70000"` and `"-1"` don't fit in a `u16` at all.
Every failure, whatever its cause, has to come out as `error.InvalidPort`, never as
`error.Overflow` or `error.InvalidCharacter`.

> [!GOTCHA]
> **Forgetting `flush()` loses output, silently.** Nothing warns you. The bytes sit in
> `buffer[0..end]`, and when the writer goes out of scope they're gone. Worse, sometimes
> it *seems* to work: the 8-byte "tiny buffer" test passes even without a flush, because
> long writes overflow the buffer and get drained along the way. And `xray hello` prints
> fine either way, because `main.zig` has `defer out.flush() catch {};`. That's why the
> 64-byte test exists. Rule of thumb: whoever owns the end of a logical message flushes,
> and the outermost owner (main) flushes once more on the way out.

> [!GOTCHA]
> **Never copy the interface out of its implementation.** `File.Writer`'s `drain`
> finds its own struct with `@fieldParentPtr("interface", w)`, so a `*std.Io.Writer` only
> works while it points at the `interface` field *inside* a live `File.Writer`. This
> compiles, and then crashes:
>
> ```zig
> // DON'T: copies the interface out of `fw`
> const fw: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
> var copy = fw.interface;          // a copy, detached from fw
> try copy.writeAll("hello\n");
> try copy.flush();                 // drain does @fieldParentPtr on the copy -> garbage
> ```
>
> ```terminal
> Segmentation fault at address 0x0
> ```
>
> Always write `const out = &file_writer.interface;` (take its address), keep the
> `File.Writer` as a `var` that outlives every use of `out`, and don't return either one
> from a function that owns the buffer on its stack. A hint you're about to do this: Zig
> says *"local variable is never mutated"* about your `File.Writer`.

> [!GOTCHA]
> **The allocator travels with every call, and `items` is not yours to return.** With
> unmanaged lists the compiler can't stop you from mixing allocators, so use one `gpa`
> for the whole life of the list. And `return list.items;` compiles, because it's a
> `[]u16`, but its length is the element count while the allocation is the (larger)
> capacity. When the test frees it, the `DebugAllocator` catches the mismatch and panics
> with `Invalid free`, and `./quest` reports the crash as "did you return list.items
> instead of list.toOwnedSlice(gpa)?". Use `toOwnedSlice(gpa)`, which shrinks the allocation to fit
> and hands over ownership.

---

## Hints

Try each function on your own first. Each tier gives away a bit more than the last.

### Hint 1 — Nudge: writeBanner

It's one call. Which `std.Io.Writer` method takes a comptime format string and a tuple
of arguments? Strings need a specifier now, and zero-padding is part of the placeholder
syntax.

### Hint 2 — Approach: writeBanner

Use `try w.print(fmt, .{ project, stage, title })`. Inside `fmt`, use `{s}` for the two
strings and a `{d...}` placeholder for the stage. In `{[specifier]:[fill][alignment][width]}`,
"fill with zeros, right-align, width 2" is `0`, `>`, `2`. Don't call `flush`.

### Hint 3 — Near-solution: writeBanner

The format string is the banner with three holes:
`"== Proxy Quest :: {s} :: stage {d:0>2} :: {s} ==\n"`. Pass the args in the order the
holes appear, and that's the whole function.

### Hint 1 — Nudge: writeReport

You need a 1-based counter alongside each line. Zig's `for` can walk two sequences at
once, and one of them can be an open-ended range.

### Hint 2 — Approach: writeReport

`for (lines, 1..) |line, n|` gives you each line and its number. `print` the numbered
line on each iteration, `print` the footer with `lines.len` after the loop, then
`try w.flush()`. With zero lines the loop body never runs, and you still get the footer
and the flush.

### Hint 3 — Near-solution: writeReport

Three statements: a `for` over `(lines, 1..)` whose body is
`try w.print("{d}. {s}\n", .{ n, line });`, then
`try w.print("-- {d} items --\n", .{lines.len});`, then `try w.flush();`. If the 64-byte
test shows `got: ""`, the flush is missing or never reached.

### Hint 1 — Nudge: parsePorts

`std.mem` has everything you need for the string work: an iterator that splits on a
single byte, and a function that trims a set of characters from both ends. For the
number, `std.fmt.parseInt` already rejects most junk. You just have to turn *its* errors
into *your* error.

### Hint 2 — Approach: parsePorts

1. `var list: std.ArrayList(u16) = .empty;` and right away `errdefer list.deinit(gpa);`.
   That single line makes every later error path leak-free.
2. `var it = std.mem.splitScalar(u8, csv, ',');` then `while (it.next()) |raw| { ... }`.
3. `std.mem.trim(u8, raw, " \t")`. If the result is empty, `continue`.
4. `std.fmt.parseInt(u16, item, 10)`. Parsing straight into `u16` means `70000` and `-1`
   fail with `error.Overflow`, and `abc` fails with `error.InvalidCharacter`. Catch them
   all and return `error.InvalidPort`. Then reject `0` yourself.
5. `try list.append(gpa, port);`. If it fails, it fails with `error.OutOfMemory`, which is
   already part of `ParsePortsError`.
6. `return list.toOwnedSlice(gpa);`. For `""` you get an empty but freeable slice for
   free.

(`std.mem.tokenizeScalar` also works and skips empty items for you, but you still need
the trim and the empty check, because `" "` isn't empty until it's trimmed.)

### Hint 3 — Near-solution: parsePorts

```zig
// src/catchup.zig
pub fn parsePorts(gpa: Allocator, csv: []const u8) ParsePortsError![]u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(/* ? */);

    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, /* which characters? */);
        if (/* nothing left */) continue;
        const port = std.fmt.parseInt(u16, item, 10) catch /* map every parse error */;
        if (/* not a valid port */) return error.InvalidPort;
        try list.append(/* ? */, port);
    }
    return /* hand ownership to the caller */;
}
```

Why `errdefer` and not `defer`? On success, `toOwnedSlice` has already moved the memory
out and left the list empty. On error, you still own what's in the list and must free it.
`errdefer` runs only on the error path.

---

## Checkpoint

First make sure your machine is ready:

```terminal
$ ./quest doctor
Proxy Quest doctor
  ✓ zig 0.16.0
  ✓ Darwin host: tests run in Docker (alpine:3.20, target aarch64-linux-musl)
  ✓ docker 24.0.7
  ✓ kernel 6.5.11-linuxkit (aarch64)
  ✓ io_uring_setup works (features 0x3fff)
  ✓ io_uring_enter works
  ✓ O_DIRECT works on /tmp (stage 05 runs the direct-I/O tests)
  ✓ (info) Docker's default seccomp profile allows io_uring here; quest uses seccomp=unconfined anyway

All good. Start with: ./quest test 00
```

(Your versions and the last info line may differ. On newer Docker you'll see "blocks
io_uring, which is why quest uses seccomp=unconfined".)

Then run the stage from the repo root:

```terminal
$ ./quest test 00
```

**Before you write anything**, the runner stops at the first stub it hits:

```terminal
Proxy Quest · 01-xray · stages 00..00 · docker (aarch64-linux-musl)

building test binaries...

── stage 00 — Zig 0.16 catch-up ──
  ✗ writeBanner prints the exact banner line
      TODO(stage 00): catchup.writeBanner: print the banner line with w.print
      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.


Summary
  ✗ stage 00 — Zig 0.16 catch-up

Stage 00 needs work. Fix it and run ./quest test 00 again.
```

**If you forget the flush** in `writeReport`, the expected/got diff makes it obvious:

```terminal
  ✗ writeReport numbers lines and flushes them to the sink
      bytes that reached the sink:
        expected: "1. accept\n2. recv\n3. send\n-- 3 items --\n"
        got:      ""
      hint: if bytes are missing they are still sitting in the writer's buffer: call w.flush() before returning
```

**If you forget the `errdefer`**, you get one `error(DebugAllocator): memory address ...
leaked:` stack trace per leaking input, pointing at your `list.append` line, followed by:

```terminal
  ✗ parsePorts rejects bad ports without leaking
      memory leak: something allocated with the test allocator was never freed (see trace above)
```

**When everything works:**

```terminal
Proxy Quest · 01-xray · stages 00..00 · docker (aarch64-linux-musl)

building test binaries...

── stage 00 — Zig 0.16 catch-up ──
  ✓ writeBanner prints the exact banner line
  ✓ writeBanner does not pad two-digit stages further
  ✓ writeReport numbers lines and flushes them to the sink
  ✓ writeReport with a tiny buffer still delivers every byte
  ✓ writeReport with no lines
  ✓ parsePorts parses a clean list
  ✓ parsePorts trims whitespace and skips empty items
  ✓ parsePorts of an empty string is an empty slice
  ✓ parsePorts rejects bad ports without leaking

  9 passed, 0 skipped, 0 failed

Summary
  ✓ stage 00 — Zig 0.16 catch-up

All stages up to 00 pass. Next: ./quest test 01
```

Now take the CLI for a spin. `./quest run` cross-compiles `xray` and runs it in the
container:

```terminal
$ ./quest run -- hello a b c
== Proxy Quest :: X-Ray :: stage 00 :: Zig 0.16 catch-up ==
1. a
2. b
3. c
-- 3 items --
$ ./quest run -- hello
== Proxy Quest :: X-Ray :: stage 00 :: Zig 0.16 catch-up ==
1. (no arguments: try `xray hello a b c`)
-- 1 items --
```

Look at `cmdHello` in `src/main.zig` while you're there. It's every idea from this stage
in nine lines: `init.gpa` is passed down, an unmanaged `ArrayList` uses `.empty` /
`append(gpa, ...)` / `deinit(gpa)`, and your two functions share one buffered stdout
writer.

> [!INSIGHT]
> **Under the hood: what `init.io` really is, and where your bytes go.** In
> `lib/std/start.zig`, `callMain` sees that your `main` wants a `std.process.Init`, so it
> picks a gpa (a `DebugAllocator` in Debug builds), creates an `ArenaAllocator` on the
> page allocator, and creates a `std.Io.Threaded`, a thread-pool-backed `Io`. It passes
> `threaded.io()` in as `init.io`, then calls your `main`. When your
> `writeReport` calls `flush()`, the path is: `Io.Writer.flush` → `File.Writer`'s
> `drain` → `io.vtable.fileWritePositional` (or the streaming variant, for pipes and
> terminals) → one vectored write syscall on fd 1. You pay for one syscall however many
> `print` calls you made. In Stage 03 you'll make the same trade on purpose: queue many SQEs, pay
> for one `io_uring_enter`.

---

## Stretch goal

All optional, and none of them are tested. Your stage-00 tests must stay green.

1. **Stricter ports.** `std.fmt.parseInt` accepts a leading `+` and digit-separator
   underscores (see `parseIntWithGenericCharacter` and `parseIntWithSign` in
   `lib/std/fmt.zig`), so `parsePorts("+80,8_080")` currently returns `{80, 8080}`. Make
   your parser accept only `[0-9]+`. Add your own `test` block to `tests/stage00.zig`, or
   to a scratch file run with `zig test`.
2. **Underline the banner.** Write a `writeRule(w, n)` helper with `w.splatByteAll('=', n)`
   and print a rule exactly as wide as the banner. Hint: format the banner into a
   `std.Io.Writer.fixed` buffer first, or count with a `std.Io.Writer.Discarding`.
3. **A Reader round-trip.** Make a tiny native program (macOS is fine, no io_uring
   needed) that reads lines from stdin with
   `var r: std.Io.File.Reader = .init(.stdin(), init.io, &buf);` and
   `while (try r.interface.takeDelimiter('\n')) |line| ...`, then runs each line through
   `parsePorts`. What happens with a line longer than `buf`? (Read the doc comment on
   `takeDelimiter`.)
4. **Allocating writer.** Rewrite one banner test to use
   `std.Io.Writer.Allocating.init(std.testing.allocator)` instead of `.fixed`, and use
   `aw.written()` for the result. Don't forget `defer aw.deinit()`.

---

## Further reading

- **Zig 0.15.1 release notes**: https://ziglang.org/download/0.15.1/release-notes.html.
  Read *Writergate* (`#Writergate`, including "Upgrading std.io.getStdOut().writer().print()"),
  *`{f}` Required to Call format Methods*, *New Formatted Printing Specifiers*, and
  *ArrayList: make unmanaged the default*.
- **Zig 0.16.0 release notes**: https://ziglang.org/download/0.16.0/release-notes.html.
  Read *I/O as an Interface* (`#IO-as-an-Interface`), *Juicy Main* (`#Juicy-Main`),
  *Environment Variables and Process Arguments Become Non-Global*, *Migration to
  Unmanaged Containers*, and *Removed Deprecated Implicit Root Module*.
- **Language reference**: https://ziglang.org/documentation/0.16.0/, and std docs at
  https://ziglang.org/documentation/0.16.0/std/
- **Standard library source** (the best docs; read the doc comments). Paths are
  relative to the `.lib_dir` that `zig env` prints, for example
  `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/`:
  - `std/Io.zig`: the `Io` interface and its `VTable`, plus `Threaded`, `Evented`,
    `Uring`, `Kqueue`, `Dispatch`
  - `std/Io/Writer.zig`: `VTable.drain`, `flush`, `print`, `fixed`, `Allocating`,
    `Discarding`
  - `std/Io/Reader.zig`: `takeDelimiter`, `peek`, `take`
  - `std/Io/File/Writer.zig`: `init`, `initStreaming`, the `interface` field
  - `std/Io/Uring.zig`: an `Io` implementation on io_uring (a peek at Project 1's
    destination, built on `std.os.linux.IoUring`)
  - `std/process.zig`: `pub const Init` and `Init.Minimal`
  - `std/start.zig`: `callMain`, where juicy main gets its gpa, arena and `Io`
  - `std/array_list.zig`: `Aligned` (the unmanaged list), `.empty`,
    `toOwnedSlice`, and the deprecated `Managed`
  - `init/src/main.zig`: what `zig init` generates in 0.16, a compact tour of all of
    the above
- **In this repo**: `projects/01-xray/STAGES.md` (Stage 00 contract),
  `projects/01-xray/tests/harness.zig` (`SinkWriter`), `projects/01-xray/tests/runner.zig`
  (a custom test runner using `std.process.Init.Minimal`), and `quest` (the Docker
  invocation).
