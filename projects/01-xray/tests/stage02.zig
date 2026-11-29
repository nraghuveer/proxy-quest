//! Stage 02: Mapping the rings. Implement sys.mmapShared, sys.munmap,
//! ring.sqRingSize, ring.cqRingSize, Ring.init, Ring.deinit.
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const sys = xray.sys;
const Ring = xray.Ring;

fn inside(region: []const u8, ptr: anytype, len: usize) bool {
    const a = @intFromPtr(ptr);
    const lo = @intFromPtr(region.ptr);
    return a >= lo and a + len <= lo + region.len;
}

test "sqRingSize / cqRingSize follow the offsets" {
    var p = std.mem.zeroes(linux.io_uring_params);
    const fd = try h.must("sys.setup", sys.setup(8, &p));
    defer sys.close(fd);
    try h.expectEq("sqRingSize", @as(usize, p.sq_off.array + 8 * 4), xray.ring.sqRingSize(&p), "the SQ ring ends after the index array: sq_off.array + sq_entries * @sizeOf(u32)");
    try h.expectEq("cqRingSize", @as(usize, p.cq_off.cqes + 16 * 16), xray.ring.cqRingSize(&p), "the CQ ring ends after the CQEs: cq_off.cqes + cq_entries * @sizeOf(io_uring_cqe)");
}

test "mmapShared maps a ring region" {
    var p = std.mem.zeroes(linux.io_uring_params);
    const fd = try h.must("sys.setup", sys.setup(8, &p));
    defer sys.close(fd);
    const len = xray.ring.sqRingSize(&p);
    const region = try h.must("sys.mmapShared(fd, sqRingSize, IORING_OFF_SQ_RING)", sys.mmapShared(fd, len, linux.IORING_OFF_SQ_RING));
    defer sys.munmap(region);
    try h.expectEq("region.len", len, region.len, "return exactly the length you mapped");
    try h.check(@intFromPtr(region.ptr) % std.heap.page_size_min == 0, "mapping is not page aligned", .{});
    const entries: *const u32 = @ptrCast(@alignCast(&region[p.sq_off.ring_entries]));
    try h.expectEq("*(sq ring + sq_off.ring_entries)", @as(u32, 8), entries.*, "map with MAP_SHARED so you see the kernel's memory");
}

test "Ring.init(8) maps the rings" {
    var ring = try h.must("Ring.init(8, .{})", Ring.init(8, .{}));
    defer ring.deinit();
    try h.expectEq("ring.sq.entries", @as(u32, 8), ring.sq.entries, "read *ring_entries from the mapped SQ ring");
    try h.expectEq("ring.sq.mask", @as(u32, 7), ring.sq.mask, "read *ring_mask from the mapped SQ ring");
    try h.expectEq("ring.cq.entries", @as(u32, 16), ring.cq.entries, "");
    try h.expectEq("ring.cq.mask", @as(u32, 15), ring.cq.mask, "");
    try h.expectEq("ring.sq.array.len", @as(usize, 8), ring.sq.array.len, "");
    try h.expectEq("ring.sq.sqes.len", @as(usize, 8), ring.sq.sqes.len, "");
    try h.expectEq("ring.cq.cqes.len", @as(usize, 16), ring.cq.cqes.len, "");
    try h.expectEq("ring.params.sq_entries", @as(u32, 8), ring.params.sq_entries, "keep the params returned by setup in ring.params");
    try h.check(h.fdIsOpen(ring.fd), "ring.fd {d} is not open", .{ring.fd});
}

test "head and tail start at zero" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    try h.expectEq("sq head", @as(u32, 0), ring.sq.head.*, "");
    try h.expectEq("sq tail", @as(u32, 0), ring.sq.tail.*, "");
    try h.expectEq("cq head", @as(u32, 0), ring.cq.head.*, "");
    try h.expectEq("cq tail", @as(u32, 0), ring.cq.tail.*, "");
    try h.expectEq("sq.sqe_head", @as(u32, 0), ring.sq.sqe_head, "");
    try h.expectEq("sq.sqe_tail", @as(u32, 0), ring.sq.sqe_tail, "");
}

test "every pointer lands at its offset inside the mapped regions" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    const so = ring.params.sq_off;
    const co = ring.params.cq_off;
    const sq_base = @intFromPtr(ring.sq_region.ptr);
    const cq_base = @intFromPtr(ring.cq_region.ptr);
    try h.expectEq("sq.head address", sq_base + so.head, @intFromPtr(ring.sq.head), "sq.head must point at sq_region + sq_off.head");
    try h.expectEq("sq.tail address", sq_base + so.tail, @intFromPtr(ring.sq.tail), "");
    try h.expectEq("sq.flags address", sq_base + so.flags, @intFromPtr(ring.sq.flags), "");
    try h.expectEq("sq.dropped address", sq_base + so.dropped, @intFromPtr(ring.sq.dropped), "");
    try h.expectEq("sq.array address", sq_base + so.array, @intFromPtr(ring.sq.array.ptr), "");
    try h.expectEq("cq.head address", cq_base + co.head, @intFromPtr(ring.cq.head), "");
    try h.expectEq("cq.tail address", cq_base + co.tail, @intFromPtr(ring.cq.tail), "");
    try h.expectEq("cq.overflow address", cq_base + co.overflow, @intFromPtr(ring.cq.overflow), "");
    try h.expectEq("cq.cqes address", cq_base + co.cqes, @intFromPtr(ring.cq.cqes.ptr), "");
    try h.expectEq("sq.sqes address", @intFromPtr(ring.sqe_region.ptr), @intFromPtr(ring.sq.sqes.ptr), "the SQE array is its own mapping at IORING_OFF_SQES");
    try h.check(inside(ring.sq_region, ring.sq.array.ptr, ring.sq.array.len * 4), "sq.array runs past the end of sq_region (len {d})", .{ring.sq_region.len});
    try h.check(inside(ring.cq_region, ring.cq.cqes.ptr, ring.cq.cqes.len * 16), "cq.cqes runs past the end of cq_region (len {d})", .{ring.cq_region.len});
    try h.check(ring.sqe_region.len >= 8 * @sizeOf(linux.io_uring_sqe), "sqe_region is too small: {d} bytes", .{ring.sqe_region.len});
}

test "SINGLE_MMAP: the CQ ring shares the SQ mapping" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    if (ring.params.features & linux.IORING_FEAT_SINGLE_MMAP == 0) return h.skip("kernel lacks IORING_FEAT_SINGLE_MMAP", .{});
    try h.check(ring.cq_region.ptr == ring.sq_region.ptr, "with IORING_FEAT_SINGLE_MMAP, map once and set cq_region = sq_region", .{});
    const need = @max(xray.ring.sqRingSize(&ring.params), xray.ring.cqRingSize(&ring.params));
    try h.check(ring.sq_region.len >= need, "the single mapping must cover both rings: len {d} < max(sqRingSize, cqRingSize) = {d}", .{ ring.sq_region.len, need });
}

test "the SQ index array starts as the identity mapping" {
    var ring = try h.must("Ring.init", Ring.init(16, .{}));
    defer ring.deinit();
    for (ring.sq.array, 0..) |v, i| {
        try h.check(v == i, "sq.array[{d}] = {d}; fill it with array[i] = i in init so publishing an SQE is just a tail bump", .{ i, v });
    }
}

test "init honours cq_entries" {
    var ring = try h.must("Ring.init(4, .{ .cq_entries = 32 })", Ring.init(4, .{ .cq_entries = 32 }));
    defer ring.deinit();
    try h.expectEq("cq.entries", @as(u32, 32), ring.cq.entries, "opts.cq_entries != 0 means: set IORING_SETUP_CQSIZE and params.cq_entries");
    try h.expectEq("cq.mask", @as(u32, 31), ring.cq.mask, "");
}

test "init propagates setup errors" {
    if (Ring.init(0, .{})) |r| {
        var ring = r;
        ring.deinit();
        return h.fail("Ring.init(0) succeeded; expected error.InvalidArgument", .{});
    } else |err| {
        try h.check(err == error.InvalidArgument, "Ring.init(0): expected error.InvalidArgument, got error.{s}", .{@errorName(err)});
    }
}

test "deinit closes the ring fd" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    const fd = ring.fd;
    ring.deinit();
    try h.check(!h.fdIsOpen(fd), "ring fd {d} is still open after deinit", .{fd});
}

test "many rings can be created and destroyed" {
    // Leaking mappings or fds would eventually fail here.
    for (0..200) |_| {
        var ring = try h.must("Ring.init(64)", Ring.init(64, .{}));
        ring.deinit();
    }
}

// ---------------------------------------------------------------------------
// The mappings must really be shared with the kernel, and deinit must give
// every one of them back exactly once.
// ---------------------------------------------------------------------------

/// Read a /proc file into `buf` (plain syscalls, quietly). Null on error.
fn readProc(path: [*:0]const u8, buf: []u8) ?[]u8 {
    const rc = linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(rc) != .SUCCESS) return null;
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    var len: usize = 0;
    while (len < buf.len) {
        const n = linux.read(fd, buf[len..].ptr, buf.len - len);
        if (linux.errno(n) != .SUCCESS) return null;
        if (n == 0) break;
        len += n;
    }
    return buf[0..len];
}

/// The number on the "<key>:<whitespace><n>" line of /proc/self/fdinfo/<fd>,
/// or null if the kernel does not print it.
fn fdinfoField(fd: linux.fd_t, key: []const u8) ?u64 {
    var path_buf: [64]u8 = undefined;
    const path = std.fmt.bufPrintZ(&path_buf, "/proc/self/fdinfo/{d}", .{fd}) catch return null;
    var buf: [4096]u8 = undefined;
    const text = readProc(path, &buf) orelse return null;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (!std.mem.startsWith(u8, line, key) or line.len <= key.len or line[key.len] != ':') continue;
        const v = std.mem.trim(u8, line[key.len + 1 ..], " \t");
        return std.fmt.parseInt(u64, v, 10) catch null;
    }
    return null;
}

var maps_buf: [256 * 1024]u8 = undefined;

/// How many io_uring mappings /proc/self/maps lists right now.
fn ioUringMappings() ?usize {
    const text = readProc("/proc/self/maps", &maps_buf) orelse return null;
    var n: usize = 0;
    var lines = std.mem.splitScalar(u8, text, '\n');
    while (lines.next()) |line| {
        if (std.mem.indexOf(u8, line, "io_uring") != null) n += 1;
    }
    return n;
}

test "the kernel sees what you write through the mappings (MAP_SHARED)" {
    var ring = try h.must("Ring.init(8)", Ring.init(8, .{}));
    defer ring.deinit();
    // Hand-write one NOP into SQE slot 0 and publish it by bumping the SQ
    // tail. (Stage 03 builds getSqe/flushSq/submit for this; here we only
    // want to know whether the kernel sees the bytes we write.)
    const magic: u64 = 0x5eed_cafe;
    const sqe = &ring.sq.sqes[0];
    sqe.* = std.mem.zeroes(linux.io_uring_sqe);
    sqe.opcode = .NOP;
    sqe.fd = -1;
    sqe.user_data = magic;
    ring.sq.array[0] = 0;
    @atomicStore(u32, ring.sq.tail, 1, .release);
    ring.sq.sqe_tail = 1;
    ring.sq.sqe_head = 1;

    if (fdinfoField(ring.fd, "SqTail")) |kernel_tail| {
        try h.check(kernel_tail == 1, "you stored 1 into *ring.sq.tail, but the kernel still reads SqTail = {d} (from /proc/self/fdinfo/{d})\n" ++
            "hint: map the rings with MAP_SHARED. With MAP_PRIVATE your first write copies the page, so the kernel never sees your writes and stage 03's NOPs never run", .{ kernel_tail, ring.fd });
    }

    const rc = linux.io_uring_enter(ring.fd, 1, 0, 0, null);
    if (linux.errno(rc) != .SUCCESS) return h.fail("io_uring_enter(fd, 1, 0, 0) failed: {t}", .{linux.errno(rc)});
    try h.check(rc == 1, "the kernel consumed {d} SQEs after you stored sq tail = 1\n" ++
        "hint: map the SQ ring with MAP_SHARED (MAP_PRIVATE gives you a private copy the kernel never sees)", .{rc});
    const cq_tail = @atomicLoad(u32, ring.cq.tail, .acquire);
    try h.check(cq_tail == 1, "the NOP completed, but *ring.cq.tail reads {d}, not 1\n" ++
        "hint: map the CQ ring with MAP_SHARED so the kernel's writes show up in your mapping", .{cq_tail});
    try h.expectEq("cqes[0].user_data", magic, ring.cq.cqes[0].user_data, "the kernel ran an SQE with a different user_data, so it never saw what you wrote into the SQE array: map IORING_OFF_SQES with MAP_SHARED too");
    try h.expectEq("cqes[0].res", @as(i32, 0), ring.cq.cqes[0].res, "");
    @atomicStore(u32, ring.cq.head, 1, .release);
}

test "init + deinit leave no mappings behind" {
    const before = ioUringMappings() orelse return h.skip("cannot read /proc/self/maps", .{});
    var ring = try h.must("Ring.init(8)", Ring.init(8, .{}));
    const during = ioUringMappings() orelse before;
    ring.deinit();
    const after = ioUringMappings() orelse before;
    try h.check(during > before, "Ring.init added no io_uring mapping to /proc/self/maps ({d} before, {d} after)", .{ before, during });
    try h.check(after == before, "{d} io_uring mapping(s) still in /proc/self/maps after deinit ({d} before init, {d} while the ring was up)\n" ++
        "hint: deinit must munmap sqe_region, sq_region and (when it is a separate mapping) cq_region, not just close the fd. A mapping keeps the ring's memory alive even after the fd is closed", .{ after - before, before, during });
}

// Counting munmap calls: a forked child installs a seccomp filter that traps
// munmap(addr, ...) for each region's address and counts the hits in a SIGSYS
// handler (the trapped munmap is skipped; the child exits right after).

const SockFilter = extern struct { code: u16, jt: u8, jf: u8, k: u32 };
const SockFprog = extern struct { len: u16, filter: [*]const SockFilter };
const bpf_ld_w_abs = 0x20;
const bpf_jeq_k = 0x15;
const bpf_ret_k = 0x06;
const seccomp_ret_trap = 0x00030000;
const seccomp_ret_allow = 0x7fff0000;

/// Indexed by tag: 1 = sq_region, 2 = sqe_region, 3 = cq_region.
var munmap_hits: [4]u8 = @splat(0);

fn onSigsys(_: linux.SIG, info: *const linux.siginfo_t, _: ?*anyopaque) callconv(.c) void {
    const tag: usize = @intCast(info.errno & 3);
    munmap_hits[tag] +|= 1;
}

const child_init_failed = 3;
const child_no_seccomp = 4;

fn munmapCounterChild() noreturn {
    var ring = Ring.init(8, .{}) catch linux.exit_group(child_init_failed);
    const single = ring.cq_region.ptr == ring.sq_region.ptr;
    const targets = [_]struct { addr: usize, tag: u32 }{
        .{ .addr = @intFromPtr(ring.sq_region.ptr), .tag = 1 },
        .{ .addr = @intFromPtr(ring.sqe_region.ptr), .tag = 2 },
        .{ .addr = @intFromPtr(ring.cq_region.ptr), .tag = 3 },
    };
    const n: usize = if (single) 2 else 3;
    var prog: [2 + 5 * 3 + 1]SockFilter = undefined;
    var i: usize = 0;
    prog[i] = .{ .code = bpf_ld_w_abs, .jt = 0, .jf = 0, .k = @offsetOf(linux.SECCOMP.data, "nr") };
    i += 1;
    prog[i] = .{ .code = bpf_jeq_k, .jt = 0, .jf = @intCast(5 * n), .k = @intFromEnum(linux.SYS.munmap) };
    i += 1;
    const arg0 = @offsetOf(linux.SECCOMP.data, "arg0");
    for (targets[0..n]) |t| {
        prog[i + 0] = .{ .code = bpf_ld_w_abs, .jt = 0, .jf = 0, .k = arg0 }; // low half (little-endian)
        prog[i + 1] = .{ .code = bpf_jeq_k, .jt = 0, .jf = 3, .k = @truncate(t.addr) };
        prog[i + 2] = .{ .code = bpf_ld_w_abs, .jt = 0, .jf = 0, .k = arg0 + 4 };
        prog[i + 3] = .{ .code = bpf_jeq_k, .jt = 0, .jf = 1, .k = @truncate(@as(u64, t.addr) >> 32) };
        prog[i + 4] = .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = seccomp_ret_trap | t.tag };
        i += 5;
    }
    prog[i] = .{ .code = bpf_ret_k, .jt = 0, .jf = 0, .k = seccomp_ret_allow };
    i += 1;
    const fprog: SockFprog = .{ .len = @intCast(i), .filter = &prog };

    var act: linux.Sigaction = .{
        .handler = .{ .sigaction = onSigsys },
        .mask = linux.sigemptyset(),
        .flags = linux.SA.SIGINFO,
    };
    if (linux.errno(linux.sigaction(.SYS, &act, null)) != .SUCCESS) linux.exit_group(child_no_seccomp);
    if (linux.errno(linux.prctl(@intFromEnum(linux.PR.SET_NO_NEW_PRIVS), 1, 0, 0, 0)) != .SUCCESS) linux.exit_group(child_no_seccomp);
    if (linux.errno(linux.seccomp(linux.SECCOMP.SET_MODE_FILTER, 0, &fprog)) != .SUCCESS) linux.exit_group(child_no_seccomp);

    ring.deinit();
    const code: u32 = 0x80 | @as(u32, @min(munmap_hits[1], 3)) | @as(u32, @min(munmap_hits[2], 3)) << 2 |
        @as(u32, @min(munmap_hits[3], 3)) << 4 | @as(u32, @intFromBool(single)) << 6;
    linux.exit_group(@intCast(code));
}

fn timesWord(n: u32) []const u8 {
    return switch (n) {
        0 => "never",
        1 => "once",
        2 => "twice",
        else => "3+ times",
    };
}

test "deinit unmaps every region exactly once" {
    const pid_rc = linux.fork();
    if (linux.errno(pid_rc) != .SUCCESS) return h.skip("fork failed: {t}", .{linux.errno(pid_rc)});
    if (pid_rc == 0) munmapCounterChild();
    const pid: linux.pid_t = @intCast(pid_rc);
    var status: u32 = 0;
    while (true) {
        const w = linux.waitpid(pid, &status, 0);
        if (linux.errno(w) == .INTR) continue;
        if (linux.errno(w) != .SUCCESS) return h.fail("waitpid failed: {t}", .{linux.errno(w)});
        break;
    }
    if (status & 0x7f != 0) return h.fail("Ring.deinit crashed with signal {d} (in a forked child that counts munmap calls)", .{status & 0x7f});
    const code = (status >> 8) & 0xff;
    if (code == child_no_seccomp) return h.skip("seccomp is not available here, so munmap calls cannot be counted", .{});
    if (code == child_init_failed) return h.fail("Ring.init(8) failed in the child process", .{});
    if (code & 0x80 == 0) return h.fail("the child running Ring.deinit exited with status {d} (did deinit panic?)", .{code});
    const sq = code & 3;
    const sqe = (code >> 2) & 3;
    const cq = (code >> 4) & 3;
    const single = code & 0x40 != 0;
    if (single) {
        try h.check(sq != 0, "deinit never unmapped sq_region (the address shared by the SQ and CQ rings), so that mapping leaks\n" ++
            "hint: sys.munmap(self.sq_region) in deinit", .{});
        try h.check(sq == 1, "deinit unmapped the SQ/CQ ring mapping {s}\n" ++
            "hint: with IORING_FEAT_SINGLE_MMAP, cq_region IS sq_region (same pointer). Unmap the CQ region only if cq_region.ptr != sq_region.ptr. " ++
            "A second munmap of that address silently unmaps whatever got mapped there in between (in a real program, another thread's memory)", .{timesWord(sq)});
    } else {
        try h.check(sq == 1, "deinit unmapped sq_region {s} (expected once)", .{timesWord(sq)});
        try h.check(cq == 1, "deinit unmapped cq_region {s} (expected once): without SINGLE_MMAP it is a separate mapping", .{timesWord(cq)});
    }
    try h.check(sqe == 1, "deinit unmapped sqe_region {s} (expected once)\n" ++
        "hint: the SQE array is its own mapping (IORING_OFF_SQES); deinit must sys.munmap(self.sqe_region)", .{timesWord(sqe)});
}
