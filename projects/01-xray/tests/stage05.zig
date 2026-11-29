//! Stage 05: Real I/O, files & NVMe. Implement ops.prepRead, ops.prepWrite,
//! and fileio.allocAligned/openDirect/writeAllAt/readAt/readBlocks.
const std = @import("std");
const linux = std.os.linux;
const xray = @import("xray");
const h = @import("harness");
const ops = xray.ops;
const fileio = xray.fileio;
const Ring = xray.Ring;
const Sqe = xray.ring.Sqe;

test "prepRead / prepWrite fill the right fields" {
    var buf: [100]u8 = undefined;
    var sqe: Sqe = undefined;
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepRead(&sqe, 5, &buf, 4096, 77);
    try h.expectEq("READ opcode", linux.IORING_OP.READ, sqe.opcode, "");
    try h.expectEq("READ fd", @as(i32, 5), sqe.fd, "");
    try h.expectEq("READ addr", @as(u64, @intFromPtr(&buf)), sqe.addr, "addr = @intFromPtr(buf.ptr)");
    try h.expectEq("READ len", @as(u32, 100), sqe.len, "");
    try h.expectEq("READ off", @as(u64, 4096), sqe.off, "off = file offset");
    try h.expectEq("READ user_data", @as(u64, 77), sqe.user_data, "");
    try h.expectEq("READ flags", @as(u8, 0), sqe.flags, "zero the SQE first");
    try h.expectEq("READ rw_flags", @as(u32, 0), sqe.rw_flags, "zero the SQE first");
    @memset(std.mem.asBytes(&sqe), 0xAA);
    ops.prepWrite(&sqe, 6, buf[10..20], 3, 78);
    try h.expectEq("WRITE opcode", linux.IORING_OP.WRITE, sqe.opcode, "");
    try h.expectEq("WRITE fd", @as(i32, 6), sqe.fd, "");
    try h.expectEq("WRITE addr", @as(u64, @intFromPtr(&buf[10])), sqe.addr, "");
    try h.expectEq("WRITE len", @as(u32, 10), sqe.len, "");
    try h.expectEq("WRITE off", @as(u64, 3), sqe.off, "");
    try h.expectEq("WRITE splice_fd_in", @as(i32, 0), sqe.splice_fd_in, "zero the SQE first");
}

test "writeAllAt + readAt round-trip 1 MiB" {
    const gpa = std.testing.allocator;
    var wd: h.Watchdog = undefined;
    wd.start(10, "file round-trip hung");
    defer wd.stop();
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "rw.bin");
    defer h.unlink(path);
    const fd = try h.must("open temp file", h.openWrite(path));
    defer h.close(fd);

    const data = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(data);
    h.fillPattern(data, 7);
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    try h.must("writeAllAt(1 MiB)", fileio.writeAllAt(&ring, fd, data, 0));

    const check_buf = try gpa.alloc(u8, (1 << 20) + 10);
    defer gpa.free(check_buf);
    const n = try h.must("read back with pread", h.readFile(path, check_buf));
    try h.expectEq("file size", @as(usize, 1 << 20), n, "");
    try h.check(std.mem.eql(u8, check_buf[0..n], data), "file contents differ from what was written: check addr/len/off when resuming a short write", .{});

    const back = try gpa.alloc(u8, 1 << 20);
    defer gpa.free(back);
    const got = try h.must("readAt(1 MiB)", fileio.readAt(&ring, fd, back, 0));
    try h.expectEq("readAt bytes", @as(usize, 1 << 20), got, "");
    try h.check(std.mem.eql(u8, back, data), "readAt returned different bytes than the file holds", .{});
}

test "writeAllAt honours the offset" {
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "off.bin");
    defer h.unlink(path);
    const fd = try h.must("open temp file", h.openWrite(path));
    defer h.close(fd);
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    try h.must("writeAllAt(\"hello\", 0)", fileio.writeAllAt(&ring, fd, "hello", 0));
    try h.must("writeAllAt(\"world\", 4096)", fileio.writeAllAt(&ring, fd, "world", 4096));
    var buf: [8192]u8 = undefined;
    const n = try h.must("pread", h.readFile(path, &buf));
    try h.expectEq("file size", @as(usize, 4101), n, "the second write goes at offset 4096: put it in sqe.off");
    try h.expectStr("bytes 0..5", "hello", buf[0..5], "");
    try h.expectStr("bytes 4096..4101", "world", buf[4096..4101], "");
    for (buf[5..4096]) |b| if (b != 0) return h.fail("the hole between the writes should read as zeros", .{});
}

test "readAt stops at EOF and reads from an offset" {
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "eof.bin");
    defer h.unlink(path);
    var data: [10000]u8 = undefined;
    h.fillPattern(&data, 1);
    try h.must("write temp file", h.writeFile(path, &data));
    const fd = try h.must("open", h.openRead(path));
    defer h.close(fd);
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    var buf: [16384]u8 = undefined;
    const n = try h.must("readAt(16 KiB buffer, 10000-byte file)", fileio.readAt(&ring, fd, &buf, 0));
    try h.expectEq("bytes read", @as(usize, 10000), n, "a READ returning 0 means EOF: stop and return what you have");
    const m = try h.must("readAt at offset 9000", fileio.readAt(&ring, fd, &buf, 9000));
    try h.expectEq("bytes read from offset 9000", @as(usize, 1000), m, "");
    try h.check(std.mem.eql(u8, buf[0..1000], data[9000..]), "bytes read from offset 9000 are wrong", .{});
    const z = try h.must("readAt past EOF", fileio.readAt(&ring, fd, &buf, 20000));
    try h.expectEq("bytes read past EOF", @as(usize, 0), z, "");
}

test "a READ on a bad fd reports EBADF through the CQE" {
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    var buf: [16]u8 = undefined;
    if (fileio.readAt(&ring, 9999, &buf, 0)) |n| {
        return h.fail("readAt on fd 9999 returned {d}, expected error.BadFileDescriptor", .{n});
    } else |err| {
        try h.check(err == error.BadFileDescriptor, "expected error.BadFileDescriptor (cqe.res = -EBADF), got error.{s}", .{@errorName(err)});
    }
    try h.check(ring.peekCqe() == null, "the failed CQE must still be consumed (cqeSeen) before returning the error", .{});
}

fn makeBlockFile(path: [*:0]const u8, data: []u8) !void {
    h.fillPattern(data, 42);
    for (0..data.len / 4096) |i| std.mem.writeInt(u32, data[i * 4096 ..][0..4], @intCast(i), .little);
    try h.must("write block file", h.writeFile(path, data));
}

test "readBlocks at queue depth 1 and 8" {
    const gpa = std.testing.allocator;
    var wd: h.Watchdog = undefined;
    wd.start(10, "readBlocks hung: are you reaping as many CQEs as you submitted?");
    defer wd.stop();
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "blocks.bin");
    defer h.unlink(path);
    const nblocks = 64;
    const data = try gpa.alloc(u8, nblocks * 4096);
    defer gpa.free(data);
    try makeBlockFile(path, data);
    const fd = try h.must("open", h.openRead(path));
    defer h.close(fd);
    var ring = try h.must("Ring.init(16)", Ring.init(16, .{}));
    defer ring.deinit();

    const buf = try gpa.alloc(u8, data.len);
    defer gpa.free(buf);
    var lat: [nblocks]u64 = undefined;
    for ([_]u32{ 1, 8 }) |qd| {
        @memset(buf, 0);
        @memset(&lat, 0);
        const r = try h.must("readBlocks", fileio.readBlocks(&ring, fd, buf, 4096, qd, &lat));
        try h.expectEq("bytes", data.len, r.bytes, "");
        try h.check(std.mem.eql(u8, buf, data), "qd={d}: data mismatch; block i must land at buf[i*4096..] (use user_data = block index)", .{qd});
        try h.expectEq("max_inflight", qd, r.max_inflight, "keep queue_depth READs in flight: refill as completions arrive");
        for (lat, 0..) |l, i| {
            try h.check(l > 0 and l < 5 * std.time.ns_per_s, "qd={d}: latencies_ns[{d}] = {d}; expected the submit-to-reap time in ns", .{ qd, i, l });
        }
        if (qd == 1) {
            try h.check(r.enter_calls >= nblocks, "qd=1 should need at least one enter per block, got {d}", .{r.enter_calls});
        } else {
            try h.check(r.enter_calls < nblocks, "qd=8 made {d} io_uring_enter calls for {d} blocks: submit each batch with ONE enter", .{ r.enter_calls, nblocks });
        }
    }
}

test "readBlocks: queue depth is clamped to the ring size" {
    const gpa = std.testing.allocator;
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "clamp.bin");
    defer h.unlink(path);
    const data = try gpa.alloc(u8, 32 * 4096);
    defer gpa.free(data);
    try makeBlockFile(path, data);
    const fd = try h.must("open", h.openRead(path));
    defer h.close(fd);
    var ring = try h.must("Ring.init(4)", Ring.init(4, .{}));
    defer ring.deinit();
    const buf = try gpa.alloc(u8, data.len);
    defer gpa.free(buf);
    var lat: [32]u64 = undefined;
    @memset(&lat, 0);
    const r = try h.must("readBlocks(qd = 64 on a 4-entry ring)", fileio.readBlocks(&ring, fd, buf, 4096, 64, &lat));
    try h.expectEq("max_inflight", @as(u32, 4), r.max_inflight, "clamp queue_depth to ring.sq.entries");
    try h.check(std.mem.eql(u8, buf, data), "data mismatch", .{});
}

test "readBlocks reports a short read" {
    const gpa = std.testing.allocator;
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "short.bin");
    defer h.unlink(path);
    var data: [3 * 4096 + 100]u8 = undefined;
    h.fillPattern(&data, 3);
    try h.must("write", h.writeFile(path, &data));
    const fd = try h.must("open", h.openRead(path));
    defer h.close(fd);
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    const buf = try gpa.alloc(u8, 4 * 4096);
    defer gpa.free(buf);
    var lat: [4]u64 = undefined;
    @memset(&lat, 0);
    if (fileio.readBlocks(&ring, fd, buf, 4096, 4, &lat)) |_| {
        return h.fail("the 4th block only has 100 bytes; readBlocks should return error.ShortRead", .{});
    } else |err| {
        try h.check(err == error.ShortRead, "expected error.ShortRead, got error.{s}", .{@errorName(err)});
    }
}

test "allocAligned returns 4096-aligned memory" {
    const gpa = std.testing.allocator;
    for ([_]usize{ 4096, 8192, 65536 }) |len| {
        const b = try h.must("allocAligned", fileio.allocAligned(gpa, len));
        defer gpa.free(b);
        try h.check(@intFromPtr(b.ptr) % 4096 == 0, "allocAligned({d}) gave address 0x{x}, not 4096-aligned", .{ len, @intFromPtr(b.ptr) });
        try h.expectEq("len", len, b.len, "");
    }
}

fn openDirectOrSkip(path: [*:0]const u8) !linux.fd_t {
    return fileio.openDirect(path) catch |err| switch (err) {
        error.DirectIoUnsupported => return h.skip("/tmp does not support O_DIRECT here (tmpfs/overlay?). Try on ext4/xfs on a real disk: ./quest uses /tmp inside the container.", .{}),
        else => return h.fail("openDirect failed: error.{s}", .{@errorName(err)}),
    };
}

test "O_DIRECT: an aligned read bypasses the page cache" {
    const gpa = std.testing.allocator;
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "direct.bin");
    defer h.unlink(path);
    const data = try gpa.alloc(u8, 16 * 4096);
    defer gpa.free(data);
    try makeBlockFile(path, data);
    const fd = try openDirectOrSkip(path);
    defer h.close(fd);
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    const buf = try h.must("allocAligned", fileio.allocAligned(gpa, data.len));
    defer gpa.free(buf);
    var lat: [16]u64 = undefined;
    @memset(&lat, 0);
    const r = fileio.readBlocks(&ring, fd, buf, 4096, 4, &lat) catch |err| {
        if (err == error.InvalidArgument) return h.skip("this filesystem accepts O_DIRECT opens but rejects the reads (EINVAL)", .{});
        return h.fail("readBlocks on an O_DIRECT fd failed: error.{s}", .{@errorName(err)});
    };
    try h.expectEq("bytes", data.len, r.bytes, "");
    try h.check(std.mem.eql(u8, buf, data), "O_DIRECT read returned different bytes", .{});
}

test "O_DIRECT: a misaligned buffer gets EINVAL" {
    const gpa = std.testing.allocator;
    var pbuf: [128]u8 = undefined;
    const path = h.tmpPath(&pbuf, "direct2.bin");
    defer h.unlink(path);
    const data = try gpa.alloc(u8, 4 * 4096);
    defer gpa.free(data);
    try makeBlockFile(path, data);
    const fd = try openDirectOrSkip(path);
    defer h.close(fd);
    var ring = try h.must("Ring.init", Ring.init(8, .{}));
    defer ring.deinit();
    const buf = try h.must("allocAligned", fileio.allocAligned(gpa, 2 * 4096));
    defer gpa.free(buf);
    // 1 byte past an aligned address: O_DIRECT must refuse it.
    if (fileio.readAt(&ring, fd, buf[1 .. 1 + 4096], 0)) |n| {
        return h.skip("misaligned O_DIRECT read succeeded ({d} bytes): this filesystem silently falls back to buffered I/O", .{n});
    } else |err| {
        try h.check(err == error.InvalidArgument, "expected error.InvalidArgument (-EINVAL) for a misaligned O_DIRECT buffer, got error.{s}", .{@errorName(err)});
    }
}
