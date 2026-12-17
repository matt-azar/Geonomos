//! Hydraulic erosion previews, land regions, shoreline and pool access.
//! Cell indexes are row-major. Elevations belong to grid corners.
const std = @import("std");
const terrain = @import("terrain.zig");
const Allocator = std.mem.Allocator;
const t = std.testing;

pub const Drop = struct {
    /// Reduce this value modulo the number of eligible starting corners.
    pick: u32,
    /// Jitter in [0, 1] along each axis. A half starts on the corner.
    x: f32 = 0.5,
    z: f32 = 0.5,
};

fn fraction(x: f64) bool {
    return x >= 0 and x <= 1;
}

fn real(i: usize) f64 {
    return @floatFromInt(i);
}

fn height(y: f64) !f32 {
    if (!(@abs(y) <= std.math.floatMax(f32))) return error.InvalidHeight;
    return @floatCast(y);
}

/// One unit of horizontal movement is one grid cell. The vertical scale is
/// supplied separately so a caller can tune it for different resolutions.
pub const Erosion = struct {
    /// A drop starts strictly above this elevation and stops before entering
    /// lower terrain than cutoff. Both use the field's original height units.
    start_above: f64 = 0,
    cutoff: f64 = -0.5,
    vertical_scale: f64 = 20,
    steps: u16 = 48,
    inertia: f64 = 0.06,
    capacity: f64 = 4,
    min_load: f64 = 0.01,
    pickup: f64 = 0.25,
    deposition: f64 = 0.3,
    evaporation: f64 = 0.02,
    gravity: f64 = 4,

    fn validate(self: Erosion) !void {
        if (!std.math.isFinite(self.start_above) or !std.math.isFinite(self.cutoff) or
            !(self.vertical_scale > 0 and std.math.isFinite(self.vertical_scale)) or
            !fraction(self.inertia) or !fraction(self.pickup) or
            !fraction(self.deposition) or !fraction(self.evaporation)) return error.InvalidErosion;
        for ([_]f64{ self.capacity, self.min_load, self.gravity }) |value| {
            if (!(value >= 0 and std.math.isFinite(value))) return error.InvalidErosion;
        }
    }

    /// Build a reversible proposal on a scratch copy. The optional strength
    /// mask has one value per corner in [0, 1]. Rain order is significant.
    /// A failure leaves the plan empty and the original heights untouched.
    pub fn preview(self: Erosion, field: terrain.HeightField, strength: ?[]const f32, rain: []const Drop, edit: *terrain.Edit) !?terrain.Dirty {
        edit.clear();
        errdefer edit.clear();
        try self.validate();
        const n = field.heights.len;
        if (field.width < 3 or field.depth < 3 or n > std.math.maxInt(u32)) return error.InvalidSize;
        _ = try terrain.HeightField.init(field.heights, field.width, field.depth, field.cell);
        if (strength) |mask| {
            if (mask.len != n) return error.InvalidMask;
            for (mask) |s| if (!fraction(s)) return error.InvalidMask;
        }
        for (rain) |drop| if (!fraction(drop.x) or !fraction(drop.z)) return error.InvalidDrop;
        if (rain.len == 0 or self.steps == 0) return null;

        const work = try edit.allocator.alloc(f32, n);
        defer edit.allocator.free(work);
        const candidates = try edit.allocator.alloc(u32, n);
        defer edit.allocator.free(candidates);
        const grid = Bed{
            .values = work,
            .mask = strength,
            .stride = field.width + 1,
            .limit = .{ .x = real(field.width) - 1.001, .z = real(field.depth) - 1.001 },
        };
        var count: usize = 0;
        for (field.heights, work, 0..) |before, *scaled, i| {
            scaled.* = try height(before / self.vertical_scale);
            if (before <= self.start_above or grid.weight(i) == 0) continue;
            candidates[count] = @intCast(i);
            count += 1;
        }
        if (count == 0) return null;
        for (rain) |drop| {
            const index = candidates[drop.pick % count];
            const at = Point{
                .x = std.math.clamp(real(index % grid.stride) + drop.x - 0.5, 1, grid.limit.x),
                .z = std.math.clamp(real(index / grid.stride) + drop.z - 0.5, 1, grid.limit.z),
            };
            try self.trace(grid, at);
        }

        var r = terrain.Dirty{ .x0 = field.width, .z0 = field.depth, .x1 = 0, .z1 = 0 };
        for (work, field.heights, 0..) |value, before, i| {
            if (grid.weight(i) == 0) continue;
            const after = try height(value * self.vertical_scale);
            if (after == before) continue;
            try edit.set(field.heights, i, after);
            const x = i % grid.stride;
            const z = i / grid.stride;
            r.x0 = @min(r.x0, x -| 1);
            r.z0 = @min(r.z0, z -| 1);
            r.x1 = @max(r.x1, @min(x + 1, field.width));
            r.z1 = @max(r.z1, @min(z + 1, field.depth));
        }
        return if (edit.changes().len > 0) r else null;
    }

    fn trace(self: Erosion, grid: Bed, start: Point) !void {
        var at = start;
        var heading = Point{ .x = 0, .z = 0 };
        var speed: f64 = 1;
        var volume: f64 = 1;
        var load: f64 = 0;
        for (0..self.steps) |_| {
            const surface = grid.sample(at);
            const slope = surface.gradient;
            heading.x = self.inertia * heading.x - slope.x * (1 - self.inertia);
            heading.z = self.inertia * heading.z - slope.z * (1 - self.inertia);
            const length = @sqrt(heading.x * heading.x + heading.z * heading.z);
            if (length < 1e-6) break;
            heading.x /= length;
            heading.z /= length;
            const to = Point{ .x = at.x + heading.x, .z = at.z + heading.z };
            if (to.x < 1 or to.x > grid.limit.x or to.z < 1 or to.z > grid.limit.z) break;
            const next = grid.sample(to).elevation;
            if (next * self.vertical_scale < self.cutoff) break;

            const descent = surface.elevation - next;
            const target = @max(self.min_load, descent * speed * volume * self.capacity);
            if (descent < 0 or load > target) {
                const release = if (descent < 0) @min(load, -descent) else (load - target) * self.deposition;
                try grid.deposit(surface, release);
                load -= release;
            } else {
                load += try grid.lift(at, @min(descent, self.pickup * (target - load)));
            }
            speed = @sqrt(@max(0, speed * speed + self.gravity * descent));
            if (!std.math.isFinite(speed)) return error.InvalidErosion;
            volume *= 1 - self.evaporation;
            at = to;
        }
    }
};

const Point = struct { x: f64, z: f64 };
const Sample = struct {
    corner: usize,
    fraction: Point,
    gradient: Point,
    elevation: f64,
};

// Compute motion and interpolation in double precision. Each write to the
// bed rounds immediately, so downstream drops see exactly the stored height.
const Bed = struct {
    values: []f32,
    mask: ?[]const f32,
    stride: usize,
    limit: Point,

    fn weight(self: Bed, i: usize) f64 {
        return if (self.mask) |mask| mask[i] else 1;
    }

    fn sample(self: Bed, p: Point) Sample {
        const x: usize = @intFromFloat(p.x);
        const z: usize = @intFromFloat(p.z);
        const u = p.x - real(x);
        const v = p.z - real(z);
        const i = x + z * self.stride;
        const a: f64 = self.values[i];
        const b: f64 = self.values[i + 1];
        const c: f64 = self.values[i + self.stride];
        const d: f64 = self.values[i + self.stride + 1];
        return .{
            .corner = i,
            .fraction = .{ .x = u, .z = v },
            .gradient = .{
                .x = (b - a) * (1 - v) + (d - c) * v,
                .z = (c - a) * (1 - u) + (d - b) * u,
            },
            .elevation = a * (1 - u) * (1 - v) + b * u * (1 - v) + c * (1 - u) * v + d * u * v,
        };
    }

    fn deposit(self: Bed, s: Sample, amount: f64) !void {
        const u = s.fraction.x;
        const v = s.fraction.z;
        for ([_]f64{ 1 - v, v }, 0..) |wz, row| {
            for ([_]f64{ 1 - u, u }, 0..) |wx, col| {
                const i = s.corner + row * self.stride + col;
                self.values[i] = try height(self.values[i] + amount * wx * wz * self.weight(i));
            }
        }
    }

    // A separable [1, 2, 1] brush. The mask reduces the amount actually
    // picked up, so a protected corner contributes no sediment.
    fn lift(self: Bed, p: Point, amount: f64) !f64 {
        const x: usize = @intFromFloat(@round(p.x));
        const z: usize = @intFromFloat(@round(p.z));
        const start = (z - 1) * self.stride + (x - 1);
        const kernel = [_]f64{ 0.25, 0.5, 0.25 };
        var total: f64 = 0;
        for (kernel, 0..) |wz, row| {
            for (kernel, 0..) |wx, col| {
                const i = start + row * self.stride + col;
                const part = amount * wx * wz * self.weight(i);
                self.values[i] = try height(self.values[i] - part);
                total += part;
            }
        }
        return total;
    }
};

/// Water continuity, surface access and ground access are distinct. A
/// crossing connects land on both ends. Covered water admits neither.
pub const Kind = enum(u3) {
    land,
    obstacle,
    water,
    covered,
    crossing,

    fn wet(self: Kind) bool {
        return self == .water or self == .covered or self == .crossing;
    }

    fn walkable(self: Kind) bool {
        return self == .land or self == .crossing;
    }
};

pub const Barriers = packed struct(u4) {
    east: bool = false,
    west: bool = false,
    south: bool = false,
    north: bool = false,

    fn has(self: Barriers, side: Side) bool {
        return @as(u4, @bitCast(self)) & (@as(u4, 1) << @backingInt(side)) != 0;
    }
};

pub const Tile = struct {
    kind: Kind = .land,
    /// A barrier on either side closes the edge in both directions.
    barriers: Barriers = .{},
};

/// Initialize every tile from the mean of its four corner elevations.
/// Attach movement barriers and structures after classifying the terrain.
/// A surface exactly level with the water plane is dry.
pub fn classify(field: terrain.HeightField, level: f64, tiles: []Tile) !void {
    _ = try terrain.HeightField.init(field.heights, field.width, field.depth, field.cell);
    if (tiles.len != field.width * field.depth) return error.InvalidSize;
    if (!std.math.isFinite(level)) return error.InvalidLevel;
    const y = field.heights;
    for (y) |v| if (!std.math.isFinite(v)) return error.InvalidHeight;
    const stride = field.width + 1;
    for (0..field.depth) |z| {
        const row = tiles[z * field.width ..][0..field.width];
        for (row, 0..) |*tile, x| {
            const i = z * stride + x;
            const sum = @as(f64, y[i]) + y[i + 1] + y[i + stride] + y[i + stride + 1];
            tile.* = .{ .kind = if (sum * 0.25 < level) .water else .land };
        }
    }
}

const Side = enum(u2) {
    east,
    west,
    south,
    north,

    fn opposite(self: Side) Side {
        return @fromBackingInt(@intCast(@backingInt(self) ^ 1));
    }
};
const sides = [_]Side{ .east, .west, .south, .north };

pub const Region = struct {
    cells: []const u32,
    /// Dry banks adjacent to unblocked, non-walkable water.
    shore: []const u32,
    /// Shore cells adjacent to inland water, irrespective of barriers.
    fresh: []const u32,
};

const Cell = struct {
    tile: Tile,
    ocean: bool = false,
    region: ?u32 = null,
};

/// Immutable snapshot of a rectangular map. All result slices remain valid
/// until deinit. Rebuild after changes to the terrain mask or edge barriers.
pub const Survey = struct {
    width: usize,
    depth: usize,
    regions: []const Region,
    /// The first region in row-major seed order wins ties.
    largest: ?u32,
    arena: std.heap.ArenaAllocator,
    data: []const Cell,

    pub fn init(allocator: Allocator, width: usize, depth: usize, tiles: []const Tile) !Survey {
        if (width == 0 or depth == 0) return error.InvalidSize;
        const n = try std.math.mul(usize, width, depth);
        if (n != tiles.len or n > std.math.maxInt(u32)) return error.InvalidSize;
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        const data = try a.alloc(Cell, n);
        var dry_count: usize = 0;
        for (tiles, data) |tile, *c| {
            c.* = .{ .tile = tile };
            if (tile.kind == .land) dry_count += 1;
        }
        var result = Survey{
            .width = width,
            .depth = depth,
            .regions = &.{},
            .largest = null,
            .data = data,
            .arena = undefined,
        };

        // Both traversals need a queue of at most n cells. The second
        // traversal leaves it filled with the concatenated region lists.
        const order = try a.alloc(u32, n);
        result.findOcean(data, order);
        const banks = try a.alloc(u32, dry_count);
        const inland = try a.alloc(u32, dry_count);
        var regions: std.ArrayList(Region) = .empty;
        var tail: usize = 0;
        var b_end: usize = 0;
        var i_end: usize = 0;
        var largest_size: usize = 0;
        for (data, 0..) |*seed, start| {
            if (!seed.tile.kind.walkable() or seed.region != null) continue;
            const id: u32 = @intCast(regions.items.len);
            const base = tail;
            const b_start = b_end;
            const i_start = i_end;
            seed.region = id;
            order[tail] = @intCast(start);
            tail += 1;
            var head = base;
            while (head < tail) : (head += 1) {
                const here = order[head];
                var bank = false;
                var fresh = false;
                for (sides) |side| {
                    const j = result.neighbor(here, side) orelse continue;
                    const other = &data[j];
                    if (other.tile.kind.wet() and !other.ocean) fresh = true;
                    if (result.blocked(here, side, j)) continue;
                    if (other.tile.kind.walkable()) {
                        if (other.region != null) continue;
                        other.region = id;
                        order[tail] = j;
                        tail += 1;
                    } else if (other.tile.kind.wet()) bank = true;
                }
                if (bank and data[here].tile.kind == .land) {
                    banks[b_end] = here;
                    b_end += 1;
                    if (fresh) {
                        inland[i_end] = here;
                        i_end += 1;
                    }
                }
            }
            try regions.append(a, .{
                .cells = order[base..tail],
                .shore = banks[b_start..b_end],
                .fresh = inland[i_start..i_end],
            });
            if (tail - base > largest_size) {
                largest_size = tail - base;
                result.largest = id;
            }
        }
        result.regions = regions.items;
        result.arena = arena;
        return result;
    }

    pub fn deinit(self: *Survey) void {
        self.arena.deinit();
        self.* = undefined;
    }

    /// An out-of-range or non-walkable cell has no region.
    pub fn regionAt(self: *const Survey, index: usize) ?u32 {
        return if (index < self.data.len) self.data[index].region else null;
    }

    /// All water connected to a map edge, including water under structures.
    /// Movement barriers do not change this physical classification.
    pub fn isSea(self: *const Survey, index: usize) bool {
        return index < self.data.len and self.data[index].ocean;
    }

    fn neighbor(self: *const Survey, index: usize, side: Side) ?u32 {
        const n = self.width;
        const j = switch (side) {
            .east => if (index % n == n - 1) return null else index + 1,
            .west => if (index % n == 0) return null else index - 1,
            .south => if (index >= self.data.len - n) return null else index + n,
            .north => if (index < n) return null else index - n,
        };
        return @intCast(j);
    }

    fn blocked(self: *const Survey, i: u32, side: Side, other: ?u32) bool {
        if (self.data[i].tile.barriers.has(side)) return true;
        if (other) |j| return self.data[j].tile.barriers.has(side.opposite());
        return false;
    }

    fn findOcean(self: *const Survey, data: []Cell, queue: []u32) void {
        var end: usize = 0;
        for (data, 0..) |*cell, i| {
            if (!cell.tile.kind.wet()) continue;
            if (i >= self.width and i < data.len - self.width and i % self.width != 0 and i % self.width != self.width - 1) continue;
            cell.ocean = true;
            queue[end] = @intCast(i);
            end += 1;
        }
        var head: usize = 0;
        while (head < end) : (head += 1) {
            for (sides) |side| {
                const j = self.neighbor(queue[head], side) orelse continue;
                if (data[j].ocean or !data[j].tile.kind.wet()) continue;
                data[j].ocean = true;
                queue[end] = j;
                end += 1;
            }
        }
    }

    fn isolated(self: *const Survey, region: u32, marks: []const u32, pool: u32) bool {
        for (self.regions[region].shore) |bank| {
            for (sides) |side| {
                const j = self.neighbor(bank, side) orelse continue;
                if (marks[j] == pool or !self.data[j].tile.kind.wet()) continue;
                if (!self.blocked(bank, side, j)) return false;
            }
        }
        return true;
    }
};

pub const Access = struct {
    /// Skip all sea-connected water, even behind a movement barrier.
    fresh_only: bool = false,
    /// One flag per region. A second bank must be allowed by this mask
    /// and have no accessible water outside the current pool. Null permits
    /// only the source region. Source eligibility is up to the caller.
    islands: ?[]const bool = null,
};

pub const Hop = struct {
    cell: u32,
    /// Earlier water cell in the same pool, or the entry bank at its root.
    previous: u32,
};

/// Reusable scratch. Each concurrent query needs its own Search.
pub const Search = struct {
    allocator: Allocator,
    marks: std.ArrayList(u32) = .empty,
    banks: std.ArrayList(u32) = .empty,
    visits: std.ArrayList(Hop) = .empty,

    pub fn deinit(self: *Search) void {
        self.marks.deinit(self.allocator);
        self.banks.deinit(self.allocator);
        self.visits.deinit(self.allocator);
        self.* = undefined;
    }

    /// Collect every enclosed pool reachable from one land region.
    /// Order and parent links follow a four-way breadth-first traversal.
    /// The result is valid until the next find or deinit.
    pub fn find(self: *Search, map: *const Survey, source: usize, access: Access) ![]const Hop {
        if (source >= map.regions.len) return error.InvalidRegion;
        if (access.islands) |mask| if (mask.len != map.regions.len) return error.InvalidMask;
        self.visits.clearRetainingCapacity();
        if (map.regions[source].shore.len == 0) return self.visits.items;
        try self.marks.resize(self.allocator, map.data.len);
        try self.banks.resize(self.allocator, map.regions.len);
        @memset(self.marks.items, 0);
        @memset(self.banks.items, 0);
        for (map.regions[source].shore) |shore| {
            for (sides) |side| {
                const seed = map.neighbor(shore, side) orelse continue;
                if (map.data[seed].tile.kind != .water or self.marks.items[seed] != 0 or
                    map.blocked(shore, side, seed) or (access.fresh_only and map.isSea(seed))) continue;
                try self.collect(map, source, access, .{ .cell = seed, .previous = shore });
            }
        }
        return self.visits.items;
    }

    fn collect(self: *Search, map: *const Survey, source: usize, access: Access, first: Hop) !void {
        const pool = first.cell + 1;
        const begin = self.visits.items.len;
        try self.visits.append(self.allocator, first);
        self.marks.items[first.cell] = pool;
        var valid = true;
        var head = begin;
        while (head < self.visits.items.len) : (head += 1) {
            const here = self.visits.items[head].cell;
            for (sides) |side| {
                const neighbor = map.neighbor(here, side);
                if (map.blocked(here, side, neighbor)) continue;
                const j = neighbor orelse {
                    valid = false;
                    continue;
                };
                if (map.data[j].tile.kind == .water) {
                    if (self.marks.items[j] != 0) continue;
                    self.marks.items[j] = pool;
                    try self.visits.append(self.allocator, .{ .cell = j, .previous = here });
                } else if (map.regionAt(j)) |id| {
                    if (id == source) continue;
                    const allowed = access.islands orelse {
                        valid = false;
                        continue;
                    };
                    if (!allowed[id]) valid = false;
                }
            }
        }

        // Test secondary shores only after the whole pool has a label.
        // The label survives rollback so another entry cannot admit it.
        if (valid and access.islands != null) {
            outer: for (self.visits.items[begin..]) |hop| {
                for (sides) |side| {
                    const j = map.neighbor(hop.cell, side) orelse continue;
                    const id = map.regionAt(j) orelse continue;
                    if (id == source or self.banks.items[id] == pool or map.blocked(hop.cell, side, j)) continue;
                    self.banks.items[id] = pool;
                    if (!map.isolated(id, self.marks.items, pool)) {
                        valid = false;
                        break :outer;
                    }
                }
            }
        }
        if (!valid) self.visits.shrinkRetainingCapacity(begin);
    }
};

test "a weighted downhill step on a rectangular field is reversible" {
    var layer: [7 * 5]f32 = undefined;
    for (&layer, 0..) |*y, i| y.* = @floatCast((8 - real(i % 7)) * 20);
    const before = layer;
    const field = try terrain.HeightField.init(&layer, 6, 4, 3);
    var mask: [layer.len]f32 = @splat(1);
    mask[8] = 0;
    mask[16] = 0.5;
    var edit = terrain.Edit.init(t.allocator);
    defer edit.deinit();
    const rain = [_]Drop{.{ .pick = 15 }};
    const options = Erosion{ .steps = 1 };
    const dirty = (try options.preview(field, &mask, &rain, &edit)).?;
    try t.expectEqualDeep(terrain.Dirty{ .x0 = 0, .z0 = 0, .x1 = 4, .z1 = 4 }, dirty);
    try t.expectEqualSlices(f32, &before, &layer);
    try t.expectEqual(8, edit.changes().len);
    try edit.apply(&layer, .forward);
    try t.expectEqual(before[8], layer[8]);
    try t.expectEqual(before[16] - 2.5, layer[16]);
    try t.expectEqual(before[17] - 2.5, layer[17]);
    try t.expectEqual(before[24] - 1.25, layer[24]);
    try edit.apply(&layer, .reverse);
    try t.expectEqualSlices(f32, &before, &layer);
    try t.expect(try (Erosion{ .cutoff = 101 }).preview(field, &mask, &rain, &edit) == null);
    try t.expect(try (Erosion{ .start_above = 160 }).preview(field, null, &rain, &edit) == null);
    try t.expect(try options.preview(field, null, &.{}, &edit) == null);
}

test "erosion rejects invalid dimensions, masks, drops and heights before writes" {
    var values: [16]f32 = @splat(20);
    const field = try terrain.HeightField.init(&values, 3, 3, 1);
    var edit = terrain.Edit.init(t.allocator);
    defer edit.deinit();
    try edit.set(&values, 0, 42);
    const rain = [_]Drop{.{ .pick = 0 }};
    const options = Erosion{};
    try t.expectError(error.InvalidMask, options.preview(field, &.{}, &rain, &edit));
    try t.expectEqual(0, edit.changes().len);
    var weights: [16]f32 = @splat(1);
    weights[1] = std.math.nan(f32);
    try t.expectError(error.InvalidMask, options.preview(field, &weights, &rain, &edit));
    const small = try terrain.HeightField.init(&values, 1, 7, 1);
    try t.expectError(error.InvalidSize, options.preview(small, null, &rain, &edit));
    try t.expectError(error.InvalidDrop, options.preview(field, null, &.{.{ .pick = 1, .z = -1 }}, &edit));
    try t.expectError(error.InvalidErosion, (Erosion{ .gravity = -1 }).preview(field, null, &rain, &edit));
    try t.expectError(error.InvalidErosion, (Erosion{ .vertical_scale = 0 }).preview(field, null, &rain, &edit));
    values[5] = std.math.inf(f32);
    try t.expectError(error.InvalidHeight, options.preview(field, null, &rain, &edit));
    try t.expectEqual(0, edit.changes().len);
    try t.expectEqual(20, values[0]);
}

test "water classification uses all four corners and validates the entire input before writing" {
    var layer = [_]f32{ 2, -8, 0, 2, 2, 6 };
    const field = try terrain.HeightField.init(&layer, 2, 1, 3);
    var tiles: [2]Tile = undefined;
    try classify(field, 0, &tiles);
    try t.expectEqual(2, field.sampleCell(0, 0).center);
    try t.expectEqual(.water, tiles[0].kind);
    try t.expectEqual(.land, tiles[1].kind);
    try t.expectError(error.InvalidLevel, classify(field, std.math.nan(f64), &tiles));
    try t.expectError(error.InvalidSize, classify(field, 0, tiles[0..1]));
    layer[5] = std.math.nan(f32);
    try t.expectError(error.InvalidHeight, classify(field, -20, &tiles));
    try t.expectEqual(.water, tiles[0].kind);
}

test "land and water traversal preserve deterministic order and first bank" {
    var tiles: [15]Tile = @splat(.{});
    @memset(tiles[6..9], .{ .kind = .water });
    var map = try Survey.init(t.allocator, 5, 3, &tiles);
    defer map.deinit();
    @memset(&tiles, .{}); // The survey owns the data it needs.
    try t.expectEqual(1, map.regions.len);
    try t.expectEqual(0, map.largest.?);
    try t.expectEqualSlices(u32, &.{ 0, 1, 5, 2, 10, 3, 11, 4, 12, 9, 13, 14 }, map.regions[0].cells);
    try t.expectEqualSlices(u32, &.{ 1, 5, 2, 3, 11, 12, 9, 13 }, map.regions[0].shore);
    try t.expectEqualSlices(u32, map.regions[0].shore, map.regions[0].fresh);
    try t.expect(map.regionAt(6) == null);
    var search = Search{ .allocator = t.allocator };
    defer search.deinit();
    const hops = try search.find(&map, 0, .{ .fresh_only = true });
    try t.expectEqualSlices(Hop, &.{
        .{ .cell = 6, .previous = 1 },
        .{ .cell = 7, .previous = 6 },
        .{ .cell = 8, .previous = 7 },
    }, hops);
    try t.expectError(error.InvalidRegion, search.find(&map, 1, .{}));
    try t.expectError(error.InvalidMask, search.find(&map, 0, .{ .islands = &.{} }));
}

test "surface barriers may close a pool without breaking its sea connection" {
    var tiles: [15]Tile = @splat(.{});
    tiles[7].kind = .water;
    tiles[2].kind = .water;
    var search = Search{ .allocator = t.allocator };
    defer search.deinit();
    for ([_]Kind{ .water, .covered, .crossing }) |kind| {
        tiles[2].kind = kind;
        tiles[2].barriers.north = false;
        var map = try Survey.init(t.allocator, 5, 3, &tiles);
        defer map.deinit();
        try t.expect(map.isSea(7));
        try t.expectEqual(0, map.regions[0].fresh.len);
        try t.expectEqual(0, (try search.find(&map, 0, .{ .fresh_only = true })).len);
        try t.expectEqual(@as(usize, @intFromBool(kind != .water)), (try search.find(&map, 0, .{})).len);
        try t.expectEqual(kind == .crossing, map.regionAt(2) != null);
    }
    tiles[2] = .{ .kind = .water, .barriers = .{ .north = true } };
    var closed = try Survey.init(t.allocator, 5, 3, &tiles);
    defer closed.deinit();
    try t.expectEqual(2, (try search.find(&closed, 0, .{})).len);
    tiles[2].barriers = .{ .south = true };
    var split = try Survey.init(t.allocator, 5, 3, &tiles);
    defer split.deinit();
    const single = try search.find(&split, 0, .{});
    try t.expectEqual(1, single.len);
    try t.expectEqual(7, single[0].cell);
}

test "a secondary bank needs explicit access and cannot reach other water" {
    var tiles: [25]Tile = @splat(.{});
    for ([_]usize{ 6, 7, 8, 11, 13, 16, 17, 18 }) |i| tiles[i].kind = .water;
    var map = try Survey.init(t.allocator, 5, 5, &tiles);
    defer map.deinit();
    var search = Search{ .allocator = t.allocator };
    defer search.deinit();
    const allow = Access{ .islands = &.{ false, true } };
    try t.expectEqual(1, map.regionAt(12).?);
    try t.expectEqual(0, (try search.find(&map, 0, .{})).len);
    try t.expectEqual(8, (try search.find(&map, 0, allow)).len);
    try t.expectEqual(0, (try search.find(&map, 1, allow)).len);

    tiles[7].kind = .covered;
    var second = try Survey.init(t.allocator, 5, 5, &tiles);
    defer second.deinit();
    try t.expectEqual(0, (try search.find(&second, 0, allow)).len);
    tiles[7].barriers.south = true;
    var isolated = try Survey.init(t.allocator, 5, 5, &tiles);
    defer isolated.deinit();
    try t.expectEqual(7, (try search.find(&isolated, 0, allow)).len);
}

test "barriers on one side split land symmetrically, ties keep the first region" {
    var map = try Survey.init(t.allocator, 2, 1, &.{ .{}, .{ .barriers = .{ .west = true } } });
    defer map.deinit();
    try t.expectEqual(2, map.regions.len);
    try t.expectEqual(0, map.largest.?);
    var none = try Survey.init(t.allocator, 1, 2, &.{ .{ .kind = .water }, .{ .kind = .obstacle } });
    defer none.deinit();
    try t.expectEqual(0, none.regions.len);
    try t.expect(none.largest == null);
    try t.expect(none.isSea(0) and !none.isSea(1) and !none.isSea(2));
    try t.expectError(error.InvalidSize, Survey.init(t.allocator, 0, 0, &.{}));
    try t.expectError(error.InvalidSize, Survey.init(t.allocator, 2, 3, &.{}));
    try t.expectError(error.Overflow, Survey.init(t.allocator, std.math.maxInt(usize), 2, &.{}));
}

fn allocate(a: Allocator) !void {
    var tiles: [25]Tile = @splat(.{});
    tiles[12].kind = .water;
    var survey = try Survey.init(a, 5, 5, &tiles);
    defer survey.deinit();
    var search = Search{ .allocator = a };
    defer search.deinit();
    _ = try search.find(&survey, 0, .{});
    var values: [36]f32 = undefined;
    for (&values, 0..) |*v, i| v.* = @floatCast(real(i));
    const field = try terrain.HeightField.init(&values, 5, 5, 1);
    var edit = terrain.Edit.init(a);
    defer edit.deinit();
    errdefer std.debug.assert(edit.changes().len == 0);
    _ = try (Erosion{}).preview(field, null, &.{.{ .pick = 12 }}, &edit);
}

test "allocation failures release region, pool and erosion scratch" {
    try t.checkAllAllocationFailures(t.allocator, allocate, .{});
}
