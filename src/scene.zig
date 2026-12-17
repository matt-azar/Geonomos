//! Renderer-independent flat-shaded meshes and instance batches.
//! Winding is counterclockwise from outside. Coordinates are Y-up.
const std = @import("std");
const geometry = @import("geometry.zig");
const Vec3 = geometry.Vec3;
const Transform = geometry.Transform;
const Allocator = std.mem.Allocator;
const HeightField = @import("terrain.zig").HeightField;

pub const Color = extern struct {
    r: u8,
    g: u8,
    b: u8,
    /// Application-defined material selector, independent of the RGB tint.
    material: u8 = 0,

    pub const white = rgb(0xffffff);

    pub fn rgb(hex: u24) Color {
        return .{ .r = @truncate(hex >> 16), .g = @truncate(hex >> 8), .b = @truncate(hex) };
    }
    pub fn tagged(self: Color, material: u8) Color {
        var c = self;
        c.material = material;
        return c;
    }

    pub fn scaled(self: Color, factor: f32) Color {
        var result = self;
        inline for (.{ "r", "g", "b" }) |name| {
            const v: f32 = @floatFromInt(@field(self, name));
            @field(result, name) = @intFromFloat(@min(255, @max(0, v * factor + 0.5)));
        }
        return result;
    }
};

pub const Vertex = extern struct { position: Vec3, normal: Vec3, color: Color };
pub const Instance = extern struct { transform: Transform, tint: Color = .white };

/// Renderer hints shared by the native and WebGL backends. The low eight
/// bits also form the web descriptor flags. A scene revision invalidates
/// all cached data, including shadows and stationary instance lists.
pub const Style = packed struct(u32) {
    moving: bool = false,
    changing_mesh: bool = false,
    blend: bool = false,
    no_shadow: bool = false,
    animated: bool = false,
    two_sided: bool = false,
    detail: bool = false,
    cutaway: bool = false,
    reserved: u24 = 0,
};

/// One UV pair per vertex, origin at the top left. Pixels are RGBA8 and
/// surfaces are opaque. Change the revision when the mapping changes.
pub const Albedo = struct {
    uv: []const [2]f32,
    pixels: []const u8,
    width: u32,
    height: u32,
    repeat: bool = true,

    pub fn valid(self: Albedo, vertex_count: usize) bool {
        return self.width != 0 and self.height != 0 and self.uv.len == vertex_count and
            self.pixels.len % 4 == 0 and @as(u64, self.width) * self.height == self.pixels.len / 4;
    }
};

/// A short-lived, non-owning view. The host may use the original batch,
/// separate slices, or a subset of the instances for a second view.
pub const Draw = struct {
    vertices: [*]const Vertex,
    vertex_count: usize,
    instances: [*]const Instance,
    instance_count: usize,
    style: Style,
    /// Empty for unindexed triangle lists. Indexed topology stays fixed
    /// until the scene revision changes, even if vertex positions move.
    indices: []const u32 = &.{},
    albedo: ?Albedo = null,

    pub fn init(vertices: []const Vertex, instances: []const Instance, style: Style) Draw {
        return .{ .vertices = vertices.ptr, .vertex_count = vertices.len, .instances = instances.ptr, .instance_count = instances.len, .style = style };
    }

    pub fn fromBatch(batch: *const Batch, style: Style) Draw {
        return init(batch.mesh.vertices.items, batch.instances.items, style);
    }
};

pub const Ring = struct { y: f32, radius: f32 };

pub const Mesh = struct {
    allocator: Allocator,
    vertices: std.ArrayList(Vertex) = .empty,

    pub fn init(a: Allocator) Mesh {
        return .{ .allocator = a };
    }
    pub fn deinit(self: *Mesh) void {
        self.vertices.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn clear(self: *Mesh) void {
        self.vertices.clearRetainingCapacity();
    }

    /// Compute local bounds once for a mesh that will be reused across views.
    pub fn bounds(self: *const Mesh) ?geometry.Bounds {
        return boundsOf(self.vertices.items);
    }

    pub fn boundsOf(items: []const Vertex) ?geometry.Bounds {
        if (items.len == 0) return null;
        var lo = items[0].position;
        var hi = lo;
        for (items[1..]) |item| {
            const p = item.position;
            lo = .init(@min(lo.x, p.x), @min(lo.y, p.y), @min(lo.z, p.z));
            hi = .init(@max(hi.x, p.x), @max(hi.y, p.y), @max(hi.z, p.z));
        }
        return .{ .min = lo, .max = hi };
    }

    /// Coincident edges produce no geometry, as at a cone's tip.
    pub fn triangle(self: *Mesh, a: Vec3, b: Vec3, c: Vec3, color: Color) !void {
        const face = b.minus(a).cross(c.minus(a));
        const length = face.length();
        if (!std.math.isFinite(length)) return error.InvalidVertex;
        if (length == 0) return;
        const normal = face.scale(1 / length);
        const out = try self.vertices.addManyAsSlice(self.allocator, 3);
        for (out, [_]Vec3{ a, b, c }) |*v, position| v.* = .{ .position = position, .normal = normal, .color = color };
    }

    pub fn quad(self: *Mesh, a: Vec3, b: Vec3, c: Vec3, d: Vec3, color: Color) !void {
        const len = self.vertices.items.len;
        errdefer self.vertices.shrinkRetainingCapacity(len);
        try self.triangle(a, b, c, color);
        try self.triangle(a, c, d, color);
    }

    pub fn terrainCell(self: *Mesh, field: HeightField, x: usize, z: usize, color: Color) !void {
        if (x >= field.width or z >= field.depth) return error.InvalidCell;
        const len = self.vertices.items.len;
        errdefer self.vertices.shrinkRetainingCapacity(len);
        for (field.triangles(x, z)) |p| try self.triangle(p[0], p[1], p[2], color);
    }

    /// Transform a unit box centered at the origin.
    pub fn box(self: *Mesh, frame: Transform, color: Color) !void {
        var corners: [8]Vec3 = undefined;
        for (&corners, 0..) |*p, i| {
            p.* = frame.point(.init(
                if (i & 1 == 0) -0.5 else 0.5,
                if (i & 2 == 0) -0.5 else 0.5,
                if (i & 4 == 0) -0.5 else 0.5,
            ));
        }
        const len = self.vertices.items.len;
        errdefer self.vertices.shrinkRetainingCapacity(len);
        for ([_][4]u8{
            .{ 0, 2, 3, 1 }, .{ 4, 5, 7, 6 },
            .{ 0, 1, 5, 4 }, .{ 2, 6, 7, 3 },
            .{ 0, 4, 6, 2 }, .{ 1, 3, 7, 5 },
        }) |f| try self.quad(corners[f[0]], corners[f[1]], corners[f[2]], corners[f[3]], color);
    }

    /// Sweep a bottom-to-top profile about local Y. Use zero-radius rings
    /// for tips or end caps. The final seam reuses angle zero exactly.
    pub fn revolve(self: *Mesh, frame: Transform, sides: u16, profile: []const Ring, color: Color) !void {
        if (sides < 3 or profile.len < 2) return error.InvalidProfile;
        for (profile) |r| if (r.radius < 0 or !std.math.isFinite(r.radius) or !std.math.isFinite(r.y)) return error.InvalidProfile;
        const len = self.vertices.items.len;
        errdefer self.vertices.shrinkRetainingCapacity(len);
        var a = Vec3.init(1, 0, 0);
        const step = (2 * std.math.pi) / @as(f32, @floatFromInt(sides));
        for (1..@as(usize, sides) + 1) |i| {
            const angle = step * @as(f32, @floatFromInt(i));
            const b = if (i == sides) Vec3.init(1, 0, 0) else Vec3.init(@cos(angle), 0, @sin(angle));
            var pa = rim(frame, a, profile[0]);
            var pb = rim(frame, b, profile[0]);
            for (profile[1..]) |ring| {
                const qa = rim(frame, a, ring);
                const qb = rim(frame, b, ring);
                try self.quad(pa, qa, qb, pb, color);
                pa = qa;
                pb = qb;
            }
            a = b;
        }
    }

    fn rim(frame: Transform, direction: Vec3, ring: Ring) Vec3 {
        return frame.point(.init(direction.x * ring.radius, ring.y, direction.z * ring.radius));
    }
};

/// Store a single mesh with many independently oriented and tinted copies.
/// Editing a mesh does not invalidate the instance list or vice versa.
pub const Batch = struct {
    mesh: Mesh,
    instances: std.ArrayList(Instance) = .empty,

    pub fn init(a: Allocator) Batch {
        return .{ .mesh = .init(a) };
    }
    pub fn deinit(self: *Batch) void {
        self.instances.deinit(self.mesh.allocator);
        self.mesh.deinit();
        self.* = undefined;
    }
    pub fn reset(self: *Batch) void {
        self.instances.clearRetainingCapacity();
    }
    /// Collect visible instances in insertion order. Supply the mesh's
    /// local bounds and enough extra margin for any shader deformation.
    /// On short output the written prefix is scratch.
    pub fn visible(self: *const Batch, camera: geometry.Camera, bounds: geometry.Bounds, margin: f32, out: []Instance) ![]const Instance {
        if (margin < 0 or !std.math.isFinite(margin)) return error.InvalidMargin;
        var n: usize = 0;
        for (self.instances.items) |item| {
            if (!bounds.visible(camera, item.transform, margin)) continue;
            if (n == out.len) return error.BufferTooSmall;
            out[n] = item;
            n += 1;
        }
        return out[0..n];
    }

    pub fn place(self: *Batch, frame: Transform, tint: Color) !void {
        try self.instances.append(self.mesh.allocator, .{ .transform = frame, .tint = tint });
    }
};

const t = std.testing;

test "draw views borrow the data and preserve the renderer ABI" {
    var b = Batch.init(t.allocator);
    defer b.deinit();
    try b.mesh.box(.identity, .white);
    try b.place(.identity, .white);
    const draw = Draw.fromBatch(&b, .{ .moving = true, .blend = true, .two_sided = true, .cutaway = true });
    try t.expect(draw.vertices == b.mesh.vertices.items.ptr);
    try t.expect(draw.instances == b.instances.items.ptr);
    try t.expectEqual(36, draw.vertex_count);
    try t.expectEqual(1, draw.instance_count);
    try t.expectEqual(@as(u32, 165), @as(u32, @bitCast(draw.style)));
    try t.expectEqual(0, draw.indices.len);
    try t.expectEqual(28, @sizeOf(Vertex));
    try t.expectEqual(52, @sizeOf(Instance));
}
test "mesh winding, face normals, seams and instance reuse" {
    var batch = Batch.init(t.allocator);
    defer batch.deinit();
    const mesh = &batch.mesh;
    try mesh.box(Transform.identity.yaw(0.4).scaled(.init(1, 2, 3)), .white);
    try t.expectEqual(36, mesh.vertices.items.len);
    for (mesh.vertices.items) |v| {
        try t.expect(v.normal.dot(v.position) > 0);
        try t.expectApproxEqAbs(1, v.normal.length(), 0.000001);
    }
    mesh.clear();
    try mesh.revolve(.identity, 8, &.{
        .{ .y = -1, .radius = 0 }, .{ .y = -1, .radius = 1 }, .{ .y = 1, .radius = 0 },
    }, Color.rgb(0xffcc55).tagged(1));
    try t.expectEqual(48, mesh.vertices.items.len);
    for (mesh.vertices.items) |v| {
        try t.expect(v.normal.dot(v.position) > 0);
        try t.expectEqual(1, v.color.material);
    }
    try t.expectError(error.InvalidProfile, mesh.revolve(.identity, 2, &.{}, .white));
    try t.expectError(error.InvalidVertex, mesh.triangle(.init(0, 0, 0), .init(1, 0, 0), .init(1, std.math.inf(f32), 0), .white));
    try batch.place(.identity, .white);
    try batch.place(.at(.init(1, 3, 5)), .rgb(0xff6600));
    try t.expectEqual(2, batch.instances.items.len);
    batch.reset();
    try t.expectEqual(0, batch.instances.items.len);
    try t.expectEqual(48, mesh.vertices.items.len);
    try t.expectEqual(28, @sizeOf(Vertex));
    try t.expectEqual(52, @sizeOf(Instance));
}

test "rendered terrain follows the sample and pick diagonal" {
    const field = try HeightField.init(&.{ 1, 2, 3, 0 }, 1, 1, 2);
    var mesh = Mesh.init(t.allocator);
    defer mesh.deinit();
    try mesh.terrainCell(field, 0, 0, .white);
    try t.expectEqual(6, mesh.vertices.items.len);
    for (field.triangles(0, 0), 0..) |tri, i| {
        for (tri, 0..) |p, j| {
            const vertex = mesh.vertices.items[i * 3 + j];
            try t.expectEqualDeep(p, vertex.position);
            try t.expect(vertex.normal.y > 0);
        }
    }
}

test "orthographic culling includes touching, translated and rotated boxes in stable order" {
    var batch = Batch.init(t.allocator);
    defer batch.deinit();
    try t.expect(batch.mesh.bounds() == null);
    try batch.mesh.box(.identity, .white);
    const bounds = batch.mesh.bounds().?;
    const camera = try geometry.Camera.orbit(.init(0, 0, 0), 0, 0, 10, 2);
    try batch.place(.at(.init(10.51, 0, -11)), .white);
    try batch.place(.at(.init(10.5, 0, 0)), .rgb(0x102030));
    try batch.place(Transform.at(.init(1, 5.6, 3)).roll(0.7), .rgb(0x304050));
    try batch.place(.at(.init(-19, -5, -30)), .white);
    try batch.place(Transform.at(.init(18, -2, 2)).scaled(.init(17, 1, 1)), .rgb(0xaaaaaa));
    var out: [5]Instance = undefined;
    const visible = try batch.visible(camera, bounds, 0, &out);
    try t.expectEqual(3, visible.len);
    for (visible, [_]usize{ 1, 2, 4 }) |got, i| try t.expectEqualDeep(batch.instances.items[i], got);
    try t.expectEqual(4, (try batch.visible(camera, bounds, 0.1, &out)).len);
    try t.expectError(error.BufferTooSmall, batch.visible(camera, bounds, 0, out[0..1]));
}
