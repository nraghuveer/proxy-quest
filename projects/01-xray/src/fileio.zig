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
    _ = gpa;
    _ = len;
    @panic("TODO(stage 05): fileio.allocAligned: gpa.alignedAlloc with 4096 alignment");
}

/// Stage 05. open(path, O_RDONLY | O_DIRECT | O_CLOEXEC). Map EINVAL to
/// error.DirectIoUnsupported (tmpfs and some overlay setups refuse O_DIRECT).
pub fn openDirect(path: [*:0]const u8) Error!sys.fd_t {
    _ = path;
    @panic("TODO(stage 05): fileio.openDirect: open(O_RDONLY|O_DIRECT|O_CLOEXEC), EINVAL -> DirectIoUnsupported");
}

/// Stage 05. Write all of `data` to `fd` starting at `offset` using WRITE
/// SQEs, one at a time. A short write (0 < res < remaining) must be resumed
/// from where it stopped (advance both the buffer and the offset). res == 0
/// gives error.WriteZero; res < 0 is decoded with `ring.cqeResult`.
pub fn writeAllAt(ring: *Ring, fd: sys.fd_t, data: []const u8, offset: u64) Error!void {
    _ = ring;
    _ = fd;
    _ = data;
    _ = offset;
    @panic("TODO(stage 05): fileio.writeAllAt: WRITE until all bytes are written, resuming short writes");
}

/// Stage 05. Read from `fd` at `offset` until `buf` is full or EOF (res == 0),
/// resuming short reads. Returns the number of bytes read.
pub fn readAt(ring: *Ring, fd: sys.fd_t, buf: []u8, offset: u64) Error!usize {
    _ = ring;
    _ = fd;
    _ = buf;
    _ = offset;
    @panic("TODO(stage 05): fileio.readAt: READ until the buffer is full or EOF");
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
    _ = ring;
    _ = fd;
    _ = buf;
    _ = block_size;
    _ = queue_depth;
    _ = latencies_ns;
    @panic("TODO(stage 05): fileio.readBlocks: keep queue_depth READs in flight, record per-block latency");
}
