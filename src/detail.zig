//! Index-only detail reduction for static or animated triangle lists.
const std = @import("std");
const V = @import("geometry.zig").Vec3;
const Part = @import("model.zig").Part;
const t = std.testing;
const Position = [3]u32;
fn bits(x: f32) u32 {
    return if (x == 0) 0 else @bitCast(x);
}
fn key(p: V) Position {
    return .{ bits(p.x), bits(p.y), bits(p.z) };
}
const Cluster = struct {
    cell: [3]u16,
    joint: u16,
    uv: [4]i32,
    material: u8,
};

/// Return a caller-owned index list into the same vertices. Duplicate
/// positions are pinned to prevent cracks across split UVs and hard edges.
/// Fall back to the full list if the entire part would collapse.
pub fn reduce(a: std.mem.Allocator, part: Part, resolution: u16) ![]u32 {
    const n = part.vertices.len;
    const count = if (part.indices.len != 0) part.indices.len else n;
    if (resolution == 0 or n == 0 or n > std.math.maxInt(u32) or count % 3 != 0) return error.InvalidMesh;
    for ([_]usize{ part.uv.len, part.uv2.len, part.influences.len }) |len| if (len != 0 and len != n) return error.InvalidMesh;
    var duplicates: std.AutoHashMapUnmanaged(Position, bool) = .empty;
    defer duplicates.deinit(a);
    var lo = part.vertices[0].position;
    var hi = lo;
    for (part.vertices) |vertex| {
        const p = vertex.position;
        if (!p.finite()) return error.InvalidPosition;
        const hit = try duplicates.getOrPut(a, key(p));
        hit.value_ptr.* = hit.found_existing;
        lo = .init(@min(lo.x, p.x), @min(lo.y, p.y), @min(lo.z, p.z));
        hi = .init(@max(hi.x, p.x), @max(hi.y, p.y), @max(hi.z, p.z));
    }
    const size = hi.minus(lo);
    if (!size.finite()) return error.InvalidPosition;
    const extent = @max(size.x, size.y, size.z, std.math.floatMin(f32));
    const remap = try a.alloc(u32, n);
    defer a.free(remap);
    var groups: std.AutoHashMapUnmanaged(Cluster, u32) = .empty;
    defer groups.deinit(a);
    for (part.vertices, 0..) |v, i| {
        const id: u32 = @intCast(i);
        if (duplicates.get(key(v.position)).?) {
            remap[i] = id;
            continue;
        }
        const p = v.position.minus(lo);
        var c = Cluster{ .cell = undefined, .joint = 0, .uv = @splat(0), .material = v.color.material };
        for (&c.cell, [_]f32{ p.x, p.y, p.z }) |*q, x| q.* = @intFromFloat((x / extent) * @as(f32, @floatFromInt(resolution)));
        for ([_][]const [2]f32{ part.uv, part.uv2 }, 0..) |coords, set| {
            if (coords.len == 0) continue;
            for (coords[i], 0..) |uv, j| {
                const b = @floor(uv * 12);
                if (!(b >= -2147483648 and b < 2147483648)) return error.InvalidUV;
                c.uv[set * 2 + j] = @intFromFloat(b);
            }
        }
        if (part.influences.len != 0) {
            const skin = part.influences[i];
            var best: usize = 0;
            for (1..4) |k| {
                if (skin.weights[k] > skin.weights[best]) best = k;
            }
            c.joint = skin.joints[best];
        }
        const entry = try groups.getOrPut(a, c);
        if (!entry.found_existing) entry.value_ptr.* = id;
        remap[i] = entry.value_ptr.*;
    }
    var out: std.ArrayList(u32) = .empty;
    defer out.deinit(a);
    try out.ensureTotalCapacity(a, count);
    for (0..count / 3) |i| {
        var tri: [3]u32 = undefined;
        for (&tri, 0..) |*v, k| {
            const j = 3 * i + k;
            const src = if (part.indices.len != 0) part.indices[j] else j;
            if (src >= n) return error.InvalidIndex;
            v.* = remap[src];
        }
        if (tri[0] != tri[1] and tri[0] != tri[2] and tri[1] != tri[2]) out.appendSliceAssumeCapacity(&tri);
    }
    if (out.items.len == 0) {
        for (0..count) |j| out.appendAssumeCapacity(if (part.indices.len != 0) part.indices[j] else @intCast(j));
    }
    return out.toOwnedSlice(a);
}

pub const Foliage = struct {
    base: V,
    height: f32,
    radius: f32,
    pub fn distant(self: Foliage, camera: @import("perspective.zig").Camera, threshold: f32, previous: bool) bool {
        const span = camera.coverage(.{ .center = self.base.plus(.init(0, self.height / 2, 0)), .radius = @max(self.radius, self.height / 2) });
        return @import("perspective.zig").distant(span, threshold, 0.08, previous);
    }
    /// Fade weight in [0,1]. Use a pair of ellipsoids so the camera can
    /// look under a crown without hiding the whole tree.
    pub fn obstruction(self: Foliage, eye: V, target: V, tracking: bool) f32 {
        const ray = target.minus(eye);
        const distance = ray.length();
        const limit: f32 = if (tracking) 76 else 36;
        if (!(distance > 0 and distance < limit and self.radius > 0 and self.height > 0) or !self.base.finite()) return 0;
        const margin = std.math.clamp(distance * 0.15, 0.55, 1.9);
        const end: f32 = if (tracking) 0.985 else 0.84;
        const crown = self.overlap(eye, ray, 0.64, self.radius + margin, 0.42 * self.height + margin, end);
        const trunk = self.overlap(eye, ray, 0.36, 0.12 * self.radius + margin, 0.44 * self.height + 0.1, end);
        return @max(crown, trunk) * smooth((limit - distance) / 12);
    }
    fn smooth(v: f32) f32 {
        const x = std.math.clamp(v, 0, 1);
        return x * x * (3 - 2 * x);
    }
    fn overlap(self: Foliage, eye: V, ray: V, h: f32, w: f32, y: f32, end: f32) f32 {
        const p = eye.minus(self.base.plus(.init(0, h * self.height, 0)));
        const start = V.init(p.x / w, p.y / y, p.z / w);
        const dir = V.init(ray.x / w, ray.y / y, ray.z / w);
        const at = std.math.clamp(-dir.dot(start) / @max(1e-6, dir.dot(dir)), 0, end);
        return 1 - smooth((start.plus(dir.scale(at)).length() - 0.8) / 0.35);
    }
};

fn fixture(a: std.mem.Allocator) !void {
    var v: [5]@import("scene.zig").Vertex = undefined;
    for (&v, [_]V{ .init(0, 0, 0), .init(0.01, 0, 0), .init(0, 1, 0), .init(1, 0, 0), .init(0, 0, 0) }) |*vertex, pos| vertex.* = .{ .position = pos, .normal = .init(0, 0, 1), .color = .white };
    var part = Part{ .vertices = v[0..4], .indices = &.{ 0, 1, 2, 1, 3, 2 }, .double_sided = false };
    const short = try reduce(a, part, 32);
    defer a.free(short);
    try t.expectEqualSlices(u32, &.{ 0, 3, 2 }, short);
    part.vertices = &v;
    const pinned = try reduce(a, part, 32);
    defer a.free(pinned);
    try t.expectEqualSlices(u32, part.indices, pinned);
}
test "cluster, pin seams and release scratch on allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, fixture, .{});
}
test "only foreground trees yield to the camera" {
    const tree = Foliage{ .base = .init(0, 0, 0), .radius = 1, .height = 5 };
    try t.expectEqual(1, tree.obstruction(.init(0, 3, 9), .init(0, 3, -8), true));
    try t.expectEqual(0, tree.obstruction(.init(0, 3, 9), .init(0, 3, 5), true));
    try t.expectEqual(0, tree.obstruction(.init(0, 3, 20), .init(0, 3, -20), false));
}
