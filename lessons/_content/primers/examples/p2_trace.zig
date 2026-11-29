// p2_trace.zig: an error return trace, live.
// Run: zig run p2_trace.zig   (exits with status 1 on purpose)
const std = @import("std");

const SetupError = error{InvalidArgument};

fn setup(entries: u32) SetupError!u32 {
    if (entries == 0) return error.InvalidArgument; // the error is born here
    return entries;
}

fn initRing(entries: u32) !u32 {
    const n = try setup(entries); // ...passes through here
    return n * 2;
}

pub fn main(init: std.process.Init) !void {
    _ = init;
    const cq = try initRing(0); // ...and here, then main returns it
    std.debug.print("cq_entries={d}\n", .{cq});
}
