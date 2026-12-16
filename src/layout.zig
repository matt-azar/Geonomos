//! Building footprints, connected strokes and reversible grid edits.
//! A host can validate cost, ownership and access before committing a plan.
const std = @import("std");
const t = std.testing;

pub const Point = struct {
    x: u16,
    z: u16,
    pub fn index(p: Point, width: usize) usize {
        return @as(usize, p.z) * width + p.x;
    }
};

/// Inclusive endpoints. Visits exactly one new cardinal neighbor per step.
/// Break exact corner ties in opposite orders on the reverse traversal.
pub const Stroke = struct {
    current: Point,
    end: Point,
    dx: u64,
    dz: u64,
    walked_x: u64 = 0,
    walked_z: u64 = 0,
    done: bool = false,

    pub fn init(a: Point, b: Point) Stroke {
        return .{ .current = a, .end = b, .dx = @max(a.x, b.x) - @min(a.x, b.x), .dz = @max(a.z, b.z) - @min(a.z, b.z) };
    }

    pub fn next(self: *Stroke) ?Point {
        if (self.done) return null;
        const p = self.current;
        if (p.x == self.end.x and p.z == self.end.z) {
            self.done = true;
            return p;
        }
        const tx = (1 + 2 * self.walked_x) * self.dz;
        const tz = (1 + 2 * self.walked_z) * self.dx;
        if (tx < tz or (tx == tz and p.x < self.end.x)) {
            if (p.x < self.end.x) self.current.x += 1 else self.current.x -= 1;
            self.walked_x += 1;
        } else {
            if (p.z < self.end.z) self.current.z += 1 else self.current.z -= 1;
            self.walked_z += 1;
        }
        return p;
    }
};

pub const Footprint = struct {
    origin: Point,
    width: u16,
    depth: u16,
    cursor: usize = 0,

    pub fn init(origin: Point, width: u16, depth: u16, map_width: u16, map_depth: u16) !Footprint {
        if (width == 0 or depth == 0) return error.EmptyFootprint;
        if (width > map_width -| origin.x or depth > map_depth -| origin.z) return error.OutOfBounds;
        return .{ .origin = origin, .width = width, .depth = depth };
    }

    pub fn next(self: *Footprint) ?Point {
        if (self.cursor >= @as(usize, self.width) * self.depth) return null;
        const i = self.cursor;
        self.cursor += 1;
        return .{ .x = self.origin.x + @as(u16, @intCast(i % self.width)), .z = self.origin.z + @as(u16, @intCast(i / self.width)) };
    }
};

/// An owned, sparse change set against a single layer of value types. Each
/// index has one original value and one proposed value, even on retracing.
pub fn Plan(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Change = struct { index: usize, before: T, after: T };
        allocator: std.mem.Allocator,
        list: std.ArrayList(Change) = .empty,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.list.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn clear(self: *Self) void {
            self.list.clearRetainingCapacity();
        }

        pub fn changes(self: *const Self) []const Change {
            return self.list.items;
        }

        fn lowerBound(self: *const Self, index: usize) usize {
            var low: usize = 0;
            var high = self.list.items.len;
            while (low < high) {
                const mid = low + (high - low) / 2;
                if (self.list.items[mid].index < index) low = mid + 1 else high = mid;
            }
            return low;
        }

        pub fn set(self: *Self, source: []const T, index: usize, value: T) !void {
            if (index >= source.len) return error.OutOfBounds;
            const pos = self.lowerBound(index);
            if (pos < self.list.items.len and self.list.items[pos].index == index) {
                const existing = &self.list.items[pos];
                if (!std.meta.eql(existing.before, source[index])) return error.Conflict;
                if (std.meta.eql(existing.before, value)) {
                    _ = self.list.orderedRemove(pos);
                } else existing.after = value;
                return;
            }
            if (!std.meta.eql(source[index], value)) {
                try self.list.insert(self.allocator, pos, .{ .index = index, .before = source[index], .after = value });
            }
        }

        /// Validate every affected cell before writing any. The layer must
        /// have the same coordinate system as the one used to stage the edit.
        pub fn apply(self: *const Self, dest: []T, direction: enum { forward, reverse }) !void {
            for (self.changes()) |c| {
                if (c.index >= dest.len) return error.OutOfBounds;
                const expected = if (direction == .forward) c.before else c.after;
                if (!std.meta.eql(dest[c.index], expected)) return error.Conflict;
            }
            for (self.changes()) |c| dest[c.index] = if (direction == .forward) c.after else c.before;
        }
    };
}

test "every stroke is four-connected, symmetric and has no duplicates" {
    var points: [33]Point = undefined;
    const a = Point{ .x = 8, .z = 8 };
    for (0..17) |z| for (0..17) |x| {
        const b = Point{ .x = @intCast(x), .z = @intCast(z) };
        var line = Stroke.init(a, b);
        var count: usize = 0;
        while (line.next()) |point| {
            if (count != 0) {
                const delta = Stroke.init(points[count - 1], point);
                try t.expectEqual(1, delta.dx + delta.dz);
            }
            points[count] = point;
            count += 1;
        }
        try t.expectEqual(line.dx + line.dz + 1, count);
        var reverse = Stroke.init(b, a);
        while (reverse.next()) |point| {
            count -= 1;
            try t.expectEqualDeep(points[count], point);
        }
        try t.expectEqual(0, count);
    };
}

test "stage, amend, cancel, apply, reject stale undo and redo" {
    var layer: [20]u8 = @splat(0);
    const origin = Point{ .x = 3, .z = 2 };
    try t.expectError(error.OutOfBounds, Footprint.init(origin, 3, 2, 5, 4));
    var footprint = try Footprint.init(origin, 2, 2, 5, 4);
    var plan = Plan(u8).init(t.allocator);
    defer plan.deinit();
    while (footprint.next()) |cell| try plan.set(&layer, cell.index(5), 1);
    try plan.set(&layer, 14, 2);
    try plan.set(&layer, 13, 0);
    try t.expectEqual(3, plan.changes().len);
    try plan.apply(&layer, .forward);
    try t.expectEqual(2, layer[14]);
    layer[19] = 9;
    try t.expectError(error.Conflict, plan.apply(&layer, .reverse));
    try t.expectEqual(1, layer[18]);
    layer[19] = 1;
    try plan.apply(&layer, .reverse);
    try t.expectEqualSlices(u8, &@as([20]u8, @splat(0)), &layer);
    try plan.apply(&layer, .forward);
    try t.expectEqual(1, layer[19]);
}
