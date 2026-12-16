//! Optional comparisons against a trusted checkout. See compare-systems.sh.
const std = @import("std");
const ref = @import("reference");
const geo = @import("geonomos");
const t = std.testing;

test "fixed row partitions" {
    const Rows = struct {
        edges: [40][2]usize = @splat(.{ 0, 0 }),
        fn record(self: *@This(), i: usize, lo: usize, hi: usize) void {
            self.edges[i] = .{ lo, hi };
        }
    };
    for ([_]usize{ 0, 1, 255, 256, 257, 8199 }) |count| {
        var old: Rows = .{};
        var new: Rows = .{};
        ref.jobs.inOrder(&old, count, Rows.record);
        try geo.jobs.each(t.io, 4, count, &new, Rows.record);
        try t.expectEqualDeep(old, new);
    }
}

test "triangulated ground inside and outside the map" {
    var corners: [17 * 17]f32 = undefined;
    for (&corners, 0..) |*v, i| v.* = @as(f32, @floatFromInt(i * i % 97)) / 7 - 5;
    const old: ref.terrain.HeightField = .{ .n = 16, .cell = 2, .heights = &corners };
    const new = try geo.terrain.HeightField.init(&corners, 16, 16, 2);
    for (0..101) |i| for (0..101) |j| {
        const x = @as(f64, @floatFromInt(i)) / 3 - 0.5;
        const z = @as(f64, @floatFromInt(j)) / 3 - 0.5;
        try t.expectEqual(old.heightAt(x, z), new.heightAt(x, z));
    };
}

test "ordered radius queries after reference distance filtering" {
    var old: ref.spatial.SpatialIndex = .{};
    old.init();
    defer old.deinit();
    old.resize(128);
    old.begin();
    var new = try geo.spatial.Index.init(t.allocator, 8, 8, 16);
    defer new.deinit();
    var entries: [2048]geo.spatial.Entry = undefined;
    for (&entries, 0..) |*e, i| {
        var random = geo.rng.at(83, i, 0, 1);
        e.* = .{ .id = @intCast(i), .x = @as(f32, @floatFromInt(random.below(160))) - 16, .z = @as(f32, @floatFromInt(random.below(160))) - 16 };
        old.add(e.x, e.z, 0, i, 0);
    }
    old.build();
    try new.rebuild(&entries);
    for (entries[0..256], 0..) |center, i| {
        const radius: f32 = @floatFromInt(i % 45);
        var a = old.near(center.x, center.z, radius);
        var b = try new.near(center.x, center.z, radius);
        while (a.next()) |hit| {
            if (a.dist2(hit) > radius * radius) continue;
            try t.expectEqual(hit.row(), (b.next() orelse return error.MissingEntry).id);
        }
        try t.expect(b.next() == null);
    }
}

test "unit-weight paths and expansion counts across edits" {
    const n = 32;
    const count = n * n;
    const zero: [count]u8 = @splat(0);
    const deck: [count]f32 = @splat(0);
    var old: ref.map.Map = undefined;
    old.init();
    defer old.deinit();
    try t.expect(old.setCells(n, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &zero, &deck));
    var new = try geo.route.Map.init(t.allocator, n, n);
    defer new.deinit();
    var scratch: ref.route.Scratch = .{};
    defer scratch.free();
    var out: ref.map.List(i32) = .{};
    defer out.free();
    var search: geo.route.Search = .{ .allocator = t.allocator };
    defer search.deinit();
    for (0..3) |round| {
        if (round > 0) for (0..count) |i| {
            var r = geo.rng.at(73, i, round, 3);
            const blocked = r.below(5) == 0;
            _ = old.setCell(@intCast(i), if (blocked) ref.map.WATER else 0, 0, 0, 0, false);
            try new.setWeight(i, if (blocked) 0 else 1);
        };
        for (0..256) |pair| {
            const start: u32 = @intCast(pair * 3);
            const goal = count - 1 - start;
            ref.route.find(&old, &scratch, .dinosaur, start, goal, 1, &out);
            const result = try search.find(&new, start, goal);
            try t.expectEqual(out.len, if (result) |p| p.cells.len else 0);
            if (result) |p| for (p.cells, out.buf[0..out.len]) |a, b| try t.expectEqual(@as(u32, @intCast(b)), a);
            try t.expectEqual(scratch.expanded, search.expanded);
        }
    }
}

test "one-row storage preserves values and owns snapshots" {
    var original = ref.owned.PackedByteArray.fromSlice(&.{ 1, 2, 3, 4 });
    defer original.deinit();
    var grid = try geo.storage.Grid(u8).init(t.allocator, 4, 1, 0);
    defer grid.deinit();
    @memcpy(grid.cells, original.items());
    var a = original.share();
    defer a.deinit();
    var b = try grid.clone(t.allocator);
    defer b.deinit();
    for ([_]usize{ 2, 4, 1, 1024 }) |width| {
        original.resize(width);
        try grid.resize(width, 1, 0);
        try t.expectEqualSlices(u8, original.items(), grid.cells);
    }
    try t.expectEqualSlices(u8, a.items(), b.cells);
}
