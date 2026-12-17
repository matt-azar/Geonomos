//! A positional voice manager for the existing stereo mixer. All clips are
//! borrowed. Submit frames and render on one thread or under a device lock.
const std = @import("std");
const audio = @import("audio.zig");
const V = @import("geometry.zig").Vec3;
const t = std.testing;

pub const Listener = struct {
    position: V = .init(0, 0, 0),
    right: V = .init(1, 0, 0),
    pub fn level(self: Listener, source: Source) !audio.Level {
        if (!self.position.finite() or !self.right.finite() or @abs(self.right.dot(self.right) - 1) > 0.001 or
            !(source.gain >= 0 and source.gain <= 4)) return error.InvalidSound;
        const p = source.position orelse return .{ .gain = source.gain };
        const d = p.minus(self.position);
        const distance = d.length();
        if (!std.math.isFinite(distance) or !std.math.isFinite(source.reach) or source.reach <= 0) return error.InvalidSound;
        if (distance >= source.reach) return .{ .gain = 0 };
        if (distance < 0.001) return .{ .gain = source.gain };
        return .{ .gain = source.gain * @min(1, source.reach * 0.12 / distance) * (1 - distance / source.reach), .equal_power = true, .pan = std.math.clamp(d.dot(self.right) / distance, -1, 1) };
    }
};
pub const Source = struct {
    position: ?V = null,
    reach: f32 = 30,
    gain: f32 = 1,
    priority: u8 = 0,
};
pub const Emitter = struct { key: u64, source: Source, clip: audio.Clip };
const Playing = struct { id: audio.Id, source: Source, key: u64 = 0, clip: audio.Clip };
const slots = audio.Mixer.capacity;
pub const Stage = struct {
    mixer: audio.Mixer = .{},
    listener: Listener = .{},
    // Six persistent local loops and three independent speech channels
    // leave the remaining pool for prioritized one-shot effects.
    loops: [6]?Playing = @splat(null),
    speech: [3]?Playing = @splat(null),
    effects: [slots - 9]?Playing = @splat(null),

    fn start(self: *Stage, clip: audio.Clip, source: Source, loop: bool) !Playing {
        const id = try self.mixer.play(clip, .{ .level = try self.listener.level(source), .loop = loop });
        return .{ .id = id, .source = source, .clip = clip };
    }
    fn replace(self: *Stage, dest: *?Playing, clip: audio.Clip, source: Source) !void {
        _ = try clip.frames();
        _ = try self.listener.level(source);
        if (self.mixer.serial == std.math.maxInt(u64)) return error.HandleExhausted;
        if (dest.*) |v| _ = self.mixer.stop(v.id);
        dest.* = try self.start(clip, source, false);
    }
    pub fn say(self: *Stage, channel: usize, clip: audio.Clip, source: Source) !void {
        if (channel >= self.speech.len) return error.InvalidChannel;
        try self.replace(&self.speech[channel], clip, source);
    }
    pub fn speaking(self: *const Stage, channel: usize) bool {
        if (channel >= self.speech.len) return false;
        const v = self.speech[channel] orelse return false;
        return self.mixer.active(v.id);
    }
    fn score(listener: Listener, s: Source) !f32 {
        const l = try listener.level(s);
        return if (l.gain == 0) -1 else @as(f32, @floatFromInt(s.priority)) * 5 + l.gain;
    }
    /// Returns false when inaudible or below the current voice cutoff.
    pub fn effect(self: *Stage, clip: audio.Clip, source: Source) !bool {
        const rank = try score(self.listener, source);
        if (rank < 0) return false;
        var index: usize = 0;
        var lowest = std.math.inf(f32);
        for (self.effects, 0..) |slot, i| {
            if (slot == null or !self.mixer.active(slot.?.id)) {
                index = i;
                break;
            }
            const r = try score(self.listener, slot.?.source);
            if (r < lowest) {
                index = i;
                lowest = r;
            }
        } else if (rank <= lowest) return false;
        try self.replace(&self.effects[index], clip, source);
        return true;
    }

    /// Submit the complete set each frame. Stable keys retain phase through
    /// changes of rank. A key may change clips, which restarts that loop.
    pub fn update(self: *Stage, listener: Listener, emitters: []const Emitter, ramp: u32) !void {
        _ = try listener.level(.{});
        const Candidate = struct { e: Emitter, rank: f32 };
        var picked: [6]Candidate = undefined;
        var n: usize = 0;
        for (emitters) |e| {
            _ = try e.clip.frames();
            const rank = try score(listener, e.source);
            if (rank < 0) continue;
            var j: usize = 0;
            while (j < n and (picked[j].rank > rank or (picked[j].rank == rank and picked[j].e.key < e.key))) j += 1;
            if (j == picked.len) continue;
            for (picked[0..n]) |prior| if (prior.e.key == e.key) return error.DuplicateEmitter;
            n = @min(picked.len, n + 1);
            var k = n - 1;
            while (k > j) : (k -= 1) picked[k] = picked[k - 1];
            picked[j] = .{ .rank = rank, .e = e };
        }
        if (std.math.maxInt(u64) - self.mixer.serial < n) return error.HandleExhausted;
        self.listener = listener;
        var used: [6]bool = @splat(false);
        for (&self.loops) |*slot| {
            const v = slot.* orelse continue;
            for (picked[0..n], 0..) |row, i| {
                const e = row.e;
                if (v.key == e.key and std.meta.eql(v.clip, e.clip)) {
                    slot.*.?.source = e.source;
                    used[i] = true;
                    break;
                }
            } else {
                _ = self.mixer.stop(v.id);
                slot.* = null;
            }
        }
        inline for (.{ &self.loops, &self.effects, &self.speech }) |list| {
            for (list) |*slot| {
                const v = slot.* orelse continue;
                if (!self.mixer.active(v.id)) {
                    slot.* = null;
                    continue;
                }
                try self.mixer.set(v.id, try listener.level(v.source), ramp);
            }
        }
        for (picked[0..n], 0..) |row, i| {
            if (used[i]) continue;
            for (&self.loops) |*slot| {
                if (slot.* != null) continue;
                slot.* = try self.start(row.e.clip, row.e.source, true);
                slot.*.?.key = row.e.key;
                break;
            }
        }
    }
    pub fn render(self: *Stage, out: []audio.Frame) void {
        self.mixer.render(out);
    }
};
const tone = audio.Clip{ .samples = &.{ 0.1, 0.2, 0.3 } };
test "spatial attenuation, hard pan, stable loop identities and silence" {
    var m = Stage{};
    var sources = [_]Emitter{ .{ .key = 1, .clip = tone, .source = .{ .position = .init(1, 0, 0), .reach = 10 } }, .{ .key = 2, .clip = tone, .source = .{ .gain = 0.01 } } };
    try m.update(.{}, &sources, 0);
    const id = m.loops[0].?.id;
    var out: [1]audio.Frame = undefined;
    m.render(&out);
    try t.expectApproxEqAbs(0.09 * @sqrt(2.0) + 0.001, out[0].right, 0.0001);
    sources[1].source.priority = 1;
    try m.update(.{ .right = .init(-1, 0, 0) }, &sources, 0);
    m.render(&out);
    try t.expectEqual(id, m.loops[0].?.id);
    try t.expectApproxEqAbs(0.18 * @sqrt(2.0) + 0.002, out[0].left, 0.0001);
    try m.update(.{}, &.{}, 10);
    try t.expect(!m.mixer.active(id));
    try t.expect(!try m.effect(tone, .{ .position = .init(0, 0, 30) }));
}
test "speech reservations, effect eviction and invalid replacement" {
    var m = Stage{};
    try m.say(0, tone, .{});
    try t.expectError(error.InvalidClip, m.say(0, .{ .samples = &.{} }, .{}));
    for (0..m.effects.len) |_| try t.expect(try m.effect(tone, .{ .priority = 2 }));
    try t.expect(!try m.effect(tone, .{}));
    try t.expect(try m.effect(tone, .{ .priority = 3 }));
    try t.expect(m.speaking(0));
    var frames: [4]audio.Frame = undefined;
    m.render(&frames);
    try t.expect(!m.speaking(0));
}
