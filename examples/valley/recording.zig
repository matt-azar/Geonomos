//! The same accepted input can be played by the CLI and the interactive
//! host. A session starts at a fresh world or a validated checkpoint.
const std = @import("std");
const geo = @import("geonomos");
const reserve = @import("reserve.zig");
const land = @import("land.zig");
const Command = @import("editor.zig").Command;
const Game = reserve.Game;
const Allocator = std.mem.Allocator;

// A null command is an undo. Previews and failed commands are never logged.
pub const Log = geo.replay.Log(?Command, .{ .name = "ARPL".*, .version = 1 });
pub const limits = geo.replay.Limits{
    .bytes = 1024 * 1024,
    .initial_bytes = reserve.limits.bytes,
    .entries = 32_000,
    .ticks = 24 * 60 * 60 * reserve.hz,
};

fn digest(g: *const Game, exact: bool) !u64 {
    // Read-only view. Hash the simulation only after an edit. At the end,
    // also verify the exact pause, speed, pending time and clock fraction.
    var view = g.world;
    if (!exact) view.clock = .{ .hz = view.clock.hz, .tick = view.clock.tick };
    const a = view.entities.allocator;
    const bytes = try view.save(a, reserve.limits);
    defer a.free(bytes);
    return geo.replay.fingerprint(bytes);
}

pub const Session = struct {
    game: Game,
    log: ?Log,

    /// Takes ownership of a newly constructed game, even on failure.
    pub fn start(a: Allocator, fresh: Game) !Session {
        var g = fresh;
        errdefer g.deinit();
        if (g.history.len != 0) return error.PendingHistory;
        const bytes = try g.save(a);
        defer a.free(bytes);
        return .{ .game = g, .log = try .init(a, g.world.clock.tick, bytes, limits) };
    }

    pub fn deinit(self: *Session) void {
        self.game.deinit();
        if (self.log) |*log| log.deinit();
        self.* = undefined;
    }

    fn record(self: *Session, cmd: ?Command) void {
        // An optional recording reaching its quota must never prevent play
        // or turn a successful edit into a reported construction failure.
        if (self.log) |*log| {
            const hash = digest(&self.game, false) catch return self.stop();
            log.append(self.game.world.clock.tick, cmd, hash) catch self.stop();
        }
    }

    fn stop(self: *Session) void {
        self.log.?.deinit();
        self.log = null;
    }

    pub fn build(self: *Session, cmd: Command, commit: bool) !u32 {
        const price = try self.game.build(cmd, commit);
        if (commit) self.record(cmd);
        return price;
    }
    pub fn undo(self: *Session) !u32 {
        const price = try self.game.undo();
        self.record(null);
        return price;
    }

    pub fn exportLog(self: *const Session, a: Allocator) ![]u8 {
        const log = if (self.log) |*l| l else return error.RecordingEnded;
        return log.save(a, .{ .clock = self.game.world.clock, .expected = try digest(&self.game, true) });
    }

    pub fn replay(a: Allocator, bytes: []const u8) !Session {
        var player = try Player.init(a, bytes);
        errdefer player.deinit();
        try player.advance(limits.ticks, limits.entries);
        return player.take();
    }
};

/// A separate candidate world. Keep the user's current session alive until
/// this reaches the verified terminal state and they choose to continue.
pub const Player = struct {
    game: Game,
    recording: Log.Loaded,
    cursor: Log.Cursor,
    done: bool = false,

    pub fn init(a: Allocator, bytes: []const u8) !Player {
        var loaded = try Log.load(a, bytes, limits);
        errdefer loaded.log.deinit();
        var g = try Game.load(a, loaded.log.initial);
        errdefer g.deinit();
        const end = loaded.end.clock;
        if (g.world.clock.tick != loaded.log.start or end.hz != reserve.hz or
            end.speed_milli > 4000 or end.pending > 120 or
            end.tick > std.math.maxInt(u64) - 1_000_000_000) return error.InvalidReplay;
        for (loaded.log.entries.items) |entry| {
            if (entry.action) |cmd| {
                if (cmd.tool == .inspect or cmd.start >= land.count or cmd.end >= land.count) return error.InvalidReplay;
            }
        }
        g.world.clock = .{ .hz = reserve.hz, .tick = loaded.log.start };
        return .{ .game = g, .recording = loaded, .cursor = loaded.log.cursor() };
    }

    pub fn deinit(self: *Player) void {
        self.game.deinit();
        self.recording.log.deinit();
        self.* = undefined;
    }

    /// Limit the work of a single UI frame even for a file full of commands
    /// at one tick. On error discard this player, leaving the session intact.
    pub fn advance(self: *Player, ticks: u64, commands: usize) !void {
        if (self.done) return;
        const clock = &self.game.world.clock;
        const end = self.recording.end;
        var left = ticks;
        var budget = commands;
        while (true) {
            while (self.cursor.index < self.cursor.entries.len and self.cursor.entries[self.cursor.index].tick == clock.tick) {
                if (budget == 0) return;
                const entry = (try self.cursor.next(clock.tick)).?;
                if (entry.action) |cmd| {
                    _ = try self.game.build(cmd, true);
                } else _ = try self.game.undo();
                if (try digest(&self.game, false) != entry.expected) return error.ReplayDiverged;
                budget -= 1;
            }
            if (clock.tick == end.clock.tick) {
                try self.cursor.finish();
                clock.* = end.clock;
                if (try digest(&self.game, true) != end.expected) return error.ReplayDiverged;
                self.done = true;
                return;
            }
            if (left == 0) return;
            try self.game.step();
            left -= 1;
        }
    }

    /// Continue from the verified endpoint, including the rebuilt undo list.
    pub fn take(self: *Player) Session {
        std.debug.assert(self.done);
        const session = Session{ .game = self.game, .log = self.recording.log };
        self.* = undefined;
        return session;
    }
};
