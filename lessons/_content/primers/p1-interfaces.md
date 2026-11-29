---
id: primers/p1
title: Interfaces in Zig
slug: interfaces
estimated_time: 22 min
concepts:
  - tagged unions
  - anytype
  - vtables & *anyopaque
  - "@fieldParentPtr"
  - std.Io.Writer
  - std.Io
used_in_stages:
  - 01-xray/00
  - 01-xray/01
  - 01-xray/03
  - 01-xray/07
  - 01-xray/08
---

# Interfaces in Zig

Zig has no `interface` keyword, no `trait`, no `impl`. It does have interfaces, though: `std.mem.Allocator` is one, `std.Io.Writer` is one, `std.Io` is one, and so is the little `Observer` struct in your `ring.zig`. They're made from ordinary language parts, and once you can see how those parts fit together you can build your own on purpose.

This primer covers the three basic patterns (tagged unions, `anytype` and fat pointers with a vtable), then `@fieldParentPtr`, then the 0.15/0.16 design of `std.Io.Writer`, which puts the buffer inside the interface. That design is what makes `flush()` matter, and it's also why one innocent-looking copy can break everything.

Every snippet comes from `examples/p1_interfaces.zig`. Run it yourself:

```sh
cd lessons/_content/primers/examples
zig test p1_interfaces.zig
```

## TL;DR

- **Tagged union**: a closed set of implementations, dispatched with `switch`. The compiler checks that every case is handled. Choose it when you own all the variants.
- **`anytype`**: static duck typing. Each concrete type gets its own copy of the function, and every call is direct and inlinable. Choose it for speed when generic code is fine everywhere it spreads.
- **Fat pointer + vtable** (`ptr: *anyopaque` + `vtable: *const VTable`): one runtime type stands for many implementations. This is the `std.mem.Allocator` shape.
- **Interface in the buffer** (`std.Io.Writer`): the vtable *and the buffer* live in the interface struct, and the implementation embeds it as a field. The hot path (copying into the buffer) never makes a virtual call. In exchange, the interface **must not be copied**: always use `&thing.interface`.
- `@fieldParentPtr("field", ptr)` takes you from a pointer to a field back to the struct that contains it. It's how a `drain` callback finds its own state.

## Pattern 1: the tagged union

If you know every implementation up front, you don't need anything fancy. A `union(enum)` plus a `switch` gives you dispatch, and the compiler refuses to build until every variant is handled.

```zig
// examples/p1_interfaces.zig
const Sink = union(enum) {
    discard,
    count: usize,
    capture: *std.ArrayList(u8),

    fn write(self: *Sink, gpa: std.mem.Allocator, bytes: []const u8) !void {
        switch (self.*) {
            .discard => {},
            .count => |*n| n.* += bytes.len,
            .capture => |list| try list.appendSlice(gpa, bytes),
        }
    }
};
```

Add a fourth variant and every `switch` that forgot it becomes a compile error. A vtable never gives you that.

When all the payloads share a method name, `inline else` produces one prong per tag, each with the payload's concrete type:

```zig
// examples/p1_interfaces.zig
fn name(self: Shape) []const u8 {
    return switch (self) {
        inline else => |_, tag| @tagName(tag),
    };
}
```

**Costs:** the union is as large as its largest variant plus the tag. Nobody outside your module can add a variant. Dispatch is a jump table, which is very cheap.

> [!INSIGHT]
> You'll use a variant of this idea in stages 06 and 07. The op enum packed into `user_data` (`encode(.recv, conn)`) is a tagged union stretched across the kernel boundary. The tag is the low 8 bits, the payload is the connection index, and `handle()` is the `switch`.

## Pattern 2: `anytype`, or duck typing at compile time

```zig
// examples/p1_interfaces.zig
fn shout(w: anytype, msg: []const u8) !void {
    // Any type with a `writeAll([]const u8) !void` method works. The compiler
    // stamps out one copy of `shout` per distinct type of `w`.
    for (msg) |c| try w.writeAll(&.{std.ascii.toUpper(c)});
    try w.writeAll("!");
}
```

`shout(&tape, "hi")` and `shout(&io_writer, "hi")` both work, even though `Tape` and `std.Io.Writer` have nothing in common except a method called `writeAll`. This is the closest thing Zig has to C++ templates or Rust generics, minus the declared bound.

The missing bound is the weak spot. Pass something without `writeAll` and the error points at the call *inside* `shout`, possibly ten frames deep. A two-line comptime check moves the error up to the API boundary:

```zig
// examples/p1_interfaces.zig
fn requireWriteAll(comptime T: type) void {
    const Child = switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
    const ok = switch (@typeInfo(Child)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(Child, "writeAll"),
        else => false,
    };
    if (!ok) @compileError(@typeName(T) ++ " has no writeAll method");
}

fn shoutChecked(w: anytype, msg: []const u8) !void {
    comptime requireWriteAll(@TypeOf(w));
    return shout(w, msg);
}
```

`shoutChecked(42, "x")` now fails with `error: comptime_int has no writeAll method`, right where you called it.

**Costs:** one machine-code copy per type (code bloat), and generic-ness spreads: any function that stores or passes along an `anytype` value has to be generic too. You also can't put two different `anytype` things in one array. In return, every call is direct, so it inlines and optimizes as if you'd written it by hand.

> [!NOTE]
> Before 0.15, `std.io.Writer` *was* an `anytype` world: `GenericWriter(Context, Error, writeFn)` gave every stream its own type, and functions accepted `writer: anytype`. That's why old code is full of `anytype` writers, and part of why the standard library moved away from them.

## Pattern 3: the fat pointer and its vtable

When you need one runtime type that can be any of many implementations (several kinds in one array, a struct field, a value that crosses a non-generic API), you erase the concrete type:

```diagram
 Listener (2 words, passed by value)              Counter (lives elsewhere)
┌──────────────────────┐                         ┌──────────────┐
│ ptr:    *anyopaque ──┼────────────────────────▶│ n: u64       │
│ vtable: *const VTable┼──┐                      └──────────────┘
└──────────────────────┘  │   VTable for Counter (static, read-only, one per type)
                          └─▶┌──────────────────────────────────────┐
                             │ onEvent: *const fn(*anyopaque, u32)  │──▶ casts ptr back to
                             └──────────────────────────────────────┘    *Counter and calls
                                                                         Counter.onEvent
```

```zig
// examples/p1_interfaces.zig
const Listener = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        onEvent: *const fn (ptr: *anyopaque, code: u32) void,
    };

    fn onEvent(self: Listener, code: u32) void {
        self.vtable.onEvent(self.ptr, code);
    }

    /// Build a Listener from any `*T` where T has `fn onEvent(*T, u32) void`.
    /// The vtable is a comptime constant: one per T, in read-only memory.
    fn init(pointer: anytype) Listener {
        const P = @TypeOf(pointer);
        const T = @typeInfo(P).pointer.child;
        const gen = struct {
            fn onEventErased(ptr: *anyopaque, code: u32) void {
                const self: P = @ptrCast(@alignCast(ptr));
                T.onEvent(self, code);
            }
            const vtable: VTable = .{ .onEvent = onEventErased };
        };
        return .{ .ptr = pointer, .vtable = &gen.vtable };
    }
};
```

There are three things in there worth slowing down for:

1. **`*anyopaque`** is "a pointer to something, type unknown". Any single-item pointer coerces to it implicitly. Getting the type back takes `@ptrCast` (change the pointee type) plus `@alignCast` (`anyopaque` has alignment 1, so you have to assert the real alignment). Primer P3 covers both in depth.
2. **The trampoline** `onEventErased` has the erased signature the vtable needs and forwards to the typed method. `init` uses `anytype` *once*, at construction, to generate it. After that everything is non-generic.
3. **`&gen.vtable`** points at a comptime-known constant. Because the `gen` struct is created per `P`, each implementation type gets exactly one vtable, stored in read-only data. No allocation, nothing to free.

Now different types can sit side by side:

```zig
// examples/p1_interfaces.zig
var c: Counter = .{};
var m: MaxTracker = .{};
const listeners = [_]Listener{ .init(&c), .init(&m) };
for ([_]u32{ 3, 9, 4 }) |code| {
    for (listeners) |l| l.onEvent(code);
}
// c.n == 3, m.max == 9
```

### `std.mem.Allocator` is exactly this

Open `std/mem/Allocator.zig` and you'll find `ptr: *anyopaque` and `vtable: *const VTable` with `alloc`, `resize`, `remap` and `free`. Every allocator you've used (`FixedBufferAllocator`, `ArenaAllocator`, `DebugAllocator`, `testing.allocator`) has an `allocator()` method that returns `.{ .ptr = self, .vtable = &vtable }`:

```zig
// examples/p1_interfaces.zig
var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
const a: std.mem.Allocator = fba.allocator();
// a.ptr points at `fba`, a.vtable at FixedBufferAllocator's vtable.
try testing.expectEqual(@intFromPtr(&fba), @intFromPtr(a.ptr));
```

This is why `Allocator` is passed **by value**: it's two words, and copying it copies the *pointer* to the state, not the state itself. Keep that in mind, because the Writer below is different.

### Your `ring.Observer` is the inline-function-pointer variant

`ring.zig` ships this type:

```zig
// projects/01-xray/src/ring.zig (pre-supplied)
pub const Observer = struct {
    ctx: *anyopaque,
    on_submit: *const fn (ctx: *anyopaque, sqe: *const Sqe, now_ns: u64) void,
    on_complete: *const fn (ctx: *anyopaque, cqe: *const Cqe, now_ns: u64) void,
};
```

It's the same idea, with the function pointers stored *inline* instead of behind a shared `*const VTable`. That costs one more word per instance (three words instead of two) and saves one pointer hop per call. With two methods that's a fair trade. With `Allocator`'s four, a shared table wins. In stage 03 you'll *call* it from `flushSq`/`cqeSeen`. In stage 08 you'll *build* one in `Stats.observer()`, with the same trampoline trick as `Listener.init`: point `ctx` at `self`, cast back inside the callbacks.

Stage 07's `TickFn = *const fn (ctx: ?*anyopaque, proxy: *Proxy) void` with a separate `tick_ctx` is the C-style form: a callback plus a context pointer. Same pattern, without the struct around it.

## `@fieldParentPtr`: from a field back to its container

Here's a different problem. You have a pointer to a *field*, and you want the struct around it.

```zig
// examples/p1_interfaces.zig
const Node = struct { next: ?*Node = null };

const Job = struct {
    id: u32,
    node: Node = .{},
};

test "@fieldParentPtr recovers the container" {
    var j: Job = .{ .id = 42 };
    const n: *Node = &j.node;
    const back: *Job = @fieldParentPtr("node", n);
    try testing.expectEqual(&j, back);
}
```

```diagram
  &j ──▶ ┌─────────────┐  offset 0
         │ id: u32     │
         ├─────────────┤  @offsetOf(Job, "node")
  n  ──▶ │ node: Node  │
         └─────────────┘
  @fieldParentPtr("node", n)  ==  n - @offsetOf(Job, "node")   (as a *Job)
```

It's pointer arithmetic with the offset computed for you, plus a type change. The result type comes from the result location, here `const back: *Job`. This is the classic "intrusive" trick: the Linux kernel's `container_of`, and the way `std.DoublyLinkedList` nodes live inside your structs.

> [!GOTCHA]
> `@fieldParentPtr` trusts you. If `n` doesn't really point at the `node` field of a live `Job`, you get a pointer to garbage. There's no runtime check, and there can't be one.

You'll often see it written `@alignCast(@fieldParentPtr("writer", w))`. The cast is needed when the parent struct is more aligned than the field. The compiler can't prove the parent's alignment from the field pointer alone, and says `error: @fieldParentPtr increases pointer alignment`. Standard library code always adds `@alignCast` so it works for any parent.

## The 0.15+ design: the interface in the buffer

Now the main topic. In 0.15 the standard library replaced the `anytype` writers with **one concrete type**, `std.Io.Writer`. Here are its fields (`std/Io/Writer.zig`):

```zig
// std/Io/Writer.zig (abridged)
vtable: *const VTable,
/// If this has length zero, the writer is unbuffered, and `flush` is a no-op.
buffer: []u8,
/// In `buffer` before this are buffered bytes, after this is `undefined`.
end: usize = 0,

pub const VTable = struct {
    drain: *const fn (w: *Writer, data: []const []const u8, splat: usize) Error!usize,
    sendFile: *const fn (w: *Writer, file_reader: *File.Reader, limit: Limit) FileError!usize = unimplementedSendFile,
    flush: *const fn (w: *Writer) Error!void = defaultFlush,
    rebase: *const fn (w: *Writer, preserve: usize, capacity: usize) Error!void = defaultRebase,
};
```

Compare it with `Allocator`. There's **no `ptr: *anyopaque`**. The vtable functions receive `*Writer` itself, and the buffer state (`buffer`, `end`) belongs to the interface, not to the implementation. So how does `drain` find the implementation's own fields? **The implementation embeds the `Writer` as a field and uses `@fieldParentPtr`.**

```diagram
  CountingWriter (one struct, one allocation, wherever you put it)
 ┌───────────────────────────────────────────────────────────┐
 │ inner: *Io.Writer                                         │
 │ bytes: u64, lines: u64                                    │
 │ interface: Io.Writer ┌───────────────────────────────┐    │◀── @fieldParentPtr("interface", w)
 │                      │ vtable ─▶ { drain, flush, … } │    │
 │                      │ buffer ─▶ [8]u8 (caller's)    │    │
 │                      │ end: usize                    │    │
 │                      └───────────────────────────────┘    │
 └───────────────────────────────────────────────────────────┘
                         ▲
        w: *Io.Writer ───┘   (what generic code sees: &cw.interface)
```

### Why put the buffer in the interface?

Look at the hot path, `Writer.write`:

```zig
// std/Io/Writer.zig
pub fn write(w: *Writer, bytes: []const u8) Error!usize {
    if (w.end + bytes.len <= w.buffer.len) {
        @branchHint(.likely);
        @memcpy(w.buffer[w.end..][0..bytes.len], bytes);
        w.end += bytes.len;
        return bytes.len;
    }
    return w.vtable.drain(w, &.{bytes}, 1);
}
```

As long as there's room, a write is a bounds check and a `memcpy` into memory the interface itself describes. **No virtual call.** `print`, `writeAll`, `writeByte` and `splatByteAll` all work the same way. The vtable only comes into play when the buffer fills up (or on `flush`). So you pay for dynamic dispatch about once per *buffer-full* instead of once per call. Since `print` and friends are compiled once for `*Writer` (not once per stream type as with `anytype`), you also lose the code bloat.

The trade-offs:

| | `anytype` writer (≤0.14) | `Allocator`-style vtable | `Io.Writer` (0.15+) |
|---|---|---|---|
| Copies of `print` in your binary | one per stream type | one | one |
| Virtual call per `writeAll` | none (direct) | one | none until the buffer fills |
| Buffer owned by | each implementation | n/a | **the caller**, passed into `init` |
| Safe to copy the interface? | yes | yes (copies a pointer) | **no** |
| Inlining / devirtualization | always | only if the optimizer can see the concrete vtable | hot path inlined; `drain` usually stays indirect |

**Buffer ownership** is the other big change. *You* choose the buffer and pass it in: `Io.File.Writer.init(.stdout(), init.io, &buf)` in your `main.zig`, `.fixed(&buf)`, a stack array, whatever you like. A 0-length buffer means unbuffered. Nothing allocates behind your back, and the buffer has to outlive the writer.

> [!NOTE]
> **Devirtualization**: a call through a function pointer can become a direct call (and then get inlined) only when the optimizer can prove which function the pointer holds. If you build a `Writer` with `&.{ .drain = myDrain }` and use it in the same function, LLVM can often see through it. Once it crosses a non-inlined function boundary as `*Io.Writer`, it usually can't. The buffered design makes that matter less, because the expensive part (the indirect call) is rare.

### Writing your own: a counting writer

Let's write a writer that counts bytes and lines on their way to another writer. Here's the whole contract for `drain`:

1. Consume `buffer[0..end]` first. These bytes are already "logically written", so they don't count in the return value.
2. Then write each slice of `data` in order, with **the last slice repeated `splat` times** (this is how `splatByteAll('-', 80)` avoids building an 80-byte string).
3. Return how many bytes of `data` you consumed. Fewer than everything is allowed, since callers loop.

```zig
// examples/p1_interfaces.zig
/// Counts bytes and lines on their way to an inner writer.
const CountingWriter = struct {
    inner: *Io.Writer,
    bytes: u64 = 0,
    lines: u64 = 0,
    /// The interface. It must live *inside* this struct: drain() finds us
    /// again with @fieldParentPtr("interface", w).
    interface: Io.Writer,

    fn init(inner: *Io.Writer, buffer: []u8) CountingWriter {
        return .{
            .inner = inner,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    fn count(self: *CountingWriter, bytes: []const u8) void {
        self.bytes += bytes.len;
        self.lines += std.mem.countScalar(u8, bytes, '\n');
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *CountingWriter = @alignCast(@fieldParentPtr("interface", w));

        // 1. Whatever is buffered goes first.
        const buffered = w.buffered();
        self.count(buffered);
        try self.inner.writeAll(buffered);
        w.end = 0;

        // 2. Then each slice of `data`; the last one is repeated `splat` times.
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.count(bytes);
            try self.inner.writeAll(bytes);
            n += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            self.count(pattern);
            try self.inner.writeAll(pattern);
        }
        return n + pattern.len * splat;
    }
};
```

`.vtable = &.{ .drain = drain }` takes the address of an anonymous comptime constant, so it's static data, exactly like `gen.vtable` earlier. We leave `flush`, `rebase` and `sendFile` at their defaults: `defaultFlush` calls `drain` until `end == 0`, which is all we need.

Using it:

```zig
// examples/p1_interfaces.zig
var out_buf: [256]u8 = undefined;
var out: Io.Writer = .fixed(&out_buf);

var cbuf: [8]u8 = undefined; // tiny on purpose: forces drain() calls
var cw: CountingWriter = .init(&out, &cbuf);
const w = &cw.interface; // a POINTER to the field, never a copy

try w.print("stage {d:0>2}\n", .{3});
try w.writeAll("first light\n");
try w.splatByteAll('-', 5);
try w.writeByte('\n');
try w.flush();
// out.buffered() == "stage 03\nfirst light\n-----\n", cw.bytes == 27, cw.lines == 3
```

And here is the stage 00 lesson in four lines:

```zig
// examples/p1_interfaces.zig
try cw.interface.writeAll("hello");
try testing.expectEqual(@as(usize, 0), out.end); // nothing reached `out`
try cw.interface.flush();
try testing.expectEqualStrings("hello", out.buffered());
```

The bytes sit in *your* buffer until it fills or you flush. Stage 00's `writeReport` test uses a 64-byte buffered writer whose sink gets **nothing** if you forget `flush()`. Now you know exactly why.

> [!INSIGHT]
> Writing a function against `*Io.Writer` (like `writeBanner`, `writeParams` and `renderFrame` in this course) means it's compiled once and works with stdout, a socket, a `fixed` buffer in a test, an `Allocating` writer, or your `CountingWriter`. The test harness uses exactly this to check your output byte for byte without touching a terminal.

### Why copying the interface breaks it

`Allocator` is fine to copy because it's just pointers. `Io.Writer` *holds state* (`end`), and its `drain` relies on *where it lives*. Copy it and both properties break:

```zig
// examples/p1_interfaces.zig
var cw: CountingWriter = .init(&out, &cbuf);

var copy = cw.interface; // BUG: a copy of the interface, not a pointer
try copy.writeAll("lost?");
// The bytes went into the shared buffer, but `end` advanced only in the
// copy. The real interface still thinks it is empty:
try testing.expectEqual(@as(usize, 0), cw.interface.end);
try cw.interface.flush();
try testing.expectEqual(@as(usize, 0), out.end); // nothing delivered
```

```diagram
   cw.interface                 copy (on the stack)
  ┌──────────────┐             ┌──────────────┐
  │ buffer ──────┼──┐       ┌──┼── buffer     │   both point at the same bytes...
  │ end = 0      │  │       │  │ end = 5      │   ...but only the copy knows 5 are used
  └──────────────┘  ▼       ▼  └──────────────┘
                  ┌──────────┐
                  │ l o s t ?│ cbuf
                  └──────────┘
  If `copy` ever fills up and calls drain():
     @fieldParentPtr("interface", &copy) ─▶ "a CountingWriter around `copy`" ─▶ random stack memory
```

That second failure is illegal behaviour. In practice it means corrupted counters, a segfault, or (the worst outcome) something that seems to work. The compiler can't catch either failure, because copying a struct is always legal.

The same rule applies to the implementations you'll use. `Io.File.Writer`, `Io.Writer.Allocating`, `Io.Writer.Discarding` and `Io.Writer.Hashing` all embed a `Writer` field and find themselves with `@fieldParentPtr`. Check `Discarding.drain` in `std/Io/Writer.zig`: its first line is `const d: *Discarding = @alignCast(@fieldParentPtr("writer", w));`. So:

- The **implementation** must not move after you take `&impl.interface`. Put it in a `var` that stays put. Don't return it from a function after handing out the pointer, and don't store it in an `ArrayList` that might reallocate.
- Pass **`*Io.Writer`**, never `Io.Writer`.

> [!INSIGHT]
> Stage 07 has the same "must not move" rule, for a different reason: `Proxy.upstream` and `Proxy.tick_ts` are pointed to by in-flight SQEs, so the kernel holds raw pointers into your struct. Interface-in-buffer, intrusive lists and io_uring all trade "anything can be copied" for "zero allocations and zero indirection". Learn to spot a self-referential struct and you'll avoid a whole class of bugs.

### The ready-made writers

You'll rarely write a `drain`. `std` already provides:

```zig
// examples/p1_interfaces.zig
// Fixed: a slice, error.WriteFailed when full.
var small: [4]u8 = undefined;
var fw: Io.Writer = .fixed(&small);
try testing.expectError(error.WriteFailed, fw.writeAll("too long"));

// Allocating: grows an allocation.
var aw: Io.Writer.Allocating = .init(testing.allocator);
defer aw.deinit();
try aw.writer.print("{s}:{d}", .{ "port", 8080 });
try testing.expectEqualStrings("port:8080", aw.written());

// Discarding: counts and throws away.
var dbuf: [16]u8 = undefined;
var dw: Io.Writer.Discarding = .init(&dbuf);
try dw.writer.print("{d}", .{123456789});
try testing.expectEqual(@as(u64, 9), dw.fullCount());
```

Note that `fixed` returns a `Writer` *by value*. That's fine because `fixed` has no outer struct to find (its `drain` only touches `w.buffer`/`w.end`). Store it in a `var` and pass `&fw`.

### `Io.Reader`: the same design, reversed

`std.Io.Reader` has the same shape: `vtable`, `buffer`, plus `seek` and `end` for the unread window. The core vtable function is `stream(r, w, limit)`, which pushes bytes from the source into a writer. Reading a delimiter or peeking at N bytes happens inside the buffer without a virtual call.

```zig
// examples/p1_interfaces.zig
var r: Io.Reader = .fixed("8080,9000\n");
const first = try r.takeDelimiterExclusive(',');
try testing.expectEqualStrings("8080", first);
r.toss(1); // skip the ','
```

The same rules apply: take `&file_reader.interface`, never copy it, and don't let it move.

## `std.Io`: the biggest interface of all

In 0.16, anything that *blocks* (files, sockets, sleeping, clocks, `async`/`await`, mutexes) goes through a value of type `std.Io`. Its definition is the Allocator shape again:

```zig
// std/Io.zig
userdata: ?*anyopaque,
vtable: *const VTable,
```

The vtable is big (`async`, `await`, `concurrent`, `sleep`, `now`, file and network operations, …), and the implementations are `Io.Threaded` (a thread pool and blocking syscalls) and `Io.Evented`, which is `Io.Uring` on Linux, `Io.Kqueue` on the BSDs and `Io.Dispatch` on macOS (see the `Evented` switch in `std/Io.zig`). Your `main(init: std.process.Init)` receives one as `init.io`. In tests, `std.testing.io` is a `Threaded` instance the runner sets up:

```zig
// examples/p1_interfaces.zig
fn elapsedNs(io: Io) !i96 {
    const t0 = Io.Timestamp.now(io, .awake);
    try io.sleep(.fromMilliseconds(2), .awake);
    const t1 = Io.Timestamp.now(io, .awake);
    return t0.durationTo(t1).nanoseconds;
}

test "std.Io: userdata + vtable, passed by value" {
    const io = testing.io;
    const ns = try elapsedNs(io);
    try testing.expect(ns >= 2 * std.time.ns_per_ms);
}
```

Like `Allocator`, `Io` is passed by value, since it's just two pointers. Code written against `Io` doesn't know whether it's running on threads or on an io_uring event loop. That's the "colorless async" pitch: the *caller* picks the concurrency model by picking the implementation.

> [!NOTE]
> Project 1 deliberately avoids both `std.os.linux.IoUring` and `std.Io.Uring`: you build the ring yourself. Later, read `std/Io/Uring.zig` and you'll recognise every piece (SQ/CQ, `user_data`, the release/acquire dance from primer P4) wired up behind the `Io` vtable.

## Choosing a pattern

```diagram
            Do you control every implementation?
                 │yes                         │no
                 ▼                            ▼
          tagged union             Must different implementations share one
       (exhaustive switch)          runtime type (arrays, fields, ABI)?
                                         │no                │yes
                                         ▼                  ▼
                                     anytype        Is the hot path "append bytes"?
                                (fast, generic)        │no             │yes
                                                       ▼               ▼
                                           ptr + vtable       interface-in-the-buffer
                                         (Allocator, Io,      (Io.Writer / Io.Reader)
                                          ring.Observer)
```

## Try it

### Exercise 1: a TeeWriter

Write `TeeWriter`, an `Io.Writer` implementation that sends every byte to *two* inner writers. Then make `flush()` on the tee also flush both downstream writers (hint: override `.flush` in the vtable, and reuse `Io.Writer.defaultFlush` for your own buffer). Test it with a `.fixed` writer and an `Allocating` writer and check that they receive the same bytes.

### Answer

```zig
// examples/p1_exercises.zig
const TeeWriter = struct {
    a: *Io.Writer,
    b: *Io.Writer,
    interface: Io.Writer,

    fn init(a: *Io.Writer, b: *Io.Writer, buffer: []u8) TeeWriter {
        return .{ .a = a, .b = b, .interface = .{
            .vtable = &.{ .drain = drain, .flush = flush },
            .buffer = buffer,
        } };
    }

    fn both(self: *TeeWriter, bytes: []const u8) Io.Writer.Error!void {
        try self.a.writeAll(bytes);
        try self.b.writeAll(bytes);
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *TeeWriter = @alignCast(@fieldParentPtr("interface", w));
        try self.both(w.buffered());
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            try self.both(bytes);
            n += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| try self.both(pattern);
        return n + pattern.len * splat;
    }

    /// Flush our buffer *and* both downstream writers.
    fn flush(w: *Io.Writer) Io.Writer.Error!void {
        const self: *TeeWriter = @alignCast(@fieldParentPtr("interface", w));
        try Io.Writer.defaultFlush(w);
        try self.a.flush();
        try self.b.flush();
    }
};
```

`zig test p1_exercises.zig` runs it with a 4-byte tee buffer, a `fixed` writer and an `Allocating` writer. Without the custom `flush`, a buffered downstream writer (for example a `File.Writer` on stdout) could still be holding your bytes after `tee.flush()` returns.

### Exercise 2: how many `drain` calls?

Make a writer whose `drain` only counts its calls (and discards the data). Write ten lines with `w.print("line {d}\n", .{i})`. How many times is `drain` called with a 1024-byte buffer, before and after `flush()`? And with an empty buffer (`&.{}`)?

### Answer

With 1024 bytes: **0** calls while printing (all 70 bytes fit) and **1** on `flush()`. With an empty buffer: **30**. `print` writes the literal `"line "`, then the formatted number, then `"\n"`, and with zero capacity each of those pieces has to go through `drain`. This is the cost the buffer amortises, and it's why "unbuffered" in 0.16 really means a virtual call for every piece.

```zig
// examples/p1_exercises.zig
var unbuffered: DrainCounter = .init(&.{});
try writeTenLines(&unbuffered.interface);
try unbuffered.interface.flush();
try testing.expect(unbuffered.calls >= 30); // prints 30 on 0.16.0
```

## Pitfalls

> [!GOTCHA]
> **Copying an `Io.Writer`/`Io.Reader` out of its implementation.** `var w = file_writer.interface;` compiles and then quietly loses bytes or crashes. Always use `const w = &file_writer.interface;` and pass `*Io.Writer`.

> [!GOTCHA]
> **Moving the implementation after taking the interface pointer.** Returning a `File.Writer` from a helper *after* handing out `&fw.interface`, or keeping writers in a growable `ArrayList`, leaves `@fieldParentPtr` pointing at the old address. Build the implementation where it will live, then take the pointer.

> [!GOTCHA]
> **Forgetting `flush()`.** Buffered bytes are not written bytes. Stage 00's test sink receives nothing until you flush. `main.zig` uses `defer out.flush() catch {};` for exactly this reason. And a `flush` on *your* writer doesn't flush the writer *underneath* it unless you implement that (Exercise 1).

> [!GOTCHA]
> **Breaking the `drain` contract.** Forgetting to consume `buffer[0..end]` (and reset `end`), ignoring `splat`, or counting buffered bytes in the return value. Writes then get duplicated, dropped, or loop forever. Test any new writer with a tiny buffer (1–8 bytes) so `drain` gets exercised hard.

> [!GOTCHA]
> **`@ptrCast` without `@alignCast` from `*anyopaque`.** `anyopaque` has alignment 1. Casting to `*T` needs `@ptrCast(@alignCast(ptr))`, and the `@alignCast` is checked in Debug, which catches a wrong `ctx` early.

## Further reading

- Zig Language Reference (0.16.0): sections **Tagged union**, **Function Parameter Type Inference** (`anytype`), **@fieldParentPtr**, **@ptrCast**, **@alignCast**, **Generic Data Structures**. Online at https://ziglang.org/documentation/0.16.0/, offline via `zig std` for the std docs.
- std source (local):
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/Io/Writer.zig`: `VTable`, `write`, `defaultFlush`, `fixed`, `Discarding`, `Hashing`, `Allocating`
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/Io/Reader.zig`: the reading half, `fixed`, `takeDelimiterExclusive`
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/Io/File/Writer.zig`: a real implementation with an `interface` field
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/mem/Allocator.zig`: the classic `ptr` + `vtable`
  - `/opt/homebrew/Cellar/zig/0.16.0_1/lib/zig/std/Io.zig`: `userdata`, `VTable`, and the `Threaded`/`Evented` implementations
- Zig 0.15.1 release notes, the "Writergate" section: the motivation for the new `Io.Writer`/`Io.Reader` (https://ziglang.org/download/0.15.1/release-notes.html).
- Andrew Kelley, *Don't Forget To Flush* (Systems Distributed 2025): the talk behind the buffered-interface design.
- Loris Cro, *Zig's New Async I/O* (kristoff.it, 2025): `std.Io` as an interface, and why the caller picks the implementation.
