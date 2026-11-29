// p5_error_plain_for.zig: SUPPOSED to fail: a plain `for` over comptime-only field info.
// Run: zig test p5_error_plain_for.zig
const std = @import("std");

test "plain for over fields" {
    const S = struct { a: u8 = 1, b: u16 = 2 };
    const s: S = .{};
    var total: u32 = 0;
    for (std.meta.fields(S)) |f| total += @field(s, f.name); // plain `for`
    _ = &total;
}
