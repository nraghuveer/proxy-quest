// p4_litmus_mp.zig: the "message passing" litmus test.
// Run: zig run -OReleaseFast p4_litmus_mp.zig
//
//   thread A: data = 1; flag = 1          thread B: r1 = flag; r2 = data
//
// Is (r1 == 1, r2 == 0) possible, i.e. B sees the flag but not the data?
// x86 (TSO): never, even with .monotonic, because the hardware keeps store->store and
// load->load order. arm64: yes with .monotonic. Release/acquire forbids it everywhere.
const std = @import("std");
const Order = std.builtin.AtomicOrder;

const iterations = 500_000;

fn Litmus(comptime store_order: Order, comptime load_order: Order) type {
    return struct {
        var data: u32 align(128) = 0;
        var flag: u32 align(128) = 0;
        var r1: u32 = 0;
        var r2: u32 = 0;
        var go: std.atomic.Value(u32) align(128) = .init(0);
        var done: std.atomic.Value(u32) align(128) = .init(0);

        fn threadA() void {
            for (1..iterations + 1) |i| {
                while (go.load(.acquire) != i) std.atomic.spinLoopHint();
                @atomicStore(u32, &data, 1, .monotonic);
                @atomicStore(u32, &flag, 1, store_order);
                _ = done.fetchAdd(1, .release);
            }
        }

        fn threadB() void {
            for (1..iterations + 1) |i| {
                while (go.load(.acquire) != i) std.atomic.spinLoopHint();
                r1 = @atomicLoad(u32, &flag, load_order);
                r2 = @atomicLoad(u32, &data, .monotonic);
                _ = done.fetchAdd(1, .release);
            }
        }

        fn run() !u32 {
            const a = try std.Thread.spawn(.{}, threadA, .{});
            const b = try std.Thread.spawn(.{}, threadB, .{});
            var torn: u32 = 0;
            for (1..iterations + 1) |i| {
                data = 0;
                flag = 0;
                go.store(@intCast(i), .release);
                while (done.load(.acquire) != 2 * i) std.atomic.spinLoopHint();
                if (r1 == 1 and r2 == 0) torn += 1;
            }
            a.join();
            b.join();
            return torn;
        }
    };
}

pub fn main() !void {
    const relaxed = try Litmus(.monotonic, .monotonic).run();
    const ra = try Litmus(.release, .acquire).run();
    std.debug.print("monotonic:       saw flag but not data in {d} of {d} runs\n", .{ relaxed, iterations });
    std.debug.print("release/acquire: saw flag but not data in {d} of {d} runs\n", .{ ra, iterations });
}
