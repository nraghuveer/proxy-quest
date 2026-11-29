---
id: primers/p6
title: "Allocators in depth"
slug: allocators
estimated_time: "22 min"
concepts:
  - std.mem.Allocator vtable
  - DebugAllocator and leak checks
  - arenas and fixed buffers
  - std.mem.Alignment
  - mmap'd regions
  - writing your own allocator
used_in_stages:
  - 01-xray/00
  - 01-xray/02
  - 01-xray/05
  - 01-xray/06
  - 01-xray/07
  - 01-xray/08
---

# Allocators in depth

Zig has no hidden heap. Every function that allocates takes an `Allocator`, and every
allocation has an owner who frees it. You have already met this in stage 00:
`parsePorts(gpa, csv)` builds an unmanaged `ArrayList`, uses `errdefer` to clean up on
failure, and returns `toOwnedSlice(gpa)`. The tests use `std.testing.allocator`, so a
missing `errdefer` shows up as a leak.

This primer opens the box: what an `Allocator` actually is (two words and four function
pointers), which allocators std ships in 0.16 and when to use each, how alignment works
(you need 4096-byte buffers for O_DIRECT in stage 05), why the mmap'd ring regions in
stage 02 are *not* allocator memory, and how to write your own allocator in about 40
lines.

## TL;DR

- `std.mem.Allocator` is `{ ptr: *anyopaque, vtable: *const VTable }`. The vtable has
  exactly four entries in 0.16: **`alloc`, `resize`, `remap`, `free`**, each taking a
  `std.mem.Alignment` and a return address.
- `GeneralPurposeAllocator` is gone. Its successor is **`std.heap.DebugAllocator(config)`**
  (leak checks, double-free detection). For release builds there is
  `std.heap.smp_allocator`. Juicy main picks for you: `init.gpa` is a DebugAllocator in
  Debug builds, and `init.arena` is an `ArenaAllocator` over `page_allocator` for
  process-lifetime data.
- `ArenaAllocator` means "free everything at once". `FixedBufferAllocator` is a bump
  allocator over a buffer you own. `page_allocator` is one mmap per allocation.
  `std.testing.allocator` fails your test on leaks.
- `alignedAlloc(T, alignment, n)` takes a **comptime `?std.mem.Alignment`**, for example
  `gpa.alignedAlloc(u8, .fromByteUnits(4096), len)`. The alignment is part of the
  returned slice type, and `free` reads it back from there.
- Memory from `mmap` (the ring regions, typed `[]align(std.heap.page_size_min) u8`) is a
  *region*, not an allocation. Release it with `munmap`, never with `allocator.free`.

## The interface: two words and four functions

```zig
// lib/zig/std/mem/Allocator.zig (0.16.0, doc comments trimmed)
ptr: *anyopaque,
vtable: *const VTable,

pub const VTable = struct {
    alloc:  *const fn (*anyopaque, len: usize, alignment: Alignment, ret_addr: usize) ?[*]u8,
    resize: *const fn (*anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) bool,
    remap:  *const fn (*anyopaque, memory: []u8, alignment: Alignment, new_len: usize, ret_addr: usize) ?[*]u8,
    free:   *const fn (*anyopaque, memory: []u8, alignment: Alignment, ret_addr: usize) void,
};
```

The test in `examples/p6_allocators_test.zig` pins this down, so if a future Zig changes
the vtable, the test breaks first:

```zig
// examples/p6_allocators_test.zig (excerpt)
test "Allocator is {ptr, vtable} and the vtable has four entries" {
    try testing.expectEqual(2 * @sizeOf(usize), @sizeOf(Allocator));
    const names = comptime blk: {
        const fields = @typeInfo(Allocator.VTable).@"struct".fields;
        var out: [fields.len][]const u8 = undefined;
        for (fields, &out) |f, *o| o.* = f.name;
        break :blk out;
    };
    try testing.expectEqual(4, names.len);
    inline for (.{ "alloc", "resize", "remap", "free" }, names) |want, got|
        try testing.expectEqualStrings(want, got);
}
```

What each entry promises, paraphrasing the doc comments:

| Entry | Contract |
|---|---|
| `alloc` | Return `len` bytes at `alignment`, or `null` (which becomes `error.OutOfMemory` one layer up). |
| `resize` | Grow or shrink **in place**. `true` means the same address now has `new_len` bytes. `false` means "can't without moving". |
| `remap` | Grow or shrink, **moving allowed**. Non-null means done (maybe at a new address). `null` means "the best I could do is alloc+copy+free, so you do it": the caller copies more efficiently. Added in 0.14. |
| `free` | Release. `memory.len` and `alignment` **must match** what the allocation was made with. |

The bytes-only vtable is wrapped by typed, friendly methods on `Allocator`: `create(T)`
and `destroy(ptr)`, `alloc(T, n)` and `free(slice)`, `alignedAlloc`, `realloc`, `dupe`,
`resize`, `remap`. Two details of `free` worth knowing:

```zig
// lib/zig/std/mem/Allocator.zig (0.16.0)
pub fn free(self: Allocator, memory: anytype) void {
    const slice_info = @typeInfo(@TypeOf(memory)).pointer;
    comptime assert(slice_info.size == .slice);
    const bytes: []u8 = @ptrCast(@constCast(mem.absorbSentinel(memory)));
    if (bytes.len == 0) return;
    @memset(bytes, undefined);
    self.rawFree(bytes, .fromByteUnits(slice_info.alignment orelse @alignOf(slice_info.child)), @returnAddress());
}
```

1. The **alignment comes from the slice's type**. If you allocate with
   `alignedAlloc(u8, .fromByteUnits(4096), n)` and then `@alignCast` or coerce the result
   down to a plain `[]u8` before freeing, `free` passes the wrong alignment. That is
   illegal behaviour. DebugAllocator catches it and logs "Allocation alignment 4096 does
   not match free alignment 1".
2. `@memset(bytes, undefined)`: in safe builds freed memory is filled with `0xAA`, so a
   use-after-free reads obvious garbage instead of plausible stale data.

> [!INSIGHT]
> `Allocator` and `std.Io` (see the std.Io primer) are the same pattern: a context
> pointer plus a vtable, passed explicitly, with the implementation chosen once by the
> application. Once you can read one, you can read the other. Writing your own of either
> is "fill in the vtable".

## The allocators std ships (0.16)

```diagram
                         ┌─────────────────────────┐
  your code ──Allocator──▶ DebugAllocator / smp /   │  general purpose: any size, any order
                         │ c_allocator             │
                         └────────────┬────────────┘
                                      │ backs
  ┌──────────────────┐   ┌────────────▼────────────┐   ┌───────────────────────────┐
  │ ArenaAllocator   │──▶│ page_allocator          │◀──│ (DebugAllocator's pages)  │
  │ free all at once │   │ mmap/munmap per request │   └───────────────────────────┘
  └──────────────────┘   └─────────────────────────┘
  ┌──────────────────┐   ┌─────────────────────────┐
  │ FixedBufferAlloc │   │ StackFallbackAllocator  │   no OS at all / try the stack first
  │ bump in a buffer │   │ (stackFallback(N, a))   │
  └──────────────────┘   └─────────────────────────┘
```

### `DebugAllocator`: the one you want while developing

`std.heap.DebugAllocator(config)` replaced `GeneralPurposeAllocator` (renamed in 0.14,
and in 0.16 the old name no longer exists). It records stack traces per allocation and
detects leaks, double frees, and wrong-size or wrong-alignment frees. Configuration lives
in `std.heap.DebugAllocatorConfig`: `stack_trace_frames`, `enable_memory_limit`,
`safety`, `thread_safe`, `never_unmap`, `retain_metadata`, `verbose_log`, and a few more.

```zig
// examples/p6_allocators_test.zig (excerpt)
test "DebugAllocator by hand: deinit reports .ok or .leak" {
    var debug: std.heap.DebugAllocator(.{}) = .init;
    const gpa = debug.allocator();
    const p = try gpa.create(u64);
    gpa.destroy(p);
    try testing.expectEqual(std.heap.Check.ok, debug.deinit());
}
```

### `std.testing.allocator`: leak detection in every test

`std.testing.allocator` is a DebugAllocator with 10-frame stack traces. After each test
the runner checks it for leaks. This is the function from the example file:

```zig
// examples/p6_allocators_test.zig (excerpt)
/// Caller owns the result. Note the errdefer: without it, a failed second
/// allocation would leak the first.
fn joinWords(gpa: Allocator, a: []const u8, b: []const u8) ![]u8 {
    const tmp = try gpa.alloc(u8, a.len + 1);
    errdefer gpa.free(tmp);
    @memcpy(tmp[0..a.len], a);
    tmp[a.len] = ' ';
    const out = try gpa.alloc(u8, a.len + 1 + b.len);
    @memcpy(out[0 .. a.len + 1], tmp);
    @memcpy(out[a.len + 1 ..], b);
    gpa.free(tmp);
    return out;
}

test "testing.allocator: free what you allocate" {
    const s = try joinWords(testing.allocator, "proxy", "quest");
    defer testing.allocator.free(s); // delete this line and the test fails with a leak report
    try testing.expectEqualStrings("proxy quest", s);
}
```

The happy path never exercises the `errdefer`. `std.testing.checkAllAllocationFailures`
does: it runs your function once to count allocations, then once more per allocation
with that allocation forced to fail, checking for leaks each time:

```zig
// examples/p6_allocators_test.zig (excerpt)
fn joinWordsTest(gpa: Allocator) !void {
    const s = try joinWords(gpa, "ring", "fd");
    gpa.free(s);
}

test "checkAllAllocationFailures: make every allocation fail, one at a time" {
    // Runs joinWordsTest once per allocation, failing the Nth one, and
    // reports a leak if any error path forgets to clean up.
    try testing.checkAllAllocationFailures(testing.allocator, joinWordsTest, .{});
}
```

Delete the `errdefer` line and the test fails, pointing at the allocation that leaked:

```
[DebugAllocator] (err): memory address 0x104a00000 leaked:
.../leak.zig:36:30: 0x104880af3 in joinWords (test)
.../leak.zig:50:28: 0x104880e33 in joinWordsTest (test)
...
FAIL (MemoryLeakDetected)
```

That is exactly the stage 00 gotcha ("a missing `errdefer` shows up as a leak"), and
`checkAllAllocationFailures` is how you prove your error paths without waiting for a
real OOM.

### `init.gpa` and `init.arena` from juicy main

```zig
// lib/zig/std/start.zig (0.16.0, callMain, trimmed)
const gpa = if (use_debug_allocator)
    debug_allocator.allocator()
else if (builtin.link_libc)
    std.heap.c_allocator
else if (is_wasm)
    std.heap.wasm_allocator
else if (!builtin.single_threaded)
    std.heap.smp_allocator
else
    comptime unreachable;

defer if (use_debug_allocator) {
    _ = debug_allocator.deinit(); // Leaks do not affect return code.
};

const arena_backing_allocator = if (is_wasm) gpa else std.heap.page_allocator;
var arena_allocator = std.heap.ArenaAllocator.init(arena_backing_allocator);
defer arena_allocator.deinit();
```

`use_debug_allocator` is true in Debug builds (and in ReleaseSafe without libc). So
`init.gpa` reports leaks to stderr when `main` returns, though the exit code is not
affected. Use the two like this:

```zig
// examples/p6_juicy_main.zig
// p6_juicy_main.zig: the two allocators juicy main gives you.
// Run: zig run p6_juicy_main.zig -- alpha beta gamma
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    // init.arena: lives as long as the process. Never free; perfect for argv,
    // config, anything you parse once at startup.
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // init.gpa: a general-purpose allocator. In Debug builds it is a
    // DebugAllocator, so leaks are reported when main returns.
    const gpa = init.gpa;
    var upper: std.ArrayList(u8) = .empty;
    defer upper.deinit(gpa);
    for (args[1..]) |a| {
        for (a) |c| try upper.append(gpa, std.ascii.toUpper(c));
        try upper.append(gpa, ' ');
    }

    var buf: [256]u8 = undefined;
    var out: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    try out.interface.print("{d} args -> {s}\n", .{ args.len - 1, upper.items });
    try out.interface.flush();
}
```

```
$ zig run p6_juicy_main.zig -- alpha beta gamma
3 args -> ALPHA BETA GAMMA
```

Remove `defer upper.deinit(gpa);` and the program still prints the same line, followed by
`error(DebugAllocator): memory address 0x... leaked:` and a stack trace into
`array_list.zig`. That is the same `main.zig` pattern the `xray` CLI uses: args from the
arena, everything with a real lifetime from `init.gpa`.

### `ArenaAllocator`: many allocations, one free

An arena grabs big chunks from a child allocator and bumps through them. `free` of an
individual allocation only reclaims it if it was the most recent one. Everything else
waits for `deinit` or `reset`. The 0.16 doc comment adds that the arena is thread-safe
when its child allocator is.

The proxy-shaped use is **per-request scratch memory**. Allocate freely while handling
one request, then reset, keeping the capacity so the next request does not touch the
backing allocator at all:

```zig
// examples/p6_allocators_test.zig (excerpt)
test "arena: per-request scratch memory with retain_capacity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    for (0..100) |req| {
        // Everything a "request" needs, allocated without individual frees.
        const a = arena.allocator();
        const header = try std.fmt.allocPrint(a, "GET /item/{d} HTTP/1.1", .{req});
        const body = try a.alloc(u8, 1024);
        @memset(body, 'x');
        try testing.expect(header.len > 0);
        // Throw it all away, but keep the memory for the next request.
        _ = arena.reset(.retain_capacity);
    }
    try testing.expect(arena.queryCapacity() >= 1024);
}
```

`reset` takes a `ResetMode`: `.free_all`, `.retain_capacity`, or
`.retain_with_limit = n`. It returns `false` if pre-heating failed, which is harmless:
the arena still works.

### `FixedBufferAllocator`: no OS at all

```zig
// examples/p6_allocators_test.zig (excerpt)
test "FixedBufferAllocator: no heap at all" {
    var backing: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    const a = fba.allocator();

    const x = try a.alloc(u8, 100);
    const y = try a.alloc(u8, 100);
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 100));

    a.free(y); // y was the last allocation: its bytes really come back
    try testing.expectEqual(@as(usize, 100), fba.end_index);
    a.free(x); // ...and so does x now
    try testing.expectEqual(@as(usize, 0), fba.end_index);

    const z = try a.alloc(u8, 200);
    try testing.expect(fba.ownsSlice(z));
    fba.reset();
}
```

Use it for bounded scratch space on the stack, in tests that must not touch the heap, or
in hot loops where you know the maximum size. `std.heap.stackFallback(N, fallback)` is the
"try a stack buffer first, else use the real allocator" combination.

### `page_allocator`: the OS, directly

Every `alloc` is an `mmap` and every `free` is a `munmap`, rounded up to whole pages.
That is slow for small objects and wasteful too (a 1-byte allocation takes a page). It
is ideal as the **backing** allocator for an arena, or for a few huge buffers.

```zig
// examples/p6_allocators_test.zig (excerpt)
test "page_allocator hands out whole pages" {
    const pa = std.heap.page_allocator;
    const page = try pa.alloc(u8, 1);
    defer pa.free(page);
    try testing.expect(std.mem.isAligned(@intFromPtr(page.ptr), std.heap.pageSize()));
}
```

Which one where, in Project 1:

| Need | Allocator |
|---|---|
| argv, config parsed once | `init.arena` |
| `parsePorts` result, `EchoServer.conns`/`bufs`/`free_slots`, `Stats.pending` | the `gpa` you are handed (`init.gpa` in `main`, `testing.allocator` in tests) |
| one TUI frame's temporary strings (stage 08) | an arena reset each frame, or a `FixedBufferAllocator` over a stack buffer |
| O_DIRECT read buffers (stage 05) | `gpa.alignedAlloc(u8, .fromByteUnits(4096), len)` |
| SQ ring, CQ ring, SQE array (stage 02) | **none**: `mmap` regions owned by the kernel mapping |

## Alignment: `std.mem.Alignment` and O_DIRECT

With `O_DIRECT`, the kernel DMAs straight into your buffer, bypassing the page cache.
The buffer address, the length, and the file offset generally have to be multiples of
the device's logical block size (commonly 512 or 4096 bytes). Stage 05 uses 4096 to be
safe, and its test deliberately offsets a buffer by one byte to show the `EINVAL`.

In 0.16, alignment is a type of its own: `std.mem.Alignment`, a non-exhaustive `enum`
holding **log2 of the byte alignment**. Only `.@"1"` through `.@"64"` have names. Bigger
alignments are unnamed values, so you write `.fromByteUnits(4096)`, which is the integer
12.

```zig
// examples/p6_allocators_test.zig (excerpt)
const direct_alignment = 4096;

test "alignedAlloc with a std.mem.Alignment" {
    const gpa = testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .fromByteUnits(direct_alignment), 64 * 1024);
    defer gpa.free(buf); // free() reads the alignment back out of the slice type
    try testing.expect(@TypeOf(buf) == []align(direct_alignment) u8);
    try testing.expect(std.mem.isAligned(@intFromPtr(buf.ptr), direct_alignment));

    // Alignment is a log2 enum, so it is tiny and easy to reason about.
    const a: Alignment = .fromByteUnits(4096);
    try testing.expectEqual(@as(usize, 12), @intFromEnum(a));
    try testing.expectEqual(@as(usize, 8192), a.forward(4097));
    try testing.expect(a.check(0x10000));
    try testing.expect(Alignment.of(u64).compare(.lt, a));
}
```

The 0.16 signature:

```zig
// lib/zig/std/mem/Allocator.zig (0.16.0)
pub fn alignedAlloc(
    self: Allocator,
    comptime T: type,
    /// null means naturally aligned
    comptime alignment: ?Alignment,
    n: usize,
) Error![]align(if (alignment) |a| a.toByteUnits() else @alignOf(T)) T
```

The alignment is **comptime**, because it ends up in the return *type*. That is what
lets stage 05 declare
`fn allocAligned(gpa, len) Allocator.Error![]align(direct_alignment) u8`, so the
compiler carries the 4096 guarantee to every caller. Useful `Alignment` methods:
`.of(T)`, `.fromByteUnits(n)`, `.toByteUnits()`, `.forward(addr)`, `.backward(addr)`,
`.check(addr)`, `.compare(op, other)`, `.max`, `.min`.

> [!NOTE]
> Older code passes alignment as a plain integer (`alignedAlloc(u8, 4096, n)`). In 0.16
> that is a type error: write `.fromByteUnits(4096)`. (There is no `.@"4096"` tag. The
> named tags stop at `.@"64"`.)

## Regions: memory you map, not memory you allocate

In stage 02 you map three areas of the ring fd: the SQ ring, the CQ ring, and the SQE
array. Their type in `sys.zig` is:

```zig
// projects/01-xray/src/sys.zig
pub const Region = []align(std.heap.page_size_min) u8;
```

That is exactly the return type of `std.posix.mmap`, and the parameter type of
`std.posix.munmap`. The alignment in the type records a fact: mmap always returns
page-aligned memory.

A region is not an allocation:

- Nobody's `alloc` produced it, so no allocator can `free` it. Use `munmap`.
- For the ring regions, the memory is **shared with the kernel**. The bytes at
  `sq_off.tail` change under you, which is why you read them with atomics (stage 03).
- Its lifetime is tied to the mapping (and, for the ring, to the fd), not to any
  allocator's `deinit`.

You *can* build an allocator on top of a region, though. That is how you would carve
registered buffers out of one big hugepage mapping in Project 4. Next section.

## Writing your own allocator

### A counting wrapper

The simplest custom allocator forwards to a child and observes. It is handy for "how many
bytes does a proxy session really cost?" questions:

```zig
// examples/p6_allocators_test.zig (excerpt)
const CountingAllocator = struct {
    child: Allocator,
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    allocs: usize = 0,
    frees: usize = 0,

    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn grow(self: *CountingAllocator, old: usize, new: usize) void {
        self.live_bytes = self.live_bytes - old + new;
        self.peak_bytes = @max(self.peak_bytes, self.live_bytes);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.allocs += 1;
        self.grow(0, len);
        return p;
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(mem, alignment, new_len, ra)) return false;
        self.grow(mem.len, new_len);
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(mem, alignment, new_len, ra) orelse return null;
        self.grow(mem.len, new_len);
        return p;
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, alignment, ra);
        self.frees += 1;
        self.live_bytes -= mem.len;
    }
};
```

Three idioms to notice:

- `&.{ .alloc = alloc, ... }` takes the address of a **comptime-known** anonymous struct,
  so the vtable lives in static memory. There is no lifetime to manage.
- `@ptrCast(@alignCast(ctx))` recovers the concrete `*Self` from `*anyopaque`.
- Forward through `child.rawAlloc`/`rawResize`/`rawRemap`/`rawFree` (the thin vtable
  callers), not `child.alloc`, so the alignment and `ret_addr` pass through untouched.
  DebugAllocator's stack traces then point at *your* caller, not at the wrapper.

```zig
// examples/p6_allocators_test.zig (excerpt)
test "CountingAllocator wraps any allocator" {
    var counting: CountingAllocator = .{ .child = testing.allocator };
    const a = counting.allocator();

    var list: std.ArrayList(u32) = .empty;
    for (0..1000) |i| try list.append(a, @intCast(i));
    try testing.expect(counting.peak_bytes >= 1000 * @sizeOf(u32));
    list.deinit(a);

    try testing.expectEqual(@as(usize, 0), counting.live_bytes);
    try testing.expectEqual(counting.allocs, counting.frees);
}
```

### A bump allocator over an mmap'd region

Now an allocator that owns no memory of its own, only an offset into a region:

```zig
// examples/p6_allocators_test.zig (excerpt)
/// The same shape as the course's `sys.Region`.
const Region = []align(std.heap.page_size_min) u8;

const RegionBump = struct {
    region: Region,
    end: usize = 0,

    pub fn allocator(self: *RegionBump) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn isLast(self: *RegionBump, mem: []u8) bool {
        return mem.ptr + mem.len == self.region.ptr + self.end;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        _ = ra;
        const self: *RegionBump = @ptrCast(@alignCast(ctx));
        const base = @intFromPtr(self.region.ptr);
        const start = alignment.forward(base + self.end) - base;
        if (start + len > self.region.len) return null;
        self.end = start + len;
        return self.region.ptr + start;
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        _ = alignment;
        _ = ra;
        const self: *RegionBump = @ptrCast(@alignCast(ctx));
        if (!self.isLast(mem)) return new_len <= mem.len; // shrink in place is always fine
        const start = @intFromPtr(mem.ptr) - @intFromPtr(self.region.ptr);
        if (start + new_len > self.region.len) return false;
        self.end = start + new_len;
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, mem, alignment, new_len, ra)) mem.ptr else null;
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: Alignment, ra: usize) void {
        _ = alignment;
        _ = ra;
        const self: *RegionBump = @ptrCast(@alignCast(ctx));
        if (self.isLast(mem)) self.end -= mem.len; // only the top of the stack comes back
    }
};
```

```zig
// examples/p6_allocators_test.zig (excerpt)
test "RegionBump: an allocator over mmap'd pages" {
    const len = 4 * std.heap.pageSize();
    const region: Region = try std.posix.mmap(
        null,
        len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(region);

    var bump: RegionBump = .{ .region = region };
    const a = bump.allocator();

    const header = try a.create(u32);
    header.* = 0xC0FFEE;
    const block = try a.alignedAlloc(u8, .fromByteUnits(4096), 4096);
    try testing.expect(std.mem.isAligned(@intFromPtr(block.ptr), 4096));
    try testing.expect(@intFromPtr(block.ptr) >= @intFromPtr(region.ptr));
    try testing.expect(@intFromPtr(block.ptr) + block.len <= @intFromPtr(region.ptr) + region.len);

    // ArrayList growth goes through remap/resize: it grows in place at the top.
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, "abc");
    try list.appendSlice(a, "defghijklmnop");
    try testing.expectEqualStrings("abcdefghijklmnop", list.items);

    try testing.expectError(error.OutOfMemory, a.alloc(u8, len));
}
```

```diagram
 region (4 pages, page-aligned, from mmap)
 ┌────┬───────────pad──────────┬──────────── block (4096, align 4096) ────────────┬──list──┬─────free─────┐
 │u32 │░░░░░░░░░░░░░░░░░░░░░░░░│                                                  │abc..nop│              │
 └────┴────────────────────────┴──────────────────────────────────────────────────┴────────┴──────────────┘
 ^ region.ptr                                                                              ^ end
```

Notice that the alignment logic is `alignment.forward(base + end) - base`. It aligns
the **address**, not the offset. Here the two agree because the region itself is
page-aligned, but aligning the offset is a classic bug when the base is not aligned.

## Try it

### Exercise 1: an allocator that fails on purpose

Write `FailAfter`, a wrapper whose `alloc` returns `null` for allocation number
`fail_index` (0-based) and forwards everything else. Use it to prove that this function
does not leak when its second allocation fails:

```zig
// examples/p6_exercises_test.zig (excerpt)
fn twoBuffers(gpa: Allocator) ![2][]u8 {
    const a = try gpa.alloc(u8, 16);
    errdefer gpa.free(a);
    const b = try gpa.alloc(u8, 16);
    return .{ a, b };
}
```

### Answer

```zig
// examples/p6_exercises_test.zig (excerpt)
const FailAfter = struct {
    child: Allocator,
    fail_index: usize,
    count: usize = 0,

    pub fn allocator(self: *FailAfter) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        defer self.count += 1;
        if (self.count == self.fail_index) return null;
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: Alignment, n: usize, ra: usize) bool {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: Alignment, ra: usize) void {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

// ...

test "exercise 1: FailAfter exercises the errdefer path" {
    var fa: FailAfter = .{ .child = testing.allocator, .fail_index = 1 };
    try testing.expectError(error.OutOfMemory, twoBuffers(fa.allocator()));
    // No leak report from testing.allocator: the errdefer freed `a`.
}
```

Layering it over `testing.allocator` gives you failure injection *and* leak checking.
`std.testing.FailingAllocator` is the production version, with stack traces of the
induced failure, and it is what `checkAllAllocationFailures` uses internally.

### Exercise 2: pick the allocator

For each, choose an allocator and say why: (a) the stage 06 `EchoServer.bufs`, one
`buf_size` slice per connection slot, allocated in `init` and freed in `deinit`;
(b) the strings for one stage 08 TUI frame, rebuilt 10 times a second; (c) a 1 MiB
buffer you will read with `O_DIRECT`.

### Answer

(a) The `gpa` you are passed. It is one allocation (or one per slot) with a clear owner
and lifetime, and using the caller's allocator keeps it leak-checked in tests. Slots are
*reused*, never freed per connection, which is the free-list idea from stage 06. (b) An
`ArenaAllocator` that you `reset(.retain_capacity)` after each frame, or a
`FixedBufferAllocator` over a stack buffer if you can bound the frame size. After the
first frame, neither touches the OS. (In the actual stage, `renderFrame` writes straight
into a `*std.Io.Writer` and needs no allocator at all, which is even better.) (c)
`gpa.alignedAlloc(u8, .fromByteUnits(4096), 1 << 20)`, keeping the `[]align(4096) u8`
type so the guarantee follows the slice everywhere, including into `free`.

## Pitfalls

> [!GOTCHA]
> **Freeing a different slice than you allocated.** `free` must get the exact length
> (and alignment) of the allocation. Returning `list.items` instead of
> `list.toOwnedSlice(gpa)` hands the caller a slice shorter than the list's capacity, so
> the caller's `free` is a wrong-size free. Stage 00's tests catch exactly this.

> [!GOTCHA]
> **Moving an allocator struct after calling `.allocator()`.** The returned `Allocator`
> stores `ptr = self`. If you then copy the `ArenaAllocator` or `FixedBufferAllocator`
> by value (return it from a function, put it in an array that grows), the interface
> still points at the old location. Create the allocator *where it will live* and take
> `.allocator()` from there.

> [!GOTCHA]
> **Freeing mmap'd memory with an allocator** (or `munmap`ing an allocation). Regions
> and allocations are different things with different release calls. Keep them apart in
> the types: `sys.Region` for mappings, ordinary slices from `gpa` for allocations.

> [!GOTCHA]
> **Losing the alignment in the type.** `const buf: []u8 = try gpa.alignedAlloc(u8, .fromByteUnits(4096), n);`
> compiles (the alignment coerces away), but now `gpa.free(buf)` passes alignment 1.
> Keep the `[]align(4096) u8` type all the way to `free`.

> [!GOTCHA]
> **Arena-allocating long-lived things in a loop.** An arena never reuses individual
> frees, so allocating per connection from a process-lifetime arena grows forever. Use
> arenas for "allocate a lot, then drop everything at once" lifetimes only.

## Further reading

- Zig language reference (0.16.0), section **Memory**, especially **Choosing an
  Allocator**. Also **Alignment** and **errdefer**.
- Source, 0.16.0:
  - `std/mem/Allocator.zig`: `VTable`, `alignedAlloc`, `free`, `remap`, `failing`.
  - `std/mem.zig`: `Alignment` (line 22).
  - `std/heap.zig`: `page_allocator`, `smp_allocator`, `c_allocator`, `stackFallback`,
    `pageSize`, `page_size_min`.
  - `std/heap/debug_allocator.zig`: `Config` and the leak report.
  - `std/heap/ArenaAllocator.zig`: `ResetMode` and the long comment on `reset`.
  - `std/heap/FixedBufferAllocator.zig`: a complete allocator in about 300 lines
    (including tests), a good model for your own.
  - `std/testing.zig`: `allocator`, `checkAllAllocationFailures`. Also
    `std/testing/FailingAllocator.zig`.
  - `std/start.zig`: `callMain`, where juicy main picks `init.gpa` and `init.arena`.
  - `std/posix.zig`: `mmap`, `munmap`.
- `man 2 open` (the `O_DIRECT` section on alignment) and `man 2 mmap`.
- `examples/p6_allocators_test.zig`, `examples/p6_exercises_test.zig`,
  `examples/p6_juicy_main.zig`: every snippet above, runnable.
