//! Compact, read-only neighborhood lists from the same spatial snapshot.
//! Count and fill are parallel. The prefix sum and all allocation happen
//! on the caller. No worker appends to shared storage.
const std = @import("std");
const spatial = @import("spatial.zig");
const jobs = @import("jobs.zig");
const t = std.testing;

const Work = struct {
    source: *const spatial.Index,
    queries: []const spatial.Circle,
    offsets: []usize,
    ids: []u32 = &.{},

    fn measure(self: *const Work, _: usize, first: usize, end: usize) void {
        for (first..end) |i| {
            self.offsets[i + 1] = self.source.count(self.queries[i]) catch unreachable;
        }
    }

    fn fill(self: *const Work, _: usize, first: usize, end: usize) void {
        for (first..end) |i| {
            const dest = self.ids[self.offsets[i]..self.offsets[i + 1]];
            if (dest.len == 0) continue;
            const used = self.source.collect(self.queries[i], dest) catch unreachable;
            std.debug.assert(used.len == dest.len);
        }
    }
};

pub const Neighborhoods = struct {
    allocator: std.mem.Allocator,
    offsets: std.ArrayList(usize) = .empty,
    ids: std.ArrayList(u32) = .empty,
    revision: u64 = 0,

    pub fn deinit(self: *Neighborhoods) void {
        self.ids.deinit(self.allocator);
        self.offsets.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Neighborhoods) usize {
        return self.offsets.items.len -| 1;
    }

    pub fn matches(self: *const Neighborhoods) usize {
        return self.ids.items.len;
    }

    /// Returned IDs borrow only this collection. A later rebuild of the
    /// source index cannot change them. Their meaning belongs to the host.
    pub fn get(self: *const Neighborhoods, i: usize) ![]const u32 {
        if (i >= self.count()) return error.InvalidQueryIndex;
        const offsets = self.offsets.items;
        return self.ids.items[offsets[i]..offsets[i + 1]];
    }

    /// max_matches bounds the sum of all list lengths. A failed call leaves
    /// no published lists. The input must stay unchanged until return.
    pub fn rebuild(self: *Neighborhoods, io: std.Io, workers: usize, source: *const spatial.Index, queries: []const spatial.Circle, max_matches: usize) !void {
        self.ids.clearRetainingCapacity();
        self.offsets.clearRetainingCapacity();
        errdefer {
            self.ids.clearRetainingCapacity();
            self.offsets.clearRetainingCapacity();
        }
        _ = try jobs.laneCount(workers, queries.len);
        for (queries) |q| try q.validate();
        self.revision = source.revision;
        if (queries.len == 0) return;
        try self.offsets.resize(self.allocator, queries.len + 1);
        const offsets = self.offsets.items;
        offsets[0] = 0;
        var work = Work{ .source = source, .queries = queries, .offsets = offsets };
        try jobs.each(io, workers, queries.len, &work, Work.measure);
        for (0..queries.len) |i| {
            if (offsets[i + 1] > max_matches - offsets[i]) return error.TooManyMatches;
            offsets[i + 1] += offsets[i];
        }
        const total = offsets[queries.len];
        if (total == 0) return;
        try self.ids.ensureTotalCapacityPrecise(self.allocator, total);
        self.ids.items.len = total;
        work.ids = self.ids.items;
        try jobs.each(io, workers, queries.len, &work, Work.fill);
    }
};

test "all, none, excluded ids, duplicate positions and deterministic nearest ties" {
    var index = try spatial.Index.init(t.allocator, 4, 4, 3);
    defer index.deinit();
    try index.rebuild(&.{
        .{ .id = 7, .x = 2, .z = 3, .flags = 3 },
        .{ .id = 3, .x = 8, .z = 3, .flags = 3 },
        .{ .id = 2, .x = 5, .z = 3, .flags = 1 },
        .{ .id = 4, .x = 5, .z = 3, .flags = 7 },
        .{ .id = 5, .x = 5, .z = 3, .flags = 3 },
    });
    var q = spatial.Circle{ .x = 5, .z = 3, .radius = 3, .filter = .{ .required = 3, .rejected = 4, .exclude = 5 } };
    var ids: [2]u32 = undefined;
    try t.expectEqual(2, try index.count(q));
    try t.expectEqualSlices(u32, &.{ 7, 3 }, try index.collect(q, &ids));
    const found = (try index.nearest(q)).?;
    try t.expectEqual(3, found.entry.id);
    try t.expectEqual(9, found.distance_squared);
    try t.expectError(error.NoSpaceLeft, index.collect(q, ids[0..1]));
    q.filter.rejected = 1;
    try t.expect(try index.nearest(q) == null);
    try t.expectEqual(0, try index.count(q));
    q.filter = .{};
    q.radius = 0;
    try t.expectEqual(3, try index.count(q));
    try t.expectEqual(2, (try index.nearest(q)).?.entry.id);
    q.x = std.math.nan(f32);
    try t.expectError(error.InvalidQuery, index.nearest(q));
}

test "parallel filtered neighborhoods and nearest entries match exhaustive search" {
    var idx = try spatial.Index.init(t.allocator, 11, 17, 4.5);
    defer idx.deinit();
    var entries: [607]spatial.Entry = undefined;
    var queries: [entries.len]spatial.Circle = undefined;
    for (&entries, &queries, 0..) |*e, *q, i| {
        var r = @import("rng.zig").at(823, i, 4, 3);
        e.* = .{ .id = @intCast(i), .x = @floatCast(r.range(-7, 64)), .z = @floatCast(r.range(-5, 84)), .flags = @truncate(r.next()) };
        q.* = .{ .x = e.x, .z = e.z, .radius = @floatCast(r.range(0, 18)), .filter = .{
            .required = @intCast(i % 4),
            .rejected = if (i % 5 == 0) 0 else 8,
            .exclude = e.id,
        } };
    }
    try idx.rebuild(&entries);
    var a = Neighborhoods{ .allocator = t.allocator };
    defer a.deinit();
    var b = Neighborhoods{ .allocator = t.allocator };
    defer b.deinit();
    try a.rebuild(t.io, 1, &idx, &queries, 100_000);
    try b.rebuild(t.io, 4, &idx, &queries, a.matches());
    try t.expectEqual(queries.len, a.count());
    try t.expectEqual(a.matches(), b.matches());
    try t.expectEqualSlices(usize, a.offsets.items, b.offsets.items);
    try t.expectEqualSlices(u32, a.ids.items, b.ids.items);
    for (queries, 0..) |q, i| {
        const list = try a.get(i);
        var used: usize = 0;
        var nearest: ?u32 = null;
        var best: f64 = @as(f64, q.radius) * q.radius;
        for (idx.entries.items) |e| {
            const dx = @as(f64, e.x) - q.x;
            const dz = @as(f64, e.z) - q.z;
            const distance = dx * dx + dz * dz;
            if (e.id == q.filter.exclude or e.flags & q.filter.required != q.filter.required or e.flags & q.filter.rejected != 0 or
                distance > @as(f64, q.radius) * q.radius) continue;
            try t.expect(used < list.len);
            try t.expectEqual(e.id, list[used]);
            used += 1;
            if (distance < best or (distance == best and e.id < (nearest orelse std.math.maxInt(u32)))) {
                nearest = e.id;
                best = distance;
            }
        }
        try t.expectEqual(used, list.len);
        const actual = try idx.nearest(q);
        try t.expectEqual(nearest, if (actual) |m| m.entry.id else null);
    }
    const rev = idx.revision;
    try t.expectError(error.TooManyMatches, b.rebuild(t.io, 2, &idx, &queries, a.matches() - 1));
    try t.expectEqual(0, b.count());
    try t.expectEqual(0, b.matches());
    try t.expectError(error.InvalidQueryIndex, b.get(0));
    try idx.rebuild(&.{});
    try t.expectEqual(rev, a.revision);
    try t.expect(idx.revision != a.revision);
    try t.expect(a.matches() > 0);
    try b.rebuild(t.io, 2, &idx, &queries, 0);
    try t.expectEqual(0, (try b.get(0)).len);
    queries[3].radius = -1;
    try t.expectError(error.InvalidQuery, b.rebuild(t.io, 2, &idx, &queries, 1));
    try t.expectEqual(0, b.count());
}

fn allocate(a: std.mem.Allocator) !void {
    var idx = try spatial.Index.init(a, 2, 3, 10);
    defer idx.deinit();
    try idx.rebuild(&.{.{ .x = 5, .z = 3, .id = 73 }});
    var lists: Neighborhoods = .{ .allocator = a };
    defer lists.deinit();
    try lists.rebuild(t.io, 1, &idx, &.{.{ .x = 0, .z = 0, .radius = 8 }}, 1);
    try t.expectEqualSlices(u32, &.{73}, try lists.get(0));
}

test "failed neighborhood allocations are released" {
    try t.checkAllAllocationFailures(t.allocator, allocate, .{});
}

test "all flag bits and the maximum id are available to applications" {
    const max = std.math.maxInt(u32);
    var index = try spatial.Index.init(t.allocator, 1, 1, 8);
    defer index.deinit();
    try index.rebuild(&.{
        .{ .id = max, .x = 7, .z = 2, .flags = max },
        .{ .id = max, .x = 7, .z = 2, .flags = 1 << 31 },
    });
    var q = spatial.Circle{ .x = 5, .z = 2, .radius = 2, .filter = .{ .required = 1 << 31 } };
    var ids: [2]u32 = undefined;
    try t.expectEqualSlices(u32, &.{ max, max }, try index.collect(q, &ids));
    try t.expectEqual(2, try index.count(q));
    q.filter.rejected = 1;
    try t.expectEqualSlices(u32, &.{max}, try index.collect(q, &ids));
    try t.expectEqual(1, try index.count(q));
    q.filter.exclude = max;
    try t.expectEqual(0, try index.count(q));
    try t.expect(try index.nearest(q) == null);
    const rev = index.revision;
    try t.expectError(error.InvalidPosition, index.rebuild(&.{.{ .x = std.math.inf(f32), .z = 0, .id = 7 }}));
    try t.expectEqual(rev, index.revision);
}
