//! Game-specific native input and session management. No graphics context
//! is needed to exercise edits, camera control, saving or replay here.
const std = @import("std");
const geo = @import("geonomos");
const desk = @import("geonomos_desktop");
const land = @import("land.zig");
const editor = @import("editor.zig");
const reserve = @import("reserve.zig");
const inspection = @import("inspection.zig");
const recording = @import("recording.zig");
const hud = @import("hud.zig");

const Point = desk.ui.Point;
const Orbit = desk.Orbit;
const Action = hud.Action;
const Session = recording.Session;
const Game = reserve.Game;
const save_name = "alder-reach.geo";
const replay_name = "alder-reach.geor";

pub const Effect = enum { none, exit, fullscreen, sound, capture };
pub const Cue = enum { select, build, undo, error_note, success, visit };

const Drag = struct {
    button: desk.Button,
    start: Point,
    last: Point,
    moved: bool = false,
    mode: enum { control, turn, pan, edit, inspect },
    action: ?Action = null,
    cell: ?u32 = null,
};

fn home(size: desk.Size) Orbit {
    return .{
        .center = .init(17.25, 1.18, 14.8),
        .yaw = 0.48,
        .pitch = 0.71,
        .span = @max(18.1, 22 / size.aspect()),
        .min_span = 4,
        .max_span = 36,
        .bounds = .{ .left = 0, .right = land.width, .near_z = 0, .far_z = land.depth },
    };
}

pub fn reason(err: anyerror) []const u8 {
    return switch (err) {
        error.NeedsTrail => "Keep every lookout connected to the lodge",
        error.InUse => "A guest is using this route",
        error.NeedsBridge => "Use a bridge to cross water",
        error.NoChange => "Nothing to change here",
        error.TooExpensive => "Insufficient funds",
        error.Entrance => "The lodge must stay open",
        error.Occupied => "Choose an open cell",
        error.OnWater => "Choose dry ground",
        error.TooSteep => "Choose gentler terrain",
        error.Foundation => "Move away from foundations and bridges",
        error.Wildlife => "A deer needs dry ground here",
        error.BrokenBridge => "Clear the bridge before its approaches",
        error.LastTower => "Keep at least one lookout",
        error.TowerLimit => "The reserve can hold eight lookouts",
        error.SelectRiver => "Select a river cell",
        error.NoBank => "Select water between two banks",
        error.TooWide => "Choose a narrower crossing",
        error.Flooded => "Keep trees and paths on dry ground",
        error.EmptyHistory => "No construction to undo",
        error.FileNotFound => "No saved file found",
        error.RecordingEnded => "Recording limit reached. Please save the reserve.",
        error.WriteFailed, error.NoSpaceLeft, error.AccessDenied => "Could not write the file",
        error.OutOfMemory => "Out of memory",
        else => "Could not complete that action",
    };
}

pub const Client = struct {
    a: std.mem.Allocator,
    io: std.Io,
    dir: std.Io.Dir,
    session: Session,
    player: ?recording.Player = null,
    candidate: ?Session = null,
    skip: bool = false,
    revision: u64 = 1,

    size: desk.Size,
    orbit: Orbit,
    selection: ?inspection.Selection = null,
    following: bool = false,
    tool: editor.Tool = .inspect,
    modal: hud.Modal = .none,
    pointer: Point = .{ .x = -1, .y = -1 },
    drag: ?Drag = null,
    held: [128]bool = @splat(false),
    hits: hud.Hits = .{},
    message: ?hud.Notice = null,
    life: u64 = 0,
    sound: bool = false,
    cue: ?Cue = null,
    price: [48]u8 = undefined,

    pub fn init(a: std.mem.Allocator, io: std.Io, dir: std.Io.Dir, size: desk.Size) !Client {
        if (!size.valid()) return error.InvalidSize;
        return .{ .a = a, .io = io, .dir = dir, .session = try .start(a, try Game.init(a)), .size = size, .orbit = home(size) };
    }
    pub fn deinit(self: *Client) void {
        if (self.candidate) |*s| s.deinit();
        if (self.player) |*p| p.deinit();
        self.session.deinit();
        self.* = undefined;
    }
    pub fn game(self: *Client) *Game {
        return if (self.player) |*p| &p.game else &self.session.game;
    }
    pub fn notice(self: *Client, label: []const u8, bad: bool) void {
        self.message = .{ .text = label, .bad = bad };
        self.life = 2400 * std.time.ns_per_ms;
        if (bad) self.cue = .error_note;
    }
    fn clearInspection(self: *Client) void {
        self.selection = null;
        self.following = false;
    }
    fn cancelGesture(self: *Client) void {
        self.drag = null;
        @memset(&self.held, false);
    }
    fn dialog(self: *Client, mode: hud.Modal) void {
        self.cancelGesture();
        if (self.candidate) |*s| s.deinit();
        self.candidate = null;
        self.modal = mode;
    }
    fn reset(self: *Client) void {
        self.dialog(.none);
        self.tool = .inspect;
        self.clearInspection();
        self.orbit = home(self.size);
        self.skip = false;
        self.message = null;
        self.revision +%= 1;
    }
    fn replace(self: *Client, next: Session) void {
        self.session.deinit();
        self.session = next;
        self.reset();
    }
    fn leave(self: *Client, adopt: bool) void {
        const p = if (self.player) |*v| v else return;
        if (adopt) {
            if (!p.done) return;
            self.session.deinit();
            self.session = p.take();
        } else p.deinit();
        self.player = null;
        self.reset();
        self.notice(if (adopt) "Continuing from replay" else "Returned to your reserve", false);
    }

    fn save(self: *Client, replay: bool) !void {
        if (self.player != null) return error.InReplay;
        const bytes = if (replay) try self.session.exportLog(self.a) else try self.session.game.save(self.a);
        defer self.a.free(bytes);
        try geo.snapshot.replace(self.dir, self.io, if (replay) replay_name else save_name, bytes);
        self.notice(if (replay) "Replay saved" else "Reserve saved", false);
        self.cue = .success;
    }

    /// Validate the candidate completely before letting it replace the live
    /// reserve. During a replay the live reserve remains owned and paused.
    pub fn open(self: *Client, dir: std.Io.Dir, name: []const u8, replay: bool, confirm: bool) !void {
        if (self.player != null) return error.InReplay;
        const limit = if (replay) recording.limits.bytes else reserve.limits.bytes;
        const data = try dir.readFileAlloc(self.io, name, self.a, .limited(limit + 1));
        defer self.a.free(data);
        if (replay) {
            var p = try recording.Player.init(self.a, data);
            errdefer p.deinit();
            try p.advance(0, 32);
            self.reset();
            self.player = p;
        } else {
            const next = try Session.start(self.a, try Game.load(self.a, data));
            if (confirm) {
                self.dialog(.dropped);
                self.candidate = next;
            } else {
                self.replace(next);
                self.notice("Reserve restored", false);
            }
        }
    }

    fn choose(self: *Client, tool: editor.Tool) void {
        if (self.player != null and tool != .inspect) return;
        self.clearInspection();
        self.drag = null;
        self.tool = tool;
    }
    fn cycle(self: *Client, deer: bool) void {
        const current = if (self.selection) |s| s.subject else null;
        const g = self.game();
        const id = inspection.nextActor(g, current, deer) orelse return self.notice("No guests in the reserve", false);
        self.tool = .inspect;
        self.drag = null;
        self.selection = .{ .cell = g.world.entities.get(id).?.walk.cell, .subject = id };
        self.cue = .select;
    }
    fn track(self: *Client) void {
        const selection = if (self.selection) |*value| value else return;
        const id = selection.subject orelse return;
        const actor = inspection.observe(self.game(), id) orelse {
            self.clearInspection();
            self.notice("Your guest has left the reserve", false);
            return;
        };
        selection.cell = actor.cell;
        if (self.following) {
            self.orbit.center = actor.position.plus(.init(0, if (actor.deer != 0) 0.48 else 0.36, 0));
            self.orbit.clamp();
        }
    }
    fn speed(self: *Client, factor: u16) !void {
        if (self.player) |*p| {
            if (p.done) return;
            self.skip = false;
        }
        const clock = &self.game().world.clock;
        if (factor == 0) {
            clock.paused = !clock.paused;
        } else {
            try clock.setSpeed(factor * 1000);
            clock.paused = false;
        }
    }
    fn doAction(self: *Client, op: Action) !Effect {
        if (self.player != null) switch (op) {
            .trail, .bridge, .lookout, .tree, .raise, .lower, .clear, .undo, .save, .load, .record, .replay, .fresh => return .none,
            else => {},
        };
        self.cue = .select;
        switch (op) {
            .inspect, .trail, .bridge, .lookout, .tree, .raise, .lower, .clear => self.choose(@fromBackingInt(@intCast(@backingInt(op)))),
            .undo => {
                _ = try self.session.undo();
                self.revision +%= 1;
                self.cue = .undo;
                self.clearInspection();
                self.notice("Construction undone", false);
            },
            .pause => try self.speed(0),
            .one => try self.speed(1),
            .two => try self.speed(2),
            .four => try self.speed(4),
            .sound => return .sound,
            .menu => self.dialog(.menu),
            .guide => self.dialog(.guide),
            .north => self.orbit.yaw = 0,
            .zoom_in => self.orbit.zoom(self.size, 0.8, null),
            .zoom_out => self.orbit.zoom(self.size, 1.25, null),
            .home => {
                self.following = false;
                self.orbit = home(self.size);
            },
            .follow => if (self.selection != null and self.selection.?.subject != null) {
                self.following = !self.following;
                if (self.following) self.orbit.span = @min(6.8, self.orbit.span);
                self.track();
            },
            .dismiss => self.clearInspection(),
            .save, .record => {
                self.dialog(.none);
                try self.save(op == .record);
            },
            .load => self.dialog(.load),
            .replay => {
                self.dialog(.none);
                try self.open(self.dir, replay_name, true, false);
            },
            .leave => self.leave(false),
            .skip => self.skip = true,
            .adopt => if (self.player != null and self.player.?.done) self.dialog(.adopt),
            .fresh => self.dialog(.fresh),
            .quit => self.dialog(.quit),
            .cancel => self.dialog(.none),
            .accept => {
                const mode = self.modal;
                self.modal = .none;
                switch (mode) {
                    .none, .menu, .guide => {},
                    .fresh => self.replace(try Session.start(self.a, try Game.init(self.a))),
                    .load => try self.open(self.dir, save_name, false, false),
                    .dropped => {
                        const next = self.candidate orelse return error.NoFile;
                        self.candidate = null;
                        self.replace(next);
                        self.notice("Reserve restored", false);
                    },
                    .quit => return .exit,
                    .adopt => self.leave(true),
                }
            },
        }
        return .none;
    }

    pub fn action(self: *Client, button: Action) Effect {
        return self.doAction(button) catch |err| {
            self.notice(if (err == error.FileNotFound) reason(err) else switch (button) {
                .accept, .replay => "Invalid save or replay. Your current reserve is intact.",
                else => reason(err),
            }, true);
            return .none;
        };
    }

    fn selectedCell(self: *Client) ?u32 {
        if (self.pointer.x < 0 or self.pointer.y < 0 or self.pointer.x >= f(self.size.width) or
            self.pointer.y >= f(self.size.height) or self.hits.at(self.pointer) != null) return null;
        const p = Orbit.ndc(self.pointer, self.size);
        const camera = self.orbit.view(self.size) catch return null;
        return inspection.pick(&self.game().world.state, camera, p.x, p.y);
    }

    fn command(self: *Client) ?editor.Command {
        if (self.tool == .inspect or self.player != null or self.modal != .none) return null;
        const at = self.selectedCell() orelse return null;
        var start = at;
        if (self.drag) |d| {
            if (d.mode != .edit) return null;
            if (self.tool == .trail or self.tool == .clear or self.tool == .tree) start = d.cell orelse return null;
        }
        return .{ .start = start, .end = at, .tool = self.tool };
    }

    pub const Mark = struct {
        cmd: ?editor.Command = null,
        ok: bool = true,
        preview: ?hud.Notice = null,
    };

    pub fn preview(self: *Client) Mark {
        if (self.selection) |s| {
            if (s.subject == null) return .{ .cmd = .{ .tool = .inspect, .start = s.cell, .end = s.cell } };
        }
        const cmd = self.command() orelse return .{};
        const cost = self.session.build(cmd, false) catch |err| {
            return .{ .cmd = cmd, .ok = false, .preview = .{ .text = reason(err), .bad = true } };
        };
        const value = if (cost == 0) "Free" else std.fmt.bufPrint(&self.price, "${d}", .{cost}) catch unreachable;
        return .{ .cmd = cmd, .preview = .{ .text = value } };
    }

    fn move(self: *Client, p: Point) void {
        self.pointer = p;
        const d = if (self.drag) |*item| item else return;
        if (!d.moved and @abs(d.start.x - p.x) < 4 and @abs(d.start.y - p.y) < 4) return;
        d.moved = true;
        const dx = p.x - d.last.x;
        const dy = p.y - d.last.y;
        d.last = p;
        switch (d.mode) {
            .inspect, .pan => {
                self.following = false;
                self.orbit.pan(self.size, dx, dy);
            },
            .turn => self.orbit.turn(-dx * 0.006, dy * 0.005),
            .control, .edit => {},
        }
    }

    fn down(self: *Client, b: desk.Button, p: Point) void {
        self.pointer = p;
        if (self.drag != null) return;
        var d = Drag{ .button = b, .start = p, .last = p, .mode = .control };
        if (self.hits.at(p)) |hit| {
            if (b == .left) d.action = hit.action;
        } else if (self.modal == .none) {
            switch (b) {
                .left => {
                    if (self.tool == .inspect) {
                        d.mode = .inspect;
                    } else {
                        d.cell = self.selectedCell() orelse return;
                        d.mode = .edit;
                    }
                },
                .middle => d.mode = .pan,
                .right => d.mode = .turn,
                else => return,
            }
        }
        self.drag = d;
    }
    fn up(self: *Client, b: desk.Button, p: Point) Effect {
        if (self.drag == null or self.drag.?.button != b) return .none;
        self.move(p);
        const d = self.drag.?;
        defer self.drag = null;
        switch (d.mode) {
            .control => {
                const hit = self.hits.at(p) orelse return .none;
                const button = d.action orelse return .none;
                if (hit.action == button) return self.action(button);
            },
            .inspect => {
                if (d.moved or self.hits.at(p) != null) return .none;
                const ndc = Orbit.ndc(p, self.size);
                const camera = self.orbit.view(self.size) catch return .none;
                self.clearInspection();
                self.selection = inspection.inspect(self.game(), camera, ndc.x, ndc.y);
                if (self.selection != null) self.cue = .select;
            },
            .edit => {
                const cmd = self.command() orelse return .none;
                _ = self.session.build(cmd, true) catch |err| {
                    self.notice(reason(err), true);
                    return .none;
                };
                self.cue = .build;
                self.message = null;
                self.revision +%= 1;
            },
            .turn, .pan => {},
        }
        return .none;
    }

    fn key(self: *Client, k: anytype) Effect {
        const code = k.code;
        const index = @backingInt(code);
        if (index >= 0 and index < self.held.len and (!k.pressed or self.modal == .none)) {
            self.held[@intCast(index)] = k.pressed and !k.shortcut;
        }
        if (!k.pressed or (k.repeat and code != .equals and code != .minus)) return .none;
        if (code == .f11) return .fullscreen;
        if (code == .f12) return .capture;
        if (code == .m and !k.shortcut) return self.action(.sound);
        if (self.modal != .none) {
            if (code == .escape) return self.action(.cancel);
            if (code == .enter and self.modal != .menu and self.modal != .guide) return self.action(.accept);
            return .none;
        }
        if (k.shortcut) return switch (code) {
            .z => if (!k.shift) self.action(.undo) else .none,
            .s => self.action(.save),
            else => .none,
        };
        if (index >= @backingInt(desk.Key.one) and index <= @backingInt(desk.Key.eight)) {
            return self.action(@fromBackingInt(@intCast(index - @backingInt(desk.Key.one))));
        }
        switch (code) {
            .space => return self.action(.pause),
            .escape => {
                if (self.drag != null) self.cancelGesture() else if (self.selection != null or self.tool != .inspect) self.choose(.inspect) else if (self.player != null) self.leave(false) else self.dialog(.menu);
            },
            .home => return self.action(.home),
            .f => return self.action(.follow),
            .v => self.cycle(false),
            .b => self.cycle(true),
            .equals => return self.action(.zoom_in),
            .minus => return self.action(.zoom_out),
            .f1, .h => return self.action(.guide),
            .f5 => return self.action(.save),
            .f6 => return self.action(.record),
            .f9 => return self.action(.load),
            .f10 => return self.action(.replay),
            .period => if (self.player == null and self.game().world.clock.paused) {
                self.game().step() catch self.notice("Unable to step", true);
            },
            else => {},
        }
        return .none;
    }

    /// Build hit regions before dispatching initial input, after a resize
    /// and again if a click changes overlays during an event burst.
    pub fn event(self: *Client, ev: desk.Event) Effect {
        switch (ev) {
            .quit => return self.action(.quit),
            .resized => self.cancelGesture(),
            .focused => |focused| if (!focused) {
                self.cancelGesture();
                self.pointer = .init(-1, -1);
            },
            .move => |p| self.move(.from(p)),
            .button => |b| if (b.pressed) self.down(b.button, .from(b.at)) else return self.up(b.button, .from(b.at)),
            .wheel => |steps| if (self.modal == .none and self.hits.at(self.pointer) == null) {
                const anchor = if (self.following or self.pointer.x < 0) null else self.pointer;
                self.orbit.zoom(self.size, @exp(std.math.clamp(-steps * 0.16, -0.75, 0.75)), anchor);
            },
            .key => |k| return self.key(k),
            .file => |name| {
                if (self.player != null or self.modal != .none) return .none;
                const replay = std.mem.endsWith(u8, name, ".geor");
                if (!replay and !std.mem.endsWith(u8, name, ".geo")) {
                    self.notice("Drop a .geo save or .geor replay", true);
                    return .none;
                }
                self.open(.cwd(), name, replay, true) catch self.notice("Could not open file. Your current reserve is intact.", true);
            },
        }
        return .none;
    }

    fn axis(self: *const Client, a: desk.Key, b: desk.Key) f32 {
        return if (self.held[@intCast(@backingInt(a))] or self.held[@intCast(@backingInt(b))]) 1 else 0;
    }
    fn scroll(self: *Client, dt: f32) void {
        const turn = self.axis(.e, .e) - self.axis(.q, .q);
        const x = self.axis(.a, .left) - self.axis(.d, .right);
        const y = self.axis(.w, .up) - self.axis(.s, .down);
        if (turn != 0) self.orbit.turn(turn * dt * 1.6, 0);
        if (x != 0 or y != 0) {
            const k = dt * f(self.size.height) * 0.63;
            self.following = false;
            self.orbit.pan(self.size, x * k, y * k);
        }
    }

    pub fn update(self: *Client, ns: u64) !void {
        if (self.modal != .none) return;
        self.life -|= ns;
        if (self.life == 0) self.message = null;
        const seconds = @as(f32, @floatFromInt(@min(ns, 100 * std.time.ns_per_ms))) / std.time.ns_per_s;
        self.scroll(seconds);
        const g = self.game();
        const old = g.world.state.sightings;
        if (self.player) |*p| {
            const clock = &p.game.world.clock;
            if (!p.done and (self.skip or !clock.paused)) {
                if (!self.skip) try clock.accumulate(ns);
                const before = p.cursor.index;
                p.advance(if (self.skip) 600 else @min(120, clock.pending), 32) catch {
                    self.leave(false);
                    self.notice("Replay diverged. Your current reserve is intact.", true);
                    return;
                };
                if (p.cursor.index != before) self.revision +%= 1;
                if (p.done) self.skip = false;
            }
        } else try g.update(ns);
        if (g.world.state.sightings != old and self.cue == null) self.cue = .visit;
        self.track();
    }

    pub fn layout(self: *Client, c: *desk.ui.Canvas, mark: Mark) !void {
        const camera = try self.orbit.view(self.size);
        var state = hud.State{
            .mouse = self.pointer,
            .tool = self.tool,
            .modal = self.modal,
            .sound = self.sound,
            .follow = self.following,
            .camera = camera,
            .yaw = self.orbit.yaw,
            .note = self.message,
            .selection = self.selection,
            .preview = mark.preview,
        };
        if (self.player) |*p| {
            const start = p.recording.log.start;
            const elapsed: f32 = @floatFromInt(p.game.world.clock.tick - start);
            const end: f32 = @floatFromInt(@max(1, p.recording.end.clock.tick - start));
            state.replay = if (p.done) 1 else elapsed / end;
            state.verified = p.done;
            state.skipping = self.skip;
        }
        try hud.draw(c, &self.hits, self.size, self.game(), state);
    }
};

fn f(n: i32) f32 {
    return @floatFromInt(n);
}

const t = std.testing;

pub fn pixel(self: *Client, col: u32, row: u32) !desk.Point {
    const index = land.cell(col, row);
    const s = &self.game().world.state;
    const pos = land.center(index).plus(.init(0, @max(0, s.floor(index)), 0));
    const p = try self.orbit.project(self.size, pos);
    return .{ .x = @intFromFloat(@round(p.x)), .y = @intFromFloat(@round(p.y)) };
}

test "native drag and click build the reference expansion and survive save, load, undo and replay" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var c = try Client.init(t.allocator, t.io, dir.dir, .{ .width = 1280, .height = 800 });
    defer c.deinit();
    var canvas = desk.ui.Canvas.init(t.allocator, 1024, 1024);
    defer canvas.deinit();
    try c.layout(&canvas, .{});
    const a = try pixel(&c, 22, 17);
    const b = try pixel(&c, 22, 20);
    const end = try pixel(&c, 22, 21);
    _ = c.event(.{ .key = .{ .code = .two, .pressed = true } });
    _ = c.event(.{ .button = .{ .button = .left, .pressed = true, .at = a } });
    _ = c.event(.{ .move = b });
    try t.expectEqualStrings("$15", c.preview().preview.?.text);
    try t.expectEqual(480, c.game().world.state.funds);
    _ = c.event(.{ .button = .{ .button = .left, .pressed = false, .at = b } });
    try t.expectEqual(465, c.game().world.state.funds);
    _ = c.event(.{ .key = .{ .code = .four, .pressed = true } });
    _ = c.event(.{ .button = .{ .button = .left, .pressed = true, .at = end } });
    try t.expectEqualStrings("$95", c.preview().preview.?.text);
    _ = c.event(.{ .button = .{ .button = .left, .pressed = false, .at = end } });
    try t.expectEqual(370, c.game().world.state.funds);
    try t.expectEqual(3, c.game().paths.len);
    _ = c.action(.save);
    _ = c.action(.undo);
    try t.expectEqual(2, c.game().paths.len);
    _ = c.action(.load);
    try c.update(std.time.ns_per_s);
    try t.expectEqual(0, c.game().world.clock.tick);
    _ = c.action(.accept);
    try t.expectEqual(3, c.game().paths.len);
    for (0..60) |_| try c.update(std.time.ns_per_s);
    const bytes = try c.game().save(t.allocator);
    defer t.allocator.free(bytes);
    try t.expectEqual(0x40306e42, std.mem.readInt(u32, bytes[16..20], .little));
    _ = c.action(.record);
    _ = c.action(.fresh);
    _ = c.action(.accept);
    _ = c.action(.replay);
    try t.expect(c.player != null);
    _ = c.action(.adopt);
    try t.expectEqual(.none, c.modal);
    _ = c.action(.skip);
    try c.update(0);
    try t.expectEqual(600, c.game().world.clock.tick);
    _ = c.action(.leave);
    try t.expectEqual(0, c.game().world.clock.tick);
    _ = c.action(.replay);
    _ = c.action(.skip);
    try c.update(0);
    try c.update(0);
    try t.expect(c.player.?.done);
    _ = c.action(.adopt);
    _ = c.action(.accept);
    try t.expect(c.player == null);
    const same = try c.game().save(t.allocator);
    defer t.allocator.free(same);
    try t.expectEqualSlices(u8, bytes, same);
}

test "focus loss and UI clicks cancel edits, a bad save cannot replace a running session" {
    var dir = t.tmpDir(.{});
    defer dir.cleanup();
    var c = try Client.init(t.allocator, t.io, dir.dir, .{ .width = 1280, .height = 800 });
    defer c.deinit();
    var canvas = desk.ui.Canvas.init(t.allocator, 1024, 1024);
    defer canvas.deinit();
    try c.layout(&canvas, .{});
    const a = try pixel(&c, 22, 17);
    const b = try pixel(&c, 22, 20);
    _ = c.action(.trail);
    _ = c.event(.{ .button = .{ .button = .left, .pressed = true, .at = a } });
    _ = c.event(.{ .focused = false });
    _ = c.event(.{ .button = .{ .button = .left, .pressed = false, .at = b } });
    try t.expectEqual(0, c.game().history.len);
    _ = c.event(.{ .button = .{ .button = .left, .pressed = true, .at = a } });
    _ = c.event(.{ .button = .{ .button = .left, .pressed = false, .at = .{ .x = 400, .y = 734 } } });
    try t.expectEqual(0, c.game().history.len);
    try c.update(std.time.ns_per_s);
    try geo.snapshot.replace(dir.dir, t.io, save_name, "invalid");
    _ = c.action(.load);
    _ = c.action(.accept);
    try t.expect(c.message.?.bad);
    try t.expectEqual(15, c.game().world.clock.tick);
    _ = c.event(.{ .key = .{ .code = .b, .pressed = true } });
    _ = c.event(.{ .key = .{ .code = .f, .pressed = true } });
    try t.expect(c.following);
    try c.update(16_000_000);
    _ = c.event(.{ .key = .{ .code = .d, .pressed = true } });
    try c.update(16_000_000);
    try t.expect(!c.following);
}
