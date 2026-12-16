//! Three delivery drivers receive three requests at the same time. Only Rae
//! has a gate key. Compare taking the nearest driver with planning all trips.
const std = @import("std");
const geo = @import("geonomos");
const t = std.testing;

const width = 15;
const depth = 7;
fn stop(x: usize) usize {
    return 3 * width + x;
}
const Driver = struct { name: []const u8, origin: usize, key: bool = false };
const drivers = [_]Driver{
    .{ .name = "Rae", .origin = stop(4), .key = true },
    .{ .name = "Kai", .origin = stop(0) },
    .{ .name = "Jo", .origin = stop(5) },
};
const destinations = [_]usize{ stop(3), stop(6), stop(12) };
const names = [_][]const u8{ "Meadow", "Nursery", "Hilltop" };
const offers = drivers.len * destinations.len;

const Report = struct {
    greedy: usize = 0,
    delivered: usize = 0,
    steps: usize = 0,
    jobs: [drivers.len]?usize = @splat(null),
};

fn depot(a: std.mem.Allocator) !geo.route.Map {
    var map = try geo.route.Map.init(a, width, depth);
    errdefer map.deinit();
    for (0..depth) |z| {
        const left = z * width + 8;
        try map.setEdge(left, left + 1, if (z == 3) .gate else .wall);
    }
    return map;
}

fn nearestFirst(costs: [offers]geo.dispatch.Cost) usize {
    var used: [drivers.len]bool = @splat(false);
    var count: usize = 0;
    for (0..destinations.len) |task| {
        var best: ?usize = null;
        var minimum: u64 = 0;
        for (0..drivers.len) |worker| {
            if (used[worker]) continue;
            const price = costs[worker * destinations.len + task] orelse continue;
            if (best == null or price < minimum) {
                minimum = price;
                best = worker;
            }
        }
        if (best) |worker| {
            used[worker] = true;
            count += 1;
        }
    }
    return count;
}

fn dispatch(map: *const geo.route.Map, batch: *geo.route.Batch, plan: *geo.dispatch.Plan, io: std.Io, threads: usize) !Report {
    var requests: [offers]geo.route.Request = undefined;
    for (drivers, 0..) |driver, i| {
        for (destinations, 0..) |destination, j| {
            requests[i * destinations.len + j] = .{
                .start = driver.origin,
                .goal = destination,
                .policy = .{ .gates = driver.key },
            };
        }
    }
    var costs: [offers]geo.dispatch.Cost = undefined;
    try batch.runCosts(io, threads, map, &requests, &costs);
    const pairs = try plan.solve(drivers.len, destinations.len, &costs);
    var report: Report = .{ .greedy = nearestFirst(costs) };

    // Only recover paths for drivers actually assigned. In a game that
    // accepts edits between these phases, compare map revisions first.
    var chosen: [drivers.len]geo.route.Request = undefined;
    for (pairs, 0..) |pair, i| chosen[i] = requests[pair.worker * destinations.len + pair.task];
    try batch.run(io, threads, map, chosen[0..pairs.len]);
    for (pairs, 0..) |pair, i| {
        const path = (try batch.get(i)).path orelse return error.Unreachable;
        if (path.cost != pair.cost or path.cells[0] != drivers[pair.worker].origin or
            path.cells[path.cells.len - 1] != destinations[pair.task]) return error.RouteMismatch;
        report.jobs[pair.worker] = pair.task;
        report.delivered += 1;
        report.steps += path.cells.len - 1;
    }
    return report;
}

pub fn main(init: std.process.Init) !void {
    var map = try depot(init.gpa);
    defer map.deinit();
    var batch: geo.route.Batch = .{ .allocator = init.gpa };
    defer batch.deinit();
    var plan: geo.dispatch.Plan = .{ .allocator = init.gpa };
    defer plan.deinit();
    for ([_]geo.route.Edge{ .gate, .wall, .open }) |access| {
        try map.setEdge(stop(8), stop(9), access);
        const report = try dispatch(&map, &batch, &plan, init.io, 4);
        std.debug.print("{s} | nearest first {d}/3 | planned {d}/3 in {d} steps\n", .{
            @tagName(access), report.greedy, report.delivered, report.steps,
        });
        for (drivers, report.jobs) |driver, j| {
            std.debug.print("  {s}  {s}\n", .{ driver.name, if (j) |task| names[task] else "idle" });
        }
    }
}

test "the driver with gate access takes the only trip across it" {
    var map = try depot(t.allocator);
    defer map.deinit();
    var batch: geo.route.Batch = .{ .allocator = t.allocator };
    defer batch.deinit();
    var plan: geo.dispatch.Plan = .{ .allocator = t.allocator };
    defer plan.deinit();
    const expected = Report{ .greedy = 2, .delivered = 3, .steps = 12, .jobs = .{ 2, 0, 1 } };
    try t.expectEqualDeep(expected, try dispatch(&map, &batch, &plan, t.io, 1));
    try t.expectEqual(12 * geo.route.straight, plan.total);
    try t.expectEqualDeep(expected, try dispatch(&map, &batch, &plan, t.io, 4));
    try map.setEdge(stop(8), stop(9), .wall);
    try t.expect(batch.revision != map.revision);
    const closed = Report{ .greedy = 2, .delivered = 2, .steps = 2, .jobs = .{ 0, null, 1 } };
    try t.expectEqualDeep(closed, try dispatch(&map, &batch, &plan, t.io, 4));
    try map.setEdge(stop(8), stop(9), .open);
    const open = try dispatch(&map, &batch, &plan, t.io, 4);
    try t.expectEqual(3, open.greedy);
    try t.expectEqual(3, open.delivered);
    try t.expectEqual(12, open.steps);
    try t.expectEqualDeep(open, try dispatch(&map, &batch, &plan, t.io, 1));
}
