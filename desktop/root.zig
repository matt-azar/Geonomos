//! Standalone Geonomos desktop runtime. Use this module from a graphical
//! program alongside 'geonomos'. Headless tools import only the simulation.
const std = @import("std");
const window = @import("window.zig");
pub const Window = window.Window;
pub const Options = window.Options;
pub const Size = window.Size;
pub const Key = window.Key;
pub const Event = window.Event;
pub const Button = window.Button;
pub const Point = window.Point;
pub const Renderer = @import("renderer.zig").Renderer;
pub const Orbit = @import("orbit.zig").Orbit;
pub const AudioDevice = @import("device.zig").AudioDevice;
pub const capture = @import("capture.zig").capture;
pub const ui = @import("ui.zig");

pub const Loop = struct {
    /// Limit frame rate when swap synchronization is unavailable. Zero
    /// disables the limit. The simulation frequency is independent.
    max_fps: u16 = 120,
    suspend_on_blur: bool = true,
    focused: bool = true,
    reset_timer: bool = true,
    previous: u64 = 0,

    /// The app handles events, elapsed nanoseconds and drawing. Return false
    /// from event() to end the loop. Only the active window owns the GL context.
    pub fn run(self: *Loop, win: *Window, app: anytype) !void {
        while (true) {
            while (win.poll()) |event| {
                if (event == .focused) {
                    self.focused = event.focused;
                    self.reset_timer = true;
                }
                if (!try app.event(win, event)) return;
            }
            const size = win.size();
            const drawable = win.drawable();
            if ((self.suspend_on_blur and !self.focused) or win.minimized() or !size.valid() or !drawable.valid()) {
                self.reset_timer = true;
                win.delay(30);
                continue;
            }
            const start = win.ticks();
            const ns = if (self.reset_timer) 0 else win.elapsedNs(self.previous, start);
            self.previous = start;
            self.reset_timer = false;
            try app.update(ns);
            try app.draw(size, drawable);
            win.present();
            if (!win.vsync and self.max_fps != 0) {
                const budget = std.time.ns_per_s / @as(u64, self.max_fps);
                const left = budget -| win.elapsedNs(start, win.ticks());
                if (left >= std.time.ns_per_ms) win.delay(@intCast(left / std.time.ns_per_ms));
            }
        }
    }
};

test {
    _ = @import("sdl.zig");
    _ = window;
    _ = Renderer;
    _ = Orbit;
    _ = AudioDevice;
    _ = ui;
}
