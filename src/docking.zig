//! Short vehicle maneuvers between oriented endpoints in a service yard.
//! The host supplies the bay, body and current barriers in meters.
const std = @import("std");
const vehicle = @import("vehicle.zig");
const Pose = vehicle.Pose;
const Point = vehicle.Point;
const Body = vehicle.Body;
const Barrier = vehicle.Barrier;
const pi: f64 = std.math.pi;
const t = std.testing;

fn wrap(yaw: f64) f64 {
    const a = @mod(yaw + pi, 2 * pi);
    return if (a == 0) pi else a - pi;
}
fn valid(p: Pose) bool {
    return @abs(p.position.x) <= 1e8 and @abs(p.position.z) <= 1e8 and @abs(p.yaw) <= pi + 1e-8;
}
fn forward(yaw: f64) Point {
    return .{ .x = @sin(yaw), .z = @cos(yaw) };
}
fn circle(p: Pose, r: f64) Point {
    return p.position.plus(.{ .x = r * @cos(p.yaw), .z = -r * @sin(p.yaw) });
}
pub const Segment = struct {
    meters: f64 = 0,
    curvature: f64 = 0,

    fn pose(self: Segment, p: Pose, travel: f64) Pose {
        const d = std.math.copysign(travel, self.meters);
        if (self.curvature == 0) return .{ .position = p.position.plus(forward(p.yaw).scale(d)), .yaw = p.yaw };
        const half = d * self.curvature * 0.5;
        const chord = 2 * @sin(half) / self.curvature;
        return .{ .position = p.position.plus(forward(p.yaw + half).scale(chord)), .yaw = wrap(p.yaw + 2 * half) };
    }
};
pub const Turn = enum {
    left,
    right,
    fn sign(self: Turn) f64 {
        return if (self == .left) -1 else 1;
    }
    fn arc(self: Turn, from: f64, to: f64, r: f64) Segment {
        const angle = wrap(to - from);
        const radians = if (@abs(angle) < 1e-8) 0 else @mod(angle * self.sign(), 2 * pi);
        return .{ .meters = r * radians, .curvature = self.sign() / r };
    }
};
/// The forward common tangent of the two turning circles. Opposite
/// steering directions need center separation of at least two radii.
pub fn tangent(start: Pose, end: Pose, r: f64, first: Turn, last: Turn) !?[3]Segment {
    if (!valid(start) or !valid(end) or !(r >= 0.1 and r <= 1000)) return error.InvalidManeuver;
    const a = circle(start, r * first.sign());
    const b = circle(end, r * last.sign());
    const vector = b.minus(a);
    const d = vector.length();
    const shift = r * (last.sign() - first.sign());
    if (d < @abs(shift)) return null;
    if (d < 1e-8) return .{ first.arc(start.yaw, end.yaw, r), .{}, .{} };
    const direction = std.math.atan2(vector.x, vector.z) - std.math.asin(shift / d);
    const straight = @sqrt(@max(0, d * d - shift * shift));
    return .{ first.arc(start.yaw, direction, r), .{ .meters = straight }, last.arc(direction, end.yaw, r) };
}
pub const Status = enum { moving, blocked, arrived };
pub const Path = struct {
    origin: Pose,
    segments: [5]Segment,
    traveled: f64 = 0,

    pub fn length(self: Path) f64 {
        var n: f64 = 0;
        for (self.segments) |leg| n += @abs(leg.meters);
        return n;
    }
    pub fn validate(self: Path) !void {
        if (!valid(self.origin)) return error.InvalidManeuver;
        for (self.segments) |leg| {
            if (!(@abs(leg.meters) <= 10000 and @abs(leg.curvature) <= 10 and @abs(leg.meters * leg.curvature) <= 2 * pi + 1e-8)) return error.InvalidManeuver;
        }
        if (!(self.traveled >= 0 and self.traveled <= self.length())) return error.InvalidManeuver;
    }
    fn at(self: Path, distance: f64) Pose {
        var p = self.origin;
        var remaining = distance;
        for (self.segments) |s| {
            const extent = @abs(s.meters);
            p = s.pose(p, @min(remaining, extent));
            if (remaining <= extent) break;
            remaining -= extent;
        }
        return p;
    }
    pub fn current(self: Path) Pose {
        return self.at(self.traveled);
    }

    /// Test each traversed leg separately, including reversals. Enlarge
    /// the body by the maximum arc-to-chord error for each curved sweep.
    /// A blocked step consumes no distance.
    pub fn advance(self: *Path, meters: f64, body: Body, walls: []const Barrier) !Status {
        try self.validate();
        if (!(meters >= 0 and std.math.isFinite(meters))) return error.InvalidManeuver;
        const total = self.length();
        const end = @min(total, self.traveled + meters);
        var p = self.current();
        if (!body.clear(p, p, walls)) return .blocked;
        var offset: f64 = 0;
        for (self.segments) |s| {
            const lo = @max(offset, self.traveled);
            offset += @abs(s.meters);
            const hi = @min(offset, end);
            if (hi <= lo) continue;
            const angle = @abs(s.curvature) * (hi - lo);
            const steps: usize = @intFromFloat(@max(1, @ceil(angle * 12 / pi)));
            const n: f64 = @floatFromInt(steps);
            const margin = if (angle == 0) 0 else (hi - lo) * angle / (8 * n * n);
            const expanded = Body{ .width = body.width + 2 * margin, .length = body.length + 2 * margin };
            for (1..steps + 1) |i| {
                const q = self.at(if (i == steps) hi else lo + (hi - lo) * @as(f64, @floatFromInt(i)) / n);
                if (!expanded.clear(p, q, walls)) return .blocked;
                p = q;
            }
        }
        self.traveled = end;
        return if (end == total) .arrived else .moving;
    }
};

pub const Bay = struct {
    target: Pose,
    straight: f64,
    radius: f64,
    reverse: f64 = 0,

    /// Prefer a forward approach. If it is obstructed, try reversing
    /// straight or at full steering lock before taking a tangent.
    pub fn approach(self: Bay, from: Pose, body: Body, walls: []const Barrier) !?Path {
        if (!valid(from) or !valid(self.target) or !(self.straight >= 0 and self.straight <= 10000 and self.radius >= 0.1 and self.radius <= 1000 and self.reverse >= 0 and self.reverse <= 10000)) return error.InvalidManeuver;
        const entrance = (Segment{ .meters = -self.straight }).pose(self.target, self.straight);
        const turns = [_]Turn{ .left, .right };
        for ([_]f64{ 0, self.reverse / 2, self.reverse }, 0..) |back, index| {
            if (index > 0 and back == 0) break;
            var best: ?Path = null;
            for ([_]f64{ 0, 1 / self.radius, -1 / self.radius }) |k| {
                if (back == 0 and k != 0 or @abs(back * k) > 2 * pi) continue;
                const departure = Segment{ .meters = -back, .curvature = k };
                const start = departure.pose(from, back);
                for (turns) |a| for (turns) |b| {
                    const legs = try tangent(start, entrance, self.radius, a, b) orelse continue;
                    const path = Path{ .origin = from, .segments = .{ departure, legs[0], legs[1], legs[2], .{ .meters = self.straight } } };
                    if (best != null and best.?.length() <= path.length()) continue;
                    var probe = path;
                    if (try probe.advance(path.length(), body, walls) == .arrived) best = path;
                };
            }
            if (best != null) return best;
        }
        return null;
    }
};

const van = Body{ .length = 3, .width = 1.6 };
const home = Pose{ .position = .zero, .yaw = 0 };
test "all four tangent families converge on the entrance including a single circular arc" {
    const turns = [_]Turn{ .left, .right };
    const poses = [_]Pose{ .{ .position = .{ .x = 12, .z = 9 }, .yaw = 1.2 }, .{ .position = .{ .x = 3, .z = 3 }, .yaw = pi / 2 }, home };
    for (poses) |goal| for (turns) |a| for (turns) |b| {
        const legs = try tangent(home, goal, 3, a, b) orelse continue;
        var p = home;
        for (legs) |s| p = s.pose(p, s.meters);
        try t.expect(p.position.minus(goal.position).length() < 1e-6);
        try t.expect(@abs(wrap(p.yaw - goal.yaw)) < 1e-6);
    };
    try t.expectError(error.InvalidManeuver, tangent(home, home, 0, .left, .right));
}
test "final straight, save in a turn and stop for a new wall" {
    const snap = @import("snapshot.zig");
    const bay = Bay{ .target = .{ .position = .{ .x = 14, .z = 10 }, .yaw = pi / 2 }, .straight = 4, .radius = 2 };
    var drive = (try bay.approach(home, van, &.{})).?;
    try t.expectEqual(Status.moving, try drive.advance(0.5, van, &.{}));
    const schema = snap.Schema{ .name = "DOCK".*, .version = 1 };
    var out = try snap.Encoder.init(t.allocator, schema, 256);
    defer out.deinit();
    try out.write(drive);
    const data = try out.finish();
    defer t.allocator.free(data);
    var in = try snap.Decoder.init(data, schema, 256);
    var loaded = try in.read(Path);
    try in.finish();
    const wall = Barrier{ .a = .{ .x = 11, .z = 6 }, .b = .{ .x = 11, .z = 14 } };
    try t.expectEqual(Status.blocked, try loaded.advance(100, van, &.{wall}));
    try t.expectEqualDeep(drive, loaded);
    try t.expectEqual(Status.arrived, try loaded.advance(100, van, &.{}));
    while (try drive.advance(0.25, van, &.{}) == .moving) {}
    try t.expectEqualDeep(loaded, drive);
    try t.expect(loaded.current().position.minus(bay.target.position).length() < 1e-6);
    try t.expectApproxEqAbs(bay.target.yaw, loaded.current().yaw, 1e-6);
    loaded.traveled = std.math.nan(f64);
    try t.expectError(error.InvalidManeuver, loaded.validate());
}
test "a wall across the nose forces a reverse before turning around" {
    const wall = Barrier{ .a = .{ .x = -10, .z = 1.7 }, .b = .{ .x = 10, .z = 1.7 } };
    var bay = Bay{ .target = .{ .position = .{ .x = 8, .z = -12 }, .yaw = pi }, .straight = 2, .radius = 2 };
    try t.expect(try bay.approach(home, van, &.{wall}) == null);
    bay.reverse = 6;
    var drive = (try bay.approach(home, van, &.{wall})).?;
    try t.expect(drive.segments[0].meters < 0);
    try t.expectEqual(Status.arrived, try drive.advance(100, van, &.{wall}));
    try t.expect(drive.current().position.minus(bay.target.position).length() < 1e-6);
}
