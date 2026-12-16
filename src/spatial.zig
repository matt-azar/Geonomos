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

    /// Contiguous spans covering all buckets touched by the query bounds.
    /// No radial filtering. Borrowed until the next rebuild or deinit.
    pub fn candidates(self: *const Index, x: f32, z: f32, radius: f32) !Candidates {
        if (!std.math.isFinite(x) or !std.math.isFinite(z) or !std.math.isFinite(radius) or radius < 0)
            return error.InvalidQuery;
        const width = self.buckets.width;
        const left = self.axis(x - radius, width);
        const right = self.axis(x + radius, width);
        const top = self.axis(z - radius, self.buckets.height);
        const bottom = self.axis(z + radius, self.buckets.height);
        return .{
            .index = self,
            .first = top * width + left,
            .last = bottom * width + left,
            .span = right - left,
        };
    }

    /// Collect matching IDs into caller storage. A full-size buffer makes
    /// repeated dense queries allocation-free. The prefix is scratch on error.
    pub fn gather(self: *const Index, x: f32, z: f32, radius: f32, ids: []u32) ![]const u32 {
        var bounds = try self.candidates(x, z, radius);
        const r2 = @as(f64, radius) * radius;
        var count: usize = 0;
        while (bounds.nextRow()) |row| {
            for (row) |e| {
                const dx = @as(f64, e.x) - x;
                const dz = @as(f64, e.z) - z;
                const inside = dx * dx + dz * dz <= r2;
                if (count == ids.len) {
                    if (inside) return error.NoSpaceLeft;
                    continue;
                }
                // Only matching entries advance the output cursor.
                ids[count] = e.id;
                count += @intFromBool(inside);
            }
        }
        return ids[0..count];
    }

    /// Inclusive circle. Results are ordered by bucket row, column and input order.
    pub fn near(self: *const Index, x: f32, z: f32, radius: f32) !Query {
        return .{
            .bounds = try self.candidates(x, z, radius),
            .x = x,
            .z = z,
            .radius_squared = @as(f64, radius) * radius,
        };
    }
};

pub const Candidates = struct {
    index: *const Index,
    first: usize,
    last: usize,
    span: usize,

    /// One contiguous slice per nonempty bucket row. Useful when a host has
    /// its own distance, field-of-view or category filtering rules.
    pub inline fn nextRow(self: *Candidates) ?[]const Entry {
        const bins = self.index.buckets;
        while (self.first <= self.last) {
            const start = bins.cells[self.first].first;
            const end = bins.cells[self.first + self.span].end;
            self.first += bins.width;
            if (start < end) return self.index.entries.items[start..end];
        }
        return null;
    }
};

pub const Query = struct {
    bounds: Candidates,
    x: f64,
    z: f64,
    radius_squared: f64,
    row: []const Entry = &.{},

    pub inline fn next(self: *Query) ?Entry {
        while (true) {
            while (self.row.len != 0) {
                const e = self.row[0];
                self.row = self.row[1..];
                const dx = @as(f64, e.x) - self.x;
                const dz = @as(f64, e.z) - self.z;
                if (dx * dx + dz * dz <= self.radius_squared) return e;
            }
            self.row = self.bounds.nextRow() orelse return null;
        }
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

test "row spans and exact membership agree with a brute force reference" {
    const t = std.testing;
    var index = try Index.init(t.allocator, 9, 7, 3.75);
    defer index.deinit();
    var items: [511]Entry = undefined;
    for (&items, 0..) |*entry, id| {
        var r = @import("rng.zig").at(42, id, 1, 1);
        entry.* = .{ .x = @floatCast(r.range(-5, 37)), .z = @floatCast(r.range(-8, 32)), .id = @intCast(id) };
    }
    try index.rebuild(&items);
    for (items[0..100], 0..) |center, k| {
        const radius = @as(f32, @floatFromInt(k)) / 7;
        var query = try index.near(center.x, center.z, radius);
        var ids: [511]u32 = undefined;
        const hits = try index.gather(center.x, center.z, radius, &ids);
        var seen: usize = 0;
        for (index.entries.items) |entry| {
            const dx = @as(f64, entry.x) - center.x;
            const dz = @as(f64, entry.z) - center.z;
            if (dx * dx + dz * dz <= @as(f64, radius) * radius) {
                try t.expectEqual(entry.id, (query.next() orelse return error.MissingNeighbor).id);
                try t.expectEqual(entry.id, hits[seen]);
                seen += 1;
            }
        }
        try t.expect(query.next() == null);
        try t.expectEqual(seen, hits.len);
        try t.expectError(error.NoSpaceLeft, index.gather(center.x, center.z, radius, ids[0 .. seen - 1]));
    }
    try t.expectError(error.InvalidQuery, index.near(0, 0, -1));
}
