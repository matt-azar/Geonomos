//! Standalone asset inspection. Open an external model or the bundled mill.
const std = @import("std");
const geo = @import("geonomos");
const desktop = @import("geonomos_desktop");
const V = geo.geometry.Vec3;
const Size = desktop.Size;
const Allocator = std.mem.Allocator;
const eq = std.mem.eql;
const sample = @embedFile("windmill.glb");
const usage =
    \\zig build inspect -- [model.glb] [--clip NAME] [--time SECONDS] [--capture FILE.png]
    \\Drag to orbit, scroll to zoom, Space to pause, arrows to switch clips.
    \\Home resets the view, Escape closes the window.
    \\
;

const Options = struct {
    file: ?[]const u8 = null,
    name: ?[]const u8 = null,
    time: f32 = 0,
    capture: ?[]const u8 = null,
    check: bool = false,

    fn parse(args: []const [:0]const u8) !?Options {
        var result = Options{};
        var i: usize = 0;
        while (i < args.len) : (i += 1) {
            const arg = args[i];
            if (eq(u8, arg, "--help")) return null;
            if (eq(u8, arg, "--check")) {
                result.check = true;
                continue;
            }
            if (arg.len > 0 and arg[0] != '-' and result.file == null) {
                result.file = arg;
                continue;
            }
            i += 1;
            if (i >= args.len) return error.InvalidArguments;
            if (eq(u8, arg, "--time")) {
                result.time = try std.fmt.parseFloat(f32, args[i]);
                if (!std.math.isFinite(result.time)) return error.InvalidTime;
            } else if (eq(u8, arg, "--clip")) {
                result.name = args[i];
            } else if (eq(u8, arg, "--capture") and std.ascii.endsWithIgnoreCase(args[i], ".png")) {
                result.capture = args[i];
            } else return error.InvalidArguments;
        }
        return result;
    }
};

const Viewer = struct {
    window: *desktop.Window,
    renderer: desktop.Renderer,
    pose: *geo.model.Pose,
    revision: u64 = 1,
    coarse: []const []const u32,
    distant: bool = false,
    playback: geo.model.Playback,
    center: V,
    span: f32,
    zoom: f32 = 1,
    yaw: f32 = 0.53,
    pitch: f32 = 0.32,
    held: ?desktop.Point = null,
    paused: bool = false,
    walk: ?struct {
        eye: V,
        look: geo.perspective.FirstPerson,
        keys: [4]bool = @splat(false),
    } = null,

    fn camera(self: *const Viewer, size: Size) !geo.perspective.Camera {
        const lens = geo.perspective.Lens{ .vertical_fov = 0.69, .aspect = size.aspect(), .near = self.span * 0.008, .far = self.span * 32 / @min(1, size.aspect()) };
        if (self.walk) |w| return w.look.camera(w.eye, lens);
        return geo.perspective.Camera.orbit(self.center, self.yaw, self.pitch, self.span * 1.96 * self.zoom / @min(1, size.aspect()), lens);
    }

    fn title(self: *Viewer) void {
        var text: [512]u8 = undefined;
        const name = if (self.playback.clip) |index| self.pose.asset.clips[index].name else "Rest";
        self.window.title(std.fmt.bufPrintSentinel(&text, "Geonomos   /   {s}   /   {s}   /   {s}", .{
            name, if (self.paused) "Paused" else "Playing", if (self.walk != null) "WASD to move, drag to look, scroll for height, F to orbit" else "Drag to orbit, scroll to zoom, F to walk",
        }, 0) catch "Geonomos");
    }
    pub fn event(self: *Viewer, win: *desktop.Window, input: desktop.Event) !bool {
        switch (input) {
            .quit => return false,
            .focused => |on| if (!on) {
                self.held = null;
                if (self.walk) |*w| w.keys = @splat(false);
            },
            .wheel => |z| {
                if (self.walk) |*w| {
                    w.eye.y += z * self.span * 0.05;
                } else self.zoom = std.math.clamp(self.zoom * @exp(-0.1 * z), 0.25, 5);
            },
            .button => |b| self.held = if (b.pressed) b.at else null,
            .move => |p| if (self.held) |last| {
                if (self.walk) |*w| {
                    try w.look.turn(f(last.x - p.x) * 0.0031, f(last.y - p.y) * 0.0027);
                } else {
                    self.yaw = @rem(self.yaw + f(last.x - p.x) * 0.008, 2 * std.math.pi);
                    self.pitch = std.math.clamp(self.pitch + f(p.y - last.y) * 0.008, -1.5, 1.5);
                }
                self.held = p;
            },
            .key => |key| {
                if (self.walk) |*w| {
                    for ([_]desktop.Key{ .w, .s, .d, .a }, 0..) |code, i| if (key.code == code) {
                        w.keys[i] = key.pressed;
                        return true;
                    };
                }
                if (!key.pressed or key.repeat) return true;
                switch (key.code) {
                    .escape => return false,
                    .space => self.paused = !self.paused,
                    .f => {
                        if (self.walk == null) {
                            const view = try self.camera(win.size());
                            self.walk = .{ .eye = view.eye, .look = .fromCamera(view) };
                        } else self.walk = null;
                    },
                    .home => {
                        self.walk = null;
                        self.yaw = 0.53;
                        self.pitch = 0.32;
                        self.zoom = 1;
                    },
                    .f11 => try win.toggleFullscreen(),
                    .left, .right => if (self.playback.clip) |clip| {
                        const n = self.pose.asset.clips.len;
                        self.playback.clip = if (key.code == .left) (clip + n - 1) % n else (clip + 1) % n;
                        self.playback.seconds = 0;
                    },
                    else => {},
                }
                self.title();
            },
            else => {},
        }
        return true;
    }

    pub fn update(self: *Viewer, ns: u64) !void {
        if (self.walk) |*w| {
            const keys = w.keys;
            const forward = f(@intFromBool(keys[0])) - f(@intFromBool(keys[1]));
            const right = f(@intFromBool(keys[2])) - f(@intFromBool(keys[3]));
            w.eye = w.eye.plus(try w.look.movement(forward, right, self.span * @min(0.1, f(ns) / std.time.ns_per_s)));
        }
        if (!self.paused) {
            if (self.playback.clip) |i| {
                const duration = self.pose.asset.clips[i].duration;
                if (duration > 0) self.playback.seconds = @mod(self.playback.seconds + f(ns) / std.time.ns_per_s, duration);
            }
        }
        try self.pose.sample(.identity, self.playback);
    }

    pub fn draw(self: *Viewer, size: Size, drawable: Size) !void {
        const view = try self.camera(size);
        const far = geo.perspective.distant(view.coverage(.{ .center = self.center, .radius = self.span / 2 }), 0.3, 0.08, self.distant);
        if (far != self.distant) {
            self.distant = far;
            self.revision += 1;
            for (self.pose.draws, self.pose.parts, self.coarse) |*draw_call, part, indices| draw_call.indices = if (far) indices else part.indices;
        }
        try self.renderer.draw(drawable, .fromPerspective(view, self.revision), self.pose.draws);
    }
};
fn f(x: anytype) f32 {
    return @floatFromInt(x);
}

fn load(a: Allocator, io: std.Io, path: ?[]const u8) !geo.model.Asset {
    const name = path orelse return geo.glb.decode(a, sample, .{});
    const opts = geo.glb.Options{};
    const bytes = try std.Io.Dir.cwd().readFileAlloc(io, name, a, .limited(opts.max_bytes));
    defer a.free(bytes);
    return geo.glb.decode(a, bytes, opts);
}

// Decode each sibling PNG once, even if several surfaces use it.
fn textures(a: Allocator, io: std.Io, dir: std.Io.Dir, parts: []const *const geo.model.Part) ![]?geo.scene.Albedo {
    const result = try a.alloc(?geo.scene.Albedo, parts.len);
    var images: std.StringHashMapUnmanaged(geo.png.Image) = .empty;
    var remaining: usize = 32 * 1024 * 1024;
    for (parts, result) |part, *slot| {
        slot.* = null;
        const name = part.material.albedo orelse continue;
        const entry = try images.getOrPut(a, name);
        if (!entry.found_existing) {
            const limits = geo.png.Limits{ .max_pixels = @intCast(remaining) };
            const data = try dir.readFileAlloc(io, name, std.heap.page_allocator, .limited(limits.max_bytes));
            defer std.heap.page_allocator.free(data);
            entry.value_ptr.* = try geo.png.decode(a, data, limits);
            remaining -= entry.value_ptr.pixels.len / 4;
        }
        const image = entry.value_ptr.*;
        slot.* = .{ .uv = part.uv, .pixels = image.pixels, .width = image.width, .height = image.height, .repeat = part.material.repeat };
    }
    return result;
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const temp = init.arena.allocator();
    const args = try init.minimal.args.toSlice(temp);
    const options = (Options.parse(args[1..]) catch |err| {
        std.debug.print("{s}", .{usage});
        return err;
    }) orelse return std.debug.print("{s}", .{usage});
    var asset = try load(a, init.io, options.file);
    defer asset.deinit();
    var pose = try geo.model.Pose.init(a, &asset);
    defer pose.deinit();
    const clip: ?usize = if (options.name) |name| asset.findClip(name) orelse return error.UnknownClip else if (asset.clips.len == 0) null else 0;
    const playback = geo.model.Playback{ .clip = clip, .seconds = options.time };
    try pose.sample(.identity, playback);
    const box = pose.bounds;
    const center = box.min.plus(box.max).scale(0.5);
    const d = box.max.minus(box.min);
    const span = @max(d.x, d.y, d.z);
    if (!(span > 0 and std.math.isFinite(span))) return error.InvalidBounds;
    const folder = std.fs.path.dirname(options.file orelse "") orelse ".";
    const dir = try std.Io.Dir.cwd().openDir(init.io, folder, .{});
    defer dir.close(init.io);
    const maps = try textures(temp, init.io, dir, pose.parts);
    for (pose.draws, maps) |*draw_call, texture| draw_call.albedo = texture;
    const hidden = options.capture != null or options.check;
    var win = try desktop.Window.open(.{ .title = "Geonomos", .width = 1080, .height = 900, .hidden = hidden });
    defer win.deinit();
    const coarse = try temp.alloc([]const u32, pose.parts.len);
    var built: usize = 0;
    defer for (coarse[0..built]) |indices| a.free(indices);
    for (pose.parts, coarse) |part, *dest| {
        dest.* = try geo.detail.reduce(a, part.*, 48);
        built += 1;
    }
    var app = Viewer{
        .coarse = coarse,
        .window = &win,
        .center = center,
        .span = span,
        .pose = &pose,

        .playback = playback,
        .renderer = try .init(a, &win, .{
            .sun = try .orbit(center, -0.94, 0.93, span * 1.86, 1),
            .sun_range = span * 1.25,
            .live_shadows = true,
            .clear = .init(0.72, 0.84, 0.86),
        }),
    };
    defer app.renderer.deinit();
    std.debug.print("Geonomos | {d} meshes, {d} instances, {d} clips, {d} skins\n", .{ asset.meshes.len, pose.instances.len, asset.clips.len, asset.skins.len });
    if (!hidden) {
        app.title();
        var loop = desktop.Loop{};
        return loop.run(&win, &app);
    }
    try app.draw(win.size(), win.drawable());
    if (options.capture) |name| {
        const bytes = try desktop.capture(a, &app.renderer);
        defer a.free(bytes);
        const out = try std.Io.Dir.cwd().createFile(init.io, name, .{ .exclusive = true });
        defer out.close(init.io);
        try out.writeStreamingAll(init.io, bytes);
    }
    if (options.check) {
        const size = win.drawable();
        const count: usize = @intCast(size.width * size.height * 4);
        const first = try a.alloc(u8, count);
        defer a.free(first);
        const second = try a.alloc(u8, count);
        defer a.free(second);
        try app.renderer.read(first);
        try app.update(333_333_333);
        try app.draw(win.size(), size);
        try app.renderer.read(second);
        if (!app.renderer.stats.shadows_baked or app.renderer.stats.draw_calls == 0 or std.mem.eql(u8, first, second)) return error.NoAnimation;
        std.debug.print("Animated frame verified, {d} draws including shadows\n", .{app.renderer.stats.draw_calls});
        app.zoom = 5;
        try app.draw(win.size(), size);
        if (!app.distant) return error.NoDistantDetail;
        app.zoom = 1;
        try app.draw(win.size(), size);
        if (app.distant) return error.NoNearDetail;
        const toggle = desktop.Event{ .key = .{ .code = .f, .pressed = true } };
        const before = try app.camera(win.size());
        _ = try app.event(&win, toggle);
        _ = try app.event(&win, .{ .key = .{ .code = .w, .pressed = true } });
        try app.update(0);
        const step = app.walk.?.eye;
        app.paused = true;
        try app.update(50_000_000);
        try app.draw(win.size(), size);
        if (app.walk.?.eye.minus(step).length() < app.span * 0.04) return error.NoMovement;
        _ = try app.event(&win, .{ .focused = false });
        const stop = app.walk.?.eye;
        try app.update(50_000_000);
        if (!std.meta.eql(stop, app.walk.?.eye)) return error.StuckMovement;
        _ = try app.event(&win, toggle);
        if (!std.meta.eql(before, try app.camera(win.size()))) return error.OrbitChanged;
        if (options.file == null) {
            // Exercise the same indexed mesh with and without a texture
            // on the same pose, including removal of the UV attribute.
            const draw = &pose.draws[0];
            const uv = try a.alloc([2]f32, draw.vertex_count);
            defer a.free(uv);
            @memset(uv, .{ 0.5, 0.5 });
            draw.albedo = .{ .uv = uv, .width = 1, .height = 1, .pixels = &.{ 0, 255, 0, 255 } };
            app.revision += 1;
            try app.draw(win.size(), size);
            try app.renderer.read(first);
            if (std.mem.eql(u8, first, second)) return error.Untextured;
            draw.albedo = null;
            app.revision += 1;
            try app.draw(win.size(), size);
            try app.renderer.read(first);
            if (!std.mem.eql(u8, first, second)) return error.StaleTexture;
        }
    }
}

test "windmill preserves shared meshes, hierarchy, animated pivots and clipping" {
    const t = std.testing;
    var asset = try geo.glb.decode(t.allocator, sample, .{});
    defer asset.deinit();
    var pose = try geo.model.Pose.init(t.allocator, &asset);
    defer pose.deinit();
    try t.expectEqual(8, pose.instances.len);
    try t.expectEqual(4, pose.draws.len);
    const sails = asset.findNode("Sails").?;
    const pine = asset.findNode("Pine").?;
    try t.expectEqual(5, asset.meshes[asset.nodes[pine].mesh.?].nodes.len);
    const clip = asset.findClip("Turn").?;
    try t.expectEqual(8, asset.clips[clip].duration);
    const root = geo.geometry.Transform.at(.init(11, 1, -5));
    try pose.sample(root, .{ .clip = clip, .seconds = 2 });
    try t.expectApproxEqAbs(-1, pose.world[sails].x.y, 0.00001);
    try t.expectApproxEqAbs(11, pose.world[sails].pos.x, 0.00001);
    try pose.blend(root, .{}, .{ .clip = clip, .seconds = 2 }, 0.5);
    try t.expectApproxEqAbs(-@sqrt(@as(f32, 0.5)), pose.world[sails].x.y, 0.00001);
    try pose.sample(root, .{ .clip = clip, .seconds = 10 });
    try t.expectApproxEqAbs(-1, pose.world[sails].x.y, 0.00001);
    try t.expectError(error.InvalidClip, pose.sample(root, .{ .clip = 1 }));
}
