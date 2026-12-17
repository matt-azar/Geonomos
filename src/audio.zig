//! Allocation-free stereo mixer. Clips borrow interleaved mono or stereo
//! samples. Keep them immutable and alive until all their voices finish.
const std = @import("std");
const t = std.testing;
pub const wav = @import("wav.zig");
pub const rate = 48_000;
pub const Frame = extern struct { left: f32 = 0, right: f32 = 0 };
pub const Clip = struct {
    samples: []const f32,
    hz: u32 = rate,
    channels: u8 = 1,

    pub fn frames(self: Clip) !u32 {
        if ((self.channels != 1 and self.channels != 2) or self.hz < 8_000 or self.hz > 192_000 or
            self.samples.len == 0 or self.samples.len % self.channels != 0) return error.InvalidClip;
        return std.math.cast(u32, self.samples.len / self.channels) orelse error.ClipTooLarge;
    }

    fn sample(self: Clip, i: usize) Frame {
        const base = i * self.channels;
        const l = finiteSample(self.samples[base]);
        return .{ .left = l, .right = if (self.channels == 1) l else finiteSample(self.samples[base + 1]) };
    }
};
fn finiteSample(x: f32) f32 {
    return if (std.math.isFinite(x)) std.math.clamp(x, -1, 1) else 0;
}

pub const Level = struct {
    gain: f32 = 1,
    /// -1 is hard left, +1 hard right. Center preserves both channels.
    pan: f32 = 0,

    /// Boost the near side to maintain energy as a mono source moves.
    equal_power: bool = false,

    pub fn channels(self: Level) !Frame {
        if (!(self.gain >= 0 and self.gain <= 4 and self.pan >= -1 and self.pan <= 1)) return error.InvalidLevel;
        const ceiling: f32 = if (self.equal_power) 2 else 1;
        return .{ .left = self.gain * @sqrt(@min(ceiling, 1 - self.pan)), .right = self.gain * @sqrt(@min(ceiling, 1 + self.pan)) };
    }
};
pub const Options = struct {
    level: Level = .{},
    speed: f32 = 1,
    loop: bool = false,
    /// Output frames of silence before playback starts.
    delay: u32 = 0,
};

pub const Id = enum(u64) { _ };
const unit: u64 = 1 << 32;
const Voice = struct {
    id: Id,
    clip: Clip,
    length: u64,
    phase: u64 = 0,
    step: u64,
    delay: u32,
    loop: bool,
    gains: Frame,
    target: Frame,
    ramp: u32 = 0,

    fn next(self: *Voice, dest: *Frame) bool {
        if (self.delay > 0) {
            self.delay -= 1;
            return true;
        }
        const i: usize = @intCast(self.phase >> 32);
        const j = if (i + 1 < self.length >> 32) i + 1 else if (self.loop) 0 else i;
        const a = self.clip.sample(i);
        const b = self.clip.sample(j);
        const weight = @as(f32, @floatFromInt(@as(u32, @truncate(self.phase)))) / unit;
        if (self.ramp != 0) {
            const remaining: f32 = @floatFromInt(self.ramp);
            self.gains.left += (self.target.left - self.gains.left) / remaining;
            self.gains.right += (self.target.right - self.gains.right) / remaining;
            self.ramp -= 1;
        }
        dest.left += (a.left + (b.left - a.left) * weight) * self.gains.left;
        dest.right += (a.right + (b.right - a.right) * weight) * self.gains.right;
        const rest = self.length - self.phase;
        if (self.step >= rest) {
            if (!self.loop) return false;
            self.phase = (self.step - rest) % self.length;
        } else self.phase += self.step;
        return true;
    }
};

/// Fixed number of simultaneous voices. A failed play never evicts a live
/// sound. Voice handles are unique for the lifetime of this mixer.
pub const Mixer = struct {
    pub const capacity = 32;
    voices: [capacity]?Voice = @splat(null),
    serial: u64 = 0,

    pub fn play(self: *Mixer, clip: Clip, options: Options) !Id {
        const frames = try clip.frames();
        const gains = try options.level.channels();
        if (!(options.speed >= 0.125 and options.speed <= 8)) return error.InvalidSpeed;
        const step = @as(f64, @floatFromInt(clip.hz)) * options.speed * unit / rate;
        for (&self.voices) |*slot| {
            if (slot.* != null) continue;
            if (self.serial == std.math.maxInt(u64)) return error.HandleExhausted;
            self.serial += 1;
            const id: Id = @fromBackingInt(@intCast(self.serial));
            slot.* = .{ .id = id, .clip = clip, .length = @as(u64, frames) * unit, .step = @intFromFloat(@round(step)), .delay = options.delay, .loop = options.loop, .gains = gains, .target = gains };
            return id;
        }
        return error.NoFreeVoices;
    }

    pub fn active(self: *const Mixer, id: Id) bool {
        for (self.voices) |slot| if (slot != null and slot.?.id == id) return true;
        return false;
    }

    pub fn stop(self: *Mixer, id: Id) bool {
        for (&self.voices) |*slot| {
            if (slot.* == null or slot.*.?.id != id) continue;
            slot.* = null;
            return true;
        }
        return false;
    }

    /// Smoothly approach the new gain and stereo balance. Zero frames
    /// applies immediately. A stale handle cannot retarget a later sound.
    pub fn set(self: *Mixer, id: Id, level: Level, frames: u32) !void {
        const gains = try level.channels();
        for (&self.voices) |*slot| {
            const v = if (slot.*) |*v| v else continue;
            if (v.id != id) continue;
            v.target = gains;
            v.ramp = frames;
            if (frames == 0) v.gains = gains;
            return;
        }
        return error.VoiceEnded;
    }

    /// Replace the entire output in stable voice-slot order and clip once
    /// after mixing. The same playback decisions produce the same sample
    /// stream for any partition of the output into callback buffers.
    pub fn render(self: *Mixer, out: []Frame) void {
        @memset(out, .{});
        self.accumulate(out);
        limit(out);
    }

    /// Mix into an initialized buffer. Call limit after the last bus.
    pub fn accumulate(self: *Mixer, out: []Frame) void {
        for (&self.voices) |*slot| {
            const v = if (slot.*) |*v| v else continue;
            for (out) |*frame| {
                if (!v.next(frame)) {
                    slot.* = null;
                    break;
                }
            }
        }
    }
    pub fn limit(out: []Frame) void {
        for (out) |*frame| {
            frame.left = std.math.clamp(frame.left, -1, 1);
            frame.right = std.math.clamp(frame.right, -1, 1);
        }
    }
};

test "delay, resampling, end, independent stereo channels and stale handles" {
    var m = Mixer{};
    const id = try m.play(.{ .hz = 24_000, .samples = &.{ 0, 1, 0 } }, .{ .delay = 2, .level = .{ .pan = -1 } });
    var out: [9]Frame = undefined;
    m.render(&out);
    for (out, [_]f32{ 0, 0, 0, 0.5, 1, 0.5, 0, 0, 0 }) |frame, left| {
        try t.expectEqual(left, frame.left);
        try t.expectEqual(0, frame.right);
    }
    try t.expect(!m.active(id));
    const stereo = try m.play(.{ .samples = &.{ 1, -1, 0.2, 0.6 }, .channels = 2 }, .{ .loop = true });
    try t.expectError(error.VoiceEnded, m.set(id, .{}, 0));
    try t.expect(!m.stop(id));
    m.render(&out);
    for (out, 0..) |frame, i| {
        try t.expectEqual(@as(f32, if (i % 2 == 0) 1 else 0.2), frame.left);
        try t.expectEqual(@as(f32, if (i % 2 == 0) -1 else 0.6), frame.right);
    }
    try t.expect(m.stop(stereo));
    m.render(&out);
    for (out) |frame| try t.expectEqualDeep(Frame{}, frame);
}

test "mixing is independent of callback size, including loop boundaries and ramps" {
    var m = Mixer{};
    const id = try m.play(.{ .samples = &.{ 0.4, -0.9, 0.77, -0.5 }, .hz = 44_100 }, .{ .speed = 1.15, .loop = true });
    _ = try m.play(.{ .samples = &.{0.75}, .hz = 192_000 }, .{ .speed = 8, .delay = 19, .loop = true, .level = .{ .pan = 1 } });
    try m.set(id, .{ .gain = 0.6, .pan = 0.4 }, 83);
    var split = m;
    var a: [701]Frame = undefined;
    var b: [701]Frame = undefined;
    m.render(&a);
    var index: usize = 0;
    for ([_]usize{ 0, 1, 32, 50, 103, 7, 1, 500, 7 }) |n| {
        split.render(b[index..][0..n]);
        index += n;
    }
    try t.expectEqual(b.len, index);
    try t.expectEqualSlices(u8, std.mem.asBytes(&a), std.mem.asBytes(&b));
    try t.expectEqualDeep(m, split);
}

test "bounded mixer rejects malformed clips and bad controls before reserving a voice" {
    var m = Mixer{};
    const clip = Clip{ .samples = &.{ std.math.nan(f32), 1 } };
    try t.expectError(error.InvalidClip, m.play(.{ .samples = &.{1}, .channels = 2 }, .{}));
    try t.expectError(error.InvalidClip, m.play(.{ .samples = &.{}, .channels = 0 }, .{}));
    try t.expectError(error.InvalidSpeed, m.play(clip, .{ .speed = std.math.inf(f32) }));
    try t.expectError(error.InvalidLevel, m.play(clip, .{ .level = .{ .pan = std.math.nan(f32) } }));
    try t.expectEqual(0, m.serial);
    for (0..Mixer.capacity) |_| _ = try m.play(clip, .{});
    try t.expectError(error.NoFreeVoices, m.play(clip, .{}));
    var data: [2]Frame = undefined;
    m.render(&data);
    try t.expectEqual(0, data[0].left);
    try t.expectEqual(1, data[1].right);
    m.serial = std.math.maxInt(u64);
    try t.expectError(error.HandleExhausted, m.play(clip, .{}));
}
