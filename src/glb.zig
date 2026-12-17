//! Import binary glTF 2.0 scenes into the portable model runtime. Meshes
//! and clips use embedded buffers. Textures are validated sibling names.
//! Decoding needs no file access, graphics context or persistent input bytes.
const std = @import("std");
const gltf = @import("gltf.zig");
const model = @import("model.zig");
const scene = @import("scene.zig");
const geometry = @import("geometry.zig");
const V = geometry.Vec3;
const Allocator = std.mem.Allocator;
const eq = gltf.eq;

pub const Options = struct {
    /// Use the file's default scene, falling back to the first. If there
    /// are no scenes, include every root in the file.
    scene_index: ?usize = null,
    max_bytes: usize = 128 << 20,
    max_json: usize = 8 << 20,
    max_scratch: usize = 64 << 20,
    max_nodes: usize = 65536,
    max_parts: usize = 4096,
    max_vertices: usize = 2_000_000,
    max_indices: usize = 6_000_000,
    max_keys: usize = 1_000_000,
    /// Total joints across skins. Each skin uses 16-bit local joint IDs.
    max_joints: usize = 65536,
};

/// On success, the caller owns one independent Asset. On failure, all
/// temporary and retained allocations are released.
pub fn decode(a: Allocator, bytes: []const u8, options: Options) !model.Asset {
    if (bytes.len > options.max_bytes) return error.ModelTooLarge;
    var budget = gltf.Budget{ .backing = a, .remaining = options.max_scratch };
    var temp = std.heap.ArenaAllocator.init(budget.allocator());
    defer temp.deinit();
    const tmp = temp.allocator();
    const file = try gltf.File.parse(tmp, bytes, options.max_json);
    const doc = &file.doc;
    if (doc.nodes.len == 0 or doc.meshes.len == 0) return error.EmptyScene;
    if (doc.nodes.len > @min(options.max_nodes, std.math.maxInt(u32)) or
        doc.meshes.len > options.max_parts or doc.animations.len > options.max_keys or
        doc.skins.len > options.max_joints) return error.ModelTooLarge;

    var arena = std.heap.ArenaAllocator.init(a);
    errdefer arena.deinit();
    const output = arena.allocator();
    var reader = Reader{ .file = &file, .out = output, .tmp = tmp, .left = options };
    const nodes = try output.alloc(model.Node, doc.nodes.len);
    const order = try reader.hierarchy(nodes);
    const skins = try reader.skins(nodes, order);
    try reader.validateTextures();
    const meshes = try reader.geometryData(nodes, skins);
    const clips = try reader.animations(nodes);
    return .{ .arena = arena, .nodes = nodes, .order = order, .meshes = meshes, .skins = skins, .clips = clips };
}

fn take(remaining: *usize, n: usize) !void {
    if (n > remaining.*) return error.ModelTooLarge;
    remaining.* -= n;
}

const Reader = struct {
    file: *const gltf.File,
    out: Allocator,
    tmp: Allocator,
    left: Options,

    fn hierarchy(self: *Reader, nodes: []model.Node) ![]const u32 {
        const doc = &self.file.doc;
        for (doc.nodes, nodes) |raw, *node| {
            if (raw.mesh) |mesh| if (mesh >= doc.meshes.len) return error.InvalidMesh;
            if (raw.skin) |id| if (raw.mesh == null or id >= doc.skins.len) return error.InvalidSkin;
            node.* = .{ .name = try self.out.dupe(u8, raw.name), .mesh = raw.mesh, .skin = raw.skin };
            if (raw.matrix) |m| {
                if (raw.translation != null or raw.scale != null or raw.rotation != null) return error.InvalidMatrix;
                node.fixed = try gltf.matrix(m);
            } else {
                if (raw.rotation) |q| node.rest.rotation = geometry.Quat.init(q).unit() orelse return error.InvalidRotation;
                if (raw.translation) |p| node.rest.translation = gltf.vector(p);
                if (raw.scale) |s| node.rest.scale = gltf.vector(s);
                if (!node.rest.scale.finite() or !node.rest.translation.finite()) return error.NonFinite;
            }
        }
        // A strict forest gives every non-root exactly one parent. An
        // iterative traversal handles deeply nested exports without recursion.
        for (doc.nodes, 0..) |raw, id| {
            for (raw.children) |child| {
                if (child >= nodes.len or nodes[child].parent != null) return error.InvalidHierarchy;
                nodes[child].parent = @intCast(id);
            }
        }
        const index = self.left.scene_index orelse (doc.scene orelse 0);
        if (doc.scenes.len > 0) {
            if (index >= doc.scenes.len) return error.InvalidScene;
            for (doc.scenes[index].nodes) |id| {
                if (id >= nodes.len or nodes[id].parent != null or nodes[id].visible) return error.InvalidScene;
                nodes[id].visible = true;
            }
        } else if (doc.scene != null or self.left.scene_index != null) return error.InvalidScene;
        const order = try self.out.alloc(u32, nodes.len);
        var end: usize = 0;
        for (nodes, 0..) |*node, i| {
            if (node.parent != null) continue;
            if (doc.scenes.len == 0) node.visible = true;
            order[end] = @intCast(i);
            end += 1;
        }
        var i: usize = 0;
        while (i < end) : (i += 1) {
            const id = order[i];
            for (doc.nodes[id].children) |child| {
                nodes[child].visible = nodes[id].visible;
                order[end] = child;
                end += 1;
            }
        }
        if (end != nodes.len) return error.InvalidHierarchy;
        return order;
    }

    fn skins(self: *Reader, nodes: []const model.Node, order: []const u32) ![]const model.Skin {
        const doc = &self.file.doc;
        if (doc.skins.len == 0) return &.{};
        // Number each tree in preorder. The interval for a subtree gives
        // a constant-time ancestor test, even for very deep skeletons.
        const Range = struct { start: usize = 0, size: usize = 1, root: u32 = 0, last_skin: ?usize = null };
        const ranges = try self.tmp.alloc(Range, nodes.len);
        @memset(ranges, .{});
        var i = order.len;
        while (i != 0) {
            i -= 1;
            const id = order[i];
            if (nodes[id].parent) |p| ranges[p].size += ranges[id].size;
        }
        const active = try self.tmp.alloc(bool, doc.skins.len);
        @memset(active, false);
        for (order) |id| {
            if (nodes[id].visible) {
                if (nodes[id].skin) |skin| active[skin] = true;
            }
            if (nodes[id].parent == null) ranges[id].root = id;
            var cursor = ranges[id].start + 1;
            for (doc.nodes[id].children) |child| {
                ranges[child].root = ranges[id].root;
                ranges[child].start = cursor;
                cursor += ranges[child].size;
            }
        }

        const result = try self.out.alloc(model.Skin, doc.skins.len);
        for (doc.skins, result, 0..) |raw, *skin, index| {
            const n = raw.joints.len;
            try take(&self.left.max_joints, n);
            if (n == 0 or n > 65536 or raw.joints[0] >= nodes.len) return error.InvalidSkin;
            const root = raw.skeleton orelse ranges[raw.joints[0]].root;
            if (root >= nodes.len) return error.InvalidSkin;
            const span = ranges[root];
            const binds = if (raw.inverseBindMatrices) |id| try self.file.stream(id) else null;
            if (binds) |stream| {
                try stream.requireFloat(16);
                if (stream.count != n or stream.interleaved) return error.InvalidSkin;
            }
            const joints = try self.out.alloc(model.Skin.Joint, n);
            for (raw.joints, joints, 0..) |id, *joint, k| {
                if (id >= nodes.len or (active[index] and !nodes[id].visible)) return error.InvalidSkin;
                const r = &ranges[id];
                if (r.last_skin == index or r.root != span.root or
                    r.start < span.start or r.start >= span.start + span.size) return error.InvalidSkin;
                r.last_skin = index;
                joint.* = .{ .node = id };
                if (binds) |stream| {
                    var values: [16]f32 = undefined;
                    for (&values, 0..) |*component, j| component.* = try stream.number(k, j);
                    joint.inverse_bind = try gltf.matrix(values);
                }
            }
            skin.* = .{ .skeleton = raw.skeleton, .joints = joints };
        }
        return result;
    }

    fn validateTextures(self: *Reader) !void {
        const doc = &self.file.doc;
        // Only portable sibling basenames may cross the asset boundary.
        // Never resolve URLs, percent escapes, data URIs or nested paths.
        for (doc.images) |image| {
            const name = image.uri orelse return error.UnsupportedImage;
            if (image.bufferView != null or name.len < 5 or name.len > 255 or name[0] == '.' or
                !std.ascii.endsWithIgnoreCase(name, ".png")) return error.InvalidImageName;
            for (name) |ch| {
                if (!std.ascii.isAlphanumeric(ch) and ch != '-' and ch != '_' and ch != '.') return error.InvalidImageName;
            }
        }
        for (doc.samplers) |s| {
            if (s.wrapS != s.wrapT or (s.wrapS != 10497 and s.wrapS != 33071)) return error.InvalidTextureSampler;
        }
        for (doc.textures) |entry| {
            if (entry.source >= doc.images.len) return error.InvalidTexture;
            if (entry.sampler) |id| if (id >= doc.samplers.len) return error.InvalidTextureSampler;
        }
    }

    fn texture(self: *Reader, map: ?gltf.Texture, repeat: *?bool) !?[]const u8 {
        const src = map orelse return null;
        const doc = &self.file.doc;
        if (src.texCoord != 0 or src.index >= doc.textures.len) return error.InvalidTexture;
        const tex = doc.textures[src.index];
        const wraps = if (tex.sampler) |i| doc.samplers[i].wrapS == 10497 else true;
        if (repeat.* != null and repeat.* != wraps) return error.InvalidTextureSampler;
        repeat.* = wraps;
        return try self.out.dupe(u8, doc.images[tex.source].uri.?);
    }

    fn coords(self: *Reader, src: ?u32, count: usize) !?gltf.Stream {
        const stream = try self.file.stream(src orelse return null);
        try stream.requireUnit();
        if (stream.dims != 2 or stream.count != count) return error.AttributeMismatch;
        return stream;
    }

    fn geometryData(self: *Reader, nodes: []const model.Node, rigs: []const model.Skin) ![]const model.Mesh {
        const src = self.file.doc.meshes;
        const counts = try self.tmp.alloc(usize, src.len);
        @memset(counts, 0);
        const bindings = try self.tmp.alloc(?u32, src.len);
        @memset(bindings, null);
        const bound = try self.tmp.alloc(bool, src.len);
        @memset(bound, false);
        var visible: usize = 0;
        for (nodes) |n| {
            const id = n.mesh orelse continue;
            // All instances of a single primitive share its vertex stream.
            if (bound[id] and bindings[id] != n.skin) return error.UnsupportedSkinInstances;
            bound[id] = true;
            bindings[id] = n.skin;
            if (!n.visible) continue;
            counts[id] += 1;
            visible += 1;
        }
        if (visible == 0) return error.EmptyScene;
        const lists = try self.tmp.alloc([]u32, src.len);
        for (lists, counts) |*list, n| list.* = try self.out.alloc(u32, n);
        @memset(counts, 0);
        for (nodes, 0..) |n, i| {
            if (!n.visible) continue;
            const id = n.mesh orelse continue;
            lists[id][counts[id]] = @intCast(i);
            counts[id] += 1;
        }
        const meshes = try self.out.alloc(model.Mesh, src.len);
        for (meshes, src, lists, bindings) |*mesh, raw, list, skin| {
            try take(&self.left.max_parts, raw.primitives.len);
            if (raw.primitives.len == 0) return error.InvalidMesh;
            const parts = try self.out.alloc(model.Part, raw.primitives.len);
            var bounds: geometry.Bounds = undefined;
            for (raw.primitives, parts, 0..) |p, *part, i| {
                part.* = try self.primitive(p, if (skin) |id| rigs[id].joints.len else 0);
                const box = scene.Mesh.boundsOf(part.vertices) orelse return error.InvalidMesh;
                if (i == 0) bounds = box else {
                    bounds.include(box.min);
                    bounds.include(box.max);
                }
            }
            mesh.* = .{ .name = try self.out.dupe(u8, raw.name), .bounds = bounds, .nodes = list, .parts = parts, .skin = skin };
        }
        return meshes;
    }

    fn primitive(self: *Reader, raw: gltf.Primitive, joint_count: usize) !model.Part {
        if (raw.mode != 4) return error.UnsupportedTopology;
        if (raw.targets != null) return error.UnsupportedMorph;
        const attr = raw.attributes;
        const positions = try self.file.stream(attr.POSITION);
        try positions.requireFloat(3);
        const primary = try self.coords(attr.TEXCOORD_0, positions.count);
        const secondary = try self.coords(attr.TEXCOORD_1, positions.count);
        if (attr.JOINTS_1 != null or attr.WEIGHTS_1 != null) return error.UnsupportedInfluences;
        if ((attr.JOINTS_0 != null) != (joint_count != 0) or
            (attr.WEIGHTS_0 != null) != (joint_count != 0)) return error.InvalidSkin;
        const joints = if (attr.JOINTS_0) |id| try self.file.stream(id) else null;
        const weights = if (attr.WEIGHTS_0) |id| try self.file.stream(id) else null;
        if (joints) |s| {
            if (s.normalized or s.dims != 4 or (s.kind != gltf.byte and s.kind != gltf.short) or
                s.count != positions.count or weights.?.dims != 4 or weights.?.count != positions.count) return error.InvalidSkin;
            try weights.?.requireUnit();
        }
        const normals = if (attr.NORMAL) |n| try self.file.stream(n) else null;
        if (normals) |stream| {
            try stream.requireFloat(3);
            if (stream.count != positions.count) return error.AttributeMismatch;
        }
        const colors = if (attr.COLOR_0) |c| try self.file.stream(c) else null;
        if (colors) |stream| {
            try stream.requireUnit();
            if (stream.dims != 3 and stream.dims != 4) return error.InvalidFormat;
            if (stream.count != positions.count) return error.AttributeMismatch;
        }
        const refs = if (raw.indices) |id| try self.file.stream(id) else null;
        if (refs) |s| {
            if (s.normalized or s.dims != 1 or s.interleaved or
                (s.kind != gltf.uint and s.kind != gltf.short and s.kind != gltf.byte)) return error.InvalidIndexFormat;
            try take(&self.left.max_indices, s.count);
        }
        const count = if (refs) |r| r.count else positions.count;
        if (count % 3 != 0) return error.InvalidTopology;
        // Without normals, each triangle needs an independent face normal.
        const flat = normals == null;
        const vertex_count = if (flat) count else positions.count;
        try take(&self.left.max_vertices, vertex_count);

        var mat = gltf.Material{};
        if (raw.material) |id| {
            if (id >= self.file.doc.materials.len) return error.InvalidMaterial;
            mat = self.file.doc.materials[id];
        }
        if (!eq(mat.alphaMode, "OPAQUE")) return error.UnsupportedAlpha;
        const factor = mat.pbrMetallicRoughness.baseColorFactor;
        for (factor) |c| if (!(c >= 0 and c <= 1)) return error.InvalidColor;
        var repeat: ?bool = null;
        const albedo = try self.texture(mat.pbrMetallicRoughness.baseColorTexture, &repeat);
        const normal_map = try self.texture(mat.normalTexture, &repeat);
        const orm = try self.texture(mat.pbrMetallicRoughness.metallicRoughnessTexture, &repeat);
        if (primary == null and repeat != null) return error.MissingTexcoords;
        const uv = try self.out.alloc([2]f32, if (primary != null) vertex_count else 0);
        const uv2 = try self.out.alloc([2]f32, if (secondary != null) vertex_count else 0);
        const influences = try self.out.alloc(model.Influence, if (joints != null) vertex_count else 0);

        var indices: []u32 = &.{};
        if (!flat and refs != null) {
            indices = try self.out.alloc(u32, count);
            for (indices, 0..) |*index, i| {
                index.* = refs.?.index(i);
                if (index.* >= positions.count) return error.InvalidIndex;
            }
        }
        const vertices = try self.out.alloc(scene.Vertex, vertex_count);
        const tint = scene.Color{ .r = srgb(factor[0]), .g = srgb(factor[1]), .b = srgb(factor[2]) };
        for (vertices, 0..) |*vertex, j| {
            const i = if (flat and refs != null) refs.?.index(j) else j;
            if (i >= positions.count) return error.InvalidIndex;
            vertex.position = try positions.vec3(i);
            if (primary) |stream| uv[j] = try stream.uv(i);
            if (secondary) |stream| uv2[j] = try stream.uv(i);
            if (joints) |ids| {
                const influence = &influences[j];
                var sum: f32 = 0;
                for (0..4) |k| {
                    const joint = ids.unsigned(i, k);
                    const weight = try weights.?.number(i, k);
                    if (joint >= joint_count or weight < 0 or weight > 1) return error.InvalidInfluence;
                    influence.joints[k] = @intCast(joint);
                    influence.weights[k] = weight;
                    sum += weight;
                }
                if (@abs(sum - 1) > 0.001) return error.InvalidInfluence;
                for (&influence.weights) |*w| w.* /= sum;
            }
            if (normals) |stream| {
                vertex.normal = (try stream.vec3(i)).unit();
                if (!(vertex.normal.dot(vertex.normal) > 0)) return error.InvalidNormal;
            }
            if (colors) |stream| {
                var rgb = factor;
                for (0..stream.dims) |k| {
                    const x = try stream.number(i, k);
                    if (!(x >= 0 and x <= 1)) return error.InvalidColor;
                    rgb[k] *= x;
                }
                vertex.color = .{ .r = srgb(rgb[0]), .g = srgb(rgb[1]), .b = srgb(rgb[2]) };
            } else vertex.color = tint;
        }
        if (flat) {
            var i: usize = 0;
            while (i < vertices.len) : (i += 3) {
                const tri = vertices[i..][0..3];
                const ab = tri[1].position.minus(tri[0].position);
                const ac = tri[2].position.minus(tri[0].position);
                const normal = ab.cross(ac).unit();
                if (!normal.finite()) return error.InvalidNormal;
                for (tri) |*v| v.normal = if (normal.dot(normal) == 0) .init(0, 1, 0) else normal;
            }
        }
        return .{
            .vertices = vertices,
            .indices = indices,
            .double_sided = mat.doubleSided,
            .uv = uv,
            .uv2 = uv2,
            .influences = influences,
            .material = .{
                .albedo = albedo,
                .normal = normal_map,
                .orm = orm,
                .factor = factor,
                .repeat = repeat orelse true,
            },
        };
    }

    fn animations(self: *Reader, nodes: []const model.Node) ![]const model.Clip {
        const raw = self.file.doc.animations;
        const clips = try self.out.alloc(model.Clip, raw.len);
        if (raw.len == 0) return clips;
        const seen = try self.tmp.alloc([3]usize, nodes.len);
        @memset(seen, @splat(0));
        for (clips, raw, 1..) |*clip, source, number| {
            if (source.channels.len == 0) return error.EmptyClip;
            if (source.channels.len > self.left.max_keys) return error.ModelTooLarge;
            const channels = try self.out.alloc(model.Channel, source.channels.len);
            var duration: f32 = 0;
            for (channels, source.channels) |*ch, entry| {
                if (entry.sampler >= source.samplers.len) return error.InvalidSampler;
                const s = source.samplers[entry.sampler];
                const mode: model.Channel.Interpolation = if (eq(s.interpolation, "LINEAR")) .linear else if (eq(s.interpolation, "STEP")) .step else if (eq(s.interpolation, "CUBICSPLINE")) .cubic else return error.UnsupportedInterpolation;
                const id = entry.target.node orelse return error.InvalidTarget;
                if (id >= nodes.len or nodes[id].fixed != null) return error.InvalidTarget;
                const path = std.meta.stringToEnum(model.Channel.Path, entry.target.path) orelse return error.UnsupportedChannel;
                if (seen[id][@backingInt(path)] == number) return error.DuplicateChannel;
                seen[id][@backingInt(path)] = number;
                const in = try self.file.stream(s.input);
                const out = try self.file.stream(s.output);
                try in.requireFloat(1);
                try out.requireFloat(if (path == .rotation) 4 else 3);
                const stride: usize = if (mode == .cubic) 3 else 1;
                if (in.interleaved or out.interleaved or out.count % stride != 0 or out.count / stride != in.count) return error.InvalidSampler;
                try take(&self.left.max_keys, in.count);
                const times = try self.out.alloc(f32, in.count);
                for (times, 0..) |*at, i| {
                    at.* = try in.number(i, 0);
                    if (at.* < 0 or (i != 0 and at.* <= times[i - 1])) return error.InvalidKeyTime;
                }
                duration = @max(duration, times[times.len - 1]);
                const values = try self.out.alloc([4]f32, out.count);
                for (values, 0..) |*v, i| {
                    v.* = @splat(0);
                    for (0..out.dims) |k| v[k] = try out.number(i, k);
                    if (path == .rotation and (stride == 1 or i % 3 == 1)) {
                        const q = geometry.Quat.init(v.*).unit() orelse return error.InvalidRotation;
                        v.* = .{ q.x, q.y, q.z, q.w };
                    }
                }
                ch.* = .{ .node = id, .path = path, .mode = mode, .times = times, .values = values };
            }
            clip.* = .{ .name = try self.out.dupe(u8, source.name), .channels = channels, .duration = duration };
        }
        return clips;
    }
};

// glTF base-color factors and vertex colors are linear. The stylized
// Geonomos material pipeline stores display-encoded RGB in each vertex.
fn srgb(x: f32) u8 {
    const c = if (x <= 0.0031308) x * 12.92 else 1.055 * std.math.pow(f32, x, 1.0 / 2.4) - 0.055;
    return @intFromFloat(@round(std.math.clamp(c, 0, 1) * 255));
}

const t = std.testing;
fn binOffset(json: []const u8) usize {
    return ((json.len + 3) & ~@as(usize, 3)) + 28;
}

fn testFile(data: []u8, json: []const u8) void {
    const start = binOffset(json);
    @memset(data[0..start], ' ');
    @memcpy(data[0..4], "glTF");
    std.mem.writeInt(u32, data[4..8], 2, .little);
    std.mem.writeInt(u32, data[8..12], @intCast(data.len), .little);
    std.mem.writeInt(u32, data[12..16], @intCast(start - 28), .little);
    @memcpy(data[16..20], "JSON");
    @memcpy(data[20..][0..json.len], json);
    std.mem.writeInt(u32, data[start - 8 ..][0..4], @intCast(data.len - start), .little);
    @memcpy(data[start - 4 ..][0..4], "BIN\x00");
    @memset(data[start..], 0);
}

const fixture = struct {
    const json =
        \\{"asset":{"version":"2.0"},"scene":0,"scenes":[{"nodes":[1]},{"nodes":[2]}],
        \\ "nodes":[{"mesh":0,"name":"Tip","translation":[0,2,0]},
        \\ {"children":[0],"translation":[1,0,0]},{"mesh":0}],
        \\ "meshes":[{"primitives":[{"attributes":{"POSITION":0,"COLOR_0":1},"indices":2,"material":0}]}],
        \\ "materials":[{"pbrMetallicRoughness":{"baseColorFactor":[0.5,1,1,1]}}],
        \\ "buffers":[{"byteLength":52}],
        \\ "bufferViews":[{"buffer":0,"byteOffset":0,"byteLength":48,"byteStride":16},
        \\ {"buffer":0,"byteOffset":48,"byteLength":3}],
        \\ "accessors":[{"bufferView":0,"count":3,"componentType":5126,"type":"VEC3"},
        \\ {"bufferView":0,"byteOffset":12,"count":3,"componentType":5121,"normalized":true,"type":"VEC4"},
        \\ {"bufferView":1,"count":3,"componentType":5121,"type":"SCALAR"}]}
    ;
    const start = binOffset(json);
    const Buffer = [start + 52]u8;
    fn bytes() Buffer {
        var data: Buffer = undefined;
        testFile(&data, json);
        std.mem.writeInt(u32, data[start + 16 ..][0..4], @bitCast(@as(f32, 1)), .little);
        std.mem.writeInt(u32, data[start + 36 ..][0..4], @bitCast(@as(f32, 1)), .little);
        @memcpy(data[start + 12 ..][0..4], &[_]u8{ 255, 128, 0, 255 });
        @memcpy(data[start + 48 ..][0..3], &[_]u8{ 0, 1, 2 });
        return data;
    }

    fn replace(data: []u8, comptime before: []const u8, comptime after: []const u8) void {
        if (before.len != after.len) @compileError("fixture replacement must preserve length");
        const i = std.mem.indexOf(u8, data, before).?;
        @memcpy(data[i..][0..after.len], after);
    }
};

test "binary GLB reads interleaved data, owns names and selects a scene" {
    var data = fixture.bytes();
    var asset = try decode(t.allocator, &data, .{});
    defer asset.deinit();
    var second = try decode(t.allocator, &data, .{ .scene_index = 1 });
    defer second.deinit();
    @memset(&data, 0);
    try t.expectEqual(0, asset.findNode("Tip").?);
    try t.expectEqualSlices(u32, &.{2}, second.meshes[0].nodes);
    try t.expectEqualSlices(u32, &.{0}, asset.meshes[0].nodes);
    const part = asset.meshes[0].parts[0];
    try t.expectEqual(1, part.triangles());
    try t.expectEqualDeep(scene.Color.rgb(0xbcbc00), part.vertices[0].color);
    try t.expectEqualDeep(V.init(0, 0, 1), part.vertices[0].normal);
    var pose = try model.Pose.init(t.allocator, &asset);
    defer pose.deinit();
    try t.expectEqualDeep(V.init(1, 2, 0), pose.world[0].pos);
    try t.expectEqualDeep(V.init(2, 3, 0), pose.bounds.max);
    const hit = pose.pick(.{ .origin = .init(1.1, 2.1, 4), .direction = .init(0, 0, -1) }).?;
    try t.expectEqual(4, hit.distance);
    try t.expectEqual(0, hit.node);
    try t.expect(pose.pick(.{ .origin = .init(1.9, 2.9, 4), .direction = .init(0, 0, -1) }) == null);
}

// A two-joint fabric hinge. The child comes before its parent in both
// file and palette order. The triangle has no normals, forcing expansion
// through non-sequential indices for every attribute, including weights.
const hinge = struct {
    const json =
        \\{"asset":{"version":"2.0"},"scenes":[{"nodes":[0,2]}],
        \\ "nodes":[{"mesh":0,"skin":0,"translation":[99,0,0]},
        \\ {"name":"Tip","translation":[1,0,0]}, {"children":[1],"translation":[2,0,0]}],
        \\ "skins":[{"joints":[1,2],"skeleton":2,"inverseBindMatrices":5}],
        \\ "meshes":[{"primitives":[{"attributes":{"POSITION":0,"TEXCOORD_0":1,
        \\ "TEXCOORD_1":1,"JOINTS_0":2,"WEIGHTS_0":3},"indices":4,"material":0}]}],
        \\ "images":[{"uri":"leaves.png"},{"uri":"bump.png"},{"uri":"mask.png"}],
        \\ "textures":[{"source":0,"sampler":0},{"source":1,"sampler":0},{"source":2,"sampler":0}],
        \\ "samplers":[{"wrapS":33071,"wrapT":33071}],
        \\ "materials":[{"pbrMetallicRoughness":{"baseColorTexture":{"index":0},
        \\ "metallicRoughnessTexture":{"index":2}},"normalTexture":{"index":1}}],
        \\ "buffers":[{"byteLength":236}],
        \\ "bufferViews":[{"buffer":0,"byteLength":72,"byteStride":24},
        \\ {"buffer":0,"byteOffset":72,"byteLength":3},
        \\ {"buffer":0,"byteOffset":76,"byteLength":128},
        \\ {"buffer":0,"byteOffset":204,"byteLength":8},
        \\ {"buffer":0,"byteOffset":212,"byteLength":24}],
        \\ "accessors":[{"bufferView":0,"count":3,"componentType":5126,"type":"VEC3"},
        \\ {"bufferView":0,"byteOffset":12,"count":3,"componentType":5123,"normalized":true,"type":"VEC2"},
        \\ {"bufferView":0,"byteOffset":16,"count":3,"componentType":5121,"type":"VEC4"},
        \\ {"bufferView":0,"byteOffset":20,"count":3,"componentType":5121,"normalized":true,"type":"VEC4"},
        \\ {"bufferView":1,"count":3,"componentType":5121,"type":"SCALAR"},
        \\ {"bufferView":2,"count":2,"componentType":5126,"type":"MAT4"},
        \\ {"bufferView":3,"count":2,"componentType":5126,"type":"SCALAR"},
        \\ {"bufferView":4,"count":2,"componentType":5126,"type":"VEC3"}],
        \\ "animations":[{"name":"Slide","samplers":[{"input":6,"output":7}],
        \\ "channels":[{"sampler":0,"target":{"node":1,"path":"translation"}}]}]}
    ;
    const start = binOffset(json);
    const Buffer = [start + 236]u8;

    fn put(dest: []u8, x: f32) void {
        std.mem.writeInt(u32, dest[0..4], @bitCast(x), .little);
    }

    fn bytes() Buffer {
        var data: Buffer = undefined;
        testFile(&data, json);
        const bin = data[start..];
        put(bin[24..], 1);
        put(bin[52..], 1);
        @memset(bin[36..38], 255);
        @memset(bin[62..64], 255);
        for (0..3) |i| {
            const row = bin[24 * i ..];
            row[17] = 1;
            row[20] = if (i == 1) 255 else 128;
            row[21] = 255 - row[20];
        }
        @memcpy(bin[72..75], &[_]u8{ 2, 0, 1 });
        for ([_]f32{ -3, -2 }, 0..) |x, i| {
            const m = bin[76 + 64 * i ..];
            for (0..4) |k| put(m[20 * k ..], 1);
            put(m[48..], x);
        }
        put(bin[208..], 1);
        put(bin[212..], 1);
        put(bin[224..], 5);
        return data;
    }
};

test "skinning owns texture names, respects bind space and updates bounds and hits" {
    var data = hinge.bytes();
    var asset = try decode(t.allocator, &data, .{});
    defer asset.deinit();
    @memset(&data, 0);
    var pose = try model.Pose.init(t.allocator, &asset);
    defer pose.deinit();
    const part = pose.parts[0];
    try t.expectEqualStrings("leaves.png", part.material.albedo.?);
    try t.expectEqualStrings("bump.png", part.material.normal.?);
    try t.expectEqualStrings("mask.png", part.material.orm.?);
    try t.expect(!part.material.repeat);
    try t.expectEqualDeep([2]f32{ 0, 1 }, part.uv[0]);
    try t.expectEqualDeep([2]f32{ 1, 0 }, part.uv2[2]);
    try t.expectEqualDeep(part.vertices, @as([]const scene.Vertex, pose.deformed));
    try t.expectEqual(3, pose.world[1].pos.x);
    try t.expectEqual(1, pose.bounds.max.x);
    try t.expect(pose.draws[0].style.changing_mesh);
    const ptr = pose.draws[0].vertices;
    pose.draws[0].albedo = .{ .pixels = &.{ 128, 128, 128, 255 }, .width = 1, .height = 1, .uv = part.uv };
    const clip = asset.findClip("Slide").?;
    const root = geometry.Transform.at(.init(10, 4, 3)).uniform(2);
    const end = model.Playback{ .clip = clip, .seconds = 1, .loop = false };
    try pose.sample(root, end);
    try t.expect(pose.draws[0].vertices == ptr);
    try t.expect(pose.draws[0].albedo.?.valid(pose.draws[0].vertex_count));
    try t.expectEqual(4, pose.palettes[0][0].pos.x);
    try t.expectEqual(24, pose.world[1].pos.x);
    try t.expectEqual(20, pose.bounds.max.x);
    try t.expectApproxEqAbs(4.0 * 128.0 / 255.0, pose.deformed[0].position.x, 0.00001);
    try t.expectEqual(5, pose.deformed[2].position.x);
    try t.expectEqual(1, part.vertices[2].position.x);
    const hit = pose.pick(.{ .origin = .init(17, 4.4, 12), .direction = .init(0, 0, -1) }).?;
    try t.expectEqual(0, hit.node);
    try t.expectEqual(9, hit.distance);
    try t.expect(pose.pick(.{ .origin = .init(10.2, 4.4, 12), .direction = .init(0, 0, -1) }) == null);
    try pose.blend(.identity, .{}, end, 0.5);
    try t.expectEqual(3, pose.deformed[2].position.x);
    try pose.sample(.identity, .{ .clip = clip, .seconds = -0.25 });
    try t.expectEqual(4, pose.deformed[2].position.x);
    try t.expectError(error.InvalidClip, pose.sample(.identity, .{ .clip = 8 }));
    try t.expectError(error.InvalidTime, pose.sample(.identity, .{ .clip = clip, .seconds = std.math.nan(f32) }));
    try t.expectError(error.InvalidWeight, pose.blend(.identity, .{}, end, 1.1));
}

test "reject invalid influence, skin, clip, external path and sampler metadata" {
    const good = hinge.bytes();
    try t.expectError(error.ModelTooLarge, decode(t.allocator, &good, .{ .max_joints = 1 }));
    try t.expectError(error.ModelTooLarge, decode(t.allocator, &good, .{ .max_keys = 1 }));
    try t.expectError(error.ModelTooLarge, decode(t.allocator, &good, .{ .max_vertices = 2 }));
    var bad = good;
    bad[hinge.start + 16] = 2;
    try t.expectError(error.InvalidInfluence, decode(t.allocator, &bad, .{}));
    bad = good;
    bad[hinge.start + 20] = 0;
    try t.expectError(error.InvalidInfluence, decode(t.allocator, &bad, .{}));
    bad = good;
    hinge.put(bad[hinge.start + 76 + 60 ..], 0);
    try t.expectError(error.InvalidMatrix, decode(t.allocator, &bad, .{}));
    bad = good;
    hinge.put(bad[hinge.start + 208 ..], 0);
    try t.expectError(error.InvalidKeyTime, decode(t.allocator, &bad, .{}));
    inline for (.{
        .{ "[1,2]", "[1,1]", error.InvalidSkin },
        .{ "[1,2]", "[1,3]", error.InvalidSkin },
        .{ "\"skeleton\":2", "\"skeleton\":1", error.InvalidSkin },
        .{ "\"skin\":0", "\"skin\":1", error.InvalidSkin },
        .{ "\"WEIGHTS_0\"", "\"WEIGHTS_1\"", error.UnsupportedInfluences },
        .{ "\"wrapT\":33071", "\"wrapT\":10497", error.InvalidTextureSampler },
        .{ "\"source\":0", "\"source\":3", error.InvalidTexture },
        .{ "leaves.png", "../bad.png", error.InvalidImageName },
        .{ "leaves.png", "bad%2F.png", error.InvalidImageName },
        .{ "leaves.png", "leaves.jpg", error.InvalidImageName },
        .{ "TEXCOORD_0", "TEXCOORD_2", error.MissingTexcoords },
        .{ "\"byteStride\":24", "\"byteStride\":21", error.InvalidStride },
        .{ "\"byteLength\":72", "\"byteLength\":71", error.InvalidAccessor },
    }) |change| {
        bad = good;
        fixture.replace(&bad, change[0], change[1]);
        try t.expectError(change[2], decode(t.allocator, &bad, .{}));
    }
}

test "skinned decode and pose construction release all allocations on failure" {
    const Case = struct {
        fn run(allocator: Allocator) !void {
            var asset = try decode(allocator, &hinge.bytes(), .{});
            defer asset.deinit();
            var pose = try model.Pose.init(allocator, &asset);
            defer pose.deinit();
            try pose.sample(.identity, .{ .clip = 0, .seconds = 0.3 });
        }
    };
    try t.checkAllAllocationFailures(t.allocator, Case.run, .{});
}

test "unaligned input, omitted bind matrices and independent poses of a shared skin" {
    var storage: [@sizeOf(hinge.Buffer) + 1]u8 align(4) = undefined;
    storage[1..].* = hinge.bytes();
    const bytes = storage[1..];
    fixture.replace(bytes, "inverseBindMatrices", "_nverseBindMatrices");
    var asset = try decode(t.allocator, bytes, .{});
    defer asset.deinit();
    var first = try model.Pose.init(t.allocator, &asset);
    defer first.deinit();
    var second = try model.Pose.init(t.allocator, &asset);
    defer second.deinit();
    try t.expectEqualDeep(geometry.Transform.identity, asset.skins[0].joints[0].inverse_bind);
    try t.expectEqual(4, first.deformed[2].position.x);
    try second.sample(.identity, .{ .clip = 0, .seconds = 0.5 });
    try t.expectEqual(6, second.deformed[2].position.x);
    try t.expectEqual(4, first.deformed[2].position.x);
    try t.expect(first.parts[0] == second.parts[0]);
    try t.expect(first.draws[0].vertices != second.draws[0].vertices);
}

test "container bounds, scene roots, cycles and hidden joints" {
    const good = fixture.bytes();
    try t.expectError(error.InvalidHeader, decode(t.allocator, good[0..11], .{}));
    try t.expectError(error.InvalidLength, decode(t.allocator, good[0 .. good.len - 1], .{}));
    try t.expectError(error.ModelTooLarge, decode(t.allocator, &good, .{ .max_bytes = good.len - 1 }));
    try t.expectError(error.ModelTooLarge, decode(t.allocator, &good, .{ .max_json = 3 }));
    try t.expectError(error.ModelTooLarge, decode(t.allocator, &good, .{ .max_indices = 2 }));
    try t.expectError(error.OutOfMemory, decode(t.allocator, &good, .{ .max_scratch = 1 }));
    var bad = good;
    fixture.replace(&bad, "\"byteLength\":52", "\"byteLength\":51");
    bad[bad.len - 1] = 255;
    try t.expectError(error.InvalidPadding, decode(t.allocator, &bad, .{}));
    bad = good;
    fixture.replace(&bad, "\"children\":[0]", "\"children\":[1]");
    try t.expectError(error.InvalidHierarchy, decode(t.allocator, &bad, .{ .scene_index = 1 }));
    bad = good;
    fixture.replace(&bad, "\"children\":[0]", "\"children\":[2]");
    try t.expectError(error.InvalidScene, decode(t.allocator, &bad, .{ .scene_index = 1 }));
    var invalid = hinge.bytes();
    fixture.replace(&invalid, "\"nodes\":[0,2]", "\"nodes\":[0  ]");
    try t.expectError(error.InvalidSkin, decode(t.allocator, &invalid, .{}));
}
