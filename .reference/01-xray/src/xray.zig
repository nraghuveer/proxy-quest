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
        return @intCast(64 - @as(u7, @clz(v)));
    }

    /// Stage 08. Smallest value in bucket `b`: 0 for b == 0, else 2^(b-1).
    pub fn bucketLower(b: u7) u64 {
        if (b == 0) return 0;
        return @as(u64, 1) << @intCast(b - 1);
    }

    /// Stage 08. Largest value in bucket `b`: 0 for b == 0, else 2^b - 1
    /// (maxInt(u64) for b == 64).
    pub fn bucketUpper(b: u7) u64 {
        if (b == 0) return 0;
        if (b == 64) return std.math.maxInt(u64);
        return (@as(u64, 1) << @intCast(b)) - 1;
    }

    /// Stage 08. Record one value: bump its bucket, count, sum, min, max.
    pub fn record(self: *Histogram, v: u64) void {
        self.buckets[bucketOf(v)] += 1;
        self.count += 1;
        self.sum +%= v;
        self.min = @min(self.min, v);
        self.max = @max(self.max, v);
    }

    /// Stage 08. The p-th percentile (p in [0, 100]) as a bucket upper bound:
    ///   rank = ceil(p / 100 * count), clamped to [1, count]
    ///   walk buckets from 0 upward accumulating counts; the first bucket
    ///   where the running total >= rank is the answer
    ///   return @min(bucketUpper(that bucket), max)
    /// Returns 0 for an empty histogram.
    pub fn percentile(self: *const Histogram, p: f64) u64 {
        if (self.count == 0) return 0;
        const exact = p / 100.0 * @as(f64, @floatFromInt(self.count));
        var rank: u64 = @intFromFloat(@ceil(exact));
        rank = std.math.clamp(rank, 1, self.count);
        var acc: u64 = 0;
        for (self.buckets, 0..) |n, b| {
            acc += n;
            if (acc >= rank) return @min(bucketUpper(@intCast(b)), self.max);
        }
        return self.max;
    }

    /// Stage 08. sum / count, or 0 when empty.
    pub fn mean(self: *const Histogram) u64 {
        if (self.count == 0) return 0;
        return self.sum / self.count;
    }

    /// Stage 08. Add every sample of `other` into `self`.
    pub fn merge(self: *Histogram, other: *const Histogram) void {
        for (&self.buckets, other.buckets) |*a, b| a.* += b;
        self.count += other.count;
        self.sum +%= other.sum;
        self.min = @min(self.min, other.min);
        self.max = @max(self.max, other.max);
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
        self.submitted += 1;
        self.inflight += 1;
        self.max_inflight = @max(self.max_inflight, self.inflight);
        if (@intFromEnum(sqe.opcode) >= max_ops) {
            self.untracked += 1;
            return;
        }
        self.pending.put(self.gpa, sqe.user_data, .{ .op = sqe.opcode, .t0 = now_ns }) catch {
            self.untracked += 1;
        };
    }

    /// Stage 08. Called by Ring.cqeSeen / copyCqes for every reaped CQE:
    /// completed += 1, inflight -= 1 (saturating at 0), errors += 1 if
    /// res < 0, then look up and remove user_data from `pending` and record
    /// (now_ns - t0) in the histogram of that opcode (untracked += 1 if absent).
    pub fn onComplete(self: *Stats, cqe: *const Cqe, now_ns: u64) void {
        self.completed += 1;
        self.inflight -|= 1;
        if (cqe.res < 0) self.errors += 1;
        const kv = self.pending.fetchRemove(cqe.user_data) orelse {
            self.untracked += 1;
            return;
        };
        self.ops[@intFromEnum(kv.value.op)].record(now_ns -| kv.value.t0);
    }

    /// Stage 08. The histogram for `op`.
    pub fn histogram(self: *const Stats, op: linux.IORING_OP) *const Histogram {
        return &self.ops[@intFromEnum(op)];
    }

    /// Stage 08. An Observer whose callbacks forward to onSubmit/onComplete.
    /// Attach with `ring.observer = stats.observer();` (stats must outlive it).
    pub fn observer(self: *Stats) ring_mod.Observer {
        return .{ .ctx = self, .on_submit = submitThunk, .on_complete = completeThunk };
    }

    fn submitThunk(ctx: *anyopaque, sqe: *const Sqe, now_ns: u64) void {
        const self: *Stats = @ptrCast(@alignCast(ctx));
        self.onSubmit(sqe, now_ns);
    }

    fn completeThunk(ctx: *anyopaque, cqe: *const Cqe, now_ns: u64) void {
        const self: *Stats = @ptrCast(@alignCast(ctx));
        self.onComplete(cqe, now_ns);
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
    const sq_head = @atomicLoad(u32, ring.sq.head, .acquire);
    const sq_tail = @atomicLoad(u32, ring.sq.tail, .acquire);
    const cq_head = @atomicLoad(u32, ring.cq.head, .acquire);
    const cq_tail = @atomicLoad(u32, ring.cq.tail, .acquire);
    return .{
        .sq_pending = ring_mod.ringUsed(sq_head, sq_tail),
        .sq_entries = ring.sq.entries,
        .cq_ready = ring_mod.ringUsed(cq_head, cq_tail),
        .cq_entries = ring.cq.entries,
        .cq_overflow_flag = @atomicLoad(u32, ring.sq.flags, .acquire) & linux.IORING_SQ_CQ_OVERFLOW != 0,
        .cq_overflow = @atomicLoad(u32, ring.cq.overflow, .acquire),
        .sq_dropped = @atomicLoad(u32, ring.sq.dropped, .acquire),
    };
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
    const eol = tui.clear_eol ++ "\n";
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;

    try w.writeAll(tui.home ++ tui.clear ++ tui.bold ++ " X-RAY " ++ tui.reset);
    try w.print(" {s}  up {s}" ++ eol, .{ info.title, tui.fmtDuration(&b1, info.uptime_ns) });

    try w.writeAll(" SQ ");
    try tui.bar(w, s.sq_pending, s.sq_entries, 20);
    try w.print(" {d}/{d}   CQ ", .{ s.sq_pending, s.sq_entries });
    try tui.bar(w, s.cq_ready, s.cq_entries, 20);
    const overflow = s.cq_overflow_flag or s.cq_overflow > 0;
    try w.print(" {d}/{d}   overflow {s}" ++ eol, .{ s.cq_ready, s.cq_entries, if (overflow) "yes" else "no" });

    try w.print(" inflight {d} (max {d})  submitted {d}  completed {d}  errors {d}" ++ eol, .{
        stats.inflight, stats.max_inflight, stats.submitted, stats.completed, stats.errors,
    });
    try w.print(" sessions {d} active / {d} total  bytes {s} in / {s} out" ++ eol, .{
        info.sessions_active, info.sessions_total, tui.fmtBytes(&b1, info.bytes_in), tui.fmtBytes(&b2, info.bytes_out),
    });
    try w.writeAll(eol);
    try w.print(tui.bold ++ " {s:<14}{s:>10}{s:>10}{s:>10}{s:>10}" ++ tui.reset ++ eol, .{ "op", "count", "p50", "p99", "max" });

    for (&stats.ops, 0..) |*h, i| {
        if (h.count == 0) continue;
        const op: linux.IORING_OP = @enumFromInt(i);
        var nb: [16]u8 = undefined;
        const name = std.enums.tagName(linux.IORING_OP, op) orelse (std.fmt.bufPrint(&nb, "OP_{d}", .{i}) catch "?");
        var b4: [32]u8 = undefined;
        try w.print(" {s:<14}{d:>10}{s:>10}{s:>10}{s:>10}" ++ eol, .{
            name,
            h.count,
            tui.fmtDuration(&b2, h.percentile(50)),
            tui.fmtDuration(&b3, h.percentile(99)),
            tui.fmtDuration(&b4, h.max),
        });
    }
}
