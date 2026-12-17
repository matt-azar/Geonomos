//! Compare trusted, single-mesh GLBs through the two independent decoders.
//! The viewer's animation helpers expect synchronized tracks and uniform
//! joint scale. No game behavior or procedural motion is involved.
const std = @import("std");
const geo = @import("geonomos");
const ref = @import("reference");
const V = geo.geometry.Vec3;
const Transform = geo.geometry.Transform;
const Matrix = ref.model.Mat4;
const t = std.testing;

const Report = struct {
    reduced: usize = 0,
    vertices: usize = 0,
    triangles: usize = 0,
    joints: usize = 0,
    clips: usize = 0,
    sampled: usize = 0,
    max_distance: f32 = 0,
};

fn vector(v: [3]f32) V {
    return .init(v[0], v[1], v[2]);
}

fn compareMatrix(m: Matrix, frame: Transform, tolerance: f32) !void {
    for ([_]V{ frame.x, frame.y, frame.z, frame.pos }, 0..) |v, i| {
        const offset = 4 * i;
        try t.expectApproxEqAbs(m[offset], v.x, tolerance);
        try t.expectApproxEqAbs(m[offset + 1], v.y, tolerance);
        try t.expectApproxEqAbs(m[offset + 2], v.z, tolerance);
    }
}

fn trackMatrices(input: ref.model.Model, clip: *const ref.model.Clip, phase: f32, out: []Matrix) !void {
    var bones: [ref.model.max_bones]ref.math.Joint = undefined;
    for (input.bones, 0..) |bone, i| {
        try t.expectEqual(bone.scale[0], bone.scale[1]);
        try t.expectEqual(bone.scale[0], bone.scale[2]);
        bones[i] = .{ .position = bone.translation, .rotation = bone.rotation, .scale = bone.scale[0] };
    }
    const frame = ref.math.Frame.at(clip, phase);
    for (clip.channels, 0..) |ch, k| {
        const joint = &bones[ch.bone];
        const index: f64 = @floatFromInt(k);
        switch (ch.path) {
            .rotation => joint.rotation = ref.math.sample([4]f32, frame, index, 0),
            .translation => {
                const v = ref.math.sample(V, frame, index, 0);
                joint.position = .{ v.x, v.y, v.z };
            },
            .scale => {
                const v = ref.math.sample(V, frame, index, 0);
                try t.expect(v.x == v.y and v.z == v.y);
                joint.scale = v.x;
            },
        }
    }
    for (input.bones, 0..) |bone, i| {
        if (bone.parent) |id| bones[i] = bones[id].child(bones[i]);
        out[i] = bones[i].skin(bone.inverse_bind);
    }
}

fn point(m: Matrix, p: [3]f32) V {
    var result: [3]f32 = undefined;
    for (&result, 0..) |*x, k| x.* = m[k] * p[0] + m[k + 4] * p[1] + m[k + 8] * p[2] + m[k + 12];
    return vector(result);
}

fn compare(a: std.mem.Allocator, bytes: []const u8, report: *Report) !void {
    var arena = std.heap.ArenaAllocator.init(a);
    defer arena.deinit();
    const input = try ref.decoder.parse(arena.allocator(), bytes);
    var asset = try geo.glb.decode(a, bytes, .{});
    defer asset.deinit();
    try t.expectEqual(1, asset.meshes.len);
    try t.expectEqual(1, asset.skins.len);
    const skin = asset.skins[0];
    const mesh = asset.meshes[0];
    try t.expectEqual(input.bones.len, skin.joints.len);
    try t.expectEqual(input.surfaces.len, mesh.parts.len);
    try t.expectEqual(input.clips.len, asset.clips.len);
    try t.expect(input.clips.len > 0);
    for (input.bones, skin.joints) |bone, joint| {
        const node = asset.nodes[joint.node];
        try t.expectEqualStrings(bone.name, node.name);
        if (bone.parent) |i| try t.expectEqual(skin.joints[i].node, node.parent.?) else try t.expect(node.parent == null);
        try compareMatrix(bone.inverse_bind, joint.inverse_bind, 0);
    }
    var cursor: usize = 0;
    for (input.surfaces, mesh.parts) |surface, part| {
        const indices = try geo.detail.reduce(a, part, 48);
        defer a.free(indices);
        try t.expect(indices.len > 0 and indices.len <= part.triangles() * 3);
        for (indices) |index| try t.expect(index < part.vertices.len);
        report.reduced += indices.len / 3;
        try t.expectEqual(surface.count, part.indices.len);
        for (part.indices, 0..) |idx, i| try t.expectEqual(cursor + idx, input.indices[surface.first + i]);
        try t.expectEqualDeep(surface.albedo, part.material.albedo);
        try t.expectEqualDeep(surface.normal, part.material.normal);
        try t.expectEqualDeep(surface.orm, part.material.orm);
        try t.expectEqualDeep(surface.factor, part.material.factor);
        try t.expectEqual(surface.repeat, part.material.repeat);
        try t.expectEqual(part.vertices.len, part.uv.len);
        try t.expectEqual(part.vertices.len, part.influences.len);
        for (part.vertices, part.uv, part.influences, 0..) |v, uv, influence, i| {
            const src = input.vertices[cursor];
            try t.expectEqualDeep(vector(src.position), v.position);
            try t.expect(vector(src.normal).unit().minus(v.normal).length() < 0.00001);
            try t.expectEqualDeep(src.uv, uv);
            try t.expectEqualDeep(src.uv2, if (part.uv2.len == 0) @as([2]f32, @splat(0)) else part.uv2[i]);
            try t.expectEqualDeep(src.joints, influence.joints);
            for (src.weights, influence.weights) |lhs, rhs| try t.expectApproxEqAbs(lhs, rhs, 0.00001);
            cursor += 1;
        }
    }
    try t.expectEqual(input.vertices.len, cursor);

    var pose = try geo.model.Pose.init(a, &asset);
    defer pose.deinit();
    var palette: [ref.model.max_bones]Matrix = undefined;
    for (input.clips, asset.clips, 0..) |*clip, current, index| {
        try t.expectEqualStrings(clip.name, current.name);
        try t.expectEqual(clip.duration, current.duration);
        try t.expectEqual(clip.channels.len, current.channels.len);
        for (clip.channels, current.channels) |old, new| {
            try t.expectEqual(skin.joints[old.bone].node, new.node);
            try t.expectEqualStrings(@tagName(old.path), @tagName(new.path));
            try t.expectEqualSlices(f32, old.times, new.times);
            try t.expect(old.times.len >= 2);
            try t.expectEqualSlices(f32, clip.channels[0].times, old.times);
            for (old.values, new.values) |lhs, rhs| {
                for (lhs, rhs) |x, y| try t.expectApproxEqAbs(x, y, 0.00001);
            }
        }
        for ([_]f32{ 0, 0.137, 0.41, 0.87, 1 }) |phase| {
            try trackMatrices(input, clip, phase, &palette);
            try pose.sample(.identity, .{ .clip = index, .seconds = phase * current.duration, .loop = false });
            const matrices = pose.palettes[0];
            for (matrices, 0..) |m, i| try compareMatrix(palette[i], m, 0.0002);
            try t.expectEqual(input.vertices.len, pose.deformed.len);
            for (input.vertices, pose.deformed) |source, vertex| {
                var p = V.init(0, 0, 0);
                for (source.joints, source.weights) |joint, w| {
                    if (w > 0) p = p.plus(point(palette[joint], source.position).scale(w));
                }
                const delta = p.minus(vertex.position).length();
                try t.expect(delta <= 0.0005);
                report.max_distance = @max(delta, report.max_distance);
                report.sampled += 1;
            }
        }
    }
    report.vertices += input.vertices.len;
    report.triangles += input.indices.len / 3;
    report.joints += input.bones.len;
    report.clips += input.clips.len;
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    if (args.len < 2) return error.MissingRig;
    var report = Report{};
    for (args[1..]) |file| {
        const bytes = try std.Io.Dir.cwd().readFileAlloc(init.io, file, init.gpa, .limited(32 << 20));
        defer init.gpa.free(bytes);
        errdefer std.debug.print("Rig comparison failed for {s}\n", .{file});
        try compare(init.gpa, bytes, &report);
    }
    std.debug.print("Reduced detail: {d} triangles\n", .{report.reduced});
    std.debug.print("GLB agreement | {d} models | {d} vertices | {d} triangles | {d} joints | {d} clips | {d} animated positions | max difference {e}\n", .{
        args.len - 1, report.vertices, report.triangles, report.joints, report.clips, report.sampled, report.max_distance,
    });
}
