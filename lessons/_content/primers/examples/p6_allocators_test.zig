// p6_allocators_test.zig: every example from the allocators primer.
// Run: zig test p6_allocators_test.zig   (POSIX; runs on macOS and Linux)
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const testing = std.testing;

// ---------------------------------------------------------------------------
// 1. The interface is two words: a context pointer and a vtable.
// ---------------------------------------------------------------------------

test "Allocator is {ptr, vtable} and the vtable has four entries" {
    try testing.expectEqual(2 * @sizeOf(usize), @sizeOf(Allocator));
    const names = comptime blk: {
        const fields = @typeInfo(Allocator.VTable).@"struct".fields;
        var out: [fields.len][]const u8 = undefined;
        for (fields, &out) |f, *o| o.* = f.name;
        break :blk out;
    };
    try testing.expectEqual(4, names.len);
    inline for (.{ "alloc", "resize", "remap", "free" }, names) |want, got|
        try testing.expectEqualStrings(want, got);
}

// ---------------------------------------------------------------------------
// 2. Leak detection: std.testing.allocator is a DebugAllocator.
// ---------------------------------------------------------------------------

/// Caller owns the result. Note the errdefer: without it, a failed second
/// allocation would leak the first.
fn joinWords(gpa: Allocator, a: []const u8, b: []const u8) ![]u8 {
    const tmp = try gpa.alloc(u8, a.len + 1);
    errdefer gpa.free(tmp);
    @memcpy(tmp[0..a.len], a);
    tmp[a.len] = ' ';
    const out = try gpa.alloc(u8, a.len + 1 + b.len);
    @memcpy(out[0 .. a.len + 1], tmp);
    @memcpy(out[a.len + 1 ..], b);
    gpa.free(tmp);
    return out;
}

test "testing.allocator: free what you allocate" {
    const s = try joinWords(testing.allocator, "proxy", "quest");
    defer testing.allocator.free(s); // delete this line and the test fails with a leak report
    try testing.expectEqualStrings("proxy quest", s);
}

fn joinWordsTest(gpa: Allocator) !void {
    const s = try joinWords(gpa, "ring", "fd");
    gpa.free(s);
}

test "checkAllAllocationFailures: make every allocation fail, one at a time" {
    // Runs joinWordsTest once per allocation, failing the Nth one, and
    // reports a leak if any error path forgets to clean up.
    try testing.checkAllAllocationFailures(testing.allocator, joinWordsTest, .{});
}

test "DebugAllocator by hand: deinit reports .ok or .leak" {
    var debug: std.heap.DebugAllocator(.{}) = .init;
    const gpa = debug.allocator();
    const p = try gpa.create(u64);
    gpa.destroy(p);
    try testing.expectEqual(std.heap.Check.ok, debug.deinit());
}

// ---------------------------------------------------------------------------
// 3. ArenaAllocator: many allocations, one free.
// ---------------------------------------------------------------------------

test "arena: per-request scratch memory with retain_capacity" {
    var arena: std.heap.ArenaAllocator = .init(testing.allocator);
    defer arena.deinit();

    for (0..100) |req| {
        // Everything a "request" needs, allocated without individual frees.
        const a = arena.allocator();
        const header = try std.fmt.allocPrint(a, "GET /item/{d} HTTP/1.1", .{req});
        const body = try a.alloc(u8, 1024);
        @memset(body, 'x');
        try testing.expect(header.len > 0);
        // Throw it all away, but keep the memory for the next request.
        _ = arena.reset(.retain_capacity);
    }
    try testing.expect(arena.queryCapacity() >= 1024);
}

// ---------------------------------------------------------------------------
// 4. FixedBufferAllocator: a bump allocator over memory you already have.
// ---------------------------------------------------------------------------

test "FixedBufferAllocator: no heap at all" {
    var backing: [256]u8 = undefined;
    var fba: std.heap.FixedBufferAllocator = .init(&backing);
    const a = fba.allocator();

    const x = try a.alloc(u8, 100);
    const y = try a.alloc(u8, 100);
    try testing.expectError(error.OutOfMemory, a.alloc(u8, 100));

    a.free(y); // y was the last allocation: its bytes really come back
    try testing.expectEqual(@as(usize, 100), fba.end_index);
    a.free(x); // ...and so does x now
    try testing.expectEqual(@as(usize, 0), fba.end_index);

    const z = try a.alloc(u8, 200);
    try testing.expect(fba.ownsSlice(z));
    fba.reset();
}

// ---------------------------------------------------------------------------
// 5. Alignment: O_DIRECT wants 4096-byte aligned buffers.
// ---------------------------------------------------------------------------

const direct_alignment = 4096;

test "alignedAlloc with a std.mem.Alignment" {
    const gpa = testing.allocator;
    const buf = try gpa.alignedAlloc(u8, .fromByteUnits(direct_alignment), 64 * 1024);
    defer gpa.free(buf); // free() reads the alignment back out of the slice type
    try testing.expect(@TypeOf(buf) == []align(direct_alignment) u8);
    try testing.expect(std.mem.isAligned(@intFromPtr(buf.ptr), direct_alignment));

    // Alignment is a log2 enum, so it is tiny and easy to reason about.
    const a: Alignment = .fromByteUnits(4096);
    try testing.expectEqual(@as(usize, 12), @intFromEnum(a));
    try testing.expectEqual(@as(usize, 8192), a.forward(4097));
    try testing.expect(a.check(0x10000));
    try testing.expect(Alignment.of(u64).compare(.lt, a));
}

test "page_allocator hands out whole pages" {
    const pa = std.heap.page_allocator;
    const page = try pa.alloc(u8, 1);
    defer pa.free(page);
    try testing.expect(std.mem.isAligned(@intFromPtr(page.ptr), std.heap.pageSize()));
}

// ---------------------------------------------------------------------------
// 6. A custom allocator: counting wrapper (forwards to a child).
// ---------------------------------------------------------------------------

const CountingAllocator = struct {
    child: Allocator,
    live_bytes: usize = 0,
    peak_bytes: usize = 0,
    allocs: usize = 0,
    frees: usize = 0,

    pub fn allocator(self: *CountingAllocator) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn grow(self: *CountingAllocator, old: usize, new: usize) void {
        self.live_bytes = self.live_bytes - old + new;
        self.peak_bytes = @max(self.peak_bytes, self.live_bytes);
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawAlloc(len, alignment, ra) orelse return null;
        self.allocs += 1;
        self.grow(0, len);
        return p;
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        if (!self.child.rawResize(mem, alignment, new_len, ra)) return false;
        self.grow(mem.len, new_len);
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        const p = self.child.rawRemap(mem, alignment, new_len, ra) orelse return null;
        self.grow(mem.len, new_len);
        return p;
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: Alignment, ra: usize) void {
        const self: *CountingAllocator = @ptrCast(@alignCast(ctx));
        self.child.rawFree(mem, alignment, ra);
        self.frees += 1;
        self.live_bytes -= mem.len;
    }
};

test "CountingAllocator wraps any allocator" {
    var counting: CountingAllocator = .{ .child = testing.allocator };
    const a = counting.allocator();

    var list: std.ArrayList(u32) = .empty;
    for (0..1000) |i| try list.append(a, @intCast(i));
    try testing.expect(counting.peak_bytes >= 1000 * @sizeOf(u32));
    list.deinit(a);

    try testing.expectEqual(@as(usize, 0), counting.live_bytes);
    try testing.expectEqual(counting.allocs, counting.frees);
}

// ---------------------------------------------------------------------------
// 7. A custom allocator: bump allocation inside an mmap'd region.
// ---------------------------------------------------------------------------

/// The same shape as the course's `sys.Region`.
const Region = []align(std.heap.page_size_min) u8;

const RegionBump = struct {
    region: Region,
    end: usize = 0,

    pub fn allocator(self: *RegionBump) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }

    fn isLast(self: *RegionBump, mem: []u8) bool {
        return mem.ptr + mem.len == self.region.ptr + self.end;
    }

    fn alloc(ctx: *anyopaque, len: usize, alignment: Alignment, ra: usize) ?[*]u8 {
        _ = ra;
        const self: *RegionBump = @ptrCast(@alignCast(ctx));
        const base = @intFromPtr(self.region.ptr);
        const start = alignment.forward(base + self.end) - base;
        if (start + len > self.region.len) return null;
        self.end = start + len;
        return self.region.ptr + start;
    }
    fn resize(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) bool {
        _ = alignment;
        _ = ra;
        const self: *RegionBump = @ptrCast(@alignCast(ctx));
        if (!self.isLast(mem)) return new_len <= mem.len; // shrink in place is always fine
        const start = @intFromPtr(mem.ptr) - @intFromPtr(self.region.ptr);
        if (start + new_len > self.region.len) return false;
        self.end = start + new_len;
        return true;
    }
    fn remap(ctx: *anyopaque, mem: []u8, alignment: Alignment, new_len: usize, ra: usize) ?[*]u8 {
        return if (resize(ctx, mem, alignment, new_len, ra)) mem.ptr else null;
    }
    fn free(ctx: *anyopaque, mem: []u8, alignment: Alignment, ra: usize) void {
        _ = alignment;
        _ = ra;
        const self: *RegionBump = @ptrCast(@alignCast(ctx));
        if (self.isLast(mem)) self.end -= mem.len; // only the top of the stack comes back
    }
};

test "RegionBump: an allocator over mmap'd pages" {
    const len = 4 * std.heap.pageSize();
    const region: Region = try std.posix.mmap(
        null,
        len,
        .{ .READ = true, .WRITE = true },
        .{ .TYPE = .PRIVATE, .ANONYMOUS = true },
        -1,
        0,
    );
    defer std.posix.munmap(region);

    var bump: RegionBump = .{ .region = region };
    const a = bump.allocator();

    const header = try a.create(u32);
    header.* = 0xC0FFEE;
    const block = try a.alignedAlloc(u8, .fromByteUnits(4096), 4096);
    try testing.expect(std.mem.isAligned(@intFromPtr(block.ptr), 4096));
    try testing.expect(@intFromPtr(block.ptr) >= @intFromPtr(region.ptr));
    try testing.expect(@intFromPtr(block.ptr) + block.len <= @intFromPtr(region.ptr) + region.len);

    // ArrayList growth goes through remap/resize: it grows in place at the top.
    var list: std.ArrayList(u8) = .empty;
    try list.appendSlice(a, "abc");
    try list.appendSlice(a, "defghijklmnop");
    try testing.expectEqualStrings("abcdefghijklmnop", list.items);

    try testing.expectError(error.OutOfMemory, a.alloc(u8, len));
}
