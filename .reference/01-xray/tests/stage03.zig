//! Stage 03: First light, NOP. Implement ring.ringUsed, ring.cqeResult,
//! ops.prepNop and Ring.getSqe/flushSq/submit/submitAndWait/peekCqe/
//! cqeSeen/cqAdvance/waitCqe.
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const ops = xray.ops;
const Ring = xray.Ring;
const Cqe = xray.ring.Cqe;
const Sqe = xray.ring.Sqe;

test "ringUsed is wrap-safe" {
    try h.expectEq("ringUsed(0, 0)", @as(u32, 0), xray.ring.ringUsed(0, 0), "");
    try h.expectEq("ringUsed(3, 7)", @as(u32, 4), xray.ring.ringUsed(3, 7), "");
    try h.expectEq("ringUsed(0xFFFF_FFFE, 2)", @as(u32, 4), xray.ring.ringUsed(0xFFFF_FFFE, 2), "head and tail are free-running u32s that wrap at 2^32: use wrapping subtraction (-%)");
    try h.expectEq("ringUsed(0xFFFF_FFFF, 0)", @as(u32, 1), xray.ring.ringUsed(0xFFFF_FFFF, 0), "");
}

test "cqeResult decodes res" {
    var cqe: Cqe = .{ .user_data = 0, .res = 5, .flags = 0 };
    try h.expectEq("cqeResult(res=5)", @as(xray.sys.Error!u32, 5), xray.ring.cqeResult(&cqe), "");
    cqe.res = 0;
    try h.expectEq("cqeResult(res=0)", @as(xray.sys.Error!u32, 0), xray.ring.cqeResult(&cqe), "");
    cqe.res = -22;
    try h.expectEq("cqeResult(res=-22)", @as(xray.sys.Error!u32, error.InvalidArgument), xray.ring.cqeResult(&cqe), "res is an i32: sign-extend to isize before @bitCast to usize, or -22 looks like a huge positive number");
    cqe.res = -9;
    try h.expectEq("cqeResult(res=-9)", @as(xray.sys.Error!u32, error.BadFileDescriptor), xray.ring.cqeResult(&cqe), "");
}

test "prepNop overwrites every field of a dirty SQE" {
    var sqe: Sqe = undefined;
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepNop(&sqe, 42);
    try h.expectEq("opcode", linux.IORING_OP.NOP, sqe.opcode, "");
    try h.expectEq("user_data", @as(u64, 42), sqe.user_data, "");
    try h.expectEq("fd", @as(i32, -1), sqe.fd, "NOP uses fd = -1");
    try h.expectEq("flags", @as(u8, 0), sqe.flags, "SQE slots are reused: zero the whole SQE first (sqe.* = std.mem.zeroes(Sqe))");
    try h.expectEq("ioprio", @as(u16, 0), sqe.ioprio, "zero every field");
    try h.expectEq("off", @as(u64, 0), sqe.off, "zero every field");
    try h.expectEq("addr", @as(u64, 0), sqe.addr, "zero every field");
    try h.expectEq("len", @as(u32, 0), sqe.len, "zero every field");
    try h.expectEq("rw_flags", @as(u32, 0), sqe.rw_flags, "zero every field");
    try h.expectEq("buf_index", @as(u16, 0), sqe.buf_index, "zero every field");
    try h.expectEq("personality", @as(u16, 0), sqe.personality, "zero every field");
    try h.expectEq("splice_fd_in", @as(i32, 0), sqe.splice_fd_in, "zero every field");
    try h.expectEq("addr3", @as(u64, 0), sqe.addr3, "zero every field");
    try h.expectEq("resv", @as(u64, 0), sqe.resv, "zero every field");
}

test "getSqe hands out consecutive slots without publishing them" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    const a = ring.getSqe() orelse return h.fail("getSqe returned null on an empty ring", .{});
    const b = ring.getSqe() orelse return h.fail("second getSqe returned null", .{});
    try h.check(a == &ring.sq.sqes[0] and b == &ring.sq.sqes[1], "expected &sqes[0] then &sqes[1] (index = sqe_tail & mask)", .{});
    try h.expectEq("sq.sqe_tail", @as(u32, 2), ring.sq.sqe_tail, "count handed-out SQEs in the local sqe_tail");
    try h.expectEq("shared sq tail", @as(u32, 0), ring.sq.tail.*, "getSqe must NOT publish: the kernel could read a half-written SQE. Publishing is flushSq's job");
}

test "flushSq publishes the tail" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    ops.prepNop(ring.getSqe().?, 1);
    ops.prepNop(ring.getSqe().?, 2);
    try h.expectEq("flushSq()", @as(u32, 2), ring.flushSq(), "return how many SQEs now sit in the SQ for the kernel");
    try h.expectEq("shared sq tail", @as(u32, 2), ring.sq.tail.*, "store sqe_tail into *sq.tail with @atomicStore(..., .release)");
    try h.expectEq("sq.sqe_head", @as(u32, 2), ring.sq.sqe_head, "remember what you published in sqe_head");
    try h.expectEq("flushSq() again", @as(u32, 2), ring.flushSq(), "the kernel has not consumed them yet (no io_uring_enter), so 2 are still pending");
    try h.expectEq("sq head", @as(u32, 0), ring.sq.head.*, "");
}

test "first light: a NOP comes back with its user_data" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "waitCqe never returned: did submit() actually call io_uring_enter with to_submit = 1?");
    defer wd.stop();
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    ops.prepNop(ring.getSqe().?, 0xdead_beef);
    const submitted = try h.must("submit()", ring.submit());
    try h.expectEq("submit()", @as(u32, 1), submitted, "submit returns the number of SQEs the kernel consumed");
    try h.expectEq("sq head after submit", @as(u32, 1), ring.sq.head.*, "");
    const cqe = try h.must("waitCqe()", ring.waitCqe());
    try h.expectEq("cqe.user_data", @as(u64, 0xdead_beef), cqe.user_data, "user_data is passed through untouched");
    try h.expectEq("cqe.res", @as(i32, 0), cqe.res, "");
    ring.cqeSeen(cqe);
    try h.expectEq("cq head after cqeSeen", @as(u32, 1), ring.cq.head.*, "cqeSeen must advance *cq.head (release store) so the kernel can reuse the slot");
    try h.check(ring.peekCqe() == null, "peekCqe should be null after consuming the only CQE", .{});
}

test "peekCqe is null on an empty CQ" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    try h.check(ring.peekCqe() == null, "peekCqe returned a CQE on a fresh ring: compare head with the acquire-loaded tail", .{});
}

test "waitCqe submits pending SQEs itself" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "waitCqe blocked forever: if no CQE is ready it must flush + io_uring_enter(to_submit, 1, GETEVENTS)");
    defer wd.stop();
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    ops.prepNop(ring.getSqe().?, 7);
    const cqe = try h.must("waitCqe()", ring.waitCqe());
    try h.expectEq("cqe.user_data", @as(u64, 7), cqe.user_data, "");
    ring.cqeSeen(cqe);
}

test "submitAndWait(n) returns with n completions ready" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "submitAndWait hung");
    defer wd.stop();
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    for (0..3) |i| ops.prepNop(ring.getSqe().?, i);
    const n = try h.must("submitAndWait(3)", ring.submitAndWait(3));
    try h.expectEq("submitAndWait(3)", @as(u32, 3), n, "");
    for (0..3) |i| {
        const cqe = ring.peekCqe() orelse return h.fail("expected 3 CQEs ready, ran out at {d}", .{i});
        try h.expectEq("user_data", @as(u64, i), cqe.user_data, "CQEs for NOPs arrive in submission order");
        ring.cqeSeen(cqe);
    }
}

test "1000 NOPs through a 4-entry ring (free-running counters)" {
    var wd: h.Watchdog = undefined;
    wd.start(10, "the 1000-NOP loop hung: maybe a masked tail (tail & mask) was stored, so the kernel thinks the ring is empty");
    defer wd.stop();
    var ring = try h.must("Ring.init(4)", Ring.init(4, .{}));
    defer ring.deinit();
    for (0..1000) |i| {
        const sqe = ring.getSqe() orelse return h.fail("getSqe returned null at iteration {d} even though the ring is empty: compare sqe_tail - head (wrapping), not masked values", .{i});
        ops.prepNop(sqe, i);
        _ = try h.must("submit", ring.submit());
        const cqe = try h.must("waitCqe", ring.waitCqe());
        if (cqe.user_data != i) return h.fail("iteration {d}: got user_data {d}; index the CQE array with head & mask", .{ i, cqe.user_data });
        ring.cqeSeen(cqe);
    }
    try h.expectEq("shared sq tail", @as(u32, 1000), ring.sq.tail.*, "store the free-running counter, never tail & mask");
    try h.expectEq("sq head", @as(u32, 1000), ring.sq.head.*, "");
    try h.expectEq("cq head", @as(u32, 1000), ring.cq.head.*, "cq head is free-running too");
}

test "cqAdvance(n) moves the head by n" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "hung");
    defer wd.stop();
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    for (0..4) |i| ops.prepNop(ring.getSqe().?, i);
    _ = try h.must("submitAndWait(4)", ring.submitAndWait(4));
    ring.cqAdvance(3);
    try h.expectEq("cq head", @as(u32, 3), ring.cq.head.*, "");
    const last = ring.peekCqe() orelse return h.fail("one CQE should remain", .{});
    try h.expectEq("remaining user_data", @as(u64, 3), last.user_data, "");
    ring.cqeSeen(last);
}

const Spy = struct {
    submits: u32 = 0,
    completes: u32 = 0,
    last_submit_ud: u64 = 0,
    last_complete_ud: u64 = 0,

    fn observer(self: *Spy) xray.ring.Observer {
        return .{ .ctx = self, .on_submit = onSubmit, .on_complete = onComplete };
    }
    fn onSubmit(ctx: *anyopaque, sqe: *const Sqe, now: u64) void {
        _ = now;
        const self: *Spy = @ptrCast(@alignCast(ctx));
        self.submits += 1;
        self.last_submit_ud = sqe.user_data;
    }
    fn onComplete(ctx: *anyopaque, cqe: *const Cqe, now: u64) void {
        _ = now;
        const self: *Spy = @ptrCast(@alignCast(ctx));
        self.completes += 1;
        self.last_complete_ud = cqe.user_data;
    }
};

test "flushSq and cqeSeen report to ring.observer" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "hung");
    defer wd.stop();
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    var spy: Spy = .{};
    ring.observer = spy.observer();
    ops.prepNop(ring.getSqe().?, 10);
    ops.prepNop(ring.getSqe().?, 11);
    try h.expectEq("on_submit calls before flushSq", @as(u32, 0), spy.submits, "");
    _ = ring.flushSq();
    try h.expectEq("on_submit calls after flushSq", @as(u32, 2), spy.submits, "if ring.observer is set, flushSq calls observer.on_submit(ctx, sqe, now) once per newly published SQE");
    try h.expectEq("last on_submit user_data", @as(u64, 11), spy.last_submit_ud, "");
    _ = ring.flushSq();
    try h.expectEq("on_submit calls after a second flushSq", @as(u32, 2), spy.submits, "only report SQEs published by THIS flush (sqe_head..sqe_tail)");
    _ = try h.must("submitAndWait(2)", ring.submitAndWait(2));
    while (ring.peekCqe()) |cqe| ring.cqeSeen(cqe);
    try h.expectEq("on_complete calls", @as(u32, 2), spy.completes, "cqeSeen calls observer.on_complete(ctx, cqe, now) before advancing the head");
    try h.expectEq("last on_complete user_data", @as(u64, 11), spy.last_complete_ud, "");
}
