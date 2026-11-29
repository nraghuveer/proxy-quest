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
    _ = op;
    _ = conn;
    @panic("TODO(stage 06): echo.encode: (conn << 8) | op");
}

pub const Decoded = struct { op: Op, conn: u32 };

/// Stage 06. Inverse of `encode`.
pub fn decode(user_data: u64) Decoded {
    _ = user_data;
    @panic("TODO(stage 06): echo.decode: inverse of encode");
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
        _ = gpa;
        _ = ring;
        _ = listen_fd;
        _ = opts;
        @panic("TODO(stage 06): EchoServer.init: allocate conns, buffers and the free-slot list");
    }

    /// Stage 06. Free everything allocated by init. Closes any fds still open
    /// (synchronously; the ring may already be gone).
    pub fn deinit(self: *EchoServer) void {
        _ = self;
        @panic("TODO(stage 06): EchoServer.deinit: free everything, close leftover fds");
    }

    /// Stage 06. Arm one ACCEPT (user_data = encode(.accept, 0), flags
    /// SOCK.CLOEXEC), then loop: submitAndWait(1), drain every ready CQE
    /// through `handle`, until `limits.max_connections` connections have
    /// been closed.
    pub fn run(self: *EchoServer, limits: RunLimits) Error!void {
        _ = self;
        _ = limits;
        @panic("TODO(stage 06): EchoServer.run: arm ACCEPT, then submitAndWait(1) + drain CQEs through handle");
    }

    /// Stage 06. Advance the state machine for one completion. `cqe` is a copy
    /// (already marked seen). Decode `cqe.user_data`, then:
    ///
    /// - accept: re-arm ACCEPT first. res < 0: ignore ECONNABORTED/EINTR/
    ///   EAGAIN/ENFILE/EMFILE, any other error -> error.AcceptFailed. Else pop
    ///   a free slot (none -> close the fd synchronously, rejected += 1),
    ///   accepted += 1, active += 1, post a RECV.
    /// - recv: res <= 0 -> CLOSE. Else len = res, sent = 0, SEND buf[0..len].
    /// - send: res < 0 -> CLOSE. sent += res; if sent < len, short_sends += 1
    ///   and SEND buf[sent..len]; else bytes_echoed += len and RECV again.
    /// - close: slot back on free_slots, state = .free, active -= 1,
    ///   closed += 1.
    /// SENDs use MSG.NOSIGNAL. Use ring.getSqeAuto() so a full SQ is not fatal.
    pub fn handle(self: *EchoServer, cqe: Cqe) Error!void {
        _ = self;
        _ = cqe;
        @panic("TODO(stage 06): EchoServer.handle: advance the accept/recv/send/close state machine");
    }
};
