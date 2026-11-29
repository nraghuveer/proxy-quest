//! ring.zig: our own io_uring, built from raw syscalls and shared memory.
//!
//! Stage 01: `writeParams`
//! Stage 02: `sqRingSize`, `cqRingSize`, `Ring.init`, `Ring.deinit`
//! Stage 03: `ringUsed`, `cqeResult`, `Ring.getSqe`, `Ring.flushSq`, `Ring.submit`,
//!           `Ring.submitAndWait`, `Ring.peekCqe`, `Ring.cqeSeen`,
//!           `Ring.cqAdvance`, `Ring.waitCqe`
//! Stage 04: `Ring.sqSpaceLeft`, `Ring.sqPending`, `Ring.cqReady`,
//!           `Ring.cqOverflowFlag`, `Ring.getSqeAuto`, `Ring.copyCqes`
//!
//! The layout (see io_uring(7)):
//!
//!   SQ ring  [head][tail][mask][entries][flags][dropped][array: u32 * sq_entries]
//!   CQ ring  [head][tail][mask][entries][overflow][cqes: io_uring_cqe * cq_entries]
//!   SQEs     [io_uring_sqe * sq_entries]   (separate mapping)
//!
//! The *kernel* writes SQ head and CQ tail; *we* write SQ tail and CQ head.
//! Head and tail are free-running u32 counters: they are never masked when
//! stored, only when used as an index (`counter & mask`), and they wrap at 2^32.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const sys = @import("sys.zig");

pub const Sqe = linux.io_uring_sqe;
pub const Cqe = linux.io_uring_cqe;
pub const Params = linux.io_uring_params;

/// IORING_FEAT_* bits we know how to name, in the order `writeParams` prints
/// them. (Pre-supplied table.)
pub const feature_names = [_]struct { bit: u32, name: []const u8 }{
    .{ .bit = linux.IORING_FEAT_SINGLE_MMAP, .name = "SINGLE_MMAP" },
    .{ .bit = linux.IORING_FEAT_NODROP, .name = "NODROP" },
    .{ .bit = linux.IORING_FEAT_SUBMIT_STABLE, .name = "SUBMIT_STABLE" },
    .{ .bit = linux.IORING_FEAT_RW_CUR_POS, .name = "RW_CUR_POS" },
    .{ .bit = linux.IORING_FEAT_CUR_PERSONALITY, .name = "CUR_PERSONALITY" },
    .{ .bit = linux.IORING_FEAT_FAST_POLL, .name = "FAST_POLL" },
    .{ .bit = linux.IORING_FEAT_POLL_32BITS, .name = "POLL_32BITS" },
    .{ .bit = linux.IORING_FEAT_SQPOLL_NONFIXED, .name = "SQPOLL_NONFIXED" },
    .{ .bit = linux.IORING_FEAT_EXT_ARG, .name = "EXT_ARG" },
    .{ .bit = linux.IORING_FEAT_NATIVE_WORKERS, .name = "NATIVE_WORKERS" },
    .{ .bit = linux.IORING_FEAT_RSRC_TAGS, .name = "RSRC_TAGS" },
    .{ .bit = linux.IORING_FEAT_CQE_SKIP, .name = "CQE_SKIP" },
    .{ .bit = linux.IORING_FEAT_LINKED_FILE, .name = "LINKED_FILE" },
    .{ .bit = 1 << 13, .name = "REG_REG_RING" },
    .{ .bit = 1 << 14, .name = "RECVSEND_BUNDLE" },
    .{ .bit = 1 << 15, .name = "MIN_TIMEOUT" },
};

/// Stage 01. Print a human-readable summary of `p` to `w`. Exact format
/// (tests compare byte-for-byte):
///
///     io_uring: sq_entries=8 cq_entries=16 flags=0x0\n
///     features: SINGLE_MMAP NODROP ...\n
///
/// `flags` is printed as lowercase hex without padding. Feature names come from
/// `feature_names`, in table order, each preceded by one space. If any set
/// bits are not in the table, append ` +0x<hex of the unknown bits>`. If no
/// bits are set at all, the second line is `features: (none)\n`.
/// Do not flush: the caller owns the writer.
pub fn writeParams(w: *Io.Writer, p: *const Params) Io.Writer.Error!void {
    try w.print("io_uring: sq_entries={d} cq_entries={d} flags=0x{x}\n", .{ p.sq_entries, p.cq_entries, p.flags });
    try w.writeAll("features:");
    if (p.features == 0) {
        try w.writeAll(" (none)\n");
        return;
    }
    var known: u32 = 0;
    for (feature_names) |f| {
        known |= f.bit;
        if (p.features & f.bit != 0) try w.print(" {s}", .{f.name});
    }
    const unknown = p.features & ~known;
    if (unknown != 0) try w.print(" +0x{x}", .{unknown});
    try w.writeAll("\n");
}

/// Stage 02. Bytes to map for the SQ ring: everything up to the end of the
/// SQ index array (`sq_off.array + sq_entries * @sizeOf(u32)`).
pub fn sqRingSize(p: *const Params) usize {
    return @as(usize, p.sq_off.array) + @as(usize, p.sq_entries) * @sizeOf(u32);
}

/// Stage 02. Bytes to map for the CQ ring: everything up to the end of the
/// CQE array (`cq_off.cqes + cq_entries * @sizeOf(Cqe)`).
pub fn cqRingSize(p: *const Params) usize {
    return @as(usize, p.cq_off.cqes) + @as(usize, p.cq_entries) * @sizeOf(Cqe);
}

/// Stage 03. Number of entries between a free-running `head` and `tail`.
/// Must be correct across the 2^32 wrap (head = 0xFFFF_FFFE, tail = 2 -> 4).
pub inline fn ringUsed(head: u32, tail: u32) u32 {
    return tail -% head;
}

/// Stage 03. Decode a CQE result. `cqe.res` uses the same -errno convention
/// as raw syscalls, but it is an i32: sign-extend it before reusing
/// `sys.unwrap`. Returns the non-negative result (bytes, fd, ...) as u32.
pub fn cqeResult(cqe: *const Cqe) sys.Error!u32 {
    const wide: isize = cqe.res;
    return @intCast(try sys.unwrap(@bitCast(wide)));
}

/// A hook that sees every SQE when it is published and every CQE when it is
/// consumed. Used by stage 08 (xray.Stats) to measure per-op latency and by
/// the stage 06/07 tests to check your SQEs.
/// (Pre-supplied type.)
pub const Observer = struct {
    ctx: *anyopaque,
    on_submit: *const fn (ctx: *anyopaque, sqe: *const Sqe, now_ns: u64) void,
    on_complete: *const fn (ctx: *anyopaque, cqe: *const Cqe, now_ns: u64) void,
};

pub const SubmissionQueue = struct {
    /// Kernel-owned: advanced by the kernel as it consumes SQEs. Load with acquire.
    head: *u32,
    /// User-owned: we publish new SQEs by storing here with release.
    tail: *u32,
    mask: u32,
    entries: u32,
    /// Kernel-owned flags (IORING_SQ_NEED_WAKEUP, IORING_SQ_CQ_OVERFLOW, ...).
    flags: *u32,
    /// Kernel-owned count of invalid SQEs it dropped.
    dropped: *u32,
    /// The indirection array: slot `tail & mask` holds the index of the SQE to run.
    array: []u32,
    sqes: []Sqe,
    /// Local: how many SQEs we have handed out via getSqe (free-running).
    sqe_tail: u32 = 0,
    /// Local: how many of those we have already published to `tail` (free-running).
    sqe_head: u32 = 0,
};

pub const CompletionQueue = struct {
    /// User-owned: we advance this (store with release) after consuming CQEs.
    head: *u32,
    /// Kernel-owned: the kernel advances it when posting CQEs. Load with acquire.
    tail: *u32,
    mask: u32,
    entries: u32,
    /// Kernel-owned count of CQEs lost to overflow (only if NODROP is absent or
    /// the kernel itself ran out of memory).
    overflow: *u32,
    cqes: []Cqe,
};

pub const InitOptions = struct {
    /// IORING_SETUP_* flags.
    flags: u32 = 0,
    /// If non-zero, request this many CQEs (sets IORING_SETUP_CQSIZE).
    cq_entries: u32 = 0,
};

pub const Ring = struct {
    fd: sys.fd_t,
    params: Params,
    sq: SubmissionQueue,
    cq: CompletionQueue,
    /// The SQ ring mapping (IORING_OFF_SQ_RING).
    sq_region: sys.Region,
    /// The CQ ring mapping. With IORING_FEAT_SINGLE_MMAP this is the very same
    /// slice as `sq_region` (same ptr and len) and must only be unmapped once.
    cq_region: sys.Region,
    /// The SQE array mapping (IORING_OFF_SQES).
    sqe_region: sys.Region,
    /// Number of io_uring_enter syscalls this ring has made (stage 04).
    enter_calls: u64 = 0,
    /// Optional instrumentation hook (see Observer).
    observer: ?Observer = null,

    /// Stage 02. Create a ring with `entries` SQEs and map everything.
    ///
    /// - zero an io_uring_params, apply `opts`, call `sys.setup`
    /// - map the SQ ring (size `sqRingSize`) and CQ ring (`cqRingSize`); with
    ///   IORING_FEAT_SINGLE_MMAP map once with the larger size and alias
    /// - map the SQE array (`sq_entries * @sizeOf(Sqe)` at IORING_OFF_SQES)
    /// - resolve every pointer from `params.sq_off` / `params.cq_off`
    /// - read `ring_mask`/`ring_entries` once into `mask`/`entries`
    /// - fill the SQ index array with the identity mapping (array[i] = i) so
    ///   publishing an SQE is just a tail bump
    /// On any failure, undo what was already done (errdefer).
    pub fn init(entries: u32, opts: InitOptions) sys.Error!Ring {
        var p = std.mem.zeroes(Params);
        p.flags = opts.flags;
        if (opts.cq_entries != 0) {
            p.flags |= linux.IORING_SETUP_CQSIZE;
            p.cq_entries = opts.cq_entries;
        }
        const fd = try sys.setup(entries, &p);
        errdefer sys.close(fd);

        const single = p.features & linux.IORING_FEAT_SINGLE_MMAP != 0;
        var sq_size = sqRingSize(&p);
        const cq_size = cqRingSize(&p);
        if (single) sq_size = @max(sq_size, cq_size);

        const sq_region = try sys.mmapShared(fd, sq_size, linux.IORING_OFF_SQ_RING);
        errdefer sys.munmap(sq_region);
        const cq_region = if (single) sq_region else try sys.mmapShared(fd, cq_size, linux.IORING_OFF_CQ_RING);
        errdefer if (!single) sys.munmap(cq_region);
        const sqe_region = try sys.mmapShared(fd, @as(usize, p.sq_entries) * @sizeOf(Sqe), linux.IORING_OFF_SQES);

        const so = p.sq_off;
        const co = p.cq_off;
        const array_ptr: [*]u32 = @ptrCast(@alignCast(&sq_region[so.array]));
        const sqes_ptr: [*]Sqe = @ptrCast(@alignCast(sqe_region.ptr));
        const cqes_ptr: [*]Cqe = @ptrCast(@alignCast(&cq_region[co.cqes]));

        const ring: Ring = .{
            .fd = fd,
            .params = p,
            .sq = .{
                .head = u32At(sq_region, so.head),
                .tail = u32At(sq_region, so.tail),
                .mask = u32At(sq_region, so.ring_mask).*,
                .entries = u32At(sq_region, so.ring_entries).*,
                .flags = u32At(sq_region, so.flags),
                .dropped = u32At(sq_region, so.dropped),
                .array = array_ptr[0..p.sq_entries],
                .sqes = sqes_ptr[0..p.sq_entries],
            },
            .cq = .{
                .head = u32At(cq_region, co.head),
                .tail = u32At(cq_region, co.tail),
                .mask = u32At(cq_region, co.ring_mask).*,
                .entries = u32At(cq_region, co.ring_entries).*,
                .overflow = u32At(cq_region, co.overflow),
                .cqes = cqes_ptr[0..p.cq_entries],
            },
            .sq_region = sq_region,
            .cq_region = cq_region,
            .sqe_region = sqe_region,
        };
        for (ring.sq.array, 0..) |*slot, i| slot.* = @intCast(i);
        return ring;
    }

    /// Stage 02. Unmap everything (the CQ region only if it is distinct from the
    /// SQ region) and close the ring fd. Safe to call exactly once.
    pub fn deinit(self: *Ring) void {
        sys.munmap(self.sqe_region);
        if (self.cq_region.ptr != self.sq_region.ptr) sys.munmap(self.cq_region);
        sys.munmap(self.sq_region);
        sys.close(self.fd);
        self.* = undefined;
    }

    /// Stage 03. Hand out the next free SQE, or null if the SQ is full
    /// (`sqe_tail - head == entries`, where `head` is loaded with acquire).
    /// Does not zero the SQE: the `ops.prep*` helpers overwrite every field.
    pub fn getSqe(self: *Ring) ?*Sqe {
        const head = @atomicLoad(u32, self.sq.head, .acquire);
        if (ringUsed(head, self.sq.sqe_tail) >= self.sq.entries) return null;
        const sqe = &self.sq.sqes[self.sq.sqe_tail & self.sq.mask];
        self.sq.sqe_tail +%= 1;
        return sqe;
    }

    /// Stage 03. Publish every SQE handed out since the last flush by storing
    /// `sqe_tail` into the shared SQ tail with **release** ordering (so the
    /// kernel sees fully written SQEs before it sees the new tail). Calls
    /// `observer.on_submit` for each newly published SQE (if `observer` is set;
    /// tested in stage 03, relied on by the stage 06-08 tests).
    /// Returns how many SQEs are now in the SQ waiting for the kernel
    /// (shared tail - acquire-loaded head); pass that as `to_submit`.
    pub fn flushSq(self: *Ring) u32 {
        if (self.sq.sqe_tail != self.sq.sqe_head) {
            if (self.observer) |o| {
                const now = sys.nowNs();
                var i = self.sq.sqe_head;
                while (i != self.sq.sqe_tail) : (i +%= 1) {
                    o.on_submit(o.ctx, &self.sq.sqes[i & self.sq.mask], now);
                }
            }
            self.sq.sqe_head = self.sq.sqe_tail;
            @atomicStore(u32, self.sq.tail, self.sq.sqe_tail, .release);
        }
        return ringUsed(@atomicLoad(u32, self.sq.head, .acquire), self.sq.sqe_tail);
    }

    /// Stage 03. Flush and submit without waiting. Returns SQEs consumed.
    pub fn submit(self: *Ring) sys.Error!u32 {
        return self.submitAndWait(0);
    }

    /// Stage 03/04. Flush, then call io_uring_enter(to_submit, wait_nr, flags)
    /// where flags includes IORING_ENTER_GETEVENTS when `wait_nr > 0` or when
    /// the kernel has flagged a CQ overflow (so the backlog gets flushed).
    /// Skips the syscall entirely when there is nothing to submit and nothing
    /// to wait for. Retries on EINTR. Every io_uring_enter increments
    /// `enter_calls`. Returns the number of SQEs consumed.
    pub fn submitAndWait(self: *Ring, wait_nr: u32) sys.Error!u32 {
        const to_submit = self.flushSq();
        const overflow = self.cqOverflowFlag();
        if (to_submit == 0 and wait_nr == 0 and !overflow) return 0;
        var flags: u32 = 0;
        if (wait_nr > 0 or overflow) flags |= linux.IORING_ENTER_GETEVENTS;
        while (true) {
            self.enter_calls += 1;
            return sys.enter(self.fd, to_submit, wait_nr, flags) catch |err| switch (err) {
                error.Interrupted => continue,
                else => return err,
            };
        }
    }

    /// Stage 03. Return the CQE at the CQ head without consuming it, or null if
    /// the CQ is empty. The CQ tail must be loaded with **acquire** so the CQE
    /// contents written by the kernel are visible.
    pub fn peekCqe(self: *Ring) ?*Cqe {
        const head = self.cq.head.*;
        const tail = @atomicLoad(u32, self.cq.tail, .acquire);
        if (head == tail) return null;
        return &self.cq.cqes[head & self.cq.mask];
    }

    /// Stage 03. Mark the CQE returned by `peekCqe`/`waitCqe` as consumed:
    /// call `observer.on_complete` (if set), then `cqAdvance(1)`.
    pub fn cqeSeen(self: *Ring, cqe: *Cqe) void {
        if (self.observer) |o| o.on_complete(o.ctx, cqe, sys.nowNs());
        self.cqAdvance(1);
    }

    /// Stage 03. Advance the CQ head by `n` with a **release** store, telling
    /// the kernel those slots may be reused. Does not call the observer.
    pub fn cqAdvance(self: *Ring, n: u32) void {
        @atomicStore(u32, self.cq.head, self.cq.head.* +% n, .release);
    }

    /// Stage 03. Return the next CQE, entering the kernel (submitting anything
    /// pending and waiting for 1 completion) only if none is ready.
    pub fn waitCqe(self: *Ring) sys.Error!*Cqe {
        while (true) {
            if (self.peekCqe()) |cqe| return cqe;
            _ = try self.submitAndWait(1);
        }
    }

    /// Stage 04. Free SQ slots: `entries - (sqe_tail - acquire(head))`.
    pub fn sqSpaceLeft(self: *Ring) u32 {
        return self.sq.entries - self.sqPending();
    }

    /// Stage 04. SQEs handed out by getSqe that the kernel has not consumed yet
    /// (`sqe_tail - acquire(head)`), whether or not they were flushed.
    pub fn sqPending(self: *Ring) u32 {
        return ringUsed(@atomicLoad(u32, self.sq.head, .acquire), self.sq.sqe_tail);
    }

    /// Stage 04. CQEs ready to reap: `acquire(tail) - head`.
    pub fn cqReady(self: *Ring) u32 {
        return ringUsed(self.cq.head.*, @atomicLoad(u32, self.cq.tail, .acquire));
    }

    /// Stage 04. True if the kernel set IORING_SQ_CQ_OVERFLOW in the SQ flags:
    /// completions are waiting in the kernel's overflow list because the CQ
    /// was full. They are flushed into the CQ by an io_uring_enter with
    /// IORING_ENTER_GETEVENTS once there is room.
    pub fn cqOverflowFlag(self: *Ring) bool {
        return @atomicLoad(u32, self.sq.flags, .acquire) & linux.IORING_SQ_CQ_OVERFLOW != 0;
    }

    /// Stage 04. Like getSqe, but when the SQ is full, submit what is queued
    /// (one io_uring_enter) and try again. Returns error.SubmissionQueueFull
    /// only if the SQ is still full after submitting.
    pub fn getSqeAuto(self: *Ring) (sys.Error || error{SubmissionQueueFull})!*Sqe {
        if (self.getSqe()) |sqe| return sqe;
        _ = try self.submit();
        return self.getSqe() orelse error.SubmissionQueueFull;
    }

    /// Stage 04. Batch-reap: copy up to `out.len` ready CQEs into `out`,
    /// handling wrap-around, then advance the head once. If fewer than
    /// `wait_nr` are ready, or none are ready but the overflow flag is set,
    /// first call `submitAndWait(wait_nr)`. Calls `observer.on_complete` for
    /// each copied CQE. Returns the number copied.
    pub fn copyCqes(self: *Ring, out: []Cqe, wait_nr: u32) sys.Error!u32 {
        var ready = self.cqReady();
        if (ready < wait_nr or (ready == 0 and self.cqOverflowFlag())) {
            _ = try self.submitAndWait(wait_nr);
            ready = self.cqReady();
        }
        const n: u32 = @intCast(@min(ready, out.len));
        const head = self.cq.head.*;
        const now = if (self.observer != null) sys.nowNs() else 0;
        for (0..n) |i| {
            out[i] = self.cq.cqes[(head +% @as(u32, @intCast(i))) & self.cq.mask];
            if (self.observer) |o| o.on_complete(o.ctx, &out[i], now);
        }
        self.cqAdvance(n);
        return n;
    }
};

fn u32At(region: sys.Region, offset: u32) *u32 {
    return @ptrCast(@alignCast(&region[offset]));
}
