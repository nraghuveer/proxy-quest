//! Stage 08: X-Ray vision. Implement everything in src/xray.zig,
//! ops.prepTimeout, and the `tick` op in proxy.zig.
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const ops = xray.ops;
const X = xray.xray;
const Histogram = X.Histogram;
const Ring = xray.Ring;
const Sqe = xray.ring.Sqe;
const Cqe = xray.ring.Cqe;
const tui = xray.tui;

test "bucketOf / bucketLower / bucketUpper" {
    const cases = [_]struct { v: u64, b: u7 }{
        .{ .v = 0, .b = 0 },                     .{ .v = 1, .b = 1 },     .{ .v = 2, .b = 2 },
        .{ .v = 3, .b = 2 },                     .{ .v = 4, .b = 3 },     .{ .v = 1000, .b = 10 },
        .{ .v = 1023, .b = 10 },                 .{ .v = 1024, .b = 11 }, .{ .v = 1_000_000, .b = 20 },
        .{ .v = std.math.maxInt(u64), .b = 64 },
    };
    for (cases) |c| {
        const got = Histogram.bucketOf(c.v);
        try h.check(got == c.b, "bucketOf({d}) = {d}, expected {d} (number of significant bits: 64 - @clz(v))", .{ c.v, got, c.b });
    }
    try h.expectEq("bucketLower(0)", @as(u64, 0), Histogram.bucketLower(0), "");
    try h.expectEq("bucketLower(1)", @as(u64, 1), Histogram.bucketLower(1), "");
    try h.expectEq("bucketLower(11)", @as(u64, 1024), Histogram.bucketLower(11), "");
    try h.expectEq("bucketUpper(0)", @as(u64, 0), Histogram.bucketUpper(0), "");
    try h.expectEq("bucketUpper(1)", @as(u64, 1), Histogram.bucketUpper(1), "");
    try h.expectEq("bucketUpper(10)", @as(u64, 1023), Histogram.bucketUpper(10), "");
    try h.expectEq("bucketUpper(64)", @as(u64, std.math.maxInt(u64)), Histogram.bucketUpper(64), "1 << 64 overflows a u64: special-case the last bucket");
}

test "record tracks count, sum, min, max, mean" {
    var hist: Histogram = .{};
    try h.expectEq("empty mean", @as(u64, 0), hist.mean(), "");
    for ([_]u64{ 10, 20, 30, 0, 40 }) |v| hist.record(v);
    try h.expectEq("count", @as(u64, 5), hist.count, "");
    try h.expectEq("sum", @as(u64, 100), hist.sum, "");
    try h.expectEq("min", @as(u64, 0), hist.min, "");
    try h.expectEq("max", @as(u64, 40), hist.max, "");
    try h.expectEq("mean", @as(u64, 20), hist.mean(), "");
    try h.expectEq("buckets[0]", @as(u64, 1), hist.buckets[0], "");
    try h.expectEq("buckets[bucketOf(10)]", @as(u64, 1), hist.buckets[4], "");
}

test "percentiles are bucket upper bounds, clamped to max" {
    var hist: Histogram = .{};
    try h.expectEq("percentile of an empty histogram", @as(u64, 0), hist.percentile(50), "");
    for (0..1000) |_| hist.record(1000);
    for (0..10) |_| hist.record(1_000_000);
    try h.expectEq("p50", @as(u64, 1023), hist.percentile(50), "1000 lives in bucket 10 = [512, 1023]; report the bucket's upper bound");
    try h.expectEq("p99", @as(u64, 1023), hist.percentile(99), "rank = ceil(0.99 * 1010) = 1000, still inside bucket 10");
    try h.expectEq("p99.9", @as(u64, 1_000_000), hist.percentile(99.9), "rank 1009 lands in bucket 20 = [524288, 1048575]; clamp to max = 1000000");
    try h.expectEq("p100", @as(u64, 1_000_000), hist.percentile(100), "");
    try h.expectEq("p0", @as(u64, 1023), hist.percentile(0), "rank is clamped to at least 1");
}

test "merge adds two histograms" {
    var a: Histogram = .{};
    var b: Histogram = .{};
    a.record(5);
    a.record(7);
    b.record(1);
    b.record(100);
    a.merge(&b);
    try h.expectEq("count", @as(u64, 4), a.count, "");
    try h.expectEq("sum", @as(u64, 113), a.sum, "");
    try h.expectEq("min", @as(u64, 1), a.min, "");
    try h.expectEq("max", @as(u64, 100), a.max, "");
    try h.expectEq("buckets[3]", @as(u64, 2), a.buckets[3], "");
}

test "prepTimeout fields, and a TIMEOUT fires with -ETIME" {
    var wd: h.Watchdog = undefined;
    wd.start(5, "the 10 ms TIMEOUT never completed: sqe.addr must point at a kernel_timespec, len = 1");
    defer wd.stop();
    var ts: linux.kernel_timespec = .{ .sec = 0, .nsec = 10 * std.time.ns_per_ms };
    var sqe: Sqe = undefined;
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepTimeout(&sqe, &ts, 0, 0, 5);
    try h.expectEq("TIMEOUT opcode", linux.IORING_OP.TIMEOUT, sqe.opcode, "");
    try h.expectEq("TIMEOUT addr", @as(u64, @intFromPtr(&ts)), sqe.addr, "");
    try h.expectEq("TIMEOUT len", @as(u32, 1), sqe.len, "len is the number of timespecs: 1");
    try h.expectEq("TIMEOUT off (count)", @as(u64, 0), sqe.off, "");
    try h.expectEq("TIMEOUT fd", @as(i32, -1), sqe.fd, "");

    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    ops.prepTimeout(ring.getSqe().?, &ts, 0, 0, 5);
    const t0 = h.nowNs();
    const cqe = try h.must("waitCqe", ring.waitCqe());
    const dt = h.nowNs() - t0;
    try h.expectEq("TIMEOUT cqe.res", -@as(i32, @intFromEnum(linux.E.TIME)), cqe.res, "an expired timeout completes with -ETIME");
    ring.cqeSeen(cqe);
    try h.check(dt >= 9 * std.time.ns_per_ms, "the timeout fired after only {d} ns", .{dt});
}

test "Stats observes every NOP (cqeSeen and copyCqes)" {
    const gpa = std.testing.allocator;
    var ring = try h.must("Ring.init(16)", Ring.init(16, .{}));
    defer ring.deinit();
    var stats = X.Stats.init(gpa);
    defer stats.deinit();
    ring.observer = stats.observer();

    for (0..10) |i| ops.prepNop(ring.getSqe().?, i);
    _ = try h.must("submitAndWait(10)", ring.submitAndWait(10));
    try h.expectEq("inflight before reaping", @as(u32, 10), stats.inflight, "flushSq calls observer.on_submit for each published SQE");
    try h.expectEq("max_inflight", @as(u32, 10), stats.max_inflight, "");
    while (ring.peekCqe()) |c| ring.cqeSeen(c);
    try h.expectEq("NOP count", @as(u64, 10), stats.histogram(.NOP).count, "onComplete records (now - t0) into ops[opcode]");
    try h.expectEq("inflight after reaping", @as(u32, 0), stats.inflight, "");

    for (0..5) |i| ops.prepNop(ring.getSqe().?, 100 + i);
    var out: [8]Cqe = undefined;
    const n = try h.must("copyCqes(&out, 5)", ring.copyCqes(&out, 5));
    try h.expectEq("copyCqes", @as(u32, 5), n, "");
    try h.expectEq("NOP count after copyCqes", @as(u64, 15), stats.histogram(.NOP).count, "copyCqes must call observer.on_complete for each CQE too");
    try h.expectEq("submitted", @as(u64, 15), stats.submitted, "");
    try h.expectEq("completed", @as(u64, 15), stats.completed, "");
    try h.expectEq("untracked", @as(u64, 0), stats.untracked, "");
    try h.expectEq("pending entries left", @as(u32, 0), stats.pending.count(), "remove user_data from `pending` on completion");
    try h.check(stats.histogram(.NOP).max < std.time.ns_per_s, "a NOP took {d} ns? latency should be now - publish time", .{stats.histogram(.NOP).max});
}

test "Stats: errors and unknown completions" {
    const gpa = std.testing.allocator;
    var stats = X.Stats.init(gpa);
    defer stats.deinit();
    var sqe: Sqe = undefined;
    ops.prepNop(&sqe, 1);
    sqe.opcode = .READ;
    stats.onSubmit(&sqe, 1000);
    const bad: Cqe = .{ .user_data = 1, .res = -9, .flags = 0 };
    stats.onComplete(&bad, 1500);
    try h.expectEq("errors", @as(u64, 1), stats.errors, "count res < 0");
    try h.expectEq("READ count", @as(u64, 1), stats.histogram(.READ).count, "");
    try h.expectEq("READ max latency", @as(u64, 500), stats.histogram(.READ).max, "latency = now_ns - t0");
    const stray: Cqe = .{ .user_data = 999, .res = 0, .flags = 0 };
    stats.onComplete(&stray, 2000);
    try h.expectEq("untracked", @as(u64, 1), stats.untracked, "a CQE whose user_data is not pending is untracked");
    try h.expectEq("inflight never underflows", @as(u32, 0), stats.inflight, "use saturating subtraction (-|=)");
}

test "sample reads ring occupancy without syscalls" {
    var ring = try h.must("Ring.init(8)", Ring.init(8, .{}));
    defer ring.deinit();
    for (0..3) |i| ops.prepNop(ring.getSqe().?, i);
    var s = X.sample(&ring);
    try h.expectEq("sq_pending before flush", @as(u32, 0), s.sq_pending, "sample looks at the SHARED tail; un-flushed SQEs are invisible to the kernel");
    _ = ring.flushSq();
    const calls = ring.enter_calls;
    s = X.sample(&ring);
    try h.expectEq("sq_pending after flush", @as(u32, 3), s.sq_pending, "sq_pending = shared tail - shared head");
    try h.expectEq("sq_entries", @as(u32, 8), s.sq_entries, "");
    try h.expectEq("cq_entries", @as(u32, 16), s.cq_entries, "");
    try h.expectEq("cq_ready", @as(u32, 0), s.cq_ready, "");
    try h.expectEq("enter_calls", calls, ring.enter_calls, "sample must not make syscalls");
    _ = try h.must("submitAndWait(3)", ring.submitAndWait(3));
    s = X.sample(&ring);
    try h.expectEq("sq_pending after submit", @as(u32, 0), s.sq_pending, "");
    try h.expectEq("cq_ready after submit", @as(u32, 3), s.cq_ready, "");
    try h.check(!s.cq_overflow_flag, "no overflow expected", .{});
    ring.cqAdvance(3);
    try h.expectEq("cq_ready after reaping", @as(u32, 0), X.sample(&ring).cq_ready, "");
}

test "sample sees a CQ overflow" {
    var ring = try h.must("Ring.init(4)", Ring.init(4, .{}));
    defer ring.deinit();
    for (0..3) |b| {
        for (0..4) |i| ops.prepNop(ring.getSqe().?, b * 4 + i);
        _ = try h.must("submit", ring.submit());
    }
    const s = X.sample(&ring);
    try h.expectEq("cq_ready", @as(u32, 8), s.cq_ready, "");
    try h.check(s.cq_overflow_flag, "IORING_SQ_CQ_OVERFLOW should be visible in the sample", .{});
    var out: [16]Cqe = undefined;
    var total: u32 = 0;
    for (0..10) |_| total += try h.must("copyCqes", ring.copyCqes(&out, 0));
    try h.expectEq("drained", @as(u32, 12), total, "");
}

test "renderFrame draws the documented layout" {
    const gpa = std.testing.allocator;
    var stats = X.Stats.init(gpa);
    defer stats.deinit();
    for (0..1000) |_| stats.ops[@intFromEnum(linux.IORING_OP.NOP)].record(800);
    for (0..4) |_| stats.ops[@intFromEnum(linux.IORING_OP.RECV)].record(50_000);
    stats.ops[@intFromEnum(linux.IORING_OP.RECV)].record(2_000_000);
    stats.inflight = 5;
    stats.max_inflight = 9;
    stats.submitted = 1010;
    stats.completed = 1005;
    stats.errors = 1;
    const sample: X.RingSample = .{ .sq_pending = 3, .sq_entries = 64, .cq_ready = 1, .cq_entries = 128, .cq_overflow_flag = false, .cq_overflow = 0, .sq_dropped = 0 };
    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.must("renderFrame", X.renderFrame(&w, &stats, sample, .{
        .title = "test",
        .uptime_ns = 1_500_000_000,
        .sessions_active = 2,
        .sessions_total = 17,
        .bytes_in = 1536,
        .bytes_out = 512,
    }));
    const out = w.buffered();
    try h.check(std.mem.startsWith(u8, out, tui.home ++ tui.clear), "a frame starts with tui.home ++ tui.clear", .{});
    try h.expectContains("title line", out, " X-RAY " ++ tui.reset ++ " test  up 1.50s" ++ tui.clear_eol ++ "\n", "");
    try h.expectContains("SQ line", out, " SQ [", "");
    try h.expectContains("SQ occupancy", out, "] 3/64   CQ [", "");
    try h.expectContains("CQ occupancy", out, "] 1/128   overflow no" ++ tui.clear_eol ++ "\n", "");
    try h.expectContains("counters", out, " inflight 5 (max 9)  submitted 1010  completed 1005  errors 1" ++ tui.clear_eol ++ "\n", "");
    try h.expectContains("sessions", out, " sessions 2 active / 17 total  bytes 1.5KiB in / 512B out" ++ tui.clear_eol ++ "\n", "");
    try h.expectContains("table header", out, tui.bold ++ " op                 count       p50       p99       max" ++ tui.reset ++ tui.clear_eol ++ "\n", "format: \" {s:<14}{s:>10}{s:>10}{s:>10}{s:>10}\"");
    try h.expectContains("NOP row", out, " NOP                 1000     800ns     800ns     800ns" ++ tui.clear_eol ++ "\n", "percentile() is clamped to max, so all three are 800ns");
    try h.expectContains("RECV row", out, " RECV                   5    65.5us    2.00ms    2.00ms" ++ tui.clear_eol ++ "\n", "p50 = upper bound of bucket 16 = 65535 ns -> \"65.5us\"");
    try h.check(std.mem.indexOf(u8, out, "ACCEPT") == null, "ops with count == 0 must not get a row", .{});
    try h.check(std.mem.indexOf(u8, out, "NOP").? < std.mem.indexOf(u8, out, "RECV").?, "rows go in opcode order (NOP = 0 before RECV = 27)", .{});
    var it = std.mem.splitScalar(u8, out, '\n');
    var lines: usize = 0;
    while (it.next()) |line| {
        if (it.peek() == null) {
            try h.check(line.len == 0, "the frame must end with \"\\n\"", .{});
            break;
        }
        lines += 1;
        try h.check(std.mem.endsWith(u8, line, tui.clear_eol), "line {d} does not end with tui.clear_eol before \"\\n\"", .{lines});
    }
    try h.expectEq("line count", @as(usize, 8), lines, "6 fixed lines + 2 op rows");
}

test "renderFrame shows an overflow" {
    const gpa = std.testing.allocator;
    var stats = X.Stats.init(gpa);
    defer stats.deinit();
    const sample: X.RingSample = .{ .sq_pending = 0, .sq_entries = 4, .cq_ready = 8, .cq_entries = 8, .cq_overflow_flag = true, .cq_overflow = 0, .sq_dropped = 0 };
    var buf: [4096]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.must("renderFrame", X.renderFrame(&w, &stats, sample, .{}));
    try h.expectContains("CQ occupancy", w.buffered(), "] 8/8   overflow yes", "");
}

const Result = struct { err: ?anyerror = null };

fn proxyClient(port: u16, delay_ms: u64, res: *Result) void {
    const fd = h.connectTo(port) catch |e| {
        res.err = e;
        return;
    };
    defer h.close(fd);
    h.sleepMs(delay_ms);
    var buf: [5]u8 = undefined;
    h.sendAll(fd, "x-ray") catch |e| {
        res.err = e;
        return;
    };
    h.recvExact(fd, &buf) catch |e| {
        h.note("client: no reply through the proxy: {s}", .{@errorName(e)});
        res.err = e;
        return;
    };
    if (!std.mem.eql(u8, &buf, "X-RAY")) res.err = h.fail("client: got \"{s}\"", .{&buf});
}

test "a proxied session, seen through the X-ray" {
    const gpa = std.testing.allocator;
    var wd: h.Watchdog = undefined;
    wd.start(10, "proxy with stats hung");
    defer wd.stop();
    var up: h.Upstream = undefined;
    try h.must("start upstream", up.start(.upper));
    defer up.stop();
    var ring = try h.must("Ring.init(64)", Ring.init(64, .{}));
    defer ring.deinit();
    var stats = X.Stats.init(gpa);
    defer stats.deinit();
    ring.observer = stats.observer();
    const lfd = try h.must("listenTcp", xray.net.listenTcp(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, 16));
    defer xray.sys.close(lfd);
    const port = try h.must("localPort", xray.net.localPort(lfd));
    var p = try h.must("Proxy.init", xray.proxy.Proxy.init(gpa, &ring, lfd, .{ .ip = .{ 127, 0, 0, 1 }, .port = up.port() }, .{}));
    defer p.deinit();

    var res: Result = .{};
    const t = std.Thread.spawn(.{}, proxyClient, .{ port, 0, &res }) catch return h.fail("spawn failed", .{});
    const r = p.run(.{ .max_sessions = 1 });
    t.join();
    try h.must("proxy.run", r);
    if (res.err) |e| return e;

    try h.check(stats.histogram(.ACCEPT).count >= 1, "no ACCEPT latency recorded", .{});
    try h.expectEq("CONNECT count", @as(u64, 1), stats.histogram(.CONNECT).count, "");
    try h.check(stats.histogram(.RECV).count >= 2, "expected >= 2 RECVs, got {d}", .{stats.histogram(.RECV).count});
    try h.check(stats.histogram(.SEND).count >= 2, "expected >= 2 SENDs, got {d}", .{stats.histogram(.SEND).count});
    try h.expectEq("SHUTDOWN count", @as(u64, 2), stats.histogram(.SHUTDOWN).count, "client EOF -> shutdown upstream, upstream EOF -> shutdown client");
    try h.expectEq("CLOSE count", @as(u64, 2), stats.histogram(.CLOSE).count, "");
    try h.expectEq("inflight after run", @as(u32, 1), stats.inflight, "only the re-armed ACCEPT should still be in flight");
    try h.expectEq("untracked", @as(u64, 0), stats.untracked, "");
    try h.check(stats.max_inflight >= 3, "max_inflight = {d}; with ACCEPT + 2 RECVs it should reach at least 3", .{stats.max_inflight});

    var buf: [8192]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.must("renderFrame", X.renderFrame(&w, &stats, X.sample(&ring), .{ .title = "live" }));
    try h.expectContains("frame", w.buffered(), " CONNECT ", "");
    try h.expectContains("frame", w.buffered(), " SHUTDOWN ", "");
}

test "the tick TIMEOUT fires while the proxy is idle" {
    const gpa = std.testing.allocator;
    var wd: h.Watchdog = undefined;
    wd.start(10, "proxy with tick hung");
    defer wd.stop();
    var up: h.Upstream = undefined;
    try h.must("start upstream", up.start(.upper));
    defer up.stop();
    var ring = try h.must("Ring.init(64)", Ring.init(64, .{}));
    defer ring.deinit();
    const lfd = try h.must("listenTcp", xray.net.listenTcp(.{ .ip = .{ 127, 0, 0, 1 }, .port = 0 }, 16));
    defer xray.sys.close(lfd);
    const port = try h.must("localPort", xray.net.localPort(lfd));
    var p = try h.must("Proxy.init", xray.proxy.Proxy.init(gpa, &ring, lfd, .{ .ip = .{ 127, 0, 0, 1 }, .port = up.port() }, .{}));
    defer p.deinit();

    const Tick = struct {
        var calls: u64 = 0;
        fn onTick(ctx: ?*anyopaque, px: *xray.proxy.Proxy) void {
            _ = px;
            const n: *u64 = @ptrCast(@alignCast(ctx.?));
            n.* += 1;
        }
    };
    Tick.calls = 0;
    var res: Result = .{};
    const t = std.Thread.spawn(.{}, proxyClient, .{ port, 200, &res }) catch return h.fail("spawn failed", .{});
    const r = p.run(.{ .max_sessions = 1, .tick_ns = 20 * std.time.ns_per_ms, .on_tick = Tick.onTick, .tick_ctx = &Tick.calls });
    t.join();
    try h.must("proxy.run", r);
    if (res.err) |e| return e;
    try h.check(p.ticks >= 4, "only {d} ticks in >= 200 ms with tick_ns = 20 ms: re-arm the TIMEOUT every time it fires", .{p.ticks});
    try h.expectEq("on_tick calls", p.ticks, Tick.calls, "call on_tick(tick_ctx, proxy) once per tick");
}
