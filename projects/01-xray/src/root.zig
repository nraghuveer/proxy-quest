//! The `xray` module: everything the stage tests and `main.zig` import.
//!
//! | file        | stage(s) | what                                               |
//! |-------------|----------|----------------------------------------------------|
//! | catchup.zig | 00       | Zig 0.16 warm-up: Io.Writer, flush, ArrayList      |
//! | sys.zig     | 01, 02   | raw syscalls: errno decoding, setup/enter, mmap    |
//! | ring.zig    | 01-04    | our io_uring: params, mapping, SQ/CQ logic         |
//! | ops.zig     | 03-08    | SQE prep helpers                                   |
//! | fileio.zig  | 05       | READ/WRITE, O_DIRECT, queue depth                  |
//! | echo.zig    | 06       | TCP echo server state machine                      |
//! | proxy.zig   | 07, 08   | the reverse proxy                                  |
//! | xray.zig    | 08       | histograms, stats observer, ring sampling, TUI     |
//! | net.zig     | -        | pre-supplied socket plumbing                       |
//! | tui.zig     | -        | pre-supplied ANSI helpers                          |
pub const catchup = @import("catchup.zig");
pub const sys = @import("sys.zig");
pub const ring = @import("ring.zig");
pub const ops = @import("ops.zig");
pub const fileio = @import("fileio.zig");
pub const echo = @import("echo.zig");
pub const proxy = @import("proxy.zig");
pub const xray = @import("xray.zig");
pub const net = @import("net.zig");
pub const tui = @import("tui.zig");

pub const Ring = ring.Ring;
