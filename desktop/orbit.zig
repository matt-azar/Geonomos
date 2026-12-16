//! Strategy camera for a horizontal map. Pan and zoom preserve the point
//! under the cursor on the focus plane until a map boundary clamps it.
const std = @import("std");
const geo = @import("geonomos");
const Size = @import("window.zig").Size;
const Point = @import("ui.zig").Point;
const Vec3 = geo.geometry.Vec3;

pub const Orbit = struct {
    center: Vec3,
    yaw: f32 = 0,
    pitch: f32 = 0.7,
    span: f32 = 20,
    min_span: f32 = 1,
    max_span: f32 = 100,
    min_pitch: f32 = 0.38,
    max_pitch: f32 = 1.41,
    bounds: ?struct { left: f32, right: f32, near_z: f32, far_z: f32 } = null,

    pub fn clamp(self: *Orbit) void {
        if (self.bounds) |r| {
            self.center.x = std.math.clamp(self.center.x, r.left, r.right);
            self.center.z = std.math.clamp(self.center.z, r.near_z, r.far_z);
        }
        self.span = std.math.clamp(self.span, self.min_span, self.max_span);
        self.pitch = std.math.clamp(self.pitch, self.min_pitch, self.max_pitch);
        self.yaw = @rem(self.yaw, 2 * std.math.pi);
    }

    pub fn view(self: Orbit, size: Size) !geo.geometry.Camera {
        if (!size.valid()) return error.InvalidSize;
        return .orbit(self.center, self.yaw, self.pitch, self.span, size.aspect());
    }

    pub fn project(self: Orbit, size: Size, pos: Vec3) !Point {
        const p = (try self.view(size)).project(pos);
        return .init((1 + p.x) * 0.5 * f(size.width), (1 - p.y) * 0.5 * f(size.height));
    }

    pub fn ndc(p: Point, size: Size) Point {
        return .init(p.x * 2 / f(size.width) - 1, 1 - p.y * 2 / f(size.height));
    }

    pub fn turn(self: *Orbit, yaw: f32, pitch: f32) void {
        self.yaw += yaw;
        self.pitch += pitch;
        self.clamp();
    }

    pub fn pan(self: *Orbit, size: Size, dx: f32, dy: f32) void {
        if (!size.valid()) return;
        const k = self.span / f(size.height);
        const c = @cos(self.yaw);
        const s = @sin(self.yaw);
        const depth = dy / @sin(self.pitch);
        self.center.x -= (c * dx + s * depth) * k;
        self.center.z -= (-s * dx + c * depth) * k;
        self.clamp();
    }

    pub fn zoom(self: *Orbit, size: Size, factor: f32, anchor: ?Point) void {
        if (!(factor > 0 and std.math.isFinite(factor)) or !size.valid()) return;
        const before = self.span;
        self.span *= factor;
        self.clamp();
        if (anchor) |at| {
            const d = 1 - before / self.span;
            self.pan(size, (at.x - f(size.width) / 2) * d, (at.y - f(size.height) / 2) * d);
        }
    }
};

fn f(n: i32) f32 {
    return @floatFromInt(n);
}

test "an anchored zoom under arbitrary yaw and pitch preserves the world point" {
    const t = std.testing;
    const size = Size{ .width = 1261, .height = 723 };
    for (0..30) |i| {
        var orbit = Orbit{ .center = .init(23, 5, 32), .yaw = f(@intCast(i)) * 0.52, .pitch = 0.4 + f(@intCast(i)) / 32 };
        const at = Vec3.init(19, 5, 29);
        const prior = try orbit.project(size, at);
        orbit.zoom(size, 0.61, prior);
        const current = try orbit.project(size, at);
        try t.expectApproxEqAbs(prior.x, current.x, 0.001);
        try t.expectApproxEqAbs(prior.y, current.y, 0.001);
        orbit.pan(size, -19, 23);
        const after = try orbit.project(size, at);
        try t.expectApproxEqAbs(prior.x - 19, after.x, 0.001);
        try t.expectApproxEqAbs(prior.y + 23, after.y, 0.001);
    }
}

test "map boundaries, pitch, span and invalid viewport" {
    const t = std.testing;
    var orbit = Orbit{ .center = .init(-1, 1, 40), .bounds = .{ .left = 0, .right = 40, .near_z = 0, .far_z = 32 } };
    orbit.turn(7, -8);
    try t.expectEqual(0, orbit.center.x);
    try t.expectEqual(32, orbit.center.z);
    try t.expectEqual(orbit.min_pitch, orbit.pitch);
    orbit.zoom(.{ .width = 1200, .height = 640 }, 0.0001, null);
    try t.expectEqual(orbit.min_span, orbit.span);
    try t.expectError(error.InvalidSize, orbit.view(.{ .width = 0, .height = 0 }));
}
