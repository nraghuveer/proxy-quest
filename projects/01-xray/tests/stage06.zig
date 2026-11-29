//! Stage 06: Echo on the ring. Implement ops.prepAccept/prepRecv/prepSend/
//! prepClose and everything in src/echo.zig.
//!
//! In these tests your EchoServer runs on the test's main thread; the clients
//! are plain blocking sockets on helper threads.
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const ops = xray.ops;
const echo = xray.echo;
const Ring = xray.Ring;
const Sqe = xray.ring.Sqe;

test "user_data encoding" {
    try h.expectEq("encode(.send, 7)", @as(u64, 0x0703), echo.encode(.send, 7), "bits 0..7 = op, bits 8..39 = connection index");
    try h.expectEq("encode(.accept, 0)", @as(u64, 1), echo.encode(.accept, 0), "");
    try h.expectEq("encode(.close, 0xFFFF_FFFF)", @as(u64, 0xFF_FFFF_FF04), echo.encode(.close, 0xFFFF_FFFF), "widen conn to u64 before shifting");
    const d = echo.decode(0x0702);
    try h.expectEq("decode(0x0702).op", echo.Op.recv, d.op, "");
    try h.expectEq("decode(0x0702).conn", @as(u32, 7), d.conn, "");
    const r = echo.decode(echo.encode(.close, 123456));
    try h.check(r.op == .close and r.conn == 123456, "decode(encode(.close, 123456)) gave {any}", .{r});
}

test "prepAccept / prepRecv / prepSend / prepClose fields" {
    var sqe: Sqe = undefined;
    var addr: linux.sockaddr = undefined;
    var alen: linux.socklen_t = @sizeOf(linux.sockaddr);
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepAccept(&sqe, 3, &addr, &alen, linux.SOCK.CLOEXEC, 11);
    try h.expectEq("ACCEPT opcode", linux.IORING_OP.ACCEPT, sqe.opcode, "");
    try h.expectEq("ACCEPT fd", @as(i32, 3), sqe.fd, "");
    try h.expectEq("ACCEPT addr", @as(u64, @intFromPtr(&addr)), sqe.addr, "");
    try h.expectEq("ACCEPT off", @as(u64, @intFromPtr(&alen)), sqe.off, "ACCEPT takes a POINTER to the socklen_t in sqe.off (addr2)");
    try h.expectEq("ACCEPT rw_flags", @as(u32, linux.SOCK.CLOEXEC), sqe.rw_flags, "accept4 flags go in rw_flags");
    try h.expectEq("ACCEPT len", @as(u32, 0), sqe.len, "");
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepAccept(&sqe, 3, null, null, 0, 12);
    try h.expectEq("ACCEPT(null) addr", @as(u64, 0), sqe.addr, "");
    try h.expectEq("ACCEPT(null) off", @as(u64, 0), sqe.off, "");

    var buf: [64]u8 = undefined;
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepRecv(&sqe, 4, &buf, 0, 13);
    try h.expectEq("RECV opcode", linux.IORING_OP.RECV, sqe.opcode, "");
    try h.expectEq("RECV addr", @as(u64, @intFromPtr(&buf)), sqe.addr, "");
    try h.expectEq("RECV len", @as(u32, 64), sqe.len, "");
    try h.expectEq("RECV off", @as(u64, 0), sqe.off, "");
    try h.expectEq("RECV rw_flags", @as(u32, 0), sqe.rw_flags, "");
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepSend(&sqe, 4, buf[0..10], linux.MSG.NOSIGNAL, 14);
    try h.expectEq("SEND opcode", linux.IORING_OP.SEND, sqe.opcode, "");
    try h.expectEq("SEND len", @as(u32, 10), sqe.len, "");
    try h.expectEq("SEND rw_flags", @as(u32, linux.MSG.NOSIGNAL), sqe.rw_flags, "msg flags (MSG.NOSIGNAL) go in rw_flags");
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepClose(&sqe, 9, 15);
    try h.expectEq("CLOSE opcode", linux.IORING_OP.CLOSE, sqe.opcode, "");
    try h.expectEq("CLOSE fd", @as(i32, 9), sqe.fd, "");
    try h.expectEq("CLOSE user_data", @as(u64, 15), sqe.user_data, "");
    try h.expectEq("CLOSE addr", @as(u64, 0), sqe.addr, "");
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

/// Ring + listener + EchoServer, all on the test thread.
const Fixture = struct {
    ring: Ring,
    lfd: linux.fd_t,
    port: u16,
    server: echo.EchoServer,
    sends: SendChecker,

    fn init(self: *Fixture, opts: echo.Options) !void {
        self.ring = try h.must("Ring.init(64)", Ring.init(64, .{}));
        errdefer self.ring.deinit();
        self.sends = .{};
        self.ring.observer = self.sends.observer();
        self.lfd = try h.must("listenTcp", xray.net.listenTcp(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, 128));
        self.port = try h.must("localPort", xray.net.localPort(self.lfd));
        self.server = try h.must("EchoServer.init", echo.EchoServer.init(std.testing.allocator, &self.ring, self.lfd, opts));
    }

    fn deinit(self: *Fixture) void {
        self.server.deinit();
        xray.sys.close(self.lfd);
        self.ring.deinit();
    }
};

const Client = struct {
    port: u16,
    messages: usize = 1,
    size: usize = 12,
    err: ?anyerror = null,

    fn run(self: *Client) void {
        self.body() catch |e| {
            self.err = e;
        };
    }

    fn body(self: *Client) !void {
        const fd = try h.connectTo(self.port);
        defer h.close(fd);
        var out: [4096]u8 = undefined;
        var in: [4096]u8 = undefined;
        for (0..self.messages) |m| {
            const len = @min(out.len, self.size + m % 97);
            h.fillPattern(out[0..len], @truncate(m));
            h.sendAll(fd, out[0..len]) catch |e| return h.fail("client: send failed: {s}", .{@errorName(e)});
            h.recvExact(fd, in[0..len]) catch |e| return h.fail("client: waiting for the echo of message {d} ({d} bytes) failed: {s}", .{ m, len, @errorName(e) });
            if (!std.mem.eql(u8, in[0..len], out[0..len])) return h.fail("client: message {d} came back different", .{m});
        }
    }
};

fn spawn(c: *Client) !std.Thread {
    return std.Thread.spawn(.{}, Client.run, .{c}) catch h.fail("could not spawn client thread", .{});
}

test "echo one message" {
    var wd: h.Watchdog = undefined;
    wd.start(10, "EchoServer.run never returned: after the client closes, RECV completes with res = 0; you must CLOSE the fd and count the connection as closed");
    defer wd.stop();
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();

    const Hello = struct {
        fn run(port: u16, err: *?anyerror) void {
            body(port) catch |e| {
                err.* = e;
            };
        }
        fn body(port: u16) !void {
            const fd = try h.connectTo(port);
            defer h.close(fd);
            try h.sendAll(fd, "hello, ring!");
            var buf: [12]u8 = undefined;
            h.recvExact(fd, &buf) catch |e| return h.fail("client: no echo received ({s})", .{@errorName(e)});
            try h.expectStr("echo", "hello, ring!", &buf, "");
        }
    };
    var err: ?anyerror = null;
    const t = std.Thread.spawn(.{}, Hello.run, .{ f.port, &err }) catch return h.fail("spawn failed", .{});
    const run_result = f.server.run(.{ .max_connections = 1 });
    t.join();
    try h.must("server.run", run_result);
    try f.sends.verify();
    if (err) |e| return e;
    try h.expectEq("server.accepted", @as(u64, 1), f.server.accepted, "");
    try h.expectEq("server.closed", @as(u64, 1), f.server.closed, "");
    try h.expectEq("server.active", @as(u32, 0), f.server.active, "");
    try h.expectEq("server.bytes_echoed", @as(u64, 12), f.server.bytes_echoed, "add c.len to bytes_echoed once a message has been fully sent back");
}

test "echo 200 messages on one connection" {
    var wd: h.Watchdog = undefined;
    wd.start(10, "echo of many messages hung: after a SEND completes, post the next RECV");
    defer wd.stop();
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var c: Client = .{ .port = f.port, .messages = 200, .size = 1 };
    const t = try spawn(&c);
    const r = f.server.run(.{ .max_connections = 1 });
    t.join();
    try h.must("server.run", r);
    try f.sends.verify();
    if (c.err) |e| return e;
}

test "8 concurrent clients" {
    var wd: h.Watchdog = undefined;
    wd.start(15, "8 concurrent clients hung: keep exactly one ACCEPT armed (re-arm it on every ACCEPT completion)");
    defer wd.stop();
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    var clients: [8]Client = undefined;
    var threads: [8]std.Thread = undefined;
    for (&clients, &threads) |*c, *t| {
        c.* = .{ .port = f.port, .messages = 50, .size = 100 };
        t.* = try spawn(c);
    }
    const r = f.server.run(.{ .max_connections = 8 });
    for (threads) |t| t.join();
    try h.must("server.run", r);
    try f.sends.verify();
    for (clients) |c| if (c.err) |e| return e;
    try h.expectEq("accepted", @as(u64, 8), f.server.accepted, "");
    try h.expectEq("closed", @as(u64, 8), f.server.closed, "");
    try h.expectEq("active", @as(u32, 0), f.server.active, "");
}

test "256 KiB payload survives short reads and writes" {
    const gpa = std.testing.allocator;
    var wd: h.Watchdog = undefined;
    wd.start(15, "large payload hung: a SEND may complete short (0 < res < len); send the rest before the next RECV");
    defer wd.stop();
    var f: Fixture = undefined;
    try f.init(.{ .buf_size = 4096 });
    defer f.deinit();

    const Big = struct {
        fn run(port: u16, out: []const u8, in: []u8, err: *?anyerror) void {
            const fd = h.connectTo(port) catch |e| {
                err.* = e;
                return;
            };
            defer h.close(fd);
            h.sendRecvConcurrent(fd, out, in) catch |e| {
                h.note("client: 256 KiB round trip failed: {s}", .{@errorName(e)});
                err.* = e;
            };
        }
    };
    const out = try gpa.alloc(u8, 256 * 1024);
    defer gpa.free(out);
    const in = try gpa.alloc(u8, out.len);
    defer gpa.free(in);
    h.fillPattern(out, 99);
    var err: ?anyerror = null;
    const t = std.Thread.spawn(.{}, Big.run, .{ f.port, out, in, &err }) catch return h.fail("spawn failed", .{});
    const r = f.server.run(.{ .max_connections = 1 });
    t.join();
    try h.must("server.run", r);
    try f.sends.verify();
    if (err) |e| return e;
    try h.check(std.mem.eql(u8, in, out), "the echoed 256 KiB differ from what was sent", .{});
    try h.expectEq("bytes_echoed", @as(u64, out.len), f.server.bytes_echoed, "");
}

test "clients that leave without a word, or with a reset" {
    var wd: h.Watchdog = undefined;
    wd.start(10, "a silent or reset client was never closed: RECV res == 0 (EOF) and res < 0 (e.g. -ECONNRESET) both mean CLOSE");
    defer wd.stop();
    var f: Fixture = undefined;
    try f.init(.{});
    defer f.deinit();
    const Rude = struct {
        fn run(port: u16) void {
            if (h.connectTo(port)) |fd| h.close(fd) else |_| {}
            if (h.connectTo(port)) |fd| {
                h.sendAll(fd, "bye") catch {};
                h.closeReset(fd);
            } else |_| {}
        }
    };
    const t = std.Thread.spawn(.{}, Rude.run, .{f.port}) catch return h.fail("spawn failed", .{});
    const r = f.server.run(.{ .max_connections = 2 });
    t.join();
    try h.must("server.run", r);
    try f.sends.verify();
    try h.expectEq("closed", @as(u64, 2), f.server.closed, "");
    try h.expectEq("active", @as(u32, 0), f.server.active, "");
}

test "connection slots are reused" {
    var wd: h.Watchdog = undefined;
    wd.start(10, "slot reuse hung: return a slot to the free list when its CLOSE completes");
    defer wd.stop();
    var f: Fixture = undefined;
    try f.init(.{ .max_conns = 2 });
    defer f.deinit();
    const Seq = struct {
        fn run(port: u16, err: *?anyerror) void {
            for (0..6) |_| {
                var c: Client = .{ .port = port, .messages = 3 };
                c.run();
                if (c.err) |e| {
                    err.* = e;
                    return;
                }
                // Give the server a moment to process the close before reconnecting.
                h.sleepMs(20);
            }
        }
    };
    var err: ?anyerror = null;
    const t = std.Thread.spawn(.{}, Seq.run, .{ f.port, &err }) catch return h.fail("spawn failed", .{});
    const r = f.server.run(.{ .max_connections = 6 });
    t.join();
    try h.must("server.run", r);
    try f.sends.verify();
    if (err) |e| return e;
    try h.expectEq("accepted with only 2 slots", @as(u64, 6), f.server.accepted, "");
    try h.expectEq("rejected", @as(u64, 0), f.server.rejected, "");
    try h.expectEq("free slots at the end", @as(usize, 2), f.server.free_slots.items.len, "");
}
