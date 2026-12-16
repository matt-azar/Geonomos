//! Eight-way A* on an editable grid. One scratch object per concurrent search.
const std = @import("std");
const Grid = @import("storage.zig").Grid;
const Allocator = std.mem.Allocator;
const max_side = 1024;
const max_weight = 2000;
// P² - 2Q² = 1. For differences in diagonal coefficients below Q,
// integer keys preserve the ordering of straight + diagonal * sqrt(2).
pub const straight: u64 = 3_166_815_962;
pub const diagonal: u64 = 4_478_554_083;
comptime {
    const bound = (max_side * max_side * max_weight + max_side);
    if (@as(u128, diagonal) * diagonal != 2 * @as(u128, straight) * straight + 1 or
        bound >= straight or @as(u128, bound) * diagonal > std.math.maxInt(u64))
        @compileError("review route key limits");
}

const Cell = struct { weight: u16 = 1, steps: u8 = 0 };
pub const Map = struct {
    grid: Grid(Cell),

    pub fn init(a: Allocator, width: usize, depth: usize) !Map {
        if (width > max_side or depth > max_side) return error.GridTooLarge;
        var map: Map = .{ .grid = try Grid(Cell).init(a, width, depth, .{}) };
        for (0..map.grid.cells.len) |i| map.refresh(i % width, i / width);
        return map;
    }
    pub fn deinit(self: *Map) void {
        self.grid.deinit();
    }

    /// Zero blocks a cell. Other values multiply the cost of entering it.
    pub fn setWeight(self: *Map, cell: usize, weight: u16) !void {
        if (cell >= self.grid.cells.len) return error.InvalidCell;
        if (weight > max_weight) return error.InvalidWeight;
        const changed = (self.grid.cells[cell].weight == 0) != (weight == 0);
        self.grid.cells[cell].weight = weight;
        if (!changed) return;
        const x = cell % self.grid.width;
        const z = cell / self.grid.width;
        // Only these origins can use the edited cell as a destination or flank.
        for (z -| 1..@min(z + 2, self.grid.height)) |row| {
            for (x -| 1..@min(x + 2, self.grid.width)) |col| self.refresh(col, row);
        }
    }

    fn refresh(self: *Map, x: usize, z: usize) void {
        const width = self.grid.width;
        const i = z * width + x;
        const cells = self.grid.cells;
        const e = x + 1 < width and cells[i + 1].weight != 0;
        const w = x > 0 and cells[i - 1].weight != 0;
        const s = z + 1 < self.grid.height and cells[i + width].weight != 0;
        const n = z > 0 and cells[i - width].weight != 0;
        const allowed = [_]bool{
            e,
            w,
            s,
            n,
            e and s and cells[i + width + 1].weight != 0,
            w and s and cells[i + width - 1].weight != 0,
            e and n and cells[i - width + 1].weight != 0,
            w and n and cells[i - width - 1].weight != 0,
        };
        var bits: u8 = 0;
        inline for (allowed, 0..) |ok, d| if (ok) {
            bits |= @as(u8, 1) << d;
        };
        cells[i].steps = if (cells[i].weight == 0) 0 else bits;
    }
};

const Node = struct { cost: u64 = 0, parent: u32 = 0, stamp: u32 = 0, closed: bool = false };

fn priority(cost: u64, i: usize, width: usize, start: usize, goal: usize) u128 {
    const gx: i64 = @intCast(goal % width);
    const gz: i64 = @intCast(goal / width);
    const dx = @as(i64, @intCast(i % width)) - gx;
    const dz = @as(i64, @intCast(i / width)) - gz;
    const lo = @min(@abs(dx), @abs(dz));
    const hi = @max(@abs(dx), @abs(dz));
    const estimate = (hi - lo) * straight + lo * diagonal;
    const sx = @as(i64, @intCast(start % width)) - gx;
    const sz = @as(i64, @intCast(start / width)) - gz;
    const cross: u64 = @min(@abs(dx * sz - dz * sx), 0xfffff);
    // Break ties by remaining distance in sixteenths, line deviation, then cell.
    return (@as(u128, cost + estimate) << 64) | ((estimate * 16 / straight) << 40) | (cross << 20) | i;
}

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
    fn push(self: *Search, key: u128) !void {
        var child = self.heap.items.len;
        try self.heap.append(self.allocator, key);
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
    /// belongs to this search until the next find or deinit.
    pub fn find(self: *Search, map: *const Map, start: usize, goal: usize) !?Path {
        const cells = map.grid.cells;
        self.expanded = 0;
        self.heap.clearRetainingCapacity();
        self.path.clearRetainingCapacity();
        if (start >= cells.len or goal >= cells.len) return error.InvalidCell;
        if (cells[start].weight == 0 or cells[goal].weight == 0) return null;
        const width = map.grid.width;
        const stride: isize = @intCast(width);
        const delta = [_]isize{ 1, -1, stride, -stride, stride + 1, stride - 1, 1 - stride, -stride - 1 };
        const old = self.nodes.items.len;
        if (old < cells.len) {
            try self.nodes.resize(self.allocator, cells.len);
            @memset(self.nodes.items[old..], .{});
        }
        const nodes = self.nodes.items;
        self.stamp +%= 1;
        if (self.stamp == 0) {
            @memset(nodes, .{});
            self.stamp = 1;
        }
        nodes[start] = .{ .stamp = self.stamp };
        try self.push(start);
        while (self.heap.items.len != 0) {
            const i = self.pop();
            if (nodes[i].closed) continue;
            nodes[i].closed = true;
            self.expanded += 1;
            if (i == goal) {
                var at = goal;
                while (true) {
                    try self.path.append(self.allocator, @intCast(at));
                    if (at == start) break;
                    at = nodes[at].parent;
                }
                std.mem.reverse(u32, self.path.items);
                return .{ .cells = self.path.items, .cost = nodes[i].cost };
            }
            var mask = cells[i].steps;
            while (mask != 0) : (mask &= mask - 1) {
                const d = @ctz(mask);
                const j: usize = @intCast(@as(isize, @intCast(i)) + delta[d]);
                const distance = if (d < 4) straight else diagonal;
                const cost = nodes[i].cost + distance * cells[j].weight;
                const next = &nodes[j];
                if (next.stamp == self.stamp and (next.closed or next.cost <= cost)) continue;
                next.* = .{ .stamp = self.stamp, .parent = @intCast(i), .cost = cost };
                try self.push(priority(cost, j, width, start, goal));
            }
        }
        return null;
    }
};

test "weighted detour, local edits, corner blocking and stamp rollover" {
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
        const cell = 1 + r.below(count - 1);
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
