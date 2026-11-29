//! Test harness shared by every stage test (you don't need to edit this).
//!
//! - `fail` / `check` / `expectEq` / `must`: assertions that explain what was
//!   expected and why, printed under the failing test's name
//! - `Watchdog`: kills the test binary with a hint if a test hangs
//! - blocking loopback socket helpers with 5 s timeouts (never hang forever)
//! - `Upstream`: tiny thread-per-connection TCP servers (echo, upper,
//!   reverse-on-EOF, flood) used as proxy upstreams
//! - temp-file helpers
//!
//! Everything here uses plain blocking syscalls, NOT your ring, so a bug in
//! your ring cannot confuse the test's side of the conversation.
const std = @import("std");
const linux = std.os.linux;
const root = @import("root");

pub const fd_t = linux.fd_t;

// ---------------------------------------------------------------------------
// Assertions
// ---------------------------------------------------------------------------

/// Record a line to print if the current test fails.
pub fn note(comptime fmt: []const u8, args: anytype) void {
    var buf: [1024]u8 = undefined;
    const msg = std.fmt.bufPrint(&buf, fmt ++ "\n", args) catch blk: {
        break :blk buf[0..];
    };
    if (@hasDecl(root, "questNote")) {
        root.questNote(msg);
    } else {
        std.debug.print("{s}", .{msg});
    }
}

/// Record an explanation and return error.CheckFailed.
pub fn fail(comptime fmt: []const u8, args: anytype) error{CheckFailed} {
    note(fmt, args);
    return error.CheckFailed;
}

/// Fail with the given explanation unless `ok`.
pub fn check(cond: bool, comptime fmt: []const u8, args: anytype) error{CheckFailed}!void {
    if (!cond) return fail(fmt, args);
}

/// Skip the current test, printing why.
pub fn skip(comptime fmt: []const u8, args: anytype) error{SkipZigTest} {
    note(fmt, args);
    return error.SkipZigTest;
}

/// expected == actual, or fail with "<what>: expected X, got Y" plus a hint.
pub fn expectEq(comptime what: []const u8, expected: anytype, actual: @TypeOf(expected), comptime hint: []const u8) error{CheckFailed}!void {
    if (std.meta.eql(expected, actual)) return;
    note("{s}: expected {any}, got {any}", .{ what, expected, actual });
    if (hint.len > 0) note("hint: {s}", .{hint});
    return error.CheckFailed;
}

/// Byte-string equality with a readable diff.
pub fn expectStr(comptime what: []const u8, expected: []const u8, actual: []const u8, comptime hint: []const u8) error{CheckFailed}!void {
    if (std.mem.eql(u8, expected, actual)) return;
    note("{s}:", .{what});
    note("  expected: \"{f}\"", .{std.zig.fmtString(expected)});
    note("  got:      \"{f}\"", .{std.zig.fmtString(actual)});
    if (hint.len > 0) note("hint: {s}", .{hint});
    return error.CheckFailed;
}

/// `haystack` must contain `needle`.
pub fn expectContains(comptime what: []const u8, haystack: []const u8, needle: []const u8, comptime hint: []const u8) error{CheckFailed}!void {
    if (std.mem.indexOf(u8, haystack, needle) != null) return;
    note("{s}: expected output to contain \"{f}\"", .{ what, std.zig.fmtString(needle) });
    const shown = haystack[0..@min(haystack.len, 600)];
    note("  output was: \"{f}\"{s}", .{ std.zig.fmtString(shown), if (haystack.len > shown.len) "..." else "" });
    if (hint.len > 0) note("hint: {s}", .{hint});
    return error.CheckFailed;
}

/// Unwrap an error union; on error, fail with "<what> failed: error.X".
pub fn must(comptime what: []const u8, value: anytype) error{CheckFailed}!@typeInfo(@TypeOf(value)).error_union.payload {
    return value catch |err| {
        note("{s} failed: error.{s}", .{ what, @errorName(err) });
        return error.CheckFailed;
    };
}

// ---------------------------------------------------------------------------
// Watchdog
// ---------------------------------------------------------------------------

/// Usage:
///     var wd: harness.Watchdog = undefined;
///     wd.start(5, "hint shown on timeout");
///     defer wd.stop();
pub const Watchdog = struct {
    done: std.atomic.Value(bool) = .init(false),
    thread: ?std.Thread = null,
    seconds: u32 = 0,
    hint: []const u8 = "",

    pub fn start(self: *Watchdog, seconds: u32, hint: []const u8) void {
        self.* = .{ .seconds = seconds, .hint = hint };
        self.thread = std.Thread.spawn(.{}, run, .{self}) catch null;
    }

    pub fn stop(self: *Watchdog) void {
        self.done.store(true, .release);
        if (self.thread) |t| t.join();
        self.thread = null;
    }

    fn run(self: *Watchdog) void {
        const deadline = nowNs() + @as(u64, self.seconds) * std.time.ns_per_s;
        while (!self.done.load(.acquire)) {
            if (nowNs() >= deadline) {
                if (@hasDecl(root, "questTimeout")) root.questTimeout(self.seconds, self.hint);
                std.debug.print("TIMEOUT after {d}s: {s}\n", .{ self.seconds, self.hint });
                linux.exit_group(1);
            }
            sleepMs(10);
        }
    }
};

// ---------------------------------------------------------------------------
// Time
// ---------------------------------------------------------------------------

pub fn nowNs() u64 {
    var ts: linux.timespec = undefined;
    _ = linux.clock_gettime(.MONOTONIC, &ts);
    return @as(u64, @intCast(ts.sec)) * std.time.ns_per_s + @as(u64, @intCast(ts.nsec));
}

pub fn sleepMs(ms: u64) void {
    const req: linux.timespec = .{ .sec = @intCast(ms / 1000), .nsec = @intCast((ms % 1000) * std.time.ns_per_ms) };
    _ = linux.nanosleep(&req, null);
}

// ---------------------------------------------------------------------------
// Raw syscall helpers
// ---------------------------------------------------------------------------

pub const SysError = error{ SyscallFailed, Timeout, Closed };

fn errno(rc: usize) linux.E {
    return linux.errno(rc);
}

fn ok(rc: usize, comptime what: []const u8) SysError!usize {
    const e = errno(rc);
    if (e == .SUCCESS) return rc;
    if (e == .AGAIN) return error.Timeout;
    note("harness: " ++ what ++ " failed: {t}", .{e});
    return error.SyscallFailed;
}

/// True if `fd` is an open file descriptor.
pub fn fdIsOpen(fd: fd_t) bool {
    return errno(linux.fcntl(fd, linux.F.GETFD, 0)) == .SUCCESS;
}

pub fn close(fd: fd_t) void {
    _ = linux.close(fd);
}

// ---------------------------------------------------------------------------
// Sockets (blocking, loopback, 5 s timeouts)
// ---------------------------------------------------------------------------

pub const io_timeout_s = 5;

fn setTimeouts(fd: fd_t) void {
    const tv: linux.timeval = .{ .sec = io_timeout_s, .usec = 0 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.RCVTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.SNDTIMEO, std.mem.asBytes(&tv), @sizeOf(linux.timeval));
}

fn loopbackAddr(port: u16) linux.sockaddr.in {
    return .{ .port = std.mem.nativeToBig(u16, port), .addr = @bitCast([4]u8{ 127, 0, 0, 1 }) };
}

pub const Listener = struct { fd: fd_t, port: u16 };

/// A blocking listener on 127.0.0.1:<random port>.
pub fn listenLoopback() SysError!Listener {
    const fd: fd_t = @intCast(try ok(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0), "socket"));
    errdefer close(fd);
    const one: i32 = 1;
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(i32));
    var sa = loopbackAddr(0);
    _ = try ok(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in)), "bind");
    _ = try ok(linux.listen(fd, 128), "listen");
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    _ = try ok(linux.getsockname(fd, @ptrCast(&sa), &len), "getsockname");
    return .{ .fd = fd, .port = std.mem.bigToNative(u16, sa.port) };
}

/// A loopback port with nothing listening on it (connect gets ECONNREFUSED).
pub fn deadPort() SysError!u16 {
    const l = try listenLoopback();
    close(l.fd);
    return l.port;
}

/// Connect to 127.0.0.1:port with 5 s send/recv timeouts.
pub fn connectTo(port: u16) SysError!fd_t {
    const fd: fd_t = @intCast(try ok(linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0), "socket"));
    errdefer close(fd);
    setTimeouts(fd);
    const sa = loopbackAddr(port);
    _ = try ok(linux.connect(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in)), "connect");
    return fd;
}

/// accept() with timeouts applied to the new socket.
pub fn acceptOne(listen_fd: fd_t) SysError!fd_t {
    const fd: fd_t = @intCast(try ok(linux.accept4(listen_fd, null, null, linux.SOCK.CLOEXEC), "accept"));
    setTimeouts(fd);
    return fd;
}

pub fn sendAll(fd: fd_t, data: []const u8) SysError!void {
    var off: usize = 0;
    while (off < data.len) {
        const rc = linux.sendto(fd, data[off..].ptr, data.len - off, linux.MSG.NOSIGNAL, null, 0);
        const e = errno(rc);
        if (e == .INTR) continue;
        if (e == .AGAIN) return error.Timeout;
        if (e != .SUCCESS) return error.Closed;
        off += rc;
    }
}

/// Receive up to buf.len bytes; returns 0 on EOF.
pub fn recvSome(fd: fd_t, buf: []u8) SysError!usize {
    while (true) {
        const rc = linux.recvfrom(fd, buf.ptr, buf.len, 0, null, null);
        const e = errno(rc);
        if (e == .INTR) continue;
        if (e == .AGAIN) return error.Timeout;
        if (e != .SUCCESS) return error.Closed;
        return rc;
    }
}

/// Fill `buf` completely; error.Closed on early EOF, error.Timeout after 5 s idle.
pub fn recvExact(fd: fd_t, buf: []u8) SysError!void {
    var off: usize = 0;
    while (off < buf.len) {
        const n = try recvSome(fd, buf[off..]);
        if (n == 0) return error.Closed;
        off += n;
    }
}

/// Read until EOF (or `max` bytes). Caller frees.
pub fn recvUntilEof(gpa: std.mem.Allocator, fd: fd_t, max: usize) (SysError || std.mem.Allocator.Error)![]u8 {
    var list: std.ArrayList(u8) = .empty;
    errdefer list.deinit(gpa);
    var buf: [16 * 1024]u8 = undefined;
    while (list.items.len < max) {
        const n = try recvSome(fd, &buf);
        if (n == 0) break;
        try list.appendSlice(gpa, buf[0..n]);
    }
    return list.toOwnedSlice(gpa);
}

pub fn shutdownWrite(fd: fd_t) void {
    _ = linux.shutdown(fd, linux.SHUT.WR);
}

/// Close with SO_LINGER {1, 0}: the kernel sends RST instead of FIN.
pub fn closeReset(fd: fd_t) void {
    const lg: linux.linger = .{ .onoff = 1, .linger = 0 };
    _ = linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.LINGER, std.mem.asBytes(&lg), @sizeOf(linux.linger));
    close(fd);
}

/// Send `out` from a helper thread while receiving `in.len` bytes on this
/// thread (needed for payloads bigger than the socket buffers).
pub fn sendRecvConcurrent(fd: fd_t, out: []const u8, in: []u8) SysError!void {
    const Sender = struct {
        fn run(f: fd_t, data: []const u8, result: *?SysError) void {
            sendAll(f, data) catch |e| {
                result.* = e;
            };
        }
    };
    var send_err: ?SysError = null;
    const t = std.Thread.spawn(.{}, Sender.run, .{ fd, out, &send_err }) catch return error.SyscallFailed;
    const r = recvExact(fd, in);
    t.join();
    try r;
    if (send_err) |e| return e;
}

// ---------------------------------------------------------------------------
// Test upstream servers
// ---------------------------------------------------------------------------

pub const UpstreamMode = enum {
    /// send back whatever arrives
    echo,
    /// send back whatever arrives, ASCII-uppercased
    upper,
    /// read until EOF, then send everything back reversed, then close
    reverse_on_eof,
    /// ignore input; send `flood_bytes` of pattern data as fast as possible, then close
    flood,
};

/// A thread-per-connection blocking TCP server on 127.0.0.1:<random>.
///     var up: harness.Upstream = undefined;
///     try up.start(.echo);
///     defer up.stop();
pub const Upstream = struct {
    listener: Listener,
    mode: UpstreamMode,
    acceptor: ?std.Thread = null,
    conns: [max_conns]?std.Thread = @splat(null),
    conn_fds: [max_conns]fd_t = @splat(-1),
    accepted: std.atomic.Value(u32) = .init(0),
    stopping: std.atomic.Value(bool) = .init(false),
    flood_bytes: usize = 4 * 1024 * 1024,
    /// Total bytes received from all connections.
    bytes_in: std.atomic.Value(u64) = .init(0),

    pub const max_conns = 32;

    pub fn port(self: *const Upstream) u16 {
        return self.listener.port;
    }

    pub fn start(self: *Upstream, mode: UpstreamMode) SysError!void {
        self.* = .{ .listener = try listenLoopback(), .mode = mode };
        self.acceptor = std.Thread.spawn(.{}, acceptLoop, .{self}) catch return error.SyscallFailed;
    }

    pub fn stop(self: *Upstream) void {
        self.stopping.store(true, .release);
        _ = linux.shutdown(self.listener.fd, linux.SHUT.RDWR);
        if (self.acceptor) |t| t.join();
        for (&self.conns) |*c| {
            if (c.*) |t| t.join();
            c.* = null;
        }
        close(self.listener.fd);
    }

    fn acceptLoop(self: *Upstream) void {
        while (!self.stopping.load(.acquire)) {
            const rc = linux.accept4(self.listener.fd, null, null, linux.SOCK.CLOEXEC);
            const e = errno(rc);
            if (e != .SUCCESS) {
                // stop() shuts the listener down, which fails this accept with
                // EINVAL: expected, so stay quiet about it.
                if (self.stopping.load(.acquire)) return;
                if (e == .INTR or e == .CONNABORTED) continue;
                note("harness: upstream accept failed: {t}", .{e});
                return;
            }
            const fd: fd_t = @intCast(rc);
            setTimeouts(fd);
            const i = self.accepted.fetchAdd(1, .acq_rel);
            if (i >= max_conns) {
                close(fd);
                continue;
            }
            self.conn_fds[i] = fd;
            self.conns[i] = std.Thread.spawn(.{}, serve, .{ self, fd }) catch {
                close(fd);
                continue;
            };
        }
    }

    fn serve(self: *Upstream, fd: fd_t) void {
        defer close(fd);
        var buf: [16 * 1024]u8 = undefined;
        switch (self.mode) {
            .echo, .upper => while (true) {
                const n = recvSome(fd, &buf) catch return;
                if (n == 0) return;
                _ = self.bytes_in.fetchAdd(n, .monotonic);
                if (self.mode == .upper) {
                    for (buf[0..n]) |*c| c.* = std.ascii.toUpper(c.*);
                }
                sendAll(fd, buf[0..n]) catch return;
            },
            .reverse_on_eof => {
                const gpa = std.heap.page_allocator;
                const all = recvUntilEof(gpa, fd, 8 * 1024 * 1024) catch return;
                defer gpa.free(all);
                _ = self.bytes_in.fetchAdd(all.len, .monotonic);
                std.mem.reverse(u8, all);
                sendAll(fd, all) catch return;
            },
            .flood => {
                var sent: usize = 0;
                while (sent < self.flood_bytes) {
                    fillPattern(&buf, @truncate(sent));
                    sendAll(fd, &buf) catch return;
                    sent += buf.len;
                }
            },
        }
    }
};

// ---------------------------------------------------------------------------
// Data + files
// ---------------------------------------------------------------------------

/// Deterministic, non-repeating-looking bytes.
pub fn fillPattern(buf: []u8, seed: u8) void {
    for (buf, 0..) |*b, i| {
        b.* = @truncate((i *% 31) ^ (i >> 9) ^ seed);
    }
}

/// "/tmp/xray-test-<pid>-<name>", NUL-terminated, in `buf`.
pub fn tmpPath(buf: []u8, name: []const u8) [:0]u8 {
    return std.fmt.bufPrintZ(buf, "/tmp/xray-test-{d}-{s}", .{ linux.getpid(), name }) catch unreachable;
}

/// Create/truncate `path` and write `data` with plain write(2), then fsync.
pub fn writeFile(path: [*:0]const u8, data: []const u8) SysError!void {
    const fd: fd_t = @intCast(try ok(linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644), "open(write)"));
    defer close(fd);
    var off: usize = 0;
    while (off < data.len) {
        const n = try ok(linux.write(fd, data[off..].ptr, data.len - off), "write");
        off += n;
    }
    _ = linux.fsync(fd);
}

/// Read a whole file with plain pread(2) into `buf`; returns bytes read.
pub fn readFile(path: [*:0]const u8, buf: []u8) SysError!usize {
    const fd: fd_t = @intCast(try ok(linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0), "open(read)"));
    defer close(fd);
    var off: usize = 0;
    while (off < buf.len) {
        const n = try ok(linux.pread(fd, buf[off..].ptr, buf.len - off, @intCast(off)), "pread");
        if (n == 0) break;
        off += n;
    }
    return off;
}

pub fn openRead(path: [*:0]const u8) SysError!fd_t {
    return @intCast(try ok(linux.open(path, .{ .ACCMODE = .RDONLY, .CLOEXEC = true }, 0), "open(read)"));
}

pub fn openWrite(path: [*:0]const u8) SysError!fd_t {
    return @intCast(try ok(linux.open(path, .{ .ACCMODE = .RDWR, .CREAT = true, .TRUNC = true, .CLOEXEC = true }, 0o644), "open(rw)"));
}

pub fn unlink(path: [*:0]const u8) void {
    _ = linux.unlink(path);
}

// ---------------------------------------------------------------------------
// A writer whose sink is separate from its buffer (stage 00 flush test)
// ---------------------------------------------------------------------------

/// `writer` buffers into `buffer`; bytes only reach `sink` when the buffer
/// fills up or someone calls `writer.flush()`.
pub const SinkWriter = struct {
    writer: std.Io.Writer,
    sink: [4096]u8 = undefined,
    sink_len: usize = 0,

    pub fn init(buffer: []u8) SinkWriter {
        return .{ .writer = .{ .vtable = &.{ .drain = drain }, .buffer = buffer } };
    }

    pub fn sunk(self: *const SinkWriter) []const u8 {
        return self.sink[0..self.sink_len];
    }

    fn push(self: *SinkWriter, bytes: []const u8) std.Io.Writer.Error!void {
        if (self.sink_len + bytes.len > self.sink.len) return error.WriteFailed;
        @memcpy(self.sink[self.sink_len..][0..bytes.len], bytes);
        self.sink_len += bytes.len;
    }

    fn drain(w: *std.Io.Writer, data: []const []const u8, splat: usize) std.Io.Writer.Error!usize {
        const self: *SinkWriter = @alignCast(@fieldParentPtr("writer", w));
        try self.push(w.buffer[0..w.end]);
        w.end = 0;
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |d| {
            try self.push(d);
            n += d.len;
        }
        const last = data[data.len - 1];
        for (0..splat) |_| {
            try self.push(last);
            n += last.len;
        }
        return n;
    }
};
