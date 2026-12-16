//! Procedural animation in world or local space. Keep presentation state
//! separate from the simulation clock and its save file.
const std = @import("std");
const V = @import("geometry.zig").Vec3;

pub const Limb = struct { joint: V, end: V, clamped: bool };

/// Solve a chain with fixed lengths and a preferred bend direction. Targets
/// outside the annulus are projected onto the nearest reachable sphere.
/// `bend` is a vector, so translating a character does not change its pose.
pub fn twoBone(root: V, target: V, bend: V, upper: f32, lower: f32) !Limb {
    const extent = upper + lower;
    if (!root.finite() or !target.finite() or !bend.finite() or
        !(upper > 0 and lower > 0) or !std.math.isFinite(extent * extent))
        return error.InvalidLimb;
    const delta = target.minus(root);
    const distance = delta.length();
    if (!std.math.isFinite(distance)) return error.InvalidLimb;
    const axis = if (distance > 0) delta.unit() else V.init(0, -1, 0);
    const reach = std.math.clamp(distance, @abs(upper - lower), extent);
    var perpendicular = bend.minus(axis.scale(bend.dot(axis)));
    if (perpendicular.dot(perpendicular) <= 1e-10) {
        const alt = if (@abs(axis.x) < 0.85) V.init(1, 0, 0) else V.init(0, 0, 1);
        perpendicular = axis.cross(alt);
    }
    const along = if (reach > 0) (reach * reach + (upper - lower) * extent) / (2 * reach) else 0;
    const height = @sqrt(@max(0, upper * upper - along * along));
    const joint = root.plus(axis.scale(along)).plus(perpendicular.unit().scale(height));
    const end = root.plus(axis.scale(reach));
    if (!joint.finite() or !end.finite()) return error.InvalidLimb;
    return .{ .joint = joint, .end = end, .clamped = reach != distance };
}

pub const Foot = struct { forward: f32, height: f32, planted: bool };

/// One repeating gait cycle. The foot slides back relative to the body at
/// constant speed in stance. Match cycle_distance to body travel per cycle
/// for a stationary contact point. Swing returns the foot with a smooth lift.
pub fn gait(cycles: f32, cycle_distance: f32, lift: f32, stance: f32) !Foot {
    if (!std.math.isFinite(cycles) or !std.math.isFinite(cycle_distance) or
        !std.math.isFinite(lift) or lift < 0 or !(stance > 0 and stance < 1))
        return error.InvalidGait;
    const phase = cycles - @floor(cycles);
    const half = stance * 0.5;
    if (phase < stance) return .{ .forward = (half - phase) * cycle_distance, .height = 0, .planted = true };
    const u = (phase - stance) / (1 - stance);
    const k = 4 * u * (1 - u);
    const smooth = u * u * (3 - 2 * u);
    return .{
        .forward = (half - phase + smooth) * cycle_distance,
        .height = lift * k * k,
        .planted = false,
    };
}

const t = std.testing;
test "two bone solutions preserve lengths through near and far clamps" {
    const root = V.init(1, 2, 3);
    for (0..125) |i| {
        const x = @as(f32, @floatFromInt(i % 5)) - 2;
        const y = @as(f32, @floatFromInt(i / 5 % 5)) - 2;
        const z = @as(f32, @floatFromInt(i / 25)) - 2;
        const target = root.plus(.init(x, y, z));
        const pose = try twoBone(root, target, .init(0, 0, -1), 1.2, 0.8);
        try t.expectApproxEqAbs(1.2, pose.joint.minus(root).length(), 0.00001);
        try t.expectApproxEqAbs(0.8, pose.end.minus(pose.joint).length(), 0.00001);
        if (!pose.clamped) try t.expect(pose.end.minus(target).length() < 0.00001);
    }
    const folded = try twoBone(root, root, .init(0, 0, 0), 1, 1);
    try t.expectEqualDeep(root, folded.end);
    try t.expectEqual(1, folded.joint.minus(root).length());
    try t.expectError(error.InvalidLimb, twoBone(root, root, root, 0, 2));
}

test "stance plants the foot and swing joins both ends of the cycle" {
    const a = try gait(0, 2, 0.1, 0.6);
    const b = try gait(0.4, 2, 0.1, 0.6);
    try t.expectApproxEqAbs(a.forward, b.forward + 0.8, 0.00001);
    try t.expect(a.planted and b.planted);
    const c = try gait(0.8, 2, 0.1, 0.6);
    try t.expect(!c.planted);
    try t.expectApproxEqAbs(0.1, c.height, 0.00001);
    try t.expectApproxEqAbs(a.forward, (try gait(-0.00001, 2, 0.1, 0.6)).forward, 0.0001);
    try t.expectError(error.InvalidGait, gait(1, 1, 1, 0));
}
