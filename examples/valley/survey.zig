//! Live reserve heatmap and frame statistics. Neither enters a replay.
const geo = @import("geonomos");
const desk = @import("geonomos_desktop");
const std = @import("std");
const ui = desk.ui;
const land = @import("land.zig");
const atlas = @import("atlas.zig");
const Client = @import("client.zig").Client;
fn f(x: anytype) f32 {
    return @floatFromInt(x);
}
const Keys = geo.bindings.Map(&.{
    .{ .action = 1, .contexts = 1, .keys = .{ @intCast(@backingInt(desk.Key.g)), 0, 0 } },
    .{ .action = 2, .contexts = 1, .keys = .{ @intCast(@backingInt(desk.Key.p)), 0, 0 } },
});
pub const Panel = struct {
    keys: Keys = .{},
    open: bool = false,
    profile: bool = false,
    samples: geo.profile.Window(240) = .{},
    view: ?geo.overlay.View = null,
    zoom: f32 = 1,
    pointer: geo.overlay.Point = .{ .x = 0, .y = 0 },

    fn fit(self: *Panel, size: desk.Size) !void {
        const width = @floor(@min(720, @min(f(size.width) - 112, (f(size.height) - 226) * 1.25)) / 40) * 40;
        const h = width * 0.8;
        self.view = try geo.overlay.View.init(.{ .x = @floor((f(size.width) - width) / 2), .y = @floor((f(size.height) - h) / 2) + 4, .w = width, .h = h }, land.width, land.depth);
        self.zoom = 1;
    }
    pub fn event(self: *Panel, s: *Client, ev: desk.Event) !bool {
        if (s.modal != .none) {
            self.open = false;
            return false;
        }
        if (ev == .key and ev.key.pressed and !ev.key.repeat and !ev.key.shortcut and s.drag == null) {
            const key = std.math.cast(u32, @backingInt(ev.key.code)) orelse return false;
            switch (self.keys.hit(1, key) orelse 0) {
                1 => {
                    self.open = !self.open;
                    if (self.open) {
                        try self.fit(s.size);
                        @memset(&s.held, false);
                    }
                    return true;
                },
                2 => {
                    self.profile = !self.profile;
                    return true;
                },
                else => {},
            }
        }
        if (!self.open) return false;
        switch (ev) {
            .resized => {
                self.view = null;
                return false;
            },
            .move => |p| self.pointer = .{ .x = f(p.x), .y = f(p.y) },
            .wheel => |steps| {
                if (self.view) |*v| {
                    if (v.unproject(self.pointer) == null) return true;
                    self.zoom = std.math.clamp(self.zoom * @exp(steps * 0.18), 1, 6);
                    v.zoom(self.zoom, self.pointer);
                }
            },
            .button => |b| {
                if (!b.pressed) return true;
                if (b.button == .left) {
                    if (self.view) |v| if (v.unproject(.{ .x = f(b.at.x), .y = f(b.at.y) })) |at| {
                        s.orbit.center.x = at.x;
                        s.orbit.center.z = at.y;
                        s.orbit.clamp();
                        s.following = false;
                    };
                }
                self.open = false;
            },
            .key => |k| {
                if (k.code == .f12 or k.code == .f11 or !k.pressed) return false;
                if (k.code == .escape) self.open = false;
                if (k.code == .home) try self.fit(s.size);
            },
            .focused, .quit => return false,
            else => {
                self.open = false;
                return false;
            },
        }
        return true;
    }
    pub fn draw(self: *Panel, s: *Client, c: *ui.Canvas) !void {
        if (s.modal != .none) return;
        if (self.profile and self.samples.len != 0) {
            var scratch: [240]u64 = undefined;
            const r = try self.samples.report(33 * std.time.ns_per_ms, &scratch);
            var buf: [128]u8 = undefined;
            const line = try std.fmt.bufPrint(&buf, "Frame  {d:.1} ms    P95  {d:.1} ms    Peak  {d} triangles", .{ r.frame.mean / 1e6, @as(f64, @floatFromInt(r.frame.p95)) / 1e6, r.max_triangles });
            const w = atlas.body.measure(14, line) + 32;
            const x = (f(s.size.width) - w) / 2;
            try c.box(.init(x, 67, w, 30), 10, 0x112e2eff);
            try c.label(&atlas.body, 14, .init(x + 16, 87), .left, 0xfff8ddff, line);
        }
        if (!self.open) return;
        if (self.view == null) try self.fit(s.size);
        const v = self.view.?;
        const r = v.screen;
        const g = s.game();
        var heat: [land.count]f32 = @splat(0);
        for (g.world.entities.rows()) |row| {
            if (!row.value.deer) try geo.overlay.deposit(&heat, land.width, row.value.walk.cell, 2, 1);
        }
        try c.box(.init(0, 0, f(s.size.width), f(s.size.height)), 0, 0x09252288);
        try c.box(.init(r.x - 22, r.y - 62, r.w + 44, r.h + 130), 18, 0xfff6deff);
        try c.label(&atlas.bold, 22, .init(r.x, r.y - 23), .left, 0x163e35ff, "Visitor activity");
        try c.label(&atlas.body, 14, .init(r.x + r.w, r.y - 24), .right, 0x386053ff, "G  /  Close");
        for (g.world.state.tiles, 0..) |tile, i| {
            const box = v.tile(i) orelse continue;
            const color: u32 = switch (tile) {
                .tree => 0x39735bff,
                .lodge, .lookout => 0x452f25ff,
                .bridge, .trail => 0xf8df9dff,
                .grass => if (g.world.state.wet(@intCast(i))) 0x4a9cb5ff else 0x99bc78ff,
            };
            const rect = ui.Rect.init(box.x, box.y, box.w, box.h);
            try c.box(rect, 0, color);
            if (heat[i] > 0) try c.box(rect, 0, 0xf16534_00 | @as(u32, @intFromFloat(@min(242, heat[i] * 100))));
        }
        for (g.world.entities.rows()) |row| {
            const pos = row.value.position(&g.world.state, 0);
            const mark = v.marker(.{ .x = pos.x, .y = pos.z }, 4) orelse continue;
            const rect = ui.Rect.init(mark.x, mark.y, mark.w, mark.h);
            try c.box(rect, 4, 0x17362cff);
            try c.box(rect.inset(1.2), 3, if (row.value.deer) 0xffce5aff else 0xffffffff);
        }
        const y = r.y + r.h;
        for ([_]u32{ 0x386254ff, 0xeaa622ff, 0xf16534ff }, [_][]const u8{ "Visitors", "Deer", "Crowds" }, 0..) |color, name, i| {
            const x = r.x + f(i) * 100;
            try c.box(.init(x, y + 15, 10, 10), 5, color);
            if (i == 0) try c.box(.init(x + 2, y + 17, 6, 6), 3, 0xffffffff);
            try c.label(&atlas.bold, 14, .init(x + 16, y + 25), .left, 0x17362cff, name);
        }
        try c.label(&atlas.body, 13, .init(r.x, y + 49), .left, 0x386053ff, "Click to center     Scroll to zoom     Home to reset");
    }
};
