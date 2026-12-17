//! Run via compare-perspective.sh. The viewer owns the lens policy and fog.
const std = @import("std");
const geo = @import("geonomos");
const ref = @import("reference");
const park = @import("park");
const t = std.testing;
const V = geo.geometry.Vec3;
const view = geo.perspective;

fn vector(v: [3]f32) V {
    return .init(v[0], v[1], v[2]);
}

fn matchOrbit(o: ref.camera.Orbit, aspect: f32) !view.Camera {
    return .orbit(vector(o.target), o.yaw, o.pitch, o.distance, .{
        .aspect = aspect,
        .vertical_fov = 48.0 * std.math.pi / 180.0,
        .near = @max(0.08, 0.002 * o.distance),
        .far = @max(3 * o.extent, o.distance + 2 * o.extent + 50),
        .depth = .zero_to_one,
    });
}

fn close(expected: [3]f32, got: V, tolerance: f32) !void {
    for (expected, [_]f32{ got.x, got.y, got.z }) |a, b| try t.expectApproxEqAbs(a, b, tolerance);
}

test "view projection, transformed sphere, screen coverage, fog and frustum" {
    const bounds = geo.geometry.Bounds{ .min = .init(-2, 0, -1), .max = .init(3, 4, 1) };
    for (0..48) |i| {
        var r = geo.rng.at(902, i, 3, 0);
        const orbit = ref.camera.Orbit{
            .target = .{ 200, 3, 190 },
            .distance = @floatCast(r.range(4, 180)),
            .extent = 512,
            .yaw = @floatCast(r.range(0, 2 * std.math.pi)),
            .pitch = @floatCast(r.range(0.15, 1.5)),
        };
        const aspect: f32 = @floatCast(r.range(0.5, 2.5));
        const old = orbit.camera(aspect);
        const camera = try matchOrbit(orbit, aspect);
        try close(old.eye, camera.eye, 1e-5);
        for (old.mvp, camera.matrix()) |a, b| try t.expectApproxEqAbs(a, b, 0.00025);
        const original = ref.bounds.View.from(old);
        var frustum = camera.frustum();
        frustum.distance_limit = old.fog_end;
        for (0..256) |_| {
            const center: [3]f32 = .{ @floatCast(r.range(-100, 500)), @floatCast(r.range(-5, 25)), @floatCast(r.range(-110, 490)) };
            const scale: [3]f32 = .{ @floatCast(r.range(-3, 3)), @floatCast(r.range(0.2, 4)), @floatCast(r.range(0.5, 2)) };
            const yaw: f32 = @floatCast(r.range(-3, 3));
            const matrix = ref.bounds.world(center, yaw, scale);
            const old_sphere = ref.bounds.Sphere.transformed(.{ .min = .{ -2, 0, -1 }, .max = .{ 3, 4, 1 } }, matrix);
            const frame = geo.geometry.Transform.at(vector(center)).yaw(yaw).scaled(vector(scale));
            const sphere = view.Sphere.fromBounds(bounds, frame);
            try close(old_sphere.center, sphere.center, 0.0001);
            try t.expectApproxEqAbs(old_sphere.radius, sphere.radius, 0.00001);
            try t.expectEqual(original.sees(old_sphere), frustum.sees(sphere));
            if (camera.forward.dot(sphere.center.minus(camera.eye)) > camera.lens.near) {
                try t.expectApproxEqRel(original.coverage(old_sphere), camera.coverage(sphere), 0.0001);
            }
        }
    }
}

test "actual minimap terrain and water picks with a rotating camera and sky misses" {
    const n = 32;
    var original: park.map.Map = undefined;
    original.init();
    defer original.deinit();
    var data = park.storage.host.PackedFloat32Array.init();
    defer data.deinit();
    data.resize((n + 1) * (n + 1));
    for (data.itemsMut(), 0..) |*v, i| v.* = 2 + @as(f32, @floatFromInt(i % (n + 1))) * 0.05;
    try t.expect(original.setHeights(&data, n, 2));
    const field = try geo.terrain.HeightField.init(data.items(), n, n, 2);
    const width = 800;
    const height = 450;
    var land: usize = 0;
    var water: usize = 0;
    var misses: usize = 0;
    for (0..16) |i| {
        const orbit = ref.camera.Orbit{
            .target = .{ 30, 2.75, 32 },
            .extent = n * 2,
            .distance = 16,
            .yaw = @as(f32, @floatFromInt(i)) * (std.math.pi / 8.0),
            .pitch = if (i % 2 == 0) 0.15 else 0.83,
        };
        const camera = try matchOrbit(orbit, @as(f32, width) / height);
        for ([_]f32{ 0, 4 }) |level| {
            original.water_level = level;
            for (0..9) |col| for (0..7) |row| {
                const x: f32 = @floatFromInt(80 * col + 80);
                const y: f32 = @floatFromInt(65 * row + 30);
                const expected = ref.minimap.pick(&original, orbit, width, height, x, y);
                const got = camera.pick(field, level, x, y, width, height);
                try t.expectEqual(expected != null, got != null);
                if (expected) |point| {
                    // The original marcher refines a 0.75-unit step 12 times.
                    // The engine intersects the triangle of the selected cell.
                    try close(point, got.?.point, 0.001);
                    if (level == 0) {
                        try t.expect(got.?.surface == .land);
                        land += 1;
                    } else {
                        try t.expect(got.?.surface == .water);
                        water += 1;
                    }
                } else misses += 1;
            };
        }
    }
    try t.expect(land > 0 and water > 0 and misses > 0);
}

test "foreground fade for tracking and ordinary views" {
    if (comptime !@hasDecl(ref.bounds, "Foliage")) return error.SkipZigTest;
    if (comptime !@hasDecl(ref.bounds.Foliage, "fadeTo")) return error.SkipZigTest;
    var rng = geo.rng.at(109, 7, 4, 6);
    for (0..4096) |i| {
        const eye = [3]f32{ 0, 3, @floatCast(rng.range(1, 65)) };
        const target = [3]f32{ 0, 2, -6 };
        const p = [3]f32{ @floatCast(rng.range(-7, 7)), 0, @floatCast(rng.range(-10, 30)) };
        const park_tree = ref.bounds.Foliage{ .base = p, .height = 8, .radius = 2 };
        const tree = geo.detail.Foliage{ .base = vector(p), .height = 8, .radius = 2 };
        const distance = vector(eye).minus(vector(target)).length();
        try t.expectApproxEqAbs(park_tree.fadeTo(eye, target, distance, i % 2 == 0), tree.obstruction(vector(eye), vector(target), i % 2 == 0), 0.00002);
    }
}
