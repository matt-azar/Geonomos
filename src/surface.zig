//! Indexed terrain chunks with shared positions, normals and UVs along
//! seams. Geometry uses the exact same diagonal as height queries and rays.
const std = @import("std");
const geom = @import("geometry.zig");
const terrain = @import("terrain.zig");
const Field = terrain.HeightField;
const Rect = terrain.Dirty;
const Vec3 = geom.Vec3;
const Allocator = std.mem.Allocator;
const t = std.testing;

pub const Vertex = extern struct {
    position: Vec3,
    normal: Vec3,
    u: f32,
    v: f32,
};

pub const Winding = enum { counterclockwise, clockwise };

/// Half-open cell rectangles in row-major order. The final row and column
/// may be smaller. No padding, overlapping cells or allocations.
pub const Tiles = struct {
    width: usize,
    depth: usize,
    side: usize,
    x: usize = 0,
    z: usize = 0,

    pub fn init(field: Field, side: usize) !Tiles {
        if (side == 0) return error.InvalidSize;
        return .{ .width = field.width, .depth = field.depth, .side = side };
    }

    pub fn next(self: *Tiles) ?Rect {
        if (self.z == self.depth) return null;
        const cells = Rect{
            .x0 = self.x,
            .z0 = self.z,
            .x1 = @min(self.x +| self.side, self.width),
            .z1 = @min(self.z +| self.side, self.depth),
        };
        self.x = cells.x1;
        if (self.x == self.width) {
            self.x = 0;
            self.z = cells.z1;
        }
        return cells;
    }
};

/// A rectangle of patch-local vertices. Each row can be uploaded directly.
pub const Upload = struct {
    first: usize,
    stride: usize,
    width: usize,
    rows: usize,

    pub fn offset(self: Upload, row: usize) usize {
        std.debug.assert(row < self.rows);
        return self.first + row * self.stride;
    }
};

fn valid(field: Field, r: Rect) bool {
    return r.x0 < r.x1 and r.z0 < r.z1 and r.x1 <= field.width and r.z1 <= field.depth;
}

fn f(x: usize) f32 {
    return @floatFromInt(x);
}

// Sum the unnormalized face normals of all incident triangles, including
// those belonging to another chunk. Visit them in global grid order so
// two independent workers compute exactly the same value on a shared edge.
fn vertex(field: Field, x: usize, z: usize) !Vertex {
    var normal = Vec3.init(0, 0, 0);
    for (z -| 1..@min(z + 1, field.depth)) |row| {
        for (x -| 1..@min(x + 1, field.width)) |col| {
            for (field.triangles(col, row), 0..) |points, i| {
                // NW and SE are shared. NE belongs to face 0, SW to face 1.
                if ((i == 0 and x == col and z != row) or (i == 1 and x != col and z == row)) continue;
                const cross = points[1].minus(points[0]).cross(points[2].minus(points[0]));
                if (!(cross.y > 0)) return error.InvalidSurface;
                normal = normal.plus(cross);
            }
        }
    }
    const length = normal.length();
    const p = field.corner(x, z);
    if (!std.math.isFinite(length) or length <= 0 or !p.finite()) return error.InvalidSurface;
    return .{ .position = p, .normal = normal.scale(1 / length), .u = f(x) / f(field.width), .v = f(z) / f(field.depth) };
}

fn fill(field: Field, r: Rect, vertices: []Vertex) !void {
    var i: usize = 0;
    for (r.z0..r.z1 + 1) |z| for (r.x0..r.x1 + 1) |x| {
        vertices[i] = try vertex(field, x, z);
        i += 1;
    };
    std.debug.assert(i == vertices.len);
}

fn bounds(vertices: []const Vertex) geom.Bounds {
    var lo = vertices[0].position;
    var hi = vertices[vertices.len - 1].position;
    for (vertices) |v| {
        lo.y = @min(lo.y, v.position.y);
        hi.y = @max(hi.y, v.position.y);
    }
    return .{ .min = lo, .max = hi };
}

pub const Patch = struct {
    allocator: Allocator,
    cells: Rect,
    width: usize,
    depth: usize,
    cell: f64,
    vertices: []Vertex,
    indices: []u32,
    box: geom.Bounds,
    staging: std.ArrayList(Vertex) = .empty,

    /// The patch owns its data. The height field is borrowed only during a
    /// build or update. Indices are local to this rectangle of cells.
    pub fn init(a: Allocator, field: Field, cells: Rect, winding: Winding) !Patch {
        if (!valid(field, cells)) return error.InvalidRegion;
        const cols = cells.x1 - cells.x0;
        const rows = cells.z1 - cells.z0;
        const stride = cols + 1;
        const n = try std.math.mul(usize, stride, rows + 1);
        if (n > std.math.maxInt(u32)) return error.TooManyVertices;
        const index_count = try std.math.mul(usize, cols * rows, 6);
        const vertices = try a.alloc(Vertex, n);
        errdefer a.free(vertices);
        const indices = try a.alloc(u32, index_count);
        errdefer a.free(indices);
        try fill(field, cells, vertices);
        for (0..rows) |z| for (0..cols) |x| {
            const nw: u32 = @intCast(z * stride + x);
            const ne = nw + 1;
            const sw = nw + @as(u32, @intCast(stride));
            const se = sw + 1;
            const at = (z * cols + x) * 6;
            indices[at..][0..6].* = switch (winding) {
                .counterclockwise => .{ nw, se, ne, nw, sw, se },
                .clockwise => .{ nw, ne, se, nw, se, sw },
            };
        };
        return .{
            .allocator = a,
            .cells = cells,
            .width = field.width,
            .depth = field.depth,
            .cell = field.cell,
            .vertices = vertices,
            .indices = indices,
            .box = bounds(vertices),
        };
    }

    pub fn deinit(self: *Patch) void {
        self.staging.deinit(self.allocator);
        self.allocator.free(self.vertices);
        self.allocator.free(self.indices);
        self.* = undefined;
    }

    /// Pass the brush's full dirty cell rectangle to each patch. Adjacent
    /// patches can share a changed normal even if no shared height changed.
    /// Failure leaves this patch's geometry and bounds untouched.
    pub fn update(self: *Patch, field: Field, dirty: Rect) !?Upload {
        if (self.width != field.width or self.depth != field.depth or self.cell != field.cell) return error.WrongField;
        if (!valid(field, dirty)) return error.InvalidRegion;
        const cells = self.cells;
        // The two half-open cell rectangles have closed corner ranges.
        const common = Rect{
            .x0 = @max(dirty.x0, cells.x0),
            .z0 = @max(dirty.z0, cells.z0),
            .x1 = @min(dirty.x1, cells.x1),
            .z1 = @min(dirty.z1, cells.z1),
        };
        if (common.x0 > common.x1 or common.z0 > common.z1) return null;
        const stride = cells.x1 - cells.x0 + 1;
        const upload = Upload{
            .first = (common.z0 - cells.z0) * stride + (common.x0 - cells.x0),
            .stride = stride,
            .width = common.x1 - common.x0 + 1,
            .rows = common.z1 - common.z0 + 1,
        };
        try self.staging.resize(self.allocator, upload.rows * upload.width);
        try fill(field, common, self.staging.items);
        for (0..upload.rows) |row| {
            const from = row * upload.width;
            @memcpy(self.vertices[upload.offset(row)..][0..upload.width], self.staging.items[from..][0..upload.width]);
        }
        self.box = bounds(self.vertices);
        return upload;
    }
};

test "an indexed plane matches picking, UVs and both winding conventions" {
    var heights: [6 * 4]f32 = undefined;
    for (&heights, 0..) |*h, i| h.* = f(i % 6) * 4 - f(i / 6) * 6;
    const field = try Field.init(&heights, 5, 3, 2);
    const area = Rect{ .x0 = 0, .z0 = 0, .x1 = 5, .z1 = 3 };
    var patch = try Patch.init(t.allocator, field, area, .counterclockwise);
    defer patch.deinit();
    var reverse = try Patch.init(t.allocator, field, area, .clockwise);
    defer reverse.deinit();
    try t.expectEqual(32, @sizeOf(Vertex));
    try t.expectEqual(24, patch.vertices.len);
    try t.expectEqual(90, patch.indices.len);
    try t.expectEqualDeep(geom.Bounds{ .min = .init(0, -18, 0), .max = .init(10, 20, 6) }, patch.box);
    const up = Vec3.init(-2, 1, 3).unit();
    for (patch.vertices, reverse.vertices, 0..) |v, other, i| {
        try t.expectEqualDeep(v, other);
        try t.expectApproxEqAbs(1.0, v.normal.dot(up), 0.000001);
        try t.expectEqual(f(i % 6) / 5, v.u);
        try t.expectEqual(f(i / 6) / 3, v.v);
    }
    for (0..15) |i| {
        const x = i % 5;
        const z = i / 5;
        for (field.triangles(x, z), 0..) |face, k| {
            const first = i * 6 + k * 3;
            var center = Vec3.init(0, 0, 0);
            for (face, 0..) |p, j| {
                const idx = patch.indices[first + j];
                try t.expectEqualDeep(p, patch.vertices[idx].position);
                try t.expectEqual(idx, reverse.indices[first + (3 - j) % 3]);
                center = center.plus(p);
            }
            center = center.scale(1.0 / 3.0);
            const hit = field.pick(.{ .origin = .init(center.x, 100, center.z), .direction = .init(0, -1, 0) }).?;
            try t.expectApproxEqAbs(center.y, hit.point.y, 0.00002);
        }
    }
}

test "neighboring patches include shared normals after incremental edits and undo" {
    const a = t.allocator;
    var heights: [12 * 8]f32 = undefined;
    for (&heights, 0..) |*v, i| v.* = f(i * 37 % 31) / 17;
    const field = try Field.init(&heights, 11, 7, 1.25);
    var tiles = try Tiles.init(field, 4);
    var patches: [6]Patch = undefined;
    var count: usize = 0;
    defer for (patches[0..count]) |*p| p.deinit();
    while (tiles.next()) |cells| {
        patches[count] = try Patch.init(a, field, cells, .counterclockwise);
        count += 1;
    }
    try t.expectEqual(6, count);
    // Only (3, 3) changes. It lies in patch 0, but changes the normals
    // along the seams at x = 4 and z = 4, including their intersection.
    const brush = terrain.Brush{ .x = 3.75, .z = 3.75, .radius = 0.8, .operation = .{ .shift = 7 } };
    var edit = terrain.Edit.init(a);
    defer edit.deinit();
    const dirty = (try brush.preview(field, &edit)).?;
    try t.expectEqual(1, edit.changes().len);
    inline for (.{ .forward, .reverse }) |dir| {
        try edit.apply(&heights, dir);
        var full = try Patch.init(a, field, .{ .x0 = 0, .z0 = 0, .x1 = 11, .z1 = 7 }, .counterclockwise);
        defer full.deinit();
        for (&patches, 0..) |*patch, i| {
            const ptr = patch.vertices.ptr;
            const old_normal = patch.vertices[0].normal;
            const uploaded = try patch.update(field, dirty);
            try t.expectEqual(ptr, patch.vertices.ptr);
            try t.expectEqual(i % 3 != 2, uploaded != null);
            if (i == 4) {
                try t.expectEqual(1, uploaded.?.width);
                try t.expectEqual(1, uploaded.?.rows);
                try t.expect(!std.meta.eql(old_normal, patch.vertices[0].normal));
            }
            const cells = patch.cells;
            var recomputed = try Patch.init(a, field, cells, .counterclockwise);
            defer recomputed.deinit();
            try t.expectEqualDeep(recomputed.box, patch.box);
            try t.expectEqualSlices(u32, recomputed.indices, patch.indices);
            try t.expectEqualSlices(u8, std.mem.sliceAsBytes(recomputed.vertices), std.mem.sliceAsBytes(patch.vertices));
            var n: usize = 0;
            for (cells.z0..cells.z1 + 1) |z| for (cells.x0..cells.x1 + 1) |x| {
                try t.expectEqualDeep(full.vertices[z * 12 + x], patch.vertices[n]);
                n += 1;
            };
        }
    }
}

fn allocate(a: Allocator) !void {
    var heights: [25]f32 = @splat(0);
    const field = try Field.init(&heights, 4, 4, 3);
    const area = Rect{ .x0 = 1, .z0 = 2, .x1 = 4, .z1 = 4 };
    var patch = try Patch.init(a, field, area, .counterclockwise);
    defer patch.deinit();
    const before = patch.box;
    const last = patch.vertices[patch.vertices.len - 1];
    heights[24] = std.math.nan(f32);
    const result = patch.update(field, area);
    if (result) |_| return error.AcceptedNaN else |err| if (err != error.InvalidSurface) return err;
    try t.expectEqualDeep(before, patch.box);
    try t.expectEqualDeep(last, patch.vertices[patch.vertices.len - 1]);
    heights[24] = 17;
    _ = try patch.update(field, area);
    try t.expectEqual(17, patch.box.max.y);
    try t.expectError(error.WrongField, patch.update(try Field.init(&heights, 4, 4, 2), area));
    try t.expectError(error.InvalidRegion, patch.update(field, .{ .x0 = 0, .x1 = 5, .z0 = 0, .z1 = 1 }));
    try t.expectError(error.InvalidSize, Tiles.init(field, 0));
}

test "invalid edits and allocation failures never leak or partially publish" {
    try t.checkAllAllocationFailures(t.allocator, allocate, .{});
}
