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
