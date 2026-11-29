// p2_errors.zig: every example from primer P2 "Errors in depth".
// Run: zig test p2_errors.zig
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux; // only the E enum and errno(): pure functions, fine on macOS

// ---------------------------------------------------------------------------
// 1. Error sets: declaring, merging, coercing
// ---------------------------------------------------------------------------

const ParseError = error{ InvalidPort, Empty };
const NetError = error{ ConnectionRefused, Timeout };
const ProxyError = ParseError || NetError; // union of the two sets

fn parsePort(s: []const u8) ParseError!u16 {
    if (s.len == 0) return error.Empty;
    const n = std.fmt.parseInt(u16, s, 10) catch return error.InvalidPort;
    if (n == 0) return error.InvalidPort;
    return n;
}

fn connectTo(port: u16) NetError!void {
    if (port == 9) return error.ConnectionRefused; // the "discard" port: pretend nobody's home
}

fn dial(s: []const u8) ProxyError!u16 {
    const port = try parsePort(s); // ParseError coerces into ProxyError
    try connectTo(port); // so does NetError
    return port;
}

test "merged error sets" {
    try testing.expectEqual(@as(u16, 8080), try dial("8080"));
    try testing.expectError(error.InvalidPort, dial("80x"));
    try testing.expectError(error.ConnectionRefused, dial("9"));
    // error.InvalidPort is *the same value* in every set that names it:
    const a: ParseError = error.InvalidPort;
    const b: ProxyError = error.InvalidPort;
    try testing.expect(a == b);
}

test "a subset coerces up, a superset needs a check" {
    const narrow: ParseError = error.Empty;
    const wide: anyerror = narrow; // always fine
    try testing.expectEqual(@as(anyerror, error.Empty), wide);
    // Going down needs @errorCast, which is safety-checked at runtime:
    const back: ParseError = @errorCast(wide);
    try testing.expectEqual(error.Empty, back);
}

// ---------------------------------------------------------------------------
// 2. Inferred error sets
// ---------------------------------------------------------------------------

fn parseBoth(a: []const u8, b: []const u8) ![2]u16 {
    // `!` with no set: the compiler infers ParseError from the `try`s.
    return .{ try parsePort(a), try parsePort(b) };
}

test "inferred error sets are real, named-by-the-compiler sets" {
    const E = @typeInfo(@typeInfo(@TypeOf(parseBoth)).@"fn".return_type.?).error_union.error_set;
    const names = comptime blk: {
        const errs = @typeInfo(E).error_set.?;
        var out: [errs.len][]const u8 = undefined;
        for (errs, 0..) |e, i| out[i] = e.name;
        break :blk out;
    };
    try testing.expectEqual(@as(usize, 2), names.len);
    try testing.expectEqualStrings("InvalidPort", names[0]);
    try testing.expectEqualStrings("Empty", names[1]);
}

// Mutual recursion needs an explicit set: with `!bool` on both, each
// function's inferred set would depend on the other's ("dependency loop").
const WalkError = error{TooDeep};
fn even(n: u8) WalkError!bool {
    if (n > 100) return error.TooDeep;
    return if (n == 0) true else odd(n - 1);
}
fn odd(n: u8) WalkError!bool {
    return if (n == 0) false else even(n - 1);
}

test "mutually recursive functions spell out their error set" {
    try testing.expect(try even(10));
    try testing.expect(!(try even(7)));
    try testing.expectError(error.TooDeep, even(200));
}

// ---------------------------------------------------------------------------
// 3. Handling: try, catch, if/else, switch
// ---------------------------------------------------------------------------

test "catch with a default, catch with a switch" {
    const p1 = parsePort("") catch 8080;
    try testing.expectEqual(@as(u16, 8080), p1);

    const p2 = parsePort("nope") catch |err| switch (err) {
        error.Empty => 80,
        error.InvalidPort => 443,
    };
    try testing.expectEqual(@as(u16, 443), p2);

    if (parsePort("9000")) |port| {
        try testing.expectEqual(@as(u16, 9000), port);
    } else |err| {
        std.debug.print("unexpected: {s}\n", .{@errorName(err)});
        return error.TestUnexpectedResult;
    }
}

test "@errorName and {t}" {
    const err: anyerror = error.ConnectionRefused;
    try testing.expectEqualStrings("ConnectionRefused", @errorName(err));
    var buf: [64]u8 = undefined;
    const s = try std.fmt.bufPrint(&buf, "failed: {t}", .{err});
    try testing.expectEqualStrings("failed: ConnectionRefused", s);
}

// ---------------------------------------------------------------------------
// 4. defer / errdefer ordering
// ---------------------------------------------------------------------------

const Log = struct {
    buf: [128]u8 = undefined,
    len: usize = 0,
    fn add(self: *Log, s: []const u8) void {
        @memcpy(self.buf[self.len..][0..s.len], s);
        self.len += s.len;
    }
    fn str(self: *const Log) []const u8 {
        return self.buf[0..self.len];
    }
};

fn setupRing(log: *Log, fail_at: u8) error{Boom}!void {
    log.add("fd ");
    errdefer log.add("close-fd ");
    if (fail_at == 1) return error.Boom;

    log.add("map ");
    errdefer log.add("unmap ");
    defer log.add("tmp-free ");
    if (fail_at == 2) return error.Boom;

    log.add("ok ");
}

test "errdefer runs only on error, in reverse order" {
    var ok: Log = .{};
    try setupRing(&ok, 0);
    try testing.expectEqualStrings("fd map ok tmp-free ", ok.str());

    var early: Log = .{};
    try testing.expectError(error.Boom, setupRing(&early, 1));
    try testing.expectEqualStrings("fd close-fd ", early.str());

    var late: Log = .{};
    try testing.expectError(error.Boom, setupRing(&late, 2));
    // LIFO: the defer registered last runs first, then the errdefers.
    try testing.expectEqualStrings("fd map tmp-free unmap close-fd ", late.str());
}

fn allocTwo(gpa: std.mem.Allocator, fail: bool) ![]u8 {
    const a = try gpa.alloc(u8, 16);
    errdefer gpa.free(a);
    const b = try gpa.alloc(u8, 16);
    defer gpa.free(b); // b is scratch: always freed
    if (fail) return error.Unlucky;
    return a; // caller owns `a`
}

test "errdefer prevents leaks on the error path" {
    const a = try allocTwo(testing.allocator, false);
    testing.allocator.free(a);
    try testing.expectError(error.Unlucky, allocTwo(testing.allocator, true));
    // testing.allocator would report a leak if `errdefer gpa.free(a)` were missing.
}

test "errdefer can capture the error" {
    var seen: ?anyerror = null;
    const f = struct {
        fn run(out: *?anyerror) !void {
            errdefer |err| out.* = err;
            return error.Timeout;
        }
    }.run;
    try testing.expectError(error.Timeout, f(&seen));
    try testing.expectEqual(@as(?anyerror, error.Timeout), seen);
}

// ---------------------------------------------------------------------------
// 5. Raw syscalls: -errno in a usize
// ---------------------------------------------------------------------------

/// What a raw Linux syscall hands back for "failed with errno e".
fn fakeFailure(e: linux.E) usize {
    return @bitCast(-@as(isize, @intFromEnum(e)));
}

test "the -errno convention" {
    const rc = fakeFailure(.INVAL);
    try testing.expectEqual(@as(usize, 0xffff_ffff_ffff_ffea), rc); // -22 as usize on 64-bit
    try testing.expectEqual(linux.E.INVAL, linux.errno(rc));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(3)); // an fd
    // -4096 is NOT an error: only -4095..-1 are.
    const big: usize = @bitCast(@as(isize, -4096));
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(big));
}

/// A tiny wrapper in the std.posix style, for an imaginary "open a socket"
/// syscall. (Stage 01's sys.unwrap does the same job with its own table.)
const SocketError = error{ AccessDenied, ProcessFdQuotaExceeded, AddressFamilyNotSupported, Unexpected };

fn socketResult(rc: usize) SocketError!i32 {
    return switch (linux.errno(rc)) {
        .SUCCESS => @intCast(rc),
        .ACCES, .PERM => error.AccessDenied,
        .MFILE => error.ProcessFdQuotaExceeded,
        .AFNOSUPPORT => error.AddressFamilyNotSupported,
        .FAULT => unreachable, // we never pass a bad pointer: that's our bug, not the world's
        else => error.Unexpected,
    };
}

test "mapping errno to a Zig error set" {
    try testing.expectEqual(@as(i32, 5), try socketResult(5));
    try testing.expectError(error.AccessDenied, socketResult(fakeFailure(.PERM)));
    try testing.expectError(error.AccessDenied, socketResult(fakeFailure(.ACCES)));
    try testing.expectError(error.ProcessFdQuotaExceeded, socketResult(fakeFailure(.MFILE)));
    try testing.expectError(error.Unexpected, socketResult(fakeFailure(.PIPE)));
}

// io_uring CQEs carry the same convention, but in an i32.
test "cqe.res: sign-extend before decoding" {
    const res: i32 = -9; // EBADF
    const wrong: usize = @as(u32, @bitCast(res)); // zero-extended: 0x00000000_fffffff7
    const right: usize = @bitCast(@as(isize, res)); // sign-extended
    try testing.expectEqual(linux.E.SUCCESS, linux.errno(wrong)); // looks like success!
    try testing.expectEqual(linux.E.BADF, linux.errno(right));
}

// ---------------------------------------------------------------------------
// 6. Errors carry no payload: the diagnostics out-parameter
// ---------------------------------------------------------------------------

const Diagnostics = struct {
    /// 0-based index of the bad item in the list.
    index: usize = 0,
    /// The offending text (points into the caller's input).
    item: []const u8 = "",
};

fn parsePortList(
    gpa: std.mem.Allocator,
    csv: []const u8,
    diag: ?*Diagnostics,
) (ParseError || std.mem.Allocator.Error)![]u16 {
    var list: std.ArrayList(u16) = .empty;
    errdefer list.deinit(gpa);
    var it = std.mem.splitScalar(u8, csv, ',');
    var i: usize = 0;
    while (it.next()) |raw| : (i += 1) {
        const item = std.mem.trim(u8, raw, " ");
        const port = parsePort(item) catch |err| {
            if (diag) |d| d.* = .{ .index = i, .item = item };
            return err;
        };
        try list.append(gpa, port);
    }
    return list.toOwnedSlice(gpa);
}

test "diagnostics tell you *where*" {
    const gpa = testing.allocator;
    var diag: Diagnostics = .{};
    try testing.expectError(error.InvalidPort, parsePortList(gpa, "80, 443, 8o8o, 9000", &diag));
    try testing.expectEqual(@as(usize, 2), diag.index);
    try testing.expectEqualStrings("8o8o", diag.item);

    // Callers that don't care pass null.
    const ok = try parsePortList(gpa, "80,443", null);
    defer gpa.free(ok);
    try testing.expectEqualSlices(u16, &.{ 80, 443 }, ok);
}

/// Alternative: the result *is* a tagged union when failure is a normal outcome.
const Probe = union(enum) {
    open: u16,
    closed: struct { port: u16, errno: linux.E },
};

test "a union result for expected failures" {
    const r: Probe = .{ .closed = .{ .port = 9, .errno = .CONNREFUSED } };
    switch (r) {
        .open => return error.TestUnexpectedResult,
        .closed => |c| try testing.expectEqual(linux.E.CONNREFUSED, c.errno),
    }
}
