//! Alder Reach. The command line program and WebAssembly host both own a
//! Game. Camera, UI, wall clock and rendering do not participate in a tick.
const std = @import("std");
const geo = @import("geonomos");
const land = @import("land.zig");
const editor = @import("editor.zig");
const Paths = @import("paths.zig").Paths;
const Allocator = std.mem.Allocator;
const Id = geo.entity.Id;
const Walker = geo.motion.Walker;

pub const deer_count = 16;
pub const max_guests = 4 + 4 * land.max_towers;
pub const hz = 15;
const first_arrival = 23;
const arrival_interval = 26;
pub const limits = geo.snapshot.Limits{ .bytes = 32 * 1024, .slots = deer_count + max_guests, .events = 1 };
pub const Agent = struct {
    deer: bool = false,
    walk: Walker,
    goal: u32,
    wait: u16 = 0,
    dx: i8 = 1,
    dz: i8 = 0,

    pub fn position(self: Agent, s: *const land.State, alpha: f32) geo.geometry.Vec3 {
        var pos = self.walk.position(land.width, 1, alpha);
        const a = self.walk.cell;
        const b = self.walk.target;
        if (s.tiles[a] == .bridge or s.tiles[b] == .bridge) {
            const fraction = @min(1, (@as(f32, @floatFromInt(self.walk.elapsed)) + alpha) /
                @as(f32, @floatFromInt(@max(self.walk.duration, 1))));
            pos.y = s.floor(a) + (s.floor(b) - s.floor(a)) * fraction;
        } else pos.y = @floatCast(s.field().heightAt(pos.x, pos.z));
        return pos;
    }
    fn leave(self: *Agent, next: u32, travel: u16) !void {
        const i = self.walk.cell;
        self.dx = @intCast(@as(i32, @intCast(next % land.width)) - @as(i32, @intCast(i % land.width)));
        self.dz = @intCast(@as(i32, @intCast(next / land.width)) - @as(i32, @intCast(i / land.width)));
        try self.walk.depart(next, duration(i, next, travel));
    }
};

fn duration(from: u32, to: u32, travel: u16) u16 {
    const diagonal = from % land.width != to % land.width and from / land.width != to / land.width;
    return if (diagonal) travel * 14 / 10 else travel;
}

fn pace(id: Id) u16 {
    return @intCast(10 + id.slot % 4);
}

pub const Journey = struct { cells: []const u32, ticks: u32 };

const Event = enum(u8) { arrival };
pub const World = geo.World(land.State, Agent, Event, .{ .name = "ALDR".*, .version = 1 });

pub const Game = struct {
    world: World,
    paths: *Paths,
    scratch: *Paths,
    wildlife: geo.spatial.Index,
    history: editor.History,

    /// The world is transferred on success. Navigation and undo history are
    /// derived or transient. Neither belongs in a game checkpoint.
    fn open(a: Allocator, world: World) !Game {
        const paths = try Paths.create(a);
        errdefer paths.destroy();
        try paths.rebuild(&world.state);
        const scratch = try Paths.create(a);
        errdefer scratch.destroy();
        var wildlife = try geo.spatial.Index.init(a, land.width / 4, land.depth / 4, 4);
        errdefer wildlife.deinit();
        var game = Game{
            .world = world,
            .paths = paths,
            .scratch = scratch,
            .wildlife = wildlife,
            .history = .init(a),
        };
        try game.checkOccupants(paths, &world.state);
        try game.indexWildlife();
        return game;
    }

    pub fn init(a: Allocator) !Game {
        var world = try World.init(a, hz, land.seed, land.State.initial());
        errdefer world.deinit();
        try world.entities.reserve(limits.slots);
        const herd = [_]u32{
            land.cell(12, 8),  land.cell(14, 8),  land.cell(9, 12),  land.cell(13, 13),
            land.cell(22, 12), land.cell(25, 10), land.cell(27, 13), land.cell(27, 15),
            land.cell(21, 19), land.cell(22, 20), land.cell(25, 21), land.cell(24, 22),
            land.cell(12, 20), land.cell(11, 22), land.cell(6, 17),  land.cell(8, 15),
        };
        for (herd, 0..) |i, j| {
            _ = try world.entities.spawn(.{ .deer = true, .walk = .at(i), .goal = i, .wait = @intCast(j * 5), .dx = if (j % 2 == 1) -1 else 1 });
        }
        const start = [_]u32{
            land.cell(11, 11), land.cell(22, 16), land.cell(11, 14), land.cell(18, 17),
            land.cell(12, 16), land.cell(15, 17), land.cell(10, 17), land.cell(11, 17),
            land.lodge,
        };
        for (start, 0..) |i, j| {
            const goal = if (j % 2 == 0) land.cell(13, 9) else land.cell(25, 12);
            _ = try world.entities.spawn(.{ .walk = .at(i), .goal = goal, .wait = @intCast(j) });
        }
        _ = try world.scheduleAfter(first_arrival, .arrival);
        return open(a, world);
    }

    pub fn deinit(self: *Game) void {
        self.history.deinit();
        self.wildlife.deinit();
        self.paths.destroy();
        self.scratch.destroy();
        self.world.deinit();
        self.* = undefined;
    }

    pub fn save(self: *const Game, a: Allocator) ![]u8 {
        return self.world.save(a, limits);
    }

    pub fn load(a: Allocator, bytes: []const u8) !Game {
        var w = try World.load(a, bytes, limits);
        errdefer w.deinit();
        const c = w.clock;
        if (c.hz != hz or c.speed_milli > 4000 or c.pending > 120 or
            c.tick > std.math.maxInt(u64) - 1_000_000_000 or w.state.sightings > w.state.visits or
            w.queue.count() != 1 or w.queue.next_serial > std.math.maxInt(u64) - 1_000_000_000) return error.InvalidReserve;
        const event = w.queue.peek().?;
        if (event.tick <= c.tick or event.tick - c.tick > arrival_interval or
            w.queue.next_serial != event.serial + 1 or
            event.tick != first_arrival + @as(u128, event.serial) * arrival_interval) return error.InvalidReserve;
        for (w.state.corners) |h| if (!std.math.isFinite(h) or h < -1.5 or h > 5) return error.InvalidReserve;
        var deer: usize = 0;
        for (w.entities.rows()) |row| {
            const agent = row.value;
            if (!agent.walk.valid(land.width, land.depth) or agent.goal >= land.count or
                agent.wait > 120 or agent.walk.duration > 60 or (agent.wait != 0 and agent.walk.moving()) or
                @abs(agent.dx) > 1 or @abs(agent.dz) > 1 or (agent.dx == 0 and agent.dz == 0)) return error.InvalidReserve;
            if (agent.walk.moving()) {
                const from = land.point(agent.walk.cell);
                const to = land.point(agent.walk.target);
                if (@as(i32, to.x) - from.x != agent.dx or @as(i32, to.z) - from.z != agent.dz or
                    (agent.deer and agent.dx != 0 and agent.dz != 0)) return error.InvalidReserve;
            }
            if (agent.deer) deer += 1 else if (agent.goal != land.lodge and w.state.tiles[agent.goal] != .lookout)
                return error.InvalidReserve;
        }
        if (deer != deer_count) return error.InvalidReserve;
        try w.entities.reserve(limits.slots);
        return open(a, w);
    }

    fn checkOccupants(self: *const Game, paths: *const Paths, s: *const land.State) !void {
        for (self.world.entities.rows()) |row| {
            const a = row.value;
            if (!a.deer) {
                try paths.check(s, a.walk);
            } else if (s.wet(a.walk.cell) or s.wet(a.walk.target)) return error.Wildlife;
        }
    }

    fn prepare(self: *Game, edit: *const editor.Edit, reverse: bool) !land.State {
        var candidate = self.world.state;
        try edit.apply(&candidate, reverse);
        try self.scratch.rebuild(&candidate);
        try self.checkOccupants(self.scratch, &candidate);
        return candidate;
    }

    fn publish(self: *Game, candidate: land.State) void {
        self.world.state = candidate;
        std.mem.swap(*Paths, &self.scratch, &self.paths);
        for (self.world.entities.rowsMut()) |*row| {
            const a = &row.value;
            if (!a.deer and self.paths.destination(a.goal) == null) a.goal = land.lodge;
        }
    }

    /// Revalidate at commit time. The world may have advanced since preview.
    pub fn build(self: *Game, cmd: editor.Command, commit: bool) !u32 {
        const edit = &self.history.draft;
        try edit.stage(&self.world.state, cmd);
        const price = edit.price;
        const candidate = try self.prepare(edit, false);
        if (commit) {
            self.publish(candidate);
            self.history.record();
        }
        return price;
    }

    pub fn undo(self: *Game) !u32 {
        const edit = try self.history.last();
        const candidate = try self.prepare(edit, true);
        self.publish(candidate);
        self.history.pop();
        return edit.price;
    }

    pub fn guests(self: *const Game) usize {
        return self.world.entities.count() - deer_count;
    }

    fn indexWildlife(self: *Game) !void {
        var entries: [deer_count]geo.spatial.Entry = undefined;
        var n: usize = 0;
        for (self.world.entities.rows()) |row| {
            if (!row.value.deer) continue;
            const p = row.value.walk.position(land.width, 1, 0);
            entries[n] = .{ .id = row.id.slot, .x = p.x, .z = p.z };
            n += 1;
        }
        std.debug.assert(n == entries.len);
        try self.wildlife.rebuild(&entries);
    }

    pub fn nearby(self: *const Game, cell: u32) usize {
        const p = land.center(cell);
        return self.wildlife.count(.{ .x = p.x, .z = p.z, .radius = 2.75 }) catch unreachable;
    }

    fn wander(self: *const Game, id: Id, agent: *Agent) !void {
        const s = &self.world.state;
        var r = geo.rng.at(self.world.seed, id.key(), self.world.clock.tick, 2);
        // Deer stay near their home range and favor woodland over busy paths.
        var best: u64 = 0;
        var dest = agent.walk.cell;
        for (0..4) |dir| {
            const j = land.neighbor(agent.walk.cell, @intCast(dir)) orelse continue;
            if (s.wet(j)) continue;
            const dx = @as(i32, @intCast(j % land.width)) - @as(i32, @intCast(agent.goal % land.width));
            const dz = @as(i32, @intCast(j / land.width)) - @as(i32, @intCast(agent.goal / land.width));
            const distance: u32 = @intCast(dx * dx + dz * dz);
            if (distance > 25) continue;
            const score = r.below(80) + @as(u64, switch (s.tiles[j]) {
                .tree => 32,
                .grass => 20,
                .trail => 3,
                else => continue,
            }) + (25 - distance);
            if (score > best) {
                best = score;
                dest = j;
            }
        }
        if (dest != agent.walk.cell) try agent.leave(dest, @intCast(16 + r.below(10))) else agent.wait = 20;
    }

    /// The active segment is already committed. Trace the rest from its
    /// endpoint using the latest field, including time spent at a lookout.
    pub fn journey(self: *const Game, id: Id, cells: []u32) !?Journey {
        const a = self.world.entities.get(id) orelse return null;
        if (a.deer) return null;
        const field = self.paths.destination(a.goal).?;
        const path = (try field.trace(a.walk.target, cells)).?;
        // A stationary guest first spends a tick deciding to leave. A
        // moving guest departs the next cell on the same tick it arrives.
        var ticks: u32 = if (a.walk.moving()) a.walk.duration - a.walk.elapsed else a.wait + 1;
        for (path.cells[1..], 0..) |to, i| ticks += duration(path.cells[i], to, pace(id));
        return .{ .cells = path.cells, .ticks = ticks };
    }

    fn visit(self: *Game, a: *Agent, id: Id) !bool {
        const i = a.walk.cell;
        if (i == a.goal) {
            if (i == land.lodge) return true;
            const sighted = self.nearby(i) > 0;
            const s = &self.world.state;
            s.visits +|= 1;
            s.sightings +|= @intFromBool(sighted);
            s.funds +|= if (sighted) @as(u32, 12) else 5;
            a.goal = land.lodge;
            a.wait = 55;
            return false;
        }
        const field = self.paths.destination(a.goal).?;
        const to = (try field.step(i)).?.next;
        try a.leave(to, pace(id));
        return false;
    }

    pub fn step(self: *Game) !void {
        _ = try self.world.clock.step();
        try self.simulate();
    }

    pub fn update(self: *Game, ns: u64) !void {
        try self.world.clock.accumulate(ns);
        while (self.world.clock.take()) |_| try self.simulate();
    }

    fn simulate(self: *Game) !void {
        const w = &self.world;
        while (w.popDue()) |event| switch (event.value) {
            .arrival => {
                admit: {
                    if (self.guests() >= 4 + 4 * self.paths.len) break :admit;
                    var r = geo.rng.at(w.seed, event.serial, w.clock.tick, 1);
                    const tower = self.paths.towers[@intCast(r.below(self.paths.len))];
                    _ = w.entities.spawnBounded(.{ .walk = .at(land.lodge), .goal = tower }, limits.slots) catch |err| switch (err) {
                        error.PoolFull => break :admit,
                        else => return err,
                    };
                }
                _ = try w.scheduleAfter(arrival_interval, .arrival);
            },
        };

        for (w.entities.rowsMut()) |*row| {
            const a = &row.value;
            if (!a.deer) continue;
            if (a.wait != 0) {
                a.wait -= 1;
            } else if (a.walk.moving()) {
                if (a.walk.advance()) {
                    var r = geo.rng.at(w.seed, row.id.key(), w.clock.tick, 3);
                    a.wait = @intCast(15 + r.below(76));
                }
            } else try self.wander(row.id, a);
        }
        try self.indexWildlife();
        var departures: [max_guests]Id = undefined;
        var n: usize = 0;
        for (w.entities.rowsMut()) |*row| {
            const a = &row.value;
            if (a.deer) continue;
            if (a.wait != 0) {
                a.wait -= 1;
                continue;
            }
            if (a.walk.moving() and !a.walk.advance()) continue;
            if (try self.visit(a, row.id)) {
                departures[n] = row.id;
                n += 1;
            }
        }
        for (departures[0..n]) |id| _ = w.entities.remove(id);
    }
};
