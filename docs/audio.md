# Audio and playback

Use `geonomos.audio` to mix in memory. Use `geonomos_desktop.AudioDevice` only when a native application needs speakers. Audio can be unavailable without changing simulation decisions. The reserve starts muted and opens a device on demand. The original [river, birds and construction effects](../examples/valley/sound.zig) use their own random streams.

## Play a clip

Given an allocator `a`, a live `window` and a WAV file in `bytes`, start playback before entering the main loop.

```zig
const geo = @import("geonomos");
const desktop = @import("geonomos_desktop");

var sound = try geo.audio.wav.decode(a, bytes, 960_000);
defer sound.deinit(a);
var device = try desktop.AudioDevice.open(a, &window);
defer device.deinit();
const id = try device.play(sound.clip(), .{
    .level = .{ .gain = 0.4, .pan = -0.2 },
    .loop = true,
});
device.pause(false);
try device.set(id, .{ .gain = 0.2, .pan = 0.3 }, geo.audio.rate / 2);
```

The clip borrows immutable PCM samples. Close the device **before** freeing them or destroying the window. `device.stop(id)` releases a sound immediately. `device.active(id)` checks whether it is still playing. Device methods serialize changes against the audio callback. Keep the callback independent of the game thread. The backend fills stereo buffers without allocating, performing file I/O or reading live world data.

The WAV loader accepts little-endian RIFF, one or two channels, and rates from 8 through 192 kHz. Supported encodings are unsigned 8-bit PCM, signed 16/24/32-bit PCM and IEEE 32-bit float. The last argument bounds the number of individual samples, counting both channels. 960,000 is ten seconds of stereo at 48 kHz. Limit file bytes separately before reading from disk. Compressed files and WAVE_FORMAT_EXTENSIBLE are unsupported.

## Mix without a device

`audio.Mixer{}` has the same `play`, `set`, `stop` and `active` operations. The caller owns synchronization. A clip can also be constructed directly from interleaved floating-point samples.

```zig
var mixer = geo.audio.Mixer{};
_ = try mixer.play(.{ .samples = &.{ 0.0, 0.25, 0.0, -0.25 }, .hz = 24_000 }, .{});
var output: [256]geo.audio.Frame = undefined;
mixer.render(&output);
const wav = try geo.audio.wav.encode(a, &output);
defer a.free(wav);
```

- The output is always stereo at 48 kHz. `render` replaces every output frame. `wav.encode` produces signed 16-bit stereo PCM.
- `delay` and gain ramp lengths are output frames. `speed` ranges from 0.125 to 8 and affects pitch and duration together. The mixer uses linear interpolation and a fixed-point cursor. For high quality downsampling, prepare clips at the output rate.
- Gain ranges from 0 to 4 and pan from −1 to 1. Center preserves both channels. Endpoints silence the opposite channel. The final mix clamps to [−1, 1].
- The 33rd concurrent voice fails with `NoFreeVoices`. Decide in the game which sound to drop. A stale handle cannot stop a later voice using the same slot.

`zig build test` checks buffering, data bounds, clipping, loop points and handle lifetimes. `zig build check-desktop` exercises the actual callback, pausing and toggling over an open menu using SDL's dummy device. Listening quality still needs evaluation on the target audio hardware.

## Spatial sound

Use `geo.sound.Stage.update(listener, emitters, ramp_frames)` with the complete set of active loop emitters each frame. Supply a unit right vector for the listener, a positive reach for positioned sources and a stable key per loop. Keeping the same key and clip preserves playback position while the listener moves. A null position plays a centered sound without distance attenuation.

Six loops and up to 23 one-shot effects compete within their own groups by priority and audible gain. `effect` returns false for a sound that misses the cutoff. `say` replaces the voice on one of three independent speech channels. Keep clip samples alive and immutable until playback ends.

On desktop use `AudioDevice.spatial`, `effect` and `say` to synchronize with the audio callback. For offline rendering, call `Stage.render` on the same thread as updates.
