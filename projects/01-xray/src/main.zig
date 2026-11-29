//! main.zig: the `xray` CLI (pre-supplied). Each subcommand exercises the
//! code you write in one stage, so you can poke at it by hand:
//!
//!   xray hello [words...]                          stage 00
//!   xray params [entries]                          stage 01
//!   xray nop [--count N] [--batch B]               stage 03/04
//!   xray readbench FILE [--qd N] [--bs N] [--direct]  stage 05
//!   xray echo --listen ADDR                        stage 06
//!   xray proxy --listen ADDR --upstream ADDR [--xray] [--sessions N]  stage 07/08
//!
//! ADDR is "ip:port", "localhost:port" or ":port".
const std = @import("std");
const Io = std.Io;
const lib = @import("xray");
const sys = lib.sys;
const Ring = lib.Ring;

const usage =
    \\usage: xray <command> [options]
    \\
    \\  hello [words...]                               stage 00: Zig 0.16 warm-up
    \\  params [entries]                               stage 01: io_uring_setup + params
    \\  nop [--count N] [--batch B]                    stage 03/04: NOP throughput & syscalls
    \\  readbench FILE [--qd N] [--bs N] [--direct]    stage 05: read a file through the ring
    \\  echo --listen ADDR                             stage 06: TCP echo server
    \\  proxy --listen ADDR --upstream ADDR [--xray]   stage 07/08: reverse proxy (+ live TUI)
    \\
;

pub fn main(init: std.process.Init) !void {
    const arena = init.arena.allocator();
    const args = try init.minimal.args.toSlice(arena);

    var out_buf: [16 * 1024]u8 = undefined;
    var out_file: Io.File.Writer = .init(.stdout(), init.io, &out_buf);
    const out = &out_file.interface;
    defer out.flush() catch {};

    if (args.len < 2) {
        try out.writeAll(usage);
        return;
    }
    const cmd = args[1];
    const rest = args[2..];
    if (eql(cmd, "hello")) return cmdHello(init.gpa, out, rest);
    if (eql(cmd, "params")) return cmdParams(out, rest);
    if (eql(cmd, "nop")) return cmdNop(out, rest);
    if (eql(cmd, "readbench")) return cmdReadBench(init.gpa, out, rest);
    if (eql(cmd, "echo")) return cmdEcho(init.gpa, out, rest);
    if (eql(cmd, "proxy")) return cmdProxy(init.gpa, out, rest);
    try out.writeAll(usage);
    try out.flush();
    std.process.exit(2);
}

// ---------------------------------------------------------------------------
// Subcommands
// ---------------------------------------------------------------------------

fn cmdHello(gpa: std.mem.Allocator, out: *Io.Writer, rest: []const []const u8) !void {
    try lib.catchup.writeBanner(out, "X-Ray", 0, "Zig 0.16 catch-up");
    var list: std.ArrayList([]const u8) = .empty;
    defer list.deinit(gpa);
    for (rest) |a| try list.append(gpa, a);
    if (list.items.len == 0) try list.append(gpa, "(no arguments: try `xray hello a b c`)");
    try lib.catchup.writeReport(out, list.items);
}

fn cmdParams(out: *Io.Writer, rest: []const []const u8) !void {
    const entries: u32 = if (rest.len > 0) try std.fmt.parseInt(u32, rest[0], 10) else 8;
    var p = std.mem.zeroes(lib.ring.Params);
    const fd = try sys.setup(entries, &p);
    defer sys.close(fd);
    try lib.ring.writeParams(out, &p);
    try out.print("sq_off: head={d} tail={d} ring_mask={d} ring_entries={d} flags={d} dropped={d} array={d}\n", .{
        p.sq_off.head, p.sq_off.tail, p.sq_off.ring_mask, p.sq_off.ring_entries, p.sq_off.flags, p.sq_off.dropped, p.sq_off.array,
    });
    try out.print("cq_off: head={d} tail={d} ring_mask={d} ring_entries={d} overflow={d} cqes={d}\n", .{
        p.cq_off.head, p.cq_off.tail, p.cq_off.ring_mask, p.cq_off.ring_entries, p.cq_off.overflow, p.cq_off.cqes,
    });
}

fn cmdNop(out: *Io.Writer, rest: []const []const u8) !void {
    var count: u32 = 100_000;
    var batch: u32 = 1;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (eql(rest[i], "--count")) count = try std.fmt.parseInt(u32, value(rest, &i), 10) else if (eql(rest[i], "--batch")) batch = try std.fmt.parseInt(u32, value(rest, &i), 10) else return badArg(rest[i]);
    }
    batch = @max(batch, 1);
    var ring = try Ring.init(@max(batch, 8), .{});
    defer ring.deinit();
    var cqes: [256]lib.ring.Cqe = undefined;
    const t0 = sys.nowNs();
    var done: u32 = 0;
    while (done < count) {
        const n = @min(batch, count - done);
        for (0..n) |k| lib.ops.prepNop(ring.getSqe().?, done + k);
        _ = try ring.submitAndWait(n);
        var reaped: u32 = 0;
        while (reaped < n) reaped += try ring.copyCqes(&cqes, 0);
        done += n;
    }
    const dt = sys.nowNs() - t0;
    try out.print("{d} NOPs, batch {d}: {d} io_uring_enter calls, {d} ns/op\n", .{ count, batch, ring.enter_calls, dt / count });
}

fn cmdReadBench(gpa: std.mem.Allocator, out: *Io.Writer, rest: []const []const u8) !void {
    var path: ?[]const u8 = null;
    var qd: u32 = 8;
    var bs: u32 = 4096;
    var direct = false;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (eql(rest[i], "--qd")) qd = try std.fmt.parseInt(u32, value(rest, &i), 10) else if (eql(rest[i], "--bs")) bs = try std.fmt.parseInt(u32, value(rest, &i), 10) else if (eql(rest[i], "--direct")) direct = true else if (path == null) path = rest[i] else return badArg(rest[i]);
    }
    const p = path orelse fatal("readbench needs a FILE, e.g. xray readbench /data/f --qd 32", .{});
    if (bs == 0) fatal("--bs must be at least 1", .{});
    const pz = try gpa.dupeZ(u8, p);
    defer gpa.free(pz);
    const linux = std.os.linux;
    // A plain open first, so a missing file gets a clear errno either way.
    const plain = linux.open(pz, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0);
    if (linux.errno(plain) != .SUCCESS) fatal("cannot open {s}: {t}", .{ p, linux.errno(plain) });
    const fd: sys.fd_t = if (direct) blk: {
        sys.close(@intCast(plain));
        break :blk lib.fileio.openDirect(pz) catch |e| switch (e) {
            error.DirectIoUnsupported => fatal("{s}: this filesystem does not support O_DIRECT (in ./quest shell, use a file under /data)", .{p}),
            else => fatal("cannot open {s} with O_DIRECT: error.{s}", .{ p, @errorName(e) }),
        };
    } else @intCast(plain);
    defer sys.close(fd);
    var st: linux.Statx = undefined;
    _ = try sys.unwrap(linux.statx(fd, "", linux.AT.EMPTY_PATH, .{ .SIZE = true }, &st));
    const size = st.size / bs * bs;
    if (size == 0)
        fatal("{s} is {d} bytes, smaller than one {d}-byte block. Make a bigger file, e.g. dd if=/dev/urandom of=/data/f bs=1M count=8 && sync", .{ p, st.size, bs });
    const buf = try lib.fileio.allocAligned(gpa, size);
    defer gpa.free(buf);
    const lat = try gpa.alloc(u64, size / bs);
    defer gpa.free(lat);
    @memset(lat, 0);
    var ring = try Ring.init(64, .{});
    defer ring.deinit();
    const t0 = sys.nowNs();
    const r = lib.fileio.readBlocks(&ring, fd, buf, bs, qd, lat) catch |e| {
        if (direct and e == error.InvalidArgument)
            fatal("O_DIRECT read of {s} failed with EINVAL: every read's offset and length (--bs {d}) must be a multiple of the device's logical block size (512 B or 4 KiB; --bs 4096 is always safe)", .{ p, bs });
        fatal("reading {s} failed: error.{s}", .{ p, @errorName(e) });
    };
    const dt = sys.nowNs() - t0;
    // Exact percentiles by sorting (no stage-08 code needed).
    std.mem.sort(u64, lat, {}, std.sort.asc(u64));
    const p50 = lat[lat.len / 2];
    const p99 = lat[@min(lat.len - 1, lat.len * 99 / 100)];
    var b1: [32]u8 = undefined;
    var b2: [32]u8 = undefined;
    var b3: [32]u8 = undefined;
    try out.print("{d} blocks of {d}B, qd {d} (max in flight {d}), {d} enters, {s} total, p50 {s} p99 {s}{s}\n", .{
        lat.len,                      bs,                            qd,                            r.max_inflight,                    r.enter_calls,
        lib.tui.fmtDuration(&b1, dt), lib.tui.fmtDuration(&b2, p50), lib.tui.fmtDuration(&b3, p99), if (direct) " (O_DIRECT)" else "",
    });
}

fn cmdEcho(gpa: std.mem.Allocator, out: *Io.Writer, rest: []const []const u8) !void {
    var listen: lib.net.Address = .{ .ip = .{ 0, 0, 0, 0 }, .port = 9000 };
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (eql(rest[i], "--listen")) listen = try lib.net.Address.parse(value(rest, &i)) else return badArg(rest[i]);
    }
    const lfd = try lib.net.listenTcp(listen, 128);
    defer sys.close(lfd);
    var ring = try Ring.init(256, .{});
    defer ring.deinit();
    var server = try lib.echo.EchoServer.init(gpa, &ring, lfd, .{});
    defer server.deinit();
    try out.print("echo listening on {f}\n", .{listen});
    try out.flush();
    try server.run(.{});
}

const TuiCtx = struct {
    out: *Io.Writer,
    stats: *lib.xray.Stats,
    started: u64,
    title: []const u8,
};

fn onTick(ctx: ?*anyopaque, p: *lib.proxy.Proxy) void {
    const t: *TuiCtx = @ptrCast(@alignCast(ctx.?));
    lib.xray.renderFrame(t.out, t.stats, lib.xray.sample(p.ring), .{
        .title = t.title,
        .uptime_ns = sys.nowNs() - t.started,
        .sessions_active = p.active,
        .sessions_total = p.accepted,
        .bytes_in = p.bytes_c2u,
        .bytes_out = p.bytes_u2c,
    }) catch {};
    t.out.flush() catch {};
}

fn cmdProxy(gpa: std.mem.Allocator, out: *Io.Writer, rest: []const []const u8) !void {
    var listen: lib.net.Address = .{ .ip = .{ 0, 0, 0, 0 }, .port = 8080 };
    var upstream: lib.net.Address = .{ .ip = lib.net.Address.loopback, .port = 9000 };
    var show = false;
    var max_sessions: ?u64 = null;
    var i: usize = 0;
    while (i < rest.len) : (i += 1) {
        if (eql(rest[i], "--listen")) listen = try lib.net.Address.parse(value(rest, &i)) else if (eql(rest[i], "--upstream")) upstream = try lib.net.Address.parse(value(rest, &i)) else if (eql(rest[i], "--sessions")) max_sessions = try std.fmt.parseInt(u64, value(rest, &i), 10) else if (eql(rest[i], "--xray")) show = true else return badArg(rest[i]);
    }
    const lfd = try lib.net.listenTcp(listen, 128);
    defer sys.close(lfd);
    var ring = try Ring.init(256, .{});
    defer ring.deinit();
    var stats = lib.xray.Stats.init(gpa);
    defer stats.deinit();
    if (show) ring.observer = stats.observer();
    var proxy = try lib.proxy.Proxy.init(gpa, &ring, lfd, upstream, .{});
    defer proxy.deinit();

    var title_buf: [96]u8 = undefined;
    const title = try std.fmt.bufPrint(&title_buf, "{f} -> {f}", .{ listen, upstream });
    var ctx: TuiCtx = .{ .out = out, .stats = &stats, .started = sys.nowNs(), .title = title };
    try out.print("proxy {s}\n", .{title});
    try out.flush();
    try proxy.run(.{
        .max_sessions = max_sessions,
        .tick_ns = if (show) 250 * std.time.ns_per_ms else 0,
        .on_tick = if (show) onTick else null,
        .tick_ctx = &ctx,
    });
    try out.print("done: {d} sessions, {d} bytes c2u, {d} bytes u2c\n", .{ proxy.completed, proxy.bytes_c2u, proxy.bytes_u2c });
}

// ---------------------------------------------------------------------------
// Tiny arg helpers
// ---------------------------------------------------------------------------

fn eql(a: []const u8, b: []const u8) bool {
    return std.mem.eql(u8, a, b);
}

fn value(args: []const []const u8, i: *usize) []const u8 {
    if (i.* + 1 >= args.len) fatal("{s} needs a value", .{args[i.*]});
    i.* += 1;
    return args[i.*];
}

fn badArg(a: []const u8) noreturn {
    std.debug.print("xray: unexpected argument: {s}\n\n{s}", .{ a, usage });
    std.process.exit(2);
}

/// Print "xray: <message>" to stderr and exit(1), without an error trace.
fn fatal(comptime fmt: []const u8, args: anytype) noreturn {
    std.debug.print("xray: " ++ fmt ++ "\n", args);
    std.process.exit(1);
}
