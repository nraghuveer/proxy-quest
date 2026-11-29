// p5_compile_errors.zig: this file is SUPPOSED to fail to compile.
// Run: zig test p5_compile_errors.zig   and read the error messages.
const p5 = @import("p5_comptime_test.zig");

test "bad ring capacity" {
    _ = p5.Ring(u8, 6){};
}

test "unsorted histogram bounds" {
    _ = p5.Histogram(&.{ 10, 100, 50 }){};
}

test "an opcode prep() does not know" {
    _ = p5.Args(.ACCEPT);
}
