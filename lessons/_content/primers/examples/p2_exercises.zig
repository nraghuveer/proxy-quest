// p2_exercises.zig: answers to the "Try it" exercises of primer P2.
// Run: zig test p2_exercises.zig
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux;

// Exercise 1: retry a raw syscall while it fails with EINTR.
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

test "exercise 1: retryIntr" {
    calls = 0;
    try testing.expectEqual(@as(usize, 7), retryIntr(flakySyscall, .{@as(usize, 7)}));
    try testing.expectEqual(@as(u32, 3), calls);
}

// Exercise 2: predict the output.
var trail: [8]u8 = undefined;
var trail_len: usize = 0;
fn mark(c: u8) void {
    trail[trail_len] = c;
    trail_len += 1;
}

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

test "exercise 2: defer/errdefer order" {
    trail_len = 0;
    try puzzle(false);
    try testing.expectEqualStrings("DCFA", trail[0..trail_len]);

    trail_len = 0;
    try testing.expectError(error.Nope, puzzle(true));
    try testing.expectEqualStrings("DCEBA", trail[0..trail_len]);
}
