//! Right-handed, Y-up geometry. Positions and distances are in world units.
const std = @import("std");

pub const Vec3 = extern struct {
    x: f32,
    y: f32,
    z: f32,

    pub fn init(x: f32, y: f32, z: f32) Vec3 {
        return .{ .x = x, .y = y, .z = z };
    }

    pub fn plus(a: Vec3, b: Vec3) Vec3 {
        return init(a.x + b.x, a.y + b.y, a.z + b.z);
    }

    pub fn minus(a: Vec3, b: Vec3) Vec3 {
        return init(a.x - b.x, a.y - b.y, a.z - b.z);
    }

    pub fn scale(a: Vec3, k: f32) Vec3 {
        return init(a.x * k, a.y * k, a.z * k);
    }

    pub fn dot(a: Vec3, b: Vec3) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z;
    }

    pub fn cross(a: Vec3, b: Vec3) Vec3 {
        return init(a.y * b.z - a.z * b.y, a.z * b.x - a.x * b.z, a.x * b.y - a.y * b.x);
    }

    pub fn length(a: Vec3) f32 {
        return @sqrt(a.dot(a));
    }

    pub fn unit(a: Vec3) Vec3 {
        const n = a.length();
        return if (n > 0) a.scale(1 / n) else init(0, 0, 0);
    }

    pub fn finite(a: Vec3) bool {
        return std.math.isFinite(a.x) and std.math.isFinite(a.y) and std.math.isFinite(a.z);
    }
};

pub const Ray = struct {
    origin: Vec3,
    direction: Vec3,

    pub fn at(self: Ray, t: f32) Vec3 {
        return self.origin.plus(self.direction.scale(t));
    }

    /// Two-sided ray/triangle intersection. Returns parameter t, not length
    /// unless the input direction is normalized.
    pub fn intersect(self: Ray, a: Vec3, b: Vec3, c: Vec3) ?f32 {
        const ab = b.minus(a);
        const ac = c.minus(a);
        const p = self.direction.cross(ac);
        const determinant = ab.dot(p);
        if (determinant == 0) return null;
        const offset = self.origin.minus(a);
        const u = offset.dot(p) / determinant;
        const eps = 0.00001;
        if (u < -eps or u > 1 + eps) return null;
        const q = offset.cross(ab);
        const v = self.direction.dot(q) / determinant;
        if (v < -eps or u + v > 1 + eps) return null;
        const distance = ac.dot(q) / determinant;
        if (distance < 0 or !std.math.isFinite(distance)) return null;
        return distance;
    }
};

/// An orthographic view basis. X and Y in project/ray are normalized device
/// coordinates, from -1 to 1, with positive Y pointing up.
pub const Camera = extern struct {
    center: Vec3,
    right: Vec3,
    up: Vec3,
    back: Vec3,
    half_width: f32,
    half_height: f32,

    pub fn orbit(center: Vec3, yaw: f32, pitch: f32, vertical_span: f32, aspect: f32) !Camera {
        if (!center.finite() or !std.math.isFinite(yaw) or !std.math.isFinite(pitch) or
            !std.math.isFinite(vertical_span) or !std.math.isFinite(aspect) or
            vertical_span <= 0 or aspect <= 0 or !std.math.isFinite(vertical_span * aspect))
            return error.InvalidCamera;
        const right = Vec3.init(@cos(yaw), 0, -@sin(yaw));
        const back = Vec3.init(@sin(yaw) * @cos(pitch), @sin(pitch), @cos(yaw) * @cos(pitch));
        return .{ .center = center, .right = right, .up = back.cross(right), .back = back, .half_width = vertical_span * 0.5 * aspect, .half_height = vertical_span * 0.5 };
    }

    pub fn project(self: Camera, point: Vec3) Vec3 {
        const p = point.minus(self.center);
        return Vec3.init(p.dot(self.right) / self.half_width, p.dot(self.up) / self.half_height, p.dot(self.back));
    }

    pub fn ray(self: Camera, x: f32, y: f32, distance: f32) Ray {
        return .{
            .origin = self.center.plus(self.right.scale(x * self.half_width)).plus(self.up.scale(y * self.half_height)).plus(self.back.scale(distance)),
            .direction = self.back.scale(-1),
        };
    }
};

test "projection and picking agree across orbit angles" {
    const t = std.testing;
    const p = Vec3.init(2, 5, 9);
    for (0..20) |i| {
        const angle = @as(f32, @floatFromInt(i)) * 0.3;
        const camera = try Camera.orbit(Vec3.init(10, 0, 12), angle, 0.6, 20, 1.8);
        const clip = camera.project(p);
        const hit = camera.ray(clip.x, clip.y, 80).at(80 - clip.z);
        try t.expectApproxEqAbs(0, hit.minus(p).length(), 0.00005);
    }
    try t.expectError(error.InvalidCamera, Camera.orbit(p, 0, 1, 0, 1));
}

/// A rotation in XYZW order. Normalize imported rotations before use.
pub const Quat = extern struct {
    x: f32,
    y: f32,
    z: f32,
    w: f32,

    pub const identity = Quat{ .x = 0, .y = 0, .z = 0, .w = 1 };

    pub fn init(v: [4]f32) Quat {
        return .{ .x = v[0], .y = v[1], .z = v[2], .w = v[3] };
    }

    pub fn dot(a: Quat, b: Quat) f32 {
        return a.x * b.x + a.y * b.y + a.z * b.z + a.w * b.w;
    }

    fn weighted(a: Quat, s: f32, b: Quat, t: f32) Quat {
        return .{ .x = a.x * s + b.x * t, .y = a.y * s + b.y * t, .z = a.z * s + b.z * t, .w = a.w * s + b.w * t };
    }

    pub fn unit(q: Quat) ?Quat {
        const n = @sqrt(q.dot(q));
        if (!(n > 0 and std.math.isFinite(n))) return null;
        return weighted(q, 1 / n, .identity, 0);
    }

    /// Shortest arc between two unit rotations for t in [0, 1].
    pub fn slerp(a: Quat, b: Quat, t: f32) Quat {
        const d = a.dot(b);
        const sign: f32 = if (d < 0) -1 else 1;
        if (@abs(d) >= 0.9995) return weighted(a, 1 - t, b, sign * t).unit() orelse a;
        const angle = std.math.acos(@abs(d));
        const scale = 1 / @sin(angle);
        return weighted(a, @sin((1 - t) * angle) * scale, b, sign * @sin(t * angle) * scale);
    }

    pub fn transform(q: Quat) Transform {
        const x = q.x;
        const y = q.y;
        const z = q.z;
        const w = q.w;
        return .{
            .x = .init(1 - 2 * (y * y + z * z), 2 * (x * y + z * w), 2 * (x * z - y * w)),
            .y = .init(2 * (x * y - z * w), 1 - 2 * (x * x + z * z), 2 * (y * z + x * w)),
            .z = .init(2 * (x * z + y * w), 2 * (y * z - x * w), 1 - 2 * (x * x + y * y)),
        };
    }
};

test "unit quaternion interpolation takes the short arc across a sign flip" {
    const t = std.testing;
    const q = Quat.init(.{ 0, -3, 0, -3 }).unit().?;
    const turn = Quat.identity.slerp(q, 0.5).transform();
    const expected = Transform.identity.yaw(std.math.pi / 4.0);
    try t.expect(turn.x.minus(expected.x).length() < 0.00001);
    try t.expect(turn.z.minus(expected.z).length() < 0.00001);
    const same = q.slerp(Quat.init(.{ 0, -q.y, 0, -q.w }), 0.5);
    try t.expectApproxEqAbs(1, q.dot(same), 0.00001);
    try t.expect(Quat.init(@splat(0)).unit() == null);
}

/// Affine frame in column order. Operations after a frame act in local
/// coordinates. The last column is the position of the local origin.
pub const Transform = extern struct {
    x: Vec3 = .init(1, 0, 0),
    y: Vec3 = .init(0, 1, 0),
    z: Vec3 = .init(0, 0, 1),
    pos: Vec3 = .init(0, 0, 0),

    pub const identity = Transform{};

    pub fn finite(self: Transform) bool {
        return self.pos.finite() and self.x.finite() and self.y.finite() and self.z.finite();
    }

    pub fn determinant(self: Transform) f32 {
        return self.x.dot(self.y.cross(self.z));
    }

    pub fn at(pos: Vec3) Transform {
        return .{ .pos = pos };
    }

    pub fn vector(self: Transform, v: Vec3) Vec3 {
        return self.x.scale(v.x).plus(self.y.scale(v.y)).plus(self.z.scale(v.z));
    }

    pub fn point(self: Transform, p: Vec3) Vec3 {
        return self.pos.plus(self.vector(p));
    }

    pub fn compose(parent: Transform, child: Transform) Transform {
        return .{
            .x = parent.vector(child.x),
            .y = parent.vector(child.y),
            .z = parent.vector(child.z),
            .pos = parent.point(child.pos),
        };
    }

    pub fn translated(self: Transform, v: Vec3) Transform {
        var result = self;
        result.pos = self.point(v);
        return result;
    }

    pub fn scaled(self: Transform, v: Vec3) Transform {
        return .{ .x = self.x.scale(v.x), .y = self.y.scale(v.y), .z = self.z.scale(v.z), .pos = self.pos };
    }

    pub fn uniform(self: Transform, k: f32) Transform {
        return self.scaled(.init(k, k, k));
    }

    pub fn yaw(self: Transform, angle: f32) Transform {
        const c = @cos(angle);
        const s = @sin(angle);
        return self.compose(.{ .x = .init(c, 0, -s), .z = .init(s, 0, c) });
    }

    pub fn pitch(self: Transform, angle: f32) Transform {
        const c = @cos(angle);
        const s = @sin(angle);
        return self.compose(.{ .y = .init(0, c, s), .z = .init(0, -s, c) });
    }

    pub fn roll(self: Transform, angle: f32) Transform {
        const c = @cos(angle);
        const s = @sin(angle);
        return self.compose(.{ .x = .init(c, s, 0), .y = .init(-s, c, 0) });
    }

    /// Fit a centered unit box between two endpoints with its local Y axis
    /// following the segment. A coincident pair has no orientation.
    pub fn beam(a: Vec3, b: Vec3, width: f32) ?Transform {
        const y = b.minus(a);
        if (width <= 0 or !std.math.isFinite(width) or !y.finite() or !(y.dot(y) > 0)) return null;
        const dir = y.unit();
        const up = if (@abs(dir.y) < 0.95) Vec3.init(0, 1, 0) else Vec3.init(0, 0, 1);
        const x = dir.cross(up).unit();
        return .{
            .x = x.scale(width),
            .y = y,
            .z = x.cross(dir).scale(width),
            .pos = a.plus(y.scale(0.5)),
        };
    }

    pub fn inverse(self: Transform) ?Transform {
        var a = self.y.cross(self.z);
        var b = self.z.cross(self.x);
        var c = self.x.cross(self.y);
        const det = self.x.dot(a);
        if (det == 0 or !std.math.isFinite(det)) return null;
        a = a.scale(1 / det);
        b = b.scale(1 / det);
        c = c.scale(1 / det);
        const result = Transform{
            .x = .init(a.x, b.x, c.x),
            .y = .init(a.y, b.y, c.y),
            .z = .init(a.z, b.z, c.z),
            .pos = .init(-a.dot(self.pos), -b.dot(self.pos), -c.dot(self.pos)),
        };
        if (!result.x.finite() or !result.y.finite() or !result.z.finite() or !result.pos.finite()) return null;
        return result;
    }

    /// Preserve the ray parameter even when the frame includes scale.
    pub fn ray(self: Transform, r: Ray) Ray {
        return .{ .origin = self.point(r.origin), .direction = self.vector(r.direction) };
    }
};

pub const Bounds = struct {
    min: Vec3,
    max: Vec3,

    pub fn include(self: *Bounds, p: Vec3) void {
        inline for (.{ "x", "y", "z" }) |axis| {
            @field(self.min, axis) = @min(@field(self.min, axis), @field(p, axis));
            @field(self.max, axis) = @max(@field(self.max, axis), @field(p, axis));
        }
    }

    /// World-axis bounds of a transformed box, including shear and reflection.
    pub fn transformed(self: Bounds, frame: Transform) Bounds {
        const center = frame.point(self.min.plus(self.max).scale(0.5));
        const half = self.max.minus(self.min).scale(0.5);
        var extent: Vec3 = undefined;
        inline for (.{ "x", "y", "z" }) |axis| {
            @field(extent, axis) = @abs(@field(frame.x, axis)) * half.x +
                @abs(@field(frame.y, axis)) * half.y + @abs(@field(frame.z, axis)) * half.z;
        }
        return .{ .min = center.minus(extent), .max = center.plus(extent) };
    }

    /// Conservative orthographic screen test. Project both the center and
    /// the radius along the camera axes. Positive padding is in world units.
    /// The unbounded depth axis matches Camera.project and terrain picking.
    pub fn visible(self: Bounds, camera: Camera, frame: Transform, padding: f32) bool {
        const center = frame.point(self.min.plus(self.max).scale(0.5)).minus(camera.center);
        const half = self.max.minus(self.min).scale(0.5);
        const x = frame.x.scale(half.x);
        const y = frame.y.scale(half.y);
        const z = frame.z.scale(half.z);
        for ([_]Vec3{ camera.right, camera.up }, [_]f32{ camera.half_width, camera.half_height }) |axis, extent| {
            const radius = @abs(axis.dot(x)) + @abs(axis.dot(y)) + @abs(axis.dot(z));
            if (@abs(axis.dot(center)) > extent + radius + padding) return false;
        }
        return true;
    }

    /// For an oriented box, first take the ray into local coordinates
    /// with the inverse transform. A ray starting inside returns zero.
    pub fn intersect(self: Bounds, ray: Ray) ?f32 {
        if (!ray.origin.finite() or !ray.direction.finite() or !self.min.finite() or !self.max.finite()) return null;
        var near: f32 = 0;
        var far = std.math.inf(f32);
        inline for (.{ "x", "y", "z" }) |axis| {
            const lo = @field(self.min, axis);
            const hi = @field(self.max, axis);
            const o = @field(ray.origin, axis);
            const d = @field(ray.direction, axis);
            if (lo > hi) return null;
            if (d == 0) {
                if (o < lo or o > hi) return null;
            } else {
                const a = (lo - o) / d;
                const b = (hi - o) / d;
                near = @max(near, @min(a, b));
                far = @min(far, @max(a, b));
                if (far < near) return null;
            }
        }
        return if (std.math.isFinite(near)) near else null;
    }
};

test "nested affine frames and local picking preserve the ray parameter" {
    const t = std.testing;
    const parent = Transform.at(.init(4, 3, -7)).yaw(0.47).scaled(.init(2, 0.4, 3));
    const local = Transform.at(.init(1, -1, 0)).roll(-0.2).pitch(0.56);
    const model = parent.compose(local);
    const v = Vec3.init(-1.3, 3.1, 0.7);
    try t.expect(model.point(v).minus(parent.point(local.point(v))).length() < 0.00001);
    const inverse = model.inverse().?;
    try t.expect(inverse.point(model.point(v)).minus(v).length() < 0.00001);
    const bounds = Bounds{ .min = .init(-1, -1, -1), .max = .init(1, 1, 1) };
    const r = Ray{ .origin = .init(0, 0, 5), .direction = .init(0, 0, -2) };
    try t.expectApproxEqAbs(2, bounds.intersect(inverse.ray(model.ray(r))).?, 0.00001);
    try t.expect(bounds.intersect(.{ .origin = .init(3, 1, 0), .direction = .init(0, 0, 1) }) == null);
    try t.expectEqual(0, bounds.intersect(.{ .origin = .init(0, 1, 0), .direction = .init(0, 1, 0) }).?);
    try t.expect(parent.scaled(.init(0, 1, 1)).inverse() == null);
}

test "beams map end caps to their endpoints" {
    const t = std.testing;
    const a = Vec3.init(5, 0, -1);
    for ([_]Vec3{ .init(5, 6, -1), .init(1, 0, -1), .init(3, 1, 9) }) |b| {
        const beam = Transform.beam(a, b, 0.2).?;
        try t.expect(beam.point(.init(0, -0.5, 0)).minus(a).length() < 0.00001);
        try t.expect(beam.point(.init(0, 0.5, 0)).minus(b).length() < 0.00001);
        try t.expect(beam.x.cross(beam.y).dot(beam.z) > 0);
        try t.expectApproxEqAbs(0.2, beam.z.length(), 0.00001);
    }
    try t.expect(Transform.beam(a, a, 1) == null);
}
