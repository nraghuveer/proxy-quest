// p1_interfaces.zig: every example from primer P1 "Interfaces in Zig".
// Run: zig test p1_interfaces.zig
const std = @import("std");
const testing = std.testing;
const Io = std.Io;

// ---------------------------------------------------------------------------
// 1. Tagged union: a closed set of implementations
// ---------------------------------------------------------------------------

const Sink = union(enum) {
    discard,
    count: usize,
    capture: *std.ArrayList(u8),

    fn write(self: *Sink, gpa: std.mem.Allocator, bytes: []const u8) !void {
        switch (self.*) {
            .discard => {},
            .count => |*n| n.* += bytes.len,
            .capture => |list| try list.appendSlice(gpa, bytes),
        }
    }
};

test "tagged union: one switch, every case checked" {
    const gpa = testing.allocator;
    var list: std.ArrayList(u8) = .empty;
    defer list.deinit(gpa);

    var sinks = [_]Sink{ .discard, .{ .count = 0 }, .{ .capture = &list } };
    for (&sinks) |*s| {
        try s.write(gpa, "hello ");
        try s.write(gpa, "ring");
    }
    try testing.expectEqual(@as(usize, 10), sinks[1].count);
    try testing.expectEqualStrings("hello ring", list.items);
}

const Shape = union(enum) {
    circle: struct { r: f32 },
    square: struct { side: f32 },

    fn area(self: Shape) f32 {
        return switch (self) {
            .circle => |c| std.math.pi * c.r * c.r,
            .square => |s| s.side * s.side,
        };
    }

    // `inline else` turns the switch into one prong per tag, each with the
    // payload's *concrete* type, so you can call a method every payload has.
    fn name(self: Shape) []const u8 {
        return switch (self) {
            inline else => |_, tag| @tagName(tag),
        };
    }
};

test "tagged union: inline else" {
    const s: Shape = .{ .square = .{ .side = 3 } };
    try testing.expectEqual(@as(f32, 9), s.area());
    try testing.expectEqualStrings("square", s.name());
}

// ---------------------------------------------------------------------------
// 2. anytype: static duck typing
// ---------------------------------------------------------------------------

fn shout(w: anytype, msg: []const u8) !void {
    // Any type with a `writeAll([]const u8) !void` method works. The compiler
    // stamps out one copy of `shout` per distinct type of `w`.
    for (msg) |c| try w.writeAll(&.{std.ascii.toUpper(c)});
    try w.writeAll("!");
}

const Tape = struct {
    buf: [64]u8 = undefined,
    len: usize = 0,

    pub fn writeAll(self: *Tape, bytes: []const u8) error{NoSpaceLeft}!void {
        if (self.len + bytes.len > self.buf.len) return error.NoSpaceLeft;
        @memcpy(self.buf[self.len..][0..bytes.len], bytes);
        self.len += bytes.len;
    }
};

test "anytype: two unrelated types, one function" {
    var tape: Tape = .{};
    try shout(&tape, "hi");
    try testing.expectEqualStrings("HI!", tape.buf[0..tape.len]);

    var buf: [16]u8 = undefined;
    var w: Io.Writer = .fixed(&buf);
    try shout(&w, "hi");
    try testing.expectEqualStrings("HI!", w.buffered());
}

fn requireWriteAll(comptime T: type) void {
    const Child = switch (@typeInfo(T)) {
        .pointer => |p| p.child,
        else => T,
    };
    const ok = switch (@typeInfo(Child)) {
        .@"struct", .@"union", .@"enum", .@"opaque" => @hasDecl(Child, "writeAll"),
        else => false,
    };
    if (!ok) @compileError(@typeName(T) ++ " has no writeAll method");
}

fn shoutChecked(w: anytype, msg: []const u8) !void {
    comptime requireWriteAll(@TypeOf(w));
    return shout(w, msg);
}

test "anytype: a comptime check gives a better error message" {
    var tape: Tape = .{};
    try shoutChecked(&tape, "ok");
    try testing.expectEqualStrings("OK!", tape.buf[0..tape.len]);
    // shoutChecked(42, "x");  // error: comptime_int has no writeAll method
}

// ---------------------------------------------------------------------------
// 3. Fat pointer + vtable (the std.mem.Allocator shape)
// ---------------------------------------------------------------------------

/// A type-erased "something that wants to hear about events".
const Listener = struct {
    ptr: *anyopaque,
    vtable: *const VTable,

    const VTable = struct {
        onEvent: *const fn (ptr: *anyopaque, code: u32) void,
    };

    fn onEvent(self: Listener, code: u32) void {
        self.vtable.onEvent(self.ptr, code);
    }

    /// Build a Listener from any `*T` where T has `fn onEvent(*T, u32) void`.
    /// The vtable is a comptime constant: one per T, in read-only memory.
    fn init(pointer: anytype) Listener {
        const P = @TypeOf(pointer);
        const T = @typeInfo(P).pointer.child;
        const gen = struct {
            fn onEventErased(ptr: *anyopaque, code: u32) void {
                const self: P = @ptrCast(@alignCast(ptr));
                T.onEvent(self, code);
            }
            const vtable: VTable = .{ .onEvent = onEventErased };
        };
        return .{ .ptr = pointer, .vtable = &gen.vtable };
    }
};

const Counter = struct {
    n: u64 = 0,
    fn onEvent(self: *Counter, code: u32) void {
        _ = code;
        self.n += 1;
    }
};

const MaxTracker = struct {
    max: u32 = 0,
    fn onEvent(self: *MaxTracker, code: u32) void {
        self.max = @max(self.max, code);
    }
};

test "vtable: different types behind one runtime type" {
    var c: Counter = .{};
    var m: MaxTracker = .{};
    const listeners = [_]Listener{ .init(&c), .init(&m) };
    for ([_]u32{ 3, 9, 4 }) |code| {
        for (listeners) |l| l.onEvent(code);
    }
    try testing.expectEqual(@as(u64, 3), c.n);
    try testing.expectEqual(@as(u32, 9), m.max);
}

test "std.mem.Allocator is exactly this shape" {
    var fba_buf: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&fba_buf);
    const a: std.mem.Allocator = fba.allocator();
    // a.ptr points at `fba`, a.vtable at FixedBufferAllocator's vtable.
    try testing.expectEqual(@intFromPtr(&fba), @intFromPtr(a.ptr));
    const xs = try a.alloc(u32, 4);
    defer a.free(xs);
    try testing.expectEqual(@as(usize, 4), xs.len);
}

// ---------------------------------------------------------------------------
// 4. @fieldParentPtr: from a field pointer back to its container
// ---------------------------------------------------------------------------

const Node = struct { next: ?*Node = null };

const Job = struct {
    id: u32,
    node: Node = .{},
};

test "@fieldParentPtr recovers the container" {
    var j: Job = .{ .id = 42 };
    const n: *Node = &j.node;
    const back: *Job = @fieldParentPtr("node", n);
    try testing.expectEqual(&j, back);
    try testing.expectEqual(@as(u32, 42), back.id);
}

// ---------------------------------------------------------------------------
// 5. Writing your own std.Io.Writer: a counting pass-through writer
// ---------------------------------------------------------------------------

/// Counts bytes and lines on their way to an inner writer.
const CountingWriter = struct {
    inner: *Io.Writer,
    bytes: u64 = 0,
    lines: u64 = 0,
    /// The interface. It must live *inside* this struct: drain() finds us
    /// again with @fieldParentPtr("interface", w).
    interface: Io.Writer,

    fn init(inner: *Io.Writer, buffer: []u8) CountingWriter {
        return .{
            .inner = inner,
            .interface = .{
                .vtable = &.{ .drain = drain },
                .buffer = buffer,
            },
        };
    }

    fn count(self: *CountingWriter, bytes: []const u8) void {
        self.bytes += bytes.len;
        self.lines += std.mem.countScalar(u8, bytes, '\n');
    }

    fn drain(w: *Io.Writer, data: []const []const u8, splat: usize) Io.Writer.Error!usize {
        const self: *CountingWriter = @alignCast(@fieldParentPtr("interface", w));

        // 1. Whatever is buffered goes first.
        const buffered = w.buffered();
        self.count(buffered);
        try self.inner.writeAll(buffered);
        w.end = 0;

        // 2. Then each slice of `data`; the last one is repeated `splat` times.
        var n: usize = 0;
        for (data[0 .. data.len - 1]) |bytes| {
            self.count(bytes);
            try self.inner.writeAll(bytes);
            n += bytes.len;
        }
        const pattern = data[data.len - 1];
        for (0..splat) |_| {
            self.count(pattern);
            try self.inner.writeAll(pattern);
        }
        return n + pattern.len * splat;
    }
};

test "CountingWriter counts what passes through" {
    var out_buf: [256]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);

    var cbuf: [8]u8 = undefined; // tiny on purpose: forces drain() calls
    var cw: CountingWriter = .init(&out, &cbuf);
    const w = &cw.interface; // a POINTER to the field, never a copy

    try w.print("stage {d:0>2}\n", .{3});
    try w.writeAll("first light\n");
    try w.splatByteAll('-', 5);
    try w.writeByte('\n');
    try w.flush();

    try testing.expectEqualStrings("stage 03\nfirst light\n-----\n", out.buffered());
    try testing.expectEqual(@as(u64, 27), cw.bytes);
    try testing.expectEqual(@as(u64, 3), cw.lines);
}

test "without flush the bytes sit in the buffer" {
    var out_buf: [64]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var cbuf: [64]u8 = undefined;
    var cw: CountingWriter = .init(&out, &cbuf);

    try cw.interface.writeAll("hello");
    try testing.expectEqual(@as(usize, 0), out.end); // nothing reached `out`
    try testing.expectEqual(@as(u64, 0), cw.bytes);
    try cw.interface.flush();
    try testing.expectEqualStrings("hello", out.buffered());
}

test "copying the interface out silently loses state" {
    var out_buf: [64]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var cbuf: [64]u8 = undefined;
    var cw: CountingWriter = .init(&out, &cbuf);

    var copy = cw.interface; // BUG: a copy of the interface, not a pointer
    try copy.writeAll("lost?");
    // The bytes went into the shared buffer, but `end` advanced only in the
    // copy. The real interface still thinks it is empty:
    try testing.expectEqual(@as(usize, 0), cw.interface.end);
    try cw.interface.flush();
    try testing.expectEqual(@as(usize, 0), out.end); // nothing delivered
    // (And if `copy` ever called drain(), @fieldParentPtr would compute a
    // CountingWriter address around `copy` on the stack: illegal behaviour.)
}

// ---------------------------------------------------------------------------
// 6. Ready-made writers from std
// ---------------------------------------------------------------------------

test "std's own writers: fixed, Allocating, Discarding" {
    // Fixed: a slice, error.WriteFailed when full.
    var small: [4]u8 = undefined;
    var fw: Io.Writer = .fixed(&small);
    try testing.expectError(error.WriteFailed, fw.writeAll("too long"));

    // Allocating: grows an allocation.
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try aw.writer.print("{s}:{d}", .{ "port", 8080 });
    try testing.expectEqualStrings("port:8080", aw.written());

    // Discarding: counts and throws away.
    var dbuf: [16]u8 = undefined;
    var dw: Io.Writer.Discarding = .init(&dbuf);
    try dw.writer.print("{d}", .{123456789});
    try testing.expectEqual(@as(u64, 9), dw.fullCount());
}

/// Code written against `*Io.Writer` is compiled once and works with all of them.
fn writeBannerLike(w: *Io.Writer, stage: u8) Io.Writer.Error!void {
    try w.print("== stage {d:0>2} ==\n", .{stage});
}

test "one function, any Writer" {
    var aw: Io.Writer.Allocating = .init(testing.allocator);
    defer aw.deinit();
    try writeBannerLike(&aw.writer, 2);

    var out_buf: [64]u8 = undefined;
    var out: Io.Writer = .fixed(&out_buf);
    var cbuf: [4]u8 = undefined;
    var cw: CountingWriter = .init(&out, &cbuf);
    try writeBannerLike(&cw.interface, 2);
    try cw.interface.flush();

    try testing.expectEqualStrings(aw.written(), out.buffered());
}

// ---------------------------------------------------------------------------
// 7. Reader: same design, other direction
// ---------------------------------------------------------------------------

test "Reader.fixed and takeDelimiter" {
    var r: Io.Reader = .fixed("8080,9000\n");
    const first = try r.takeDelimiterExclusive(',');
    try testing.expectEqualStrings("8080", first);
    r.toss(1); // skip the ','
    const second = try r.takeDelimiterExclusive('\n');
    try testing.expectEqualStrings("9000", second);
}

// ---------------------------------------------------------------------------
// 8. std.Io itself is an interface
// ---------------------------------------------------------------------------

fn elapsedNs(io: Io) !i96 {
    const t0 = Io.Timestamp.now(io, .awake);
    try io.sleep(.fromMilliseconds(2), .awake);
    const t1 = Io.Timestamp.now(io, .awake);
    return t0.durationTo(t1).nanoseconds;
}

test "std.Io: userdata + vtable, passed by value" {
    const io = testing.io; // a Threaded implementation, set up by the test runner
    const ns = try elapsedNs(io);
    try testing.expect(ns >= 2 * std.time.ns_per_ms);
}
