// p6_juicy_main.zig: the two allocators juicy main gives you.
// Run: zig run p6_juicy_main.zig -- alpha beta gamma
const std = @import("std");

pub fn main(init: std.process.Init) !void {
    // init.arena: lives as long as the process. Never free; perfect for argv,
    // config, anything you parse once at startup.
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    // init.gpa: a general-purpose allocator. In Debug builds it is a
    // DebugAllocator, so leaks are reported when main returns.
    const gpa = init.gpa;
    var upper: std.ArrayList(u8) = .empty;
    defer upper.deinit(gpa);
    for (args[1..]) |a| {
        for (a) |c| try upper.append(gpa, std.ascii.toUpper(c));
        try upper.append(gpa, ' ');
    }

    var buf: [256]u8 = undefined;
    var out: std.Io.File.Writer = .init(.stdout(), init.io, &buf);
    try out.interface.print("{d} args -> {s}\n", .{ args.len - 1, upper.items });
    try out.interface.flush();
}
