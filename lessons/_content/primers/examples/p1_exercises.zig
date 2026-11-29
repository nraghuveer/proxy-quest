// p1_exercises.zig: answers to the "Try it" exercises of primer P1.
// Run: zig test p1_exercises.zig
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

// Exercise 1: a TeeWriter that sends every byte to two writers.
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

test "exercise 1: TeeWriter" {
    var ab: [64]u8 = undefined;
    var a: Io.Writer = .fixed(&ab);
    var bb: Io.Writer.Allocating = .init(testing.allocator);
    defer bb.deinit();

    var tbuf: [4]u8 = undefined;
    var tee: TeeWriter = .init(&a, &bb.writer, &tbuf);
    try tee.interface.print("{s} -> {s}\n", .{ ":8080", "127.0.0.1:9000" });
    try tee.interface.flush();

    try testing.expectEqualStrings(":8080 -> 127.0.0.1:9000\n", a.buffered());
    try testing.expectEqualStrings(a.buffered(), bb.written());
}

// Exercise 2: how many times is drain() called? Count them.
const DrainCounter = struct {
    calls: usize = 0,
    interface: Io.Writer,

    fn init(buffer: []u8) DrainCounter {
        return .{ .interface = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *DrainCounter = @alignCast(@fieldParentPtr("interface", w));
        self.calls += 1;
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| n += bytes.len;
        return n + data[data.len - 1].len * splat;
    }
};

fn writeTenLines(w: *Io.Writer) !void {
    for (0..10) |i| try w.print("line {d}\n", .{i});
}

test "exercise 2: buffer size vs drain calls" {
    var big: [1024]u8 = undefined;
    var buffered: DrainCounter = .init(&big);
    try writeTenLines(&buffered.interface);
    try testing.expectEqual(@as(usize, 0), buffered.calls); // all 70 bytes fit
    try buffered.interface.flush();
    try testing.expectEqual(@as(usize, 1), buffered.calls);

    var unbuffered: DrainCounter = .init(&.{});
    try writeTenLines(&unbuffered.interface);
    try unbuffered.interface.flush();
    std.debug.print("unbuffered drain calls: {d}\n", .{unbuffered.calls});
    try testing.expect(unbuffered.calls >= 30); // "line ", digit, "\n" per line
}
