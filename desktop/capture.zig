//! PNG capture of the current back buffer with the same orientation and
//! opaque RGB colors as a presented window. No platform codecs required.
const std = @import("std");
const Renderer = @import("renderer.zig").Renderer;
const flate = std.compress.flate;

fn chunk(out: *std.Io.Writer, tag: *const [4]u8, data: []const u8) !void {
    if (data.len > std.math.maxInt(i32)) return error.ImageTooLarge;
    var sum = std.hash.Crc32.init();
    sum.update(tag);
    sum.update(data);
    try out.writeInt(u32, @intCast(data.len), .big);
    try out.writeAll(tag);
    try out.writeAll(data);
    try out.writeInt(u32, sum.final(), .big);
}

/// Caller owns the encoded PNG. Call after drawing the scene and UI and
/// before presenting the frame.
pub fn capture(a: std.mem.Allocator, r: *const Renderer) ![]u8 {
    if (!r.size.valid()) return error.NoFrame;
    const w: usize = @intCast(r.size.width);
    const h: usize = @intCast(r.size.height);
    if (w > 32768 or h > 32768 or w * h > 64 * 1024 * 1024) return error.ImageTooLarge;
    const pixels = try a.alloc(u8, w * h * 4);
    defer a.free(pixels);
    try r.read(pixels);
    const line = try a.alloc(u8, 1 + w * 3);
    defer a.free(line);
    var compressed = try std.Io.Writer.Allocating.initCapacity(a, 8192);
    defer compressed.deinit();
    const window = try a.alloc(u8, flate.max_window_len);
    defer a.free(window);
    var z = try flate.Compress.init(&compressed.writer, window, .zlib, .level_2);
    line[0] = 1; // PNG Sub filter
    for (0..h) |i| {
        const src = pixels[(h - 1 - i) * w * 4 ..];
        for (0..w) |x| {
            inline for (0..3) |c| line[1 + x * 3 + c] = src[x * 4 + c] -% (if (x == 0) 0 else src[(x - 1) * 4 + c]);
        }
        try z.writer.writeAll(line);
    }
    try z.finish();
    var result = try std.Io.Writer.Allocating.initCapacity(a, compressed.written().len + 57);
    defer result.deinit();
    const out = &result.writer;
    try out.writeAll("\x89PNG\r\n\x1a\n");
    var head: [13]u8 = @splat(0);
    std.mem.writeInt(u32, head[0..4], @intCast(w), .big);
    std.mem.writeInt(u32, head[4..8], @intCast(h), .big);
    head[8] = 8;
    head[9] = 2;
    try chunk(out, "IHDR", &head);
    try chunk(out, "IDAT", compressed.written());
    try chunk(out, "IEND", "");
    return result.toOwnedSlice();
}
