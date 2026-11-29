//! xray.zig: Stage 08, instrument the ring and draw it live.
//!
//! - `Histogram`: log2-bucketed latency histogram (constant memory, O(1) record)
//! - `Stats`: a ring `Observer` that timestamps every SQE when published and
//!   every CQE when reaped, and keeps one Histogram per opcode
//! - `sample`: read SQ/CQ occupancy straight from shared memory, no syscall
//! - `renderFrame`: one ANSI frame of the live TUI
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const Allocator = std.mem.Allocator;
const ring_mod = @import("ring.zig");
const tui = @import("tui.zig");
const Ring = ring_mod.Ring;
const Sqe = ring_mod.Sqe;
const Cqe = ring_mod.Cqe;

pub const Histogram = struct {
    /// Bucket 0 holds the value 0. Bucket b (1..64) holds [2^(b-1), 2^b - 1].
    pub const bucket_count = 65;

    buckets: [bucket_count]u64 = @splat(0),
    count: u64 = 0,
    /// Sum of all recorded values (wrapping add is fine for our purposes).
    sum: u64 = 0,
    /// maxInt(u64) while empty.
    min: u64 = std.math.maxInt(u64),
    max: u64 = 0,

    /// Stage 08. Which bucket `v` falls in: 0 for 0, else the number of
    /// significant bits (64 - @clz(v)). 1 -> 1, 2..3 -> 2, 1000 -> 10, 1024 -> 11.
    pub fn bucketOf(v: u64) u7 {
        _ = v;
        @panic("TODO(stage 08): Histogram.bucketOf: 64 - @clz(v)");
    }

    /// Stage 08. Smallest value in bucket `b`: 0 for b == 0, else 2^(b-1).
    pub fn bucketLower(b: u7) u64 {
        _ = b;
        @panic("TODO(stage 08): Histogram.bucketLower: 0 or 2^(b-1)");
    }

    /// Stage 08. Largest value in bucket `b`: 0 for b == 0, else 2^b - 1
    /// (maxInt(u64) for b == 64).
    pub fn bucketUpper(b: u7) u64 {
        _ = b;
        @panic("TODO(stage 08): Histogram.bucketUpper: 0, 2^b - 1, or maxInt for b = 64");
    }

    /// Stage 08. Record one value: bump its bucket, count, sum, min, max.
    pub fn record(self: *Histogram, v: u64) void {
        _ = self;
        _ = v;
        @panic("TODO(stage 08): Histogram.record: bump bucket, count, sum, min, max");
    }

    /// Stage 08. The p-th percentile (p in [0, 100]) as a bucket upper bound:
    ///   rank = ceil(p / 100 * count), clamped to [1, count]
    ///   walk buckets from 0 upward accumulating counts; the first bucket
    ///   where the running total >= rank is the answer
    ///   return @min(bucketUpper(that bucket), max)
    /// Returns 0 for an empty histogram.
    pub fn percentile(self: *const Histogram, p: f64) u64 {
        _ = self;
        _ = p;
        @panic("TODO(stage 08): Histogram.percentile: walk buckets to rank ceil(p/100*count)");
    }

    /// Stage 08. sum / count, or 0 when empty.
    pub fn mean(self: *const Histogram) u64 {
        _ = self;
        @panic("TODO(stage 08): Histogram.mean: sum / count");
    }

    /// Stage 08. Add every sample of `other` into `self`.
    pub fn merge(self: *Histogram, other: *const Histogram) void {
        _ = self;
        _ = other;
        @panic("TODO(stage 08): Histogram.merge: add buckets and totals");
    }
};

/// Histograms are indexed by @intFromEnum(sqe.opcode); opcodes >= max_ops are
/// recorded in `Stats.untracked` only.
pub const max_ops = 64;

pub const Stats = struct {
    gpa: Allocator,
    ops: [max_ops]Histogram = @splat(.{}),
    /// user_data -> (opcode, publish time) for every op in flight.
    pending: std.AutoHashMapUnmanaged(u64, Pending) = .empty,
    /// Ops published but not yet reaped.
    inflight: u32 = 0,
    max_inflight: u32 = 0,
    submitted: u64 = 0,
    completed: u64 = 0,
    /// Completions with res < 0.
    errors: u64 = 0,
    /// Completions whose user_data was not in `pending`, submissions whose
    /// opcode >= max_ops, or `pending` insertions that failed (OOM).
    untracked: u64 = 0,

    pub const Pending = struct { op: linux.IORING_OP, t0: u64 };

    /// (Pre-supplied.)
    pub fn init(gpa: Allocator) Stats {
        return .{ .gpa = gpa };
    }

    /// (Pre-supplied.)
    pub fn deinit(self: *Stats) void {
        self.pending.deinit(self.gpa);
        self.* = undefined;
    }

    /// Stage 08. Called by Ring.flushSq for every published SQE:
    /// submitted += 1, inflight += 1 (update max_inflight), and remember
    /// (opcode, now_ns) under sqe.user_data.
    pub fn onSubmit(self: *Stats, sqe: *const Sqe, now_ns: u64) void {
        _ = self;
        _ = sqe;
        _ = now_ns;
        @panic("TODO(stage 08): Stats.onSubmit: count + remember (opcode, now) by user_data");
    }

    /// Stage 08. Called by Ring.cqeSeen / copyCqes for every reaped CQE:
    /// completed += 1, inflight -= 1 (saturating at 0), errors += 1 if
    /// res < 0, then look up and remove user_data from `pending` and record
    /// (now_ns - t0) in the histogram of that opcode (untracked += 1 if absent).
    pub fn onComplete(self: *Stats, cqe: *const Cqe, now_ns: u64) void {
        _ = self;
        _ = cqe;
        _ = now_ns;
        @panic("TODO(stage 08): Stats.onComplete: look up user_data, record latency");
    }

    /// Stage 08. The histogram for `op`.
    pub fn histogram(self: *const Stats, op: linux.IORING_OP) *const Histogram {
        _ = self;
        _ = op;
        @panic("TODO(stage 08): Stats.histogram: &ops[@intFromEnum(op)]");
    }

    /// Stage 08. An Observer whose callbacks forward to onSubmit/onComplete.
    /// Attach with `ring.observer = stats.observer();` (stats must outlive it).
    pub fn observer(self: *Stats) ring_mod.Observer {
        _ = self;
        @panic("TODO(stage 08): Stats.observer: build a ring.Observer whose callbacks call onSubmit/onComplete");
    }
};

pub const RingSample = struct {
    /// Published SQEs the kernel has not consumed yet: tail - head of the
    /// *shared* SQ (SQEs handed out but not flushed do not count).
    sq_pending: u32,
    sq_entries: u32,
    /// CQEs waiting to be reaped: CQ tail - CQ head.
    cq_ready: u32,
    cq_entries: u32,
    /// IORING_SQ_CQ_OVERFLOW is set in the SQ flags.
    cq_overflow_flag: bool,
    /// The kernel's CQ overflow counter (lost CQEs).
    cq_overflow: u32,
    /// The kernel's SQ dropped counter (invalid SQEs).
    sq_dropped: u32,
};

/// Stage 08. Snapshot the ring's occupancy using only atomic loads (acquire)
/// of the shared head/tail/flags/counters. No syscalls.
pub fn sample(ring: *const Ring) RingSample {
    _ = ring;
    @panic("TODO(stage 08): xray.sample: atomic-load head/tail/flags into a RingSample");
}

pub const FrameInfo = struct {
    title: []const u8 = "",
    uptime_ns: u64 = 0,
    sessions_active: u64 = 0,
    sessions_total: u64 = 0,
    bytes_in: u64 = 0,
    bytes_out: u64 = 0,
};

/// Stage 08. Draw one frame. Every line ends with tui.clear_eol ++ "\n".
/// Exact layout (tests check these pieces; see STAGES.md):
///
///   line 1: tui.home ++ tui.clear ++ tui.bold ++ " X-RAY " ++ tui.reset ++
///           " {title}  up {fmtDuration(uptime_ns)}"
///   line 2: " SQ " bar(sq_pending, sq_entries, 20) " {sq_pending}/{sq_entries}"
///           "   CQ " bar(cq_ready, cq_entries, 20) " {cq_ready}/{cq_entries}"
///           "   overflow {yes|no}"   (yes if cq_overflow_flag or cq_overflow > 0)
///   line 3: " inflight {inflight} (max {max_inflight})  submitted {submitted}"
///           "  completed {completed}  errors {errors}"
///   line 4: " sessions {active} active / {total} total  bytes {fmtBytes(in)} in / {fmtBytes(out)} out"
///   line 5: empty
///   line 6: tui.bold ++ " {s:<14}{s:>10}{s:>10}{s:>10}{s:>10}" with
///           "op", "count", "p50", "p99", "max" ++ tui.reset
///   then one row per opcode with count > 0, in opcode order:
///           " {s:<14}{d:>10}{s:>10}{s:>10}{s:>10}" with the opcode name
///           (std.enums.tagName, or "OP_<n>" if unnamed), count,
///           fmtDuration(p50), fmtDuration(p99), fmtDuration(max)
/// Do not flush.
pub fn renderFrame(w: *Io.Writer, stats: *const Stats, s: RingSample, info: FrameInfo) Io.Writer.Error!void {
    _ = w;
    _ = stats;
    _ = s;
    _ = info;
    @panic("TODO(stage 08): xray.renderFrame: draw the TUI frame described above");
}
