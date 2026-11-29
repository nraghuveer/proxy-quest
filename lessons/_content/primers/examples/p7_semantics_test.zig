// p7_semantics_test.zig: async vs concurrent, cancelation, Group, Select.
// Run: zig test p7_semantics_test.zig
const std = @import("std");
const Io = std.Io;
const testing = std.testing;

fn slowAdd(io: Io, a: u32, b: u32) Io.Cancelable!u32 {
    try io.sleep(.fromMilliseconds(20), .awake);
    return a + b;
}

test "async + await: the result comes back typed" {
    const io = testing.io;
    var f = io.async(slowAdd, .{ io, 2, 3 });
    try testing.expectEqual(@as(u32, 5), try f.await(io));
    // await is idempotent: a second call returns the cached result.
    try testing.expectEqual(@as(u32, 5), try f.await(io));
}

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

test "single-threaded Io: async runs inline, concurrent refuses" {
    var st: Io.Threaded = .init_single_threaded;
    const io = st.io();
    // async still works: the function simply runs before async returns.
    var f = io.async(slowAdd, .{ io, 40, 2 });
    try testing.expectEqual(@as(u32, 42), try f.await(io));
    // concurrent cannot be honoured, and says so instead of deadlocking.
    try testing.expectError(error.ConcurrencyUnavailable, io.concurrent(slowAdd, .{ io, 1, 1 }));
}

fn fast(io: Io) Io.Cancelable![]const u8 {
    try io.sleep(.fromMilliseconds(5), .awake);
    return "fast";
}
fn slow(io: Io) Io.Cancelable!u64 {
    try io.sleep(.fromSeconds(10), .awake);
    return 0;
}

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
