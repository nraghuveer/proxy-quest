// p5_error_runtime_arg.zig: SUPPOSED to fail: a runtime value passed to a comptime parameter.
// Run: zig test p5_error_runtime_arg.zig
const p5 = @import("p5_comptime_test.zig");

test "runtime capacity" {
    var n: u32 = 8;
    _ = &n;
    const r: p5.Ring(u8, n) = .{};
    _ = r;
}
