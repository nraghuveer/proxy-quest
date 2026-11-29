// p8_exercises_test.zig: answers to the "Try it" exercises of the bits primer.
// Run: zig test p8_exercises_test.zig
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;

// Exercise 1: a packed mirror of the CQE flags, checked against the ABI.
const CqeFlags = packed struct(u32) {
    buffer: bool = false, // IORING_CQE_F_BUFFER        1 << 0
    more: bool = false, // IORING_CQE_F_MORE          1 << 1
    sock_nonempty: bool = false, // IORING_CQE_F_SOCK_NONEMPTY 1 << 2
    notif: bool = false, // IORING_CQE_F_NOTIF         1 << 3
    _pad: u12 = 0,
    buffer_id: u16 = 0, // upper 16 bits: IORING_CQE_BUFFER_SHIFT

    comptime {
        if (1 << @bitOffsetOf(CqeFlags, "more") != linux.IORING_CQE_F_MORE) @compileError("more");
        if (1 << @bitOffsetOf(CqeFlags, "notif") != linux.IORING_CQE_F_NOTIF) @compileError("notif");
        if (@bitOffsetOf(CqeFlags, "buffer_id") != linux.IORING_CQE_BUFFER_SHIFT) @compileError("bid");
    }
};

test "exercise 1: decode CQE flags" {
    const raw: u32 = (7 << linux.IORING_CQE_BUFFER_SHIFT) | linux.IORING_CQE_F_BUFFER | linux.IORING_CQE_F_MORE;
    const f: CqeFlags = @bitCast(raw);
    try testing.expect(f.buffer and f.more and !f.notif);
    try testing.expectEqual(@as(u16, 7), f.buffer_id);
}

// Exercise 2: walk a feature mask with @ctz and name each bit.
const feat_names = [_][]const u8{
    "SINGLE_MMAP", "NODROP", "SUBMIT_STABLE", "RW_CUR_POS", "CUR_PERSONALITY",
    "FAST_POLL", "POLL_32BITS", "SQPOLL_NONFIXED", "EXT_ARG",
};

fn writeFeatures(w: *std.Io.Writer, features: u32) !void {
    var m = features;
    while (m != 0) : (m &= m - 1) {
        const bit = @ctz(m);
        const name = if (bit < feat_names.len) feat_names[bit] else "?";
        try w.print("{s} ", .{name});
    }
}

test "exercise 2: name the set bits" {
    var buf: [128]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try writeFeatures(&w, linux.IORING_FEAT_SINGLE_MMAP | linux.IORING_FEAT_NODROP | linux.IORING_FEAT_EXT_ARG);
    try testing.expectEqualStrings("SINGLE_MMAP NODROP EXT_ARG ", w.buffered());
}
