//! A downstream host owns these arrays. A zero weight or a flooded cell is
//! blocked. Bit seven is a road. Other positive weights are terrain costs.
const std = @import("std");
const geo = @import("geonomos");
const width = 48;
const depth = 32;
const cells = width * depth;
const corners = (width + 1) * (depth + 1);
const first_span = 10 * width + 24;
const last_span = 23 * width + 24;
const seed = 0xF045;

const Translation = struct {
    tiles: []const u8,
    field: geo.terrain.HeightField,
    crowds: *const geo.spatial.Index,
    weights: []u16,

    fn run(ctx: *Translation, _: usize, first: usize, end: usize) void {
        for (first..end) |i| {
            const x = @as(f32, @floatFromInt(i % width)) + 0.5;
            const z = @as(f32, @floatFromInt(i / width)) + 0.5;
            const base: u16 = ctx.tiles[i] & 0x7f;
            const y = ctx.field.heightAt(x, z);
            ctx.weights[i] = 0;
            if (base == 0 or !(y >= 0 and y < 10)) continue;
            var nearby = ctx.crowds.near(x, z, 2.8) catch unreachable;
            var congestion: u16 = 0;
            while (nearby.next()) |_| congestion += 1;
            ctx.weights[i] = base + congestion + @as(u16, @intFromFloat(y));
        }
    }
};

fn solve(a: std.mem.Allocator, io: std.Io, workers: u8, tiles: []const u8, heights: []const f32, out: []i32) !usize {
    if (tiles.len != cells or heights.len != corners or out.len < cells + 4) return error.InvalidBuffer;
    for (heights) |y| if (!std.math.isFinite(y)) return error.InvalidHeight;
    var index = try geo.spatial.Index.init(a, width / 4, depth / 4, 4);
    defer index.deinit();
    var visitors: [180]geo.spatial.Entry = undefined;
    for (&visitors, 0..) |*visitor, id| {
        var stream = geo.rng.at(seed, id, 35, 0);
        visitor.* = .{ .id = @intCast(id), .x = @floatCast(stream.range(0, width)), .z = @floatCast(stream.range(0, depth)) };
    }
    try index.rebuild(&visitors);
    var grid = try geo.storage.Grid(u16).init(a, width, depth, 0);
    defer grid.deinit();
    var ctx = Translation{
        .tiles = tiles,
        .field = try .init(heights, width, depth, 1),
        .crowds = &index,
        .weights = grid.cells,
    };
    try geo.jobs.each(io, workers, cells, &ctx, Translation.run);
    var map = try geo.route.Map.init(a, width, depth);
    defer map.deinit();
    try map.setWeights(grid.cells);
    for (tiles, 0..) |tile, i| if (tile & 0x80 != 0) try map.setRoad(i, true);
    map.prepareRoads();
    var planner = geo.route.Search{ .allocator = a };
    defer planner.deinit();
    const path = try planner.findWith(&map, 8 * width + 2, 11 * width + 44, .{ .off_road = 3 });
    const cost = if (path) |p| p.cost else 0;
    out[0] = if (path) |p| @intCast(p.cells.len) else 0;
    out[1] = @intCast(planner.expanded);
    out[2] = @bitCast(@as(u32, @truncate(cost)));
    out[3] = @bitCast(@as(u32, @truncate(cost >> 32)));
    if (path) |p| for (p.cells, 4..) |i, j| {
        out[j] = @intCast(i);
    };
    return 4 + @as(usize, @intCast(out[0]));
}

// Synchronous call from the example host. No pointer is retained. Only
// the adapter knows which engine supplied the packed arrays.
export fn probe_solve(tiles: [*]const u8, n: usize, heights: [*]const f32, h: usize, out: [*]i32, cap: usize) usize {
    if (n != cells or h != corners or cap < cells + 4) return 0;
    var runtime: std.Io.Threaded = .init_single_threaded;
    defer runtime.deinit();
    return solve(std.heap.page_allocator, runtime.io(), 1, tiles[0..n], heights[0..h], out[0..cap]) catch 0;
}

export fn probe_capacity() usize {
    return cells + 4;
}

pub fn main(init: std.process.Init) !void {
    const cwd = std.Io.Dir.cwd();
    var tiles: [cells]u8 = undefined;
    var heights: [corners]f32 = undefined;
    for (&tiles, 0..) |*tile, i| {
        var r = geo.rng.at(seed, i, 0, 3);
        tile.* = if (i % width == 24) 0 else if (i / width == 10 or i / width == 23) 0x81 else @intCast(1 + r.below(3));
    }
    tiles[first_span] = 0x81;
    tiles[last_span] = 0x81;
    for (&heights, 0..) |*y, i| {
        var r = geo.rng.at(seed, i, 0, 4);
        y.* = @as(f32, @floatFromInt(r.below(12))) * 0.25;
    }
    try geo.snapshot.replace(cwd, init.io, "terrain.bin", std.mem.asBytes(&heights));
    try geo.snapshot.replace(cwd, init.io, "tiles.bin", &tiles);
    var expected: [cells + 4]i32 = undefined;
    var actual: [cells + 4]i32 = undefined;
    for ([_][]const u8{ "open.bin", "detour.bin", "closed.bin" }, 0..) |file, scenario| {
        if (scenario == 1) tiles[first_span] = 0;
        if (scenario == 2) heights[23 * (width + 1) + 24] = -16;
        const n = try solve(init.gpa, init.io, 4, &tiles, &heights, &expected);
        const count = probe_solve(&tiles, tiles.len, &heights, heights.len, &actual, actual.len);
        if (n != count or !std.mem.eql(i32, actual[0..count], expected[0..n])) return error.HostMismatch;
        if (scenario < 2) {
            const via: i32 = if (scenario == 0) first_span else last_span;
            if (std.mem.findScalar(i32, expected[4..n], via) == null) return error.WrongCrossing;
        } else if (n != 4) return error.UnexpectedRoute;
        try geo.snapshot.replace(cwd, init.io, file, std.mem.sliceAsBytes(expected[0..n]));
        std.debug.print("Consumer {s} | {d} cells | {d} expansions\n", .{ file, expected[0], expected[1] });
    }
}
