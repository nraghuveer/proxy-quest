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
    _ = op;
    _ = session;
    @panic("TODO(stage 07): proxy.encode: (session << 8) | op");
}

pub const Decoded = struct { op: Op, session: u32 };

/// Stage 07. Inverse of `encode`.
pub fn decode(user_data: u64) Decoded {
    _ = user_data;
    @panic("TODO(stage 07): proxy.decode: inverse of encode");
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
        _ = gpa;
        _ = ring;
        _ = listen_fd;
        _ = upstream;
        _ = opts;
        @panic("TODO(stage 07): Proxy.init: allocate sessions (two buffers each) and the free-slot list");
    }

    /// Stage 07. Free everything; synchronously close any fds still open.
    pub fn deinit(self: *Proxy) void {
        _ = self;
        @panic("TODO(stage 07): Proxy.deinit: free everything, close leftover fds");
    }

    /// Stage 07. Arm ACCEPT (and, stage 08, the tick TIMEOUT), then loop:
    /// submitAndWait(1) and drain all ready CQEs through `handle`, until
    /// `limits.max_sessions` sessions have completed.
    pub fn run(self: *Proxy, limits: RunLimits) Error!void {
        _ = self;
        _ = limits;
        @panic("TODO(stage 07): Proxy.run: arm ACCEPT (+ tick in stage 08), then submitAndWait(1) + drain CQEs through handle");
    }

    /// Stage 07. Advance the state machine for one completion. `cqe` is a copy
    /// (it has already been marked seen). Decode `cqe.user_data`, then:
    ///
    /// - accept: re-arm ACCEPT first. res < 0: ignore ECONNABORTED/EINTR/
    ///   EAGAIN/ENFILE/EMFILE, any other error -> error.AcceptFailed. Else pop a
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
        _ = self;
        _ = cqe;
        _ = limits;
        @panic("TODO(stage 07): Proxy.handle: advance the session state machine (connect, pump, half-close, teardown)");
    }
};
