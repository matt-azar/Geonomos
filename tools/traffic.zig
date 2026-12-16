//! Reference-only fixture. No game types enter the Geonomos package.
const std = @import("std");
const geo = @import("geonomos");
const ref = @import("reference");
const world = ref.map;

pub const modes = [_]ref.route.Kind{ .dinosaur, .vehicle, .bus };

pub fn policy(comptime mode: ref.route.Kind, penalty: u16) geo.route.Policy {
    return .{
        .gates = mode == .vehicle,
        .leave_blocked = mode != .dinosaur,
        .off_road = if (mode == .dinosaur) 1 else penalty,
    };
}

pub fn populate(comptime side: usize, m: *world.Map) !void {
    const cells = side * side;
    const zero: [cells]u8 = @splat(0);
    const deck: [cells]f32 = @splat(0);
    if (!m.setCells(side, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &deck)) return error.BadMap;
    for (0..cells) |i| {
        var r = geo.rng.at(1789, i, 0, 1);
        const x = i % side;
        const z = i / side;
        const road = x % 13 == 3 or z % 11 == 5;
        const water = z == side / 2 or (!road and r.below(13) == 0);
        const built = !road and !water and r.below(12) == 0;
        const bits: u8 = (if (road) world.ROAD else 0) | (if (water) world.WATER else 0) | (if (built) world.BUILT else 0);
        _ = m.setCell(@intCast(i), bits, if (road and water) world.BRIDGE_ROAD else 0, 0, 0, false);
        if (x > 0 and (x == side / 2 or r.below(25) == 0)) _ = m.setEdge(1, @intCast(z * (side + 1) + x), 1);
        if (z > 0 and r.below(26) == 0) _ = m.setEdge(0, @intCast(i), 1);
    }
    m.setGates(&.{(1 << 24) | (3 << 12) | (side / 2)});
}

fn weight(m: *const world.Map, i: usize, n: usize, comptime mode: ref.route.Kind) u16 {
    if (mode == .dinosaur) return @intFromBool(m.flags[i] & world.WALK != 0);
    if (m.flags[i] & world.WALK == 0 and m.bridge[i] & 3 < world.BRIDGE_ROAD) return 0;
    if (m.flags[i] & world.ROAD != 0) return 1;
    if ((i % n > 0 and m.flags[i - 1] & world.BUILT != 0) or
        (i % n + 1 < n and m.flags[i + 1] & world.BUILT != 0) or
        (i >= n and m.flags[i - n] & world.BUILT != 0) or
        (i + n < n * n and m.flags[i + n] & world.BUILT != 0)) return 2;
    return 1;
}

/// Translate domain conventions (including automatic road gates) at the edge.
pub fn sync(m: *const world.Map, map: *geo.route.Map, comptime mode: ref.route.Kind) !void {
    const n: usize = @intCast(m.n);
    for (0..n * n) |i| {
        const x: i64 = @intCast(i % n);
        const z: i64 = @intCast(i / n);
        try map.setWeight(i, weight(m, i, n, mode));
        try map.setRoad(i, mode != .dinosaur and m.flags[i] & world.ROAD != 0);
        for ([_][2]i64{ .{ 1, 0 }, .{ 0, 1 } }) |dir| {
            const nx = x + dir[0];
            const nz = z + dir[1];
            if (nx >= m.n or nz >= m.n) continue;
            const edge: geo.route.Edge = if (m.fenceBetween(x, z, nx, nz) == world.FENCE_NONE) .open else if (m.gateBetween(x, z, nx, nz)) .gate else .wall;
            try map.setEdge(i, @intCast(nz * m.n + nx), edge);
        }
    }
    map.prepareRoads();
}

pub const Pair = struct { from: u32, to: u32 };
pub fn pair(n: usize, i: usize) Pair {
    var r = geo.rng.at(311, i, 0, 0);
    return .{ .from = @intCast(r.below(n * n)), .to = @intCast(r.below(n * n)) };
}
