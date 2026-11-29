// p3_pointers.zig: every example from primer P3 "Pointers & memory layout".
// Run: zig test p3_pointers.zig
const std = @import("std");
const testing = std.testing;
const linux = std.os.linux; // ABI struct definitions only: fine on macOS

// ---------------------------------------------------------------------------
// 1. The pointer family
// ---------------------------------------------------------------------------

test "five pointer types, one array" {
    var arr = [_]u8{ 'r', 'i', 'n', 'g', 0 };

    const one: *u8 = &arr[0]; // exactly one u8
    const whole: *[5]u8 = &arr; // one array: the length is in the TYPE
    const many: [*]u8 = &arr; // unknown count: indexable, no bounds
    const slice: []u8 = arr[0..4]; // ptr + runtime len
    const cstr: [*:0]const u8 = arr[0..4 :0]; // unknown count, ends at a 0

    one.* = 'R';
    try testing.expectEqual(@as(u8, 'R'), whole[0]);
    try testing.expectEqual(@as(u8, 'i'), many[1]);
    try testing.expectEqual(@as(usize, 4), slice.len);
    try testing.expectEqual(@as(usize, 4), std.mem.len(cstr)); // walks to the 0
    try testing.expectEqualStrings("Ring", std.mem.span(cstr));

    // Sizes: thin pointers are one word, slices are two.
    try testing.expectEqual(@sizeOf(usize), @sizeOf([*]u8));
    try testing.expectEqual(2 * @sizeOf(usize), @sizeOf([]u8));
}

test "optional pointers and string literals" {
    // ?*T uses address 0 as null: no extra tag byte.
    try testing.expectEqual(@sizeOf(*u8), @sizeOf(?*u8));
    // A string literal is a pointer to a sentinel-terminated array...
    const lit = "/tmp/f";
    try testing.expectEqual(*const [6:0]u8, @TypeOf(lit));
    // ...so it coerces to every read-only view of itself:
    const as_slice: []const u8 = lit;
    const as_cstr: [*:0]const u8 = lit; // what openDirect(path: [*:0]const u8) wants
    try testing.expectEqual(@as(usize, 6), as_slice.len);
    try testing.expectEqual(@as(u8, 0), as_cstr[6]);
}

test "coercions flow from more-known to less-known" {
    var arr = [_]u32{ 1, 2, 3, 4 };
    const p: *[4]u32 = &arr;
    const s: []u32 = p; // *[N]T -> []T (length comes along)
    const m: [*]u32 = p; // *[N]T -> [*]T (length dropped)
    const back: []u32 = m[0..4]; // [*]T -> []T needs you to supply the length
    try testing.expectEqual(s.ptr, back.ptr);

    // Slicing with comptime-known bounds gives an array pointer:
    const two = arr[1..3];
    try testing.expectEqual(*[2]u32, @TypeOf(two));
}

// ---------------------------------------------------------------------------
// 2. Alignment is part of the pointer type
// ---------------------------------------------------------------------------

test "alignment lives in the type" {
    try testing.expectEqual(@as(usize, 4), @alignOf(u32));
    try testing.expectEqual(@as(usize, 8), @alignOf(linux.io_uring_sqe));

    var page: [4096]u8 align(4096) = undefined;
    const p: *align(4096) [4096]u8 = &page;
    const loose: []u8 = p; // dropping alignment: always allowed
    try testing.expectEqual(@as(usize, 0), @intFromPtr(loose.ptr) % 4096);

    // Regaining it needs @alignCast, which is checked in safe builds:
    const tight: []align(4096) u8 = @alignCast(loose);
    try testing.expectEqual(loose.ptr, tight.ptr);
    // @alignCast(loose[1..]) would panic: "incorrect alignment".
}

test "aligned allocation" {
    const gpa = testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .fromByteUnits(4096), 8192);
    defer gpa.free(buf);
    try testing.expectEqual([]align(4096) u8, @TypeOf(buf));
    try testing.expectEqual(@as(usize, 0), @intFromPtr(buf.ptr) % 4096);
}

// ---------------------------------------------------------------------------
// 3. Reinterpreting: @ptrCast, @intFromPtr, @ptrFromInt, @bitCast
// ---------------------------------------------------------------------------

test "@ptrCast reinterprets, it doesn't convert" {
    var word: u32 align(4) = 0x11223344;
    const bytes: *[4]u8 = @ptrCast(&word);
    // Little-endian (arm64 and x86_64 both): the low byte comes first.
    try testing.expectEqual(@as(u8, 0x44), bytes[0]);

    // Going from bytes to a bigger type: cast *and* prove alignment.
    var raw: [8]u8 align(4) = .{ 1, 0, 0, 0, 2, 0, 0, 0 };
    const words: *[2]u32 = @ptrCast(@alignCast(&raw));
    try testing.expectEqual(@as(u32, 2), words[1]);
}

test "@intFromPtr / @ptrFromInt round-trip" {
    var x: u64 = 7;
    const addr: usize = @intFromPtr(&x);
    const p: *u64 = @ptrFromInt(addr);
    p.* += 1;
    try testing.expectEqual(@as(u64, 8), x);
    // io_uring SQEs carry buffer addresses as plain u64: this is how.
    const sqe_addr: u64 = @intFromPtr(&x);
    try testing.expectEqual(@as(u64, addr), sqe_addr);
}

// ---------------------------------------------------------------------------
// 4. Layout: auto, extern, packed
// ---------------------------------------------------------------------------

const Auto = struct { a: u8, b: u32, c: u8 };
const Extern = extern struct { a: u8, b: u32, c: u8 };
const Packed = packed struct { a: u8, b: u32, c: u8 };

test "three layouts of the same three fields" {
    // auto: the compiler may reorder fields; it usually packs them tightly.
    try testing.expect(@sizeOf(Auto) <= @sizeOf(Extern));

    // extern: C rules. Declaration order, natural alignment, padding.
    try testing.expectEqual(@as(usize, 12), @sizeOf(Extern));
    try testing.expectEqual(@as(usize, 0), @offsetOf(Extern, "a"));
    try testing.expectEqual(@as(usize, 4), @offsetOf(Extern, "b")); // 3 bytes of padding before
    try testing.expectEqual(@as(usize, 8), @offsetOf(Extern, "c"));

    // packed: bit-exact, no padding, backed by an integer (here u48).
    try testing.expectEqual(@as(usize, 48), @bitSizeOf(Packed));
    try testing.expectEqual(@as(usize, 8), @bitOffsetOf(Packed, "b"));
}

test "the io_uring ABI structs are extern" {
    try testing.expectEqual(.@"extern", @typeInfo(linux.io_uring_sqe).@"struct".layout);
    try testing.expectEqual(@as(usize, 64), @sizeOf(linux.io_uring_sqe));
    try testing.expectEqual(@as(usize, 16), @sizeOf(linux.io_uring_cqe));
    try testing.expectEqual(@as(usize, 32), @offsetOf(linux.io_uring_sqe, "user_data"));
    try testing.expectEqual(@as(usize, 0), @offsetOf(linux.io_uring_cqe, "user_data"));
    try testing.expectEqual(@as(usize, 8), @offsetOf(linux.io_uring_cqe, "res"));
}

/// A packed struct as a typed view of a flags word.
const Features = packed struct(u32) {
    single_mmap: bool,
    nodrop: bool,
    submit_stable: bool,
    _rest: u29,
};

test "packed struct(u32) <-> u32 with @bitCast" {
    const raw: u32 = linux.IORING_FEAT_SINGLE_MMAP | linux.IORING_FEAT_NODROP;
    const f: Features = @bitCast(raw);
    try testing.expect(f.single_mmap and f.nodrop and !f.submit_stable);
    try testing.expectEqual(raw, @as(u32, @bitCast(f)));
}

// ---------------------------------------------------------------------------
// 5. From "region + byte offset" to a typed pointer
// ---------------------------------------------------------------------------

/// A made-up shared-memory "mailbox": the producer tells us where things are
/// with byte offsets, just like io_uring_params.sq_off/cq_off do.
const MailboxOffsets = extern struct {
    count: u32, // byte offset of a u32 counter
    slots: u32, // byte offset of an array of u64 slots
    nslots: u32,
};

fn region(comptime len: usize) type {
    return struct {
        var bytes: [len]u8 align(std.heap.page_size_min) = @splat(0);
    };
}

test "byte offset -> *u32 and -> []u64" {
    const R = region(4096);
    const base: []align(std.heap.page_size_min) u8 = &R.bytes;
    const off: MailboxOffsets = .{ .count = 64, .slots = 128, .nslots = 8 };

    // 1. Byte arithmetic happens on a [*]u8 (base.ptr) or via slicing.
    // 2. @ptrCast changes the element type; @alignCast proves alignment.
    const count: *u32 = @ptrCast(@alignCast(base.ptr + off.count));
    const slots_many: [*]u64 = @ptrCast(@alignCast(base.ptr + off.slots));
    const slots: []u64 = slots_many[0..off.nslots];

    count.* = 3;
    slots[2] = 0xfeed;

    // The writes landed exactly where the offsets said:
    try testing.expectEqual(@as(u32, 3), std.mem.readInt(u32, base[64..68], .little));
    try testing.expectEqual(@as(u64, 0xfeed), std.mem.readInt(u64, base[128 + 16 ..][0..8], .little));
    try testing.expectEqual(@intFromPtr(base.ptr) + off.slots, @intFromPtr(slots.ptr));
}

test "a bad offset is caught by @alignCast in Debug" {
    // offset 66 is not 4-aligned; we check instead of crashing:
    const R = region(256);
    const addr = @intFromPtr(&R.bytes) + 66;
    try testing.expect(!std.mem.isAligned(addr, @alignOf(u32)));
}

test "a real mapping: anonymous mmap" {
    const posix = std.posix;
    const len = std.heap.pageSize();
    const mem = try posix.mmap(null, len, .{ .READ = true, .WRITE = true }, .{ .TYPE = .PRIVATE, .ANONYMOUS = true }, -1, 0);
    defer posix.munmap(mem);

    try testing.expectEqual([]align(std.heap.page_size_min) u8, @TypeOf(mem));
    const head: *u32 = @ptrCast(@alignCast(mem.ptr + 64));
    head.* = 42;
    try testing.expectEqual(@as(u8, 42), mem[64]);
}

// ---------------------------------------------------------------------------
// 6. volatile
// ---------------------------------------------------------------------------

test "volatile: every access happens, in program order" {
    var reg: u32 = 0;
    const mmio: *volatile u32 = &reg;
    mmio.* = 1; // not merged with the next store
    mmio.* = 2;
    try testing.expectEqual(@as(u32, 2), mmio.*);
    // But volatile says NOTHING about other threads or CPUs. For the
    // io_uring head/tail words you want @atomicLoad/@atomicStore (primer P4).
}
