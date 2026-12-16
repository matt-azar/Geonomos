//! Alder Reach screens and click regions, laid out in logical pixels.
//! Geonomos draws the widgets. Pricing and construction belong to the game.
const std = @import("std");
const geo = @import("geonomos");
const desktop = @import("geonomos_desktop");
const ui = desktop.ui;
const atlas = @import("atlas.zig");
const land = @import("land.zig");
const inspection = @import("inspection.zig");
const editor = @import("editor.zig");
const reserve = @import("reserve.zig");
const Icon = atlas.Icon;
const Point = ui.Point;
const Rect = ui.Rect;
const rect = Rect.init;
const point = Point.init;
const ink = 0x173e33ff;
const paper = 0xfff9e9ff;
const pine = 0x205843ff;
const sage = 0x506f5fff;
const gold = 0xffcf61ff;
const shade = 0x143e33f7;
const mint = 0xe2edd7ff;
const danger = 0x903d2cff;
const white = 0xffffffff;
const bold = &atlas.bold;
const title = &atlas.title;
const body = &atlas.body;

pub const Action = enum {
    inspect,
    trail,
    bridge,
    lookout,
    tree,
    raise,
    lower,
    clear,
    undo,
    pause,
    one,
    two,
    four,
    sound,
    menu,
    guide,
    north,
    zoom_in,
    zoom_out,
    home,
    follow,
    dismiss,
    save,
    load,
    record,
    replay,
    leave,
    skip,
    adopt,
    fresh,
    quit,
    cancel,
    accept,
};
pub const Hits = ui.HitMap(Action, 48);
pub const Modal = enum { none, menu, guide, fresh, load, dropped, quit, adopt };
pub const Notice = struct { text: []const u8, bad: bool = false };
pub const State = struct {
    mouse: Point = .{ .x = -1, .y = -1 },
    tool: editor.Tool = .inspect,
    modal: Modal = .none,
    sound: bool = false,
    follow: bool = false,
    camera: geo.geometry.Camera,
    yaw: f32,
    note: ?Notice = null,
    preview: ?Notice = null,
    selection: ?inspection.Selection = null,
    replay: ?f32 = null,
    verified: bool = false,
    skipping: bool = false,
};

const names = [_][]const u8{ "Inspect", "Trail", "Bridge", "Lookout", "Tree", "Raise", "Lower", "Clear", "Undo" };
const icons = [_]Icon{ .inspect, .trail, .bridge, .lookout, .tree, .raise, .lower, .clear, .undo };
const hints = [_][]const u8{
    "Click a guest, deer or building to inspect it",
    "Drag to lay a trail    $5 per cell",
    "Click water to span the river    $18 per section plus trails",
    "Place next to a connected trail    $95",
    "Plant woodland to attract deer    $8 per tree",
    "Lift the ground around a cell    $12",
    "Lower the ground around a cell    $12",
    "Drag to clear trees, trails or buildings    Free",
    "Undo the last construction    Ctrl + Z",
};

fn f(value: anytype) f32 {
    return @floatFromInt(value);
}
fn text(c: *ui.Canvas, font: *const ui.Font, size: f32, x: f32, y: f32, color: u32, str: []const u8) !void {
    try c.label(font, size, .init(x, y), .left, color, str);
}
fn middle(c: *ui.Canvas, size: f32, p: Point, color: u32, str: []const u8) !void {
    try c.label(bold, size, .init(p.x, p.y + size * 0.35), .center, color, str);
}
fn icon(c: *ui.Canvas, name: Icon, p: Point, size: f32, tint: u32) !void {
    try c.sprite(rect(p.x - size / 2, p.y - size / 2, size, size), name.rect(), tint);
}

const Screen = struct {
    c: *ui.Canvas,
    hits: *Hits,
    g: *const reserve.Game,
    state: State,
    w: f32,
    h: f32,
    edge: f32,
    mouse: Point,
    hover_hint: ?[]const u8 = null,

    fn panel(self: *Screen, r: Rect, radius: f32, fill: u32) !void {
        try self.hits.add(r, null);
        try self.c.softBox(r.move(0, 5), radius, 14, 0x08261e50);
        try self.c.softBox(r.move(0, 2), radius, 2, 0x0a281f67);
        try self.c.box(r, radius, fill);
    }
    fn control(self: *Screen, r: Rect, action: ?Action, active: bool) !bool {
        try self.hits.add(r, action);
        const hover = action != null and r.contains(self.mouse);
        if (active or hover) try self.c.box(r, 10, if (active) pine else mint);
        return hover;
    }
    fn button(self: *Screen, r: Rect, action: Action, caption: []const u8, primary: bool) !void {
        const hover = r.contains(self.mouse);
        try self.hits.add(r, action);
        try self.c.box(r, 10, if (primary) (if (hover) 0x336e53ff else pine) else if (hover) 0xd5e7caff else 0xe8efdeff);
        try middle(self.c, 15, r.center(), if (primary) paper else ink, caption);
    }
    fn top(self: *Screen) !void {
        const e = self.edge;
        const c = self.c;
        const wide = self.w >= 1050;
        const full = self.w >= 940;
        const state = &self.g.world.state;
        const clock = self.g.world.clock;
        const brand = rect(e, e, if (full) 208 else 58, 60);
        try self.panel(brand, 15, paper);
        try icon(c, .crest, .init(brand.x + 29, brand.y + 30), 48, white);
        if (full) {
            try text(c, title, 26, e + 58, e + 29, ink, "Alder Reach");
            try text(c, bold, 10, e + 60, e + 46, sage, "N A T U R E   R E S E R V E");
        }

        var buf: [3][32]u8 = undefined;
        const values = [_][]const u8{
            try std.fmt.bufPrint(&buf[0], "${d}", .{state.funds}),
            try std.fmt.bufPrint(&buf[1], "{d}", .{self.g.guests()}),
            try std.fmt.bufPrint(&buf[2], "{d}", .{state.sightings}),
        };
        const stats = [_]Icon{ .coins, .guests, .binoculars };
        const units = [_][]const u8{ "", "guests", "sightings" };
        const right = self.w - e;
        const time_width: f32 = if (wide) 232 else 184;
        const actions = right - 116 - time_width;
        const available = actions - (brand.x + brand.w) - 20;
        const large = values[0].len > 8 or values[2].len > 6;
        const labels = wide and available >= 382 and !large;
        const width = @min(available, if (labels) @as(f32, 400) else if (large) @as(f32, 352) else 294);
        const start = std.math.clamp(self.w * 0.48 - width / 2, brand.x + brand.w + 10, actions - width - 10);
        try self.panel(rect(start, e, width, 49), 14, paper);
        var x = start;
        for (values, stats, units, 0..) |value, symbol, unit, i| {
            const slot_width = width * (if (i == 0) @as(f32, 0.34) else if (i == 1) @as(f32, 0.26) else 0.40);
            const sub = if (labels and i > 0) body.measure(13, unit) + 5 else 0;
            const font_size = @min(18, (slot_width - sub - 36) / bold.measure(1, value));
            const offset = (slot_width - (28 + bold.measure(font_size, value) + sub)) / 2;
            if (i != 0) try c.box(rect(x, e + 13, 1, 23), 0, 0x18403038);
            try icon(c, symbol, .init(x + offset + 11, e + 24.5), 23, white);
            try text(c, bold, font_size, x + offset + 28, e + 30, ink, value);
            if (sub != 0) try text(c, body, 13, x + slot_width - offset - sub + 5, e + 29, sage, unit);
            x += slot_width;
        }

        const time_rect = rect(actions, e, time_width, 49);
        try self.panel(time_rect, 14, paper);
        var storage: [40]u8 = undefined;
        const day = try std.fmt.bufPrint(&storage, "Day {d}", .{1 + clock.tick / 1800});
        if (wide and day.len <= 7) try icon(c, .sun, point(actions + 22, e + 24.5), 21, white);
        const day_x = actions + @as(f32, if (wide and day.len <= 7) 38 else 8);
        const day_w = time_width - (day_x - actions) - 141;
        try text(c, bold, @min(14, day_w / bold.measure(1, day)), day_x, e + 29, ink, day);
        for ([_]Action{ .pause, .one, .two, .four }, [_]u16{ 0, 1000, 2000, 4000 }, [_][]const u8{ "", "1x", "2x", "4x" }, 0..) |action, speed, label, i| {
            const active = (if (clock.paused or self.state.verified) @as(u16, 0) else clock.speed_milli) == speed;
            const r = rect(actions + time_width - 140 + 34 * f(i), e + 7.5, 32, 34);
            _ = try self.control(r, if (self.state.verified) null else action, active);
            if (i == 0) {
                const color: u32 = if (active) paper else ink;
                try c.box(rect(r.x + 10, r.y + 10, 4, 14), 1, color);
                try c.box(rect(r.x + 18, r.y + 10, 4, 14), 1, color);
            } else try middle(c, 14, r.center(), if (active) paper else ink, label);
        }
        for ([_]Action{ .sound, .menu }, [_]Icon{ if (self.state.sound) .sound else .muted, .menu }, 0..) |action, symbol, i| {
            const r = rect(right - 107 + f(i) * 58, e, 49, 49);
            try self.panel(r, 14, if (r.contains(self.mouse) or (i == 0 and self.state.sound)) mint else paper);
            try self.hits.add(r, action);
            try icon(c, symbol, r.center(), 23, white);
        }
    }

    fn toolbar(self: *Screen) !void {
        const narrow = self.w < 1150;
        const stride: f32 = if (narrow) 58 else 70;
        const w = 9 * stride + 16;
        const h: f32 = if (narrow) 73 else 82;
        const x = (self.w - w) / 2;
        const y = self.h - self.edge - h;
        try self.panel(rect(x, y, w, h), 19, paper);
        for (names, icons, 0..) |name, symbol, i| {
            const r = rect(x + 7 + stride * f(i) + @as(f32, if (i >= 4) 4 else 0), y + 7, stride - 3, h - 14);
            const active = i == @backingInt(self.state.tool);
            const disabled = i == 8 and self.g.history.len == 0;
            if (i == 4) try self.c.box(rect(r.x - 4, r.y + 10, 1, r.h - 20), 0, 0x18403038);
            if (try self.control(r, if (disabled) null else @fromBackingInt(@intCast(i)), active)) self.hover_hint = hints[i];
            try icon(self.c, symbol, point(r.center().x, r.center().y - 9), if (narrow) 28 else 33, if (disabled) 0xffffff66 else white);
            try middle(self.c, if (narrow) 12 else 13, .init(r.center().x, r.y + r.h - 13), if (active) paper else if (disabled) 0x708779a0 else ink, name);
        }
    }

    fn goals(self: *Screen) !void {
        const e = self.edge;
        const c = self.c;
        const large = self.w >= 1150;
        const done = self.g.paths.len >= 3 and self.g.world.state.sightings >= 25;
        const r = rect(e, if (large) self.h - e - 103 else e + 72, if (large) 218 else 195, if (large) 103 else 88);
        try self.panel(r, 15, if (r.contains(self.mouse)) pine else shade);
        try self.hits.add(r, .guide);
        const x = e + 15;
        const y = r.y + (if (large) @as(f32, 29) else 25);
        try icon(c, .flag, point(x + 9, y - 5), 22, white);
        try text(c, bold, 16, x + 27, y, paper, if (done) "Goals met" else "Reserve goals");
        try c.box(rect(r.x + r.w - 33, y - 14, 18, 18), 9, 0xe1f2ddff);
        try icon(c, .help, point(r.x + r.w - 24, y - 5), 17, white);
        var buf: [24]u8 = undefined;
        for ([_][]const u8{ "Open lookouts", "Deer sightings" }, [_]u32{ @intCast(self.g.paths.len), self.g.world.state.sightings }, [_]u32{ 3, 25 }, 0..) |name, total, target, i| {
            const base = y + r.h - (if (large) @as(f32, 71) else 61) + f(i) * 21;
            try text(c, body, 14, x, base, 0xe6f0ddff, name);
            const value = try std.fmt.bufPrint(&buf, "{d} / {d}", .{ @min(total, target), target });
            try c.label(bold, 14, point(r.x + r.w - 15, base), .right, if (total >= target) 0xb7eb9eff else gold, value);
            if (total >= target) {
                const p = point(r.x + r.w - 73, base - 5);
                try c.box(rect(p.x - 7, p.y - 7, 14, 14), 7, 0xb7eb9eff);
                try icon(c, .tick, p, 13, white);
            }
        }
    }

    fn navigation(self: *Screen) !void {
        const c = self.c;
        const x = self.w - self.edge - 44;
        const y = self.h - self.edge - 124;
        const compass = rect(x - 2, y - 60, 48, 48);
        try self.panel(compass, 24, if (compass.contains(self.mouse)) mint else paper);
        try self.hits.add(compass, .north);
        const north = compass.center();
        const sn = @sin(self.state.yaw);
        const cs = @cos(self.state.yaw);
        const a = point(north.x + sn * 10, north.y - cs * 10);
        const b = point(north.x - sn * 12, north.y + cs * 12);
        const l = point(north.x - cs * 6 - sn * 2, north.y - sn * 6 + cs * 2);
        const r = point(north.x + cs * 6 - sn * 2, north.y + sn * 6 + cs * 2);
        try c.triangle(a, l, r, 0xd25b3dff);
        try c.triangle(b, l, r, 0x477765ff);
        try middle(c, 10, point(north.x + sn * 16, north.y - cs * 16), ink, "N");
        try self.panel(rect(x, y, 44, 124), 14, paper);
        for ([_]Icon{ .plus, .minus, .focus }, [_]Action{ .zoom_in, .zoom_out, .home }, 0..) |symbol, action, i| {
            const row = rect(x + 3, y + 3 + 40 * f(i), 38, 38);
            _ = try self.control(row, action, false);
            try icon(c, symbol, row.center(), 22, white);
            if (i > 0) try c.box(rect(x + 8, row.y - 1, 28, 1), 0, 0x18403038);
        }
    }

    fn replay(self: *Screen, progress: f32) !void {
        const r = rect(self.w / 2 - 244, self.h - self.edge - 76, 488, 76);
        try self.panel(r, 17, paper);
        const status = if (self.state.verified) "Replay verified" else if (self.state.skipping) "Verifying replay..." else "Watching replay";
        try text(self.c, bold, 17, r.x + 20, r.y + 32, ink, status);
        try self.c.box(rect(r.x + 20, r.y + 46, 166, 7), 4, 0xd5e4c9ff);
        try self.c.box(rect(r.x + 20, r.y + 46, 166 * std.math.clamp(progress, 0, 1), 7), 4, pine);
        try self.button(rect(r.x + 211, r.y + 17, 110, 42), .leave, "Return", false);
        if (self.state.verified)
            try self.button(rect(r.x + 331, r.y + 17, 139, 42), .adopt, "Continue here", true)
        else
            try self.button(rect(r.x + 331, r.y + 17, 139, 42), .skip, "Skip to end", true);
    }

    fn notice(self: *Screen, note: Notice, center_x: f32, top_y: f32) !void {
        const width = bold.measure(14, note.text) + 32;
        const x = std.math.clamp(center_x - width / 2, 8, self.w - width - 8);
        const y = std.math.clamp(top_y, 8, self.h - 44);
        const r = rect(x, y, width, 36);
        try self.c.softBox(r.move(0, 3), 11, 6, 0x0a281f4b);
        try self.c.box(r, 11, if (note.bad) danger else shade);
        try middle(self.c, 14, r.center(), paper, note.text);
    }

    fn details(self: *Screen, selection: inspection.Selection, y: f32) !void {
        const c = self.c;
        const g = self.g;
        const r = rect(self.w / 2 - 215, y - 68, 430, 68);
        try self.panel(r, 14, paper);
        var buf: [128]u8 = undefined;
        var heading: []const u8 = undefined;
        var sub: []const u8 = undefined;
        if (selection.subject) |id| {
            const actor = inspection.observe(g, id) orelse return;
            const deer = actor.deer != 0;
            const pos = actor.position.plus(.init(0, if (deer) 1.26 else 0.96, 0));
            const p = self.state.camera.project(pos);
            const px = (1 + p.x) * self.w / 2;
            const py = (1 - p.y) * self.h / 2;
            if (px > 12 and px < self.w - 12 and py > 100 and py < r.y) {
                try c.triangle(point(px - 11, py - 20), point(px + 11, py - 20), point(px, py - 4), ink);
                try c.triangle(point(px - 7, py - 18), point(px + 7, py - 18), point(px, py - 8), gold);
            }
            const col = actor.goal % land.width + 1;
            const row = actor.goal / land.width + 1;
            const seconds = (actor.remaining + 14) / reserve.hz;
            if (deer) {
                heading = if (actor.moving == 1) "Deer   /   Roaming" else "Deer   /   Resting";
                sub = try std.fmt.bufPrint(&buf, "Home range centered at {d}, {d}", .{ col, row });
            } else if (actor.goal == land.lodge) {
                heading = if (actor.wait > 0) "Guest   /   At the lookout" else "Guest   /   Returning";
                sub = try std.fmt.bufPrint(&buf, "Ranger lodge in {d} s", .{seconds});
            } else {
                heading = "Guest   /   On the way";
                sub = try std.fmt.bufPrint(&buf, "Lookout {d}, {d} in {d} s", .{ col, row, seconds });
            }
            try self.button(rect(r.x + 263, r.y + 14, 105, 40), .follow, if (self.state.follow) "Following" else "Follow   F", self.state.follow);
        } else {
            const i = selection.cell;
            const s = &g.world.state;
            heading = if (s.wet(i) and s.tiles[i] != .bridge) "River" else switch (s.tiles[i]) {
                .grass => "Meadow",
                .tree => "Woodland",
                .trail => "Walking trail",
                .bridge => "Footbridge",
                .lookout => "Lookout",
                .lodge => "Ranger lodge",
            };
            sub = try std.fmt.bufPrint(&buf, "Cell {d}, {d}     Elevation {d:.2}     {d} deer nearby", .{ i % land.width + 1, i / land.width + 1, s.floor(i), g.nearby(i) });
        }
        try text(c, bold, 17, r.x + 18, r.y + 27, ink, heading);
        try text(c, body, 14, r.x + 18, r.y + 49, sage, sub);
        const close = rect(r.x + r.w - 47, r.y + 16, 36, 36);
        _ = try self.control(close, .dismiss, false);
        try icon(c, .close, close.center(), 18, white);
    }

    fn popup(self: *Screen, heading: []const u8, width: f32, height: f32) !Rect {
        self.hits.count = 0;
        const bounds = rect(0, 0, self.w, self.h);
        try self.hits.add(bounds, .cancel);
        try self.c.box(bounds, 0, 0x08261e88);
        const r = rect(@round((self.w - width) * 0.5), @round((self.h - height) * 0.5), width, height);
        try self.panel(r, 22, paper);
        try text(self.c, title, 28, r.x + 24, r.y + 43, ink, heading);
        const close = rect(r.x + r.w - 58, r.y + 16, 36, 36);
        _ = try self.control(close, .cancel, false);
        try icon(self.c, .close, close.center(), 20, white);
        return r;
    }

    fn dialog(self: *Screen) !void {
        const c = self.c;
        self.mouse = self.state.mouse;
        switch (self.state.modal) {
            .none => {},
            .menu => {
                const watching = self.state.replay != null;
                const r = try self.popup("Reserve menu", 444, if (watching) 285 else 460);
                var buf: [96]u8 = undefined;
                const info = try std.fmt.bufPrint(&buf, "{d} visits completed     {d} sightings     Tick {d}", .{ self.g.world.state.visits, self.g.world.state.sightings, self.g.world.clock.tick });
                try text(c, body, 14, r.x + 25, r.y + 72, sage, info);
                const items = if (watching)
                    @as([]const Action, &.{ .guide, .leave, .quit })
                else
                    @as([]const Action, &.{ .guide, .save, .load, .record, .replay, .fresh, .quit });
                for (items, 0..) |action, i| {
                    const row = rect(r.x + 22, r.y + 90 + f(i) * 44, r.w - 44, 39);
                    const label: []const u8, const symbol: Icon, const shortcut: []const u8 = switch (action) {
                        .guide => .{ "Field guide", .help, "F1" },
                        .save => .{ "Quick save", .save, "F5" },
                        .load => .{ "Restore quick save", .load, "F9" },
                        .record => .{ "Save replay", .download, "F6" },
                        .replay => .{ "Watch saved replay", .play, "F10" },
                        .leave => .{ "Leave replay", .undo, "" },
                        .fresh => .{ "New reserve", .undo, "" },
                        .quit => .{ "Quit", .close, "" },
                        else => unreachable,
                    };
                    try self.hits.add(row, action);
                    try c.box(row, 9, if (row.contains(self.mouse)) 0xd4e6c7ff else 0xe8efdeff);
                    try icon(c, symbol, point(row.x + 22, row.y + 20), 19, white);
                    try text(c, bold, 15, row.x + 45, row.y + 25, ink, label);
                    try c.label(body, 14, .init(row.x + row.w - 16, row.y + 25), .right, sage, shortcut);
                }
                if (!watching) try text(c, body, 13, r.x + 25, r.y + r.h - 39, sage, "Drop a .geo save or .geor replay into this window to open it.");
                try text(c, body, 13, r.x + 25, r.y + r.h - 18, sage, "Built with Geonomos    /    Simulation paused");
            },
            .guide => {
                const r = try self.popup("Field guide", 540, 464);
                const x = r.x + 25;
                try text(c, body, 16, x, r.y + 77, ink, "Open three connected lookouts and record 25 deer sightings.");
                try text(c, bold, 17, x, r.y + 117, pine, "Start on the east bank");
                try text(c, body, 15, x, r.y + 141, ink, "Drag a trail from the bridge into the clearing, then build a lookout");
                try text(c, body, 15, x, r.y + 162, ink, "beside it. Click water with Bridge to connect the two banks.");
                try text(c, bold, 17, x, r.y + 201, pine, "Bring guests closer to wildlife");
                try text(c, body, 15, x, r.y + 225, ink, "Each lookout adds room for four guests. Earn $5 per visit plus $7");
                try text(c, body, 15, x, r.y + 246, ink, "when deer are within 2.75 cells. Plant trees near a lookout.");
                try text(c, bold, 17, x, r.y + 285, pine, "Explore the reserve");
                const rows = [_][2][]const u8{
                    .{ "Drag or WASD", "Pan     /     Right drag or Q and E to orbit" },
                    .{ "Wheel or + and -", "Zoom     /     Home to reset the camera" },
                    .{ "V or B, then F", "Pick a guest or deer and follow them" },
                    .{ "1 through 8", "Choose a tool     /     Ctrl + Z to undo" },
                    .{ "Space   M   F11", "Pause, toggle sound, enter full screen" },
                };
                for (rows, 0..) |row, i| {
                    try text(c, bold, 14, x, r.y + 308 + f(i) * 20, sage, row[0]);
                    try text(c, body, 15, x + 144, r.y + 308 + f(i) * 20, ink, row[1]);
                }
                try self.button(rect(x, r.y + 405, r.w - 50, 40), .cancel, "Return to reserve", true);
            },
            else => {
                const heading = switch (self.state.modal) {
                    .fresh => "Start a new reserve?",
                    .load => "Restore quick save?",
                    .dropped => "Open this reserve?",
                    .adopt => "Continue from replay?",
                    .quit => "Leave Alder Reach?",
                    else => unreachable,
                };
                const r = try self.popup(heading, 436, 184);
                try text(c, body, 15, r.x + 24, r.y + 82, sage, "Unsaved progress in the current reserve will be lost.");
                try self.button(rect(r.x + 24, r.y + 115, 186, 44), .cancel, "Cancel", false);
                try self.button(rect(r.x + 225, r.y + 115, 186, 44), .accept, if (self.state.modal == .quit) "Quit" else "Continue", true);
            },
        }
    }
};

pub fn draw(c: *ui.Canvas, hits: *Hits, size: desktop.Size, game: *const reserve.Game, state: State) !void {
    c.clear();
    hits.count = 0;
    var screen = Screen{
        .c = c,
        .hits = hits,
        .g = game,
        .state = state,
        .w = f(size.width),
        .h = f(size.height),
        .edge = if (size.width < 1100) 12 else 20,
        .mouse = if (state.modal == .none) state.mouse else .init(-1, -1),
    };
    try screen.top();
    try screen.navigation();
    try screen.goals();
    if (state.replay) |progress| try screen.replay(progress) else try screen.toolbar();
    const y = screen.h - screen.edge - 92;
    if (state.selection) |selection| {
        try screen.details(selection, y);
    } else if (screen.hover_hint) |hint| {
        try screen.notice(.{ .text = hint }, screen.w / 2, y - 36);
    } else if (state.tool != .inspect) {
        try screen.notice(.{ .text = hints[@backingInt(state.tool)] }, screen.w / 2, y - 36);
    }
    if (state.preview) |p| try screen.notice(p, state.mouse.x, state.mouse.y - 53);
    if (state.note) |n| try screen.notice(n, screen.w / 2, screen.edge + 64);
    if (state.modal != .none) try screen.dialog();
}
