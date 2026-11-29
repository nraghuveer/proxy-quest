// p4_exercises.zig: answers to the "Try it" exercises of primer P4.
// Run: zig test p4_exercises.zig
const std = @import("std");
const testing = std.testing;
const SpscRing = @import("p4_atomics.zig").SpscRing;

// Exercise 1: publish a whole batch with ONE release store.
fn pushMany(comptime T: type, comptime cap: u32, r: *SpscRing(T, cap), items: []const T) usize {
    const mask = cap - 1;
    const tail = r.tail;
    const head = @atomicLoad(u32, &r.head, .acquire);
    const free = cap - (tail -% head);
    const n: u32 = @intCast(@min(free, items.len));
    for (items[0..n], 0..) |item, i| {
        r.slots[(tail +% @as(u32, @intCast(i))) & mask] = item; // plain writes
    }
    @atomicStore(u32, &r.tail, tail +% n, .release); // one publish for all n
    return n;
}

test "exercise 1: pushMany" {
    var r: SpscRing(u16, 8) = .{};
    try testing.expectEqual(@as(usize, 5), pushMany(u16, 8, &r, &.{ 1, 2, 3, 4, 5 }));
    try testing.expectEqual(@as(usize, 3), pushMany(u16, 8, &r, &.{ 6, 7, 8, 9 })); // only 3 free
    for (1..9) |i| try testing.expectEqual(@as(?u16, @intCast(i)), r.pop());
    try testing.expectEqual(@as(?u16, null), r.pop());
}

fn batchProducer(r: *SpscRing(u64, 64)) void {
    var next: u64 = 0;
    var batch: [16]u64 = undefined;
    while (next < 200_000) {
        for (&batch, 0..) |*b, i| b.* = next + i;
        next += pushMany(u64, 64, r, &batch);
    }
}

test "exercise 1: pushMany across threads keeps order" {
    var r: SpscRing(u64, 64) = .{};
    const p = try std.Thread.spawn(.{}, batchProducer, .{&r});
    var expect: u64 = 0;
    while (expect < 200_000) {
        if (r.pop()) |v| {
            try testing.expectEqual(expect, v);
            expect += 1;
        }
    }
    p.join();
}
