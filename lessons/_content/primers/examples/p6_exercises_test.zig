// p6_exercises_test.zig: answer to the "Try it" exercise of the allocators primer.
// Run: zig test p6_exercises_test.zig
const std = @import("std");
const Allocator = std.mem.Allocator;
const Alignment = std.mem.Alignment;
const testing = std.testing;

/// Exercise 1: an allocator that fails the Nth allocation (0-based) and
/// forwards everything else. std.testing.FailingAllocator is the grown-up version.
const FailAfter = struct {
    child: Allocator,
    fail_index: usize,
    count: usize = 0,

    pub fn allocator(self: *FailAfter) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = alloc,
            .resize = resize,
            .remap = remap,
            .free = free,
        } };
    }
    fn alloc(ctx: *anyopaque, len: usize, a: Alignment, ra: usize) ?[*]u8 {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        defer self.count += 1;
        if (self.count == self.fail_index) return null;
        return self.child.rawAlloc(len, a, ra);
    }
    fn resize(ctx: *anyopaque, m: []u8, a: Alignment, n: usize, ra: usize) bool {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        return self.child.rawResize(m, a, n, ra);
    }
    fn remap(ctx: *anyopaque, m: []u8, a: Alignment, n: usize, ra: usize) ?[*]u8 {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        return self.child.rawRemap(m, a, n, ra);
    }
    fn free(ctx: *anyopaque, m: []u8, a: Alignment, ra: usize) void {
        const self: *FailAfter = @ptrCast(@alignCast(ctx));
        self.child.rawFree(m, a, ra);
    }
};

fn twoBuffers(gpa: Allocator) ![2][]u8 {
    const a = try gpa.alloc(u8, 16);
    errdefer gpa.free(a);
    const b = try gpa.alloc(u8, 16);
    return .{ a, b };
}

test "exercise 1: FailAfter exercises the errdefer path" {
    var fa: FailAfter = .{ .child = testing.allocator, .fail_index = 1 };
    try testing.expectError(error.OutOfMemory, twoBuffers(fa.allocator()));
    // No leak report from testing.allocator: the errdefer freed `a`.
}
