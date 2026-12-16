//! Flood a valley and compare a detour with a short bridge through a crowd.
const std = @import("std");
const geo = @import("geonomos");
const side = 48;
const river = side / 2;
const middle = side / 2;
const CostSurvey = struct {
    field: geo.terrain.HeightField,
    visitors: *const geo.spatial.Index,
    weights: []u16,

    fn inspect(self: *CostSurvey, _: usize, first: usize, end: usize) void {
        for (first..end) |i| {
            const x: f32 = @as(f32, @floatFromInt(i % side)) + 0.5;
            const z: f32 = @as(f32, @floatFromInt(i / side)) + 0.5;
            if (self.field.heightAt(x, z) < 0) {
                self.weights[i] = 0;
                continue;
            }
            var nearby = self.visitors.near(x, z, 1.5) catch unreachable;
            var weight: u16 = 1;
            while (nearby.next() != null) weight += 1;
            self.weights[i] = weight;
        }
    }
};

const Report = struct { detour: usize, bridge: usize, cost_before: u64, cost_after: u64 };

fn plan(io: std.Io, allocator: std.mem.Allocator, workers: usize) !Report {
    var ground = try geo.storage.Grid(f32).init(allocator, side + 1, side + 1, 2);
    defer ground.deinit();
    // A ford at the north end remains above water.
    for (4..side + 1) |row| {
        const bank = ground.index(river, row).?;
        @memset(ground.cells[bank..][0..2], -1);
    }
    var index = try geo.spatial.Index.init(allocator, 6, 6, 8);
    defer index.deinit();
    var people: [96]geo.spatial.Entry = undefined;
    for (&people, 0..) |*entry, id| {
        var r = geo.rng.at(73, id, 0, 0);
        entry.* = .{ .id = @intCast(id), .x = @floatCast(r.range(2, river - 1)), .z = @floatCast(r.range(0, side)) };
    }
    try index.rebuild(&people);
    var weights: [side * side]u16 = undefined;
    var survey: CostSurvey = .{
        .field = try geo.terrain.HeightField.init(ground.cells, side, side, 1),
        .visitors = &index,
        .weights = &weights,
    };
    try geo.jobs.each(io, workers, weights.len, &survey, CostSurvey.inspect);

    var map = try geo.route.Map.init(allocator, side, side);
    defer map.deinit();
    for (weights, 0..) |weight, i| try map.setWeight(i, weight);
    var search: geo.route.Search = .{ .allocator = allocator };
    defer search.deinit();
    const start = middle * side;
    const goal = start + side - 1;
    const before = (try search.find(&map, start, goal)) orelse return error.NoFord;
    const detour = before.cells.len - 1;
    try map.setWeight(start + river, 1);
    const after = (try search.find(&map, start, goal)) orelse return error.NoBridge;
    return .{ .detour = detour, .bridge = after.cells.len - 1, .cost_before = before.cost, .cost_after = after.cost };
}

pub fn main(init: std.process.Init) !void {
    const result = try plan(init.io, init.gpa, 4);
    std.debug.print("Valley crossing with 96 visitors\nFord: {d} steps\nBridge available: {d} steps\n", .{ result.detour, result.bridge });
}

test "a bridge reduces travel cost and scheduling preserves results" {
    const one = try plan(std.testing.io, std.testing.allocator, 1);
    const four = try plan(std.testing.io, std.testing.allocator, 4);
    try std.testing.expectEqualDeep(one, four);
    try std.testing.expect(one.cost_after < one.cost_before);
    try std.testing.expect(one.bridge < one.detour);
}
