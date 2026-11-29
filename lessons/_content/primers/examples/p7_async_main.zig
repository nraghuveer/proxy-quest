// p7_async_main.zig: fetch + sleep + write, all in flight at once.
// Run: zig run p7_async_main.zig
const std = @import("std");
const Io = std.Io;

/// A one-shot "upstream": accept a single connection, send a canned reply.
fn upstream(io: Io, server: *Io.net.Server) !void {
    const conn = try server.accept(io);
    defer conn.close(io);
    var buf: [128]u8 = undefined;
    var w = conn.writer(io, &buf);
    try io.sleep(.fromMilliseconds(150), .awake); // pretend to be slow
    try w.interface.writeAll("HTTP/1.0 200 OK\r\n\r\nhello from upstream");
    try w.interface.flush();
}

/// "Fetch": connect, read until EOF, return the body (caller frees).
fn fetch(io: Io, gpa: std.mem.Allocator, addr: Io.net.IpAddress) ![]u8 {
    const stream = try addr.connect(io, .{ .mode = .stream });
    defer stream.close(io);
    var buf: [256]u8 = undefined;
    var r = stream.reader(io, &buf);
    return r.interface.allocRemaining(gpa, .limited(4096));
}

/// "Sleep": the cheapest possible I/O-bound task.
fn nap(io: Io, ms: i64) !i64 {
    try io.sleep(.fromMilliseconds(ms), .awake);
    return ms;
}

/// "Write": put a file on disk, report how many bytes landed.
fn save(io: Io, path: []const u8, data: []const u8) !usize {
    try Io.Dir.cwd().writeFile(io, .{ .sub_path = path, .data = data });
    return data.len;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io; // juicy main hands us the default Io (Io.Threaded)
    const gpa = init.gpa;

    // Bind to an ephemeral loopback port; the kernel picks the number.
    const any: Io.net.IpAddress = .{ .ip4 = .loopback(0) };
    var server = try any.listen(io, .{});
    defer server.deinit(io);
    const addr = server.socket.address; // now holds the real port

    const t0 = Io.Timestamp.now(io, .awake);

    // The server MUST run at the same time as the client, or the client's
    // connect/read would wait forever. That is a concurrency requirement,
    // so we ask for it explicitly with `concurrent`.
    var up = try io.concurrent(upstream, .{ io, &server });
    defer up.cancel(io) catch {};

    // These three only *benefit* from overlapping, so `async` is enough.
    var body = io.async(fetch, .{ io, gpa, addr });
    defer if (body.cancel(io)) |b| gpa.free(b) else |_| {};
    var sleeper = io.async(nap, .{ io, 200 });
    defer _ = sleeper.cancel(io) catch {};
    var writer = io.async(save, .{ io, "p7-demo.txt", "written while we waited\n" });
    defer _ = writer.cancel(io) catch {};

    const got = try body.await(io);
    const slept = try sleeper.await(io);
    const wrote = try writer.await(io);
    try up.await(io);

    const elapsed = t0.untilNow(io, .awake).toMilliseconds();
    std.debug.print("fetched: {s}\n", .{got[std.mem.indexOf(u8, got, "\r\n\r\n").? + 4 ..]});
    std.debug.print("slept:   {d}ms\n", .{slept});
    std.debug.print("wrote:   {d} bytes\n", .{wrote});
    std.debug.print("total:   {d}ms (sequential would be >= 350ms)\n", .{elapsed});

    try Io.Dir.cwd().deleteFile(io, "p7-demo.txt");
}
