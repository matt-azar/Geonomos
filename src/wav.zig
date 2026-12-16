//! Bounded RIFF/WAVE import for mono and stereo assets. Accept integer PCM
//! at 8, 16, 24 or 32 bits, and 32-bit IEEE float. Ignore ancillary chunks.
const std = @import("std");
const audio = @import("audio.zig");
const t = std.testing;
const Allocator = std.mem.Allocator;

pub const Sound = struct {
    samples: []f32,
    hz: u32,
    channels: u8,

    pub fn clip(self: Sound) audio.Clip {
        return .{ .samples = self.samples, .hz = self.hz, .channels = self.channels };
    }

    pub fn deinit(self: *Sound, a: Allocator) void {
        a.free(self.samples);
        self.* = undefined;
    }
};

fn read(comptime T: type, data: []const u8) T {
    return std.mem.readInt(T, data[0..@divExact(@bitSizeOf(T), 8)], .little);
}

/// Limit decoded samples across all channels. A stereo file lasting ten
/// seconds at 48 kHz needs space for 960,000 f32 samples.
pub fn decode(a: Allocator, bytes: []const u8, max_samples: usize) !Sound {
    if (bytes.len < 12 or !std.mem.eql(u8, bytes[0..4], "RIFF") or !std.mem.eql(u8, bytes[8..12], "WAVE")) return error.InvalidWave;
    if (read(u32, bytes[4..]) != bytes.len - 8) return error.InvalidLength;
    var rest = bytes[12..];
    var format: ?[]const u8 = null;
    var samples: ?[]const u8 = null;
    while (rest.len != 0) {
        if (rest.len < 8) return error.Truncated;
        const tag = rest[0..4];
        const n = read(u32, rest[4..]);
        rest = rest[8..];
        if (n > rest.len or (n & 1 != 0 and n == rest.len)) return error.Truncated;
        if (std.mem.eql(u8, tag, "fmt ")) {
            if (format != null or n < 16) return error.InvalidFormat;
            format = rest[0..n];
        } else if (std.mem.eql(u8, tag, "data")) {
            if (samples != null or n == 0) return error.InvalidData;
            samples = rest[0..n];
        }
        rest = rest[n..][n & 1 ..];
    }
    const info = format orelse return error.MissingFormat;
    const payload = samples orelse return error.MissingData;
    const encoding = read(u16, info);
    const channels = read(u16, info[2..]);
    const hz = read(u32, info[4..]);
    const bits = read(u16, info[14..]);
    if ((channels != 1 and channels != 2) or hz < 8000 or hz > 192000) return error.UnsupportedFormat;
    if (encoding == 1) {
        if (bits != 8 and bits != 16 and bits != 24 and bits != 32) return error.UnsupportedFormat;
    } else if (encoding != 3 or bits != 32) return error.UnsupportedFormat;
    const stride = bits / 8;
    const block = channels * stride;
    if (read(u16, info[12..]) != block or read(u32, info[8..]) != hz * block or payload.len % block != 0) return error.InvalidFormat;
    const count = payload.len / stride;
    if (count > max_samples or count > std.math.maxInt(usize) / 4) return error.TooManySamples;
    const data = try a.alloc(f32, count);
    errdefer a.free(data);
    for (data, 0..) |*sample, i| {
        const p = payload[i * stride ..];
        sample.* = switch (bits) {
            8 => (@as(f32, @floatFromInt(p[0])) - 128) / 128,
            16 => @as(f32, @floatFromInt(read(i16, p))) / 32768,
            24 => @as(f32, @floatFromInt(read(i24, p))) / 8388608,
            32 => if (encoding == 3) @bitCast(read(u32, p)) else @as(f32, @floatFromInt(read(i32, p))) / 2147483648,
            else => unreachable,
        };
        if (!std.math.isFinite(sample.*)) return error.InvalidSample;
    }
    return .{ .samples = data, .hz = hz, .channels = @intCast(channels) };
}

/// Export mixed frames as conventional 16-bit stereo PCM.
pub fn encode(a: Allocator, frames: []const audio.Frame) ![]u8 {
    if (frames.len == 0 or frames.len > (@min(std.math.maxInt(u32), std.math.maxInt(usize)) - 44) / 4) return error.InvalidLength;
    const bytes = try a.alloc(u8, 44 + frames.len * 4);
    errdefer a.free(bytes);
    @memcpy(bytes[0..4], "RIFF");
    std.mem.writeInt(u32, bytes[4..8], @intCast(bytes.len - 8), .little);
    @memcpy(bytes[8..16], "WAVEfmt ");
    std.mem.writeInt(u32, bytes[16..20], 16, .little);
    std.mem.writeInt(u16, bytes[20..22], 1, .little);
    std.mem.writeInt(u16, bytes[22..24], 2, .little);
    std.mem.writeInt(u32, bytes[24..28], audio.rate, .little);
    std.mem.writeInt(u32, bytes[28..32], 4 * audio.rate, .little);
    std.mem.writeInt(u16, bytes[32..34], 4, .little);
    std.mem.writeInt(u16, bytes[34..36], 16, .little);
    @memcpy(bytes[36..40], "data");
    std.mem.writeInt(u32, bytes[40..44], @intCast(bytes.len - 44), .little);
    for (frames, 0..) |frame, i| {
        inline for (.{ frame.left, frame.right }, 0..) |s, channel| {
            if (!std.math.isFinite(s)) return error.InvalidSample;
            const value = std.math.clamp(@round(s * 32768), -32768, 32767);
            std.mem.writeInt(i16, bytes[44 + i * 4 + channel * 2 ..][0..2], @intFromFloat(value), .little);
        }
    }
    return bytes;
}

test "stereo export and import, bounds, every truncation and malformed chunk lengths" {
    const a = t.allocator;
    const bytes = try encode(a, &.{ .{ .left = 0.5, .right = -1 }, .{ .left = 2, .right = -2 } });
    defer a.free(bytes);
    var sound = try decode(a, bytes, 4);
    defer sound.deinit(a);
    try t.expectEqual(2, try sound.clip().frames());
    try t.expectEqual(48000, sound.hz);
    try t.expectEqualSlices(f32, &.{ 0.5, -1, 32767.0 / 32768.0, -1 }, sound.samples);
    try t.expectError(error.TooManySamples, decode(a, bytes, 3));
    for (0..bytes.len) |n| {
        if (decode(a, bytes[0..n], 8)) |s| {
            a.free(s.samples);
            return error.ExpectedTruncation;
        } else |_| {}
    }
    @memset(bytes[40..44], 255);
    try t.expectError(error.Truncated, decode(a, bytes, 4));
    try t.expectError(error.InvalidSample, encode(a, &.{.{ .left = std.math.nan(f32) }}));
}

test "unsigned PCM, signed 24-bit, ancillary padding and invalid float samples" {
    const a = t.allocator;
    const bytes = try encode(a, &.{.{}});
    defer a.free(bytes);
    bytes[22] = 1;
    bytes[34] = 8;
    bytes[32] = 1;
    bytes[40] = 3;
    std.mem.writeInt(u32, bytes[28..32], 48000, .little);
    @memcpy(bytes[44..48], &[_]u8{ 0, 128, 255, 0 });
    var small = try decode(a, bytes, 3);
    defer small.deinit(a);
    try t.expectEqualSlices(f32, &.{ -1, 0, 127.0 / 128.0 }, small.samples);
    bytes[34] = 24;
    bytes[32] = 3;
    std.mem.writeInt(u32, bytes[28..32], 144000, .little);
    @memcpy(bytes[44..48], &[_]u8{ 0, 0, 128, 0 });
    var extended: [58]u8 = undefined;
    @memcpy(extended[0..12], bytes[0..12]);
    @memcpy(extended[12..22], "JUNK\x01\x00\x00\x00x\x00");
    @memcpy(extended[22..], bytes[12..]);
    extended[4] += 10;
    var high = try decode(a, &extended, 1);
    defer high.deinit(a);
    try t.expectEqual(-1, high.samples[0]);
    bytes[34] = 32;
    bytes[32] = 4;
    bytes[40] = 4;
    bytes[20] = 3;
    std.mem.writeInt(u32, bytes[28..32], 192000, .little);
    @memset(bytes[44..48], 255);
    try t.expectError(error.InvalidSample, decode(a, bytes, 1));
}
