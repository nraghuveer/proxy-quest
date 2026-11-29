//! fileio.zig: Stage 05, real file I/O through the ring.
//!
//! READ/WRITE take an explicit file offset (like pread/pwrite), may complete
//! short, and report errors as `cqe.res < 0`. With O_DIRECT the page cache is
//! bypassed and the buffer address, length and file offset must all be
//! aligned (4096 is safe everywhere), otherwise the op fails with -EINVAL.
const std = @import("std");
const linux = std.os.linux;
const Allocator = std.mem.Allocator;
const sys = @import("sys.zig");
const ring_mod = @import("ring.zig");
const ops = @import("ops.zig");
const Ring = ring_mod.Ring;

pub const Error = sys.Error || error{
    /// getSqeAuto could not find a free SQE.
    SubmissionQueueFull,
    /// A read returned fewer bytes than requested where that is not allowed.
    ShortRead,
    /// A write completed with res = 0.
    WriteZero,
    /// open(O_DIRECT) failed with EINVAL: the filesystem does not support it.
    DirectIoUnsupported,
};

/// Alignment for O_DIRECT buffers, lengths and offsets.
pub const direct_alignment = 4096;

/// Stage 05. Allocate `len` bytes aligned to `direct_alignment` (4096).
/// Free with `gpa.free(buf)`.
pub fn allocAligned(gpa: Allocator, len: usize) Allocator.Error![]align(direct_alignment) u8 {
    return gpa.alignedAlloc(u8, .fromByteUnits(direct_alignment), len);
}

/// Stage 05. open(path, O_RDONLY | O_DIRECT | O_CLOEXEC). Map EINVAL to
/// error.DirectIoUnsupported (tmpfs and some overlay setups refuse O_DIRECT).
pub fn openDirect(path: [*:0]const u8) Error!sys.fd_t {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECT = true, .CLOEXEC = true }, 0);
    const fd = sys.unwrap(rc) catch |err| switch (err) {
        error.InvalidArgument => return error.DirectIoUnsupported,
        else => return err,
    };
    return @intCast(fd);
}

/// Stage 05. Write all of `data` to `fd` starting at `offset` using WRITE
/// SQEs, one at a time. A short write (0 < res < remaining) must be resumed
/// from where it stopped (advance both the buffer and the offset). res == 0
/// gives error.WriteZero; res < 0 is decoded with `ring.cqeResult`.
pub fn writeAllAt(ring: *Ring, fd: sys.fd_t, data: []const u8, offset: u64) Error!void {
    var done: usize = 0;
    while (done < data.len) {
        const sqe = try ring.getSqeAuto();
        ops.prepWrite(sqe, fd, data[done..], offset + done, 0);
        const cqe = try ring.waitCqe();
        const res = ring_mod.cqeResult(cqe);
        ring.cqeSeen(cqe);
        const n = try res;
        if (n == 0) return error.WriteZero;
        done += n;
    }
}

/// Stage 05. Read from `fd` at `offset` until `buf` is full or EOF (res == 0),
/// resuming short reads. Returns the number of bytes read.
pub fn readAt(ring: *Ring, fd: sys.fd_t, buf: []u8, offset: u64) Error!usize {
    var done: usize = 0;
    while (done < buf.len) {
        const sqe = try ring.getSqeAuto();
        ops.prepRead(sqe, fd, buf[done..], offset + done, 0);
        const cqe = try ring.waitCqe();
        const res = ring_mod.cqeResult(cqe);
        ring.cqeSeen(cqe);
        const n = try res;
        if (n == 0) break;
        done += n;
    }
    return done;
}

pub const BlockReadResult = struct {
    /// Total bytes read (always buf.len on success).
    bytes: usize,
    /// The largest number of reads that were in flight at the same time.
    max_inflight: u32,
    /// io_uring_enter calls made during this function (ring.enter_calls delta).
    enter_calls: u64,
};

/// Stage 05. Read `buf.len / block_size` blocks (block i lives at file offset
/// i * block_size and goes to buf[i * block_size ..][0..block_size]) keeping
/// up to `queue_depth` READs in flight at once.
///
/// - user_data = block index
/// - `latencies_ns[i]` = time from submitting block i to reaping its CQE
///   (hint: store the submit timestamp there first, subtract on completion)
/// - each loop iteration: queue new READs up to queue_depth, then ONE
///   `submitAndWait(1)`, then reap every ready CQE (so qd=1 costs one
///   io_uring_enter per block and deeper queues cost fewer)
/// - a CQE with 0 <= res < block_size gives error.ShortRead; a CQE with
///   res < 0 gives the decoded error. Either way, stop queueing but keep
///   reaping until nothing is in flight before returning the first error
///   (the kernel may still be writing into `buf`)
/// - queue_depth is clamped to [1, ring.sq.entries]
///
/// Preconditions: buf.len is a multiple of block_size and
/// latencies_ns.len >= buf.len / block_size.
pub fn readBlocks(
    ring: *Ring,
    fd: sys.fd_t,
    buf: []u8,
    block_size: u32,
    queue_depth: u32,
    latencies_ns: []u64,
) Error!BlockReadResult {
    const nblocks: u32 = @intCast(buf.len / block_size);
    std.debug.assert(latencies_ns.len >= nblocks);
    const qd = std.math.clamp(queue_depth, 1, ring.sq.entries);
    const calls_before = ring.enter_calls;

    var next: u32 = 0;
    var completed: u32 = 0;
    var inflight: u32 = 0;
    var max_inflight: u32 = 0;
    // On error we stop queueing but keep reaping until nothing is in flight:
    // the kernel may still be writing into `buf` for those READs.
    var first_err: ?Error = null;
    while (completed < nblocks) {
        if (first_err != null and inflight == 0) break;
        // Fill the queue up to qd.
        const batch_start = next;
        while (first_err == null and inflight < qd and next < nblocks) : (next += 1) {
            const sqe = ring.getSqe() orelse break;
            const off = @as(usize, next) * block_size;
            ops.prepRead(sqe, fd, buf[off..][0..block_size], off, next);
            inflight += 1;
        }
        if (next != batch_start) {
            const now = sys.nowNs();
            for (latencies_ns[batch_start..next]) |*t| t.* = now;
            max_inflight = @max(max_inflight, inflight);
        }
        // One io_uring_enter: submit the new batch and wait for >= 1 completion.
        _ = try ring.submitAndWait(1);
        // Reap everything that is ready, then loop around to refill.
        while (ring.peekCqe()) |cqe| {
            const idx: u32 = @intCast(cqe.user_data);
            const res = ring_mod.cqeResult(cqe);
            ring.cqeSeen(cqe);
            inflight -= 1;
            completed += 1;
            const n = res catch |err| {
                if (first_err == null) first_err = err;
                continue;
            };
            if (n < block_size) {
                if (first_err == null) first_err = error.ShortRead;
                continue;
            }
            latencies_ns[idx] = sys.nowNs() - latencies_ns[idx];
        }
    }
    if (first_err) |err| return err;
    return .{ .bytes = buf.len, .max_inflight = max_inflight, .enter_calls = ring.enter_calls - calls_before };
}
