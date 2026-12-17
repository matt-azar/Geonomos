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

/// Flat, fixed-width rows for simulation kernels that address entities by
/// physical slot. Removing a row never relocates another. Unlike entity.Pool,
/// a recycled index alone cannot distinguish two lifetimes. Use generational
/// handles for references that survive removal. T must be safe to copy.
pub fn Rows(comptime T: type) type {
    return struct {
        const Self = @This();
        allocator: std.mem.Allocator,
        width: usize,
        fill: T,
        data: []T = &.{},
        occupied: []u8 = &.{},
        used: usize = 0,
        first_possible: usize = 0,

        pub fn init(a: std.mem.Allocator, width: usize, fill: T) !Self {
            if (width == 0) return error.InvalidSize;
            return .{ .allocator = a, .width = width, .fill = fill };
        }

        pub fn deinit(self: *Self) void {
            self.clear();
            self.* = undefined;
        }

        /// Release all storage. Retain the row definition.
        pub fn clear(self: *Self) void {
            self.allocator.free(self.data);
            self.allocator.free(self.occupied);
            self.data = &.{};
            self.occupied = &.{};
            self.first_possible = 0;
            self.used = 0;
        }

        pub fn capacity(self: *const Self) usize {
            return self.occupied.len;
        }

        /// Structural growth invalidates all borrows. Both allocations
        /// complete before either original buffer is released.
        pub fn reserve(self: *Self, n: usize) !void {
            const prior = self.capacity();
            if (n <= prior) return;
            const len = try std.math.mul(usize, n, self.width);
            const data = try self.allocator.alloc(T, len);
            errdefer self.allocator.free(data);
            const mask = try self.allocator.alloc(u8, n);
            @memcpy(mask[0..prior], self.occupied);
            @memset(mask[prior..], 0);
            @memcpy(data[0..self.data.len], self.data);
            @memset(data[self.data.len..], self.fill);
            self.allocator.free(self.data);
            self.allocator.free(self.occupied);
            self.data = data;
            self.occupied = mask;
        }

        /// Allocate the lowest available slot and wipe its previous contents.
        pub fn add(self: *Self) !usize {
            const old = self.capacity();
            const id = std.mem.indexOfScalarPos(u8, self.occupied, self.first_possible, 0) orelse blk: {
                try self.reserve(if (old == 0) @import("jobs.zig").chunk_size else try std.math.mul(usize, old, 2));
                break :blk old;
            };
            self.occupied[id] = 1;
            self.first_possible = id + 1;
            self.used += 1;
            @memset(self.row(id).?, self.fill);
            return id;
        }

        pub fn remove(self: *Self, id: usize) bool {
            if (!self.isLive(id)) return false;
            self.occupied[id] = 0;
            self.first_possible = @min(self.first_possible, id);
            self.used -= 1;
            return true;
        }

        pub fn isLive(self: *const Self, id: usize) bool {
            return id < self.capacity() and self.occupied[id] != 0;
        }

        pub fn row(self: *Self, id: usize) ?[]T {
            if (!self.isLive(id)) return null;
            return self.data[id * self.width ..][0..self.width];
        }

        /// Borrow the complete, row-major kernel input. Use taken() to
        /// skip holes, which can still contain data from a previous lifetime.
        pub fn all(self: *Self) []T {
            return self.data;
        }
        pub fn taken(self: *const Self) []const u8 {
            return self.occupied;
        }
    };
}

test "physical rows preserve holes, wipe recycled slots and grow in chunk order" {
    const t = std.testing;
    var rows = try Rows(i32).init(t.allocator, 3, -7);
    defer rows.deinit();
    for (0..513) |i| {
        try t.expectEqual(i, try rows.add());
        rows.row(i).?[1] = @intCast(i);
    }
    try t.expectEqual(1024, rows.capacity());
    for ([_]usize{ 500, 4, 63, 260 }) |i| {
        try t.expect(rows.remove(i));
        try t.expect(!rows.remove(i));
        try t.expect(rows.row(i) == null);
    }
    try t.expectEqual(0, rows.taken()[63]);
    try t.expectEqual(261, rows.all()[3 * 261 + 1]);
    for ([_]usize{ 4, 63, 260, 500, 513 }) |i| {
        try t.expectEqual(i, try rows.add());
        try t.expectEqualSlices(i32, &.{ -7, -7, -7 }, rows.row(i).?);
    }
    try t.expectEqual(514, rows.used);
    rows.clear();
    try t.expectEqual(0, try rows.add());
}

test "failure to grow the live mask preserves storage and slot identity" {
    const t = std.testing;
    var buf: [14]u8 = undefined;
    var memory = std.heap.FixedBufferAllocator.init(&buf);
    var rows = try Rows(u8).init(memory.allocator(), 4, 0);
    defer rows.deinit();
    try rows.reserve(1);
    _ = try rows.add();
    rows.row(0).?[2] = 6;
    try t.expectError(error.OutOfMemory, rows.add());
    try t.expectEqual(6, rows.row(0).?[2]);
    try t.expectEqual(1, rows.used);
    try t.expectError(error.Overflow, rows.reserve(std.math.maxInt(usize)));
}
