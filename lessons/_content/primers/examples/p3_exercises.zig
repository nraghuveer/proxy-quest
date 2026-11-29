// p3_exercises.zig: answers to the "Try it" exercises of primer P3.
// Run: zig test p3_exercises.zig
const std = @import("std");
const testing = std.testing;

// Exercise 1: a checked "typed pointer at byte offset" helper.
fn ptrAt(comptime T: type, region: []u8, offset: usize) error{ OutOfBounds, Misaligned }!*T {
    if (offset > region.len or region.len - offset < @sizeOf(T)) return error.OutOfBounds;
    const addr = @intFromPtr(region.ptr) + offset;
    if (!std.mem.isAligned(addr, @alignOf(T))) return error.Misaligned;
    return @ptrCast(@alignCast(region.ptr + offset));
}

test "exercise 1: ptrAt" {
    var bytes: [256]u8 align(64) = @splat(0);
    const r: []u8 = &bytes;

    const tail = try ptrAt(u32, r, 64);
    tail.* = 0xAABBCCDD;
    try testing.expectEqual(@as(u8, 0xDD), bytes[64]);

    try testing.expectError(error.Misaligned, ptrAt(u32, r, 66));
    try testing.expectError(error.OutOfBounds, ptrAt(u32, r, 254));
    try testing.expectError(error.OutOfBounds, ptrAt(u64, r, 1000));
    _ = try ptrAt(u64, r, 248); // last 8 bytes: fits exactly
}

// Exercise 2: predict the layout.
const Before = extern struct { flags: u8, user_data: u64, res: i32 };
const After = extern struct { user_data: u64, res: i32, flags: u8 };

test "exercise 2: field order and padding" {
    try testing.expectEqual(@as(usize, 0), @offsetOf(Before, "flags"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(Before, "user_data"));
    try testing.expectEqual(@as(usize, 16), @offsetOf(Before, "res"));
    try testing.expectEqual(@as(usize, 24), @sizeOf(Before));

    try testing.expectEqual(@as(usize, 12), @offsetOf(After, "flags"));
    try testing.expectEqual(@as(usize, 16), @sizeOf(After)); // 3 bytes of tail padding
}
