//! Borrowed corner heights, independent of mesh generation and rendering.
const std = @import("std");
const geometry = @import("geometry.zig");
const Vec3 = geometry.Vec3;
const Ray = geometry.Ray;
pub const Cell = struct { low: f32, high: f32, center: f32 };
pub const Hit = struct { x: usize, z: usize, point: Vec3, t: f32 };

fn clip(origin: f32, direction: f32, limit: f32, start: *f32, end: *f32) bool {
    if (direction == 0) return origin >= 0 and origin <= limit;
    const a = -origin / direction;
    const b = (limit - origin) / direction;
    start.* = @max(start.*, @min(a, b));
    end.* = @min(end.*, @max(a, b));
    return start.* <= end.*;
}

fn boundary(i: usize, side: f32, origin: f32, dir: f32) f32 {
    if (dir == 0) return std.math.inf(f32);
    const next: f32 = @floatFromInt(i + @as(usize, @intFromBool(dir > 0)));
    return (next * side - origin) / dir;
}

pub const HeightField = struct {
    heights: []const f32,
    width: usize,
    depth: usize,
    cell: f64,

    /// Width and depth count cells. Heights contain one extra column and row.
    pub fn init(heights: []const f32, width: usize, depth: usize, cell: f64) !HeightField {
        if (width == 0 or depth == 0 or !std.math.isFinite(cell) or cell <= 0) return error.InvalidSize;
        const corners = try std.math.mul(usize, try std.math.add(usize, width, 1), try std.math.add(usize, depth, 1));
        if (corners != heights.len) return error.InvalidCornerCount;
        return .{ .heights = heights, .width = width, .depth = depth, .cell = cell };
    }

    pub fn corner(self: *const HeightField, x: usize, z: usize) Vec3 {
        const unit: f32 = @floatCast(self.cell);
        return Vec3.init(@as(f32, @floatFromInt(x)) * unit, self.heights[z * (self.width + 1) + x], @as(f32, @floatFromInt(z)) * unit);
    }

    /// The two upward-facing triangles in the same order as heightAt.
    pub fn triangles(self: *const HeightField, x: usize, z: usize) [2][3]Vec3 {
        const nw = self.corner(x, z);
        const se = self.corner(x + 1, z + 1);
        return .{ .{ nw, se, self.corner(x + 1, z) }, .{ nw, self.corner(x, z + 1), se } };
    }

    pub fn sampleCell(self: *const HeightField, x: usize, z: usize) Cell {
        const i = z * (self.width + 1) + x;
        const nw = self.heights[i];
        const ne = self.heights[i + 1];
        const sw = self.heights[i + self.width + 1];
        const se = self.heights[i + self.width + 2];
        return .{ .low = @min(nw, ne, sw, se), .high = @max(nw, ne, sw, se), .center = (nw + se) * 0.5 };
    }

    pub fn pick(self: *const HeightField, ray: Ray) ?Hit {
        if (!ray.origin.finite() or !ray.direction.finite() or ray.direction.dot(ray.direction) == 0) return null;
        const side: f32 = @floatCast(self.cell);
        if (!std.math.isFinite(side) or side <= 0) return null;
        const w: f32 = @floatFromInt(self.width);
        const h: f32 = @floatFromInt(self.depth);
        var start: f32 = 0;
        var end: f32 = std.math.inf(f32);
        if (!clip(ray.origin.x, ray.direction.x, side * w, &start, &end) or
            !clip(ray.origin.z, ray.direction.z, side * h, &start, &end) or
            !std.math.isFinite(start)) return null;
        const entry = ray.at(start);
        if (!entry.finite()) return null;
        var x: usize = @intFromFloat(std.math.clamp(@floor(entry.x / side), 0, w - 1));
        var z: usize = @intFromFloat(std.math.clamp(@floor(entry.z / side), 0, h - 1));

        // Traverse in ray order through the projected XZ grid. Recomputing
        // each crossing avoids accumulating error on long shallow rays.
        while (true) {
            const tx = boundary(x, side, ray.origin.x, ray.direction.x);
            const tz = boundary(z, side, ray.origin.z, ray.direction.z);
            const stop = @min(tx, tz, end);
            var nearest: f32 = std.math.inf(f32);
            for (self.triangles(x, z)) |tri| {
                if (ray.intersect(tri[0], tri[1], tri[2])) |d| {
                    if (d >= start - 0.0001 and d <= stop + 0.0001) nearest = @min(d, nearest);
                }
            }
            if (std.math.isFinite(nearest)) return .{ .x = x, .z = z, .point = ray.at(nearest), .t = nearest };
            if (stop >= end) return null;
            start = stop;
            if (tx <= tz) {
                if (ray.direction.x > 0) {
                    x += 1;
                    if (x >= self.width) return null;
                } else if (x == 0) return null else x -= 1;
            }
            if (tz <= tx) {
                if (ray.direction.z > 0) {
                    z += 1;
                    if (z >= self.depth) return null;
                } else if (z == 0) return null else z -= 1;
            }
        }
    }

    // Match the original 0.001-cell inset at the far edges.
    fn coord(value: f64, size: usize) f64 {
        return @max(0.0, @min(@as(f64, @floatFromInt(size)) - 0.001, value));
    }

    /// Sample the triangle on either side of the NW-SE diagonal.
    pub fn heightAt(self: *const HeightField, wx: f64, wz: f64) f64 {
        const x = coord(wx / self.cell, self.width);
        const z = coord(wz / self.cell, self.depth);
        const col: usize = @intFromFloat(x);
        const row: usize = @intFromFloat(z);
        const dx = x - @as(f64, @floatFromInt(col));
        const dz = z - @as(f64, @floatFromInt(row));
        const stride = self.width + 1;
        const i = row * stride + col;
        const nw: f64 = self.heights[i];
        const se: f64 = self.heights[i + stride + 1];
        if (dx >= dz) {
            const ne: f64 = self.heights[i + 1];
            return nw + (ne - nw) * dx + (se - ne) * dz;
        }
        const sw: f64 = self.heights[i + stride];
        return nw + (se - sw) * dx + (sw - nw) * dz;
    }
};

test "two triangles, edited corners, and clamped boundaries" {
    var corners = [_]f32{ 0, 4, 0, 8, 2, 0 };
    const field = try HeightField.init(&corners, 2, 1, 2);
    try std.testing.expectEqual(2.5, field.heightAt(1.5, 0.5));
    try std.testing.expectEqual(4.5, field.heightAt(0.5, 1.5));
    try std.testing.expectEqual(1, field.heightAt(1, 1));
    corners[1] = 8;
    try std.testing.expectEqual(8, field.heightAt(2, -1));
    try std.testing.expectApproxEqAbs(0.008, field.heightAt(5, 0), 1e-12);
    try std.testing.expectError(error.InvalidCornerCount, HeightField.init(&corners, 1, 1, 1));
    try std.testing.expectError(error.InvalidSize, HeightField.init(&corners, 2, 1, 0));
}

test "picking returns the closest triangle from any direction" {
    const t = std.testing;
    var values: [9 * 13]f32 = undefined;
    for (&values, 0..) |*y, i| y.* = @as(f32, @floatFromInt((i * 19) % 11)) * 0.4;
    const landscape = try HeightField.init(&values, 8, 12, 1.5);
    for (0..128) |i| {
        var random = @import("rng.zig").at(33, i, 5, 4);
        const origin = Vec3.init(@floatCast(random.range(-8, 18)), @floatCast(random.range(-2, 20)), @floatCast(random.range(-10, 22)));
        const target = Vec3.init(@floatCast(random.range(-3, 15)), 2, @floatCast(random.range(-4, 22)));
        const ray = Ray{ .origin = origin, .direction = target.minus(origin).unit() };
        var nearest = std.math.inf(f32);
        for (0..landscape.depth) |z| {
            for (0..landscape.width) |x| {
                for (landscape.triangles(x, z)) |tri| {
                    if (ray.intersect(tri[0], tri[1], tri[2])) |d| nearest = @min(d, nearest);
                }
            }
        }
        const hit = landscape.pick(ray);
        try t.expectEqual(std.math.isFinite(nearest), hit != null);
        if (hit) |h| try t.expectApproxEqAbs(nearest, h.t, 0.0002);
    }
    const downward = Vec3.init(0, -1, 0);
    try t.expect(landscape.pick(.{ .origin = Vec3.init(-2, 20, 2), .direction = downward }) == null);
    try t.expectEqual(7, landscape.pick(.{ .origin = Vec3.init(12, 20, 18), .direction = downward }).?.x);
    for (0..landscape.depth) |z| for (0..landscape.width) |x| {
        const wx = (@as(f32, @floatFromInt(x)) + 0.5) * 1.5;
        const wz = (@as(f32, @floatFromInt(z)) + 0.5) * 1.5;
        const hit = landscape.pick(.{ .origin = Vec3.init(wx, 15, wz), .direction = downward }).?;
        try t.expectApproxEqAbs(landscape.heightAt(wx, wz), @as(f64, hit.point.y), 0.00001);
        try t.expectApproxEqAbs(landscape.sampleCell(x, z).center, hit.point.y, 0.00001);
    };
}

pub const Edit = @import("layout.zig").Plan(f32);

/// Half-open rectangle of cells sharing at least one edited corner.
pub const Dirty = struct { x0: usize, z0: usize, x1: usize, z1: usize };

pub const Brush = struct {
    x: f64,
    z: f64,
    radius: f64,
    operation: union(enum) { shift: f32, level: f32 },
    /// Optional mask in corner order. Nonzero corners are protected.
    locked: ?[]const u8 = null,
    /// Smoothstep and edge weight support grading and basin excavation.
    falloff: enum { quartic, smoothstep } = .quartic,
    strength: f64 = 1,
    edge_weight: f64 = 0,
    min: f32 = -std.math.floatMax(f32),
    max: f32 = std.math.floatMax(f32),

    fn bound(v: f64, limit: usize) usize {
        return @intFromFloat(std.math.clamp(v, 0, @as(f64, @floatFromInt(limit))));
    }

    /// Prepare a smooth circular brush with world-space radius. A failed
    /// preview clears the plan. No writes occur until the caller commits.
    pub fn preview(self: Brush, field: HeightField, edit: *Edit) !?Dirty {
        edit.clear();
        errdefer edit.clear();
        if (self.locked) |mask| if (mask.len != field.heights.len) return error.InvalidMask;
        if (!(self.strength >= 0 and self.strength <= 1 and self.edge_weight >= 0 and self.edge_weight <= 1)) return error.InvalidBrush;
        const amount = switch (self.operation) {
            .shift, .level => |v| v,
        };
        if (!std.math.isFinite(self.x) or !std.math.isFinite(self.z) or
            !std.math.isFinite(self.radius) or self.radius <= 0 or !std.math.isFinite(amount) or
            !std.math.isFinite(self.min) or !std.math.isFinite(self.max) or self.min > self.max)
            return error.InvalidBrush;
        const x0 = bound(@floor((self.x - self.radius) / field.cell), field.width);
        const x1 = bound(@ceil((self.x + self.radius) / field.cell), field.width);
        const z0 = bound(@floor((self.z - self.radius) / field.cell), field.depth);
        const z1 = bound(@ceil((self.z + self.radius) / field.cell), field.depth);
        var dirty = Dirty{ .x0 = field.width, .x1 = 0, .z0 = field.depth, .z1 = 0 };
        for (z0..z1 + 1) |z| for (x0..x1 + 1) |x| {
            const dx = (@as(f64, @floatFromInt(x)) * field.cell - self.x) / self.radius;
            const dz = (@as(f64, @floatFromInt(z)) * field.cell - self.z) / self.radius;
            const d2 = dx * dx + dz * dz;
            if (d2 > 1) continue;
            const t = 1 - @sqrt(d2);
            const weight = switch (self.falloff) {
                .quartic => (1 - d2) * (1 - d2),
                .smoothstep => t * t * (3 - 2 * t),
            };
            const strength = self.strength * (self.edge_weight + (1 - self.edge_weight) * weight);
            if (strength == 0) continue;
            const index = z * (field.width + 1) + x;
            if (self.locked) |mask| if (mask[index] != 0) continue;
            const before: f64 = field.heights[index];
            if (!std.math.isFinite(before)) return error.InvalidHeight;
            const delta: f64 = switch (self.operation) {
                .shift => amount,
                .level => amount - before,
            };
            const after: f32 = @floatCast(std.math.clamp(before + strength * delta, self.min, self.max));
            if (after == before) continue;
            try edit.set(field.heights, index, after);
            dirty.x0 = @min(dirty.x0, x -| 1);
            dirty.z0 = @min(dirty.z0, z -| 1);
            dirty.x1 = @max(dirty.x1, @min(field.width, x + 1));
            dirty.z1 = @max(dirty.z1, @min(field.depth, z + 1));
        };
        return if (edit.changes().len == 0) null else dirty;
    }
};

test "a clipped brush dirties neighboring cells, clamps and undoes" {
    const t = std.testing;
    var heights: [30]f32 = @splat(4);
    const field = try HeightField.init(&heights, 5, 4, 2);
    var edit = Edit.init(t.allocator);
    defer edit.deinit();
    var brush = Brush{ .x = 0, .z = 0, .radius = 2.5, .operation = .{ .shift = -5 }, .min = 1 };
    const dirty = (try brush.preview(field, &edit)).?;
    try t.expectEqualDeep(Dirty{ .x0 = 0, .z0 = 0, .x1 = 2, .z1 = 2 }, dirty);
    try t.expectEqual(4, heights[0]);
    try edit.apply(&heights, .forward);
    try t.expectEqual(1, heights[0]);
    try t.expect(heights[1] > 1 and heights[1] < 4);
    try t.expectEqual(4, heights[7]);
    try edit.apply(&heights, .reverse);
    for (heights) |h| try t.expectEqual(4, h);
    brush.operation = .{ .level = 4 };
    try t.expect(try brush.preview(field, &edit) == null);
    brush.radius = -1;
    try t.expectError(error.InvalidBrush, brush.preview(field, &edit));
}

/// Stable scatter across a drag. The occupancy mask may include buffers
/// around existing sites. Output is in row order. Discard scratch on error.
pub const Scatter = struct {
    center: @import("layout.zig").Point,
    radius: u8,
    spacing: u8,
    density: f64,
    stroke: u32,

    pub fn plan(self: Scatter, width: u16, depth: u16, blocked: []const u8, scratch: []@import("layout.zig").Point) ![]const @import("layout.zig").Point {
        if (self.center.x >= width or self.center.z >= depth or blocked.len != @as(usize, width) * depth or !(self.density >= 0 and self.density <= 1)) return error.InvalidScatter;
        const x0 = self.center.x -| self.radius;
        const z0 = self.center.z -| self.radius;
        const x1 = @min(width - 1, self.center.x +| self.radius);
        const z1 = @min(depth - 1, self.center.z +| self.radius);
        var n: usize = 0;
        for (z0..z1 + 1) |z| site: for (x0..x1 + 1) |x| {
            const dx: i64 = @as(i64, @intCast(x)) - self.center.x;
            const dz: i64 = @as(i64, @intCast(z)) - self.center.z;
            if (dx * dx + dz * dz > @as(i64, self.radius) * (@as(i64, self.radius) + 1) or blocked[z * width + x] != 0) continue;
            const a = @as(i64, @intCast(x)) * 29 + 7 + @as(i64, self.stroke) * 131;
            const b = @as(i64, @intCast(z)) * 53 + 11 + @as(i64, self.stroke) * 77;
            const h = (a *% 73856093) ^ (b *% 19349663);
            const draw = (h ^ (h >> 13)) *% 1274126177;
            if (self.density < 1 and @as(f64, @floatFromInt(draw & 0xffff)) >= self.density * 65535) continue;
            var i = n;
            while (i > 0) {
                i -= 1;
                const prev = scratch[i];
                if (z - prev.z > self.spacing) break;
                if (@max(x, prev.x) - @min(x, prev.x) <= self.spacing) continue :site;
            }
            if (n >= scratch.len) return error.ShortScratch;
            scratch[n] = .{ .x = @intCast(x), .z = @intCast(z) };
            n += 1;
        };
        return scratch[0..n];
    }
};
test "basin grading leaves protected corners unchanged through undo" {
    const check = std.testing;
    var heights: [25]f32 = @splat(2);
    var mask: [25]u8 = @splat(0);
    mask[11] = 1;
    const field = try HeightField.init(&heights, 4, 4, 1);
    var edit = Edit.init(check.allocator);
    defer edit.deinit();
    const brush = Brush{ .x = 2, .z = 2, .radius = 2, .operation = .{ .level = -2 }, .strength = 0.75, .falloff = .smoothstep, .locked = &mask };
    _ = try brush.preview(field, &edit);
    try edit.apply(&heights, .forward);
    try check.expectEqual(-1, heights[12]);
    try check.expectEqual(2, heights[11]);
    try check.expectEqual(0.5, heights[13]);
    try edit.apply(&heights, .reverse);
    try check.expectEqual(2, heights[12]);
}
test "scatter respects spacing, clipped edges and repeatability" {
    const check = std.testing;
    var cells: [64]u8 = @splat(0);
    cells[0] = 1;
    var a: [64]@import("layout.zig").Point = undefined;
    var b: @TypeOf(a) = undefined;
    const brush = Scatter{ .center = .{ .x = 1, .z = 1 }, .radius = 6, .stroke = 32, .density = 0.7, .spacing = 1 };
    const sites = try brush.plan(8, 8, &cells, &a);
    try check.expectEqualSlices(@TypeOf(a[0]), sites, try brush.plan(8, 8, &cells, &b));
    try check.expect(sites.len > 1);
    for (sites, 0..) |p, i| {
        try check.expect(p.index(8) != 0);
        for (sites[0..i]) |q| try check.expect(p.z - q.z > 1 or @max(p.x, q.x) - @min(p.x, q.x) > 1);
    }
}
