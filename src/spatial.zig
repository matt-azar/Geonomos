//! A read-only snapshot between rebuilds. Buckets and entries have stable order.
const std = @import("std");
const Grid = @import("storage.zig").Grid;

pub const Entry = struct { id: u32, x: f32, z: f32, flags: u32 = 0 };
const Bucket = struct { first: usize = 0, end: usize = 0 };
pub const Index = struct {
    buckets: Grid(Bucket),
    size: f32,
    entries: std.ArrayList(Entry) = .empty,

    /// Width and depth count buckets. Outlying entries use the edge buckets.
    pub fn init(allocator: std.mem.Allocator, width: usize, depth: usize, size: f32) !Index {
        if (!std.math.isFinite(size) or size <= 0) return error.InvalidBucketSize;
        return .{ .buckets = try Grid(Bucket).init(allocator, width, depth, .{}), .size = size };
    }

    pub fn deinit(self: *Index) void {
        self.entries.deinit(self.buckets.allocator);
        self.buckets.deinit();
    }

    fn axis(self: *const Index, value: f32, limit: usize) usize {
        const pos = value / self.size;
        if (!(pos > 0)) return 0;
        if (pos >= @as(f32, @floatFromInt(limit))) return limit - 1;
        return @intFromFloat(pos);
    }

    fn bucket(self: *const Index, e: Entry) usize {
        return self.axis(e.z, self.buckets.height) * self.buckets.width + self.axis(e.x, self.buckets.width);
    }

    /// Input must not alias entries. Failure preserves the previous snapshot.
    pub fn rebuild(self: *Index, input: []const Entry) !void {
        for (input) |e| if (!std.math.isFinite(e.x) or !std.math.isFinite(e.z)) return error.InvalidPosition;
        try self.entries.resize(self.buckets.allocator, input.len);
        const bins = self.buckets.cells;
        @memset(bins, .{});
        for (input) |e| bins[self.bucket(e)].end += 1;
        var cursor: usize = 0;
        for (bins) |*bin| {
            const count = bin.end;
            bin.* = .{ .first = cursor, .end = cursor };
            cursor += count;
        }
        for (input) |e| {
            const bin = &bins[self.bucket(e)];
            self.entries.items[bin.end] = e;
            bin.end += 1;
        }
    }

    /// Inclusive circle. Results are ordered by bucket row, column and input order.
    pub fn near(self: *const Index, x: f32, z: f32, radius: f32) !Query {
        if (!std.math.isFinite(x) or !std.math.isFinite(z) or !std.math.isFinite(radius) or radius < 0) return error.InvalidQuery;
        const left = self.axis(x - radius, self.buckets.width);
        const top = self.axis(z - radius, self.buckets.height);
        const first = top * self.buckets.width + left;
        return .{
            .index = self,
            .x = x,
            .z = z,
            .radius_squared = @as(f64, radius) * radius,
            .left = left,
            .right = self.axis(x + radius, self.buckets.width),
            .bottom = self.axis(z + radius, self.buckets.height),
            .column = left,
            .row = top,
            .cursor = self.buckets.cells[first].first,
        };
    }
};

pub const Query = struct {
    index: *const Index,
    x: f32,
    z: f32,
    radius_squared: f64,
    left: usize,
    right: usize,
    bottom: usize,
    column: usize,
    row: usize,
    cursor: usize,

    pub fn next(self: *Query) ?Entry {
        const bins = self.index.buckets;
        while (self.row <= self.bottom) {
            const end = bins.cells[self.row * bins.width + self.column].end;
            while (self.cursor < end) {
                const e = self.index.entries.items[self.cursor];
                self.cursor += 1;
                const dx = @as(f64, e.x) - self.x;
                const dz = @as(f64, e.z) - self.z;
                if (dx * dx + dz * dz <= self.radius_squared) return e;
            }
            if (self.column == self.right) {
                self.row += 1;
                self.column = self.left;
                if (self.row <= self.bottom) self.cursor = bins.cells[self.row * bins.width + self.left].first;
            } else self.column += 1;
        }
        return null;
    }
};

test "stable order, exact radius, outliers and rebuilds" {
    var index = try Index.init(std.testing.allocator, 3, 2, 10);
    defer index.deinit();
    try index.rebuild(&.{
        .{ .id = 4, .x = 11, .z = 1 }, .{ .id = 1, .x = 9, .z = 1 },
        .{ .id = 2, .x = 8, .z = 1 },  .{ .id = 5, .x = 8, .z = 3 },
        .{ .id = 6, .x = -9, .z = 1 },
    });
    try std.testing.expectError(error.InvalidPosition, index.rebuild(&.{.{ .id = 0, .x = std.math.nan(f32), .z = 0 }}));
    var it = try index.near(10, 1, 2);
    for ([_]u32{ 1, 2, 4 }) |id| try std.testing.expectEqual(id, it.next().?.id);
    try std.testing.expect(it.next() == null);
    var outside = try index.near(-9, 1, 0);
    try std.testing.expectEqual(6, outside.next().?.id);
    try index.rebuild(&.{});
    var empty = try index.near(1, 1, 100);
    try std.testing.expect(empty.next() == null);
}
