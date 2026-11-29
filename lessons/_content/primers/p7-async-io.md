---
id: primers/p7
title: "Async I/O in Zig 0.16: std.Io"
slug: async-io
estimated_time: "25 min"
concepts:
  - std.Io interface
  - async vs concurrent
  - Future, Group, Select
  - cancelation points
  - Threaded vs Evented backends
  - fibers over io_uring
used_in_stages:
  - 01-xray/00
  - 01-xray/02
  - 01-xray/03
  - 01-xray/04
  - 01-xray/06
  - 01-xray/08
---

# Async I/O in Zig 0.16: `std.Io`

You have already used `std.Io` without thinking about it much. In stage 00, `main` got
an `init.io`, and you passed it to `Io.File.Writer.init(.stdout(), init.io, &buf)`.
That value is the centre of Zig 0.16's whole I/O story. It does files, sockets, clocks,
randomness, mutexes, and also `async`, `await`, and `cancel`.

This primer explains what that `io` value is, how Zig got here, what `io.async` and
`io.concurrent` actually promise, how cancelation works, and which backends exist in
0.16.0, including which ones really work. At the end we open `std/Io/Uring.zig` and
find the same ring you are building in Project 1.

> [!NOTE]
> Everything here was checked against the 0.16.0 standard library source
> (`lib/zig/std/Io.zig` and `lib/zig/std/Io/*.zig`) and the examples were run with
> `zig 0.16.0` on macOS and on Linux (Docker). Line numbers refer to that release.

## TL;DR

- `std.Io` is an **interface value**, `{ userdata, vtable }`, exactly like
  `std.mem.Allocator`. Code that does I/O takes an `io: Io` parameter. The application
  picks the implementation once, in `main`.
- `io.async(f, args)` returns a `Future(R)`. It **may run `f` right away**, inline. Use it
  when overlapping is *nice to have*. `io.concurrent(f, args)` **guarantees** `f` runs
  at the same time as the caller, or fails with `error.ConcurrencyUnavailable`. Use it
  when overlapping is *required* for correctness.
- Every future must end with `future.await(io)` or `future.cancel(io)`. Both are
  idempotent, so `defer _ = f.cancel(io) catch {};` is the standard cleanup idiom.
  Cancelation shows up as `error.Canceled` at the task's next **cancelation point** (any
  `Io` call whose error set has `Canceled`).
- In 0.16.0, `Io.Threaded` (a thread pool doing blocking syscalls) is the complete,
  default backend. `Io.Evented` (fibers over io_uring, kqueue or Grand Central Dispatch)
  is **experimental**: `Io.Uring` does not even compile in 0.16.0, `Io.Kqueue` is stale,
  `Io.Dispatch` is partial.
- `Io.Uring` runs a per-thread `std.os.linux.IoUring`. That is the setup, mmap, SQE,
  submit, and reap code you are writing by hand in stages 01 to 04.

## A short history: from keywords to an interface

Zig has had async I/O twice.

**The first design (0.5 to 0.10)** made `async`, `await`, `suspend`, `resume` and
`nosuspend` language keywords. The compiler turned any function containing a suspend
point into a *stackless coroutine* (a state machine in a heap-allocated frame), and
the async-ness spread to callers automatically. You could flip a global
`io_mode = .evented` and the same std code would switch from blocking to an event loop.
It was clever. It was also hard to implement, hard to debug, and tied to the old C++
compiler (stage1). When the self-hosted compiler replaced stage1, the async feature
did not come along. From **0.11** on, Zig had no async/await at all.

**The second design (0.16)** moves async out of the language and into the standard
library. There are no keywords. In 0.16 `async` and `await` are plain identifiers:
`Io.async` is a function, `Future.await` is a method, and you can even name a struct
field `async`. Concurrency is a *capability of an `Io` value*, in the same way that
allocation is a capability of an `Allocator` value.

```diagram
 0.5 ─ 0.10                          0.11 ─ 0.15                 0.16
 ┌───────────────────────────┐   ┌───────────────────────┐   ┌──────────────────────────────┐
 │ async/await KEYWORDS      │   │ no async at all       │   │ std.Io INTERFACE             │
 │ stackless frames          │──▶│ (stage1 removed)      │──▶│ io.async / io.concurrent     │
 │ global io_mode = .evented │   │ 0.15: new Io.Writer / │   │ Future, Group, Select, Batch │
 │ inferred "async-ness"     │   │       Io.Reader       │   │ backends: Threaded, Evented  │
 └───────────────────────────┘   └───────────────────────┘   └──────────────────────────────┘
```

## `Io` is an interface you pass around

Here is the top of `std/Io.zig`, trimmed:

```zig
// lib/zig/std/Io.zig (0.16.0, excerpt)
userdata: ?*anyopaque,
vtable: *const VTable,

pub const VTable = struct {
    async: *const fn (userdata: ?*anyopaque, result: []u8, result_alignment: std.mem.Alignment,
        context: []const u8, context_alignment: std.mem.Alignment,
        start: *const fn (context: *const anyopaque, result: *anyopaque) void) ?*AnyFuture,
    concurrent: *const fn (...) ConcurrentError!*AnyFuture,
    await: *const fn (...) void,
    cancel: *const fn (...) void,
    groupAsync: ..., groupConcurrent: ..., groupAwait: ..., groupCancel: ...,
    futexWait: ..., futexWake: ...,
    operate: ..., batchAwaitAsync: ..., batchAwaitConcurrent: ..., batchCancel: ...,
    dirOpenFile: ..., fileReadPositional: ..., fileWritePositional: ...,
    now: ..., sleep: ..., random: ...,
    netListenIp: ..., netAccept: ..., netConnectIp: ..., netRead: ..., netWrite: ...,
    // ...109 function pointers in total
};
```

It is two words, a context pointer and a table of function pointers. That is the
`Allocator` shape (see the allocators primer), scaled up to every syscall-shaped thing a
program does. The doc comment at the top of the file lists the scope: file system,
networking, processes, time and sleeping, randomness, async/await/concurrent/cancel,
queues, wait groups and select, mutexes, futexes, events, conditions, and memory-mapped
files.

The convention matches allocators too:

| | Allocator | Io |
|---|---|---|
| Who chooses the implementation | the application (`main`) | the application (`main`) |
| How library code gets one | a `gpa: Allocator` parameter | an `io: Io` parameter |
| Juicy main hands you | `init.gpa`, `init.arena` | `init.io` |
| Test default | `std.testing.allocator` | `std.testing.io` |
| "Just give me one" escape hatch | `std.heap.page_allocator` | `Io.Threaded.global_single_threaded` (docs say: avoid) |

Juicy main builds it in `std/start.zig`:

```zig
// lib/zig/std/start.zig (0.16.0, excerpt from callMain)
var threaded: std.Io.Threaded = .init(gpa, .{
    .argv0 = .init(.{ .vector = args }),
    .environ = .{ .block = environ },
});
defer threaded.deinit();
// ...
return wrapMain(root.main(.{
    // ...
    .gpa = gpa,
    .io = threaded.io(),
    // ...
}));
```

So **`init.io` is an `Io.Threaded`** on every target that has threads. Its `gpa`
argument is used only to allocate future and group closures.

> [!INSIGHT]
> In Project 1 you will build the ring with raw syscalls and pass `*Ring` around. You
> will notice that your `ops.zig` helpers never touch `std.Io`. That is deliberate:
> std.Io is the *portable* layer above rings, and you are building the layer below it.
> Project 1 still uses `std.Io` for output (`std.Io.Writer`), tests use `std.testing.io`,
> and `main.zig` threads `init.io` into every writer.

## `io.async` and `Future`

Here is the signature, from `Io.zig` line 2326:

```zig
// lib/zig/std/Io.zig (0.16.0)
pub fn async(
    io: Io,
    function: anytype,
    args: std.meta.ArgsTuple(@TypeOf(function)),
) Future(@typeInfo(@TypeOf(function)).@"fn".return_type.?)
```

You pass a function and a tuple of its arguments, and you get back a `Future(R)` where
`R` is the function's return type, including its error union. `Future` is tiny:

```zig
// lib/zig/std/Io.zig (0.16.0, trimmed)
pub fn Future(Result: type) type {
    return struct {
        any_future: ?*AnyFuture,
        result: Result,

        pub fn cancel(f: *@This(), io: Io) Result { ... } // request cancel, then await
        pub fn await(f: *@This(), io: Io) Result { ... }  // block until done
    };
}
```

Look at how `async` is implemented. It is a lesson in comptime type erasure (see the
comptime primer):

```zig
// lib/zig/std/Io.zig (0.16.0, body of Io.async)
const Result = @typeInfo(@TypeOf(function)).@"fn".return_type.?;
const Args = @TypeOf(args);
const TypeErased = struct {
    fn start(context: *const anyopaque, result: *anyopaque) void {
        const args_casted: *const Args = @ptrCast(@alignCast(context));
        const result_casted: *Result = @ptrCast(@alignCast(result));
        result_casted.* = @call(.auto, function, args_casted.*);
    }
};
var future: Future(Result) = undefined;
future.any_future = io.vtable.async(
    io.userdata,
    @ptrCast(&future.result), .of(Result),
    @ptrCast(&args), .of(Args),
    TypeErased.start,
);
return future;
```

The generic layer is a dozen lines. It turns your typed function into a
`start(context, result)` thunk plus some bytes, and hands those to the vtable. The
backend copies the argument bytes, runs `start` somewhere (a pool thread, a fiber, or
right now), and the result bytes land in `future.result`.

Note the return type of `vtable.async`, which is `?*AnyFuture`. `null` means "I already
ran it, the result is filled in". In that case `await` returns `f.result` without calling
the backend at all:

```zig
// lib/zig/std/Io.zig (0.16.0)
pub fn await(f: *@This(), io: Io) Result {
    const any_future = f.any_future orelse return f.result;
    io.vtable.await(io.userdata, any_future, @ptrCast(&f.result), .of(Result));
    f.any_future = null;
    return f.result;
}
```

## `async` versus `concurrent`: the most important distinction

The doc comments are precise, so here they are verbatim:

> **`async`**: Calls `function` with `args`, such that the return value of the function
> is not guaranteed to be available until `await` is called. `function` *may* be called
> immediately, before `async` returns. This has weaker guarantees than `concurrent`,
> making more portable and reusable.

> **`concurrent`**: Calls `function` with `args`, such that the return value of the
> function is not guaranteed to be available until `await` is called, allowing the
> caller to progress while waiting for any `Io` operations. This has stronger guarantee
> than `async`, placing restrictions on what kind of `Io` implementations are supported.
> By calling `async` instead, one allows, for example, stackful single-threaded blocking
> I/O.

Put another way:

- **Asynchrony** means "these operations do not depend on each other's order". Running
  them back to back is still correct, just slower. Saving a file and fetching a URL are
  asynchronous to each other.
- **Concurrency** means "these must make progress *at the same time* or the program is
  wrong". A server task and a client task in the same process are concurrent: if the
  client runs to completion first, it waits forever for a server that has not started.

`io.async` expresses asynchrony and is infallible. A backend is allowed to just call the
function. `io.concurrent` expresses concurrency and can fail:

```zig
// lib/zig/std/Io.zig (0.16.0)
pub const ConcurrentError = error{
    /// May occur due to a temporary condition such as resource exhaustion, or
    /// to the Io implementation not supporting concurrency.
    ConcurrencyUnavailable,
};
```

You can watch both behaviours with the single-threaded `Io`, which has no concurrency
at all:

```zig
// examples/p7_semantics_test.zig (excerpt)
test "single-threaded Io: async runs inline, concurrent refuses" {
    var st: Io.Threaded = .init_single_threaded;
    const io = st.io();
    // async still works: the function simply runs before async returns.
    var f = io.async(slowAdd, .{ io, 40, 2 });
    try testing.expectEqual(@as(u32, 42), try f.await(io));
    // concurrent cannot be honoured, and says so instead of deadlocking.
    try testing.expectError(error.ConcurrencyUnavailable, io.concurrent(slowAdd, .{ io, 1, 1 }));
}
```

> [!INSIGHT]
> The `Io.Threaded` source shows that `async` really does degrade. In `Threaded.async`
> (Threaded.zig line 2074), if the future's closure cannot be allocated, or
> `busy_count >= async_limit`, or spawning a thread fails, the backend calls
> `start(context.ptr, result.ptr)` on the spot and returns `null`. The default
> `async_limit` is *CPU count minus one*. On a 4-core box, the 4th simultaneous
> `io.async` runs inline. `concurrent_limit` defaults to `.unlimited`, so `concurrent`
> keeps spawning threads.

## A working example: fetch, sleep and write at once

Here is the demo. It does three independent jobs: fetch a reply from a TCP server, sleep
200 ms, and write a file. The server is a fourth task in the same process.

```zig
// examples/p7_async_main.zig
// p7_async_main.zig: fetch + sleep + write, all in flight at once.
// Run: zig run p7_async_main.zig
const std = @import("std");
const Io = std.Io;

/// A one-shot "upstream": accept a single connection, send a canned reply.
fn upstream(io: Io, server: *Io.net.Server) !void {
    const conn = try server.accept(io);
    defer conn.close(io);
    var buf: [128]u8 = undefined;
    var w = conn.writer(io, &buf);
    try io.sleep(.fromMilliseconds(150), .awake); // pretend to be slow
    try w.interface.writeAll("HTTP/1.0 200 OK\r\n\r\nhello from upstream");
    try w.interface.flush();
}

/// "Fetch": connect, read until EOF, return the body (caller frees).
fn fetch(io: Io, gpa: std.mem.Allocator, addr: Io.net.IpAddress) ![]u8 {
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buf: [256]u8 = undefined;
    var r = stream.reader(io, &buf);
    return r.interface.allocRemaining(gpa, .limited(4096));
}

/// "Sleep": the cheapest possible I/O-bound task.
fn nap(io: Io, ms: i64) !i64 {
    try io.sleep(.fromMilliseconds(ms), .awake);
    return ms;
}

/// "Write": put a file on disk, report how many bytes landed.
fn save(io: Io, path: []const u8, data: []const u8) !usize {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    return data.len;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io; // juicy main hands us the default Io (Io.Threaded)
    const gpa = init.gpa;

    // Bind to an ephemeral loopback port; the kernel picks the number.
    const any: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any.listen(io, .{});
    defer server.deinit(io);
    const addr = server.socket.address; // now holds the real port

    const t0 = Io.Timestamp.now(io, .awake);

    // The server MUST run at the same time as the client, or the client's
    // connect/read would wait forever. That is a concurrency requirement,
    // so we ask for it explicitly with `concurrent`.
    var up = try io.concurrent(upstream, .{ io, &server });
    defer up.cancel(io) catch {};

    // These three only *benefit* from overlapping, so `async` is enough.
    var body = io.async(fetch, .{ io, gpa, addr });
    defer if (body.cancel(io)) |b| gpa.free(b) else |_| {};
    var sleeper = io.async(nap, .{ io, 200 });
    defer _ = sleeper.cancel(io) catch {};
    var writer = io.async(save, .{ io, "p7-demo.txt", "written while we waited\n" });
    defer _ = writer.cancel(io) catch {};

    const got = try body.await(io);
    const slept = try sleeper.await(io);
    const wrote = try writer.await(io);
    try up.await(io);

    const elapsed = t0.untilNow(io, .awake).toMilliseconds();
    std.debug.print("fetched: {s}\n", .{got[std.mem.indexOf(u8, got, "\r\n\r\n").? + 4 ..]});
    std.debug.print("slept:   {d}ms\n", .{slept});
    std.debug.print("wrote:   {d} bytes\n", .{wrote});
    std.debug.print("total:   {d}ms (sequential would be >= 350ms)\n", .{elapsed});

    try Io.Dir.cwd().deleteFile(io, "p7-demo.txt");
}
```

Output (macOS, Apple silicon; the Linux container prints the same apart from a
millisecond or two):

```
fetched: hello from upstream
slept:   200ms
wrote:   24 bytes
total:   204ms (sequential would be >= 350ms)
```

Things to notice:

1. **None of the task functions know they are tasks.** `fetch`, `nap` and `save` are
   ordinary functions that take `io`. You could call `fetch(io, gpa, addr)` directly and
   it would block until done. *The caller* decides whether the call overlaps other work,
   by writing `io.async(fetch, .{...})` instead of `fetch(...)`.
2. **Arguments are a tuple and are copied.** `.{ io, gpa, addr }` is copied into the
   backend's closure storage. Pointers inside the tuple (`&server`) must stay valid
   until the task finishes.
3. **The `defer ... cancel` lines run after the `await`s.** That is fine, because both
   methods are idempotent: once a future has been awaited, `cancel` just returns the
   cached result. In the `body` case the cached result is the allocated slice, which is
   why the defer frees it. If an early `try` had returned, the same defer would cancel a
   still-running fetch and free whatever it managed to return.
4. **`upstream` uses `concurrent`.** With `async` on a backend that ran it inline,
   `server.accept` would block forever waiting for a client that has not been started.

> [!NOTE]
> `std.debug.print` writes straight to stderr without going through `io`. That is fine
> for a demo. For real output, use an `Io.File.Writer` as in stage 00, and remember to
> `flush()`.

## Cancelation

Cancelation in `std.Io` is **cooperative and point-based**. From the `Future.cancel` doc
comment:

> Equivalent to `await` but places a cancelation request. This causes the task to
> receive `error.Canceled` from its next "cancelation point" (if any). A cancelation
> point is a call to a function in `Io` which can return `error.Canceled`.
>
> After cancelation of a task is requested, only the next cancelation point in that task
> will return `error.Canceled`: future points will not re-signal the cancelation. As
> such, it is usually a bug to ignore `error.Canceled`.

The error set is tiny: `pub const Cancelable = error{ Canceled };`. Almost every `Io`
function has it: `sleep`, `futexWait`, `Mutex.lock`, file and socket reads and writes,
`Group.await`. Pure computation does not.

```zig
// examples/p7_semantics_test.zig (excerpt)
fn sleepForever(io: Io) Io.Cancelable!void {
    try io.sleep(.fromSeconds(3600), .awake); // a cancelation point
    unreachable; // we never get here: the sleep returns error.Canceled
}

test "cancel interrupts a task at its next cancelation point" {
    const io = testing.io;
    const t0 = Io.Timestamp.now(io, .awake);
    var f = try io.concurrent(sleepForever, .{io});
    try io.sleep(.fromMilliseconds(10), .awake);
    try testing.expectError(error.Canceled, f.cancel(io));
    // We did not wait an hour.
    try testing.expect(t0.untilNow(io, .awake).toMilliseconds() < 1000);
}
```

How does a *blocking* `clock_nanosleep` on a pool thread get interrupted? `Io.Threaded`
installs a do-nothing handler for `SIGIO` (Threaded.zig line 1653: "This causes sending
`posix.SIG.IO` to thread to interrupt blocking syscalls, returning `posix.E.INTR`").
To cancel, it signals the worker thread with `pthread_kill` (or `tgkill` without
pthreads). The syscall returns `EINTR`, and the loop around it calls
`syscall.checkCancel()`, which turns the interruption into `error.Canceled`. A signal can
arrive just *before* the syscall starts and be missed, so `signalCanceledSyscall`
(Threaded.zig line 1264) is retried with exponential backoff starting at 1 µs. `Io.Uring`
does it differently: it submits an io_uring `ASYNC_CANCEL` for the fiber's pending SQE
(you will meet that op in Project 2).

There are three escape hatches:

| Function | What it does |
|---|---|
| `io.checkCancel()` | A pure cancelation point. Sprinkle it into long CPU-bound loops. |
| `io.recancel()` | "I caught `error.Canceled` and handled part of it. Re-arm it so the next point fires again." |
| `io.swapCancelProtection(.blocked)` | Turns off cancelation points for a critical section. Restore the old value afterwards. |

```zig
// lib/zig/std/Io.zig (0.16.0, doc example for swapCancelProtection)
const old_cancel_protect = io.swapCancelProtection(.blocked);
defer _ = io.swapCancelProtection(old_cancel_protect);
doSomeWork() catch |err| switch (err) {
    error.Canceled => unreachable,
};
```

> [!INSIGHT]
> This is the same cancelation model io_uring gives you, one layer up. In the kernel, an
> `IORING_OP_ASYNC_CANCEL` is a *request*. The target op may complete normally anyway,
> or complete with `-ECANCELED`, and you must still reap its CQE. In stage 07 you will
> see the same idea by hand: on teardown you `shutdown()` both sockets to wake the
> pending RECVs, then wait until `inflight == 0` before freeing the session. A request,
> then a wait for the in-flight work to drain.

## Many tasks: `Group`, `Select`, `Batch`

### `Io.Group`: fire and await as a whole

```zig
// examples/p7_semantics_test.zig (excerpt)
var hits: std.atomic.Value(u32) = .init(0);

fn worker(io: Io, n: u32) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(5 * n), .awake);
    _ = hits.fetchAdd(1, .monotonic);
}

test "Group: fire off N tasks, await them as a whole" {
    const io = testing.io;
    hits.store(0, .monotonic);
    var group: Io.Group = .init;
    defer group.cancel(io); // safe even after await (idempotent)
    for (0..8) |i| group.async(io, worker, .{ io, @as(u32, @intCast(i)) });
    try group.await(io);
    try testing.expectEqual(@as(u32, 8), hits.load(.monotonic));
}
```

The rules, from the source:

- Group task functions must return something that coerces to `Cancelable!void`. A
  task's `error.Canceled` is swallowed: the group is a "cancelation propagation boundary".
- `group.async(...)` returns `void` and `group.concurrent(...)` returns
  `ConcurrentError!void`. There is no per-task future.
- Each task's resources are freed **when that task returns**, so a long-lived group
  that you keep adding `concurrent` tasks to does not leak. (Think accept loop: one
  task per connection.)
- But "asynchronous tasks are not guaranteed to run until `Group.await` or
  `Group.cancel` is called". So always await or cancel a group.

### `Io.Select(U)`: wait for whichever finishes first

`Select` is a `Group` plus a queue. You give it a tagged union with one field per kind
of task. `await` hands you the first result that comes back, already wrapped in the
right tag.

```zig
// examples/p7_semantics_test.zig (excerpt)
test "Select: race two tasks, take the winner, cancel the loser" {
    const io = testing.io;
    const Race = union(enum) { fast: Io.Cancelable![]const u8, slow: Io.Cancelable!u64 };
    var buf: [2]Race = undefined;
    var sel: Io.Select(Race) = .init(io, &buf);
    defer sel.cancelDiscard();
    try sel.concurrent(.fast, fast, .{io});
    try sel.concurrent(.slow, slow, .{io});
    switch (try sel.await()) {
        .fast => |r| try testing.expectEqualStrings("fast", try r),
        .slow => return error.TestUnexpectedResult,
    }
}
```

`cancelDiscard` throws away results that are still outstanding. If the tasks can return
resources that need freeing (allocated buffers, open sockets), call `sel.cancel()` in a
loop until it returns `null`, and free each result it hands back.

### `Io.Batch` and `Io.Operation`: the SQ/CQ of std.Io

Below futures there is a lower-level API that looks a lot like a ring:

```zig
// lib/zig/std/Io.zig (0.16.0, shape of the API)
pub const Operation = union(enum) {
    file_read_streaming: FileReadStreaming,
    file_write_streaming: FileWriteStreaming,
    device_io_control: DeviceIoControl,
    net_receive: NetReceive,
    // ...
};
pub fn operate(io: Io, operation: Operation) Cancelable!Operation.Result;
pub fn operateTimeout(io: Io, operation: Operation, timeout: Timeout) OperateTimeoutError!Operation.Result;

pub const Batch = struct {
    pub fn init(storage: []Operation.Storage) Batch;               // a fixed "SQ"
    pub fn add(batch: *Batch, operation: Operation) u32;           // like getting + prepping an SQE
    pub fn awaitAsync(batch: *Batch, io: Io) Cancelable!void;      // like io_uring_enter(min_complete=1)
    pub fn awaitConcurrent(batch: *Batch, io: Io, timeout: Timeout) AwaitConcurrentError!void;
    pub fn next(batch: *Batch) ?Completion;                        // like reaping a CQE: { index, result }
    pub fn cancel(batch: *Batch, io: Io) void;
};
```

The returned `index` plays the role of `user_data`, and `Completion.result` plays the
role of `cqe.res`. On `Io.Uring`, a batch really is a set of SQEs.

## "Function coloring", and how `std.Io` sidesteps it

Bob Nystrom's 2015 essay *What Color is Your Function?* describes the problem: in many
languages an `async` function can only be awaited from another `async` function. The
"red" functions infect their callers, and the ecosystem splits into sync and async
versions of every library.

`std.Io` avoids this in three ways:

1. **No function signature changes.** `fetch` above is not "an async function". It is a
   function that does I/O through `io`. Whether a call overlaps other work is decided at
   the **call site** (`io.async(fetch, ...)` versus `fetch(...)`), not in the callee's
   type.
2. **The backend decides the mechanics.** The same `fetch` runs on a pool thread with
   blocking `connect`/`read` under `Io.Threaded`, and on a fiber that yields to an
   io_uring event loop under `Io.Uring`. The function body does not change.
3. **Libraries stay reusable.** A library that only uses `io.async` (never `concurrent`)
   works even on `init_single_threaded`, a WASI target, or an embedded `Io` you write
   yourself.

To be fair, `io: Io` is still a parameter you have to thread through, just as
`gpa: Allocator` is. A function that wants to do I/O needs to be handed an `io`. That is
an explicit dependency, though, not a color. It does not change how the function is
called, and any function can call any other function.

## The backends in 0.16.0

```diagram
                        your code: fn fetch(io: Io, ...)
                                        │
                              io.vtable.netConnectIp(...)
                                        │
        ┌───────────────────────────────┼─────────────────────────────────────┐
        ▼                               ▼                                     ▼
 ┌───────────────┐              ┌────────────────┐                ┌───────────────────────┐
 │ Io.Threaded   │              │ Io.Evented     │  = Uring on Linux, Kqueue on *BSD,     │
 │ thread pool + │              │ fibers + event │    Dispatch on Apple, void elsewhere   │
 │ blocking      │              │ loop per thread│    (and only on aarch64/x86_64/riscv64)│
 │ syscalls      │              └───────┬────────┘                └───────────────────────┘
 │ COMPLETE,     │          ┌───────────┼──────────────┐
 │ the default   │          ▼           ▼              ▼
 └───────────────┘   ┌──────────┐ ┌──────────┐  ┌────────────┐
                     │ Io.Uring │ │ Io.Kqueue│  │ Io.Dispatch│
                     │ io_uring │ │ kqueue   │  │ libdispatch│
                     └──────────┘ └──────────┘  └────────────┘
                      experimental  stale        experimental
```

### `Io.Threaded`: complete, and the default

- A pool of detached OS threads, spawned lazily, plus blocking syscalls.
- `Threaded.init(gpa, .{ .async_limit = ..., .concurrent_limit = ..., .stack_size = ... })`.
  The doc comment for `async_limit` says: "Until this limit, calls to `Io.async` when
  all threads are busy will cause a new thread to be spawned and permanently added to
  the pool. After this limit, calls to `Io.async` when all threads are busy run the
  task immediately." The default is CPU count minus one.
- `Threaded.init_single_threaded` and `Threaded.global_single_threaded`: no concurrency
  ("calls to `Io.VTable.concurrent` will fail with `error.ConcurrencyUnavailable`"), and
  cancel requests have no effect.
- This is what `init.io` (juicy main) and `std.testing.io` give you. Every example in
  this primer ran on it, on macOS and on Linux.

### `Io.Evented`: fibers over an event loop, experimental

`Io.Evented` is a type alias that picks a backend for the target OS, but only if
`Io.fiber.supported` (aarch64, riscv64, x86_64). Otherwise it is `void`.

All three evented backends use **fibers**: stackful coroutines. `std/Io/fiber.zig` has
a hand-written `contextSwitch` in inline assembly that saves and restores just `sp`,
`fp` and `pc` (`rsp`, `rbp`, `rip` on x86_64). When a fiber does I/O, it queues the
operation, switches to the scheduler's "idle" context, and is switched back to when the
completion arrives. Since each fiber has a real stack, *any* function can suspend at any
depth, with no compiler-generated state machines. That is what lets these backends run
the same uncolored code. (In `Uring.zig`, `Fiber.min_stack_size` is 60 MiB per fiber.
Most of it is address space that is never touched, but it shows the cost model is
different from a stackless state machine.)

What the 0.16.0 source actually says about each:

| Backend | Status in 0.16.0 | Evidence |
|---|---|---|
| `Io.Uring` (Linux) | **Experimental. Does not compile.** | Calling `ev.io()` on `aarch64-linux-musl` or `x86_64-linux-gnu` fails at `Uring.zig:2732` (an error-set mismatch in `dirOpenDir`). The networking entries (`netListenIp`, `netAccept`, `netConnectIp`, `netSend`, `netRead`, `netWrite`, ...) are `...Unavailable` stubs that return `error.NetworkDown`. 13 of its vtable entries are stubs. |
| `Io.Kqueue` (BSDs) | **Stale.** | Its `io()` fills vtable fields that no longer exist (`fileWriteStreaming`), so it fails to compile. 56 lines carry `TODO` markers, many of them `@panic("TODO")`. |
| `Io.Dispatch` (macOS etc.) | **Experimental.** | `ev.io()` compiles and simple sleeps run, but `deinit` fails to compile in 0.16.0 (it passes an array pointer instead of a slice to `Allocator.free`), and 15 entries, all of networking, are `...Unavailable` stubs. |

> [!GOTCHA]
> Do not build anything on `Io.Evented` in 0.16.0. It is there to read and to track. The
> *interface* is stable enough to code against today, and that is the point: write your
> code against `Io`, run it on `Io.Threaded` now, and swap the backend when the evented
> ones mature, without touching the code.

## You are building what is under this

Now the payoff. `Io.Uring` does not talk to the kernel directly. Each scheduler thread
owns a `std.os.linux.IoUring` (the std ring, which Project 1 bans for you). Read these
side by side with your stages:

| Your stage | What you write | Where std does the same |
|---|---|---|
| 01 Hello, ring fd | `sys.setup` → `io_uring_setup` | `os/linux/IoUring.zig:39` `init_params`: checks power-of-two entries, calls `linux.io_uring_setup(entries, p)` at line 51, maps errno to errors |
| 02 Mapping the rings | `mmapShared` SQ/CQ ring + SQE array | `IoUring.zig:1523` `SubmissionQueue.init`: asserts `IORING_FEAT_SINGLE_MMAP`, one `posix.mmap(... .SHARED, .POPULATE ..., IORING_OFF_SQ_RING)` sized `max(sq ring, cq ring)`, a second one at `IORING_OFF_SQES` |
| 03 First light | get SQE, publish tail with **release**, reap with **acquire** | `IoUring.zig:139` `get_sqe`; `:221` `flush_sq` copies indices into the SQ array, then `@atomicStore(u32, self.sq.tail, tail, .release)`; `:266` `cq_ready` uses `@atomicLoad(.acquire)` |
| 04 Batching & pressure | SQ full → submit and retry | `Io/Uring.zig:128` `Thread.enqueue`: `get_sqe() catch { thread.submit(); continue; }` |
| 04 | `submitAndWait(1)`, bulk reap | `Io/Uring.zig:1147` `idle`: `submit_and_wait(1)`, then `copy_cqes` into a 256-entry stack buffer |
| 06 Echo on the ring | encode state in `user_data` | `Io/Uring.zig:1093` `Completion.Userdata`: small enum values for special events, otherwise a **`*Fiber` pointer** with tag bits in the low 2 bits (see the bits primer) |
| 08 X-Ray vision | `prepTimeout` | `Io/Uring.zig:4849` `sleep`: fills a `.TIMEOUT` SQE with `addr = @intFromPtr(&timespec)`, `len = 1`, `user_data = @intFromPtr(fiber)`, then `ev.yield(...)` |

The main thread's ring is created with
`IORING_SETUP_COOP_TASKRUN | IORING_SETUP_SINGLE_ISSUER` and a default of just
`1 << 3 = 8` entries (`InitOptions.log2_ring_entries = 3`). Worker threads attach to the
main ring's async backend with `IORING_SETUP_ATTACH_WQ`.

Here is what a single `io.sleep` looks like on that backend:

```diagram
 fiber F (your code)                 thread's idle loop                    kernel
 ───────────────────                 ──────────────────                    ──────
 io.sleep(100ms)
   │ sqe = enqueue()   ── TIMEOUT, user_data = @intFromPtr(F) ──▶ SQ ring
   │ yield(): contextSwitch ───────▶ run other ready fibers
   ┆  (F is parked, its stack intact)  submit_and_wait(1) ────────────────▶ io_uring_enter
   ┆                                                                        ...100ms...
   ┆                                 copy_cqes() ◀──────────────────────── CQE{user_data=F,
   ┆                                 low 2 bits == 0b00 → it's a *Fiber          res=-ETIME}
   ┆                                 F.result = {res, flags}; mark F ready
   │ ◀───────────── contextSwitch ── yield(F)
 sleep returns
```

> [!INSIGHT]
> Your Project 1 proxy is a hand-rolled, single-threaded version of this loop. Where
> `Io.Uring` stores a `*Fiber` in `user_data` and *resumes a stack*, your proxy stores
> `(session, op)` and *calls `handle()`*, a state machine. Fibers buy you straight-line
> code. State machines buy you zero stacks and total control over every SQE. You are
> learning the second one first, so the first one is no longer magic.

## Try it

### Exercise 1: a deadline

Write `lookupWithTimeout(io, work_ms, limit_ms) !u32` that runs
`slowLookup(io, work_ms)` (sleep, then return 42) but gives up with `error.Timeout` if it
takes longer than `limit_ms`. The loser must be canceled before the function returns.
Hint: `Io.Select` with two fields.

### Answer

```zig
// examples/p7_exercises_test.zig (excerpt)
fn slowLookup(io: Io, ms: i64) Io.Cancelable!u32 {
    try io.sleep(.fromMilliseconds(ms), .awake);
    return 42;
}

fn deadline(io: Io, ms: i64) Io.Cancelable!void {
    try io.sleep(.fromMilliseconds(ms), .awake);
}

const Outcome = union(enum) {
    value: Io.Cancelable!u32,
    timeout: Io.Cancelable!void,
};

/// Exercise 1: run `slowLookup` with a time limit. Whoever finishes first
/// wins; the loser is canceled before we return.
fn lookupWithTimeout(io: Io, work_ms: i64, limit_ms: i64) !u32 {
    var buf: [2]Outcome = undefined;
    var sel: Io.Select(Outcome) = .init(io, &buf);
    defer sel.cancelDiscard();
    try sel.concurrent(.value, slowLookup, .{ io, work_ms });
    try sel.concurrent(.timeout, deadline, .{ io, limit_ms });
    return switch (try sel.await()) {
        .value => |v| try v,
        .timeout => error.Timeout,
    };
}
```

We use `concurrent`, not `async`: a deadline that might run inline *after* the work is
not a deadline. `cancelDiscard` in the `defer` cancels whichever task is still running
and waits for it. The test checks that a 10 s lookup with a 20 ms limit returns in well
under a second. For single operations, also look at `io.operateTimeout` and the
`timeout` field of `IpAddress.ConnectOptions`.

### Exercise 2: predict the deadlock

In `p7_async_main.zig`, change `io.concurrent(upstream, ...)` to `io.async(upstream, ...)`
and run the program with `var st: Io.Threaded = .init_single_threaded; const io = st.io();`
instead of `init.io`. What happens, and why does the original version fail *loudly*
instead?

### Answer

With `init_single_threaded`, `async_limit` is `.nothing`, so `io.async(upstream, ...)`
calls `upstream` **inline**. `upstream` blocks in `server.accept`, waiting for a client,
but the client (`fetch`) is only started after `async` returns, which never happens. The
program hangs. The original code asks for `io.concurrent`, which
`init_single_threaded` cannot provide, so `try io.concurrent(...)` returns
`error.ConcurrencyUnavailable` straight away and `main` exits with that error. The rule:
**if correctness needs overlap, say so with `concurrent`**, and you get an error instead
of a hang.

## Pitfalls

> [!GOTCHA]
> **Forgetting to await or cancel a future.** A `Future` holds backend resources (on
> `Threaded`, a heap-allocated closure, and possibly a thread that is still running).
> Dropping it on the floor leaks them, and the task may still be writing into memory you
> are about to free. Pair every `io.async`/`io.concurrent` with
> `defer _ = f.cancel(io) catch {};`, or with an explicit `await` on every path.

> [!GOTCHA]
> **Futures are not thread-safe and must not move.** `await` and `cancel` are
> "Idempotent. Not threadsafe." Await a future from the task that created it. The future
> also holds `result` inline, and the backend writes there, so do not copy a `Future`
> while it is pending.

> [!GOTCHA]
> **Swallowing `error.Canceled`.** Cancelation is delivered *once*. If you
> `catch {}` it and keep going, your task never learns that it was canceled, and the
> canceler waits until the task finishes on its own. Propagate it with `try`, or call
> `io.recancel()` after handling it.

> [!GOTCHA]
> **Argument lifetimes.** The `args` tuple is copied, but what its pointers point at is
> not. `io.async(f, .{ io, &local_buf })` is fine only if `local_buf` outlives the task,
> that is, until you await. Returning from the function that owns `local_buf` first is
> a use-after-free.

> [!GOTCHA]
> **Expecting `async` to be parallel.** On a 2-core machine `async_limit` is 1, so the
> second simultaneous `io.async` runs inline. If your timing test assumes everything
> overlaps, it will be flaky on CI. Use `concurrent` when you *measure* or *depend on*
> overlap.

> [!GOTCHA]
> **Reaching for `Io.Evented` or `Io.Uring` in 0.16.0.** As shown above, they do not
> compile or have stubbed networking. And in Project 1, `std.os.linux.IoUring` is off
> limits anyway: you are building it.

## Further reading

- **Source, 0.16.0** (`zig env` prints `std_dir`; on Homebrew it is
  `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/`):
  - `Io.zig`: `VTable` (line 51), `Batch` (474), `Cancelable` (704), `Future` (1176),
    `Group` (1218), `recancel`/`CancelProtection`/`checkCancel` (1310 to 1356), `Select`
    (1367), `Queue` (2184), `async` (2326), `concurrent` (2365), `sleep` (2397).
  - `Io/Threaded.zig`: `InitOptions` (1573), `init` (1607), `init_single_threaded`
    (1674), `async` (2074), `concurrent` (2130).
  - `Io/Uring.zig`: `Thread.enqueue` (128), `Fiber` (149), `io()` vtable (664),
    `init` (814), `Completion.Userdata` (1093), `idle` (1147), `sleep` (4849).
  - `Io/fiber.zig`: `supported` and `contextSwitch`.
  - `Io/Kqueue.zig`, `Io/Dispatch.zig`: the other evented backends.
  - `Io/net.zig`: `IpAddress.listen`/`connect`, `Server.accept`, `Stream.reader`/`writer`.
  - `os/linux/IoUring.zig`: `init_params`, `SubmissionQueue.init`, `get_sqe`,
    `flush_sq`, `submit_and_wait`, `copy_cqes`.
  - `start.zig`: `callMain`, where juicy main builds `init.io`.
- Loris Cro, *Zig's New Async I/O* (kristoff.it blog, 2025): the design rationale,
  including the asynchrony vs concurrency distinction.
- Loris Cro, *What is Zig's "Colorblind" Async/Await?* (kristoff.it blog, 2020): the
  *old* keyword-based design, useful for contrast.
- Bob Nystrom, *What Color is Your Function?* (journal.stuffwithstuff.com, 2015).
- The Zig 0.16.0 release notes (ziglang.org/download/0.16.0/release-notes.html), for
  the std.Io and juicy main sections.
- `man 2 io_uring_enter`, `man 3 io_uring_prep_cancel`: the kernel side of cancelation,
  which is coming in Project 2.
