//! Decode non-interlaced PNG images for textures, atlases and data maps.
//! Keep the authored sample values, with straight alpha and the top row first.
//! The decoder streams IDAT chunks and retains only two scanlines of history.
const std = @import("std");
const flate = std.compress.flate;
const Allocator = std.mem.Allocator;
const Reader = std.Io.Reader;
const Writer = std.Io.Writer;
const signature = "\x89PNG\r\n\x1a\n";

pub const Image = struct {
    width: u32,
    height: u32,
    /// Four consecutive bytes per pixel in RGBA order. No row padding.
    pixels: []u8,

    pub fn deinit(self: *Image, a: Allocator) void {
        a.free(self.pixels);
        self.* = undefined;
    }
};

pub const Limits = struct {
    max_bytes: usize = 128 << 20,
    max_dimension: u32 = 8192,
    max_pixels: u32 = 4096 * 4096,
};

fn pixelCount(w: u32, h: u32) !usize {
    const n = @as(u64, w) * h;
    if (n == 0 or n > @min(std.math.maxInt(u32), std.math.maxInt(usize) / 4)) return error.InvalidDimensions;
    return @intCast(n);
}

fn be32(b: []const u8) u32 {
    return std.mem.readInt(u32, b[0..4], .big);
}

fn be16(b: []const u8) u16 {
    return std.mem.readInt(u16, b[0..2], .big);
}

const Format = enum(u8) {
    gray = 0,
    rgb = 2,
    indexed = 3,
    gray_alpha = 4,
    rgba = 6,

    fn channels(self: Format) usize {
        return switch (self) {
            .gray, .indexed => 1,
            .gray_alpha => 2,
            .rgb => 3,
            .rgba => 4,
        };
    }
};

const Frame = struct {
    width: u32,
    height: u32,
    depth: u8,
    format: Format,
    palette: []const u8 = &.{},
    alpha: []const u8 = &.{},
    key: ?[3]u16 = null,
    chunks: []const u8 = &.{},

    fn header(bytes: []const u8, limits: Limits) !Frame {
        if (bytes.len != 13) return error.InvalidHeader;
        const w = be32(bytes);
        const h = be32(bytes[4..]);
        // Also bound the two widest possible scanlines on 32-bit targets.
        if (@max(w, h) > @min(limits.max_dimension, std.math.maxInt(i32)) or
            w > (std.math.maxInt(usize) - 2) / 16 or
            try pixelCount(w, h) > limits.max_pixels) return error.InvalidDimensions;
        const depth = bytes[8];
        const format = std.enums.fromInt(Format, bytes[9]) orelse return error.InvalidFormat;
        if (bytes[10] != 0 or bytes[11] != 0 or bytes[12] != 0) return error.UnsupportedFormat;
        const valid = switch (format) {
            .indexed => depth == 1 or depth == 2 or depth == 4 or depth == 8,
            .gray => depth == 1 or depth == 2 or depth == 4 or depth == 8 or depth == 16,
            else => depth == 8 or depth == 16,
        };
        if (!valid) return error.InvalidFormat;
        return .{ .width = w, .height = h, .depth = depth, .format = format };
    }

    fn setPalette(self: *Frame, data: []const u8) !void {
        if (self.palette.len > 0 or self.key != null or self.format == .gray or self.format == .gray_alpha or
            data.len == 0 or data.len % 3 != 0 or data.len > 256 * 3) return error.InvalidPalette;
        if (self.format == .indexed and data.len / 3 > (@as(usize, 1) << @intCast(self.depth))) return error.InvalidPalette;
        self.palette = data;
    }

    fn setAlpha(self: *Frame, data: []const u8) !void {
        if (self.alpha.len != 0 or self.key != null or data.len == 0) return error.InvalidTransparency;
        switch (self.format) {
            .indexed => {
                if (data.len > self.palette.len / 3) return error.InvalidTransparency;
                self.alpha = data;
            },
            .gray, .rgb => {
                const channels = self.format.channels();
                if (data.len != 2 * channels) return error.InvalidTransparency;
                var key: [3]u16 = @splat(0);
                for (key[0..channels], 0..) |*k, i| {
                    k.* = be16(data[2 * i ..]);
                    if (k.* >= (@as(u32, 1) << @intCast(self.depth))) return error.InvalidTransparency;
                }
                self.key = key;
            },
            .rgba, .gray_alpha => return error.InvalidTransparency,
        }
    }

    fn parse(bytes: []const u8, limits: Limits) !Frame {
        if (bytes.len > limits.max_bytes) return error.InputTooLarge;
        if (!std.mem.startsWith(u8, bytes, signature)) return error.BadSignature;
        var pos: usize = signature.len;
        var frame: ?Frame = null;
        var start: ?usize = null;
        var stop: usize = 0;
        while (bytes.len - pos >= 12) {
            const chunk = bytes[pos..];
            const length = be32(chunk);
            if (length > std.math.maxInt(i32) or length > chunk.len - 12) return error.Truncated;
            const name = chunk[4..8];
            for (name) |c| if (!std.ascii.isAlphabetic(c)) return error.InvalidChunk;
            if (!std.ascii.isUpper(name[2])) return error.InvalidChunk;
            const data = chunk[8..][0..length];
            const crc = be32(chunk[8 + length ..]);
            if (std.hash.Crc32.hash(chunk[4 .. 8 + length]) != crc) return error.BadChecksum;
            const next = pos + 12 + length;

            const kind = be32(name);
            if (frame == null) {
                if (kind != comptime be32("IHDR")) return error.InvalidHeader;
                frame = try header(data, limits);
            } else switch (kind) {
                be32("IDAT") => {
                    if (start == null) start = pos else if (pos != stop) return error.SplitStream;
                    stop = next;
                },
                be32("IEND") => {
                    if (data.len != 0 or bytes.len != next) return error.InvalidEnd;
                    var f = frame.?;
                    if (f.format == .indexed and f.palette.len == 0) return error.InvalidPalette;
                    f.chunks = bytes[start orelse return error.NoPixels .. stop];
                    return f;
                },
                be32("tRNS") => if (start == null) try frame.?.setAlpha(data) else return error.InvalidTransparency,
                be32("PLTE") => if (start == null) try frame.?.setPalette(data) else return error.InvalidPalette,
                be32("IHDR") => return error.InvalidHeader,
                else => if (std.ascii.isUpper(name[0])) return error.UnsupportedChunk,
            }
            pos = next;
        }
        return error.Truncated;
    }

    // Keep the original sample for transparency comparisons. Down-convert
    // to eight bits only when writing the output channel.
    fn sample(self: Frame, line: []const u8, i: usize) u16 {
        if (self.depth == 16) return be16(line[2 * i ..]);
        if (self.depth == 8) return line[i];
        const offset = i * self.depth;
        const shift: u3 = @intCast(8 - self.depth - offset % 8);
        const mask = (@as(u16, 1) << @intCast(self.depth)) - 1;
        return (line[offset / 8] >> shift) & mask;
    }

    fn channel(self: Frame, raw: u16) u8 {
        return switch (self.depth) {
            16 => @intCast(raw >> 8),
            8 => @intCast(raw),
            4 => @intCast(raw * 17),
            2 => @intCast(raw * 85),
            1 => @intCast(raw * 255),
            else => unreachable,
        };
    }

    fn convert(self: Frame, line: []const u8, pixels: []u8) !void {
        if (self.depth == 8 and self.format == .rgba) {
            @memcpy(pixels, line);
            return;
        }
        if (self.depth == 8 and self.format == .rgb and self.key == null) {
            for (0..self.width) |x| {
                @memcpy(pixels[4 * x ..][0..3], line[3 * x ..][0..3]);
                pixels[4 * x + 3] = 255;
            }
            return;
        }
        const channels = self.format.channels();
        for (0..self.width) |x| {
            const pixel = pixels[x * 4 ..][0..4];
            const i = x * channels;
            const first = self.sample(line, i);
            if (self.format == .indexed) {
                if (first >= self.palette.len / 3) return error.InvalidPalette;
                @memcpy(pixel[0..3], self.palette[3 * first ..][0..3]);
                pixel[3] = if (first < self.alpha.len) self.alpha[first] else 255;
                continue;
            }
            const colored = channels >= 3;
            const green = if (colored) self.sample(line, i + 1) else first;
            const blue = if (colored) self.sample(line, i + 2) else first;
            pixel.* = .{ self.channel(first), self.channel(green), self.channel(blue), 255 };
            if (channels == 2 or channels == 4) {
                pixel[3] = self.channel(self.sample(line, i + channels - 1));
            } else if (self.key) |key| {
                if (key[0] == first and (!colored or (key[1] == green and key[2] == blue))) pixel[3] = 0;
            }
        }
    }
};

// Present consecutive validated IDAT payloads as one zlib stream without
// duplicating the input, even if the header or footer straddles two chunks.
const Data = struct {
    reader: Reader,
    remaining: []const u8,
    payload: []const u8 = &.{},

    fn stream(r: *Reader, w: *Writer, limit: std.Io.Limit) Reader.StreamError!usize {
        const self: *Data = @alignCast(@fieldParentPtr("reader", r));
        while (self.payload.len == 0) {
            if (self.remaining.len == 0) return error.EndOfStream;
            const n = be32(self.remaining);
            self.payload = self.remaining[8..][0..n];
            self.remaining = self.remaining[12 + n ..];
        }
        const wrote = try w.write(limit.sliceConst(self.payload));
        self.payload = self.payload[wrote..];
        return wrote;
    }
};

fn prediction(a: u8, b: u8, c: u8) u8 {
    const ac = @as(i16, a) - c;
    const bc = @as(i16, b) - c;
    const d0 = @abs(bc);
    const d1 = @abs(ac);
    const d2 = @abs(ac + bc);
    if (d0 <= d1 and d0 <= d2) return a;
    return if (d1 <= d2) b else c;
}

fn restore(line: []u8, previous: []const u8, bpp: usize) !void {
    const samples = line[1..];
    switch (line[0]) {
        0 => return,
        1 => for (samples[bpp..], 0..) |*byte, i| {
            byte.* +%= samples[i];
        },
        2 => for (samples, previous) |*byte, up| {
            byte.* +%= up;
        },
        3 => for (samples, previous, 0..) |*byte, up, i| {
            const left = if (i < bpp) 0 else samples[i - bpp];
            byte.* +%= @intCast((@as(u16, left) + up) / 2);
        },
        4 => for (samples, previous, 0..) |*byte, up, i| {
            byte.* +%= if (i < bpp) up else prediction(samples[i - bpp], up, previous[i - bpp]);
        },
        else => return error.InvalidFilter,
    }
}

fn ended(reader: *Reader) bool {
    return if (reader.peekByte()) |_| false else |err| err == error.EndOfStream;
}

/// Validate the container and stream, then return an independently owned
/// image. The caller may release the PNG bytes immediately after this call.
pub fn decode(a: Allocator, bytes: []const u8, limits: Limits) !Image {
    const frame = try Frame.parse(bytes, limits);
    var staging: [4096]u8 = undefined;
    var source = Data{
        .reader = .{ .vtable = &.{ .stream = Data.stream }, .buffer = &staging, .seek = 0, .end = 0 },
        .remaining = frame.chunks,
    };
    const zhead = source.reader.peekInt(u16, .big) catch return error.InvalidStream;
    if (zhead % 31 != 0 or zhead & 0x20 != 0) return error.InvalidStream;
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var inflater = flate.Decompress.init(&source.reader, .zlib, window);
    const bits = frame.format.channels() * frame.depth;
    const stride = (bits + 7) / 8;
    const line_size: usize = @intCast((@as(u64, bits) * frame.width + 7) / 8 + 1);
    const rows = try a.alloc(u8, 2 * line_size);
    defer a.free(rows);
    @memset(rows[0..line_size], 0);
    const pitch = @as(usize, frame.width) * 4;
    const pixels = try a.alloc(u8, pitch * frame.height);
    errdefer a.free(pixels);
    var sum: std.hash.Adler32 = .{};
    for (0..frame.height) |y| {
        const pos = line_size * (1 - y % 2);
        const row = rows[pos..][0..line_size];
        const prior = rows[line_size - pos ..][1..line_size];
        inflater.reader.readSliceAll(row) catch return error.InvalidStream;
        sum.update(row);
        try restore(row, prior, stride);
        try frame.convert(row[1..], pixels[y * pitch ..][0..pitch]);
    }
    if (!ended(&inflater.reader) or !ended(&source.reader) or sum.adler != inflater.container_metadata.zlib.adler) return error.InvalidStream;
    return .{ .width = frame.width, .height = frame.height, .pixels = pixels };
}

// One output pixel spans 'source' units. Each source pixel spans 'target'
// units. Iterating overlaps this way uses no floating-point coordinates or
// per-sample divisions and is exact for fractional edge coverage.
const Weights = struct {
    index: usize,
    first: u32,
    remaining: u32,
    step: u32,
    const Item = struct { index: usize, weight: u64 };

    fn init(x: usize, source: u32, target: u32) Weights {
        const start = @as(u64, x) * source;
        return .{
            .index = @intCast(start / target),
            .first = target - @as(u32, @intCast(start % target)),
            .remaining = source,
            .step = target,
        };
    }

    fn next(self: *Weights) ?Item {
        if (self.remaining == 0) return null;
        const n = @min(self.remaining, self.first);
        const item = Item{ .index = self.index, .weight = n };
        self.index += 1;
        self.remaining -= n;
        self.first = self.step;
        return item;
    }
};

fn shrink(n: u32, limit: u32, longest: u32) u32 {
    return @intCast(@max(1, (@as(u64, n) * limit + longest / 2) / longest));
}

/// Fit inside a square of the given side without enlarging. Return a new
/// allocation, including when no resize is necessary. Area-average each
/// authored channel independently so alpha can carry an unrelated mask.
pub fn resize(a: Allocator, source: Image, limit: u32) !Image {
    const area = try pixelCount(source.width, source.height);
    if (limit == 0 or source.pixels.len != area * 4) return error.InvalidDimensions;
    const longest = @max(source.width, source.height);
    const width = shrink(source.width, @min(limit, longest), longest);
    const height = shrink(source.height, @min(limit, longest), longest);
    const pixels = try a.alloc(u8, @as(usize, width) * height * 4);
    if (longest <= limit) {
        @memcpy(pixels, source.pixels);
    } else {
        for (0..height) |y| {
            const line = Weights.init(y, source.height, height);
            for (0..width) |x| {
                const col = Weights.init(x, source.width, width);
                var row = line;
                var accum: [4]u64 = @splat(0);
                while (row.next()) |sy| {
                    var cells = col;
                    while (cells.next()) |sx| {
                        const start = 4 * (sy.index * source.width + sx.index);
                        const weight = sy.weight * sx.weight;
                        inline for (0..4) |i| accum[i] += source.pixels[start + i] * weight;
                    }
                }
                const pixel = pixels[(y * width + x) * 4 ..][0..4];
                inline for (0..4) |i| pixel[i] = @intCast((accum[i] + area / 2) / area);
            }
        }
    }
    return .{ .width = width, .height = height, .pixels = pixels };
}

const t = std.testing;

// Tiny independently framed PNGs with an uncompressed DEFLATE block.
// Tests can split the stream at any byte or inject malformed chunks.
const Fixture = struct {
    width: u32 = 1,
    height: u32 = 1,
    format: Format = .gray,
    depth: u8 = 8,
    interlace: u8 = 0,
    colors: ?[]const u8 = null,
    key: ?[]const u8 = null,
    scanlines: []const u8 = &.{ 0, 67 },
    bad_adler: bool = false,
    trailing: bool = false,
    gap: bool = false,

    fn chunk(out: *Writer, name: *const [4]u8, bytes: []const u8) !void {
        try out.writeInt(u32, @intCast(bytes.len), .big);
        var hash = std.hash.Crc32.init();
        hash.update(name);
        hash.update(bytes);
        try out.writeAll(name);
        try out.writeAll(bytes);
        try out.writeInt(u32, hash.final(), .big);
    }

    fn file(self: Fixture, buf: []u8) ![]u8 {
        var writer = Writer.fixed(buf);
        try writer.writeAll(signature);
        var header: [13]u8 = @splat(0);
        std.mem.writeInt(u32, header[0..4], self.width, .big);
        std.mem.writeInt(u32, header[4..8], self.height, .big);
        header[8] = self.depth;
        header[9] = @backingInt(self.format);
        header[12] = self.interlace;
        try chunk(&writer, "IHDR", &header);
        if (self.colors) |p| try chunk(&writer, "PLTE", p);
        if (self.key) |k| try chunk(&writer, "tRNS", k);
        var block: [128]u8 = undefined;
        var z = Writer.fixed(&block);
        try z.writeAll("\x78\x01\x01");
        const size: u16 = @intCast(self.scanlines.len);
        try z.writeInt(u16, size, .little);
        try z.writeInt(u16, ~size, .little);
        try z.writeAll(self.scanlines);
        try z.writeInt(u32, std.hash.Adler32.hash(self.scanlines) ^ @as(u32, @intFromBool(self.bad_adler)), .big);
        if (self.trailing) try z.writeByte(0);
        try chunk(&writer, "IDAT", z.buffered()[0..1]);
        if (self.gap) try chunk(&writer, "tEXt", "note\x00test");
        try chunk(&writer, "IDAT", "");
        try chunk(&writer, "IDAT", z.buffered()[1 .. z.end - 1]);
        try chunk(&writer, "IDAT", z.buffered()[z.end - 1 ..]);
        try chunk(&writer, "IEND", "");
        return writer.buffered();
    }
};

test "all five PNG filters reconstruct rows across chunk boundaries" {
    const f = Fixture{
        .width = 3,
        .height = 5,
        .scanlines = &.{
            0, 10, 80,  255,
            1, 25, 230, 11,
            2, 1,  1,   1,
            3, 3,  0,   0,
            4, 0,  1,   2,
        },
    };
    var buf: [512]u8 = undefined;
    var image = try decode(t.allocator, try f.file(&buf), .{});
    defer image.deinit(t.allocator);
    try t.expectEqual(3, image.width);
    try t.expectEqual(5, image.height);
    for ([_]u8{ 10, 80, 255, 25, 255, 10, 26, 0, 11, 16, 8, 9, 16, 9, 11 }, 0..) |gray, i| {
        try t.expectEqualSlices(u8, &.{ gray, gray, gray, 255 }, image.pixels[4 * i ..][0..4]);
    }
}

test "packed grayscale and palette padding preserve the high bits and alpha" {
    var buf: [512]u8 = undefined;
    const gray = Fixture{ .width = 5, .depth = 1, .scanlines = &.{ 0, 0b10101111 }, .key = &.{ 0, 0 } };
    var image = try decode(t.allocator, try gray.file(&buf), .{});
    defer image.deinit(t.allocator);
    for (0..5) |i| try t.expectEqual(@as(u8, if (i % 2 == 0) 255 else 0), image.pixels[4 * i + 3]);
    const indexed = Fixture{ .width = 3, .depth = 2, .format = .indexed, .colors = &.{ 23, 5, 8, 31, 21, 1, 5, 2, 2 }, .key = &.{ 3, 9 }, .scanlines = &.{ 0, 0b10010011 } };
    var palette = try decode(t.allocator, try indexed.file(&buf), .{});
    defer palette.deinit(t.allocator);
    try t.expectEqualSlices(u8, &.{ 5, 2, 2, 255, 31, 21, 1, 9, 23, 5, 8, 3 }, palette.pixels);
    var bad = indexed;
    bad.width = 4;
    try t.expectError(error.InvalidPalette, decode(t.allocator, try bad.file(&buf), .{}));
}

test "use the full transparency key before narrowing 16-bit samples" {
    const key = Fixture{ .width = 2, .depth = 16, .format = .rgb, .key = &.{ 1, 2, 3, 4, 5, 6 }, .scanlines = &.{ 0, 1, 2, 3, 4, 5, 6, 1, 2, 3, 4, 5, 7 } };
    var buf: [512]u8 = undefined;
    var image = try decode(t.allocator, try key.file(&buf), .{});
    defer image.deinit(t.allocator);
    try t.expectEqualSlices(u8, &.{ 1, 3, 5, 0, 1, 3, 5, 255 }, image.pixels);
    const mask = Fixture{ .format = .gray_alpha, .depth = 16, .scanlines = &.{ 0, 42, 9, 77, 80 } };
    var matte = try decode(t.allocator, try mask.file(&buf), .{});
    defer matte.deinit(t.allocator);
    try t.expectEqualSlices(u8, &.{ 42, 42, 42, 77 }, matte.pixels);
}

test "refuse corrupt chunks, malformed or excess DEFLATE output, and unsafe dimensions" {
    var buf: [512]u8 = undefined;
    const bytes = try (Fixture{}).file(&buf);
    for (0..bytes.len) |n| {
        if (decode(t.allocator, bytes[0..n], .{})) |img| {
            t.allocator.free(img.pixels);
            return error.TruncatedAccepted;
        } else |_| {}
    }
    try t.expectError(error.InputTooLarge, decode(t.allocator, bytes, .{ .max_bytes = bytes.len - 1 }));
    try t.expectError(error.InvalidDimensions, decode(t.allocator, bytes, .{ .max_pixels = 0 }));
    try t.expectError(error.InvalidEnd, decode(t.allocator, buf[0 .. bytes.len + 1], .{}));
    bytes[16] ^= 1;
    try t.expectError(error.BadChecksum, decode(t.allocator, bytes, .{}));
    const Case = struct { Fixture, anyerror };
    for ([_]Case{
        .{ .{ .width = 8192, .height = 8192 }, error.InvalidDimensions },
        .{ .{ .height = 8193 }, error.InvalidDimensions },
        .{ .{ .width = 0 }, error.InvalidDimensions },
        .{ .{ .depth = 4, .format = .rgba }, error.InvalidFormat },
        .{ .{ .interlace = 1 }, error.UnsupportedFormat },
        .{ .{ .format = .indexed }, error.InvalidPalette },
        .{ .{ .key = &.{ 1, 0 } }, error.InvalidTransparency },
        .{ .{ .gap = true }, error.SplitStream },
        .{ .{ .bad_adler = true }, error.InvalidStream },
        .{ .{ .trailing = true }, error.InvalidStream },
        .{ .{ .scanlines = &.{ 0, 1, 2 } }, error.InvalidStream },
        .{ .{ .scanlines = &.{0} }, error.InvalidStream },
        .{ .{ .scanlines = &.{ 5, 0 } }, error.InvalidFilter },
    }) |c| try t.expectError(c[1], decode(t.allocator, try c[0].file(&buf), .{}));
}

fn cycle(a: Allocator) !void {
    var buf: [512]u8 = undefined;
    const input = Fixture{ .width = 3, .format = .rgba, .scanlines = &.{ 0, 9, 21, 0, 255, 90, 42, 255, 0, 54, 6, 0, 36 } };
    var image = try decode(a, try input.file(&buf), .{});
    defer image.deinit(a);
    var small = try resize(a, image, 2);
    defer small.deinit(a);
    try t.expectEqualSlices(u8, &.{ 36, 28, 85, 170, 66, 18, 85, 24 }, small.pixels);
    var same = try resize(a, small, std.math.maxInt(u32));
    defer same.deinit(a);
    try t.expect(same.pixels.ptr != small.pixels.ptr);
    try t.expectEqualSlices(u8, small.pixels, same.pixels);
    try t.expectError(error.InvalidDimensions, resize(a, image, 0));
}

test "resize handles fractional overlaps, independent channels and allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, cycle, .{});
}
