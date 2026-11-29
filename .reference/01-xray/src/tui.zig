//! tui.zig: ANSI terminal helpers (pre-supplied, not part of any stage).
const std = @import("std");
const Io = std.Io;

pub const home = "\x1b[H";
pub const clear = "\x1b[2J";
/// Clear from the cursor to the end of the line. Emit before each "\n" so a
/// shorter line does not leave stale characters from the previous frame.
pub const clear_eol = "\x1b[K";
pub const hide_cursor = "\x1b[?25l";
pub const show_cursor = "\x1b[?25h";
pub const reset = "\x1b[0m";
pub const bold = "\x1b[1m";
pub const dim = "\x1b[2m";
pub const red = "\x1b[31m";
pub const green = "\x1b[32m";
pub const yellow = "\x1b[33m";
pub const cyan = "\x1b[36m";

/// Draw `[████······]` showing used/total over `width` cells, colored green
/// below 50%, yellow below 80%, red otherwise.
pub fn bar(w: *Io.Writer, used: u64, total: u64, width: u32) Io.Writer.Error!void {
    const filled: u32 = if (total == 0) 0 else @intCast(@min(width, (used * width + total - 1) / total));
    const pct: u64 = if (total == 0) 0 else used * 100 / total;
    const color = if (pct < 50) green else if (pct < 80) yellow else red;
    try w.writeAll("[");
    try w.writeAll(color);
    for (0..filled) |_| try w.writeAll("\u{2588}");
    try w.writeAll(reset);
    try w.writeAll(dim);
    for (filled..width) |_| try w.writeAll("\u{00b7}");
    try w.writeAll(reset);
    try w.writeAll("]");
}

/// Format a duration into `buf` (at least 16 bytes):
///   < 1us  -> "850ns"
///   < 1ms  -> "12.3us"
///   < 1s   -> "4.56ms"
///   else   -> "1.20s"
pub fn fmtDuration(buf: []u8, ns: u64) []const u8 {
    const f: f64 = @floatFromInt(ns);
    return (if (ns < 1_000)
        std.fmt.bufPrint(buf, "{d}ns", .{ns})
    else if (ns < 1_000_000)
        std.fmt.bufPrint(buf, "{d:.1}us", .{f / 1e3})
    else if (ns < 1_000_000_000)
        std.fmt.bufPrint(buf, "{d:.2}ms", .{f / 1e6})
    else
        std.fmt.bufPrint(buf, "{d:.2}s", .{f / 1e9})) catch "?";
}

/// Format a byte count into `buf` (at least 16 bytes): "512B", "1.5KiB",
/// "3.25MiB", "1.10GiB".
pub fn fmtBytes(buf: []u8, n: u64) []const u8 {
    const f: f64 = @floatFromInt(n);
    return (if (n < 1024)
        std.fmt.bufPrint(buf, "{d}B", .{n})
    else if (n < 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.1}KiB", .{f / 1024.0})
    else if (n < 1024 * 1024 * 1024)
        std.fmt.bufPrint(buf, "{d:.2}MiB", .{f / (1024.0 * 1024.0)})
    else
        std.fmt.bufPrint(buf, "{d:.2}GiB", .{f / (1024.0 * 1024.0 * 1024.0)})) catch "?";
}
