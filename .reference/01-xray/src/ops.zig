//! ops.zig: SQE "prep" helpers. Each one must overwrite EVERY field of the SQE
//! (SQE slots are reused, so stale flags/offsets from a previous op would leak
//! into the new one), then set the fields that op needs.
//!
//! Field cheat-sheet (see io_uring_enter(2)):
//!
//!   op        fd        addr               len        off              rw_flags
//!   NOP       -1/0      0                  0          0                0
//!   READ      file fd   buf ptr            buf len    file offset      0
//!   WRITE     file fd   buf ptr            buf len    file offset      0
//!   ACCEPT    listen fd *sockaddr or 0     0          *socklen_t or 0  accept4 flags
//!   RECV      socket    buf ptr            buf len    0                MSG_* flags
//!   SEND      socket    buf ptr            buf len    0                MSG_* flags
//!   CLOSE     fd        0                  0          0                0
//!   CONNECT   socket    *sockaddr          0          addrlen (value!) 0
//!   SHUTDOWN  socket    0                  how        0                0
//!   TIMEOUT   -1        *kernel_timespec   1          count            IORING_TIMEOUT_*
//!
//! Stage 03: prepNop. Stage 05: prepRead, prepWrite.
//! Stage 06: prepAccept, prepRecv, prepSend, prepClose.
//! Stage 07: prepConnect, prepShutdown. Stage 08: prepTimeout.
const std = @import("std");
const linux = std.os.linux;
const Sqe = linux.io_uring_sqe;

fn reset(sqe: *Sqe, op: linux.IORING_OP, fd: linux.fd_t, user_data: u64) void {
    sqe.* = std.mem.zeroes(Sqe);
    sqe.opcode = op;
    sqe.fd = fd;
    sqe.user_data = user_data;
}

/// Stage 03. A no-op: completes with res = 0. fd = -1.
pub fn prepNop(sqe: *Sqe, user_data: u64) void {
    reset(sqe, .NOP, -1, user_data);
}

/// Stage 05. read(2) at an explicit `offset` into `buf`.
pub fn prepRead(sqe: *Sqe, fd: linux.fd_t, buf: []u8, offset: u64, user_data: u64) void {
    reset(sqe, .READ, fd, user_data);
    sqe.addr = @intFromPtr(buf.ptr);
    sqe.len = @intCast(buf.len);
    sqe.off = offset;
}

/// Stage 05. write(2) at an explicit `offset` from `buf`.
pub fn prepWrite(sqe: *Sqe, fd: linux.fd_t, buf: []const u8, offset: u64, user_data: u64) void {
    reset(sqe, .WRITE, fd, user_data);
    sqe.addr = @intFromPtr(buf.ptr);
    sqe.len = @intCast(buf.len);
    sqe.off = offset;
}

/// Stage 06. accept4(2). `addr`/`addrlen` may be null. `flags` are accept4
/// flags such as SOCK.CLOEXEC. On success res is the new fd.
pub fn prepAccept(sqe: *Sqe, listen_fd: linux.fd_t, addr: ?*linux.sockaddr, addrlen: ?*linux.socklen_t, flags: u32, user_data: u64) void {
    reset(sqe, .ACCEPT, listen_fd, user_data);
    sqe.addr = @intFromPtr(addr);
    sqe.off = @intFromPtr(addrlen);
    sqe.rw_flags = flags;
}

/// Stage 06. recv(2) into `buf`. res = bytes received, 0 = peer closed (EOF).
pub fn prepRecv(sqe: *Sqe, fd: linux.fd_t, buf: []u8, flags: u32, user_data: u64) void {
    reset(sqe, .RECV, fd, user_data);
    sqe.addr = @intFromPtr(buf.ptr);
    sqe.len = @intCast(buf.len);
    sqe.rw_flags = flags;
}

/// Stage 06. send(2) from `buf`. res = bytes sent (may be short!).
/// Callers writing to sockets should pass MSG.NOSIGNAL.
pub fn prepSend(sqe: *Sqe, fd: linux.fd_t, buf: []const u8, flags: u32, user_data: u64) void {
    reset(sqe, .SEND, fd, user_data);
    sqe.addr = @intFromPtr(buf.ptr);
    sqe.len = @intCast(buf.len);
    sqe.rw_flags = flags;
}

/// Stage 06. close(2).
pub fn prepClose(sqe: *Sqe, fd: linux.fd_t, user_data: u64) void {
    reset(sqe, .CLOSE, fd, user_data);
}

/// Stage 07. connect(2). NOTE: unlike ACCEPT, `off` holds the address
/// length itself, not a pointer to it.
pub fn prepConnect(sqe: *Sqe, fd: linux.fd_t, addr: *const linux.sockaddr, addrlen: linux.socklen_t, user_data: u64) void {
    reset(sqe, .CONNECT, fd, user_data);
    sqe.addr = @intFromPtr(addr);
    sqe.off = addrlen;
}

/// Stage 07. shutdown(2). `how` is SHUT.RD / SHUT.WR / SHUT.RDWR, in `len`.
pub fn prepShutdown(sqe: *Sqe, fd: linux.fd_t, how: u32, user_data: u64) void {
    reset(sqe, .SHUTDOWN, fd, user_data);
    sqe.len = how;
}

/// Stage 08. A timeout that completes with res = -ETIME after `ts` elapses
/// (or with res = 0 once `count` other completions have happened, if count > 0).
/// `ts` must stay valid until the CQE arrives. fd = -1, len = 1.
pub fn prepTimeout(sqe: *Sqe, ts: *const linux.kernel_timespec, count: u32, flags: u32, user_data: u64) void {
    reset(sqe, .TIMEOUT, -1, user_data);
    sqe.addr = @intFromPtr(ts);
    sqe.len = 1;
    sqe.off = count;
    sqe.rw_flags = flags;
}
