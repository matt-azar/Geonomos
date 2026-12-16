//! Allocator-owned row-major storage. Pass owners by pointer after initialization.
const std = @import("std");

pub fn Grid(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        width: usize,
        height: usize,
        cells: []T,

        pub fn init(allocator: std.mem.Allocator, width: usize, height: usize, fill: T) !Self {
            if (width == 0 or height == 0) return error.InvalidSize;
            const count = try std.math.mul(usize, width, height);
            const cells = try allocator.alloc(T, count);
            @memset(cells, fill);
            return .{ .allocator = allocator, .width = width, .height = height, .cells = cells };
        }

        /// Independent copy of the cells. Pointer elements retain their targets.
        pub fn clone(self: *const Self, allocator: std.mem.Allocator) !Self {
            return .{
                .allocator = allocator,
                .width = self.width,
                .height = self.height,
                .cells = try allocator.dupe(T, self.cells),
            };
        }

        pub fn deinit(self: *Self) void {
            self.allocator.free(self.cells);
            self.* = undefined;
        }

        pub fn index(self: *const Self, x: usize, z: usize) ?usize {
            if (x >= self.width or z >= self.height) return null;
            return z * self.width + x;
        }

        /// Preserve the overlapping rectangle. Failure leaves the grid intact.
        /// Successful size changes invalidate all borrowed slices.
        pub fn resize(self: *Self, width: usize, height: usize, fill: T) !void {
            if (width == self.width and height == self.height) return;
            const next = try Self.init(self.allocator, width, height, fill);
            const count = @min(width, self.width);
            for (0..@min(height, self.height)) |z| {
                @memcpy(next.cells[z * width ..][0..count], self.cells[z * self.width ..][0..count]);
            }
            self.deinit();
            self.* = next;
        }
    };
}

test "resizing changes row stride, preserves overlap, and fails atomically" {
    var memory: [32]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&memory);
    var grid = try Grid(u8).init(fixed.allocator(), 2, 3, 0);
    defer grid.deinit();
    grid.cells[grid.index(1, 1).?] = 7;
    try grid.resize(3, 2, 1);
    try std.testing.expectEqualSlices(u8, &.{ 0, 0, 1, 0, 7, 1 }, grid.cells);
    try std.testing.expectError(error.OutOfMemory, grid.resize(9, 9, 0));
    try std.testing.expectError(error.Overflow, grid.resize(std.math.maxInt(usize), 2, 0));
    try std.testing.expectError(error.InvalidSize, grid.resize(0, 2, 0));
    try std.testing.expectEqual(7, grid.cells[4]);
    try std.testing.expect(grid.index(3, 0) == null);
}
