//! Stage 04: Batching & pressure. Implement Ring.sqSpaceLeft, sqPending,
//! cqReady, cqOverflowFlag, getSqeAuto, copyCqes (and make sure
//! submitAndWait counts enter_calls and flushes CQ overflow).
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const ops = xray.ops;
const Ring = xray.Ring;
const Cqe = xray.ring.Cqe;

test "getSqe returns null when the SQ is full" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    try h.expectEq("sqSpaceLeft() on a fresh ring", @as(u32, 8), ring.sqSpaceLeft(), "");
    for (0..8) |i| {
        const sqe = ring.getSqe() orelse return h.fail("getSqe returned null after only {d} SQEs (ring has 8)", .{i});
        ops.prepNop(sqe, i);
    }
    try h.check(ring.getSqe() == null, "the 9th getSqe on an 8-entry ring must return null (SQ full), not overwrite an unsubmitted SQE", .{});
    try h.expectEq("sqSpaceLeft()", @as(u32, 0), ring.sqSpaceLeft(), "");
    try h.expectEq("sqPending()", @as(u32, 8), ring.sqPending(), "");
    _ = try h.must("submitAndWait(8)", ring.submitAndWait(8));
    try h.expectEq("sqSpaceLeft() after submit", @as(u32, 8), ring.sqSpaceLeft(), "the kernel consumed the SQEs during io_uring_enter, advancing the SQ head");
    try h.expectEq("sqPending() after submit", @as(u32, 0), ring.sqPending(), "");
    ring.cqAdvance(ring.cqReady());
}

test "a batch of 8 NOPs costs one io_uring_enter" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "submitAndWait(8) hung");
    defer wd.stop();
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    const before = ring.enter_calls;
    for (0..8) |i| ops.prepNop(ring.getSqe().?, 100 + i);
    const n = try h.must("submitAndWait(8)", ring.submitAndWait(8));
    try h.expectEq("submitAndWait(8)", @as(u32, 8), n, "");
    try h.expectEq("enter_calls delta", @as(u64, 1), ring.enter_calls - before, "increment ring.enter_calls once per io_uring_enter you make");
    try h.expectEq("cqReady()", @as(u32, 8), ring.cqReady(), "cqReady = acquire(cq tail) - cq head");
    ring.cqAdvance(8);
}

test "submit with nothing to do makes no syscall" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    const before = ring.enter_calls;
    const n = try h.must("submit()", ring.submit());
    try h.expectEq("submit() on an empty SQ", @as(u32, 0), n, "");
    try h.expectEq("enter_calls delta", @as(u64, 0), ring.enter_calls - before, "skip io_uring_enter when to_submit == 0 and wait_nr == 0 (and no overflow is flagged)");
}

test "copyCqes reaps a whole batch in order" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    for (0..8) |i| ops.prepNop(ring.getSqe().?, 100 + i);
    _ = try h.must("submitAndWait(8)", ring.submitAndWait(8));
    var out: [16]Cqe = undefined;
    const n = try h.must("copyCqes(&out, 0)", ring.copyCqes(&out, 0));
    try h.expectEq("copyCqes()", @as(u32, 8), n, "copy min(cqReady, out.len) CQEs");
    for (out[0..8], 0..) |c, i| try h.expectEq("out[i].user_data", @as(u64, 100 + i), c.user_data, "");
    try h.expectEq("cq head", @as(u32, 8), ring.cq.head.*, "advance the CQ head once, by n, after copying");
    try h.expectEq("cqReady() after copy", @as(u32, 0), ring.cqReady(), "");
}

test "copyCqes handles CQ wrap-around and small output buffers" {
    var ring = try h.must("Ring.init(4)", Ring.init(4, .{}));
    defer ring.deinit();
    var expect: u64 = 0;
    var next: u64 = 0;
    var out: [3]Cqe = undefined;
    for (0..10) |_| {
        for (0..4) |_| {
            ops.prepNop(ring.getSqe().?, next);
            next += 1;
        }
        _ = try h.must("submitAndWait(4)", ring.submitAndWait(4));
        while (ring.cqReady() > 0) {
            const n = try h.must("copyCqes", ring.copyCqes(&out, 0));
            for (out[0..n]) |c| {
                if (c.user_data != expect) return h.fail("expected user_data {d}, got {d} (cq head {d}): index with (head + i) & mask", .{ expect, c.user_data, ring.cq.head.* });
                expect += 1;
            }
        }
    }
    try h.expectEq("CQEs reaped", @as(u64, 40), expect, "");
}

test "copyCqes(out, wait_nr) waits for wait_nr completions" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "copyCqes with wait_nr hung");
    defer wd.stop();
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    for (0..4) |i| ops.prepNop(ring.getSqe().?, i);
    // Not submitted yet: copyCqes must submit + wait itself.
    var out: [8]Cqe = undefined;
    const n = try h.must("copyCqes(&out, 4)", ring.copyCqes(&out, 4));
    try h.expectEq("copyCqes(&out, 4)", @as(u32, 4), n, "if fewer than wait_nr are ready, call submitAndWait(wait_nr) first");
}

test "getSqeAuto submits when the SQ is full" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "getSqeAuto test hung");
    defer wd.stop();
    var ring = try h.must("Ring.init(4)", Ring.init(4, .{}));
    defer ring.deinit();
    const before = ring.enter_calls;
    for (0..6) |i| {
        const sqe = try h.must("getSqeAuto()", ring.getSqeAuto());
        ops.prepNop(sqe, i);
    }
    try h.expectEq("enter_calls after 6 getSqeAuto on a 4-entry ring", @as(u64, 1), ring.enter_calls - before, "the 5th call finds the SQ full, submits the 4 queued SQEs (one enter), then succeeds");
    _ = try h.must("submitAndWait(6)", ring.submitAndWait(6));
    var out: [8]Cqe = undefined;
    const n = try h.must("copyCqes", ring.copyCqes(&out, 0));
    try h.expectEq("CQEs", @as(u32, 6), n, "");
    for (out[0..6], 0..) |c, i| try h.expectEq("user_data", @as(u64, i), c.user_data, "");
}

test "batching: 64 NOPs one-by-one vs in batches of 8" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    var out: [8]Cqe = undefined;

    var before = ring.enter_calls;
    for (0..64) |i| {
        ops.prepNop(ring.getSqe().?, i);
        _ = try h.must("submitAndWait(1)", ring.submitAndWait(1));
        _ = try h.must("copyCqes", ring.copyCqes(&out, 0));
    }
    const single = ring.enter_calls - before;

    before = ring.enter_calls;
    for (0..8) |b| {
        for (0..8) |i| ops.prepNop(ring.getSqe().?, b * 8 + i);
        _ = try h.must("submitAndWait(8)", ring.submitAndWait(8));
        _ = try h.must("copyCqes", ring.copyCqes(&out, 0));
    }
    const batched = ring.enter_calls - before;
    try h.expectEq("io_uring_enter calls for 64 NOPs one at a time", @as(u64, 64), single, "");
    try h.expectEq("io_uring_enter calls for 64 NOPs in batches of 8", @as(u64, 8), batched, "");
}

test "CQ overflow: with NODROP nothing is lost" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "overflow drain hung");
    defer wd.stop();
    var ring = try h.must("Ring.init(4)", Ring.init(4, .{}));
    defer ring.deinit();
    if (ring.params.features & linux.IORING_FEAT_NODROP == 0) return h.skip("kernel lacks IORING_FEAT_NODROP", .{});
    // 3 batches of 4 NOPs into a CQ with 8 slots, without reaping: 4 must overflow.
    for (0..3) |b| {
        for (0..4) |i| ops.prepNop(ring.getSqe().?, b * 4 + i);
        _ = try h.must("submit()", ring.submit());
    }
    try h.expectEq("cqReady() with a full CQ", @as(u32, 8), ring.cqReady(), "");
    try h.check(ring.cqOverflowFlag(), "12 completions into an 8-slot CQ: the kernel should have set IORING_SQ_CQ_OVERFLOW in *sq.flags (atomic acquire load)", .{});
    try h.expectEq("*cq.overflow (lost CQEs)", @as(u32, 0), ring.cq.overflow.*, "with NODROP the kernel keeps overflowed CQEs on a backlog list instead of dropping them");

    var seen: u64 = 0;
    var out: [3]Cqe = undefined;
    var rounds: usize = 0;
    while (seen < 12 and rounds < 100) : (rounds += 1) {
        const n = try h.must("copyCqes", ring.copyCqes(&out, 0));
        for (out[0..n]) |c| {
            if (c.user_data != seen) return h.fail("expected user_data {d}, got {d}", .{ seen, c.user_data });
            seen += 1;
        }
    }
    try h.expectEq("CQEs recovered", @as(u64, 12), seen, "after the CQ drains, the 4 overflowed CQEs only come back if you io_uring_enter with IORING_ENTER_GETEVENTS: copyCqes must do that when nothing is ready but cqOverflowFlag() is set");
    try h.check(!ring.cqOverflowFlag(), "overflow flag still set after draining everything", .{});
}
