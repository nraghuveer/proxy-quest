//! Stage 01: Hello, ring fd. Implement sys.errnoOf, sys.unwrap, sys.setup,
//! sys.enter and ring.writeParams.
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const sys = xray.sys;

fn neg(e: linux.E) usize {
    const v: isize = -@as(isize, @intFromEnum(e));
    return @bitCast(v);
}

fn negN(n: isize) usize {
    return @bitCast(-n);
}

test "errnoOf: success values decode to 0" {
    try h.expectEq("errnoOf(0)", @as(u16, 0), sys.errnoOf(0), "");
    try h.expectEq("errnoOf(3)", @as(u16, 0), sys.errnoOf(3), "a small positive value is a result (e.g. an fd), not an error");
    try h.expectEq("errnoOf(4096)", @as(u16, 0), sys.errnoOf(4096), "");
    try h.expectEq("errnoOf(-4096 as usize)", @as(u16, 0), sys.errnoOf(negN(4096)), "only -4095..-1 are errors; -4096 and below are valid results (think: a high mmap address)");
    try h.expectEq("errnoOf(0x8000_0000_0000_0000)", @as(u16, 0), sys.errnoOf(0x8000_0000_0000_0000), "only the top 4095 values of usize encode errors");
}

test "errnoOf: -errno values decode to the errno" {
    try h.expectEq("errnoOf(-1)", @as(u16, 1), sys.errnoOf(negN(1)), "reinterpret the usize as isize with @bitCast, then negate");
    try h.expectEq("errnoOf(-EINVAL)", @as(u16, 22), sys.errnoOf(neg(.INVAL)), "");
    try h.expectEq("errnoOf(-4095)", @as(u16, 4095), sys.errnoOf(negN(4095)), "");
}

test "unwrap passes results through and maps errnos to errors" {
    try h.expectEq("unwrap(42)", @as(sys.Error!usize, 42), sys.unwrap(42), "");
    const cases = [_]struct { e: linux.E, want: sys.Error }{
        .{ .e = .INVAL, .want = error.InvalidArgument },
        .{ .e = .NOMEM, .want = error.OutOfMemory },
        .{ .e = .PERM, .want = error.PermissionDenied },
        .{ .e = .ACCES, .want = error.PermissionDenied },
        .{ .e = .MFILE, .want = error.ProcessFdQuotaExceeded },
        .{ .e = .NFILE, .want = error.SystemFdQuotaExceeded },
        .{ .e = .NOSYS, .want = error.NotSupported },
        .{ .e = .OPNOTSUPP, .want = error.NotSupported },
        .{ .e = .BUSY, .want = error.DeviceBusy },
        .{ .e = .AGAIN, .want = error.WouldBlock },
        .{ .e = .INTR, .want = error.Interrupted },
        .{ .e = .BADF, .want = error.BadFileDescriptor },
        .{ .e = .FAULT, .want = error.BadAddress },
        .{ .e = .NOENT, .want = error.Unexpected },
        .{ .e = .PIPE, .want = error.Unexpected },
    };
    for (cases) |c| {
        if (sys.unwrap(neg(c.e))) |v| {
            return h.fail("unwrap(-E{t}) returned {d}, expected error.{s}", .{ c.e, v, @errorName(c.want) });
        } else |err| {
            try h.check(err == c.want, "unwrap(-E{t}): expected error.{s}, got error.{s}", .{ c.e, @errorName(c.want), @errorName(err) });
        }
    }
}

test "setup(8) returns a ring fd and fills in params" {
    var p = std.mem.zeroes(linux.io_uring_params);
    const fd = try h.must("sys.setup(8, &params)", sys.setup(8, &p));
    defer sys.close(fd);
    try h.check(fd >= 0 and h.fdIsOpen(fd), "setup returned {d}, which is not an open fd", .{fd});
    try h.expectEq("params.sq_entries", @as(u32, 8), p.sq_entries, "the kernel writes sq_entries back into the params you passed");
    try h.expectEq("params.cq_entries", @as(u32, 16), p.cq_entries, "by default the CQ is twice the SQ");
    try h.check(p.features != 0, "params.features is 0: did you pass a pointer to *your* params struct?", .{});
    try h.check(p.sq_off.array != 0 and p.cq_off.cqes != 0, "sq_off/cq_off are empty: the kernel fills them in setup", .{});
}

test "setup rounds entries up to a power of two" {
    const cases = [_][2]u32{ .{ 5, 8 }, .{ 1, 1 }, .{ 100, 128 }, .{ 4096, 4096 } };
    for (cases) |c| {
        var p = std.mem.zeroes(linux.io_uring_params);
        const fd = try h.must("sys.setup", sys.setup(c[0], &p));
        defer sys.close(fd);
        try h.check(p.sq_entries == c[1] and p.cq_entries == 2 * c[1], "setup({d}): expected sq_entries={d} cq_entries={d}, got {d}/{d}", .{ c[0], c[1], 2 * c[1], p.sq_entries, p.cq_entries });
    }
}

test "setup(0) fails with error.InvalidArgument" {
    var p = std.mem.zeroes(linux.io_uring_params);
    if (sys.setup(0, &p)) |fd| {
        sys.close(fd);
        return h.fail("setup(0) succeeded with fd {d}; the kernel should reject 0 entries with EINVAL", .{fd});
    } else |err| {
        try h.check(err == error.InvalidArgument, "setup(0): expected error.InvalidArgument (EINVAL), got error.{s}", .{@errorName(err)});
    }
}

test "IORING_SETUP_CQSIZE picks the CQ size" {
    var p = std.mem.zeroes(linux.io_uring_params);
    p.flags = linux.IORING_SETUP_CQSIZE;
    p.cq_entries = 64;
    const fd = try h.must("sys.setup(4, CQSIZE=64)", sys.setup(4, &p));
    defer sys.close(fd);
    try h.expectEq("sq_entries", @as(u32, 4), p.sq_entries, "");
    try h.expectEq("cq_entries", @as(u32, 64), p.cq_entries, "keep the caller's flags and cq_entries; do not zero params inside setup");
}

test "the kernel has the features later stages rely on" {
    var p = std.mem.zeroes(linux.io_uring_params);
    const fd = try h.must("sys.setup", sys.setup(8, &p));
    defer sys.close(fd);
    const need = [_]struct { bit: u32, name: []const u8 }{
        .{ .bit = linux.IORING_FEAT_SINGLE_MMAP, .name = "SINGLE_MMAP (5.4)" },
        .{ .bit = linux.IORING_FEAT_NODROP, .name = "NODROP (5.5)" },
        .{ .bit = linux.IORING_FEAT_FAST_POLL, .name = "FAST_POLL (5.7)" },
        .{ .bit = linux.IORING_FEAT_EXT_ARG, .name = "EXT_ARG (5.11)" },
    };
    for (need) |n| {
        try h.check(p.features & n.bit != 0, "kernel is missing IORING_FEAT_{s}; features=0x{x}. This course needs Linux >= 5.19 (6.x recommended)", .{ n.name, p.features });
    }
}

test "writeParams prints the exact summary" {
    var p = std.mem.zeroes(linux.io_uring_params);
    p.sq_entries = 8;
    p.cq_entries = 16;
    p.features = linux.IORING_FEAT_SINGLE_MMAP | linux.IORING_FEAT_NODROP | linux.IORING_FEAT_EXT_ARG;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.must("writeParams", xray.ring.writeParams(&w, &p));
    try h.expectStr("writeParams output", "io_uring: sq_entries=8 cq_entries=16 flags=0x0\nfeatures: SINGLE_MMAP NODROP EXT_ARG\n", w.buffered(), "walk ring.feature_names in order and print \" NAME\" for each set bit");
}

test "writeParams: flags in hex, no features, unknown bits" {
    var buf: [512]u8 = undefined;
    {
        var p = std.mem.zeroes(linux.io_uring_params);
        p.sq_entries = 4;
        p.cq_entries = 64;
        p.flags = linux.IORING_SETUP_CQSIZE | linux.IORING_SETUP_SUBMIT_ALL;
        var w: std.Io.Writer = .fixed(&buf);
        try h.must("writeParams", xray.ring.writeParams(&w, &p));
        try h.expectStr("no features", "io_uring: sq_entries=4 cq_entries=64 flags=0x88\nfeatures: (none)\n", w.buffered(), "flags is lowercase hex ({x}); with no feature bits print \"features: (none)\"");
    }
    {
        var p = std.mem.zeroes(linux.io_uring_params);
        p.sq_entries = 1;
        p.cq_entries = 2;
        p.features = linux.IORING_FEAT_SINGLE_MMAP | (1 << 31);
        var w: std.Io.Writer = .fixed(&buf);
        try h.must("writeParams", xray.ring.writeParams(&w, &p));
        try h.expectStr("unknown bits", "io_uring: sq_entries=1 cq_entries=2 flags=0x0\nfeatures: SINGLE_MMAP +0x80000000\n", w.buffered(), "bits not in feature_names are printed once, as \" +0x<hex>\"");
    }
}

test "writeParams on a real ring" {
    var p = std.mem.zeroes(linux.io_uring_params);
    const fd = try h.must("sys.setup", sys.setup(8, &p));
    defer sys.close(fd);
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try h.must("writeParams", xray.ring.writeParams(&w, &p));
    try h.expectContains("writeParams", w.buffered(), "io_uring: sq_entries=8 cq_entries=16 ", "");
    try h.expectContains("writeParams", w.buffered(), " SINGLE_MMAP NODROP", "");
}

test "enter with nothing to do returns 0" {
    var p = std.mem.zeroes(linux.io_uring_params);
    const fd = try h.must("sys.setup", sys.setup(8, &p));
    defer sys.close(fd);
    const n = try h.must("sys.enter(fd, 0, 0, 0)", sys.enter(fd, 0, 0, 0));
    try h.expectEq("enter(fd, 0, 0, 0)", @as(u32, 0), n, "");
    if (sys.enter(-1, 0, 0, 0)) |v| {
        return h.fail("enter on fd -1 returned {d}, expected error.BadFileDescriptor", .{v});
    } else |err| {
        try h.check(err == error.BadFileDescriptor, "enter(-1, ...): expected error.BadFileDescriptor, got error.{s}", .{@errorName(err)});
    }
}
