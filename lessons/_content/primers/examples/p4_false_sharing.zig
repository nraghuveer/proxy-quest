// p4_false_sharing.zig: two threads, two counters, one cache line (or not).
// Run: zig run -OReleaseFast p4_false_sharing.zig
const std = @import("std");
const Io = std.Io;

const iters = 20_000_000;

const Shared = struct {
    a: std.atomic.Value(u64) = .init(0), // a and b sit 8 bytes apart:
    b: std.atomic.Value(u64) = .init(0), // same cache line
};

const Padded = struct {
    a: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
    b: std.atomic.Value(u64) align(std.atomic.cache_line) = .init(0),
};

fn hammer(v: *std.atomic.Value(u64)) void {
    for (0..iters) |_| _ = v.fetchAdd(1, .monotonic);
}

fn timeIt(io: Io, counters: anytype) !i64 {
    const t0 = Io.Timestamp.now(io, .awake);
    const t1 = try std.Thread.spawn(.{}, hammer, .{&counters.a});
    const t2 = try std.Thread.spawn(.{}, hammer, .{&counters.b});
    t1.join();
    t2.join();
    const ns = t0.durationTo(Io.Timestamp.now(io, .awake)).nanoseconds;
    std.debug.assert(counters.a.raw == iters and counters.b.raw == iters);
    return @intCast(@divTrunc(ns, std.time.ns_per_ms));
}

pub fn main(init: std.process.Init) !void {
    var shared: Shared = .{};
    var padded: Padded = .{};
    std.debug.print("cache_line = {d} bytes; offset of b: shared {d}, padded {d}\n", .{
        std.atomic.cache_line, @offsetOf(Shared, "b"), @offsetOf(Padded, "b"),
    });
    std.debug.print("same line:      {d} ms\n", .{try timeIt(init.io, &shared)});
    std.debug.print("separate lines: {d} ms\n", .{try timeIt(init.io, &padded)});
}
