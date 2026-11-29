//! Stage 07: The first reverse proxy. Implement ops.prepConnect,
//! ops.prepShutdown and everything in src/proxy.zig.
//!
//! Your Proxy runs on the test's main thread; the upstream (harness.Upstream)
//! and the clients are plain blocking sockets on helper threads.
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const ops = xray.ops;
const proxy = xray.proxy;
const Ring = xray.Ring;
const Sqe = xray.ring.Sqe;

test "user_data encoding and CONNECT / SHUTDOWN fields" {
    try h.expectEq("encode(.send_client, 5)", @as(u64, 0x0506), proxy.encode(.send_client, 5), "bits 0..7 = op, bits 8..39 = session index");
    const d = proxy.decode(proxy.encode(.close_upstream, 42));
    try h.check(d.op == .close_upstream and d.session == 42, "decode(encode(.close_upstream, 42)) gave {any}", .{d});

    var sqe: Sqe = undefined;
    var sa: linux.sockaddr.in = .{ .port = 0, .addr = 0 };
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepConnect(&sqe, 7, @ptrCast(&sa), @sizeOf(linux.sockaddr.in), 99);
    try h.expectEq("CONNECT opcode", linux.IORING_OP.CONNECT, sqe.opcode, "");
    try h.expectEq("CONNECT fd", @as(i32, 7), sqe.fd, "");
    try h.expectEq("CONNECT addr", @as(u64, @intFromPtr(&sa)), sqe.addr, "");
    try h.expectEq("CONNECT off", @as(u64, @sizeOf(linux.sockaddr.in)), sqe.off, "CONNECT wants the address LENGTH itself in sqe.off (not a pointer, unlike ACCEPT)");
    try h.expectEq("CONNECT len", @as(u32, 0), sqe.len, "");
    try h.expectEq("CONNECT user_data", @as(u64, 99), sqe.user_data, "");
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepShutdown(&sqe, 8, linux.SHUT.WR, 100);
    try h.expectEq("SHUTDOWN opcode", linux.IORING_OP.SHUTDOWN, sqe.opcode, "");
    try h.expectEq("SHUTDOWN fd", @as(i32, 8), sqe.fd, "");
    try h.expectEq("SHUTDOWN len (how)", @as(u32, linux.SHUT.WR), sqe.len, "`how` goes in sqe.len");
    try h.expectEq("SHUTDOWN addr", @as(u64, 0), sqe.addr, "");
}

/// Observer that inspects every SEND SQE your code publishes.
const SendChecker = struct {
    sends: u32 = 0,
    without_nosignal: u32 = 0,

    fn observer(self: *SendChecker) xray.ring.Observer {
        return .{ .ctx = self, .on_submit = onSubmit, .on_complete = onComplete };
    }
    fn onSubmit(ctx: *anyopaque, sqe: *const Sqe, now: u64) void {
        _ = now;
        const self: *SendChecker = @ptrCast(@alignCast(ctx));
        if (sqe.opcode != .SEND) return;
        self.sends += 1;
        if (sqe.rw_flags & linux.MSG.NOSIGNAL == 0) self.without_nosignal += 1;
    }
    fn onComplete(ctx: *anyopaque, cqe: *const xray.ring.Cqe, now: u64) void {
        _ = ctx;
        _ = cqe;
        _ = now;
    }
    fn verify(self: *const SendChecker) !void {
        try h.check(self.without_nosignal == 0, "{d} of {d} SEND SQEs were published without MSG.NOSIGNAL in rw_flags. Writing to a socket whose peer is gone then raises SIGPIPE, which kills the whole process", .{ self.without_nosignal, self.sends });
    }
};

const Fixture = struct {
    ring: Ring,
    lfd: linux.fd_t,
    port: u16,
    p: proxy.Proxy,
    sends: SendChecker,

    fn init(self: *Fixture, upstream_port: u16, opts: proxy.Options) !void {
        self.ring = try h.must("Ring.init(128)", Ring.init(128, .{}));
        errdefer self.ring.deinit();
        self.sends = .{};
        self.ring.observer = self.sends.observer();
        self.lfd = try h.must("listenTcp", xray.net.listenTcp(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, 128));
        self.port = try h.must("localPort", xray.net.localPort(self.lfd));
        self.p = try h.must("Proxy.init", proxy.Proxy.init(std.testing.allocator, &self.ring, self.lfd, .{ .ip = .{ 127, 0, 0, 1 }, .port = upstream_port }, opts));
    }

    fn deinit(self: *Fixture) void {
        self.p.deinit();
        xray.sys.close(self.lfd);
        self.ring.deinit();
    }

    fn expectClean(self: *Fixture, sessions: u64) !void {
        try self.sends.verify();
        try h.expectEq("proxy.completed", sessions, self.p.completed, "");
        try h.expectEq("proxy.active", @as(u32, 0), self.p.active, "free a session only when both CLOSEs have completed");
        for (self.p.sessions, 0..) |s, i| {
            try h.check(s.state == .free, "session {d} is in state .{t} after run() returned", .{ i, s.state });
        }
        try h.expectEq("free slots", self.p.sessions.len, self.p.free_slots.items.len, "every slot must be back on the free list");
    }
};

/// Run `func(args...)` on a thread while the proxy serves `sessions` sessions.
fn runWith(f: *Fixture, sessions: u64, comptime func: anytype, args: anytype) !void {
    const t = std.Thread.spawn(.{}, func, args) catch return h.fail("spawn failed", .{});
    const r = f.p.run(.{ .max_sessions = sessions });
    t.join();
    try h.must("proxy.run", r);
}

const Result = struct { err: ?anyerror = null };

test "bytes flow client -> upstream -> client" {
    var wd: h.Watchdog = undefined;
    wd.start(10, "proxy round-trip hung. After ACCEPT: create the upstream socket, CONNECT, then RECV on both sides");
    defer wd.stop();
    var up: h.Upstream = undefined;
    try h.must("start upstream", up.start(.upper));
    defer up.stop();
    var f: Fixture = undefined;
    try f.init(up.port(), .{});
    defer f.deinit();

    const C = struct {
        fn run(port: u16, res: *Result) void {
            body(port) catch |e| {
                res.err = e;
            };
        }
        fn body(port: u16) !void {
            const fd = try h.connectTo(port);
            defer h.close(fd);
            try h.sendAll(fd, "hello proxy");
            var buf: [11]u8 = undefined;
            h.recvExact(fd, &buf) catch |e| return h.fail("client: no reply through the proxy ({s})", .{@errorName(e)});
            try h.expectStr("reply (the upstream upper-cases)", "HELLO PROXY", &buf, "the reply must come from the upstream, through your proxy");
        }
    };
    var res: Result = .{};
    try runWith(&f, 1, C.run, .{ f.port, &res });
    if (res.err) |e| return e;
    try f.expectClean(1);
    try h.expectEq("bytes_c2u", @as(u64, 11), f.p.bytes_c2u, "");
    try h.expectEq("bytes_u2c", @as(u64, 11), f.p.bytes_u2c, "");
}

const half_close_hint_body = "When RECV from the client returns 0, do not end the session: SHUTDOWN(SHUT_WR) the upstream fd (half_closes += 1) and keep the upstream -> client pipe running until the upstream's own EOF, then forward that one the same way";
const half_close_hint = "hint: the upstream answers only after it sees EOF, and the client gives up after 5 s. " ++ half_close_hint_body;

test "half-close is forwarded in both directions" {
    const gpa = std.testing.allocator;
    var wd: h.Watchdog = undefined;
    wd.start(10, "half-close hung: when RECV from the client returns 0, SHUTDOWN(SHUT_WR) the upstream (and vice versa); the upstream only answers after it sees EOF");
    defer wd.stop();
    var up: h.Upstream = undefined;
    try h.must("start upstream", up.start(.reverse_on_eof));
    defer up.stop();
    var f: Fixture = undefined;
    try f.init(up.port(), .{});
    defer f.deinit();

    const C = struct {
        fn run(port: u16, out: []const u8, res: *Result, got: *[]u8) void {
            body(port, out, got) catch |e| {
                res.err = e;
            };
        }
        fn body(port: u16, out: []const u8, got: *[]u8) !void {
            const fd = try h.connectTo(port);
            defer h.close(fd);
            try h.sendAll(fd, out);
            h.shutdownWrite(fd);
            got.* = h.recvUntilEof(std.testing.allocator, fd, 1 << 20) catch |e| return h.fail("client: reading the reply failed: {s}\n" ++ half_close_hint, .{@errorName(e)});
        }
    };
    const out = try gpa.alloc(u8, 100 * 1024);
    defer gpa.free(out);
    h.fillPattern(out, 5);
    var got: []u8 = &.{};
    var res: Result = .{};
    try runWith(&f, 1, C.run, .{ f.port, out, &res, &got });
    defer if (got.len > 0) gpa.free(got);
    if (res.err) |e| return e;
    try h.expectEq("reply length", out.len, got.len, "the upstream replies only after it sees EOF, so a short or empty reply usually means the half-close was not forwarded. " ++ half_close_hint_body);
    std.mem.reverse(u8, out);
    try h.check(std.mem.eql(u8, got, out), "the reply is not the reversed request", .{});
    try h.expectEq("half_closes", @as(u64, 2), f.p.half_closes, "one EOF forwarded each way");
    try f.expectClean(1);
}

test "1 MiB each way with backpressure" {
    const gpa = std.testing.allocator;
    var wd: h.Watchdog = undefined;
    wd.start(20, "1 MiB transfer hung: handle short SENDs (send the remainder) and only RECV again once the buffer is fully sent");
    defer wd.stop();
    var up: h.Upstream = undefined;
    try h.must("start upstream", up.start(.echo));
    defer up.stop();
    var f: Fixture = undefined;
    try f.init(up.port(), .{ .buf_size = 8192 });
    defer f.deinit();

    const C = struct {
        fn run(port: u16, out: []const u8, in: []u8, res: *Result) void {
            const fd = h.connectTo(port) catch |e| {
                res.err = e;
                return;
            };
            defer h.close(fd);
            h.sendRecvConcurrent(fd, out, in) catch |e| {
                h.note("client: 1 MiB round trip failed: {s}", .{@errorName(e)});
                res.err = e;
            };
        }
    };
    const out = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(out);
    const in = try gpa.alloc(u8, out.len);
    defer gpa.free(in);
    h.fillPattern(out, 77);
    var res: Result = .{};
    try runWith(&f, 1, C.run, .{ f.port, out, in, &res });
    if (res.err) |e| return e;
    try h.check(std.mem.eql(u8, in, out), "1 MiB came back corrupted", .{});
    try h.expectEq("bytes_c2u", @as(u64, out.len), f.p.bytes_c2u, "");
    try h.expectEq("bytes_u2c", @as(u64, out.len), f.p.bytes_u2c, "");
    try f.expectClean(1);
}

test "4 concurrent sessions" {
    var wd: h.Watchdog = undefined;
    wd.start(15, "concurrent sessions hung");
    defer wd.stop();
    var up: h.Upstream = undefined;
    try h.must("start upstream", up.start(.upper));
    defer up.stop();
    var f: Fixture = undefined;
    try f.init(up.port(), .{});
    defer f.deinit();

    const C = struct {
        fn run(port: u16, id: u8, res: *Result) void {
            body(port, id) catch |e| {
                res.err = e;
            };
        }
        fn body(port: u16, id: u8) !void {
            const fd = try h.connectTo(port);
            defer h.close(fd);
            var msg: [32]u8 = undefined;
            var want: [32]u8 = undefined;
            var got: [32]u8 = undefined;
            for (0..20) |i| {
                const m = std.fmt.bufPrint(&msg, "client {d} message {d}", .{ id, i }) catch unreachable;
                for (m, 0..) |c, k| want[k] = std.ascii.toUpper(c);
                try h.sendAll(fd, m);
                h.recvExact(fd, got[0..m.len]) catch |e| return h.fail("client {d}: no reply to message {d}: {s}", .{ id, i, @errorName(e) });
                if (!std.mem.eql(u8, got[0..m.len], want[0..m.len])) return h.fail("client {d}: got \"{s}\" expected \"{s}\" (sessions mixed up?)", .{ id, got[0..m.len], want[0..m.len] });
            }
        }
    };
    const All = struct {
        fn run(port: u16, res: *[4]Result) void {
            var ts: [4]?std.Thread = @splat(null);
            for (&ts, 0..) |*t, i| t.* = std.Thread.spawn(.{}, C.run, .{ port, @as(u8, @intCast(i)), &res[i] }) catch null;
            for (ts) |t| if (t) |th| th.join();
        }
    };
    var res: [4]Result = @splat(.{});
    try runWith(&f, 4, All.run, .{ f.port, &res });
    for (res) |r| if (r.err) |e| return e;
    try f.expectClean(4);
    try h.expectEq("accepted", @as(u64, 4), f.p.accepted, "");
}

test "upstream refuses: the client gets EOF and the session is cleaned up" {
    var wd: h.Watchdog = undefined;
    wd.start(10, "a failed CONNECT (res < 0) must tear the session down: close the client too");
    defer wd.stop();
    const dead = try h.must("deadPort", h.deadPort());
    var f: Fixture = undefined;
    try f.init(dead, .{});
    defer f.deinit();

    const C = struct {
        fn run(port: u16, res: *Result) void {
            const fd = h.connectTo(port) catch |e| {
                res.err = e;
                return;
            };
            defer h.close(fd);
            var buf: [16]u8 = undefined;
            const n = h.recvSome(fd, &buf) catch |e| switch (e) {
                error.Closed => 0, // ECONNRESET is fine too
                else => {
                    h.note("client: expected EOF from the proxy, got {s}", .{@errorName(e)});
                    res.err = e;
                    return;
                },
            };
            if (n != 0) {
                h.note("client: expected EOF, got {d} bytes", .{n});
                res.err = error.CheckFailed;
            }
        }
    };
    var res: Result = .{};
    try runWith(&f, 1, C.run, .{ f.port, &res });
    if (res.err) |e| return e;
    try h.expectEq("upstream_failures", @as(u64, 1), f.p.upstream_failures, "count CONNECT completions with res < 0");
    try f.expectClean(1);
}

test "a client reset mid-stream does not kill the proxy (no SIGPIPE)" {
    var wd: h.Watchdog = undefined;
    wd.start(15, "after the client vanished the session never finished: a SEND error (-EPIPE/-ECONNRESET) must tear down the session, and teardown must wake the pending RECV on the other fd");
    defer wd.stop();
    var up: h.Upstream = undefined;
    try h.must("start upstream", up.start(.flood));
    defer up.stop();
    var f: Fixture = undefined;
    try f.init(up.port(), .{});
    defer f.deinit();

    const C = struct {
        fn run(port: u16, res: *Result) void {
            for (0..2) |round| {
                const fd = h.connectTo(port) catch |e| {
                    res.err = e;
                    return;
                };
                var buf: [64 * 1024]u8 = undefined;
                h.recvExact(fd, &buf) catch |e| {
                    h.note("client {d}: did not receive the upstream's flood through the proxy: {s}", .{ round, @errorName(e) });
                    res.err = e;
                    h.close(fd);
                    return;
                };
                if (round == 0) h.closeReset(fd) else h.close(fd);
            }
        }
    };
    var res: Result = .{};
    try runWith(&f, 2, C.run, .{ f.port, &res });
    if (res.err) |e| return e;
    try f.expectClean(2);
}
