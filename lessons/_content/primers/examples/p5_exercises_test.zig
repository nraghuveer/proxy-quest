// p5_exercises_test.zig: answers to the "Try it" exercises of the comptime primer.
// Run: zig test p5_exercises_test.zig
const std = @import("std");
const testing = std.testing;
const p5 = @import("p5_comptime_test.zig");

// Exercise 1: a name table for ANY enum whose tag type is u8.
fn nameTable(comptime E: type) [256][]const u8 {
    const info = @typeInfo(E);
    if (info != .@"enum" or info.@"enum".tag_type != u8)
        @compileError("nameTable wants an enum(u8), got " ++ @typeName(E));
    var names: [256][]const u8 = @splat("?");
    for (info.@"enum".fields) |f| names[f.value] = f.name;
    return names;
}

test "exercise 1: nameTable" {
    const ops = comptime nameTable(std.os.linux.IORING_OP);
    try testing.expectEqualStrings("SEND_ZC", ops[@intFromEnum(std.os.linux.IORING_OP.SEND_ZC)]);
    const bits = comptime nameTable(std.os.linux.IOSQE_BIT);
    try testing.expectEqualStrings("IO_LINK", bits[2]);
}

// Exercise 2: generate geometric bucket bounds at compile time.
fn geometric(comptime start: u64, comptime factor: u64, comptime n: usize) [n]u64 {
    if (factor < 2) @compileError("factor must be >= 2 or the bounds won't increase");
    var out: [n]u64 = undefined;
    var x = start;
    for (&out) |*b| {
        b.* = x;
        x *= factor;
    }
    return out;
}

test "exercise 2: Histogram over geometric bounds" {
    const bounds = comptime geometric(1_000, 10, 4); // 1us, 10us, 100us, 1ms
    try testing.expectEqualSlices(u64, &.{ 1_000, 10_000, 100_000, 1_000_000 }, &bounds);
    var h: p5.Histogram(&bounds) = .{};
    h.record(5_000);
    h.record(2_000_000);
    try testing.expectEqual(@as(u64, 1), h.counts[1]);
    try testing.expectEqual(@as(u64, 1), h.counts[4]);
}
