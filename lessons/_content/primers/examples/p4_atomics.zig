// p4_atomics.zig: every example from primer P4 "Atomics & the memory model".
// Run: zig test p4_atomics.zig   (and with -OReleaseFast for good measure)
const std = @import("std");
const testing = std.testing;

// ---------------------------------------------------------------------------
// 1. The builtins
// ---------------------------------------------------------------------------

test "load, store, rmw, cmpxchg" {
    var x: u32 = 0;
    @atomicStore(u32, &x, 5, .release);
    try testing.expectEqual(@as(u32, 5), @atomicLoad(u32, &x, .acquire));

    const old = @atomicRmw(u32, &x, .Add, 3, .monotonic); // returns the OLD value
    try testing.expectEqual(@as(u32, 5), old);
    try testing.expectEqual(@as(u32, 8), x);

    // cmpxchg returns null on success, the current value on failure.
    try testing.expectEqual(@as(?u32, null), @cmpxchgStrong(u32, &x, 8, 100, .acq_rel, .monotonic));
    try testing.expectEqual(@as(?u32, 100), @cmpxchgStrong(u32, &x, 8, 200, .acq_rel, .monotonic));
}

/// The classic CAS loop: atomically apply any function. Weak may fail
/// spuriously (on arm64 it's an LL/SC pair), which the loop absorbs.
fn atomicSaturatingInc(p: *u32, limit: u32) bool {
    var cur = @atomicLoad(u32, p, .monotonic);
    while (cur < limit) {
        cur = @cmpxchgWeak(u32, p, cur, cur + 1, .monotonic, .monotonic) orelse return true;
    }
    return false;
}

test "cmpxchgWeak loop" {
    var slots: u32 = 0;
    var granted: u32 = 0;
    for (0..10) |_| {
        if (atomicSaturatingInc(&slots, 4)) granted += 1;
    }
    try testing.expectEqual(@as(u32, 4), granted);
    try testing.expectEqual(@as(u32, 4), slots);
}

test "std.atomic.Value wraps a value so plain access is awkward" {
    var v: std.atomic.Value(u64) = .init(0);
    _ = v.fetchAdd(10, .monotonic);
    v.store(v.load(.monotonic) * 2, .monotonic); // NOT atomic as a whole: fine single-threaded
    try testing.expectEqual(@as(u64, 20), v.load(.monotonic));
    try testing.expectEqual(@as(u64, 20), v.swap(0, .acq_rel));
}

// ---------------------------------------------------------------------------
// 2. Many threads, one counter
// ---------------------------------------------------------------------------

fn bump(counter: *std.atomic.Value(u64), n: usize) void {
    for (0..n) |_| _ = counter.fetchAdd(1, .monotonic);
}

test "fetchAdd from 4 threads loses nothing" {
    var counter: std.atomic.Value(u64) = .init(0);
    var threads: [4]std.Thread = undefined;
    for (&threads) |*t| t.* = try std.Thread.spawn(.{}, bump, .{ &counter, 100_000 });
    for (threads) |t| t.join();
    // join() synchronizes-with the thread's end, so even .monotonic is fine to read here.
    try testing.expectEqual(@as(u64, 400_000), counter.load(.monotonic));
}

// ---------------------------------------------------------------------------
// 3. Message passing: release/acquire
// ---------------------------------------------------------------------------

const Mailbox = struct {
    data: [4]u64 = .{ 0, 0, 0, 0 }, // plain, non-atomic memory
    ready: std.atomic.Value(bool) = .init(false),
};

fn sender(m: *Mailbox) void {
    m.data = .{ 1, 2, 3, 4 }; // (1) plain writes
    m.ready.store(true, .release); // (2) publish: everything above is visible to whoever acquires this
}

fn receiver(m: *Mailbox, out: *u64) void {
    while (!m.ready.load(.acquire)) std.atomic.spinLoopHint(); // (3) acquire
    out.* = m.data[0] + m.data[1] + m.data[2] + m.data[3]; // (4) guaranteed to see (1)
}

test "release/acquire message passing" {
    for (0..200) |_| {
        var m: Mailbox = .{};
        var sum: u64 = 0;
        const r = try std.Thread.spawn(.{}, receiver, .{ &m, &sum });
        const s = try std.Thread.spawn(.{}, sender, .{&m});
        s.join();
        r.join();
        try testing.expectEqual(@as(u64, 10), sum);
    }
}

// ---------------------------------------------------------------------------
// 4. A single-producer / single-consumer ring: io_uring in miniature
// ---------------------------------------------------------------------------

pub fn SpscRing(comptime T: type, comptime capacity: u32) type {
    std.debug.assert(std.math.isPowerOfTwo(capacity));
    return struct {
        const Self = @This();
        const mask = capacity - 1;

        // Each index on its own cache line: the producer hammers `tail`, the
        // consumer hammers `head`. Sharing a line would ping-pong it between cores.
        head: u32 align(std.atomic.cache_line) = 0, // written by consumer only
        tail: u32 align(std.atomic.cache_line) = 0, // written by producer only
        slots: [capacity]T align(std.atomic.cache_line) = undefined,

        /// Producer side (think: you, filling SQEs).
        pub fn push(self: *Self, item: T) bool {
            const tail = self.tail; // our own variable: a plain read is fine
            const head = @atomicLoad(u32, &self.head, .acquire); // (A) see consumer's frees
            if (tail -% head == capacity) return false; // full
            self.slots[tail & mask] = item; // (B) plain write of the payload
            @atomicStore(u32, &self.tail, tail +% 1, .release); // (C) publish (B)
            return true;
        }

        /// Consumer side (think: the kernel reading SQEs, or you reading CQEs).
        pub fn pop(self: *Self) ?T {
            const head = self.head; // our own variable
            const tail = @atomicLoad(u32, &self.tail, .acquire); // (D) pairs with (C)
            if (tail == head) return null; // empty
            const item = self.slots[head & mask]; // (E) guaranteed to see (B)
            @atomicStore(u32, &self.head, head +% 1, .release); // (F) slot may be reused, pairs with (A)
            return item;
        }
    };
}

test "SpscRing: single-threaded basics and wrap-around" {
    var r: SpscRing(u32, 4) = .{};
    for (0..4) |i| try testing.expect(r.push(@intCast(i)));
    try testing.expect(!r.push(99)); // full
    try testing.expectEqual(@as(?u32, 0), r.pop());
    try testing.expect(r.push(4));
    for (1..5) |i| try testing.expectEqual(@as(?u32, @intCast(i)), r.pop());
    try testing.expectEqual(@as(?u32, null), r.pop());
}

test "SpscRing: counters are free-running and wrap at 2^32" {
    var r: SpscRing(u8, 8) = .{ .head = std.math.maxInt(u32) - 2, .tail = std.math.maxInt(u32) - 2 };
    for (0..6) |i| try testing.expect(r.push(@intCast(i)));
    try testing.expect(r.tail < r.head); // tail wrapped past 0, head hasn't
    try testing.expectEqual(@as(u32, 6), r.tail -% r.head);
    for (0..6) |i| try testing.expectEqual(@as(?u8, @intCast(i)), r.pop());
}

const N = 1_000_000;

fn producer(r: *SpscRing(u64, 256)) void {
    var i: u64 = 0;
    while (i < N) {
        if (r.push(i)) i += 1 else std.atomic.spinLoopHint();
    }
}

fn consumer(r: *SpscRing(u64, 256), ok: *bool) void {
    var expect: u64 = 0;
    while (expect < N) {
        if (r.pop()) |v| {
            if (v != expect) {
                ok.* = false;
                return;
            }
            expect += 1;
        } else std.atomic.spinLoopHint();
    }
    ok.* = true;
}

test "SpscRing: a million items across two threads, in order" {
    const r = try testing.allocator.create(SpscRing(u64, 256));
    defer testing.allocator.destroy(r);
    r.* = .{};
    var ok = false;
    const c = try std.Thread.spawn(.{}, consumer, .{ r, &ok });
    const p = try std.Thread.spawn(.{}, producer, .{r});
    p.join();
    c.join();
    try testing.expect(ok);
    try testing.expectEqual(@as(u32, N), r.tail);
}

test "layout: head and tail on different cache lines" {
    const R = SpscRing(u64, 256);
    try testing.expect(@offsetOf(R, "tail") - @offsetOf(R, "head") >= std.atomic.cache_line);
}
