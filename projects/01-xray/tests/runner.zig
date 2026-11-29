//! Custom test runner for the stage tests (you don't need to edit this).
//!
//! Compared to Zig's default runner it:
//!   - prints one ✓ / ✗ / - line per test with a readable name
//!   - turns a `@panic("TODO(stage NN): ...")` from a stub into a short,
//!     friendly failure instead of a wall of stack trace
//!   - catches SIGPIPE (writing to a closed socket without MSG_NOSIGNAL)
//!     and says so
//!   - checks every test for memory leaks via std.testing.allocator
const std = @import("std");
const builtin = @import("builtin");
const linux = std.os.linux;
const testing = std.testing;

pub const panic = std.debug.FullPanic(onPanic);

var current: []const u8 = "(startup)";
/// Colors are on when QUEST_COLOR is set (./quest sets it when stdout is a tty).
var use_color = false;

fn c(comptime code: []const u8) []const u8 {
    return if (use_color) "\x1b[" ++ code ++ "m" else "";
}
var in_panic = std.atomic.Value(bool).init(false);

// Notes recorded by tests/harness.zig (via @import("root")) while a test runs;
// printed under the test's ✗ line when it fails.
var notes_lock: std.atomic.Mutex = .unlocked;
var notes_buf: [16 * 1024]u8 = undefined;
var notes_len: usize = 0;

/// Called by harness.note(). Thread-safe.
pub fn questNote(msg: []const u8) void {
    while (!notes_lock.tryLock()) std.atomic.spinLoopHint();
    defer notes_lock.unlock();
    const room = notes_buf.len - notes_len;
    const n = @min(room, msg.len);
    @memcpy(notes_buf[notes_len..][0..n], msg[0..n]);
    notes_len += n;
}

fn printNotes() void {
    if (notes_len == 0) return;
    var it = std.mem.splitScalar(u8, notes_buf[0..notes_len], '\n');
    while (it.next()) |line| {
        if (line.len == 0) continue;
        std.debug.print("      {s}\n", .{line});
    }
}

/// Called by the harness watchdog when a test runs too long.
pub fn questTimeout(seconds: u32, hint: []const u8) noreturn {
    if (in_panic.swap(true, .seq_cst)) linux.exit_group(1);
    std.debug.print("  {s}✗{s} {s}\n", .{ c("31"), c("0"), current });
    printNotes();
    std.debug.print("      {s}TIMEOUT{s}: still running after {d}s.\n      {s}\n\n", .{ c("33"), c("0"), seconds, hint });
    linux.exit_group(1);
}

fn shortName(full: []const u8) []const u8 {
    if (std.mem.indexOf(u8, full, ".test.")) |i| return full[i + ".test.".len ..];
    return full;
}

fn onPanic(msg: []const u8, ra: ?usize) noreturn {
    if (in_panic.swap(true, .seq_cst)) {
        // A second thread panicked while we were reporting; just stop.
        linux.exit_group(1);
    }
    std.debug.print("  {s}✗{s} {s}\n", .{ c("31"), c("0"), current });
    printNotes();
    if (std.mem.startsWith(u8, msg, "TODO")) {
        std.debug.print("      {s}{s}{s}\n", .{ c("33"), msg, c("0") });
        std.debug.print("      This function is still a stub. Implement it (see the lesson and STAGES.md), then re-run.\n\n", .{});
        linux.exit_group(1);
    }
    std.debug.print("      panic: {s}\n", .{msg});
    std.debug.defaultPanic(msg, ra);
}

fn onSigpipe(_: linux.SIG) callconv(.c) void {
    const m =
        "\n  ✗ process killed by SIGPIPE\n" ++
        "      A send/write hit a socket whose peer had gone away. Pass MSG.NOSIGNAL in the\n" ++
        "      SEND sqe's msg flags (rw_flags) so you get -EPIPE in the CQE instead.\n\n";
    _ = linux.write(2, m, m.len);
    linux.exit_group(1);
}

pub fn main(init: std.process.Init.Minimal) void {
    use_color = init.environ.getPosix("QUEST_COLOR") != null;
    var act: linux.Sigaction = .{
        .handler = .{ .handler = onSigpipe },
        .mask = linux.sigemptyset(),
        .flags = 0,
    };
    _ = linux.sigaction(.PIPE, &act, null);

    var passed: usize = 0;
    var skipped: usize = 0;
    var failed: usize = 0;

    for (builtin.test_functions) |t| {
        current = shortName(t.name);
        notes_len = 0;
        testing.allocator_instance = .{};
        testing.io_instance = .init(testing.allocator, .{
            .argv0 = .init(init.args),
            .environ = init.environ,
        });
        testing.environ = init.environ;
        testing.log_level = .warn;

        const result = t.func();

        testing.io_instance.deinit();
        const leaked = testing.allocator_instance.deinit() == .leak;

        if (result) |_| {
            if (leaked) {
                failed += 1;
                std.debug.print("  {s}✗{s} {s}\n      memory leak: something allocated with the test allocator was never freed (see trace above)\n", .{ c("31"), c("0"), current });
            } else {
                passed += 1;
                std.debug.print("  {s}✓{s} {s}\n", .{ c("32"), c("0"), current });
            }
        } else |err| switch (err) {
            error.SkipZigTest => {
                skipped += 1;
                std.debug.print("  {s}-{s} {s} (skipped)\n", .{ c("33"), c("0"), current });
                printNotes();
            },
            else => {
                failed += 1;
                std.debug.print("  {s}✗{s} {s}\n", .{ c("31"), c("0"), current });
                printNotes();
                if (err != error.CheckFailed) std.debug.print("      error: {s}\n", .{@errorName(err)});
                if (init.environ.getPosix("QUEST_TRACE") != null) {
                    if (@errorReturnTrace()) |trace| std.debug.dumpErrorReturnTrace(trace);
                }
            },
        }
    }

    std.debug.print("\n  {d} passed, {d} skipped, {d} failed\n", .{ passed, skipped, failed });
    if (failed != 0) std.process.exit(1);
}
