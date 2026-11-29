//! Stage 00: Zig 0.16 catch-up. Implement src/catchup.zig.
const std = @import("std");
const xray = @import("xray");
const h = @import("harness");
const catchup = xray.catchup;

test "writeBanner prints the exact banner line" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.must("writeBanner(w, \"X-Ray\", 3, \"First light: NOP\")", catchup.writeBanner(&w, "X-Ray", 3, "First light: NOP"));
    try h.expectStr(
        "banner",
        "== Proxy Quest :: X-Ray :: stage 03 :: First light: NOP ==\n",
        w.buffered(),
        "use w.print(...) with a {d:0>2} placeholder to zero-pad the stage number",
    );
}

test "writeBanner does not pad two-digit stages further" {
    var buf: [256]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.must("writeBanner", catchup.writeBanner(&w, "Gremlin", 12, "Chaos"));
    try h.expectStr("banner", "== Proxy Quest :: Gremlin :: stage 12 :: Chaos ==\n", w.buffered(), "");
}

test "writeReport numbers lines and flushes them to the sink" {
    // A writer with a 64-byte buffer: the whole report fits in it, so without
    // a flush not a single byte reaches the sink.
    var buffer: [64]u8 = undefined;
    var sw = h.SinkWriter.init(&buffer);
    try h.must("writeReport", catchup.writeReport(&sw.writer, &.{ "accept", "recv", "send" }));
    try h.expectStr(
        "bytes that reached the sink",
        "1. accept\n2. recv\n3. send\n-- 3 items --\n",
        sw.sunk(),
        "if bytes are missing they are still sitting in the writer's buffer: call w.flush() before returning",
    );
}

test "writeReport with a tiny buffer still delivers every byte" {
    var small: [8]u8 = undefined;
    var sw = h.SinkWriter.init(&small);
    try h.must("writeReport", catchup.writeReport(&sw.writer, &.{ "a fairly long line that overflows the buffer", "x" }));
    try h.expectStr("bytes that reached the sink", "1. a fairly long line that overflows the buffer\n2. x\n-- 2 items --\n", sw.sunk(), "flush at the end");
}

test "writeReport with no lines" {
    var small: [16]u8 = undefined;
    var sw = h.SinkWriter.init(&small);
    try h.must("writeReport", catchup.writeReport(&sw.writer, &.{}));
    try h.expectStr("bytes that reached the sink", "-- 0 items --\n", sw.sunk(), "");
}

test "parsePorts parses a clean list" {
    const gpa = std.testing.allocator;
    const ports = try h.must("parsePorts(\"8080,9000,9001\")", catchup.parsePorts(gpa, "8080,9000,9001"));
    defer gpa.free(ports);
    try h.expectEq("parsed ports", @as([]const u16, &.{ 8080, 9000, 9001 }).len, ports.len, "");
    try h.check(std.mem.eql(u16, ports, &.{ 8080, 9000, 9001 }), "expected {{8080, 9000, 9001}}, got {any}", .{ports});
}

test "parsePorts trims whitespace and skips empty items" {
    const gpa = std.testing.allocator;
    const ports = try h.must("parsePorts(\" 8080 ,, 9000,\\t9001 ,\")", catchup.parsePorts(gpa, " 8080 ,, 9000,\t9001 ,"));
    defer gpa.free(ports);
    try h.check(std.mem.eql(u16, ports, &.{ 8080, 9000, 9001 }), "expected {{8080, 9000, 9001}}, got {any} (hint: std.mem.trim and skip empty items)", .{ports});
}

test "parsePorts of an empty string is an empty slice" {
    const gpa = std.testing.allocator;
    const ports = try h.must("parsePorts(\"\")", catchup.parsePorts(gpa, ""));
    defer gpa.free(ports);
    try h.expectEq("ports.len", @as(usize, 0), ports.len, "");
}

test "parsePorts rejects bad ports without leaking" {
    const gpa = std.testing.allocator;
    const bad = [_][]const u8{ "80,abc", "0", "70000", "80,-1", "8080,9000,x" };
    for (bad) |input| {
        if (catchup.parsePorts(gpa, input)) |ports| {
            gpa.free(ports);
            return h.fail("parsePorts(\"{s}\") should fail with error.InvalidPort, but returned {any}", .{ input, ports });
        } else |err| {
            try h.check(err == error.InvalidPort, "parsePorts(\"{s}\"): expected error.InvalidPort, got error.{s}", .{ input, @errorName(err) });
        }
    }
    // If you forgot `errdefer list.deinit(gpa)`, the test allocator reports a leak for this test.
}
