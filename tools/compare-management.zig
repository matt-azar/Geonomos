//! Compile in isolation against the game's own actions and interval sampler.
const std = @import("std");
const t = std.testing;
const geo = @import("geonomos");
const ref = @import("reference");
const input = ref.input;
fn defaults() [input.ids.len]geo.bindings.Binding {
    @setEvalBranchQuota(100000);
    var bindings: [input.ids.len]geo.bindings.Binding = undefined;
    for (input.ids, &bindings) |id, *b| {
        const entry = input.catalog.get(id);
        b.* = .{ .action = @backingInt(id), .contexts = entry.scope, .keys = entry.defaults };
    }
    return bindings;
}

test "all physical defaults resolve in their own contexts" {
    const M = geo.bindings.Map(&defaults());
    var keys = try M.init();
    var original = input.Set{};
    const rows = defaults();
    for (rows, input.ids) |row, id| {
        for (row.keys) |key| {
            if (key == 0) continue;
            try t.expect(original.hit(id, key));
            for (0..8) |i| {
                const bit = @as(u32, 1) << @intCast(i);
                if (row.contexts & bit != 0) try t.expectEqual(row.action, keys.hit(bit, key).?);
            }
        }
    }
    // Compare warnings with the engine's transactional rejection policy.
    try original.bind(.forward, 's');
    try t.expect(original.clash(.forward) != null);
    try t.expectError(error.KeyConflict, keys.rebind(&.{.{ .action = @backingInt(input.Id.forward), .keys = .{ 's', 0, 0 } }}));
}
test "frame interval distributions agree across percentile boundaries" {
    var random = geo.rng.at(19, 78, 45, 2);
    for ([_]usize{ 1, 2, 19, 20, 21, 99, 100, 101, 200, 4096 }) |n| {
        var a: [4096]u64 = undefined;
        var b: [4096]u64 = undefined;
        for (a[0..n]) |*value| value.* = random.below(80_000_000);
        @memcpy(b[0..n], a[0..n]);
        const old = ref.stats.Stats.measure(a[0..n]);
        const current = try geo.profile.Stats.measure(b[0..n], 33 * std.time.ns_per_ms);
        inline for (@typeInfo(geo.profile.Stats).@"struct".field_names) |field| try t.expectEqual(@field(old, field), @field(current, field));
    }
}

test "moving sound matches left and right gain from the reference mixer" {
    var random = geo.rng.at(90210, 5, 7, 2);
    const listener = geo.sound.Listener{};
    for (0..4096) |_| {
        const p = [3]f32{ @floatCast(random.range(-12, 12)), @floatCast(random.range(-4, 4)), @floatCast(random.range(-9, 9)) };
        const old = ref.sampling.gains(p, 10);
        const level = try listener.level(.{ .position = .init(p[0], p[1], p[2]), .reach = 10 });
        const stereo = try level.channels();
        try t.expectApproxEqAbs(old[0], stereo.left, 1e-6);
        try t.expectApproxEqAbs(old[1], stereo.right, 1e-6);
    }
}

test "tree scatter enumerates the same unblocked cells in row order" {
    var scratch: [17 * 17]geo.layout.Point = undefined;
    const blocked: [17 * 17]u8 = @splat(0);
    for (ref.sampling.densities, 0..) |probability, r| {
        const radius: u8 = @intCast(r);
        for (0..64) |seed| {
            const brush = geo.terrain.Scatter{ .radius = radius, .center = .{ .x = 8, .z = 8 }, .spacing = 0, .stroke = @intCast(seed), .density = probability };
            const points = try brush.plan(17, 17, &blocked, &scratch);
            var matched: usize = 0;
            for (0..17) |z| for (0..17) |x| {
                const dx = @as(i64, @intCast(x)) - 8;
                const dz = @as(i64, @intCast(z)) - 8;
                if (dx * dx + dz * dz > r * (r + 1) or !ref.sampling.selected(@intCast(x), @intCast(z), @intCast(seed), radius)) continue;
                try t.expect(matched < points.len);
                try t.expectEqual(z * 17 + x, points[matched].index(17));
                matched += 1;
            };
            try t.expectEqual(matched, points.len);
        }
    }
}
