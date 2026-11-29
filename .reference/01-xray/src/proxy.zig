//! proxy.zig: Stage 07, a TCP reverse proxy on the ring.
//!
//! A session owns two sockets (client, upstream) and two one-way pipes:
//!
//!     client ──recv_client──> c2u.buf ──send_upstream──> upstream
//!     client <──send_client── u2c.buf <──recv_upstream── upstream
//!
//! Each pipe has exactly one op in flight at a time (RECV, then SEND until
//! the buffer is drained, then RECV again), which gives natural backpressure:
//! we never read more from a side than the other side has accepted.
//!
//! Half-close: when a pipe's RECV returns 0 (EOF), SHUTDOWN(SHUT_WR) the
//! destination so the other peer sees EOF too, and mark the pipe done. When
//! both pipes are done, or on any error, tear the session down.
//!
//! Teardown: set state = .closing, call `shutdown(fd, SHUT_RDWR)` on both fds
//! synchronously (this kicks any RECV still pending so it completes), wait
//! for `inflight` to reach 0, then CLOSE both fds through the ring and free
//! the slot when both CLOSEs have completed. (Project 2 replaces the
//! synchronous shutdown with proper ASYNC_CANCEL.)
//!
//! Stage 08 adds the `tick` op: a TIMEOUT that fires every `tick_ns` and calls
//! `on_tick`, which `xray proxy --xray` uses to redraw the TUI.
const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const sys = @import("sys.zig");
const net = @import("net.zig");
const ring_mod = @import("ring.zig");
const ops = @import("ops.zig");
const Ring = ring_mod.Ring;
const Cqe = ring_mod.Cqe;

pub const Op = enum(u8) {
    accept = 1,
    connect = 2,
    recv_client = 3,
    send_upstream = 4,
    recv_upstream = 5,
    send_client = 6,
    shutdown_upstream = 7,
    shutdown_client = 8,
    close_client = 9,
    close_upstream = 10,
    /// Stage 08: periodic TIMEOUT.
    tick = 11,
    _,
};

/// Stage 07. Same layout as echo.encode: bits 0..7 op, bits 8..39 session.
pub fn encode(op: Op, session: u32) u64 {
    return (@as(u64, session) << 8) | @intFromEnum(op);
}

pub const Decoded = struct { op: Op, session: u32 };

/// Stage 07. Inverse of `encode`.
pub fn decode(user_data: u64) Decoded {
    return .{
        .op = @enumFromInt(@as(u8, @truncate(user_data))),
        .session = @truncate(user_data >> 8),
    };
}

pub const PipeState = enum {
    /// RECV in flight on the source fd.
    receiving,
    /// SEND in flight on the destination fd.
    sending,
    /// Source hit EOF; SHUTDOWN(SHUT_WR) in flight on the destination.
    shutting_down,
    /// Finished: EOF forwarded.
    done,
};

pub const Pipe = struct {
    buf: []u8,
    len: u32 = 0,
    sent: u32 = 0,
    state: PipeState = .receiving,
};

/// Which pipe: client-to-upstream or upstream-to-client.
pub const Dir = enum { c2u, u2c };

pub const SessionState = enum { free, connecting, streaming, closing };

pub const Session = struct {
    client_fd: sys.fd_t = -1,
    upstream_fd: sys.fd_t = -1,
    state: SessionState = .free,
    c2u: Pipe,
    u2c: Pipe,
    /// Ops in flight for this session, excluding the final CLOSEs.
    inflight: u8 = 0,
    /// CLOSE ops issued and not yet completed (0, 1 or 2).
    closes_pending: u8 = 0,
    /// Set once the two CLOSEs have been issued.
    close_issued: bool = false,

    /// (Pre-supplied helpers.)
    pub fn pipe(s: *Session, dir: Dir) *Pipe {
        return if (dir == .c2u) &s.c2u else &s.u2c;
    }
    /// The fd a pipe reads from.
    pub fn src(s: *const Session, dir: Dir) sys.fd_t {
        return if (dir == .c2u) s.client_fd else s.upstream_fd;
    }
    /// The fd a pipe writes to.
    pub fn dst(s: *const Session, dir: Dir) sys.fd_t {
        return if (dir == .c2u) s.upstream_fd else s.client_fd;
    }
};

pub const Options = struct {
    max_sessions: u32 = 64,
    /// Size of each pipe buffer (each session has two).
    buf_size: u32 = 16 * 1024,
};

pub const TickFn = *const fn (ctx: ?*anyopaque, proxy: *Proxy) void;

pub const RunLimits = struct {
    /// Return once this many sessions have been completely torn down
    /// (both fds closed). null = forever.
    max_sessions: ?u64 = null,
    /// Stage 08: if non-zero, arm a TIMEOUT every tick_ns and call on_tick.
    tick_ns: u64 = 0,
    on_tick: ?TickFn = null,
    tick_ctx: ?*anyopaque = null,
};

pub const Error = sys.Error || Allocator.Error || error{ SubmissionQueueFull, AcceptFailed };

/// Reference-only: an `.accept` user_data with this session index is the
/// EMFILE/ENFILE backoff TIMEOUT, not an ACCEPT (no real slot uses it).
const accept_backoff_tag: u32 = std.math.maxInt(u32);
/// How long to wait before accepting again after EMFILE/ENFILE. The kernel
/// copies the timespec when it starts the TIMEOUT, so a constant is fine.
const accept_backoff_ts: linux.kernel_timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };

pub const Proxy = struct {
    gpa: Allocator,
    ring: *Ring,
    listen_fd: sys.fd_t,
    /// Upstream address. CONNECT SQEs point at this field, so a Proxy must
    /// not be moved or copied while `run` is active.
    upstream: linux.sockaddr.in,
    sessions: []Session,
    bufs: []u8,
    free_slots: std.ArrayList(u32),

    /// Sessions accepted.
    accepted: u64 = 0,
    /// Sessions fully torn down.
    completed: u64 = 0,
    /// Sessions currently occupying a slot.
    active: u32 = 0,
    /// Accepted sockets closed immediately because all slots were busy.
    rejected: u64 = 0,
    /// CONNECTs to the upstream that failed.
    upstream_failures: u64 = 0,
    /// EOFs forwarded with SHUTDOWN(SHUT_WR).
    half_closes: u64 = 0,
    bytes_c2u: u64 = 0,
    bytes_u2c: u64 = 0,
    /// Stage 08: TIMEOUT completions seen.
    ticks: u64 = 0,
    /// Stage 08: the TIMEOUT SQE points here; must stay valid.
    tick_ts: linux.kernel_timespec = .{ .sec = 0, .nsec = 0 },

    /// Stage 07. Allocate `max_sessions` sessions with two `buf_size` buffers
    /// each, and store `upstream` as a sockaddr.in. Does not submit anything.
    pub fn init(gpa: Allocator, ring: *Ring, listen_fd: sys.fd_t, upstream: net.Address, opts: Options) Error!Proxy {
        const sessions = try gpa.alloc(Session, opts.max_sessions);
        errdefer gpa.free(sessions);
        const bufs = try gpa.alloc(u8, @as(usize, opts.max_sessions) * opts.buf_size * 2);
        errdefer gpa.free(bufs);
        var free_slots: std.ArrayList(u32) = .empty;
        errdefer free_slots.deinit(gpa);
        try free_slots.ensureTotalCapacity(gpa, opts.max_sessions);
        const bs = opts.buf_size;
        for (sessions, 0..) |*s, i| {
            s.* = .{
                .c2u = .{ .buf = bufs[(2 * i) * bs ..][0..bs] },
                .u2c = .{ .buf = bufs[(2 * i + 1) * bs ..][0..bs] },
            };
        }
        var i: u32 = opts.max_sessions;
        while (i > 0) {
            i -= 1;
            free_slots.appendAssumeCapacity(i);
        }
        return .{
            .gpa = gpa,
            .ring = ring,
            .listen_fd = listen_fd,
            .upstream = upstream.toSockaddr(),
            .sessions = sessions,
            .bufs = bufs,
            .free_slots = free_slots,
        };
    }

    /// Stage 07. Free everything; synchronously close any fds still open.
    pub fn deinit(self: *Proxy) void {
        for (self.sessions) |s| {
            if (s.state == .free) continue;
            if (s.client_fd >= 0) sys.close(s.client_fd);
            if (s.upstream_fd >= 0) sys.close(s.upstream_fd);
        }
        self.free_slots.deinit(self.gpa);
        self.gpa.free(self.bufs);
        self.gpa.free(self.sessions);
        self.* = undefined;
    }

    /// Stage 07. Arm ACCEPT (and, stage 08, the tick TIMEOUT), then loop:
    /// submitAndWait(1) and drain all ready CQEs through `handle`, until
    /// `limits.max_sessions` sessions have completed.
    pub fn run(self: *Proxy, limits: RunLimits) Error!void {
        try self.armAccept();
        if (limits.tick_ns > 0) {
            self.tick_ts = .{
                .sec = @intCast(limits.tick_ns / std.time.ns_per_s),
                .nsec = @intCast(limits.tick_ns % std.time.ns_per_s),
            };
            try self.armTick();
        }
        while (limits.max_sessions == null or self.completed < limits.max_sessions.?) {
            _ = try self.ring.submitAndWait(1);
            while (self.ring.peekCqe()) |cqe_ptr| {
                const cqe = cqe_ptr.*;
                self.ring.cqeSeen(cqe_ptr);
                try self.handle(cqe, limits);
            }
        }
    }

    /// Stage 07. Advance the state machine for one completion. `cqe` is a copy
    /// (it has already been marked seen). Decode `cqe.user_data`, then:
    ///
    /// - accept: re-arm ACCEPT first. res < 0: ignore ECONNABORTED/EINTR/
    ///   EAGAIN/ENFILE/EMFILE, any other error -> error.AcceptFailed.
    ///   (This reference goes further on ENFILE/EMFILE: it waits 10 ms with a
    ///   TIMEOUT before re-arming, so running out of fds doesn't spin.) Else pop a
    ///   free slot (none -> close the fd, rejected += 1), create the upstream
    ///   socket with net.socketTcp(), CONNECT it to `self.upstream`;
    ///   accepted += 1, active += 1, state = .connecting.
    /// - tick (stage 08): ticks += 1, call limits.on_tick, re-arm the TIMEOUT.
    /// - close_client / close_upstream: closes_pending -= 1; at 0 free the slot
    ///   (state = .free, back on free_slots, active -= 1, completed += 1).
    /// - every other op belongs to a live session: inflight -= 1. If the
    ///   session is .closing, ignore the result and just try to finish the
    ///   teardown (issue both CLOSEs once inflight hits 0). Otherwise:
    ///   - connect: res < 0 -> upstream_failures += 1, teardown. Else
    ///     state = .streaming and RECV on both pipes.
    ///   - recv_*: res < 0 -> teardown. res == 0 -> EOF: SHUTDOWN(SHUT_WR) the
    ///     pipe's destination, half_closes += 1. res > 0 -> SEND buf[0..res].
    ///   - send_*: res < 0 -> teardown. Short -> SEND the rest. Done ->
    ///     bytes_c2u/bytes_u2c += len, RECV again.
    ///   - shutdown_*: that pipe is .done; when both are, teardown.
    /// Every SEND uses MSG.NOSIGNAL. Every op you queue for a session does
    /// inflight += 1 (except the two final CLOSEs, tracked by closes_pending).
    pub fn handle(self: *Proxy, cqe: Cqe, limits: RunLimits) Error!void {
        const d = decode(cqe.user_data);
        switch (d.op) {
            .accept => {
                // The backoff TIMEOUT (see armAcceptBackoff) fired: accept again.
                if (d.session == accept_backoff_tag) return self.armAccept();
                return self.onAccept(cqe.res);
            },
            .tick => {
                self.ticks += 1;
                if (limits.on_tick) |f| f(limits.tick_ctx, self);
                if (limits.tick_ns > 0) try self.armTick();
                return;
            },
            .close_client, .close_upstream => {
                const s = &self.sessions[d.session];
                if (d.op == .close_client) s.client_fd = -1 else s.upstream_fd = -1;
                s.closes_pending -= 1;
                if (s.closes_pending == 0) self.freeSession(d.session);
                return;
            },
            .connect, .recv_client, .recv_upstream, .send_upstream, .send_client, .shutdown_upstream, .shutdown_client => {},
            _ => return,
        }

        const slot = d.session;
        const s = &self.sessions[slot];
        s.inflight -= 1;
        if (s.state == .closing) return self.finishTeardown(slot);

        switch (d.op) {
            .connect => {
                if (cqe.res < 0) {
                    self.upstream_failures += 1;
                    return self.teardown(slot);
                }
                s.state = .streaming;
                try self.startRecv(slot, .c2u);
                try self.startRecv(slot, .u2c);
            },
            .recv_client, .recv_upstream => {
                const dir: Dir = if (d.op == .recv_client) .c2u else .u2c;
                const p = s.pipe(dir);
                if (cqe.res < 0) return self.teardown(slot);
                if (cqe.res == 0) {
                    p.state = .shutting_down;
                    self.half_closes += 1;
                    const sqe = try self.ring.getSqeAuto();
                    const op: Op = if (dir == .c2u) .shutdown_upstream else .shutdown_client;
                    ops.prepShutdown(sqe, s.dst(dir), linux.SHUT.WR, encode(op, slot));
                    s.inflight += 1;
                    return;
                }
                p.len = @intCast(cqe.res);
                p.sent = 0;
                try self.startSend(slot, dir);
            },
            .send_upstream, .send_client => {
                const dir: Dir = if (d.op == .send_upstream) .c2u else .u2c;
                const p = s.pipe(dir);
                if (cqe.res < 0) return self.teardown(slot);
                p.sent += @intCast(cqe.res);
                if (p.sent < p.len) return self.startSend(slot, dir);
                if (dir == .c2u) self.bytes_c2u += p.len else self.bytes_u2c += p.len;
                try self.startRecv(slot, dir);
            },
            .shutdown_upstream, .shutdown_client => {
                const dir: Dir = if (d.op == .shutdown_upstream) .c2u else .u2c;
                s.pipe(dir).state = .done;
                if (s.c2u.state == .done and s.u2c.state == .done) return self.teardown(slot);
            },
            else => unreachable,
        }
    }

    fn onAccept(self: *Proxy, res: i32) Error!void {
        if (res < 0) {
            const e: linux.E = @enumFromInt(-res);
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
        const client_fd: sys.fd_t = res;
        const slot = self.free_slots.pop() orelse {
            sys.close(client_fd);
            self.rejected += 1;
            return;
        };
        const upstream_fd = net.socketTcp() catch {
            sys.close(client_fd);
            self.free_slots.appendAssumeCapacity(slot);
            self.upstream_failures += 1;
            return;
        };
        const s = &self.sessions[slot];
        s.client_fd = client_fd;
        s.upstream_fd = upstream_fd;
        s.state = .connecting;
        s.inflight = 0;
        s.closes_pending = 0;
        s.close_issued = false;
        s.c2u.state = .receiving;
        s.u2c.state = .receiving;
        self.accepted += 1;
        self.active += 1;
        const sqe = try self.ring.getSqeAuto();
        ops.prepConnect(sqe, upstream_fd, @ptrCast(&self.upstream), @sizeOf(linux.sockaddr.in), encode(.connect, slot));
        s.inflight += 1;
    }

    fn startRecv(self: *Proxy, slot: u32, dir: Dir) Error!void {
        const s = &self.sessions[slot];
        const p = s.pipe(dir);
        p.state = .receiving;
        const sqe = try self.ring.getSqeAuto();
        const op: Op = if (dir == .c2u) .recv_client else .recv_upstream;
        ops.prepRecv(sqe, s.src(dir), p.buf, 0, encode(op, slot));
        s.inflight += 1;
    }

    fn startSend(self: *Proxy, slot: u32, dir: Dir) Error!void {
        const s = &self.sessions[slot];
        const p = s.pipe(dir);
        p.state = .sending;
        const sqe = try self.ring.getSqeAuto();
        const op: Op = if (dir == .c2u) .send_upstream else .send_client;
        ops.prepSend(sqe, s.dst(dir), p.buf[p.sent..p.len], linux.MSG.NOSIGNAL, encode(op, slot));
        s.inflight += 1;
    }

    fn teardown(self: *Proxy, slot: u32) Error!void {
        const s = &self.sessions[slot];
        if (s.state == .closing) return;
        s.state = .closing;
        _ = linux.shutdown(s.client_fd, linux.SHUT.RDWR);
        _ = linux.shutdown(s.upstream_fd, linux.SHUT.RDWR);
        try self.finishTeardown(slot);
    }

    fn finishTeardown(self: *Proxy, slot: u32) Error!void {
        const s = &self.sessions[slot];
        if (s.inflight != 0 or s.close_issued) return;
        s.close_issued = true;
        s.closes_pending = 2;
        const a = try self.ring.getSqeAuto();
        ops.prepClose(a, s.client_fd, encode(.close_client, slot));
        const b = try self.ring.getSqeAuto();
        ops.prepClose(b, s.upstream_fd, encode(.close_upstream, slot));
    }

    fn freeSession(self: *Proxy, slot: u32) void {
        const s = &self.sessions[slot];
        s.state = .free;
        s.client_fd = -1;
        s.upstream_fd = -1;
        self.free_slots.appendAssumeCapacity(slot);
        self.active -= 1;
        self.completed += 1;
    }

    fn armAccept(self: *Proxy) Error!void {
        const sqe = try self.ring.getSqeAuto();
        ops.prepAccept(sqe, self.listen_fd, null, null, linux.SOCK.CLOEXEC, encode(.accept, 0));
    }

    /// Out of fds (EMFILE/ENFILE): the pending connection stays in the
    /// listen backlog, so an ACCEPT re-armed right away fails again at once
    /// and the loop spins a CPU at 100%. Wait accept_backoff_ts first, with a
    /// TIMEOUT tagged encode(.accept, accept_backoff_tag), then re-arm.
    fn armAcceptBackoff(self: *Proxy) Error!void {
        const sqe = try self.ring.getSqeAuto();
        ops.prepTimeout(sqe, &accept_backoff_ts, 0, 0, encode(.accept, accept_backoff_tag));
    }

    fn armTick(self: *Proxy) Error!void {
        const sqe = try self.ring.getSqeAuto();
        ops.prepTimeout(sqe, &self.tick_ts, 0, 0, encode(.tick, 0));
    }
};
