//! Editable, two-dimensional navigation data. Only the writer mutates caches.
//! Costs belong to destinations. Edge restrictions are symmetric.
const std = @import("std");
const Grid = @import("storage.zig").Grid;
const Allocator = std.mem.Allocator;
const t = std.testing;

pub const max_side = 1024;
pub const max_weight = 2000;
const no_road = 30_000;

pub const Edge = enum { open, wall, gate };
pub const Policy = struct {
    /// Gates permit cardinal passage only. Diagonals never cut across gates.
    gates: bool = false,
    /// Non-road entry weight multiplier. Products saturate at max_weight.
    off_road: u16 = 1,
    /// A single agent may depart a cell blocked by a map edit.
    leave_blocked: bool = false,
};

const east = 1;
const west = 2;
const south = 4;
const north = 8;

pub const Cell = struct {
    weight: u16 = 1,
    far: u16 = no_road, // zero also represents road membership
    walls: u8 = 0, // includes gates
    gates: u8 = 0,
    steps: u8 = 0,
    gate_steps: u8 = 0,

    pub inline fn cost(self: Cell, policy: Policy) u64 {
        if (self.weight == 0) return 0;
        if (self.far == 0) return 1;
        return @min(max_weight, @as(u32, self.weight) * policy.off_road);
    }

    pub inline fn mask(self: Cell, gates: bool) u8 {
        return if (gates) self.steps | self.gate_steps else self.steps;
    }
};

/// East, west, south, north, SE, SW, NE, NW. Use only for enabled steps.
pub inline fn offsets(width: usize) [8]isize {
    const n: isize = @intCast(width);
    return .{ 1, -1, n, -n, n + 1, n - 1, 1 - n, -n - 1 };
}

const Regions = struct {
    labels: []u32 = &.{},
    ready: bool = false,
    count: u32 = 0,
};

pub const Map = struct {
    grid: Grid(Cell),
    revision: u64 = 0,
    roads_dirty: bool = false,
    regions: [2]Regions = .{ .{}, .{} },

    pub fn init(a: Allocator, width: usize, depth: usize) !Map {
        if (width > max_side or depth > max_side) return error.GridTooLarge;
        var map: Map = .{ .grid = try Grid(Cell).init(a, width, depth, .{}) };
        map.rebuild();
        return map;
    }

    pub fn deinit(self: *Map) void {
        for (self.regions) |r| self.grid.allocator.free(r.labels);
        self.grid.deinit();
        self.* = undefined;
    }

    pub fn validate(self: *const Map, policy: Policy) !void {
        if (policy.off_road == 0 or policy.off_road > max_weight) return error.InvalidWeight;
        if (policy.off_road > 1 and self.roads_dirty) return error.RoadsNotPrepared;
    }

    /// Bulk replacement for terrain-derived costs. Validates before editing.
    /// Preserves road membership and edge restrictions.
    pub fn setWeights(self: *Map, weights: []const u16) !void {
        if (weights.len != self.grid.cells.len) return error.InvalidSize;
        for (weights) |w| if (w > max_weight) return error.InvalidWeight;
        for (self.grid.cells, weights) |*cell, w| cell.weight = w;
        self.revision +%= 1;
        self.rebuild();
    }

    fn rebuild(self: *Map) void {
        for (0..self.grid.height) |z| for (0..self.grid.width) |x| self.refresh(x, z);
        for (&self.regions) |*r| r.ready = false;
    }

    /// Zero blocks a cell. Other values multiply the cost of entering it.
    pub fn setWeight(self: *Map, cell: usize, weight: u16) !void {
        if (cell >= self.grid.cells.len) return error.InvalidCell;
        if (weight > max_weight) return error.InvalidWeight;
        const old = self.grid.cells[cell].weight;
        if (old == weight) return;
        self.grid.cells[cell].weight = weight;
        self.revision +%= 1;
        if ((old == 0) != (weight == 0)) self.refreshAround(cell);
    }

    pub fn setRoad(self: *Map, cell: usize, road: bool) !void {
        if (cell >= self.grid.cells.len) return error.InvalidCell;
        if ((self.grid.cells[cell].far == 0) == road) return;
        self.grid.cells[cell].far = if (road) 0 else no_road;
        self.revision +%= 1;
        self.roads_dirty = true;
    }

    /// Compute distances to the nearest road in king moves, ignoring obstacles.
    /// Refresh once after a batch of road edits, before dispatching searches.
    pub fn prepareRoads(self: *Map) void {
        if (!self.roads_dirty) return;
        const cells = self.grid.cells;
        const width = self.grid.width;
        for (cells, 0..) |*c, i| {
            if (c.far == 0) continue;
            const x = i % width;
            var best: u16 = no_road;
            if (x > 0) best = @min(best, cells[i - 1].far + 1);
            if (i >= width) {
                const up = i - width;
                best = @min(best, cells[up].far + 1);
                if (x > 0) best = @min(best, cells[up - 1].far + 1);
                if (x + 1 < width) best = @min(best, cells[up + 1].far + 1);
            }
            c.far = best;
        }
        var j = cells.len;
        while (j != 0) {
            j -= 1;
            const c = &cells[j];
            if (c.far == 0) continue;
            const x = j % width;
            if (x + 1 < width) c.far = @min(c.far, cells[j + 1].far + 1);
            const down = j + width;
            if (down < cells.len) {
                c.far = @min(c.far, cells[down].far + 1);
                if (x > 0) c.far = @min(c.far, cells[down - 1].far + 1);
                if (x + 1 < width) c.far = @min(c.far, cells[down + 1].far + 1);
            }
        }
        self.roads_dirty = false;
    }

    const Pair = struct { from: u8, to: u8 };
    fn direction(self: *const Map, a: usize, b: usize) !Pair {
        if (a >= self.grid.cells.len or b >= self.grid.cells.len) return error.InvalidCell;
        const width = self.grid.width;
        if (a / width == b / width) {
            if (a + 1 == b) return .{ .from = east, .to = west };
            if (b + 1 == a) return .{ .from = west, .to = east };
        }
        if (a + width == b) return .{ .from = south, .to = north };
        if (b + width == a) return .{ .from = north, .to = south };
        return error.InvalidEdge;
    }

    pub fn edge(self: *const Map, a: usize, b: usize) !Edge {
        const d = try self.direction(a, b);
        const c = self.grid.cells[a];
        if (c.walls & d.from == 0) return .open;
        return if (c.gates & d.from != 0) .gate else .wall;
    }

    fn record(c: *Cell, bit: u8, kind: Edge) void {
        if (kind == .open) c.walls &= ~bit else c.walls |= bit;
        if (kind == .gate) c.gates |= bit else c.gates &= ~bit;
    }

    /// Either order of two cardinal neighbors selects the same edge.
    pub fn setEdge(self: *Map, a: usize, b: usize, kind: Edge) !void {
        const d = try self.direction(a, b);
        if (try self.edge(a, b) == kind) return;
        record(&self.grid.cells[a], d.from, kind);
        record(&self.grid.cells[b], d.to, kind);
        self.revision +%= 1;
        // Both endpoints and the origins on either side of the edge lie
        // inside the 3x3 neighborhood of the first endpoint.
        self.refreshAround(a);
    }

    fn refreshAround(self: *Map, i: usize) void {
        const x = i % self.grid.width;
        const z = i / self.grid.width;
        for (z -| 1..@min(z + 2, self.grid.height)) |row| {
            for (x -| 1..@min(x + 2, self.grid.width)) |col| self.refresh(col, row);
        }
        for (&self.regions) |*r| r.ready = false;
    }

    fn refresh(self: *Map, x: usize, z: usize) void {
        const w = self.grid.width;
        const i = z * w + x;
        const cells = self.grid.cells;
        const c = &cells[i];
        var cardinal: u8 = 0;
        if (x + 1 < w and cells[i + 1].weight != 0) cardinal |= east;
        if (x > 0 and cells[i - 1].weight != 0) cardinal |= west;
        if (z + 1 < self.grid.height and cells[i + w].weight != 0) cardinal |= south;
        if (z > 0 and cells[i - w].weight != 0) cardinal |= north;
        c.gate_steps = cardinal & c.gates;
        const free = cardinal & ~c.walls;
        c.steps = free;
        // Leaving and arriving each require two open edges around a corner.
        if (free & (east | south) == (east | south) and clear(cells[i + w + 1], west | north)) c.steps |= 16;
        if (free & (west | south) == (west | south) and clear(cells[i + w - 1], east | north)) c.steps |= 32;
        if (free & (east | north) == (east | north) and clear(cells[i - w + 1], west | south)) c.steps |= 64;
        if (free & (west | north) == (west | north) and clear(cells[i - w - 1], east | south)) c.steps |= 128;
    }

    fn clear(cell: Cell, sides: u8) bool {
        return cell.weight != 0 and cell.walls & sides == 0;
    }

    /// Optional: label connected components so disconnected requests finish
    /// without touching search scratch. Costs never affect connectivity.
    pub fn prepareRegions(self: *Map, gates: bool) !u32 {
        const regions = &self.regions[@intFromBool(gates)];
        if (regions.ready) return regions.count;
        const a = self.grid.allocator;
        const cells = self.grid.cells;
        if (regions.labels.len == 0) regions.labels = try a.alloc(u32, cells.len);
        const labels = regions.labels;
        @memset(labels, 0);
        const frontier = try a.alloc(u32, cells.len);
        defer a.free(frontier);
        var count: u32 = 0;
        const delta = offsets(self.grid.width);
        for (cells, 0..) |cell, start| {
            if (cell.weight == 0 or labels[start] != 0) continue;
            count += 1;
            labels[start] = count;
            frontier[0] = @intCast(start);
            var len: usize = 1;
            while (len != 0) {
                len -= 1;
                const here = frontier[len];
                // All diagonals have a two-step cardinal alternative.
                var mask = cells[here].mask(gates) & 0x0f;
                while (mask != 0) : (mask &= mask - 1) {
                    const index: usize = @intCast(@as(isize, @intCast(here)) + delta[@ctz(mask)]);
                    if (labels[index] != 0) continue;
                    labels[index] = count;
                    frontier[len] = @intCast(index);
                    len += 1;
                }
            }
        }
        regions.* = .{ .ready = true, .count = count, .labels = labels };
        return count;
    }

    /// Returns null if labels have not been built since the last topology edit.
    pub fn connected(self: *const Map, from: usize, to: usize, gates: bool) ?bool {
        const r = self.regions[@intFromBool(gates)];
        if (!r.ready) return null;
        if (from >= r.labels.len or to >= r.labels.len) return false;
        return r.labels[from] != 0 and r.labels[from] == r.labels[to];
    }
};

test "symmetric walls, gates and diagonal flanks update cached movement" {
    var map = try Map.init(t.allocator, 3, 3);
    defer map.deinit();
    try t.expectError(error.InvalidEdge, map.setEdge(2, 3, .gate));
    try t.expectError(error.InvalidEdge, map.setEdge(0, 4, .wall));
    try t.expectError(error.InvalidCell, map.setEdge(9, 4, .wall));
    try t.expectEqual(255, map.grid.cells[4].steps);
    for ([_]usize{ 0, 3, 6 }) |a| try map.setEdge(a, a + 1, .wall);
    try t.expectEqual(2, try map.prepareRegions(false));
    try t.expectEqual(2, try map.prepareRegions(true));
    try t.expect(!(map.connected(3, 5, true).?));
    try map.setEdge(4, 3, .gate);
    try t.expectEqual(Edge.gate, try map.edge(3, 4));
    try t.expect(map.connected(3, 5, true) == null);
    try t.expectEqual(2, try map.prepareRegions(false));
    try t.expectEqual(1, try map.prepareRegions(true));
    try t.expect(map.connected(3, 5, true).?);
    try t.expectEqual(0, map.grid.cells[0].mask(true) & 16);
    try map.setEdge(3, 4, .open);
    try map.setEdge(1, 0, .open);
    try t.expectEqual(16, map.grid.cells[0].mask(true) & 16);
    try map.setEdge(4, 1, .wall);
    try t.expectEqual(0, map.grid.cells[0].mask(true) & 16);
}

test "road distances match exhaustive minimum after edits on a rectangle" {
    var map = try Map.init(t.allocator, 13, 7);
    defer map.deinit();
    for ([_]usize{ 0, 53, 89, 53, 0, 89 }) |cell| {
        try map.setRoad(cell, map.grid.cells[cell].far != 0);
        map.prepareRoads();
        for (map.grid.cells, 0..) |c, i| {
            var best: usize = no_road;
            for (map.grid.cells, 0..) |other, j| {
                if (other.far != 0) continue;
                const dx = @max(i % 13, j % 13) - @min(i % 13, j % 13);
                const dz = @max(i / 13, j / 13) - @min(i / 13, j / 13);
                best = @min(best, @max(dx, dz));
            }
            try t.expectEqual(best, c.far);
        }
    }
}
