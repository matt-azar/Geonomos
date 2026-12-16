//! Eight-way A* on an editable grid. One scratch object per concurrent search.
const std = @import("std");
const network = @import("network.zig");
pub const Map = network.Map;
pub const Policy = network.Policy;
pub const Edge = network.Edge;
pub const Batch = @import("batch.zig").Batch;
pub const Request = @import("batch.zig").Request;
pub const Result = @import("batch.zig").Result;
const Allocator = std.mem.Allocator;
pub const max_side = network.max_side;
pub const max_weight = network.max_weight;
// P² - 2Q² = 1. For differences in diagonal coefficients below Q,
// integer keys preserve the ordering of straight + diagonal * sqrt(2).
pub const straight: u64 = 3_166_815_962;
pub const diagonal: u64 = 4_478_554_083;
comptime {
    const bound = max_side * max_side * max_weight + max_side * max_weight;
    if (@as(u128, diagonal) * diagonal != 2 * @as(u128, straight) * straight + 1 or
        bound >= straight or @as(u128, bound) * diagonal > std.math.maxInt(u64))
        @compileError("review route key limits");
}

// A cell id uses at most 20 bits. Sharing the parent word with the closed
// flag saves eight bytes per cell on 64-bit hosts.
const Node = struct {
    cost: u64 = 0,
    stamp: u32 = 0,
    link: packed struct(u32) {
        parent: u31 = 0,
        closed: bool = false,
    } = .{},
};
pub const node_bytes = @sizeOf(Node);

const Target = struct {
    gx: i64,
    gz: i64,
    sx: i64,
    sz: i64,
    off_road: u64,
    goal_far: u64,

    fn init(start: usize, goal: usize, width: usize, policy: Policy, goal_far: u16) Target {
        const gx: i64 = @intCast(goal % width);
        const gz: i64 = @intCast(goal / width);
        return .{
            .gx = gx,
            .gz = gz,
            .sx = @as(i64, @intCast(start % width)) - gx,
            .sz = @as(i64, @intCast(start / width)) - gz,
            .off_road = policy.off_road,
            .goal_far = goal_far,
        };
    }

    fn priority(self: Target, cost: u64, i: usize, x: i64, z: i64, far: u16) u128 {
        const dx = x - self.gx;
        const dz = z - self.gz;
        const lo = @min(@abs(dx), @abs(dz));
        const hi = @max(@abs(dx), @abs(dz));
        var estimate = (hi - lo) * straight + lo * diagonal;
        if (self.off_road > 1) {
            // A path either avoids roads entirely or pays at least this
            // many non-road entries before its first and after its last road.
            const steps = (far -| 1) + self.goal_far;
            estimate += (self.off_road - 1) * @min(estimate, steps * straight);
        }
        const cross: u64 = @min(@abs(dx * self.sz - dz * self.sx), 0xfffff);
        const near: u64 = @min(estimate * 16 / straight, 0xffffff);
        return (@as(u128, cost + estimate) << 64) | (near << 40) | (cross << 20) | i;
    }
};

const step_x = [8]i64{ 1, -1, 0, 0, 1, -1, 1, -1 };
const step_z = [8]i64{ 0, 0, 1, -1, 1, 1, -1, -1 };

pub const Path = struct { cells: []const u32, cost: u64 };

pub const Search = struct {
    allocator: Allocator,
    nodes: std.ArrayList(Node) = .empty,
    heap: std.ArrayList(u128) = .empty,
    path: std.ArrayList(u32) = .empty,
    stamp: u32 = 0,
    expanded: usize = 0,

    pub fn deinit(self: *Search) void {
        self.nodes.deinit(self.allocator);
        self.heap.deinit(self.allocator);
        self.path.deinit(self.allocator);
        self.* = undefined;
    }

    // A four-way heap keeps the priority and cell ID in one comparison.
    fn push(self: *Search, key: u128, comptime bounded: bool) !void {
        var child = self.heap.items.len;
        if (bounded) try self.heap.appendBounded(key) else try self.heap.append(self.allocator, key);
        const h = self.heap.items;
        while (child > 0) {
            const parent = (child - 1) / 4;
            if (h[parent] <= key) break;
            h[child] = h[parent];
            child = parent;
        }
        h[child] = key;
    }

    fn pop(self: *Search) usize {
        const cell = self.heap.items[0] & 0xfffff;
        const last = self.heap.pop().?;
        const h = self.heap.items;
        if (h.len != 0) {
            var i: usize = 0;
            while (4 * i + 1 < h.len) {
                const a = 4 * i + 1;
                var best = a;
                if (a + 3 < h.len) {
                    const left = if (h[a] < h[a + 1]) a else a + 1;
                    const right = if (h[a + 2] < h[a + 3]) a + 2 else a + 3;
                    best = if (h[left] < h[right]) left else right;
                } else {
                    for (a + 1..h.len) |j| if (h[j] < h[best]) {
                        best = j;
                    };
                }
                if (last <= h[best]) break;
                h[i] = h[best];
                i = best;
            }
            h[i] = last;
        }
        return @intCast(cell);
    }

    /// Returns null for blocked or disconnected endpoints. The returned slice
    /// belongs to this search until the next query or deinit.
    pub fn find(self: *Search, map: *const Map, start: usize, goal: usize) !?Path {
        return self.findWith(map, start, goal, .{});
    }

    /// Use a road penalty and gate permissions without duplicating the map.
    pub fn findWith(self: *Search, map: *const Map, start: usize, goal: usize, policy: Policy) !?Path {
        return self.reconstruct(map, start, goal, policy, false);
    }

    /// The same search and expansion count without tracing or allocating
    /// a path. Useful when comparing many candidate destinations.
    pub fn cost(self: *Search, map: *const Map, start: usize, goal: usize, policy: Policy) !?u64 {
        return self.run(map, start, goal, policy, false);
    }

    /// Never calls the allocator. Reserve only nodes and heap on the caller.
    pub fn costBounded(self: *Search, map: *const Map, start: usize, goal: usize, policy: Policy) !?u64 {
        return self.run(map, start, goal, policy, true);
    }

    /// Reserve on the caller before sharing this search with a worker.
    /// The cell count is the map size. Heap and path counts are estimates.
    pub fn reserve(self: *Search, cells: usize, heap: usize, path: usize) !void {
        try self.nodes.ensureTotalCapacityPrecise(self.allocator, cells);
        try self.heap.ensureTotalCapacityPrecise(self.allocator, heap);
        try self.path.ensureTotalCapacityPrecise(self.allocator, path);
    }

    /// Never invokes the allocator. Returns OutOfMemory if the reserved
    /// scratch is insufficient. The search can be retried with findWith.
    pub fn findBounded(self: *Search, map: *const Map, start: usize, goal: usize, policy: Policy) !?Path {
        return self.reconstruct(map, start, goal, policy, true);
    }

    fn reconstruct(self: *Search, map: *const Map, start: usize, goal: usize, policy: Policy, comptime bounded: bool) !?Path {
        const price = try self.run(map, start, goal, policy, bounded) orelse return null;
        var at = goal;
        while (true) {
            if (bounded) try self.path.appendBounded(@intCast(at)) else try self.path.append(self.allocator, @intCast(at));
            if (at == start) break;
            at = self.nodes.items[at].link.parent;
        }
        std.mem.reverse(u32, self.path.items);
        return .{ .cells = self.path.items, .cost = price };
    }

    fn run(self: *Search, map: *const Map, start: usize, goal: usize, policy: Policy, comptime bounded: bool) !?u64 {
        const cells = map.grid.cells;
        self.expanded = 0;
        self.heap.clearRetainingCapacity();
        self.path.clearRetainingCapacity();
        if (start >= cells.len or goal >= cells.len) return error.InvalidCell;
        try map.validate(policy);
        if (cells[start].weight == 0 and !policy.leave_blocked) return null;
        if (start == goal) return 0;
        if (cells[goal].weight == 0) return null;
        if (cells[start].weight != 0 and !(map.connected(start, goal, policy.gates) orelse true)) return null;
        const width = map.grid.width;
        const delta = network.offsets(width);
        const target = Target.init(start, goal, width, policy, cells[goal].far);
        const old = self.nodes.items.len;
        if (old < cells.len) {
            if (bounded) {
                if (self.nodes.capacity < cells.len) return error.OutOfMemory;
                self.nodes.items.len = cells.len;
            } else try self.nodes.resize(self.allocator, cells.len);
            @memset(self.nodes.items[old..], .{});
        }
        const nodes = self.nodes.items;
        self.stamp +%= 1;
        if (self.stamp == 0) {
            @memset(nodes, .{});
            self.stamp = 1;
        }
        nodes[start] = .{ .stamp = self.stamp };
        try self.push(start, bounded);
        while (self.heap.items.len != 0) {
            const i = self.pop();
            if (nodes[i].link.closed) continue;
            nodes[i].link.closed = true;
            self.expanded += 1;
            if (i == goal) return nodes[i].cost;
            const x: i64 = @intCast(i % width);
            const z: i64 = @intCast(i / width);
            var mask = cells[i].mask(policy.gates);
            while (mask != 0) : (mask &= mask - 1) {
                const d = @ctz(mask);
                const j: usize = @intCast(@as(isize, @intCast(i)) + delta[d]);
                const distance = if (d < 4) straight else diagonal;
                const price = nodes[i].cost + distance * cells[j].cost(policy);
                const next = &nodes[j];
                if (next.stamp == self.stamp and (next.link.closed or next.cost <= price)) continue;
                next.* = .{ .stamp = self.stamp, .link = .{ .parent = @intCast(i) }, .cost = price };
                try self.push(target.priority(price, j, x + step_x[d], z + step_z[d], cells[j].far), bounded);
            }
        }
        return null;
    }
};

test "weighted detour, local edits, corner blocking and stamp rollover" {
    try std.testing.expectEqual(16, node_bytes);
    var map = try Map.init(std.testing.allocator, 3, 2);
    defer map.deinit();
    var search: Search = .{ .allocator = std.testing.allocator };
    defer search.deinit();
    try map.setWeight(1, 10);
    const detour = (try search.find(&map, 0, 2)).?;
    try std.testing.expectEqualSlices(u32, &.{ 0, 4, 2 }, detour.cells);
    try std.testing.expectEqual(2 * diagonal, detour.cost);
    try map.setWeight(1, 0);
    try std.testing.expectEqualSlices(u32, &.{ 0, 3, 4, 5, 2 }, (try search.find(&map, 0, 2)).?.cells);
    try map.setWeight(4, 0);
    try std.testing.expect(try search.find(&map, 0, 2) == null);
    try map.setWeight(1, 1);
    search.stamp = std.math.maxInt(u32);
    try std.testing.expectEqualSlices(u32, &.{ 0, 1, 2 }, (try search.find(&map, 0, 2)).?.cells);
    try std.testing.expectEqualSlices(u32, &.{1}, (try search.find(&map, 1, 1)).?.cells);
    try std.testing.expectError(error.InvalidCell, search.find(&map, 1, 6));
    try std.testing.expectError(error.InvalidWeight, map.setWeight(0, 2001));
}

test "allocation failures release partial searches" {
    const Case = struct {
        fn run(a: Allocator) !void {
            var map = try Map.init(a, 30, 12);
            defer map.deinit();
            var search: Search = .{ .allocator = a };
            defer search.deinit();
            try std.testing.expect(try search.find(&map, 0, 359) != null);
        }
    };
    try std.testing.checkAllAllocationFailures(std.testing.allocator, Case.run, .{});
}

test "weighted routes match independent exhaustive relaxation after each edit" {
    const width = 5;
    const count = width * 4;
    var map = try Map.init(std.testing.allocator, width, 4);
    defer map.deinit();
    var search: Search = .{ .allocator = std.testing.allocator };
    defer search.deinit();
    var weights: [count]u16 = @splat(1);
    const inf = std.math.maxInt(u64);
    for (0..32) |edit| {
        var r = @import("rng.zig").at(913, 0, edit, 0);
        const cell: usize = @intCast(1 + r.below(count - 1));
        weights[cell] = if (edit % 3 == 0) 0 else @intCast(1 + r.below(2000));
        try map.setWeight(cell, weights[cell]);
        // Deliberately avoid the heap, heuristic, offsets and cached steps.
        var costs: [count]u64 = @splat(inf);
        costs[0] = 0;
        for (0..count - 1) |_| {
            var changed = false;
            for (0..count) |a| {
                if (costs[a] == inf) continue;
                for (0..count) |b| {
                    const dx = @max(a % width, b % width) - @min(a % width, b % width);
                    const dz = @max(a / width, b / width) - @min(a / width, b / width);
                    if (@max(dx, dz) != 1 or weights[b] == 0) continue;
                    const corner = dx == 1 and dz == 1;
                    if (corner and (weights[a / width * width + b % width] == 0 or weights[b / width * width + a % width] == 0)) continue;
                    const candidate = costs[a] + weights[b] * (if (corner) diagonal else straight);
                    if (candidate < costs[b]) {
                        costs[b] = candidate;
                        changed = true;
                    }
                }
            }
            if (!changed) break;
        }
        for (costs, 0..) |expected, i| {
            const path = try search.find(&map, 0, i);
            try std.testing.expectEqual(expected, if (path) |p| p.cost else inf);
        }
    }
}

test "road preference, gate credentials and unreachable early exit" {
    const t = std.testing;
    var map = try Map.init(t.allocator, 7, 3);
    defer map.deinit();
    var search: Search = .{ .allocator = t.allocator };
    defer search.deinit();
    const prefer: Policy = .{ .off_road = 12 };
    for (0..7) |i| try map.setRoad(i, true);
    try t.expectError(error.RoadsNotPrepared, search.findWith(&map, 7, 13, prefer));
    map.prepareRoads();
    try t.expectEqual(6 * straight, (try search.find(&map, 7, 13)).?.cost);
    const trip = (try search.findWith(&map, 7, 13, prefer)).?;
    try t.expectEqualSlices(u32, &.{ 7, 1, 2, 3, 4, 5, 6, 13 }, trip.cells);
    for ([_]usize{ 2, 9, 16 }) |i| try map.setEdge(i, i + 1, .wall);
    try map.setEdge(9, 10, .gate);
    _ = try map.prepareRegions(false);
    try t.expect(try search.findWith(&map, 7, 13, prefer) == null);
    try t.expectEqual(0, search.expanded);
    try t.expect(try search.findWith(&map, 7, 13, .{ .off_road = 12, .gates = true }) != null);
    try map.setWeight(7, 0);
    try t.expect(try search.find(&map, 7, 8) == null);
    try t.expectEqual(2, (try search.findWith(&map, 7, 8, .{ .leave_blocked = true })).?.cells.len);
    try t.expectError(error.InvalidWeight, search.findWith(&map, 7, 8, .{ .off_road = 0 }));
}
