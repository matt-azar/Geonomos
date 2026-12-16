//! Screen-space geometry, sprite and text batches. Rectangles use logical
//! pixels with the origin in the upper left. Colors are 0xRRGGBBAA.
//! All the primitives in one Canvas paint in order in a single draw.
const std = @import("std");
const window = @import("window.zig");
const gl = @import("gl.zig");
const Allocator = std.mem.Allocator;
const Size = window.Size;

pub const Point = struct {
    x: f32,
    y: f32,

    pub fn init(x: f32, y: f32) Point {
        return .{ .x = x, .y = y };
    }
    pub fn from(p: window.Point) Point {
        return .init(@floatFromInt(p.x), @floatFromInt(p.y));
    }
};
pub const Rect = struct {
    x: f32,
    y: f32,
    w: f32,
    h: f32,

    pub fn init(x: f32, y: f32, w: f32, h: f32) Rect {
        return .{ .x = x, .y = y, .w = w, .h = h };
    }
    pub fn center(self: Rect) Point {
        return .init(self.x + self.w / 2, self.y + self.h / 2);
    }
    pub fn contains(self: Rect, p: Point) bool {
        return p.x >= self.x and p.y >= self.y and p.x < self.x + self.w and p.y < self.y + self.h;
    }
    pub fn inset(self: Rect, n: f32) Rect {
        return .init(self.x + n, self.y + n, self.w - 2 * n, self.h - 2 * n);
    }
    pub fn move(self: Rect, dx: f32, dy: f32) Rect {
        return .init(self.x + dx, self.y + dy, self.w, self.h);
    }
};

/// Assign the same rectangles to drawing and input. The last visible
/// control wins. A null action blocks the click from reaching the world.
pub fn HitMap(comptime Action: type, comptime capacity: usize) type {
    return struct {
        const Self = @This();
        pub const Hit = struct { rect: Rect, action: ?Action };
        entries: [capacity]Hit = undefined,
        count: usize = 0,

        pub fn add(self: *Self, rect: Rect, action: ?Action) !void {
            if (self.count == capacity) return error.TooManyControls;
            self.entries[self.count] = .{ .rect = rect, .action = action };
            self.count += 1;
        }

        pub fn at(self: *const Self, p: Point) ?Hit {
            var end = self.count;
            while (end > 0) {
                end -= 1;
                const entry = self.entries[end];
                if (entry.rect.contains(p)) return entry;
            }
            return null;
        }
    };
}

/// Printable ASCII grid in an application-provided atlas. Advances are
/// in 1/64 pixels at the source size. Unknown codepoints get one '?'.
pub const Font = struct {
    row: u16,
    columns: u16,
    cell: [2]u16,
    pad: u16,
    baseline: u16,
    em: u16,
    advance: [95]u16,

    fn step(self: *const Font, index: usize, size: f32) f32 {
        return @as(f32, @floatFromInt(self.advance[index])) * size / (64 * @as(f32, @floatFromInt(self.em)));
    }

    pub fn measure(self: *const Font, size: f32, text: []const u8) f32 {
        var width: f32 = 0;
        var it = Glyphs{ .bytes = text };
        while (it.next()) |i| width += self.step(i, size);
        return width;
    }
};

const Glyphs = struct {
    bytes: []const u8,
    fn next(self: *Glyphs) ?usize {
        if (self.bytes.len == 0) return null;
        const byte = self.bytes[0];
        self.bytes = self.bytes[1..];
        if (byte >= 32 and byte <= 126) return byte - 32;
        if (byte >= 0xc0) {
            while (self.bytes.len > 0 and self.bytes[0] & 0xc0 == 0x80) self.bytes = self.bytes[1..];
        }
        return '?' - 32;
    }
};
const Vertex = extern struct {
    pos: [2]f32,
    uv: [2]f32,
    shape: [4]f32,
    color: [4]u8,
};

fn rgba(c: u32) [4]u8 {
    return .{ @truncate(c >> 24), @truncate(c >> 16), @truncate(c >> 8), @truncate(c) };
}

pub const Align = enum { left, center, right };
pub const Canvas = struct {
    allocator: Allocator,
    vertices: std.ArrayList(Vertex) = .empty,
    atlas_width: f32,
    atlas_height: f32,

    pub fn init(a: Allocator, width: u16, height: u16) Canvas {
        return .{ .allocator = a, .atlas_width = @floatFromInt(width), .atlas_height = @floatFromInt(height) };
    }
    pub fn deinit(self: *Canvas) void {
        self.vertices.deinit(self.allocator);
        self.* = undefined;
    }
    pub fn clear(self: *Canvas) void {
        self.vertices.clearRetainingCapacity();
    }

    fn quad(self: *Canvas, bounds: Rect, tex: Rect, shape: [4]f32, color: u32) !void {
        if (bounds.w <= 0 or bounds.h <= 0 or color & 255 == 0) return;
        const dest = try self.vertices.addManyAsSlice(self.allocator, 6);
        for (dest, [_]u8{ 0, 1, 3, 3, 2, 0 }) |*v, corner| {
            const x: f32 = @floatFromInt(corner & 1);
            const y: f32 = @floatFromInt(corner >> 1);
            v.* = .{
                .pos = .{ bounds.x + x * bounds.w, bounds.y + y * bounds.h },
                .uv = .{ tex.x + x * tex.w, tex.y + y * tex.h },
                .shape = shape,
                .color = rgba(color),
            };
        }
    }

    pub fn triangle(self: *Canvas, a: Point, b: Point, c: Point, color: u32) !void {
        const dest = try self.vertices.addManyAsSlice(self.allocator, 3);
        for (dest, [_]Point{ a, b, c }) |*v, p| {
            v.* = .{ .pos = .{ p.x, p.y }, .uv = .{ 0, 0 }, .shape = @splat(0), .color = rgba(color) };
        }
    }

    pub fn box(self: *Canvas, bounds: Rect, radius: f32, color: u32) !void {
        try self.softBox(bounds, radius, 0, color);
    }
    pub fn softBox(self: *Canvas, bounds: Rect, radius: f32, spread: f32, color: u32) !void {
        if (bounds.w <= 0 or bounds.h <= 0) return;
        const r = std.math.clamp(radius, 0, @min(bounds.w, bounds.h) / 2);
        const outer = bounds.inset(-@max(1, spread));
        try self.quad(outer, .init(-outer.w / 2, -outer.h / 2, outer.w, outer.h), .{ bounds.w / 2, bounds.h / 2, r, spread }, color);
    }

    pub fn sprite(self: *Canvas, bounds: Rect, source: Rect, tint: u32) !void {
        try self.quad(bounds, .init(source.x / self.atlas_width, source.y / self.atlas_height, source.w / self.atlas_width, source.h / self.atlas_height), .{ -1, 0, 0, 0 }, tint);
    }

    /// Anchor Y is the typographic baseline. Coordinates stay fractional
    /// until rasterization so text advances remain consistent at high DPI.
    pub fn label(self: *Canvas, font: *const Font, size: f32, anchor: Point, align_to: Align, color: u32, text: []const u8) !void {
        if (font.em == 0 or font.columns == 0 or self.atlas_width == 0 or self.atlas_height == 0) return error.InvalidFont;
        var x = anchor.x - switch (align_to) {
            .left => @as(f32, 0),
            .center => font.measure(size, text) / 2,
            .right => font.measure(size, text),
        };
        const factor = size / @as(f32, @floatFromInt(font.em));
        const w: f32 = @floatFromInt(font.cell[0]);
        const h: f32 = @floatFromInt(font.cell[1]);
        const pad = @as(f32, @floatFromInt(font.pad)) * factor;
        const y = anchor.y - @as(f32, @floatFromInt(font.baseline)) * factor;
        var it = Glyphs{ .bytes = text };
        while (it.next()) |i| {
            if (i != 0) {
                const column: f32 = @floatFromInt(i % font.columns);
                const row: f32 = @floatFromInt(i / font.columns);
                const source = Rect.init(column * w, @as(f32, @floatFromInt(font.row)) + row * h, w, h);
                try self.sprite(.init(x - pad, y, w * factor, h * factor), source, color);
            }
            x += font.step(i, size);
        }
    }
};

fn inflate(a: Allocator, count: usize, bytes: []const u8) ![]u8 {
    const flate = std.compress.flate;
    const memory = try a.alloc(u8, flate.max_window_len);
    defer a.free(memory);
    var input = std.Io.Reader.fixed(bytes);
    var decoder = flate.Decompress.init(&input, .zlib, memory);
    const raw = try a.alloc(u8, count);
    errdefer a.free(raw);
    decoder.reader.readSliceAll(raw) catch return error.InvalidAtlas;
    _ = decoder.reader.takeByte() catch |err| {
        if (err != error.EndOfStream or input.bufferedLen() != 0 or decoder.err != null) return error.InvalidAtlas;
        return raw;
    };
    return error.InvalidAtlas;
}

/// One premultiplied RGBA texture contains the app's own fonts and icons.
pub const Painter = struct {
    api: gl.Api,
    program: u32,
    screen: i32,
    atlas: u32 = 0,
    vao: u32 = 0,
    vbo: u32 = 0,
    canvas: Canvas,

    pub fn fromZlib(a: Allocator, win: *const window.Window, width: u16, height: u16, bytes: []const u8) !Painter {
        const count = try byteCount(width, height);
        const pixels = try inflate(a, count, bytes);
        defer a.free(pixels);
        return init(a, win, width, height, pixels);
    }

    fn byteCount(width: u16, height: u16) !usize {
        if (width == 0 or height == 0 or width > 8192 or height > 8192) return error.InvalidSize;
        return @as(usize, width) * height * 4;
    }

    pub fn init(a: Allocator, win: *const window.Window, width: u16, height: u16, pixels: []const u8) !Painter {
        if (pixels.len != try byteCount(width, height)) return error.InvalidAtlas;
        const api = try gl.Api.load(win);
        const program = try api.program(&.{@embedFile("shaders/ui.vert.glsl")}, &.{@embedFile("shaders/ui.frag.glsl")});
        var self = Painter{ .api = api, .program = program, .screen = api.GetUniformLocation(program, "screen"), .canvas = .init(a, width, height) };
        errdefer self.deinit();
        api.GenVertexArrays(1, &self.vao);
        api.GenBuffers(1, &self.vbo);
        api.GenTextures(1, &self.atlas);
        api.BindVertexArray(self.vao);
        api.BindBuffer(gl.array, self.vbo);
        api.attribute(0, 2, gl.floats, @sizeOf(Vertex), @offsetOf(Vertex, "pos"), 0);
        api.attribute(1, 2, gl.floats, @sizeOf(Vertex), @offsetOf(Vertex, "uv"), 0);
        api.attribute(2, 4, gl.floats, @sizeOf(Vertex), @offsetOf(Vertex, "shape"), 0);
        api.attribute(3, 4, gl.bytes, @sizeOf(Vertex), @offsetOf(Vertex, "color"), 0);
        api.BindVertexArray(0);
        api.ActiveTexture(0x84c0);
        api.BindTexture(gl.texture, self.atlas);
        api.TexImage2D(gl.texture, 0, gl.rgba, width, height, 0, gl.rgba, gl.bytes, pixels.ptr);
        api.textureDefaults();
        api.GenerateMipmap(gl.texture);
        api.TexParameteri(gl.texture, 0x2801, 0x2703);
        api.UseProgram(program);
        api.Uniform1i(api.GetUniformLocation(program, "atlas"), 0);
        try api.check();
        return self;
    }

    pub fn deinit(self: *Painter) void {
        const api = &self.api;
        api.UseProgram(0);
        api.DeleteTextures(1, &self.atlas);
        api.DeleteVertexArrays(1, &self.vao);
        api.DeleteBuffers(1, &self.vbo);
        api.DeleteProgram(self.program);
        self.canvas.deinit();
        self.* = undefined;
    }

    pub fn draw(self: *const Painter, size: Size, pixels: Size) !void {
        if (!size.valid() or !pixels.valid()) return error.InvalidSize;
        const vertices = self.canvas.vertices.items;
        if (vertices.len == 0) return;
        const count = std.math.cast(i32, vertices.len) orelse return error.BufferTooLarge;
        const api = &self.api;
        try api.upload(self.vbo, vertices, true);
        api.Viewport(0, 0, pixels.width, pixels.height);
        api.Disable(gl.depth_test);
        api.Disable(gl.cull);
        api.Enable(gl.blend);
        api.BlendFunc(1, 0x0303);
        api.ActiveTexture(0x84c0);
        api.BindTexture(gl.texture, self.atlas);
        api.UseProgram(self.program);
        api.Uniform2f(self.screen, @floatFromInt(size.width), @floatFromInt(size.height));
        api.BindVertexArray(self.vao);
        api.DrawArrays(gl.triangles, 0, count);
        api.BindVertexArray(0);
        api.Disable(gl.blend);
        try api.check();
    }
};

const t = std.testing;
test "the topmost hit wins, panels block the scene and borders are half open" {
    var hits = HitMap(u8, 3){};
    try hits.add(.init(1, 1, 10, 10), 1);
    try hits.add(.init(5, 5, 10, 10), null);
    try hits.add(.init(7, 7, 6, 6), 2);
    try t.expect(hits.at(.init(1, 1)).?.action == 1);
    try t.expect(hits.at(.init(5, 5)).?.action == null);
    try t.expect(hits.at(.init(7, 7)).?.action == 2);
    try t.expect(hits.at(.init(15, 8)) == null);
    try t.expectError(error.TooManyControls, hits.add(.init(0, 0, 0, 0), null));
}

test "glyph metrics, fallback, colored triangles and retained capacity" {
    var c = Canvas.init(t.allocator, 512, 256);
    defer c.deinit();
    const font = Font{ .em = 32, .pad = 4, .baseline = 27, .row = 0, .columns = 16, .cell = .{ 32, 40 }, .advance = @splat(1024) };
    try t.expectEqual(40, font.measure(20, "6 £9"));
    try c.label(&font, 20, .init(100, 25), .center, 0x0066ff88, "6 £9");
    try t.expectEqual(18, c.vertices.items.len);
    try t.expectEqual(77.5, c.vertices.items[0].pos[0]);
    try t.expectEqualSlices(u8, &.{ 0, 0x66, 255, 0x88 }, &c.vertices.items[0].color);
    const capacity = c.vertices.capacity;
    c.clear();
    try c.triangle(.init(0, 0), .init(1, 0), .init(1, 1), 0xffffffff);
    try c.box(.init(0, 0, 12, 8), 7, 0xff);
    try t.expectEqual(9, c.vertices.items.len);
    try t.expectEqual(4, c.vertices.items[3].shape[2]);
    try t.expectEqual(capacity, c.vertices.capacity);
}

test "compressed textures must give the declared number of bytes" {
    const z = [_]u8{ 0x78, 0x9c, 0x63, 0x60, 0x60, 0x60, 0, 0, 0, 4, 0, 1 };
    const data = try inflate(t.allocator, 4, &z);
    defer t.allocator.free(data);
    try t.expectEqualSlices(u8, &.{ 0, 0, 0, 0 }, data);
    try t.expectError(error.InvalidAtlas, inflate(t.allocator, 3, &z));
    try t.expectError(error.InvalidAtlas, inflate(t.allocator, 5, &z));
    try t.expectError(error.InvalidAtlas, inflate(t.allocator, 4, z[0..10]));
}
