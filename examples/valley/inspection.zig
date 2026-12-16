//! Shared world picking and actor inspection for native and web clients.
const std = @import("std");
const geo = @import("geonomos");
const reserve = @import("reserve.zig");
const Display = @import("display.zig").Display;
const land = @import("land.zig");
const Camera = geo.geometry.Camera;
const Id = geo.entity.Id;
const Game = reserve.Game;

pub fn pick(s: *const land.State, camera: Camera, x: f32, y: f32) ?u32 {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    const ray = camera.ray(x, y, 100);
    var hit = s.field().pick(ray);
    // Water and deck surfaces can hide the terrain below.
    if (ray.direction.y < 0) {
        for ([_]f32{ land.water_level, land.deck_height }) |h| {
            const t = (h - ray.origin.y) / ray.direction.y;
            if (t < 0 or (hit != null and t > hit.?.t)) continue;
            const p = ray.at(t);
            if (!(p.x >= 0 and p.x < land.width and p.z >= 0 and p.z < land.depth)) continue;
            const u: usize = @intFromFloat(p.x);
            const v: usize = @intFromFloat(p.z);
            if (h == land.deck_height and s.tiles[v * land.width + u] != .bridge) continue;
            hit = .{ .x = u, .z = v, .point = p, .t = t };
        }
    }
    if (hit) |p| return @intCast(p.z * land.width + p.x);
    return null;
}

pub fn seconds(g: *const Game) f32 {
    const c = &g.world.clock;
    const n: f64 = @floatFromInt(c.tick % (3600 * reserve.hz));
    return @floatCast((n + c.alpha()) / reserve.hz);
}

pub const Selection = struct { cell: u32, subject: ?Id = null };

pub fn inspect(g: *const Game, camera: Camera, x: f32, y: f32) ?Selection {
    if (!std.math.isFinite(x) or !std.math.isFinite(y)) return null;
    var cell = pick(&g.world.state, camera, x, y);
    var subject: ?Id = null;
    const ray = camera.ray(x, y, 100);
    const s = &g.world.state;
    var nearest: f32 = if (s.field().pick(ray)) |hit| hit.t else std.math.inf(f32);
    for (0..g.paths.len + 1) |j| {
        const i = if (j == 0) land.lodge else g.paths.towers[j - 1];
        const p = land.center(i).plus(.init(0, s.floor(i), 0));
        const half = if (j == 0) geo.geometry.Vec3.init(1.32, 1.95, 0.96) else geo.geometry.Vec3.init(0.62, 2.6, 0.62);
        const box = geo.geometry.Bounds{ .min = p.minus(.init(half.x, 0, half.z)), .max = p.plus(half) };
        const hit = box.intersect(ray) orelse continue;
        if (hit < nearest) {
            nearest = hit;
            cell = @intCast(i);
        }
    }
    for (g.world.entities.rows()) |row| {
        const basis = Display.pose(g, row.value, row.id.slot);
        const inverse = basis.inverse() orelse continue;
        const bounds: geo.geometry.Bounds = if (row.value.deer)
            .{ .min = .init(-0.24, 0, -0.42), .max = .init(0.24, 0.96, 0.58) }
        else
            .{ .min = .init(-0.23, 0, -0.20), .max = .init(0.23, 0.76, 0.20) };
        const hit = bounds.intersect(inverse.ray(ray)) orelse continue;
        if (hit < nearest) {
            nearest = hit;
            cell = @intCast(row.value.walk.cell);
            subject = row.id;
        }
    }
    return .{ .cell = cell orelse return null, .subject = subject };
}

/// Select in stable slot order. A generation check prevents a departing
/// visitor from silently transferring the camera to the next occupant.
pub fn nextActor(g: *const Game, subject: ?Id, deer: bool) ?Id {
    const after = if (subject) |id| id.slot + 1 else 0;
    var first: ?geo.entity.Id = null;
    var next: ?geo.entity.Id = null;
    for (g.world.entities.rows()) |row| {
        if (row.value.deer != deer) continue;
        if (first == null or row.id.slot < first.?.slot) first = row.id;
        if (row.id.slot >= after and (next == null or row.id.slot < next.?.slot)) next = row.id;
    }
    return next orelse first;
}

pub const Observation = extern struct {
    position: geo.geometry.Vec3,
    deer: u32,
    moving: u32,
    cell: u32,
    goal: u32,
    wait: u32,
    remaining: u32,
};

pub fn observe(g: *const Game, id: Id) ?Observation {
    const actor = g.world.entities.get(id) orelse return null;
    var buffer: [land.count]u32 = undefined;
    const trip = g.journey(id, &buffer) catch unreachable;
    return .{
        .position = Display.pose(g, actor.*, id.slot).pos,
        .deer = @intFromBool(actor.deer),
        .moving = @intFromBool(actor.walk.moving()),
        .cell = actor.walk.cell,
        .goal = actor.goal,
        .wait = actor.wait,
        .remaining = if (trip) |journey| journey.ticks else 0,
    };
}
