// p8_bits_test.zig: every example from the packed structs & bit tricks primer.
// Run: zig test p8_bits_test.zig   (no syscalls: runs on macOS too)
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;

// ---------------------------------------------------------------------------
// 1. packed struct(uN): fields are laid out from the least significant bit.
// ---------------------------------------------------------------------------

const Kind = enum(u8) { accept = 1, recv = 2, send = 3, close = 4, _ };

/// A 64-bit io_uring user_data with a layout we choose.
///
///   63            40 39                        8 7        0
///  +----------------+---------------------------+----------+
///  |  generation:24 |        session:32         |  kind:8  |
///  +----------------+---------------------------+----------+
const Tag = packed struct(u64) {
    kind: Kind, // bits 0..7  (first field = lowest bits)
    session: u32, // bits 8..39
    generation: u24, // bits 40..63

    pub fn encode(t: Tag) u64 {
        return @bitCast(t);
    }
    pub fn decode(user_data: u64) Tag {
        return @bitCast(user_data);
    }
};

test "packed struct(u64) layout is exact" {
    try testing.expectEqual(64, @bitSizeOf(Tag));
    try testing.expectEqual(0, @bitOffsetOf(Tag, "kind"));
    try testing.expectEqual(8, @bitOffsetOf(Tag, "session"));
    try testing.expectEqual(40, @bitOffsetOf(Tag, "generation"));

    const t: Tag = .{ .kind = .send, .session = 7, .generation = 1 };
    try testing.expectEqual(@as(u64, 0x0000_0100_0000_0703), t.encode());

    // Same bits, by hand. The packed struct is just a nicer spelling of this.
    const manual: u64 = (@as(u64, 1) << 40) | (@as(u64, 7) << 8) | @intFromEnum(Kind.send);
    try testing.expectEqual(manual, t.encode());

    // Round trip, including a kind the enum has never heard of.
    const back = Tag.decode(0xABCDEF_FFFFFFFF_2A);
    try testing.expectEqual(@as(u8, 0x2A), @intFromEnum(back.kind));
    try testing.expectEqual(std.math.maxInt(u32), back.session);
    try testing.expectEqual(@as(u24, 0xABCDEF), back.generation);
}

// ---------------------------------------------------------------------------
// 2. Generation counters catch stale completions.
// ---------------------------------------------------------------------------

const Slot = struct { generation: u24 = 0, live: bool = false };

test "a stale CQE for a recycled slot is detected" {
    var slots: [4]Slot = @splat(.{});
    // Session 2 opens: generation 0. We submit a RECV tagged with it.
    slots[2] = .{ .generation = 0, .live = true };
    const old_recv: Tag = .{ .kind = .recv, .session = 2, .generation = slots[2].generation };
    // Session 2 closes and the slot is reused: bump the generation (wrapping).
    slots[2].generation +%= 1;
    // ...then the old RECV's CQE finally arrives.
    const cqe_tag = Tag.decode(old_recv.encode());
    const slot = slots[cqe_tag.session];
    try testing.expect(cqe_tag.generation != slot.generation); // stale: drop it
}

test "@bitCast cheat sheet" {
    const tag: Tag = .{ .kind = .recv, .session = 9, .generation = 0 };
    const ud: u64 = @bitCast(tag); // packed struct -> integer
    const again: Tag = @bitCast(ud); // integer -> packed struct
    const as_unsigned: u32 = @bitCast(@as(i32, -1)); // two's complement bits
    try testing.expectEqual(@as(u64, 0x0902), ud);
    try testing.expectEqual(@as(u32, 9), again.session);
    try testing.expectEqual(@as(u32, 0xFFFF_FFFF), as_unsigned);
}

// ---------------------------------------------------------------------------
// 3. Enums with explicit tag types; non-exhaustive for kernel values.
// ---------------------------------------------------------------------------

test "enum(u8) with `_`: unknown values are representable" {
    const k: Kind = @enumFromInt(200); // legal because Kind is non-exhaustive
    switch (k) {
        .accept, .recv, .send, .close => return error.TestUnexpectedResult,
        _ => {}, // the "some other number" prong
    }
    try testing.expectEqual(@as(?Kind, null), std.enums.fromInt(Kind, 300)); // does not fit in u8
    try testing.expectEqual(@as(?[:0]const u8, null), std.enums.tagName(Kind, k));
    try testing.expectEqualStrings("send", std.enums.tagName(Kind, .send).?);
}

// ---------------------------------------------------------------------------
// 4. @truncate vs @intCast vs std.math.cast.
// ---------------------------------------------------------------------------

test "narrowing integers on purpose" {
    const big: u64 = 0x1234_5678_9ABC;
    // @truncate keeps the low bits. Never fails, never checks.
    try testing.expectEqual(@as(u16, 0x9ABC), @as(u16, @truncate(big)));
    // @intCast asserts the value fits (a panic in safe builds if it doesn't).
    const small: u64 = 4096;
    try testing.expectEqual(@as(u32, 4096), @as(u32, @intCast(small)));
    // std.math.cast: "does it fit?" as an optional. Use it on untrusted input.
    try testing.expectEqual(@as(?u32, null), std.math.cast(u32, big));
    try testing.expectEqual(@as(?u32, 4096), std.math.cast(u32, small));
    // A CQE's res is an i32: negative means -errno.
    const res: i32 = -11;
    const errno: linux.E = @enumFromInt(@as(u16, @intCast(-res)));
    try testing.expectEqual(linux.E.AGAIN, errno);
}

test "std.math helpers that show up around rings" {
    try testing.expect(std.math.isPowerOfTwo(@as(u32, 256)));
    try testing.expectEqual(@as(u32, 512), try std.math.ceilPowerOfTwo(u32, 300));
    try testing.expectEqual(@as(u5, 8), std.math.log2_int(u32, 256));
    try testing.expectEqual(@as(u32, 3), try std.math.divCeil(u32, 9000, 4096));
    try testing.expectEqual(u6, std.math.Log2Int(u64)); // the type of a u64 shift amount
    try testing.expectEqual(0xFF_FFFF, std.math.maxInt(u24));
}

// ---------------------------------------------------------------------------
// 5. @popCount, @clz, @ctz.
// ---------------------------------------------------------------------------

/// floor(log2(v)) + 1 for v > 0, and 0 for v == 0: "how many bits does v need?"
fn bitLength(v: u32) u6 {
    return 32 - @as(u6, @clz(v));
}

test "@clz: a log2 bucket in one instruction" {
    try testing.expectEqual(@as(u6, 0), bitLength(0)); // @clz(0) == 32
    try testing.expectEqual(@as(u6, 1), bitLength(1));
    try testing.expectEqual(@as(u6, 2), bitLength(3));
    try testing.expectEqual(@as(u6, 10), bitLength(1000));
    try testing.expectEqual(@as(u6, 11), bitLength(1024)); // 2^10 starts a new bucket
    try testing.expectEqual(@as(u6, 32), bitLength(std.math.maxInt(u32)));
}

test "@popCount and @ctz: count and walk set bits" {
    const mask: u32 = 0b1010_0110;
    try testing.expectEqual(@as(u6, 4), @popCount(mask));
    try testing.expectEqual(@as(u6, 1), @ctz(mask)); // lowest set bit
    try testing.expectEqual(@as(u6, 32), @ctz(@as(u32, 0)));

    var seen: [4]u5 = undefined;
    var n: usize = 0;
    var m = mask;
    while (m != 0) : (m &= m - 1) { // clear lowest set bit
        seen[n] = @intCast(@ctz(m));
        n += 1;
    }
    try testing.expectEqualSlices(u5, &.{ 1, 2, 5, 7 }, seen[0..n]);
}

// ---------------------------------------------------------------------------
// 6. Flag sets: a packed struct of bools that mirrors IOSQE_* exactly.
// ---------------------------------------------------------------------------

const SqeFlags = packed struct(u8) {
    fixed_file: bool = false, // IOSQE_FIXED_FILE       1 << 0
    io_drain: bool = false, // IOSQE_IO_DRAIN         1 << 1
    io_link: bool = false, // IOSQE_IO_LINK          1 << 2
    io_hardlink: bool = false, // IOSQE_IO_HARDLINK      1 << 3
    async: bool = false, // IOSQE_ASYNC            1 << 4
    buffer_select: bool = false, // IOSQE_BUFFER_SELECT    1 << 5
    cqe_skip_success: bool = false, // IOSQE_CQE_SKIP_SUCCESS 1 << 6
    _reserved: u1 = 0,

    // The compiler checks the mirror against the kernel ABI for us.
    comptime {
        const pairs = .{
            .{ "fixed_file", linux.IOSQE_FIXED_FILE },
            .{ "io_drain", linux.IOSQE_IO_DRAIN },
            .{ "io_link", linux.IOSQE_IO_LINK },
            .{ "io_hardlink", linux.IOSQE_IO_HARDLINK },
            .{ "async", linux.IOSQE_ASYNC },
            .{ "buffer_select", linux.IOSQE_BUFFER_SELECT },
            .{ "cqe_skip_success", linux.IOSQE_CQE_SKIP_SUCCESS },
        };
        for (pairs) |p| {
            if ((1 << @bitOffsetOf(SqeFlags, p[0])) != p[1])
                @compileError("SqeFlags." ++ p[0] ++ " is at the wrong bit");
        }
    }
};

test "packed flags <-> kernel bitmask" {
    const f: SqeFlags = .{ .io_link = true, .async = true };
    const raw: u8 = @bitCast(f);
    try testing.expectEqual(@as(u8, linux.IOSQE_IO_LINK | linux.IOSQE_ASYNC), raw);

    var sqe = std.mem.zeroes(linux.io_uring_sqe);
    sqe.flags = @bitCast(SqeFlags{ .cqe_skip_success = true });
    const back: SqeFlags = @bitCast(sqe.flags);
    try testing.expect(back.cqe_skip_success and !back.io_link);
}

test "std.EnumSet: when you want set operations, not a wire format" {
    const Flag = enum { fixed_file, io_drain, io_link, io_hardlink, async };
    var a: std.EnumSet(Flag) = .initMany(&.{ .io_link, .async });
    const b: std.EnumSet(Flag) = .initOne(.io_drain);
    a.setUnion(b);
    try testing.expectEqual(@as(usize, 3), a.count());
    try testing.expect(a.contains(.io_drain));
    var it = a.iterator();
    try testing.expectEqual(Flag.io_drain, it.next().?); // declaration order
}

// ---------------------------------------------------------------------------
// 7. Tagged pointers: what std.Io.Uring does with the low bits of user_data.
// ---------------------------------------------------------------------------

const Fiber = struct { id: u64 }; // @alignOf(Fiber) == 8 => low 3 bits of its address are 0

test "steal the alignment bits of a pointer for a tag" {
    var f: Fiber = .{ .id = 99 };
    comptime std.debug.assert(@alignOf(Fiber) >= 4);
    const ptr_bits: u64 = @intFromPtr(&f);
    try testing.expectEqual(@as(u64, 0), ptr_bits & 0b111);

    const ud = ptr_bits | 0b01; // tag 1 in the low bits
    const tag: u2 = @truncate(ud);
    const back: *Fiber = @ptrFromInt(ud & ~@as(u64, 0b11));
    try testing.expectEqual(@as(u2, 1), tag);
    try testing.expectEqual(@as(u64, 99), back.id);
}
