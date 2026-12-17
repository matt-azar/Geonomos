//! Right-handed, Y-up perspective views. Projection, culling, detail
//! selection and terrain picking all share one camera basis.
const std = @import("std");
const geometry = @import("geometry.zig");
const terrain = @import("terrain.zig");
const V = geometry.Vec3;
const Ray = geometry.Ray;
const Bounds = geometry.Bounds;
const Transform = geometry.Transform;

pub const Depth = enum { negative_one_to_one, zero_to_one };

pub const Lens = struct {
    /// Vertical field of view in radians. Aspect is width divided by height.
    vertical_fov: f32,
    aspect: f32,
    /// Perpendicular distances from the eye to the clipping planes.
    near: f32,
    far: f32,
    depth: Depth = .negative_one_to_one,

    fn focal(self: Lens) ![2]f32 {
        if (!(self.vertical_fov > 0 and self.vertical_fov < std.math.pi and
            self.aspect > 0 and self.near > 0 and self.near < self.far and
            std.math.isFinite(self.far))) return error.InvalidLens;
        const y = 1 / @tan(self.vertical_fov * 0.5);
        const x = y / self.aspect;
        // Both the axis scale and the inverse used for picking must
        // produce a representable squared length.
        for ([_]f32{ x, y }) |k| {
            if (!(k > 0 and std.math.isFinite(k * k) and std.math.isFinite(1 / (k * k)))) return error.InvalidLens;
        }
        return .{ x, y };
    }
};

pub const Hit = struct {
    surface: enum { land, water },
    x: usize,
    z: usize,
    point: V,
    /// World-space distance from the eye along the unit picking ray.
    distance: f32,
};

pub const Camera = struct {
    eye: V,
    forward: V,
    right: V,
    up: V,
    lens: Lens,
    focal: [2]f32,

    /// Yaw and pitch use the same convention as geometry.Camera.orbit.
    /// Positive pitch places the eye above the target.
    pub fn orbit(target: V, yaw: f32, pitch: f32, distance: f32, lens: Lens) !Camera {
        if (!(distance > 0 and std.math.isFinite(distance))) return error.InvalidCamera;
        const basis = try geometry.Camera.orbit(target, yaw, pitch, 2, 1);
        return init(target.plus(basis.back.scale(distance)), basis.back.scale(-1), basis.right, lens);
    }

    /// An explicit eye and aim point. The up hint must be independent of
    /// the view direction. Use orbit for views straight above the target.
    pub fn lookAt(eye: V, target: V, up_hint: V, lens: Lens) !Camera {
        const forward = target.minus(eye).unit();
        const right = forward.cross(up_hint.unit());
        if (!(right.dot(right) > 1e-12)) return error.InvalidCamera;
        return init(eye, forward, right.unit(), lens);
    }

    fn init(eye: V, forward: V, right: V, lens: Lens) !Camera {
        const result = Camera{
            .eye = eye,
            .forward = forward,
            .right = right,
            .up = right.cross(forward),
            .lens = lens,
            .focal = try lens.focal(),
        };
        for (result.matrix()) |value| if (!std.math.isFinite(value)) return error.InvalidCamera;
        return result;
    }

    /// Column-major world-to-clip transform. Clip W is positive in front
    /// of the camera. The depth convention only affects the third row.
    pub fn matrix(self: Camera) [16]f32 {
        const x = self.right.scale(self.focal[0]);
        const y = self.up.scale(self.focal[1]);
        const d = self.lens.far / (self.lens.far - self.lens.near);
        const gl = self.lens.depth == .negative_one_to_one;
        const scale = if (gl) d * 2 else d;
        const w = self.forward;
        const z = w.scale(if (gl) scale - 1 else scale);
        return .{
            x.x,              y.x,              z.x,                                       w.x,
            x.y,              y.y,              z.y,                                       w.y,
            x.z,              y.z,              z.z,                                       w.z,
            -x.dot(self.eye), -y.dot(self.eye), -z.dot(self.eye) - self.lens.near * scale, -w.dot(self.eye),
        };
    }

    /// NDC coordinates, with +Y up. Offscreen positions are retained for
    /// overlays. Points on or behind the eye plane have no projection.
    pub fn project(self: Camera, point: V) ?V {
        const delta = point.minus(self.eye);
        const depth = delta.dot(self.forward);
        if (!(depth > 0 and std.math.isFinite(depth))) return null;
        const near: f64 = self.lens.near;
        const far: f64 = self.lens.far;
        const z = ((depth - near) * far) / ((far - near) * depth);
        const result = V.init(
            delta.dot(self.right) * self.focal[0] / depth,
            delta.dot(self.up) * self.focal[1] / depth,
            @floatCast(if (self.lens.depth == .zero_to_one) z else 2 * z - 1),
        );
        return if (result.finite()) result else null;
    }

    fn direction(self: Camera, x: f32, y: f32) V {
        return self.forward.plus(self.right.scale(x / self.focal[0])).plus(self.up.scale(y / self.focal[1]));
    }

    /// Invert a depth-buffer sample after converting its depth to the
    /// configured NDC convention. Accept offscreen X/Y and require Z in range.
    pub fn unproject(self: Camera, ndc: V) ?V {
        const z: f64 = if (self.lens.depth == .zero_to_one) ndc.z else 0.5 * (@as(f64, ndc.z) + 1);
        if (!(z >= 0 and z <= 1)) return null;
        // Interpolate reciprocal distances to avoid cancellation at the far plane.
        const depth: f32 = @floatCast(1 / ((1 - z) / self.lens.near + z / self.lens.far));
        const point = self.eye.plus(self.direction(ndc.x, ndc.y).scale(depth));
        return if (point.finite()) point else null;
    }

    /// A unit ray through a normalized screen coordinate in [-1, 1].
    pub fn ray(self: Camera, x: f32, y: f32) Ray {
        return .{ .origin = self.eye, .direction = self.direction(x, y).unit() };
    }

    /// Continuous pointer coordinates, measured from the upper-left corner.
    /// Add 0.5 to integer pixel indices to target their centers.
    pub fn pixelRay(self: Camera, x: f32, y: f32, width: f32, height: f32) ?Ray {
        if (!(x >= 0 and x < width and y >= 0 and y < height and
            std.math.isFinite(width) and std.math.isFinite(height))) return null;
        return self.ray(2 * (x / width) - 1, 1 - 2 * (y / height));
    }

    /// Pick the first visible surface in a finite height field. An optional
    /// horizontal water surface covers submerged terrain from above.
    pub fn pick(self: Camera, field: terrain.HeightField, water: ?f32, x: f32, y: f32, width: f32, height: f32) ?Hit {
        const r = self.pixelRay(x, y, width, height) orelse return null;
        const cos = r.direction.dot(self.forward);
        if (!(cos > 0)) return null;
        const start = self.lens.near / cos;
        const end = self.lens.far / cos;
        // Clip before searching so a ridge behind the near plane cannot
        // hide a second, visible intersection.
        var best: ?Hit = null;
        if (field.pick(.{ .origin = r.at(start), .direction = r.direction })) |land| {
            const distance = start + land.t;
            // Compare both candidates against the same height function.
            // Ray arithmetic can put an exactly coplanar hit just underwater.
            if (distance <= end and land.point.x >= 0 and land.point.z >= 0 and
                land.point.x < field.cell * @as(f64, @floatFromInt(field.width)) and
                land.point.z < field.cell * @as(f64, @floatFromInt(field.depth)) and
                (water == null or field.heightAt(land.point.x, land.point.z) >= water.?))
            {
                best = .{ .surface = .land, .x = land.x, .z = land.z, .point = land.point, .distance = distance };
            }
        }
        const level = water orelse return best;
        if (r.direction.y >= 0 or !std.math.isFinite(level)) return best;
        const distance = (level - r.origin.y) / r.direction.y;
        if (!(distance >= start and distance <= end) or (best != null and distance >= best.?.distance)) return best;
        var p = r.at(distance);
        p.y = level;
        const col = p.x / field.cell;
        const row = p.z / field.cell;
        if (!(col >= 0 and row >= 0 and col < @as(f64, @floatFromInt(field.width)) and
            row < @as(f64, @floatFromInt(field.depth)))) return best;
        if (field.heightAt(p.x, p.z) >= level) return best;
        return .{ .surface = .water, .x = @intFromFloat(col), .z = @intFromFloat(row), .point = p, .distance = distance };
    }

    /// Projected diameter as a fraction of viewport height. Use the depth
    /// along the optical axis so objects to the side retain their detail.
    /// Clamp at the near plane for spheres that straddle the eye.
    pub fn coverage(self: Camera, sphere: Sphere) f32 {
        const depth = sphere.center.minus(self.eye).dot(self.forward);
        return sphere.radius * self.focal[1] / @max(depth, self.lens.near);
    }

    /// Side planes pass through the eye. Build near and far separately
    /// so subtraction of nearly equal matrix rows cannot move the far plane.
    pub fn frustum(self: Camera) Frustum {
        const horizontal = self.right.scale(self.focal[0]);
        const vertical = self.up.scale(self.focal[1]);
        return .{
            .eye = self.eye,
            .planes = .{
                .{ .normal = self.forward.plus(horizontal).unit() },
                .{ .normal = self.forward.minus(horizontal).unit() },
                .{ .normal = self.forward.plus(vertical).unit() },
                .{ .normal = self.forward.minus(vertical).unit() },
                .{ .normal = self.forward, .offset = -self.lens.near },
                .{ .normal = self.forward.scale(-1), .offset = self.lens.far },
            },
        };
    }
};

pub const Sphere = struct {
    center: V,
    radius: f32,

    /// Enclose a transformed box, including reflection and shear.
    pub fn fromBounds(bounds: Bounds, frame: Transform) Sphere {
        return Box.init(bounds, frame).sphere();
    }
};

const Box = struct {
    center: V,
    edges: [3]V,

    fn init(bounds: Bounds, frame: Transform) Box {
        const half = bounds.max.minus(bounds.min).scale(0.5);
        return .{
            .center = frame.point(bounds.min.plus(bounds.max).scale(0.5)),
            .edges = .{ frame.x.scale(half.x), frame.y.scale(half.y), frame.z.scale(half.z) },
        };
    }

    fn radius(self: Box, normal: V) f32 {
        return @abs(normal.dot(self.edges[0])) + @abs(normal.dot(self.edges[1])) + @abs(normal.dot(self.edges[2]));
    }

    fn sphere(self: Box) Sphere {
        const extent = V.init(self.radius(.init(1, 0, 0)), self.radius(.init(0, 1, 0)), self.radius(.init(0, 0, 1)));
        return .{ .center = self.center, .radius = extent.length() };
    }
};

pub const Frustum = struct {
    const Plane = struct { normal: V, offset: f32 = 0 };

    eye: V,
    planes: [6]Plane,
    /// Optional radial distance cutoff, e.g. the far end of a fog ramp.
    distance_limit: ?f32 = null,

    fn outside(delta: V, limit: f32, radius: f32) bool {
        return delta.dot(delta) > (limit + radius) * (limit + radius);
    }

    pub fn sees(self: *const Frustum, sphere: Sphere) bool {
        const delta = sphere.center.minus(self.eye);
        if (self.distance_limit) |limit| if (outside(delta, limit, sphere.radius)) return false;
        for (self.planes) |plane| {
            if (plane.normal.dot(delta) + plane.offset < -sphere.radius) return false;
        }
        return true;
    }

    /// Conservative test against all six planes. Use nonnegative padding
    /// in world units to allow for vertex animation beyond the local bounds.
    pub fn visible(self: *const Frustum, bounds: Bounds, frame: Transform, padding: f32) bool {
        const box = Box.init(bounds, frame);
        const delta = box.center.minus(self.eye);
        if (self.distance_limit) |limit| if (outside(delta, limit, box.sphere().radius + padding)) return false;
        for (self.planes) |plane| {
            const d = plane.normal.dot(delta) + plane.offset;
            if (d < -padding and -d > box.radius(plane.normal) + padding) return false;
        }
        return true;
    }
};

/// Use a smaller cutoff to switch to a coarser mesh than to switch back.
/// Set threshold to a projected diameter, e.g. 0.05 for 5% of screen height.
/// The band is a fraction of the threshold in [0, 1).
pub fn distant(coverage: f32, threshold: f32, band: f32, was_distant: bool) bool {
    return coverage < threshold * (if (was_distant) 1 + band else 1 - band);
}

const t = std.testing;
const test_lens = Lens{ .vertical_fov = std.math.pi / 2.0, .aspect = 2, .near = 0.5, .far = 48 };
const origin = V.init(0, 0, 0);

fn clipPoint(m: [16]f32, p: V) [4]f32 {
    var clip: [4]f32 = undefined;
    for (&clip, 0..) |*out, i| out.* = m[i] * p.x + m[4 + i] * p.y + m[8 + i] * p.z + m[12 + i];
    return clip;
}

test "depth endpoints, finite projections and inverse depth for both clip conventions" {
    for ([_]Depth{ .zero_to_one, .negative_one_to_one }) |mode| {
        var lens = test_lens;
        lens.depth = mode;
        const c = try Camera.lookAt(origin, .init(0, 0, -1), .init(0, 1, 0), lens);
        const min: f32 = if (mode == .zero_to_one) 0 else -1;
        try t.expectEqual(min, c.project(.init(0, 0, -lens.near)).?.z);
        try t.expectEqual(1, c.project(.init(0, 0, -lens.far)).?.z);
        try t.expectEqual(-lens.near, c.unproject(.init(0, 0, min)).?.z);
        try t.expectEqual(-lens.far, c.unproject(.init(0, 0, 1)).?.z);
        try t.expect(c.project(origin) == null);
        try t.expect(c.project(.init(0, 0, 1)) == null);
        try t.expect(c.unproject(.init(0, 0, min - 0.1)) == null);
        try t.expect(c.unproject(.init(0, 0, 1.1)) == null);
        try t.expect(c.project(.init(4, 0, -1)).?.x > 1);
        try t.expect(c.project(.init(0, 0, -90)).?.z > 1);
        for (0..24) |i| {
            const target = V.init(2, 3, -5);
            const camera = try Camera.orbit(target, @as(f32, @floatFromInt(i)) * 0.43, 0.65, 12, lens);
            const center = camera.project(target).?;
            try t.expect(@abs(center.x) < 0.00001 and @abs(center.y) < 0.00001);
            for ([_]V{ target, .init(1, 5, -4), .init(0, -1, -7) }) |p| {
                const ndc = camera.project(p).?;
                const clip = clipPoint(camera.matrix(), p);
                for ([_]f32{ ndc.x, ndc.y, ndc.z }, 0..) |v, k| try t.expectApproxEqAbs(v, clip[k] / clip[3], 0.00001);
                try t.expect(camera.unproject(ndc).?.minus(p).length() < 0.0001);
                const line = camera.ray(ndc.x, ndc.y);
                try t.expect(line.at(p.minus(line.origin).length()).minus(p).length() < 0.00001);
            }
        }
    }
}

test "singular views and invalid viewports fail before producing rays" {
    const nan = std.math.nan(f32);
    const up = V.init(0, 1, 0);
    try t.expectError(error.InvalidCamera, Camera.lookAt(origin, origin, up, test_lens));
    try t.expectError(error.InvalidCamera, Camera.lookAt(origin, up, up, test_lens));
    try t.expectError(error.InvalidCamera, Camera.orbit(origin, 0, 0, 0, test_lens));
    try t.expectError(error.InvalidCamera, Camera.orbit(origin, nan, 0, 2, test_lens));
    inline for (.{ "aspect", "vertical_fov", "near", "far" }) |field| {
        for ([_]f32{ 0, -1, nan, std.math.inf(f32) }) |value| {
            var lens = test_lens;
            @field(lens, field) = value;
            try t.expectError(error.InvalidLens, Camera.orbit(origin, 0, 0, 1, lens));
        }
    }
    var lens = test_lens;
    lens.near = lens.far;
    try t.expectError(error.InvalidLens, Camera.orbit(origin, 0, 0, 1, lens));
    const c = try Camera.orbit(origin, 0, 0, 2, test_lens);
    try t.expect(c.pixelRay(-1, 0, 80, 40) == null);
    try t.expect(c.pixelRay(80, 0, 80, 40) == null);
    try t.expect(c.pixelRay(0, 40, 80, 40) == null);
    try t.expect(c.pixelRay(0, nan, 80, 40) == null);
    try t.expect(c.pixelRay(0, 0, 0, 40) == null);
    const corner = c.pixelRay(0, 0, 80, 40).?.direction;
    try t.expect(corner.x < 0 and corner.y > 0);
    try t.expectApproxEqAbs(1, corner.length(), 0.000001);
}

test "terrain selection obeys the first water or land surface and lens limits" {
    const heights: [7 * 4]f32 = @splat(0);
    const field = try terrain.HeightField.init(&heights, 6, 3, 2);
    const target = V.init(7, 0, 3);
    const cam = try Camera.orbit(target, 0, std.math.pi / 4.0, 10, test_lens);
    const land = cam.pick(field, null, 40, 20, 80, 40).?;
    try t.expect(land.surface == .land);
    try t.expectEqual(3, land.x);
    try t.expectEqual(1, land.z);
    try t.expectApproxEqAbs(10, land.distance, 0.00001);
    const water = cam.pick(field, 2, 40, 20, 80, 40).?;
    try t.expect(water.surface == .water);
    try t.expectEqual(2, water.z);
    try t.expectEqual(2, water.point.y);
    try t.expect(water.distance < land.distance);
    try t.expect(cam.pick(field, 2, 40, 0, 80, 40) == null);
    try t.expect(cam.pick(field, 2, 1, 20, 80, 40) == null);
    var lens = test_lens;
    lens.far = 8;
    const far = try Camera.orbit(target, 0, std.math.pi / 4.0, 10, lens);
    try t.expect(far.pick(field, null, 40, 20, 80, 40) == null);
    try t.expect(far.pick(field, 2, 40, 20, 80, 40).?.surface == .water);
    lens.near = 7.5;
    const near = try Camera.orbit(target, 0, std.math.pi / 4.0, 10, lens);
    try t.expect(near.pick(field, 2, 40, 20, 80, 40) == null);

    // A horizontal ray crosses two ridges. Clip the first out of the view.
    const row = [_]f32{ 0, 2, 0, 0, 2, 0 };
    const ridge = try terrain.HeightField.init(&(row ++ row), 5, 1, 1);
    const side = try Camera.lookAt(.init(0, 1, 0.5), .init(5, 1, 0.5), .init(0, 1, 0), .{ .near = 2, .far = 6, .aspect = 2, .vertical_fov = 1 });
    const hit = side.pick(ridge, null, 40, 20, 80, 40).?;
    try t.expectApproxEqAbs(3.5, hit.point.x, 0.00001);
}

test "sphere tangent planes, fog overlap, and screen-size hysteresis" {
    const c = try Camera.lookAt(origin, .init(0, 0, -1), .init(0, 1, 0), test_lens);
    var frustum = c.frustum();
    const center = V.init(0, 0, -10);
    try t.expect(frustum.sees(.{ .center = origin, .radius = 0.5 }));
    try t.expect(!frustum.sees(.{ .center = origin, .radius = 0.4 }));
    try t.expect(frustum.sees(.{ .center = .init(0, 0, -50), .radius = 2 }));
    try t.expect(!frustum.sees(.{ .center = .init(0, 0, -51), .radius = 2 }));
    try t.expect(!frustum.sees(.{ .center = .init(21, 0, -10), .radius = 0.1 }));
    try t.expect(frustum.sees(.{ .center = .init(21, 0, -10), .radius = 1 }));
    try t.expectEqual(c.coverage(.{ .center = center, .radius = 1 }), c.coverage(.{ .center = .init(17, 0, -10), .radius = 1 }));
    try t.expect(!distant(0.05, 0.05, 0.10, false));
    try t.expect(distant(0.05, 0.05, 0.10, true));
    try t.expect(distant(0.04, 0.05, 0.10, false));
    try t.expect(!distant(0.06, 0.05, 0.10, true));
    frustum.distance_limit = 9;
    try t.expect(frustum.sees(.{ .center = center, .radius = 1 }));
    try t.expect(!frustum.sees(.{ .center = center, .radius = 0.9 }));
}

test "oriented box culling agrees with all eight corners under shear and reflection" {
    const b = Bounds{ .min = .init(-1, -2, -3), .max = .init(2, 1, 3) };
    const c = try Camera.orbit(origin, 0.22, 0.17, 9, test_lens);
    const frustum = c.frustum();
    var visible: usize = 0;
    for (0..300) |i| {
        const k: f32 = @floatFromInt(i);
        const position = V.init(@cos(0.7 * k) * 25, @sin(0.11 * k) * 18, @cos(0.31 * k) * 50);
        const frame = Transform.at(position).yaw(0.051 * k).scaled(.init(-0.3, 1.4, 1)).roll(0.38 * k);
        const sphere = Sphere.fromBounds(b, frame);
        var outside: [6]bool = @splat(true);
        for (0..8) |j| {
            const p = frame.point(.init(if (j & 1 == 0) b.min.x else b.max.x, if (j & 2 == 0) b.min.y else b.max.y, if (j & 4 == 0) b.min.z else b.max.z));
            try t.expect(p.minus(sphere.center).length() <= sphere.radius + 0.00001);
            const clip = clipPoint(c.matrix(), p);
            for (&outside, 0..) |*out, axis| {
                const component = if (axis % 2 == 0) clip[axis / 2] else -clip[axis / 2];
                if (component >= -clip[3]) out.* = false;
            }
        }
        const inside = std.mem.indexOfScalar(bool, &outside, true) == null;
        try t.expectEqual(inside, frustum.visible(b, frame, 0));
        if (inside) {
            visible += 1;
            try t.expect(frustum.visible(b, frame, 0.1));
            try t.expect(frustum.sees(sphere));
        }
    }
    try t.expect(visible > 0 and visible < 300);
}

test "a shoreline lying exactly on a triangle remains selectable as land" {
    const corners: [9]f32 = @splat(1);
    const field = try terrain.HeightField.init(&corners, 2, 2, 2);
    for (0..256) |i| {
        const k: f32 = @floatFromInt(i);
        const cam = try Camera.orbit(.init(2.3, 1, 2.7), k * 0.2, 0.05 + k * 0.005, 17.1234, test_lens);
        const hit = cam.pick(field, 1, 320, 160, 640, 320) orelse return error.MissingShore;
        try t.expect(hit.surface == .land);
    }
}

/// A horizontal walking frame, independent of the host's collision and
/// terrain policy. Positive yaw turns from +Z toward +X. Pitch looks up.
pub const FirstPerson = struct {
    yaw: f32 = 0,
    pitch: f32 = 0,
    const limit = std.math.pi / 2.0 - 0.001;

    pub fn fromCamera(view: Camera) FirstPerson {
        return .{ .yaw = std.math.atan2(view.forward.x, view.forward.z), .pitch = std.math.clamp(std.math.asin(std.math.clamp(view.forward.y, -1, 1)), -limit, limit) };
    }
    /// Supply angular changes in radians, after user sensitivity settings.
    pub fn turn(self: *FirstPerson, yaw_delta: f32, pitch_delta: f32) !void {
        const yaw = self.yaw + yaw_delta;
        const pitch = self.pitch + pitch_delta;
        if (!std.math.isFinite(yaw) or !std.math.isFinite(pitch)) return error.InvalidCamera;
        self.* = .{ .yaw = @mod(yaw, 2 * std.math.pi), .pitch = std.math.clamp(pitch, -limit, limit) };
    }
    pub fn camera(self: FirstPerson, eye: V, lens: Lens) !Camera {
        if (!(@abs(self.pitch) <= limit)) return error.InvalidCamera;
        const horizontal = V.init(@sin(self.yaw), 0, @cos(self.yaw));
        const aim = horizontal.scale(@cos(self.pitch)).plus(.init(0, @sin(self.pitch), 0));
        return Camera.init(eye, aim, horizontal.cross(.init(0, 1, 0)), lens);
    }
    /// Retain analog input below full speed. Diagonals never go faster.
    pub fn movement(self: FirstPerson, forward: f32, right: f32, distance: f32) !V {
        if (!(@abs(forward) <= 1 and @abs(right) <= 1 and distance >= 0 and std.math.isFinite(distance) and std.math.isFinite(self.yaw))) return error.InvalidMovement;
        const step = distance / @max(1, @sqrt(forward * forward + right * right));
        const heading = V.init(@sin(self.yaw), 0, @cos(self.yaw));
        return heading.scale(forward * step).plus(heading.cross(.init(0, 1, 0)).scale(right * step));
    }
};

test "first person retains the orbital view and moves horizontally even while looking up" {
    const view = try Camera.orbit(.init(6, 4, -1), 0.3, 0.8, 12, .{ .vertical_fov = 0.8, .near = 0.1, .far = 200, .aspect = 1.6 });
    var look = FirstPerson.fromCamera(view);
    const copy = try look.camera(view.eye, view.lens);
    try std.testing.expect(copy.forward.minus(view.forward).length() < 1e-5);
    try std.testing.expect(copy.right.minus(view.right).length() < 1e-5);
    try look.turn(0, 5);
    const camera = try look.camera(view.eye, view.lens);
    const step = try look.movement(1, 1, 2);
    try std.testing.expectApproxEqAbs(@as(f32, 2), step.length(), 1e-5);
    try std.testing.expect(step.y == 0 and camera.forward.y > 0.99 and step.dot(camera.right) > 1.4);
    try std.testing.expectError(error.InvalidCamera, look.turn(std.math.nan(f32), 0));
    try std.testing.expectError(error.InvalidMovement, look.movement(0, 0, -1));
}
