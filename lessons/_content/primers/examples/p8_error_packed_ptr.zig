// p8_error_packed_ptr.zig: SUPPOSED to fail: a packed field's address is a bit-pointer.
// Run: zig test p8_error_packed_ptr.zig
const Tag = packed struct(u64) { kind: u8, session: u32, generation: u24 };

fn bump(p: *u32) void {
    p.* += 1;
}

test "address of a packed field" {
    var tag: Tag = .{ .kind = 1, .session = 2, .generation = 3 };
    bump(&tag.session);
}
