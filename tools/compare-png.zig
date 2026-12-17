//! Compare the standalone image pipeline on synthetic images or supply PNG
//! file paths with zig run. The optional reference imports viewer/png.zig.
const std = @import("std");
const png = @import("geonomos").png;
const original = @import("reference");
const Allocator = std.mem.Allocator;

fn match(a: png.Image, b: original.Image) !void {
    if (a.width != b.width or a.height != b.height) return error.DifferentDimensions;
    if (!std.mem.eql(u8, a.pixels, b.pixels)) return error.DifferentPixels;
}

fn compare(a: Allocator, bytes: []const u8, sizes: []const u32) !usize {
    var expected = try original.decode(a, bytes);
    defer expected.deinit(a);
    var actual = try png.decode(a, bytes, .{});
    defer actual.deinit(a);
    try match(actual, expected);
    for (sizes) |n| {
        var first = try original.resize(a, expected, n);
        defer first.deinit(a);
        var second = try png.resize(a, actual, n);
        defer second.deinit(a);
        try match(second, first);
    }
    return actual.pixels.len / 4;
}

pub fn main(init: std.process.Init) !void {
    const files = (try init.minimal.args.toSlice(init.arena.allocator()))[1..];
    if (files.len == 0) return error.ExpectedInputPaths;
    var total: usize = 0;
    for (files) |file| {
        errdefer std.debug.print("PNG comparison failed for {s}\n", .{file});
        const data = try std.Io.Dir.cwd().readFileAlloc(init.io, file, init.gpa, .limited(128 << 20));
        defer init.gpa.free(data);
        total += try compare(init.gpa, data, &.{ 256, 385, 1024 });
    }
    std.debug.print("Matched {d} source images ({d} pixels) and {d} resizes\n", .{ files.len, total, files.len * 3 });
}

fn chunk(out: *std.Io.Writer, name: *const [4]u8, bytes: []const u8) !void {
    var check = std.hash.Crc32.init();
    check.update(name);
    check.update(bytes);
    try out.writeInt(u32, @intCast(bytes.len), .big);
    try out.writeAll(name);
    try out.writeAll(bytes);
    try out.writeInt(u32, check.final(), .big);
}

// Generate a 19 by 13 texture. Use all five filters, vary every sample byte
// and provide an entire palette for indexed colors, including unused values.
fn exercise(color: u8, depth: u8, channels: usize) !void {
    const a = std.testing.allocator;
    var file: [4096]u8 = undefined;
    var out = std.Io.Writer.fixed(&file);
    try out.writeAll("\x89PNG\r\n\x1a\n");
    try chunk(&out, "IHDR", &.{ 0, 0, 0, 19, 0, 0, 0, 13, depth, color, 0, 0, 0 });
    if (color == 3) {
        const count = @as(usize, 1) << @intCast(depth);
        var palette: [768]u8 = undefined;
        for (&palette, 0..) |*b, i| b.* = @truncate(23 * i + 9);
        try chunk(&out, "PLTE", palette[0 .. 3 * count]);
        try chunk(&out, "tRNS", palette[0 .. count - 1]);
    } else if (color == 0 or color == 2) {
        const key: [6]u8 = @splat(0);
        try chunk(&out, "tRNS", key[0 .. 2 * channels]);
    }
    var compressed: [3072]u8 = undefined;
    var stream = std.Io.Writer.fixed(&compressed);
    const flate = std.compress.flate;
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var z = try flate.Compress.init(&stream, window, .zlib, .level_2);
    const bytes = (channels * depth * 19 + 7) / 8;
    for (0..13) |y| {
        try z.writer.writeByte(@intCast(y % 5));
        for (0..bytes) |x| try z.writer.writeByte(@truncate((x * 53 + y * 19) * (x + 5 * y)));
    }
    try z.finish();
    var parts = std.mem.window(u8, stream.buffered(), 23, 23);
    while (parts.next()) |part| try chunk(&out, "IDAT", part);
    try chunk(&out, "IEND", "");
    try std.testing.expectEqual(19 * 13, try compare(a, out.buffered(), &.{ 1, 2, 7, 13, 18, 19, 23 }));
}

test "compare all non-interlaced PNG color and bit depth pairs and odd resizes" {
    for ([_]u8{ 1, 2, 4, 8, 16 }) |depth| {
        try exercise(0, depth, 1);
        if (depth < 16) try exercise(3, depth, 1);
        if (depth >= 8) {
            try exercise(2, depth, 3);
            try exercise(4, depth, 2);
            try exercise(6, depth, 4);
        }
    }
}
