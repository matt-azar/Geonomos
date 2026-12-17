//! Standalone Alder Reach client. Keep the app and platform resources
//! separate so we can drive the real window and renderer in an isolated test.
const std = @import("std");
const geo = @import("geonomos");
const desk = @import("geonomos_desktop");
const inspection = @import("inspection.zig");
const client = @import("client.zig");
const atlas = @import("atlas.zig");
const Sound = @import("sound.zig").Sound;
const Display = @import("display.zig").Display;
const Kind = @import("models.zig").Kind;
const Allocator = std.mem.Allocator;

const usage =
    \\alder-reach [--map] [--size 1280x800] [--load FILE | --replay FILE] [--ticks N] [--capture FILE]
    \\Open an interactive nature reserve. F1 opens the guide. F5 saves, F9 restores,
    \\F6 records, F10 replays, F11 toggles full screen and F12 captures a PNG.
    \\Use --capture for a single frame, optionally after N ticks. Minimum size 800x540.
    \\
;

const Options = struct {
    map: bool = false,
    width: u16 = 1280,
    height: u16 = 800,
    load: ?[]const u8 = null,
    replay: ?[]const u8 = null,
    capture: ?[]const u8 = null,
    ticks: u32 = 0,

    fn parse(args: []const [:0]const u8) !?Options {
        var opt = Options{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const name = args[i];
            if (std.mem.eql(u8, name, "--help")) return null;
            if (std.mem.eql(u8, name, "--map")) {
                opt.map = true;
                continue;
            }
            i += 1;
            if (i == args.len) return error.MissingArgument;
            const value = args[i];
            if (std.mem.eql(u8, name, "--size")) {
                const n = std.mem.findScalar(u8, value, 'x') orelse return error.InvalidSize;
                opt.width = try std.fmt.parseInt(u16, value[0..n], 10);
                opt.height = try std.fmt.parseInt(u16, value[n + 1 ..], 10);
            } else if (std.mem.eql(u8, name, "--load")) {
                opt.load = value;
            } else if (std.mem.eql(u8, name, "--replay")) {
                opt.replay = value;
            } else if (std.mem.eql(u8, name, "--capture")) {
                opt.capture = value;
                if (!std.mem.endsWith(u8, value, ".png")) return error.ExpectedPng;
            } else if (std.mem.eql(u8, name, "--ticks")) {
                opt.ticks = try std.fmt.parseInt(u32, value, 10);
            } else return error.InvalidArgument;
        }
        if (opt.load != null and opt.replay != null) return error.ConflictingFiles;
        if (opt.width < 800 or opt.height < 540 or opt.width > 8192 or opt.height > 8192) return error.InvalidSize;
        return opt;
    }
};

pub const App = struct {
    window: *const desk.Window,
    panel: @import("survey.zig").Panel = .{},
    frame_ns: u64 = 0,
    update_ns: u64 = 0,
    state: client.Client,
    renderer: desk.Renderer,
    painter: desk.ui.Painter,
    display: Display,
    sound: ?Sound = null,
    focused: bool = true,
    software: bool,
    previous: ?geo.geometry.Camera = null,
    screenshot: bool = false,

    pub fn init(a: Allocator, io: std.Io, dir: std.Io.Dir, win: *const desk.Window) !App {
        var renderer = try desk.Renderer.init(a, win, .{
            .sun = try geo.geometry.Camera.orbit(.init(20, 1, 16), -1.03, 0.91, 60, 1),
            .sun_range = 65,
            .cull_margin = 0.13,
            .vertex = @embedFile("shaders/deform.glsl"),
            .fragment = @embedFile("shaders/shade.glsl"),
        });
        errdefer renderer.deinit();
        var painter = try desk.ui.Painter.fromZlib(a, win, atlas.side, atlas.side, atlas.pixels);
        errdefer painter.deinit();
        var display = try Display.init(a);
        errdefer display.deinit();
        var state = try client.Client.init(a, io, dir, win.size());
        errdefer state.deinit();
        try state.layout(&painter.canvas, .{});
        return .{ .window = win, .state = state, .renderer = renderer, .painter = painter, .display = display, .software = renderer.software() };
    }

    pub fn deinit(self: *App) void {
        if (self.sound) |*s| s.deinit();
        self.state.deinit();
        self.display.deinit();
        self.painter.deinit();
        self.renderer.deinit();
        self.* = undefined;
    }

    pub fn event(self: *App, win: *desk.Window, ev: desk.Event) !bool {
        const state = &self.state;
        if (ev == .focused) {
            self.focused = ev.focused;
            if (self.sound) |*s| s.device.pause(!self.focused or !state.sound);
        }
        if (ev == .button or ev == .resized) {
            const size = win.size();
            if (size.valid()) state.size = size;
            // Several input events can arrive before the next frame. A menu
            // opened by one of them must already block the next click.
            try state.layout(&self.painter.canvas, .{});
        }
        if (try self.panel.event(state, ev)) return true;
        switch (state.event(ev)) {
            .none => {},
            .exit => return false,
            .fullscreen => win.toggleFullscreen() catch state.notice("Full screen is unavailable", true),
            .capture => self.screenshot = true,
            .sound => {
                if (self.sound == null) self.sound = Sound.init(state.a, win) catch {
                    state.notice("Audio is unavailable on this device", true);
                    return true;
                };
                state.sound = !state.sound;
                self.sound.?.device.pause(!self.focused or !state.sound);
                if (state.sound) state.cue = .success;
            },
        }
        return true;
    }

    pub fn update(self: *App, elapsed_ns: u64) !void {
        // Suspend while unfocused, and discard long OS stalls in this
        // interactive example. A steady clock still advances exactly at 15 Hz.
        const start_at = self.window.ticks();
        self.frame_ns = elapsed_ns;
        defer self.update_ns = self.window.elapsedNs(start_at, self.window.ticks());
        try self.state.update(@min(elapsed_ns, std.time.ns_per_s));
        if (self.state.sound and self.focused) self.sound.?.emit(&self.state);
        self.state.cue = null;
    }

    pub fn draw(self: *App, size: desk.Size, pixels: desk.Size) !void {
        const s = &self.state;
        const draw_at = self.window.ticks();
        const g = s.game();
        s.size = size;
        const camera = try s.orbit.view(size);
        const d = &self.display;
        const mark = s.preview();
        try d.landscape(&g.world.state, s.revision);
        try d.animate(g);
        const subject = if (s.selection) |sel| sel.subject else null;
        if (subject) |id| try d.follow(g, id) else try d.mark(g, mark.cmd, mark.ok);

        var draws: [Kind.count]geo.scene.Draw = undefined;
        d.draws(&draws);
        const moving = if (self.previous) |prior| !std.meta.eql(prior, camera) else false;
        try self.renderer.draw(pixels, .{
            .camera = camera,
            .revision = s.revision,
            .time = inspection.seconds(g),
            .focus_radius = if (s.following) 1.45 else 0,
            .preview = self.software and moving and !self.screenshot and !s.following and s.modal == .none,
        }, &draws);
        self.previous = camera;
        try s.layout(&self.painter.canvas, mark);
        try self.panel.draw(s, &self.painter.canvas);
        try self.painter.draw(size, pixels);
        if (self.frame_ns > 0) {
            self.panel.samples.push(.{ .frame = self.frame_ns, .update = self.update_ns, .draw = self.window.elapsedNs(draw_at, self.window.ticks()), .triangles = self.renderer.stats.triangles, .calls = self.renderer.stats.draw_calls });
            self.frame_ns = 0;
        }
        if (self.screenshot) {
            self.screenshot = false;
            self.capture(s.dir, "alder-reach.png") catch {
                s.notice("Could not save screenshot", true);
                return;
            };
            s.notice("Saved alder-reach.png", false);
        }
    }

    pub fn capture(self: *App, dir: std.Io.Dir, name: []const u8) !void {
        const bytes = try desk.capture(self.state.a, &self.renderer);
        defer self.state.a.free(bytes);
        try geo.snapshot.replace(dir, self.state.io, name, bytes);
    }

    fn start(self: *App, opt: Options) !void {
        const s = &self.state;
        if (opt.load) |path| try s.open(.cwd(), path, false, false);
        if (opt.replay) |path| try s.open(.cwd(), path, true, false);
        if (s.player) |*p| {
            try p.advance(opt.ticks, @import("recording.zig").limits.entries);
            s.revision +%= 1;
        } else {
            for (0..opt.ticks) |_| try s.game().step();
        }
        self.panel.open = opt.map;
        s.message = null;
    }
};

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const options = Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    } orelse return std.debug.print("{s}", .{usage});
    const a = init.gpa;
    var win = desk.Window.open(.{
        .title = "Alder Reach",
        .width = options.width,
        .height = options.height,
        .min_width = 800,
        .min_height = 540,
        .hidden = options.capture != null,
        .vsync = options.capture == null,
    }) catch |err| {
        std.log.err("Alder Reach requires the SDL2 runtime and OpenGL 3.3. See docs/desktop.md.", .{});
        return err;
    };
    defer win.deinit();
    var dir = std.Io.Dir.cwd();
    if (options.capture == null) {
        const path = try win.dataPath(a, "Geonomos", "Alder Reach");
        defer a.free(path);
        dir = try .openDirAbsolute(init.io, path, .{});
        std.debug.print("Save directory  {s}\n", .{path});
    }
    defer if (options.capture == null) dir.close(init.io);
    var app = try App.init(a, init.io, dir, &win);
    defer app.deinit();
    try app.start(options);
    std.debug.print("Geonomos | {s} | {d} x {d}\n", .{ app.renderer.device(), win.drawable().width, win.drawable().height });
    if (options.capture) |file| {
        try app.draw(win.size(), win.drawable());
        try app.capture(.cwd(), file);
        return;
    }
    var loop = desk.Loop{};
    try loop.run(&win, &app);
}

test {
    _ = client;
    _ = Sound;
}
