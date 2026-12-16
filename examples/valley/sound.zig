//! Original generated sounds for the reserve. The mixer knows nothing
//! about gameplay. All clips are generated before starting the device.
const std = @import("std");
const geo = @import("geonomos");
const desk = @import("geonomos_desktop");
const client = @import("client.zig");
const audio = geo.audio;
const rate = audio.rate;
const Cue = client.Cue;

fn silent(a: std.mem.Allocator, millis: usize) ![]f32 {
    const samples = try a.alloc(f32, millis * (rate / 1000));
    @memset(samples, 0);
    return samples;
}

fn f(value: anytype) f32 {
    return @floatFromInt(value);
}

fn tone(samples: []f32, start: usize, millis: usize, low: f32, high: f32, volume: f32) void {
    const first = start * (rate / 1000);
    const count = millis * (rate / 1000);
    var phase: f32 = 0;
    for (samples[first..][0..count], 0..) |*sample, i| {
        const t = f(i) / f(count);
        const envelope = @min(1, t * 24) * @exp(-5.3 * t) * @min(1, (1 - t) * 12);
        const wave = @sin(phase) + 0.14 * @sin(2.02 * phase) + 0.045 * @sin(3.08 * phase);
        sample.* += wave * volume * envelope;
        phase += 2 * std.math.pi * (low + (high - low) * t) / rate;
    }
}

fn river(a: std.mem.Allocator) !audio.Clip {
    const data = try silent(a, 4300);
    var stream = geo.rng.at(73, 0, 0, 0x526976);
    var broad: f32 = 0;
    var deep: f32 = 0;
    var floor: f32 = 0;
    for (data, 0..) |*sample, i| {
        const white: f32 = @floatCast(stream.range(-1, 1));
        broad += (white - broad) * 0.19;
        deep += (white - deep) * 0.045;
        floor += (white - floor) * 0.006;
        const time = f(i) / rate;
        sample.* = (broad * 0.43 + (deep - floor) * 1.7) * (0.73 + 0.12 * @sin(time * 3.7) + 0.07 * @sin(time * 8.3));
    }
    // Crossfade tail into head while retaining continuous noise at the wrap.
    const tail = data[4 * rate ..];
    for (tail, 0..) |v, i| {
        const u = f(i) / f(tail.len);
        data[i] = v * @sqrt(1 - u) + data[i] * @sqrt(u);
    }
    return .{ .samples = data[0 .. 4 * rate] };
}

pub const Bank = struct {
    arena: std.heap.ArenaAllocator,
    water: audio.Clip,
    bird: audio.Clip,
    cues: [@typeInfo(Cue).@"enum".field_names.len]audio.Clip,

    pub fn init(backing: std.mem.Allocator) !Bank {
        var arena = std.heap.ArenaAllocator.init(backing);
        errdefer arena.deinit();
        const a = arena.allocator();
        const water = try river(a);
        const bird = try silent(a, 525);
        tone(bird, 0, 143, 1720, 2430, 0.11);
        tone(bird, 144, 149, 1990, 2714, 0.10);
        tone(bird, 315, 210, 2200, 1760, 0.08);
        var clips: [@typeInfo(Cue).@"enum".field_names.len]audio.Clip = undefined;
        for (&clips, std.meta.tags(Cue)) |*clip, which| {
            const samples = try silent(a, switch (which) {
                .select => 85,
                .build => 290,
                .undo => 250,
                .error_note => 160,
                .success => 520,
                .visit => 390,
            });
            switch (which) {
                .select => tone(samples, 0, 85, 630, 485, 0.21),
                .build => {
                    tone(samples, 0, 139, 443, 222, 0.38);
                    tone(samples, 71, 219, 695, 610, 0.26);
                    var stream = geo.rng.at(73, 0, 0, 0x486974);
                    var noise: f32 = 0;
                    for (samples[0 .. rate / 10], 0..) |*sample, i| {
                        const white: f32 = @floatCast(stream.range(-1, 1));
                        noise += (white - noise) * 0.23;
                        sample.* += noise * @min(1, f(i) / 90) * @exp(-f(i) / 570);
                    }
                },
                .undo => {
                    tone(samples, 0, 105, 610, 425, 0.20);
                    tone(samples, 66, 184, 456, 316, 0.24);
                },
                .error_note => tone(samples, 0, 160, 181, 117, 0.27),
                .success => {
                    tone(samples, 0, 281, 523, 523, 0.24);
                    tone(samples, 89, 292, 659, 659, 0.23);
                    tone(samples, 190, 330, 784, 784, 0.25);
                },
                .visit => {
                    tone(samples, 0, 270, 1047, 1047, 0.095);
                    tone(samples, 80, 310, 1319, 1319, 0.083);
                },
            }
            clip.* = .{ .samples = samples };
        }
        return .{ .arena = arena, .water = water, .bird = .{ .samples = bird }, .cues = clips };
    }

    pub fn cue(self: *const Bank, name: Cue) audio.Clip {
        return self.cues[@backingInt(name)];
    }
    pub fn deinit(self: *Bank) void {
        self.arena.deinit();
        self.* = undefined;
    }
};

pub const Sound = struct {
    bank: Bank,
    device: desk.AudioDevice,
    stream: audio.Id,
    bird_at: u64 = 2 * rate,
    call: u64 = 0,

    pub fn init(a: std.mem.Allocator, win: *const desk.Window) !Sound {
        var output = try desk.AudioDevice.open(a, win);
        errdefer output.deinit();
        var bank = try Bank.init(a);
        errdefer bank.deinit();
        const stream = try output.play(bank.water, .{ .loop = true, .level = .{ .gain = 0 } });
        return .{ .device = output, .bank = bank, .stream = stream };
    }
    pub fn deinit(self: *Sound) void {
        self.device.deinit();
        self.bank.deinit();
        self.* = undefined;
    }
    pub fn emit(self: *Sound, state: *client.Client) void {
        const orbit = state.orbit;
        const pan = @cos(orbit.yaw) * std.math.clamp((18 - orbit.center.x) / 8, -0.9, 0.9);
        const volume = if (state.modal != .none) @as(f32, 0.055) else 0.21 / (1 + 0.017 * (18 - orbit.center.x) * (18 - orbit.center.x));
        self.device.set(self.stream, .{ .pan = pan, .gain = volume }, rate / 7) catch {};
        if (state.cue) |cue| {
            const pos = std.math.clamp(2 * state.pointer.x / f(state.size.width) - 1, -0.85, 0.85);
            _ = self.device.play(self.bank.cue(cue), .{ .level = .{ .pan = if (cue == .build) pos else 0 } }) catch {};
        }
        const played = self.device.renderedFrames();
        if (played >= self.bird_at and state.modal == .none and !state.game().world.clock.paused) {
            var stream = geo.rng.at(73, self.call, 0, 0x43686d);
            _ = self.device.play(self.bank.bird, .{
                .level = .{ .pan = @floatCast(stream.range(-0.85, 0.85)) },
                .speed = @floatCast(stream.range(0.92, 1.16)),
            }) catch {};
            self.bird_at = played +| ((4 + stream.below(10)) * rate);
            self.call +%= 1;
        }
    }
};

test "every original cue has a non-silent finite peak and the stream crossfades" {
    const t = std.testing;
    var bank = try Bank.init(t.allocator);
    defer bank.deinit();
    for (bank.cues ++ [_]audio.Clip{ bank.water, bank.bird }) |clip| {
        var peak: f32 = 0;
        for (clip.samples) |v| {
            try t.expect(std.math.isFinite(v));
            peak = @max(peak, @abs(v));
        }
        try t.expect(peak > 0.04 and peak <= 1);
    }
    const r = bank.water.samples;
    try t.expect(@abs(r[0] - r[r.len - 1]) < 0.3);
}
