// p5_comptime_test.zig: every example from the comptime & generics primer.
// Run: zig test p5_comptime_test.zig   (pure comptime + type layouts: runs on macOS too)
const std = @import("std");
const linux = std.os.linux;
const testing = std.testing;
const Sqe = linux.io_uring_sqe;
const IORING_OP = linux.IORING_OP;

// ---------------------------------------------------------------------------
// 1. Functions that return types: a fixed-capacity ring buffer.
// ---------------------------------------------------------------------------

pub fn Ring(comptime T: type, comptime capacity: u32) type {
    if (capacity == 0 or !std.math.isPowerOfTwo(capacity))
        @compileError(std.fmt.comptimePrint(
            "Ring capacity must be a power of two, got {d} (try {d})",
            .{ capacity, std.math.ceilPowerOfTwoAssert(u32, @max(capacity, 1)) },
        ));
    return struct {
        const Self = @This();
        pub const mask = capacity - 1; // comptime-known: folds into an AND

        items: [capacity]T = undefined,
        head: u32 = 0, // free-running: never wrapped by hand
        tail: u32 = 0,

        pub fn len(self: *const Self) u32 {
            return self.tail -% self.head;
        }
        pub fn push(self: *Self, item: T) error{Full}!void {
            if (self.len() == capacity) return error.Full;
            self.items[self.tail & mask] = item;
            self.tail +%= 1;
        }
        pub fn pop(self: *Self) ?T {
            if (self.len() == 0) return null;
            defer self.head +%= 1;
            return self.items[self.head & mask];
        }
    };
}

test "Ring(T, N) is a brand-new type per (T, N)" {
    var r: Ring(u64, 4) = .{};
    for (0..4) |i| try r.push(i);
    try testing.expectError(error.Full, r.push(99));
    try testing.expectEqual(@as(?u64, 0), r.pop());
    try r.push(4); // wraps around the array, indices keep counting
    try testing.expectEqual(@as(u32, 4), r.len());

    // Same arguments, same type (memoised). Different arguments, different type.
    try testing.expect(Ring(u64, 4) == Ring(u64, 4));
    try testing.expect(Ring(u64, 4) != Ring(u64, 8));
    try testing.expectEqual(@as(u32, 7), Ring(u8, 8).mask);
}

// ---------------------------------------------------------------------------
// 2. A generic histogram whose bucket bounds are validated at compile time.
// ---------------------------------------------------------------------------

pub fn Histogram(comptime bounds: []const u64) type {
    comptime {
        if (bounds.len == 0) @compileError("Histogram needs at least one bound");
        for (bounds[1..], 1..) |b, i| if (b <= bounds[i - 1])
            @compileError(std.fmt.comptimePrint(
                "Histogram bounds must be strictly increasing: bounds[{d}]={d} <= bounds[{d}]={d}",
                .{ i, b, i - 1, bounds[i - 1] },
            ));
    }
    return struct {
        const Self = @This();
        /// one bucket per bound, plus an overflow bucket
        counts: [bounds.len + 1]u64 = @splat(0),

        pub fn record(self: *Self, v: u64) void {
            // `inline for` unrolls: each comparison is against a constant.
            inline for (bounds, 0..) |b, i| {
                if (v <= b) {
                    self.counts[i] += 1;
                    return;
                }
            }
            self.counts[bounds.len] += 1;
        }
    };
}

test "Histogram(bounds)" {
    const LatencyNs = Histogram(&.{ 1_000, 10_000, 100_000 });
    var h: LatencyNs = .{};
    for ([_]u64{ 5, 999, 1_000, 1_001, 50_000, 7_000_000 }) |v| h.record(v);
    try testing.expectEqualSlices(u64, &.{ 3, 1, 1, 1 }, &h.counts);
}

// ---------------------------------------------------------------------------
// 3. anytype: duck typing, checked at each call site.
// ---------------------------------------------------------------------------

/// Sums every field of a tuple or struct, whatever their integer types.
fn sumFields(x: anytype) u64 {
    const T = @TypeOf(x);
    const info = @typeInfo(T);
    if (info != .@"struct") @compileError("sumFields expects a struct or tuple, got " ++ @typeName(T));
    var total: u64 = 0;
    inline for (info.@"struct".fields) |f| total += @field(x, f.name);
    return total;
}

/// Anything with a `writeAll(bytes) !void` method will do.
fn greet(sink: anytype, name: []const u8) !void {
    try sink.writeAll("hello, ");
    try sink.writeAll(name);
}

test "anytype" {
    try testing.expectEqual(@as(u64, 6), sumFields(.{ @as(u8, 1), @as(u16, 2), @as(u32, 3) }));
    try testing.expectEqual(@as(u64, 30), sumFields(struct { a: u8 = 10, b: u64 = 20 }{}));

    var buf: [32]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try greet(&w, "ring");
    try testing.expectEqualStrings("hello, ring", w.buffered());
}

// ---------------------------------------------------------------------------
// 4. @typeInfo reflection: an opcode-name table and a struct printer.
// ---------------------------------------------------------------------------

/// 256 entries, one per possible u8 opcode, filled at compile time.
const op_names: [256][]const u8 = blk: {
    var names: [256][]const u8 = @splat("?");
    for (@typeInfo(IORING_OP).@"enum".fields) |f| names[f.value] = f.name;
    break :blk names;
};

fn opName(op: IORING_OP) []const u8 {
    return op_names[@intFromEnum(op)]; // a runtime array index: no switch, no search
}

test "opcode name table" {
    try testing.expectEqualStrings("READ", opName(.READ));
    try testing.expectEqualStrings("URING_CMD", opName(.URING_CMD));
    try testing.expectEqualStrings("?", opName(@enumFromInt(250))); // non-exhaustive enum
    // std.enums.tagName does the same job, returning null for unnamed values.
    try testing.expectEqual(@as(?[:0]const u8, null), std.enums.tagName(IORING_OP, @enumFromInt(250)));
}

/// Prints `name=value` for every field of any struct. Enums print their tag.
fn dumpStruct(w: *std.Io.Writer, value: anytype) !void {
    const T = @TypeOf(value);
    try w.print("{s}{{", .{@typeName(T)});
    inline for (@typeInfo(T).@"struct".fields, 0..) |f, i| {
        if (i != 0) try w.writeAll(" ");
        const v = @field(value, f.name);
        switch (@typeInfo(f.type)) {
            .@"enum" => try w.print("{s}={s}", .{ f.name, std.enums.tagName(f.type, v) orelse "?" }),
            .int => try w.print("{s}={d}", .{ f.name, v }),
            else => try w.print("{s}=<{s}>", .{ f.name, @typeName(f.type) }),
        }
    }
    try w.writeAll("}");
}

test "struct printer on an io_uring SQE" {
    var sqe = std.mem.zeroes(Sqe);
    sqe.opcode = .READ;
    sqe.fd = 3;
    sqe.len = 4096;
    sqe.user_data = 0x0702;
    var buf: [512]u8 = undefined;
    var w: std.Io.Writer = .fixed(&buf);
    try dumpStruct(&w, sqe);
    try testing.expect(std.mem.indexOf(u8, w.buffered(), "opcode=READ flags=0 ioprio=0 fd=3") != null);
    try testing.expect(std.mem.endsWith(u8, w.buffered(), "user_data=1794 buf_index=0 personality=0 splice_fd_in=0 addr3=0 resv=0}"));
}

// ---------------------------------------------------------------------------
// 5. Building types: @Struct (0.16 replaced the old catch-all @Type).
// ---------------------------------------------------------------------------

/// One `u64` counter per tag of enum `E`, all defaulting to 0.
fn Counters(comptime E: type) type {
    const fields = @typeInfo(E).@"enum".fields;
    var names: [fields.len][]const u8 = undefined;
    for (fields, &names) |f, *n| n.* = f.name;
    const zero: u64 = 0;
    return @Struct(.auto, null, &names, &@splat(u64), &@splat(.{ .default_value_ptr = &zero }));
}

test "@Struct: a struct with one field per enum tag" {
    const Phase = enum { accept, connect, stream, close };
    var c: Counters(Phase) = .{};
    c.connect += 2;
    @field(c, "close") += 1; // field access by comptime-known name
    try testing.expectEqual(@as(u64, 2), c.connect);
    try testing.expectEqual(@as(u64, 0), c.accept);
    try testing.expectEqual(4, @typeInfo(Counters(Phase)).@"struct".fields.len);
}

// ---------------------------------------------------------------------------
// 6. Typed SQE prep helpers: comptime parameters, inline else, @compileError.
// ---------------------------------------------------------------------------

/// The argument struct for each opcode we support. Anything else is a
/// compile error that names the opcode, instead of a silently wrong SQE.
pub fn Args(comptime op: IORING_OP) type {
    return switch (op) {
        .NOP => struct {},
        .READ => struct { fd: linux.fd_t, buf: []u8, offset: u64 },
        .WRITE => struct { fd: linux.fd_t, buf: []const u8, offset: u64 },
        .FSYNC => struct { fd: linux.fd_t, datasync: bool = false },
        else => @compileError("prep: no typed arguments for IORING_OP." ++ @tagName(op) ++
            " yet; add a case to Args()"),
    };
}

fn prep(sqe: *Sqe, comptime op: IORING_OP, args: Args(op), user_data: u64) void {
    sqe.* = std.mem.zeroes(Sqe);
    sqe.opcode = op;
    sqe.user_data = user_data;
    switch (op) { // `op` is comptime-known, so only one branch is even compiled
        .NOP => {},
        .READ, .WRITE => {
            sqe.fd = args.fd;
            sqe.addr = @intFromPtr(args.buf.ptr);
            sqe.len = @intCast(args.buf.len);
            sqe.off = args.offset;
        },
        .FSYNC => {
            sqe.fd = args.fd;
            sqe.rw_flags = if (args.datasync) linux.IORING_FSYNC_DATASYNC else 0;
        },
        else => comptime unreachable,
    }
}

/// A runtime-chosen operation. Field names match IORING_OP tag names on
/// purpose, so `inline else` can map tag -> opcode with @field.
const Op = union(enum) {
    NOP: Args(.NOP),
    READ: Args(.READ),
    WRITE: Args(.WRITE),
    FSYNC: Args(.FSYNC),
};

fn prepAny(sqe: *Sqe, op: Op, user_data: u64) void {
    switch (op) {
        // One prong is stamped out per tag; inside it, `tag` is comptime-known.
        inline else => |args, tag| prep(sqe, @field(IORING_OP, @tagName(tag)), args, user_data),
    }
}

test "typed prep helpers" {
    var buf: [4096]u8 = undefined;
    var sqe: Sqe = undefined;

    prep(&sqe, .READ, .{ .fd = 5, .buf = &buf, .offset = 8192 }, 42);
    try testing.expectEqual(IORING_OP.READ, sqe.opcode);
    try testing.expectEqual(@as(u64, 8192), sqe.off);
    try testing.expectEqual(@as(u32, 4096), sqe.len);
    try testing.expectEqual(@intFromPtr(&buf), sqe.addr);

    // Uncomment for a compile error that names the problem:
    // prep(&sqe, .ACCEPT, .{}, 0);
    //   error: prep: no typed arguments for IORING_OP.ACCEPT yet; add a case to Args()

    const plan = [_]Op{
        .{ .NOP = .{} },
        .{ .WRITE = .{ .fd = 7, .buf = "hi", .offset = 0 } },
        .{ .FSYNC = .{ .fd = 7, .datasync = true } },
    };
    var sqes: [plan.len]Sqe = undefined;
    for (plan, &sqes, 0..) |op, *s, i| prepAny(s, op, i);
    try testing.expectEqual(IORING_OP.WRITE, sqes[1].opcode);
    try testing.expectEqual(@as(u32, 2), sqes[1].len);
    try testing.expectEqual(linux.IORING_FSYNC_DATASYNC, sqes[2].rw_flags);
    try testing.expectEqual(@as(u64, 2), sqes[2].user_data);
}

// ---------------------------------------------------------------------------
// 7. Comptime-known vs runtime-known.
// ---------------------------------------------------------------------------

fn fib(n: u32) u64 {
    return if (n < 2) n else fib(n - 1) + fib(n - 2);
}

test "the same function, at comptime and at runtime" {
    // fib(20) makes ~22k calls; recursion counts against the comptime branch
    // budget (default 1000), so raise it for this one block.
    const at_compile_time = comptime blk: {
        @setEvalBranchQuota(100_000);
        break :blk fib(20); // evaluated by the compiler
    };
    var n: u32 = 20;
    _ = &n; // `n` is a runtime var now
    const at_run_time = fib(n); // evaluated by the CPU
    try testing.expectEqual(at_compile_time, at_run_time);

    // Big comptime loops need budget too.
    const squares = comptime blk: {
        @setEvalBranchQuota(5000);
        var t: [2000]u32 = undefined;
        for (&t, 0..) |*x, i| x.* = @intCast(i * i);
        break :blk t;
    };
    try testing.expectEqual(@as(u32, 1999 * 1999), squares[1999]);
}
