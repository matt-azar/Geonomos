//! Compare per-visitor A* with a shared destination field, including rebuilds.
const std = @import("std");
const geo = @import("geonomos");

pub const width = 96;
const goal = width * width - 1;
const visitors = 1024;
const policy: geo.route.Policy = .{ .gates = true, .off_road = 12 };

pub fn populate(map: *geo.route.Map) !void {
    const side = map.grid.width;
    for (0..map.grid.cells.len) |i| {
        const x = i % side;
        const z = i / side;
        if (x % 9 == 5 or z % 11 == 3) try map.setRoad(i, true);
        if (x == side / 2) try map.setEdge(i - 1, i, if (z % 21 == 0) .gate else .wall);
        if (x % 9 == 1 and z % 11 < 2) try map.setWeight(i, 0);
    }
    map.prepareRoads();
}

pub fn main(init: std.process.Init) !void {
    var map = try geo.route.Map.init(init.gpa, width, width);
    defer map.deinit();
    try populate(&map);
    var search: geo.route.Search = .{ .allocator = init.gpa };
    defer search.deinit();
    var field: geo.flow.Field = .{ .allocator = init.gpa };
    defer field.deinit();
    var starts: [visitors]usize = undefined;
    var costs: [visitors]?u64 = undefined;
    for (&starts, 0..) |*start, id| {
        var stream = geo.rng.at(73, id, 0, 0);
        start.* = @intCast(stream.below(width * width));
    }
    const begin = std.Io.Clock.awake.now(init.io);
    var expanded: usize = 0;
    for (starts, &costs) |start, *cost| {
        const route = try search.findWith(&map, start, goal, policy);
        cost.* = if (route) |path| path.cost else null;
        expanded += search.expanded;
    }
    const middle = std.Io.Clock.awake.now(init.io);
    try field.rebuild(&map, &.{goal}, policy);
    var sum: u64 = 0;
    var reached: usize = 0;
    for (starts, costs) |start, expected| {
        const next = try field.step(start);
        if (next) |step| {
            if (step.cost != expected) return error.CostMismatch;
            sum +%= step.cost;
            reached += 1;
        } else if (expected != null) return error.MissingRoute;
    }
    const end = std.Io.Clock.awake.now(init.io);
    std.debug.print("{d} requests, {d} reached, {d} expanded, checksum 0x{x}\n", .{ visitors, reached, expanded, sum });
    std.debug.print("Individual paths: {d} ns. Shared field build and next steps: {d} ns.\n", .{
        begin.durationTo(middle).toNanoseconds(),
        middle.durationTo(end).toNanoseconds(),
    });
}
