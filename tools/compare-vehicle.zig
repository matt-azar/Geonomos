//! Optional differential check. Only the adapter uses game roles and map bits.
const std = @import("std");
const geo = @import("geonomos");
const vehicle = geo.vehicle;
const ref = @import("reference");
const park = @import("park");
const t = std.testing;

const side = 40;
const tile = 2;
const tick: f64 = 1.0 / 15.0;

fn cell(x: usize, z: usize) u32 {
    return @intCast(x + z * side);
}

const Scenario = enum { straight, bends, traffic, crossing, track, barrier };

fn run(scenario: Scenario, variable: bool) !void {
    var map = try geo.route.Map.init(t.allocator, side, side);
    defer map.deinit();
    var old: park.map.Map = undefined;
    old.init();
    defer old.deinit();
    var hills = park.storage.host.PackedFloat32Array.fromSlice(&@as([(side + 1) * (side + 1)]f32, @splat(0)));
    defer hills.deinit();
    try t.expect(old.setHeights(&hills, side, tile));
    const zero: [side * side]u8 = @splat(0);
    const flat: [side * side]f32 = @splat(0);
    try t.expect(old.setCells(side, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &flat));
    const tracked = scenario == .track;
    const role: ref.entities.Role = if (tracked) .tour else if (scenario == .crossing) .ranger else .bus;
    const profile: vehicle.Profile = switch (role) {
        .tour => .{ .body = .{ .length = 5.6, .width = 2.3 }, .acceleration = 2.6, .braking = 10, .top_speed = 4.5 },
        .bus => .{ .body = .{ .length = 8, .width = 2.8 }, .envelope = .{ .length = 8.4, .width = 1.5 }, .acceleration = 3.2, .braking = 7, .top_speed = 10.5, .off_road_fraction = 0.6 },
        else => .{ .body = .{ .length = 4.2, .width = 2.1 }, .acceleration = 5, .braking = 10, .top_speed = 11, .off_road_fraction = 0.6, .creep = .{ .delay = 4, .speed = 1.2 } },
    };
    var points: [40]u32 = undefined;
    const n: usize = switch (scenario) {
        .track => blk: {
            for (0..16) |i| points[i] = cell(5 + i, 5);
            for (0..18) |i| points[16 + i] = cell(20, 6 + i);
            break :blk 34;
        },
        .bends => blk: {
            for (0..16) |i| points[i] = cell(5 + i, 5);
            for (0..5) |i| points[16 + i] = cell(21 + i, 6 + i);
            for (0..10) |i| points[21 + i] = cell(25, 11 + i);
            for (0..9) |i| points[31 + i] = cell(24 - i, 20);
            break :blk 40;
        },
        else => blk: {
            for (0..26) |i| points[i] = cell(5 + i, 5);
            points[26] = points[25];
            points[27] = cell(31, 5);
            break :blk 28;
        },
    };
    var anchors: [40]vehicle.Point = undefined;
    var cells: [40]i32 = undefined;
    for (points[0..n], 0..) |id, i| {
        cells[i] = @intCast(id);
        if (tracked) {
            for ([_]u32{ 0, 1, side, side + 1 }) |extra| _ = old.setCell(id + extra, park.map.TRACK, 0, 0, 0, false);
        } else if (scenario != .bends or i < 20) {
            _ = old.setCell(id, park.map.ROAD, 0, 0, 0, false);
            try map.setRoad(id, true);
        }
    }
    var path = vehicle.Leg{ .map = &map, .cell_size = tile, .cells = points[1..n] };
    if (scenario == .barrier) {
        try t.expect(old.setEdge(1, 5 * (side + 1) + 18, park.map.FENCE_BASIC));
        try map.setEdge(cell(17, 5), cell(18, 5), .wall);
        path.barriers = &.{.{ .a = .{ .x = 36, .z = 10 }, .b = .{ .x = 36, .z = 12 }, .radius = park.map.FENCE_HALF_BASIC }};
    }
    var start = path.center(points[0]).?;
    if (tracked) {
        for (points[0..n], 0..) |id, i| {
            const p = path.center(id).?.plus(.{ .x = 1, .z = 1 });
            const corner = vehicle.Point{ .x = 38, .z = 16 };
            const lane = if (p.x >= corner.x and p.z <= corner.z) try p.onArc(corner, 4) else p;
            const original = ref.motion.trackPoint(&old, cells[i]).?;
            try t.expectEqual(original.x, lane.x);
            try t.expectEqual(original.z, lane.z);
            anchors[i] = lane;
        }
        path.anchors = anchors[1..n];
        start = anchors[0];
    }
    var registry = ref.entities.Registry.init(t.allocator);
    defer registry.deinit();
    const actor = try registry.create(.vehicle, .{ .role = role, .x = start.x, .z = start.z });
    var other: ?ref.entities.Handle = null;
    var contacts: [1]vehicle.Contact = undefined;
    if (scenario == .traffic) {
        other = try registry.create(.vehicle, .{ .role = .maintenance, .x = 29, .z = start.z });
        contacts[0] = .{ .position = .{ .x = 29, .z = start.z }, .vehicle = .{ .body = .{ .length = 4.9, .width = 2.2 } } };
    } else if (scenario == .crossing) {
        other = try registry.create(.guest, .{ .x = start.x + 2.5, .z = start.z });
        contacts[0] = .{ .position = .{ .x = start.x + 2.5, .z = start.z } };
    }
    const record = registry.get(actor).?;
    var motor = ref.motion.Motor{};
    var driver = vehicle.Driver.init(start);
    var waiting: usize = 0;
    for (0..600) |i| {
        if (other) |id| if (i == 145) {
            registry.get(id).?.visible = false;
            other = null;
        };
        const dt = if (variable) ([_]f64{ 0.01, 0.123, 0.067, 0.05, 0.23 })[i % 5] else tick;
        const expected = motor.advance(&old, &registry, actor, cells[1..n], role, dt);
        const actual = try driver.advance(path, profile, if (other != null) &contacts else &.{}, dt);
        try t.expectEqualStrings(@tagName(expected), @tagName(actual));
        try t.expectEqualDeep(vehicle.Point{ .x = record.x, .z = record.z }, driver.position);
        try t.expectEqualDeep(vehicle.Point{ .x = record.vx, .z = record.vz }, driver.velocity);
        try t.expectEqual(motor.index, driver.index);
        try t.expectEqual(motor.stage, driver.chord);
        try t.expectEqual(motor.speed, driver.speed);
        try t.expectEqual(motor.yaw, driver.yaw);
        try t.expectEqual(motor.crowd_wait, driver.waited);
        if (actual == .waiting) waiting += 1;
        if (scenario == .barrier and actual == .blocked) {
            try t.expect(driver.position.x < 32);
            return;
        }
        if (actual == .arrived) {
            try t.expect(scenario != .barrier);
            if (scenario == .traffic or scenario == .crossing) try t.expect(waiting > 0);
            return;
        }
    }
    return error.NoArrival;
}

test "standalone driver agrees on every sampled tick under constant and varying deltas" {
    for (std.enums.values(Scenario)) |scenario| {
        for ([_]bool{ false, true }) |variable| {
            errdefer std.debug.print("{s} variable={}\n", .{ @tagName(scenario), variable });
            try run(scenario, variable);
        }
    }
}

test "standalone driver departure with approaching, stationary and retreating traffic" {
    const m = &park.world.get().map;
    m.init();
    defer m.deinit();
    var flat = park.storage.host.PackedFloat32Array.fromSlice(&@as([(side + 1) * (side + 1)]f32, @splat(0)));
    defer flat.deinit();
    try t.expect(m.setHeights(&flat, side, tile));
    var reg = ref.entities.Registry.init(t.allocator);
    defer reg.deinit();
    const out = try reg.create(.vehicle, .{ .x = 32, .z = 32, .role = .maintenance, .visible = false });
    const other = try reg.create(.vehicle, .{ .x = 32, .z = 32, .role = .bus });
    const profile = vehicle.Profile{ .body = .{ .length = 4.9, .width = 2.2 }, .acceleration = 4, .braking = 8.5, .top_speed = 11 };
    const e = reg.get(other).?;
    for ([_]f64{ 0, 1, 3, 6, 10 }) |offset| {
        for (0..45) |distance| {
            for ([_]f64{ -8, 0, 4 }) |velocity| {
                e.x = 32 + offset;
                e.z = 32 + @as(f64, @floatFromInt(distance));
                e.vz = velocity;
                const sample = vehicle.Contact{
                    .position = .{ .x = e.x, .z = e.z },
                    .vehicle = .{ .velocity = .{ .x = 0, .z = velocity }, .body = .{ .length = 8, .width = 2.8 }, .turn_clearance = 8, .approach_speed = 10.5 },
                };
                const clear = profile.canEnter(.{ .x = 32, .z = 32 }, 8, &.{sample});
                try t.expectEqual(ref.motion.canPullOut(&reg, out), clear);
                if (comptime @hasDecl(ref.motion, "clearanceAt")) {
                    // The newer game can also start with a visible vehicle
                    // in a bay. Contacts still exclude the vehicle itself.
                    const driver = reg.get(out).?;
                    driver.visible = true;
                    defer driver.visible = false;
                    try t.expectEqual(ref.motion.clearanceAt(&reg, out, driver), clear);
                }
            }
        }
    }
}

test "standalone driver bay approach tangent lengths and steering" {
    if (!@hasDecl(ref, "dock")) return error.SkipZigTest;
    const turns = [_]geo.docking.Turn{ .left, .right };
    var random = geo.rng.at(18, 93, 421, 2);
    for (0..1024) |_| {
        const p = vehicle.Pose{ .position = .zero, .yaw = random.range(-3, 3) };
        const q = vehicle.Pose{ .position = .{ .x = random.range(-24, 24), .z = random.range(-24, 24) }, .yaw = random.range(-3, 3) };
        const radius = random.range(2, 6);
        for (turns) |a| for (turns) |b| {
            const old = ref.dock.solve(.{ .yaw = p.yaw }, .{ .x = q.position.x, .z = q.position.z, .yaw = q.yaw }, radius, if (a == .left) -1 else 1, if (b == .left) -1 else 1);
            const legs = try geo.docking.tangent(p, q, radius, a, b);
            try t.expectEqual(old == null, legs == null);
            if (old) |path| for (path, legs.?) |expected, current| {
                try t.expectApproxEqAbs(expected.meters, current.meters, 1e-9);
                try t.expectApproxEqAbs(expected.curve, current.curvature, 1e-12);
            };
        };
    }
}
