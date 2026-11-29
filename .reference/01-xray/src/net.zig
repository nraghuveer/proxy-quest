//! net.zig: boring socket plumbing (pre-supplied, not part of any stage).
//!
//! The interesting socket operations (accept, connect, recv, send, shutdown,
//! close) go through the ring. Creating, binding and listening on a socket
//! happen once at startup, so plain syscalls are fine here.
const std = @import("std");
const linux = std.os.linux;
const Io = std.Io;
const sys = @import("sys.zig");

pub const Address = struct {
    ip: [4]u8,
    port: u16,

    pub const loopback: [4]u8 = .{ 127, 0, 0, 1 };

    /// Parse "a.b.c.d:port", "localhost:port" or ":port" (= 0.0.0.0:port).
    pub fn parse(s: []const u8) error{InvalidAddress}!Address {
        const colon = std.mem.lastIndexOfScalar(u8, s, ':') orelse return error.InvalidAddress;
        const host = s[0..colon];
        const port = std.fmt.parseInt(u16, s[colon + 1 ..], 10) catch return error.InvalidAddress;
        var ip: [4]u8 = .{ 0, 0, 0, 0 };
        if (std.mem.eql(u8, host, "localhost")) {
            ip = loopback;
        } else if (host.len != 0) {
            var it = std.mem.splitScalar(u8, host, '.');
            var i: usize = 0;
            while (it.next()) |part| : (i += 1) {
                if (i >= 4) return error.InvalidAddress;
                ip[i] = std.fmt.parseInt(u8, part, 10) catch return error.InvalidAddress;
            }
            if (i != 4) return error.InvalidAddress;
        }
        return .{ .ip = ip, .port = port };
    }

    pub fn toSockaddr(self: Address) linux.sockaddr.in {
        return .{
            .port = std.mem.nativeToBig(u16, self.port),
            .addr = @bitCast(self.ip),
        };
    }

    pub fn format(self: Address, w: *Io.Writer) Io.Writer.Error!void {
        try w.print("{d}.{d}.{d}.{d}:{d}", .{ self.ip[0], self.ip[1], self.ip[2], self.ip[3], self.port });
    }
};

/// A blocking IPv4 TCP socket with CLOEXEC.
pub fn socketTcp() sys.Error!sys.fd_t {
    const rc = linux.socket(linux.AF.INET, linux.SOCK.STREAM | linux.SOCK.CLOEXEC, 0);
    return @intCast(try sys.unwrap(rc));
}

/// socket + SO_REUSEADDR + bind + listen. Port 0 picks a free port (see `localPort`).
pub fn listenTcp(addr: Address, backlog: u31) sys.Error!sys.fd_t {
    const fd = try socketTcp();
    errdefer sys.close(fd);
    const one: i32 = 1;
    _ = try sys.unwrap(linux.setsockopt(fd, linux.SOL.SOCKET, linux.SO.REUSEADDR, std.mem.asBytes(&one), @sizeOf(i32)));
    var sa = addr.toSockaddr();
    _ = try sys.unwrap(linux.bind(fd, @ptrCast(&sa), @sizeOf(linux.sockaddr.in)));
    _ = try sys.unwrap(linux.listen(fd, backlog));
    return fd;
}

/// The local port a socket is bound to.
pub fn localPort(fd: sys.fd_t) sys.Error!u16 {
    var sa: linux.sockaddr.in = undefined;
    var len: linux.socklen_t = @sizeOf(linux.sockaddr.in);
    _ = try sys.unwrap(linux.getsockname(fd, @ptrCast(&sa), &len));
    return std.mem.bigToNative(u16, sa.port);
}
