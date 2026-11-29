//! sys.zig: the thinnest possible layer over raw Linux syscalls.
//!
//! Everything in `std.os.linux` returns a raw `usize`. A value in the range
//! [-4095, -1] (when reinterpreted as a signed integer) is a negated errno;
//! anything else is a successful result (an fd, a byte count, an address...).
//!
//! Stage 01: `errnoOf`, `unwrap`, `setup`, `enter`
//! Stage 02: `mmapShared`, `munmap`
//! Pre-supplied plumbing: `close`, `nowNs`, `sleepNs`
const std = @import("std");
const linux = std.os.linux;

pub const fd_t = linux.fd_t;

/// Page-aligned byte region returned by `mmapShared`.
pub const Region = []align(std.heap.page_size_min) u8;

/// The errors our syscall wrappers can return. `unwrap` maps errno values to
/// these; anything not listed becomes `error.Unexpected`.
pub const Error = error{
    /// EINVAL
    InvalidArgument,
    /// ENOMEM
    OutOfMemory,
    /// EPERM or EACCES
    PermissionDenied,
    /// EMFILE
    ProcessFdQuotaExceeded,
    /// ENFILE
    SystemFdQuotaExceeded,
    /// ENOSYS or EOPNOTSUPP
    NotSupported,
    /// EBUSY
    DeviceBusy,
    /// EAGAIN
    WouldBlock,
    /// EINTR
    Interrupted,
    /// EBADF
    BadFileDescriptor,
    /// EFAULT
    BadAddress,
    /// any other errno
    Unexpected,
};

/// Stage 01. Decode the errno hidden in a raw syscall return value.
///
/// Returns 0 when `rc` is a success value, otherwise the positive errno
/// (1..4095). Only the top 4095 values of usize encode errors: `-4096` cast to
/// usize is a *valid* result (for example a high mmap address), not an error.
pub fn errnoOf(rc: usize) u16 {
    _ = rc;
    @panic("TODO(stage 01): sys.errnoOf: decode -errno from a raw syscall return value");
}

/// Stage 01. Turn a raw syscall return value into `Error!usize`.
///
/// Success values are returned unchanged. Errors are mapped as documented on
/// `Error`.
pub fn unwrap(rc: usize) Error!usize {
    _ = rc;
    @panic("TODO(stage 01): sys.unwrap: map a raw syscall return to Error!usize");
}

/// Stage 01. Call io_uring_setup(2).
///
/// `params` is in/out: the caller sets `flags` (and `cq_entries` when using
/// IORING_SETUP_CQSIZE); the kernel fills in `sq_entries`, `cq_entries`,
/// `features`, `sq_off` and `cq_off`. Returns the ring fd.
pub fn setup(entries: u32, params: *linux.io_uring_params) Error!fd_t {
    _ = entries;
    _ = params;
    @panic("TODO(stage 01): sys.setup: call linux.io_uring_setup and unwrap the result");
}

/// Stage 01 (used from stage 03 on). Call io_uring_enter(2) with no sigmask.
///
/// Returns the number of SQEs the kernel consumed.
pub fn enter(fd: fd_t, to_submit: u32, min_complete: u32, flags: u32) Error!u32 {
    _ = fd;
    _ = to_submit;
    _ = min_complete;
    _ = flags;
    @panic("TODO(stage 01): sys.enter: call linux.io_uring_enter and unwrap the result");
}

/// Stage 02. mmap `len` bytes of `fd` at `offset` with PROT_READ|PROT_WRITE,
/// MAP_SHARED|MAP_POPULATE. Used to map the SQ ring, CQ ring and SQE array
/// (`offset` is one of IORING_OFF_SQ_RING / IORING_OFF_CQ_RING / IORING_OFF_SQES).
pub fn mmapShared(fd: fd_t, len: usize, offset: u64) Error!Region {
    _ = fd;
    _ = len;
    _ = offset;
    @panic("TODO(stage 02): sys.mmapShared: mmap(PROT_READ|PROT_WRITE, MAP_SHARED|MAP_POPULATE) the ring fd");
}

/// Stage 02. Unmap a region returned by `mmapShared`.
pub fn munmap(region: Region) void {
    _ = region;
    @panic("TODO(stage 02): sys.munmap: unmap a region");
}

// ---------------------------------------------------------------------------
// Pre-supplied plumbing (not part of any stage)
// ---------------------------------------------------------------------------

/// Close an fd, ignoring errors.
pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

/// CLOCK_MONOTONIC in nanoseconds.
pub fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

/// Sleep for `ns` nanoseconds.
pub fn sleepNs(ns: u64) void {
    var req: linux.timespec = .{
        .sec = @intCast(ns / std.time.ns_per_s),
        .nsec = @intCast(ns % std.time.ns_per_s),
    };
    while (true) {
        var rem: linux.timespec = undefined;
        const rc = linux.nanosleep(&req, &rem);
        if (errnoOf(rc) == @intFromEnum(linux.E.INTR)) {
            req = rem;
            continue;
        }
        return;
    }
}
