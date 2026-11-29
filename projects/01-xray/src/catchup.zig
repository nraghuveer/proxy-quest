//! catchup.zig: Stage 00, a small Zig 0.16 warm-up.
//!
//! Three things changed since Zig 0.14 that you will use in every stage:
//!   1. Output goes through `*std.Io.Writer`, an interface with an explicit
//!      buffer. Bytes sit in the buffer until it fills up or you `flush()`.
//!   2. `std.ArrayList(T)` is unmanaged: start from `.empty` and pass the
//!      allocator to every call that may allocate or free.
//!   3. `main` takes a `std.process.Init` ("juicy main"), which gives you
//!      `init.io`, `init.gpa`, `init.arena` and `init.minimal.args`
//!      (see main.zig, `xray hello`).
const std = @import("std");
const Io = std.Io;
const Allocator = std.mem.Allocator;

/// Stage 00. Write exactly one line:
///
///     == Proxy Quest :: <project> :: stage <NN> :: <title> ==\n
///
/// where NN is `stage` zero-padded to two digits. Do not flush.
pub fn writeBanner(w: *Io.Writer, project: []const u8, stage: u8, title: []const u8) Io.Writer.Error!void {
    try w.print("== Proxy Quest :: {s} :: stage {d:0>2} :: {s} ==\n", .{ project, stage, title });
}

/// Stage 00. Write each line as "<n>. <line>\n" (n starts at 1), then write
/// "-- <count> items --\n", then FLUSH the writer so every byte reaches the
/// underlying sink before returning.
pub fn writeReport(w: *Io.Writer, lines: []const []const u8) Io.Writer.Error!void {
    for (lines, 1..) |line, n| try w.print("{d}. {s}\n", .{ n, line });
    try w.print("-- {d} items --\n", .{lines.len});
    try w.flush();
}

pub const ParsePortsError = error{InvalidPort} || Allocator.Error;

/// Stage 00. Parse a comma-separated list of TCP ports, e.g. "8080, 9000,9001".
///
/// - surrounding spaces/tabs around each item are ignored
/// - empty items are skipped ("80,,81," gives {80, 81})
/// - an item that is not a decimal integer in 1..65535 gives error.InvalidPort
/// Returns a slice owned by the caller (free with `gpa.free`). Build it with an
/// unmanaged `std.ArrayList(u16)` and make sure nothing leaks on the error
/// path either.
pub fn parsePorts(gpa: Allocator, csv: []const u8) ParsePortsError![]u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, csv, ',');
    while (it.next()) |raw| {
        const item = std.mem.trim(u8, raw, " \t");
        if (item.len == 0) continue;
        const port = std.fmt.parseInt(u16, item, 10) catch return ParsePortsError.InvalidPort;
        if (port == 0) return ParsePortsError.InvalidPort;
        try list.append(gpa, port);
    }
    return list.toOwnedSlice(gpa);
}
