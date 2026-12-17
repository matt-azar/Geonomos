//! Optional integration check. This uses a real window, event queue and
//! OpenGL context. Only test-owned, temporary files are read or written.
const std = @import("std");
const t = std.testing;
const desk = @import("geonomos_desktop");
const App = @import("desktop.zig").App;
const client = @import("client.zig");
const Action = @import("hud.zig").Action;

const Driver = struct {
    win: *desk.Window,
    app: *App,

    fn drain(d: Driver) !void {
        while (d.win.poll()) |event| {
            if (!try d.app.event(d.win, event)) return error.UnexpectedQuit;
        }
    }

    fn click(d: Driver, name: Action) !void {
        const state = &d.app.state;
        try state.layout(&d.app.painter.canvas, .{});
        // Prefer the topmost matching control. A dialog can have a cancel
        // button, close icon and dismissible backdrop at the same time.
        var i = state.hits.count;
        while (i != 0) {
            i -= 1;
            const hit = state.hits.entries[i];
            if (hit.action != name) continue;
            const p = hit.rect.center();
            try t.expect(state.hits.at(p).?.action == name);
            const at: desk.Point = .{ .x = @intFromFloat(p.x), .y = @intFromFloat(p.y) };
            return d.drag(.left, at, at);
        }
        std.debug.print("Missing visible action {s}\n", .{@tagName(name)});
        return error.MissingControl;
    }

    fn key(d: Driver, code: desk.Key) !void {
        try d.win.post(.{ .key = .{ .code = code, .pressed = true } });
        try d.win.post(.{ .key = .{ .code = code, .pressed = false } });
        try d.drain();
    }
    fn drag(d: Driver, button: desk.Button, from: desk.Point, to: desk.Point) !void {
        try d.win.post(.{ .button = .{ .button = button, .pressed = true, .at = from } });
        try d.win.post(.{ .move = to });
        try d.win.post(.{ .button = .{ .button = button, .pressed = false, .at = to } });
        try d.drain();
    }

    fn frame(d: Driver) !u64 {
        const size = d.win.drawable();
        try d.app.draw(d.win.size(), size);
        const rgba = try t.allocator.alloc(u8, @as(usize, @intCast(size.width)) * @as(usize, @intCast(size.height)) * 4);
        defer t.allocator.free(rgba);
        try d.app.renderer.read(rgba);
        var greens: usize = 0;
        var light: usize = 0;
        var current: usize = 0;
        while (current < rgba.len) : (current += 4 * 17) {
            const rgb = rgba[current..][0..3];
            if (rgb[1] > rgb[0] and rgb[1] > rgb[2]) greens += 1;
            if (rgb[0] > 240 and rgb[1] > 230 and rgb[2] > 200) light += 1;
        }
        try t.expect(greens > rgba.len / (4 * 17 * 30));
        try t.expect(light > rgba.len / (4 * 17 * 300));
        const hash = std.hash.Wyhash.hash(0, rgba);
        d.win.present();
        return hash;
    }
};

test "full native window draws, handles input, saves, restores and replays the CLI reference" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var win = try desk.Window.open(.{ .title = "Geonomos standalone check", .width = 1000, .height = 680, .hidden = true, .vsync = false });
    defer win.deinit();
    var app = try App.init(t.allocator, t.io, tmp.dir, &win);
    defer app.deinit();
    const d = Driver{ .win = &win, .app = &app };
    const c = &app.state;
    try d.drain();
    const first = try d.frame();
    try t.expect(app.renderer.stats.shadows_baked and app.renderer.stats.landscape_drawn);
    try t.expect(app.renderer.stats.culled > 0);
    try t.expectEqual(first, try d.frame());
    try t.expect(!app.renderer.stats.shadows_baked and !app.renderer.stats.landscape_drawn);

    try d.key(.g);
    try t.expect(app.panel.open);
    try t.expect(try d.frame() != first);
    try win.post(.{ .move = .{ .x = 500, .y = 340 } });
    try win.post(.{ .wheel = 2 });
    try d.drain();
    try t.expect(app.panel.zoom > 1);
    try d.key(.home);
    try t.expectEqual(1, app.panel.zoom);
    try d.key(.escape);
    try t.expect(!app.panel.open);
    try d.key(.p);
    app.frame_ns = std.time.ns_per_ms;
    _ = try d.frame();
    try t.expect(app.panel.samples.len > 0);
    _ = try d.frame();
    try d.key(.p);
    try d.click(.sound);
    try t.expect(c.sound);
    try app.update(0);
    try t.expect(app.sound.?.device.active(app.sound.?.stream));
    try d.click(.guide);
    try t.expectEqual(.guide, c.modal);
    try app.update(std.time.ns_per_s);
    try t.expectEqual(0, c.game().world.clock.tick);
    try t.expect(try d.frame() != first);
    const started = win.ticks();
    while (app.sound.?.device.renderedFrames() == 0) {
        if (win.elapsedNs(started, win.ticks()) > 2 * std.time.ns_per_s) return error.AudioTimeout;
        win.delay(2);
    }
    try d.key(.m);
    try t.expect(!c.sound);
    const paused_at = app.sound.?.device.renderedFrames();
    try d.key(.escape);
    try d.click(.trail);
    try t.expectEqual(.trail, c.tool);
    try d.drag(.left, try client.pixel(c, 22, 17), try client.pixel(c, 22, 20));
    try t.expectEqual(465, c.game().world.state.funds);
    try d.click(.lookout);
    const lookout = try client.pixel(c, 22, 21);
    try d.drag(.left, lookout, lookout);
    try t.expectEqual(370, c.game().world.state.funds);
    try t.expect(try d.frame() != first);
    try t.expect(app.renderer.stats.shadows_baked);
    try t.expectEqual(paused_at, app.sound.?.device.renderedFrames());
    try d.click(.sound);
    try t.expect(c.sound);
    try d.click(.undo);
    try t.expectEqual(465, c.game().world.state.funds);
    try d.drag(.left, lookout, lookout);
    try t.expectEqual(3, c.game().paths.len);

    try d.click(.pause);
    try app.update(std.time.ns_per_s);
    try t.expectEqual(0, c.game().world.clock.tick);
    try d.click(.four);
    for (0..15) |_| try app.update(std.time.ns_per_s);
    try d.click(.one);
    try t.expectEqual(900, c.game().world.clock.tick);
    try t.expectEqual(666, c.game().world.state.funds);
    try d.key(.f5);
    try d.key(.f6);
    const data = try tmp.dir.readFileAlloc(t.io, "alder-reach.geo", t.allocator, .limited(32768));
    defer t.allocator.free(data);
    try t.expectEqual(0x40306e42, std.mem.readInt(u32, data[16..20], .little));
    try d.key(.v);
    try d.click(.follow);
    try t.expect(c.following);
    _ = try d.frame();
    try d.drag(.middle, .{ .x = 400, .y = 220 }, .{ .x = 475, .y = 260 });
    try t.expect(!c.following);
    const before = c.orbit.yaw;
    try d.drag(.right, .{ .x = 400, .y = 220 }, .{ .x = 475, .y = 260 });
    try t.expect(before != c.orbit.yaw);
    const span = c.orbit.span;
    try win.post(.{ .wheel = 1 });
    try d.drain();
    try t.expect(c.orbit.span < span);
    try d.click(.home);
    try d.key(.escape);
    try d.click(.menu);
    try d.click(.fresh);
    try d.click(.accept);
    try t.expectEqual(0, c.game().world.clock.tick);
    try d.key(.f10);
    try t.expect(c.player != null);
    try d.click(.skip);
    try app.update(0);
    try t.expectEqual(600, c.game().world.clock.tick);
    try app.update(0);
    try t.expect(c.player.?.done);
    try d.click(.adopt);
    try d.click(.cancel);
    try d.click(.leave);
    try t.expectEqual(0, c.game().world.clock.tick);
    try d.key(.f9);
    try d.key(.enter);
    try t.expectEqual(900, c.game().world.clock.tick);
    const actual = try c.game().save(t.allocator);
    defer t.allocator.free(actual);
    try t.expectEqualSlices(u8, data, actual);

    try win.resize(800, 540);
    try d.drain();
    try t.expectEqual(800, win.size().width);
    try d.key(.f12);
    _ = try d.frame();
    try t.expectEqual(win.drawable().width, app.renderer.size.width);
    const png = try tmp.dir.readFileAlloc(t.io, "alder-reach.png", t.allocator, .limited(8 << 20));
    defer t.allocator.free(png);
    try t.expectEqualStrings("\x89PNG\r\n\x1a\n", png[0..8]);
    try t.expectEqual(win.drawable().width, std.mem.readInt(i32, png[16..20], .big));
    try t.expectEqual(win.drawable().height, std.mem.readInt(i32, png[20..24], .big));
    try win.post(.quit);
    try win.post(.{ .key = .{ .code = .enter, .pressed = true } });
    var loop = desk.Loop{ .suspend_on_blur = false };
    try loop.run(&win, &app);
}
