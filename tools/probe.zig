//! `./quest doctor` probe: is io_uring usable here? (Standalone; does not use
//! any learner code.) Prints `key=value` lines that the quest script parses.
const std = @import("std");
const linux = std.os.linux;

pub fn main() void {
    var uts: linux.utsname = undefined;
    _ = linux.uname(&uts);
    std.debug.print("kernel={s}\n", .{std.mem.sliceTo(&uts.release, 0)});
    std.debug.print("machine={s}\n", .{std.mem.sliceTo(&uts.machine, 0)});

    var p = std.mem.zeroes(linux.io_uring_params);
    const rc = linux.io_uring_setup(8, &p);
    const e = linux.errno(rc);
    if (e != .SUCCESS) {
        std.debug.print("io_uring=fail\nio_uring_errno={t}\n", .{e});
        return;
    }
    const fd: linux.fd_t = @intCast(rc);
    defer _ = linux.close(fd);
    std.debug.print("io_uring=ok\nsq_entries={d}\ncq_entries={d}\nfeatures=0x{x}\n", .{ p.sq_entries, p.cq_entries, p.features });
    const erc = linux.io_uring_enter(fd, 0, 0, 0, null);
    std.debug.print("io_uring_enter={t}\n", .{linux.errno(erc)});

    // O_DIRECT on /tmp?
    const path = "/tmp/.quest-probe-odirect";
    const wfd = linux.open(path, .{ .ACCMODE = .WRONLY, .CREAT = true, .TRUNC = true }, 0o644);
    if (linux.errno(wfd) == .SUCCESS) {
        var block: [4096]u8 align(4096) = @splat(0x5a);
        _ = linux.write(@intCast(wfd), &block, block.len);
        _ = linux.fsync(@intCast(wfd));
        _ = linux.close(@intCast(wfd));
        const dfd = linux.open(path, .{ .ACCMODE = .RDONLY, .DIRECT = true }, 0);
        if (linux.errno(dfd) == .SUCCESS) {
            const n = linux.pread(@intCast(dfd), &block, block.len, 0);
            std.debug.print("o_direct={s}\n", .{if (linux.errno(n) == .SUCCESS) "ok" else "read-fails"});
            _ = linux.close(@intCast(dfd));
        } else {
            std.debug.print("o_direct=unsupported\n", .{});
        }
        _ = linux.unlink(path);
    } else {
        std.debug.print("o_direct=no-tmp\n", .{});
    }
}
