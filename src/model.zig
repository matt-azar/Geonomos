//! Immutable model data and allocation-free pose sampling. All transforms
//! use a right-handed Y-up frame. Clip times are in seconds.
const std = @import("std");
const geo = @import("geometry.zig");
const scene = @import("scene.zig");
const V = geo.Vec3;
const Q = geo.Quat;
const Transform = geo.Transform;
const Bounds = geo.Bounds;
const Allocator = std.mem.Allocator;

pub const Local = struct {
    translation: V = .init(0, 0, 0),
    rotation: Q = .identity,
    scale: V = .init(1, 1, 1),

    pub fn transform(self: Local) Transform {
        var result = self.rotation.transform().scaled(self.scale);
        result.pos = self.translation;
        return result;
    }

    pub fn blend(a: Local, b: Local, t: f32) Local {
        return .{
            .translation = a.translation.scale(1 - t).plus(b.translation.scale(t)),
            .scale = a.scale.scale(1 - t).plus(b.scale.scale(t)),
            .rotation = a.rotation.slerp(b.rotation, t),
        };
    }
};

pub const Node = struct {
    name: []const u8,
    parent: ?u32 = null,
    rest: Local = .{},
    fixed: ?Transform = null,
    mesh: ?u32 = null,
    skin: ?u32 = null,
    visible: bool = false,
};

/// The joint list is a palette. Its indices can differ from both node IDs
/// and hierarchy traversal order.
pub const Skin = struct {
    pub const Joint = struct {
        node: u32,
        inverse_bind: Transform = .identity,
    };
    skeleton: ?u32,
    joints: []const Joint,
};

pub const Influence = struct {
    joints: [4]u16,
    weights: [4]f32,

    fn deform(self: Influence, palette: []const Transform, vertex: scene.Vertex) !scene.Vertex {
        const zero = V.init(0, 0, 0);
        var frame = Transform{ .x = zero, .y = zero, .z = zero };
        for (self.joints, self.weights) |id, weight| {
            if (weight == 0) continue;
            const m = palette[id];
            frame.pos = frame.pos.plus(m.pos.scale(weight));
            frame.x = frame.x.plus(m.x.scale(weight));
            frame.y = frame.y.plus(m.y.scale(weight));
            frame.z = frame.z.plus(m.z.scale(weight));
        }
        const point = frame.point(vertex.position);
        // Inverse transpose of the linear blend, up to a positive scale.
        // A collapsed blend can lose the normal. Keep the rest normal there.
        const cofactor = frame.y.cross(frame.z);
        const n = vertex.normal;
        var normal = cofactor.scale(n.x).plus(frame.z.cross(frame.x).scale(n.y))
            .plus(frame.x.cross(frame.y).scale(n.z)).unit();
        if (cofactor.dot(frame.x) < 0) normal = normal.scale(-1);
        if (!point.finite() or !normal.finite()) return error.InvalidTransform;
        if (normal.dot(normal) == 0) normal = n;
        return .{ .position = point, .normal = normal, .color = vertex.color };
    }
};

/// Sibling PNG names. The application resolves them from its own assets.
/// The linear base color factor has already been applied to vertex colors.
pub const Material = struct {
    albedo: ?[]const u8 = null,
    normal: ?[]const u8 = null,
    orm: ?[]const u8 = null,
    factor: [4]f32 = @splat(1),
    repeat: bool = true,
};

pub const Part = struct {
    vertices: []const scene.Vertex,
    indices: []const u32,
    double_sided: bool,
    material: Material = .{},
    uv: []const [2]f32 = &.{},
    uv2: []const [2]f32 = &.{},
    influences: []const Influence = &.{},

    pub fn triangles(self: Part) usize {
        return (if (self.indices.len != 0) self.indices.len else self.vertices.len) / 3;
    }

    fn position(self: Part, i: usize) V {
        return self.vertices[if (self.indices.len == 0) i else self.indices[i]].position;
    }
};

pub const Mesh = struct {
    name: []const u8,
    parts: []const Part,
    skin: ?u32 = null,
    bounds: Bounds,
    /// Nodes that use this mesh in the selected scene, in file order.
    nodes: []const u32,
};

pub const Channel = struct {
    pub const Path = enum { translation, rotation, scale };
    pub const Interpolation = enum { step, linear, cubic };
    node: u32,
    path: Path,
    mode: Interpolation,
    times: []const f32,
    /// Cubic keys store the input tangent, value and output tangent.
    values: []const [4]f32,

    fn value(self: Channel, key: usize) [4]f32 {
        return self.values[if (self.mode == .cubic) key * 3 + 1 else key];
    }

    fn sample(self: Channel, seconds: f32, out: *Local) !void {
        const times = self.times;
        var left: usize = 0;
        var right = times.len;
        while (left + 1 < right) {
            const mid = left + (right - left) / 2;
            if (seconds >= times[mid]) left = mid else right = mid;
        }
        var v = self.value(left);
        if (self.mode != .step and right < times.len and seconds > times[left]) {
            const span = times[right] - times[left];
            const t = (seconds - times[left]) / span;
            const b = self.value(right);
            if (self.mode == .cubic) {
                const h = t * t * (3 - 2 * t);
                const m0 = self.values[3 * left + 2];
                const m1 = self.values[3 * right];
                for (&v, b, m0, m1) |*x, y, p, q| {
                    x.* = x.* * (1 - h) + y * h + span * t * (1 - t) * ((1 - t) * p - t * q);
                    if (!std.math.isFinite(x.*)) return error.InvalidKey;
                }
            } else if (self.path == .rotation) {
                out.rotation = Q.init(v).slerp(.init(b), t);
                return;
            } else {
                for (&v, b) |*x, y| x.* = x.* * (1 - t) + y * t;
            }
        }
        switch (self.path) {
            .translation => out.translation = .init(v[0], v[1], v[2]),
            .rotation => out.rotation = Q.init(v).unit() orelse return error.InvalidRotation,
            .scale => out.scale = .init(v[0], v[1], v[2]),
        }
    }
};

pub const Clip = struct {
    name: []const u8,
    duration: f32,
    channels: []const Channel,
};

pub const Asset = struct {
    arena: std.heap.ArenaAllocator,
    nodes: []const Node,
    /// Parents precede children, even if their file indices run backwards.
    order: []const u32,
    meshes: []const Mesh,
    skins: []const Skin = &.{},
    clips: []const Clip,

    pub fn deinit(self: *Asset) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn findClip(self: Asset, name: []const u8) ?usize {
        for (self.clips, 0..) |clip, i| if (std.mem.eql(u8, clip.name, name)) return i;
        return null;
    }

    pub fn findNode(self: Asset, name: []const u8) ?usize {
        for (self.nodes, 0..) |node, i| if (std.mem.eql(u8, node.name, name)) return i;
        return null;
    }

    fn evaluate(self: *const Asset, at: Playback, locals: []Local) !void {
        for (self.nodes, locals) |node, *local| local.* = node.rest;
        const index = at.clip orelse return;
        if (index >= self.clips.len) return error.InvalidClip;
        if (!std.math.isFinite(at.seconds)) return error.InvalidTime;
        const clip = self.clips[index];
        const time = if (at.loop and clip.duration > 0) @mod(at.seconds, clip.duration) else std.math.clamp(at.seconds, 0, clip.duration);
        for (clip.channels) |channel| try channel.sample(time, &locals[channel.node]);
    }
};

pub const Playback = struct {
    /// Null samples the rest pose. Use a negative time for reverse playback.
    clip: ?usize = null,
    seconds: f32 = 0,
    loop: bool = true,
};

pub const Hit = struct {
    node: u32,
    part: usize,
    triangle: usize,
    /// Parameter of the original ray, in world units for a unit direction.
    distance: f32,
};

/// One independently placed, animated copy. The Asset must outlive every
/// Pose that uses it. Sampling and picking need no allocator or GPU.
pub const Pose = struct {
    arena: std.heap.ArenaAllocator,
    asset: *const Asset,
    locals: []Local,
    scratch: []Local,
    /// World-space transforms indexed by original node ID, including sockets.
    world: []Transform,
    /// Model-space affine joint matrices in skin order (four XYZ columns).
    palettes: []const []Transform,
    deformed: []scene.Vertex,
    boxes: []Bounds,
    instances: []scene.Instance,
    /// Draw storage and vertex addresses remain stable for the pose's
    /// lifetime. A texture attached to a draw persists across samples.
    draws: []scene.Draw,
    /// Original mesh part corresponding to each draw, including UVs.
    parts: []const *const Part,
    bounds: Bounds,

    pub fn init(allocator: Allocator, asset: *const Asset) !Pose {
        var arena = std.heap.ArenaAllocator.init(allocator);
        errdefer arena.deinit();
        const a = arena.allocator();
        var copies: usize = 0;
        var calls: usize = 0;
        var vertices: usize = 0;
        for (asset.meshes) |mesh| {
            if (mesh.nodes.len == 0) continue;
            copies += mesh.nodes.len;
            calls += mesh.parts.len;
            if (mesh.skin != null) {
                for (mesh.parts) |part| vertices += part.vertices.len;
            }
        }
        if (copies == 0) return error.EmptyScene;
        const n = asset.nodes.len;
        const palettes = try a.alloc([]Transform, asset.skins.len);
        for (asset.skins, palettes) |skin, *palette| palette.* = try a.alloc(Transform, skin.joints.len);
        const instances = try a.alloc(scene.Instance, copies);
        const deformed = try a.alloc(scene.Vertex, vertices);
        const draws = try a.alloc(scene.Draw, calls);
        const parts = try a.alloc(*const Part, calls);
        var cursor: usize = 0;
        var copy: usize = 0;
        var offset: usize = 0;
        for (asset.meshes) |mesh| {
            if (mesh.nodes.len == 0) continue;
            const list = instances[copy..][0..mesh.nodes.len];
            copy += mesh.nodes.len;
            const skinned = mesh.skin != null;
            for (mesh.parts) |*part| {
                parts[cursor] = part;
                const data = if (skinned) deformed[offset..][0..part.vertices.len] else part.vertices;
                draws[cursor] = .init(data, list, .{ .moving = true, .changing_mesh = skinned });
                draws[cursor].indices = part.indices;
                if (skinned) offset += part.vertices.len;
                cursor += 1;
            }
        }
        var result = Pose{
            .asset = asset,
            .locals = try a.alloc(Local, n),
            .scratch = try a.alloc(Local, n),
            .world = try a.alloc(Transform, n),
            .palettes = palettes,
            .deformed = deformed,
            .boxes = try a.alloc(Bounds, asset.meshes.len),
            .instances = instances,
            .draws = draws,
            .parts = parts,
            .bounds = undefined,
            .arena = undefined,
        };
        try result.sample(.identity, .{});
        result.arena = arena;
        return result;
    }

    pub fn deinit(self: *Pose) void {
        self.arena.deinit();
        self.* = undefined;
    }

    pub fn sample(self: *Pose, root: Transform, at: Playback) !void {
        try self.asset.evaluate(at, self.locals);
        try self.update(root);
    }

    /// Crossfade in local space so child joints follow their parent.
    pub fn blend(self: *Pose, root: Transform, a: Playback, b: Playback, weight: f32) !void {
        if (!(weight >= 0 and weight <= 1)) return error.InvalidWeight;
        try self.asset.evaluate(a, self.locals);
        try self.asset.evaluate(b, self.scratch);
        for (self.locals, self.scratch) |*first, second| first.* = first.blend(second, weight);
        try self.update(root);
    }

    /// Recompute the hierarchy after procedural edits to locals.
    pub fn update(self: *Pose, root: Transform) !void {
        if (!root.finite()) return error.InvalidTransform;
        for (self.asset.order) |id| {
            const node = self.asset.nodes[id];
            const parent = if (node.parent) |p| self.world[p] else Transform.identity;
            self.world[id] = parent.compose(node.fixed orelse self.locals[id].transform());
            if (!self.world[id].finite()) return error.InvalidTransform;
        }
        for (self.asset.skins, self.palettes) |skin, palette| {
            for (skin.joints, palette) |joint, *matrix| {
                matrix.* = self.world[joint.node].compose(joint.inverse_bind);
                if (!matrix.finite()) return error.InvalidTransform;
            }
        }
        // Place the complete model once. glTF skin matrices already include
        // the joint ancestry and ignore the skinned mesh node's transform.
        for (self.world) |*frame| {
            frame.* = root.compose(frame.*);
            if (!frame.finite()) return error.InvalidTransform;
        }
        var copy: usize = 0;
        var draw: usize = 0;
        var offset: usize = 0;
        for (self.asset.meshes, self.boxes) |mesh, *bounds| {
            bounds.* = mesh.bounds;
            if (mesh.nodes.len == 0) continue;
            const start = offset;
            if (mesh.skin) |skin| {
                for (mesh.parts) |part| {
                    for (part.vertices, part.influences) |v, weights| {
                        self.deformed[offset] = try weights.deform(self.palettes[skin], v);
                        offset += 1;
                    }
                }
                bounds.* = scene.Mesh.boundsOf(self.deformed[start..offset]).?;
            }
            var reflected = false;
            for (mesh.nodes) |id| {
                const frame = if (mesh.skin != null) root else self.world[id];
                reflected = reflected or frame.determinant() < 0;
                self.instances[copy] = .{ .transform = frame };
                const box = bounds.transformed(frame);
                if (!box.min.finite() or !box.max.finite()) return error.InvalidTransform;
                if (copy == 0) self.bounds = box else {
                    self.bounds.include(box.min);
                    self.bounds.include(box.max);
                }
                copy += 1;
            }
            for (mesh.parts) |part| {
                self.draws[draw].style.two_sided = reflected or part.double_sided;
                draw += 1;
            }
        }
    }

    /// Broad-phase boxes followed by the actual mesh, including animation.
    pub fn pick(self: *const Pose, ray: geo.Ray) ?Hit {
        _ = self.bounds.intersect(ray) orelse return null;
        var best: ?Hit = null;
        var draw: usize = 0;
        for (self.asset.meshes, self.boxes) |mesh, bounds| {
            if (mesh.nodes.len == 0) continue;
            for (mesh.nodes, 0..) |id, instance| {
                const inverse = self.draws[draw].instances[instance].transform.inverse() orelse continue;
                const local = inverse.ray(ray);
                const near = bounds.intersect(local) orelse continue;
                if (best != null and best.?.distance <= near) continue;
                for (mesh.parts, 0..) |source, p| {
                    var part = source;
                    const current = self.draws[draw + p];
                    part.vertices = current.vertices[0..current.vertex_count];
                    for (0..part.triangles()) |i| {
                        const j = i * 3;
                        const d = local.intersect(part.position(j), part.position(j + 1), part.position(j + 2)) orelse continue;
                        if (best != null and best.?.distance <= d) continue;
                        best = .{ .node = id, .part = p, .triangle = i, .distance = d };
                    }
                }
            }
            draw += mesh.parts.len;
        }
        return best;
    }
};

test "track sampling clamps outside key times and scales cubic tangents by their interval" {
    const t = std.testing;
    var local = Local{};
    var channel = Channel{
        .mode = .cubic,
        .path = .translation,
        .node = 0,
        .times = &.{ 2, 6 },
        .values = &.{ @splat(0), @splat(0), .{ 2, 0, 0, 0 }, @splat(0), .{ 8, 0, 0, 0 }, @splat(0) },
    };
    try channel.sample(1, &local);
    try t.expectEqual(0, local.translation.x);
    try channel.sample(4, &local);
    try t.expectEqual(5, local.translation.x);
    try channel.sample(7, &local);
    try t.expectEqual(8, local.translation.x);
    channel.mode = .step;
    channel.values = &.{ .{ 1, 2, 3, 0 }, .{ 4, 5, 6, 0 } };
    try channel.sample(5.9, &local);
    try t.expectEqual(1, local.translation.x);
    try channel.sample(6, &local);
    try t.expectEqual(4, local.translation.x);
}

test "skinned normals remain perpendicular under nonuniform scale and reflection" {
    const t = std.testing;
    const weight = Influence{ .joints = @splat(0), .weights = .{ 1, 0, 0, 0 } };
    const v = scene.Vertex{ .position = .init(1, 0, 0), .normal = V.init(1, 1, 0).unit(), .color = .white };
    for ([_]f32{ 2, -2 }) |scale| {
        const frame = Transform.identity.scaled(.init(scale, 1, 0.5));
        const out = try weight.deform(&.{frame}, v);
        try t.expectApproxEqAbs(1, out.normal.length(), 0.00001);
        try t.expectApproxEqAbs(0, out.normal.dot(frame.vector(.init(1, -1, 0))), 0.00001);
        try t.expect(out.normal.y > 0);
    }
}
