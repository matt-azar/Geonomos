//! Typed glTF 2.0 metadata and little-endian buffer access. All slices in
//! this file borrow the input or temporary parser storage.
const std = @import("std");
const geo = @import("geometry.zig");
const V = geo.Vec3;
const Allocator = std.mem.Allocator;
const String = []const u8;

pub const Document = struct {
    asset: struct { version: String, minVersion: ?String = null },
    extensionsRequired: []const String = &.{},
    buffers: []const struct { byteLength: u32, uri: ?String = null },
    bufferViews: []const View,
    accessors: []const Accessor,
    scene: ?u32 = null,
    scenes: []const struct { nodes: []const u32 = &.{} } = &.{},
    nodes: []const Node,
    meshes: []const struct { name: String = "", primitives: []const Primitive },
    materials: []const Material = &.{},
    images: []const struct { uri: ?String = null, bufferView: ?u32 = null } = &.{},
    textures: []const struct { source: u32, sampler: ?u32 = null } = &.{},
    samplers: []const struct { wrapS: u32 = 10497, wrapT: u32 = 10497 } = &.{},
    skins: []const struct {
        joints: []const u32,
        skeleton: ?u32 = null,
        inverseBindMatrices: ?u32 = null,
    } = &.{},
    animations: []const Animation = &.{},
};

pub const Node = struct {
    name: String = "",
    children: []const u32 = &.{},
    mesh: ?u32 = null,
    translation: ?[3]f32 = null,
    rotation: ?[4]f32 = null,
    scale: ?[3]f32 = null,
    matrix: ?[16]f32 = null,
    skin: ?u32 = null,
};

pub const Primitive = struct {
    mode: u32 = 4,
    indices: ?u32 = null,
    material: ?u32 = null,
    attributes: struct {
        POSITION: u32,
        NORMAL: ?u32 = null,
        COLOR_0: ?u32 = null,
        TEXCOORD_0: ?u32 = null,
        TEXCOORD_1: ?u32 = null,
        JOINTS_0: ?u32 = null,
        WEIGHTS_0: ?u32 = null,
        JOINTS_1: ?u32 = null,
        WEIGHTS_1: ?u32 = null,
    },
    targets: ?[]const struct {} = null,
};

pub const Texture = struct { index: u32, texCoord: u32 = 0 };

pub const Material = struct {
    pbrMetallicRoughness: struct {
        baseColorFactor: [4]f32 = @splat(1),
        baseColorTexture: ?Texture = null,
        metallicRoughnessTexture: ?Texture = null,
    } = .{},
    normalTexture: ?Texture = null,
    alphaMode: String = "OPAQUE",
    doubleSided: bool = false,
};

pub const Animation = struct {
    name: String = "",
    channels: []const struct { sampler: u32, target: struct { path: String, node: ?u32 = null } },
    samplers: []const struct { input: u32, output: u32, interpolation: String = "LINEAR" },
};

const View = struct {
    buffer: u32,
    byteOffset: u32 = 0,
    byteLength: u32,
    byteStride: ?u32 = null,
};

const Accessor = struct {
    bufferView: ?u32 = null,
    byteOffset: u32 = 0,
    componentType: u32,
    count: u32,
    type: String,
    normalized: bool = false,
    sparse: ?struct {} = null,
};

pub const byte = 5121;
pub const short = 5123;
pub const uint = 5125;
pub const float = 5126;

fn read(comptime T: type, bytes: []const u8) T {
    return std.mem.readInt(T, bytes[0..@sizeOf(T)], .little);
}

pub fn eq(a: String, b: String) bool {
    return std.mem.eql(u8, a, b);
}

fn chunk(bytes: *[]const u8, tag: *const [4]u8) ![]const u8 {
    const data = bytes.*;
    if (data.len < 8 or !eq(data[4..8], tag)) return error.InvalidChunk;
    const size = read(u32, data);
    if (size % 4 != 0 or size > data.len - 8) return error.InvalidChunk;
    bytes.* = data[8..][size..];
    return data[8..][0..size];
}

pub const File = struct {
    doc: Document,
    bin: []const u8,

    pub fn parse(tmp: Allocator, bytes: []const u8, max_json: usize) !File {
        if (bytes.len < 12 or !eq(bytes[0..4], "glTF")) return error.InvalidHeader;
        if (read(u32, bytes[4..]) != 2) return error.UnsupportedVersion;
        if (read(u32, bytes[8..]) != bytes.len) return error.InvalidLength;
        var rest = bytes[12..];
        const json = try chunk(&rest, "JSON");
        const binary = try chunk(&rest, "BIN\x00");
        // Optional application-specific chunks follow the standard pair.
        while (rest.len > 0) {
            if (rest.len < 8 or eq(rest[4..8], "JSON") or eq(rest[4..8], "BIN\x00")) return error.InvalidChunk;
            _ = try chunk(&rest, rest[4..8]);
        }
        if (json.len > max_json) return error.ModelTooLarge;
        const doc = std.json.parseFromSliceLeaky(Document, tmp, json, .{
            .ignore_unknown_fields = true,
        }) catch |err| switch (err) {
            error.OutOfMemory => return error.OutOfMemory,
            else => return error.InvalidJson,
        };
        if (!eq(doc.asset.version, "2.0")) return error.UnsupportedVersion;
        if (doc.asset.minVersion) |v| if (!eq(v, "2.0")) return error.UnsupportedVersion;
        if (doc.extensionsRequired.len != 0) return error.RequiredExtension;
        if (doc.buffers.len != 1 or doc.buffers[0].uri != null) return error.ExternalBuffer;
        const n = doc.buffers[0].byteLength;
        if (n == 0 or n > binary.len or binary.len - n > 3) return error.InvalidLength;
        for (binary[n..]) |pad| if (pad != 0) return error.InvalidPadding;
        for (doc.bufferViews) |view| {
            if (view.buffer != 0 or view.byteLength == 0 or view.byteOffset > n or
                view.byteLength > n - view.byteOffset) return error.InvalidView;
            if (view.byteStride) |s| if (s < 4 or s > 252 or s % 4 != 0) return error.InvalidStride;
        }
        return .{ .doc = doc, .bin = binary[0..n] };
    }

    pub fn stream(self: *const File, id: u32) !Stream {
        if (id >= self.doc.accessors.len) return error.InvalidAccessor;
        const src = self.doc.accessors[id];
        if (src.sparse != null) return error.SparseAccessor;
        const view_id = src.bufferView orelse return error.MissingBuffer;
        if (view_id >= self.doc.bufferViews.len) return error.InvalidView;
        const view = self.doc.bufferViews[view_id];
        const dims: u32 = if (eq(src.type, "SCALAR")) 1 else if (eq(src.type, "VEC2")) 2 else if (eq(src.type, "VEC3")) 3 else if (eq(src.type, "VEC4")) 4 else if (eq(src.type, "MAT4")) 16 else return error.UnsupportedType;
        const width: u32 = switch (src.componentType) {
            byte => 1,
            short => 2,
            uint, float => 4,
            else => return error.UnsupportedComponent,
        };
        const size = width * dims;
        const stride = view.byteStride orelse size;
        if (src.count == 0 or src.byteOffset > view.byteLength or
            stride < size or (@as(u64, src.count) - 1) * stride + size > view.byteLength - src.byteOffset)
            return error.InvalidAccessor;
        const offset = view.byteOffset + src.byteOffset;
        if (src.byteOffset % width != 0 or offset % width != 0) return error.InvalidAlignment;
        return .{
            .bytes = self.bin[offset..][0 .. view.byteLength - src.byteOffset],
            .count = src.count,
            .dims = dims,
            .width = width,
            .stride = stride,
            .kind = src.componentType,
            .normalized = src.normalized,
            .interleaved = view.byteStride != null,
        };
    }
};

/// Checked at construction. Every caller verifies the semantic, element
/// count and type once before walking the stream.
pub const Stream = struct {
    bytes: []const u8,
    count: usize,
    dims: usize,
    width: usize,
    stride: usize,
    kind: u32,
    normalized: bool,
    interleaved: bool,

    pub fn requireFloat(self: Stream, dims: usize) !void {
        if (self.kind != float or self.normalized or self.dims != dims) return error.InvalidFormat;
    }

    pub fn requireUnit(self: Stream) !void {
        if (self.kind == float and !self.normalized) return;
        if ((self.kind == short or self.kind == byte) and self.normalized) return;
        return error.InvalidFormat;
    }

    pub fn number(self: Stream, i: usize, j: usize) !f32 {
        const data = self.bytes[i * self.stride + j * self.width ..];
        const x: f32 = switch (self.kind) {
            byte => @as(f32, @floatFromInt(data[0])) / 255,
            short => @as(f32, @floatFromInt(read(u16, data))) / 65535,
            float => @bitCast(read(u32, data)),
            else => return error.InvalidFormat,
        };
        if (!std.math.isFinite(x)) return error.NonFinite;
        return x;
    }

    pub fn unsigned(self: Stream, i: usize, j: usize) u32 {
        const data = self.bytes[i * self.stride + j * self.width ..];
        return switch (self.kind) {
            byte => data[0],
            short => read(u16, data),
            uint => read(u32, data),
            else => unreachable,
        };
    }

    pub fn index(self: Stream, i: usize) u32 {
        return self.unsigned(i, 0);
    }

    pub fn uv(self: Stream, i: usize) ![2]f32 {
        return .{ try self.number(i, 0), try self.number(i, 1) };
    }

    pub fn vec3(self: Stream, i: usize) !V {
        return .init(try self.number(i, 0), try self.number(i, 1), try self.number(i, 2));
    }
};

pub fn vector(v: [3]f32) V {
    return .init(v[0], v[1], v[2]);
}

pub fn matrix(m: [16]f32) !geo.Transform {
    for (m) |n| if (!std.math.isFinite(n)) return error.NonFinite;
    if (m[3] != 0 or m[7] != 0 or m[11] != 0 or m[15] != 1) return error.InvalidMatrix;
    return .{ .x = vector(m[0..3].*), .y = vector(m[4..7].*), .z = vector(m[8..11].*), .pos = vector(m[12..15].*) };
}

/// Limit the allocator beneath the parser's temporary arena, including
/// arrays amplified by a large number of small JSON entries.
pub const Budget = struct {
    backing: Allocator,
    remaining: usize,

    pub fn allocator(self: *Budget) Allocator {
        return .{ .ptr = self, .vtable = &.{
            .alloc = allocate,
            .resize = Allocator.noResize,
            .remap = Allocator.noRemap,
            .free = release,
        } };
    }

    fn allocate(ptr: *anyopaque, len: usize, alignment: std.mem.Alignment, ra: usize) ?[*]u8 {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        if (len > self.remaining) return null;
        const bytes = self.backing.rawAlloc(len, alignment, ra) orelse return null;
        self.remaining -= len;
        return bytes;
    }

    fn release(ptr: *anyopaque, data: []u8, alignment: std.mem.Alignment, ra: usize) void {
        const self: *Budget = @ptrCast(@alignCast(ptr));
        self.remaining += data.len;
        self.backing.rawFree(data, alignment, ra);
    }
};
