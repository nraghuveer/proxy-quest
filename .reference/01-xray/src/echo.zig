//! echo.zig: Stage 06, a TCP echo server driven entirely by the ring.
//!
//! Every in-flight operation carries a `user_data` that says *what* it was
//! (the `Op`) and *which connection* it belongs to (a slot index). When a CQE
//! comes back, `decode(cqe.user_data)` tells us which state machine to advance.
//!
//! Per-connection state machine:
//!
//!     ACCEPT ──> reading ──RECV n>0──> writing ──SEND all──> reading ...
//!                   │                     │ └─SEND short──> writing (rest)
//!                   └─RECV 0 / err──> closing <──SEND err──┘
//!                                       │ CLOSE done
//!                                       v
//!                                     free
const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const sys = @import("sys.zig");
const ring_mod = @import("ring.zig");
const ops = @import("ops.zig");
const Ring = ring_mod.Ring;
const Cqe = ring_mod.Cqe;

pub const Op = enum(u8) {
    accept = 1,
    recv = 2,
    send = 3,
    close = 4,
    _,
};

/// Stage 06. Pack an op and a connection slot into a user_data:
/// bits 0..7 = @intFromEnum(op), bits 8..39 = conn. Example:
/// encode(.send, 7) == 0x0703.
pub fn encode(op: Op, conn: u32) u64 {
    return (@as(u64, conn) << 8) | @intFromEnum(op);
}

pub const Decoded = struct { op: Op, conn: u32 };

/// Stage 06. Inverse of `encode`.
pub fn decode(user_data: u64) Decoded {
    return .{
        .op = @enumFromInt(@as(u8, @truncate(user_data))),
        .conn = @truncate(user_data >> 8),
    };
}

pub const Options = struct {
    /// Maximum simultaneous connections. Extra accepted sockets are closed
    /// immediately (and counted in `rejected`).
    max_conns: u32 = 64,
    /// Per-connection buffer size.
    buf_size: u32 = 16 * 1024,
};

pub const RunLimits = struct {
    /// Return from `run` once this many connections have been fully closed.
    /// null = run forever.
    max_connections: ?u64 = null,
};

pub const State = enum { free, reading, writing, closing };

pub const Conn = struct {
    fd: sys.fd_t = -1,
    state: State = .free,
    /// This connection's slice of `EchoServer.bufs` (buf_size bytes).
    buf: []u8,
    /// Bytes received by the last RECV (the amount we must echo back).
    len: u32 = 0,
    /// How many of those `len` bytes have been sent so far.
    sent: u32 = 0,
};

pub const Error = sys.Error || Allocator.Error || error{ SubmissionQueueFull, AcceptFailed };

/// Reference-only: an `.accept` user_data with this conn index is the
/// EMFILE/ENFILE backoff TIMEOUT, not an ACCEPT (no real slot uses it).
const accept_backoff_tag: u32 = std.math.maxInt(u32);
/// How long to wait before accepting again after EMFILE/ENFILE. The kernel
/// copies the timespec when it starts the TIMEOUT, so a constant is fine.
const accept_backoff_ts: linux.kernel_timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };

pub const EchoServer = struct {
    gpa: Allocator,
    ring: *Ring,
    listen_fd: sys.fd_t,
    conns: []Conn,
    /// One big allocation, `max_conns * buf_size`, sliced into `Conn.buf`s.
    bufs: []u8,
    /// Free slot indices (unmanaged ArrayList used as a stack).
    free_slots: std.ArrayList(u32),
    accepted: u64 = 0,
    closed: u64 = 0,
    rejected: u64 = 0,
    active: u32 = 0,
    bytes_echoed: u64 = 0,
    /// Number of SEND completions with 0 < res < requested.
    short_sends: u64 = 0,

    /// Stage 06. Allocate the slots and buffers. Does not submit anything.
    pub fn init(gpa: Allocator, ring: *Ring, listen_fd: sys.fd_t, opts: Options) Error!EchoServer {
        const conns = try gpa.alloc(Conn, opts.max_conns);
        errdefer gpa.free(conns);
        const bufs = try gpa.alloc(u8, @as(usize, opts.max_conns) * opts.buf_size);
        errdefer gpa.free(bufs);
        var free_slots: std.ArrayList(u32) = .empty;
        errdefer free_slots.deinit(gpa);
        try free_slots.ensureTotalCapacity(gpa, opts.max_conns);
        for (conns, 0..) |*c, i| {
            c.* = .{ .buf = bufs[i * opts.buf_size ..][0..opts.buf_size] };
        }
        var i: u32 = opts.max_conns;
        while (i > 0) {
            i -= 1;
            free_slots.appendAssumeCapacity(i);
        }
        return .{ .gpa = gpa, .ring = ring, .listen_fd = listen_fd, .conns = conns, .bufs = bufs, .free_slots = free_slots };
    }

    /// Stage 06. Free everything allocated by init. Closes any fds still open
    /// (synchronously; the ring may already be gone).
    pub fn deinit(self: *EchoServer) void {
        for (self.conns) |c| if (c.state != .free and c.fd >= 0) sys.close(c.fd);
        self.free_slots.deinit(self.gpa);
        self.gpa.free(self.bufs);
        self.gpa.free(self.conns);
        self.* = undefined;
    }

    /// Stage 06. Arm one ACCEPT (user_data = encode(.accept, 0), flags
    /// SOCK.CLOEXEC), then loop: submitAndWait(1), drain every ready CQE
    /// through `handle`, until `limits.max_connections` connections have
    /// been closed.
    pub fn run(self: *EchoServer, limits: RunLimits) Error!void {
        try self.armAccept();
        while (limits.max_connections == null or self.closed < limits.max_connections.?) {
            _ = try self.ring.submitAndWait(1);
            while (self.ring.peekCqe()) |cqe_ptr| {
                const cqe = cqe_ptr.*;
                self.ring.cqeSeen(cqe_ptr);
                try self.handle(cqe);
            }
        }
    }

    /// Stage 06. Advance the state machine for one completion. `cqe` is a copy
    /// (already marked seen). Decode `cqe.user_data`, then:
    ///
    /// - accept: re-arm ACCEPT first. res < 0: ignore ECONNABORTED/EINTR/
    ///   EAGAIN/ENFILE/EMFILE, any other error -> error.AcceptFailed.
    ///   (This reference goes further on ENFILE/EMFILE: it waits 10 ms with a
    ///   TIMEOUT before re-arming, so running out of fds doesn't spin.) Else pop
    ///   a free slot (none -> close the fd synchronously, rejected += 1),
    ///   accepted += 1, active += 1, post a RECV.
    /// - recv: res <= 0 -> CLOSE. Else len = res, sent = 0, SEND buf[0..len].
    /// - send: res < 0 -> CLOSE. sent += res; if sent < len, short_sends += 1
    ///   and SEND buf[sent..len]; else bytes_echoed += len and RECV again.
    /// - close: slot back on free_slots, state = .free, active -= 1,
    ///   closed += 1.
    /// SENDs use MSG.NOSIGNAL. Use ring.getSqeAuto() so a full SQ is not fatal.
    pub fn handle(self: *EchoServer, cqe: Cqe) Error!void {
        const d = decode(cqe.user_data);
        switch (d.op) {
            .accept => {
                // The backoff TIMEOUT (see armAcceptBackoff) fired: accept again.
                if (d.conn == accept_backoff_tag) return self.armAccept();
                if (cqe.res < 0) {
                    const e: linux.E = @enumFromInt(-cqe.res);
                    switch (e) {
                        .NFILE, .MFILE => return self.armAcceptBackoff(),
                        .CONNABORTED, .INTR, .AGAIN => return self.armAccept(),
                        else => {
                            try self.armAccept();
                            return error.AcceptFailed;
                        },
                    }
                }
                try self.armAccept();
                const fd: sys.fd_t = cqe.res;
                const slot = self.free_slots.pop() orelse {
                    sys.close(fd);
                    self.rejected += 1;
                    return;
                };
                const c = &self.conns[slot];
                c.fd = fd;
                c.len = 0;
                c.sent = 0;
                self.accepted += 1;
                self.active += 1;
                try self.startRecv(slot);
            },
            .recv => {
                const c = &self.conns[d.conn];
                if (cqe.res <= 0) return self.startClose(d.conn);
                c.len = @intCast(cqe.res);
                c.sent = 0;
                try self.startSend(d.conn);
            },
            .send => {
                const c = &self.conns[d.conn];
                if (cqe.res < 0) return self.startClose(d.conn);
                const n: u32 = @intCast(cqe.res);
                c.sent += n;
                if (c.sent < c.len) {
                    self.short_sends += 1;
                    return self.startSend(d.conn);
                }
                self.bytes_echoed += c.len;
                try self.startRecv(d.conn);
            },
            .close => {
                const c = &self.conns[d.conn];
                c.state = .free;
                c.fd = -1;
                self.free_slots.appendAssumeCapacity(d.conn);
                self.active -= 1;
                self.closed += 1;
            },
            _ => {},
        }
    }

    fn armAccept(self: *EchoServer) Error!void {
        const sqe = try self.ring.getSqeAuto();
        ops.prepAccept(sqe, self.listen_fd, null, null, linux.SOCK.CLOEXEC, encode(.accept, 0));
    }

    /// Out of fds (EMFILE/ENFILE): the pending connection stays in the
    /// listen backlog, so an ACCEPT re-armed right away fails again at once
    /// and the loop spins a CPU at 100%. Wait accept_backoff_ts first, with a
    /// TIMEOUT tagged encode(.accept, accept_backoff_tag), then re-arm.
    fn armAcceptBackoff(self: *EchoServer) Error!void {
        const sqe = try self.ring.getSqeAuto();
        ops.prepTimeout(sqe, &accept_backoff_ts, 0, 0, encode(.accept, accept_backoff_tag));
    }

    fn startRecv(self: *EchoServer, slot: u32) Error!void {
        const c = &self.conns[slot];
        c.state = .reading;
        const sqe = try self.ring.getSqeAuto();
        ops.prepRecv(sqe, c.fd, c.buf, 0, encode(.recv, slot));
    }

    fn startSend(self: *EchoServer, slot: u32) Error!void {
        const c = &self.conns[slot];
        c.state = .writing;
        const sqe = try self.ring.getSqeAuto();
        ops.prepSend(sqe, c.fd, c.buf[c.sent..c.len], linux.MSG.NOSIGNAL, encode(.send, slot));
    }

    fn startClose(self: *EchoServer, slot: u32) Error!void {
        const c = &self.conns[slot];
        c.state = .closing;
        const sqe = try self.ring.getSqeAuto();
        ops.prepClose(sqe, c.fd, encode(.close, slot));
    }
};
