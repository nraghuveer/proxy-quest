// p7_exercises_test.zig: answer to the "Try it" exercise of the std.Io primer.
// Run: zig test p7_exercises_test.zig
const std = @import("std");
const Io = std.Io;
const testing = std.testing;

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

test "exercise 1: race against a deadline" {
    const io = testing.io;
    try testing.expectEqual(@as(u32, 42), try lookupWithTimeout(io, 10, 1000));
    const t0 = Io.Timestamp.now(io, .awake);
    try testing.expectError(error.Timeout, lookupWithTimeout(io, 10_000, 20));
    try testing.expect(t0.untilNow(io, .awake).toMilliseconds() < 1000); // the loser was canceled
}
