// p4_litmus.zig: the "store buffering" litmus test, run for real.
// Run: zig run -OReleaseFast p4_litmus.zig
//
//   thread A: x = 1; r1 = y        thread B: y = 1; r2 = x
//
// Can both r1 and r2 be 0? With .seq_cst: never. With anything weaker: yes,
// on x86 AND on arm64, because each core's store can sit in its store buffer
// while the following load goes ahead.
const std = @import("std");
const Order = std.builtin.AtomicOrder;

const iterations = 200_000;

fn Litmus(comptime store_order: Order, comptime load_order: Order) type {
    return struct {
        var x: u32 align(128) = 0;
        var y: u32 align(128) = 0;
        var r1: u32 = 0;
        var r2: u32 = 0;
        var go: std.atomic.Value(u32) align(128) = .init(0);
        var done: std.atomic.Value(u32) align(128) = .init(0);

        fn threadA() void {
            for (1..iterations + 1) |i| {
                while (go.load(.acquire) != i) std.atomic.spinLoopHint();
                @atomicStore(u32, &x, 1, store_order);
                r1 = @atomicLoad(u32, &y, load_order);
                _ = done.fetchAdd(1, .release);
            }
        }

        fn threadB() void {
            for (1..iterations + 1) |i| {
                while (go.load(.acquire) != i) std.atomic.spinLoopHint();
                @atomicStore(u32, &y, 1, store_order);
                r2 = @atomicLoad(u32, &x, load_order);
                _ = done.fetchAdd(1, .release);
            }
        }

        fn run() !u32 {
            const a = try std.Thread.spawn(.{}, threadA, .{});
            const b = try std.Thread.spawn(.{}, threadB, .{});
            var both_zero: u32 = 0;
            for (1..iterations + 1) |i| {
                x = 0;
                y = 0;
                go.store(@intCast(i), .release); // start round i
                while (done.load(.acquire) != 2 * i) std.atomic.spinLoopHint();
                if (r1 == 0 and r2 == 0) both_zero += 1;
            }
            a.join();
            b.join();
            return both_zero;
        }
    };
}

pub fn main() !void {
    const weak = try Litmus(.release, .acquire).run();
    const strong = try Litmus(.seq_cst, .seq_cst).run();
    std.debug.print("release/acquire: r1 == r2 == 0 in {d} of {d} runs\n", .{ weak, iterations });
    std.debug.print("seq_cst:         r1 == r2 == 0 in {d} of {d} runs\n", .{ strong, iterations });
}
