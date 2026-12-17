//! Optional playback. Only this module crosses the SDL audio thread
//! boundary. It never borrows the world, renderer or OS event loop.
const std = @import("std");
const builtin = @import("builtin");
const audio = @import("geonomos").audio;
const Window = @import("window.zig").Window;
const sdl = @import("sdl.zig");
const sound = @import("geonomos").sound;
const subsystem = 0x10;

const Output = struct {
    mixer: audio.Mixer = .{},
    stage: sound.Stage = .{},
    frames: u64 = 0,

    fn fill(user: ?*anyopaque, bytes: [*]u8, length: c_int) callconv(.c) void {
        if (length <= 0) return;
        const raw = bytes[0..@as(usize, @intCast(length))];
        if (user == null or raw.len % @sizeOf(audio.Frame) != 0 or @intFromPtr(bytes) % @alignOf(audio.Frame) != 0) {
            @memset(raw, 0);
            return;
        }
        const output: *Output = @ptrCast(@alignCast(user.?));
        const frames: []audio.Frame = @alignCast(std.mem.bytesAsSlice(audio.Frame, raw));
        @memset(frames, .{});
        output.mixer.accumulate(frames);
        output.stage.mixer.accumulate(frames);
        audio.Mixer.limit(frames);
        output.frames +|= frames.len;
    }
};

pub const AudioDevice = struct {
    a: std.mem.Allocator,
    api: sdl.Api,
    id: u32,
    output: *Output,

    /// Opens paused. Queue clips before calling pause(false). Close the
    /// device before freeing borrowed clips or destroying the window.
    pub fn open(a: std.mem.Allocator, win: *const Window) !AudioDevice {
        const api = win.backend.api;
        if (api.InitSubSystem(subsystem) != 0) return error.AudioUnavailable;
        errdefer api.QuitSubSystem(subsystem);
        const output = try a.create(Output);
        errdefer a.destroy(output);
        output.* = .{};
        const spec = sdl.AudioSpec{
            .frequency = audio.rate,
            .format = if (builtin.cpu.arch.endian() == .little) 0x8120 else 0x9120,
            .channels = 2,
            .samples = 512,
            .callback = Output.fill,
            .userdata = output,
        };
        const id = api.OpenAudioDevice(null, 0, &spec, null, 0);
        if (id == 0) return error.AudioUnavailable;
        return .{ .a = a, .api = api, .id = id, .output = output };
    }

    pub fn deinit(self: *AudioDevice) void {
        // SDL waits for an in-progress callback to finish before returning.
        self.api.CloseAudioDevice(self.id);
        self.a.destroy(self.output);
        self.api.QuitSubSystem(subsystem);
        self.* = undefined;
    }

    pub fn pause(self: *const AudioDevice, paused: bool) void {
        self.api.PauseAudioDevice(self.id, @intFromBool(paused));
    }

    pub fn play(self: *AudioDevice, clip: audio.Clip, options: audio.Options) !audio.Id {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        return self.output.mixer.play(clip, options);
    }

    pub fn stop(self: *AudioDevice, id: audio.Id) bool {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        return self.output.mixer.stop(id);
    }

    pub fn active(self: *AudioDevice, id: audio.Id) bool {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        return self.output.mixer.active(id);
    }

    pub fn set(self: *AudioDevice, id: audio.Id, level: audio.Level, frames: u32) !void {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        return self.output.mixer.set(id, level, frames);
    }

    pub fn spatial(self: *AudioDevice, listener: sound.Listener, emitters: []const sound.Emitter, ramp: u32) !void {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        try self.output.stage.update(listener, emitters, ramp);
    }
    pub fn effect(self: *AudioDevice, clip: audio.Clip, source: sound.Source) !bool {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        return self.output.stage.effect(clip, source);
    }
    pub fn say(self: *AudioDevice, channel: usize, clip: audio.Clip, source: sound.Source) !void {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        try self.output.stage.say(channel, clip, source);
    }

    pub fn renderedFrames(self: *const AudioDevice) u64 {
        self.api.LockAudioDevice(self.id);
        defer self.api.UnlockAudioDevice(self.id);
        return self.output.frames;
    }
};

test "audio callback writes exactly its stereo buffer and silences malformed output requests" {
    const t = std.testing;
    var out = Output{};
    var data: [4]audio.Frame = @splat(.{ .left = 1, .right = 1 });
    _ = try out.mixer.play(.{ .samples = &.{ 0.25, -0.5 } }, .{});
    const bytes = std.mem.asBytes(&data);
    Output.fill(&out, bytes, 3 * @sizeOf(audio.Frame));
    try t.expectEqual(3, out.frames);
    try t.expectEqual(0.25, data[0].left);
    try t.expectEqual(-0.5, data[1].right);
    try t.expectEqual(0, data[2].left);
    try t.expectEqual(1, data[3].left);
    Output.fill(&out, bytes, 9);
    try t.expectEqualSlices(u8, &@as([9]u8, @splat(0)), bytes[0..9]);
    try t.expectEqual(3, out.frames);
}

test "ordinary clips and positional speech sum before clipping" {
    var out = Output{};
    _ = try out.mixer.play(.{ .samples = &.{0.75} }, .{});
    _ = try out.mixer.play(.{ .samples = &.{0.75} }, .{});
    try out.stage.say(0, .{ .samples = &.{-1} }, .{});
    var data: [1]audio.Frame = undefined;
    Output.fill(&out, std.mem.asBytes(&data), @sizeOf(audio.Frame));
    try std.testing.expectEqual(0.5, data[0].left);
}
