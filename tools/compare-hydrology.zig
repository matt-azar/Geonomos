//! Optional comparisons against a pinned reference tree. The game's
//! generator, map types and regional access rules stay on the test side.
const std = @import("std");
const geo = @import("geonomos");
const hydro = geo.hydrology;
const ref = @import("reference");
const native = @import("park");
const world = native.map;
const t = std.testing;
const a = t.allocator;

fn erosion(field: geo.terrain.HeightField, level: f64, seed: u64) !void {
    const n = field.heights.len;
    const mask = try a.alloc(f32, n);
    defer a.free(mask);
    const expected = try a.dupe(f32, field.heights);
    defer a.free(expected);
    const actual = try a.dupe(f32, field.heights);
    defer a.free(actual);
    const scratch = try a.alloc(f32, n);
    defer a.free(scratch);
    const choices = try a.alloc(u32, n);
    defer a.free(choices);

    var random = geo.rng.at(seed, 7, 1, 80);
    for (mask) |*w| w.* = @as(f32, @floatFromInt(random.below(5))) / 4;
    var rain: [1024]hydro.Drop = undefined;
    var starts: [rain.len]i32 = undefined;
    var jitter: [rain.len * 2]f32 = undefined;
    for (&rain, &starts, 0..) |*drop, *pick, i| {
        drop.* = .{ .pick = @truncate(random.next()), .x = @floatCast(random.float()), .z = @floatCast(random.float()) };
        pick.* = @bitCast(drop.pick);
        jitter[2 * i] = drop.x;
        jitter[2 * i + 1] = drop.z;
    }
    const threshold = level + 0.25;
    try t.expect(native.erosion.run(expected, field.width, mask, &starts, &jitter, threshold, level, scratch, choices));
    var edit = geo.terrain.Edit.init(a);
    defer edit.deinit();
    const method = hydro.Erosion{ .start_above = threshold, .cutoff = level - 0.5 };
    try t.expect(try method.preview(field, mask, &rain, &edit) != null);
    try edit.apply(actual, .forward);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(expected), std.mem.sliceAsBytes(actual));
    try edit.apply(actual, .reverse);
    try t.expectEqualSlices(u8, std.mem.sliceAsBytes(field.heights), std.mem.sliceAsBytes(actual));
}

fn checkOrder(expected: []const i32, actual: []const u32) !void {
    try t.expectEqual(expected.len, actual.len);
    for (expected, actual) |x, y| try t.expectEqual(@as(i64, x), y);
}

fn compare(map: *world.Map, tiles: []const hydro.Tile) !usize {
    const side: usize = @intCast(map.n);
    var survey = try hydro.Survey.init(a, side, side, tiles);
    defer survey.deinit();
    try t.expectEqual(map.regionCount(), survey.regions.len);
    const largest: i32 = if (survey.largest) |id| @intCast(id) else -1;
    try t.expectEqual(map.regionLargest(), largest);
    for (0..tiles.len) |i| {
        const id: i32 = if (survey.regionAt(i)) |region| @intCast(region) else -1;
        try t.expectEqual(map.region[i], id);
        try t.expectEqual(map.sea[i] != 0, survey.isSea(i));
    }
    const allowed = try a.alloc(bool, survey.regions.len);
    defer a.free(allowed);
    for (survey.regions, 0..) |region, i| {
        const old = map.regionInfo(@intCast(i)).?;
        try checkOrder(old.cells, region.cells);
        try checkOrder(old.shore, region.shore);
        try checkOrder(old.fresh, region.fresh);
        allowed[i] = map.isExhibit(@intCast(i));
    }

    var expected = native.Pairs{};
    defer expected.deinit();
    var search = hydro.Search{ .allocator = a };
    defer search.deinit();
    var total: usize = 0;
    for (allowed, 0..) |eligible, i| {
        for ([_]bool{ false, true }) |wild| {
            native.survey(map, @intCast(i), wild, &expected);
            const found: []const hydro.Hop = if (wild or eligible)
                try search.find(&survey, i, .{ .fresh_only = wild, .islands = allowed })
            else
                &.{};
            try t.expectEqual(expected.len, found.len * 2);
            for (found, 0..) |hop, j| {
                try t.expectEqual(@as(i64, expected.items[2 * j]), hop.cell);
                try t.expectEqual(@as(i64, expected.items[2 * j + 1]), hop.previous);
            }
            total += found.len;
        }
    }
    return total;
}

fn setMap(map: *world.Map, grid: ref.Grid) !void {
    try t.expect(map.setCells(grid.h.n, grid.water, grid.path, grid.road, grid.track, grid.mid, grid.bridge, grid.tree, grid.bollard, grid.built, grid.deck));
}

test "hydrology: generated standalone islands, weighted erosion and ordered surveying" {
    var total: usize = 0;
    for ([_]u64{ 7, 321, 8852, std.math.maxInt(u64) }, [_]f64{ 0, 4.5, -2, 0.1 }, [_]u32{ 64, 127, 128, 192 }) |seed, level, side| {
        var grid = try ref.Grid.init(a, side, 2, level);
        defer grid.deinit();
        try ref.terrain.generate(a, seed, side, level, grid.heights);
        grid.updateWater();
        const field = try geo.terrain.HeightField.init(grid.heights, side, side, 2);
        const tiles = try a.alloc(hydro.Tile, grid.water.len);
        defer a.free(tiles);
        try hydro.classify(field, level, tiles);
        for (grid.water, tiles) |before, tile| try t.expectEqual(before != 0, tile.kind == .water);
        try erosion(field, level, seed);
        var map: world.Map = undefined;
        map.init();
        defer map.deinit();
        try setMap(&map, grid);
        total += try compare(&map, tiles);
    }
    try t.expect(total > 0);
}

test "hydrology: changing structures, barriers, public and isolated banks" {
    const side = 16;
    var total: usize = 0;
    for (0..48) |sample| {
        var grid = try ref.Grid.init(a, side, 2, 0);
        defer grid.deinit();
        var map: world.Map = undefined;
        map.init();
        defer map.deinit();
        try setMap(&map, grid);
        var tiles: [side * side]hydro.Tile = @splat(.{});
        var r = geo.rng.at(590, sample, 1, 3);
        for (&tiles, 0..) |*tile, i| {
            const kind: hydro.Kind = switch (r.below(24)) {
                0 => .crossing,
                1 => .covered,
                2 => .obstacle,
                3...9 => .water,
                else => .land,
            };
            tile.kind = kind;
            const flags: u8 = switch (kind) {
                .land => if (i % side == 0) world.PATH else 0,
                .obstacle => world.BUILT,
                else => world.WATER,
            };
            const bridge: u8 = switch (kind) {
                .crossing => world.BRIDGE_TRACK,
                .covered => world.BRIDGE_FOOT,
                else => 0,
            };
            _ = map.setCell(@intCast(i), flags, bridge, 0, 0, false);
        }
        map.regionsStale(0, -1, &.{});
        total += try compare(&map, &tiles);
        for (&tiles, 0..) |*tile, i| {
            const x = i % side;
            const z = i / side;
            if (r.below(7) == 0) {
                _ = map.setEdge(0, @intCast(i), world.FENCE_BASIC);
                tile.barriers.north = true;
            }
            if (r.below(6) == 0) {
                _ = map.setEdge(1, @intCast(z * (side + 1) + x), world.FENCE_HIGH);
                tile.barriers.west = true;
            }
        }
        total += try compare(&map, &tiles);
    }
    try t.expect(total > 0);
}
