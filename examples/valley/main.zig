//! A headless runner for exactly the same reserve as the interactive example.
const std = @import("std");
const geo = @import("geonomos");
const reserve = @import("reserve.zig");
const recording = @import("recording.zig");
const Session = recording.Session;
const Game = reserve.Game;
const land = @import("land.zig");
const cell = land.cell;
const editor = @import("editor.zig");
const t = std.testing;

const usage =
    \\zig build valley -- [--expand] [--ticks N] [--load FILE | --replay FILE] [--save FILE] [--record FILE]
    \\Run 900 ticks by default. --expand adds an eastern trail and a lookout.
    \\--ticks 0 only inspects or edits the starting state.
    \\--replay verifies and stops at the recorded end unless extra ticks are requested.
    \\--record exports a replay from the start of this session.
    \\
;

fn expand(game: anytype) !void {
    _ = try game.build(.{ .tool = .trail, .start = cell(22, 17), .end = cell(22, 20) }, true);
    _ = try game.build(single(.lookout, cell(22, 21)), true);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var load: ?[]const u8 = null;
    var save: ?[]const u8 = null;
    var replay: ?[]const u8 = null;
    var record: ?[]const u8 = null;
    var ticks: ?u32 = null;
    var extend = false;
    var i: usize = 1;
    while (i < args.len) : (i += 1) {
        const option = args[i];
        if (std.mem.eql(u8, option, "--help")) return std.debug.print("{s}", .{usage});
        if (std.mem.eql(u8, option, "--expand")) {
            extend = true;
            continue;
        }
        i += 1;
        if (i >= args.len) return error.MissingValue;
        const v = args[i];
        if (std.mem.eql(u8, option, "--ticks")) {
            ticks = try std.fmt.parseInt(u32, v, 10);
        } else if (std.mem.eql(u8, option, "--load")) {
            load = v;
        } else if (std.mem.eql(u8, option, "--save")) {
            save = v;
        } else if (std.mem.eql(u8, option, "--record")) {
            record = v;
        } else if (std.mem.eql(u8, option, "--replay")) {
            replay = v;
        } else return error.UnknownOption;
    }
    const cwd = std.Io.Dir.cwd();
    if (load != null and replay != null) return error.InvalidArguments;
    if (record != null and save != null and std.mem.eql(u8, record.?, save.?)) return error.InvalidArguments;
    var session = if (replay) |path| blk: {
        const data = try cwd.readFileAlloc(init.io, path, init.gpa, .limited(recording.limits.bytes + 1));
        defer init.gpa.free(data);
        break :blk try Session.replay(init.gpa, data);
    } else if (load) |path| blk: {
        const bytes = try cwd.readFileAlloc(init.io, path, init.gpa, .limited(reserve.limits.bytes + 1));
        defer init.gpa.free(bytes);
        break :blk try Session.start(init.gpa, try Game.load(init.gpa, bytes));
    } else try Session.start(init.gpa, try Game.init(init.gpa));
    defer session.deinit();
    const game = &session.game;
    if (extend) try expand(&session);
    const count: u32 = ticks orelse if (replay == null) @as(u32, 900) else 0;
    for (0..count) |_| try game.step();
    if (record) |path| {
        const data = try session.exportLog(init.gpa);
        defer init.gpa.free(data);
        try geo.snapshot.replace(cwd, init.io, path, data);
    }
    const bytes = try game.save(init.gpa);
    defer init.gpa.free(bytes);
    if (save) |path| try geo.snapshot.replace(cwd, init.io, path, bytes);
    const s = &game.world.state;
    std.debug.print("Tick {d} | lookouts {d} | visitors {d} | completed visits {d} | sightings {d} | funds ${d} | CRC {x:0>8}\n", .{
        game.world.clock.tick, game.paths.len, game.guests(), s.visits, s.sightings, s.funds, std.mem.readInt(u32, bytes[16..20], .little),
    });
}

fn single(tool: editor.Tool, i: u32) editor.Command {
    return .{ .tool = tool, .start = i, .end = i };
}

test "a second host can resume after construction with identical checksums" {
    var a = try Game.init(t.allocator);
    defer a.deinit();
    try expand(&a);
    for (0..311) |_| try a.step();
    const part = try a.save(t.allocator);
    defer t.allocator.free(part);
    var b = try Game.load(t.allocator, part);
    defer b.deinit();
    try t.expectEqual(0, b.history.len);
    for (0..589) |_| {
        try a.step();
        try b.step();
    }
    const full = try a.save(t.allocator);
    defer t.allocator.free(full);
    const resumed = try b.save(t.allocator);
    defer t.allocator.free(resumed);
    try t.expectEqualSlices(u8, full, resumed);
    try t.expect(a.world.state.visits > 0);
    try t.expect(a.world.state.sightings > 0);
    const s = a.world.state;
    try t.expectEqual(480 - 110 + s.visits * 5 + s.sightings * 7, s.funds);
}

test "previews and rejected edits never spend funds or strand a visitor" {
    var g = try Game.init(t.allocator);
    defer g.deinit();
    const before = try g.save(t.allocator);
    defer t.allocator.free(before);
    const path = editor.Command{ .tool = .trail, .start = cell(22, 17), .end = cell(22, 20) };
    try t.expectEqual(15, try g.build(path, false));
    try t.expectEqual(3, g.history.draft.tiles.changes().len);
    try t.expectError(error.NeedsTrail, g.build(single(.clear, cell(16, 17)), true));
    try t.expectError(error.NeedsTrail, g.build(single(.lookout, cell(22, 21)), true));
    try t.expectError(error.Foundation, g.build(single(.raise, land.lodge), true));
    try t.expectError(error.NeedsBridge, g.build(single(.trail, cell(17, 18)), true));
    try t.expectError(error.BrokenBridge, g.build(single(.clear, cell(14, 17)), true));
    try t.expectError(error.Entrance, g.build(single(.clear, land.lodge), true));
    try t.expectError(error.OutOfBounds, g.build(single(.tree, land.count), true));
    try t.expectError(error.EmptyHistory, g.undo());
    const after = try g.save(t.allocator);
    defer t.allocator.free(after);
    try t.expectEqualSlices(u8, before, after);
    g.world.state.funds = 14;
    try t.expectError(error.TooExpensive, g.build(path, true));
    try t.expectEqual(14, g.world.state.funds);
}

test "a connected expansion, whole bridge and terrain changes are reversible" {
    var g = try Game.init(t.allocator);
    defer g.deinit();
    const before = g.world.state;
    try expand(&g);
    try t.expectEqual(3, g.paths.len);
    try t.expectEqual(370, g.world.state.funds);
    const price = try g.build(single(.bridge, cell(17, 18)), true);
    try t.expect(price >= 54);
    try t.expectEqual(.bridge, g.world.state.tiles[cell(17, 18)]);
    try t.expectEqual(12, try g.build(single(.lower, cell(7, 15)), true));
    try t.expectEqual(12, try g.undo());
    try t.expectEqual(price, try g.undo());
    try t.expectEqual(95, try g.undo());
    try t.expectEqual(15, try g.undo());
    try t.expectEqual(2, g.paths.len);
    try t.expectEqualDeep(before, g.world.state);
}

test "undo rechecks occupants and keeps the plan if the route is busy" {
    var g = try Game.init(t.allocator);
    defer g.deinit();
    _ = try g.build(single(.trail, cell(22, 18)), true);
    const guest = &g.world.entities.rowsMut()[reserve.deer_count].value;
    guest.walk = .at(cell(22, 17));
    try guest.walk.depart(cell(22, 18), 12);
    try t.expectError(error.InUse, g.undo());
    try t.expectEqual(1, g.history.len);
    guest.walk = .at(cell(22, 17));
    try t.expectEqual(5, try g.undo());
}

test "new saves reject validly encoded invalid game data" {
    var g = try Game.init(t.allocator);
    defer g.deinit();
    g.world.state.corners[23] = std.math.nan(f32);
    const bad_height = try g.save(t.allocator);
    defer t.allocator.free(bad_height);
    try t.expectError(error.InvalidReserve, Game.load(t.allocator, bad_height));
    g.world.state.corners[23] = 0.1;
    g.world.entities.rowsMut()[0].value.walk.cell = land.count;
    const bad_cell = try g.save(t.allocator);
    defer t.allocator.free(bad_cell);
    try t.expectError(error.InvalidReserve, Game.load(t.allocator, bad_cell));
}

test "bounded history, paused time and explicit stepping" {
    var g = try Game.init(t.allocator);
    defer g.deinit();
    g.world.clock.paused = true;
    try g.update(1_000_000_000);
    try t.expectEqual(0, g.world.clock.tick);
    try g.step();
    g.world.clock.paused = false;
    try g.update(1_000_000_000);
    try t.expectEqual(16, g.world.clock.tick);
    for (0..16) |_| {
        _ = try g.build(single(.tree, cell(23, 20)), true);
        _ = try g.build(single(.clear, cell(23, 20)), true);
    }
    try t.expectEqual(24, g.history.len);
    for (0..24) |_| _ = try g.undo();
    try t.expectError(error.EmptyHistory, g.undo());
    try t.expectEqual(480 - 4 * 8, g.world.state.funds);
}

fn allocationScenario(a: std.mem.Allocator) !void {
    var g = try Game.init(a);
    defer g.deinit();
    try expand(&g);
    try g.step();
    const bytes = try g.save(a);
    defer a.free(bytes);
    var restored = try Game.load(a, bytes);
    defer restored.deinit();
    try restored.step();
}
test "failed staging and restore release all allocations" {
    try t.checkAllAllocationFailures(t.allocator, allocationScenario, .{});
}

test {
    _ = @import("models.zig");
    _ = @import("display.zig");
}

test "replay reproduces ordered same-tick edits, undo and a paused final frame" {
    const a = t.allocator;
    var s = try Session.start(a, try Game.init(a));
    defer s.deinit();
    _ = try s.build(single(.tree, cell(23, 20)), false);
    try t.expectError(error.NeedsTrail, s.build(single(.lookout, cell(22, 21)), true));
    try t.expectEqual(0, s.log.?.entries.items.len);
    try expand(&s);
    try s.game.world.clock.setSpeed(4000);
    try s.game.update(2_345_678_987);
    const tick = s.game.world.clock.tick;
    _ = try s.build(single(.tree, cell(23, 20)), true);
    _ = try s.undo();
    _ = try s.build(single(.bridge, cell(17, 18)), true);
    s.game.world.clock.paused = true;
    const log = try s.exportLog(a);
    defer a.free(log);
    var viewer = try recording.Player.init(a, log);
    try viewer.advance(200, 1);
    try t.expectEqual(0, viewer.game.world.clock.tick);
    try t.expectEqual(1, viewer.cursor.index);
    try viewer.advance(100, 1);
    try t.expectEqual(100, viewer.game.world.clock.tick);
    try viewer.advance(100, 2);
    try t.expectEqual(tick, viewer.game.world.clock.tick);
    try t.expect(!viewer.done);
    try viewer.advance(0, 1);
    try t.expect(viewer.done);
    var replayed = viewer.take();
    defer replayed.deinit();
    const before = try s.game.save(a);
    defer a.free(before);
    const after = try replayed.game.save(a);
    defer a.free(after);
    try t.expectEqualSlices(u8, before, after);
    try t.expectEqual(try s.undo(), try replayed.undo());
    const continued = try replayed.exportLog(a);
    defer a.free(continued);
    var third = try Session.replay(a, continued);
    defer third.deinit();
    try t.expectEqualDeep(s.game.world.state, third.game.world.state);
    try t.expectEqualDeep(s.game.world.clock, third.game.world.clock);
}

test "a validly encoded but divergent replay cannot replace an existing session" {
    const a = t.allocator;
    var s = try Session.start(a, try Game.init(a));
    defer s.deinit();
    try expand(&s);
    const before = try s.game.save(a);
    defer a.free(before);
    s.log.?.entries.items[0].expected ^= 0x80;
    const log = try s.exportLog(a);
    defer a.free(log);
    try t.expectError(error.ReplayDiverged, Session.replay(a, log));
    const untouched = try s.game.save(a);
    defer a.free(untouched);
    try t.expectEqualSlices(u8, before, untouched);
    s.log.?.entries.items[0].expected ^= 0x80;
    const bad_end = try s.log.?.save(a, .{ .clock = s.game.world.clock, .expected = 0 });
    defer a.free(bad_end);
    try t.expectError(error.ReplayDiverged, Session.replay(a, bad_end));
    s.log.?.limits.entries = 2;
    _ = try s.build(single(.tree, cell(23, 20)), true);
    try t.expectEqual(.tree, s.game.world.state.tiles[cell(23, 20)]);
    try t.expectError(error.RecordingEnded, s.exportLog(a));
}

test "the arrival schedule and direction of a moving animal must be consistent" {
    var g = try Game.init(t.allocator);
    defer g.deinit();
    g.world.queue.heap.items[0].tick += 1;
    const off_schedule = try g.save(t.allocator);
    defer t.allocator.free(off_schedule);
    try t.expectError(error.InvalidReserve, Game.load(t.allocator, off_schedule));
    g.world.queue.heap.items[0].tick -= 1;
    const deer = &g.world.entities.rowsMut()[0].value;
    try deer.walk.depart(deer.walk.cell - 1, 16);
    deer.dx = 1;
    const facing_back = try g.save(t.allocator);
    defer t.allocator.free(facing_back);
    try t.expectError(error.InvalidReserve, Game.load(t.allocator, facing_back));
}

test "retired slots in a full save never let an arrival exceed the save limit" {
    const a = t.allocator;
    var g = try Game.init(a);
    defer g.deinit();
    const pool = &g.world.entities;
    while (pool.slots.items.len < reserve.limits.slots) {
        const id = try pool.spawn(.{ .walk = .at(land.lodge), .goal = land.lodge });
        const row = &pool.rowsMut()[pool.count() - 1];
        row.id.generation = std.math.maxInt(u32);
        pool.slots.items[id.slot].generation = row.id.generation;
        _ = pool.remove(row.id);
    }
    const bytes = try g.save(a);
    defer a.free(bytes);
    var loaded = try Game.load(a, bytes);
    defer loaded.deinit();
    const before = loaded.guests();
    for (0..23) |_| try loaded.step();
    try t.expectEqual(before, loaded.guests());
    try t.expectEqual(49, loaded.world.queue.peek().?.tick);
    const after = try loaded.save(a);
    defer a.free(after);
    var restored = try Game.load(a, after);
    defer restored.deinit();
    try t.expectEqual(before, restored.guests());
}

test "the simulation tick runs without allocation after a restore" {
    const a = t.allocator;
    var g = try Game.init(a);
    defer g.deinit();
    const bytes = try g.save(a);
    defer a.free(bytes);
    var loaded = try Game.load(a, bytes);
    defer loaded.deinit();
    loaded.world.entities.allocator = .failing;
    defer loaded.world.entities.allocator = a;
    loaded.world.queue.allocator = .failing;
    defer loaded.world.queue.allocator = a;
    loaded.wildlife.buckets.allocator = .failing;
    defer loaded.wildlife.buckets.allocator = a;
    for (0..900) |_| try loaded.step();
    try t.expectEqual(25, loaded.world.state.visits);
    try t.expectEqual(22, loaded.world.state.sightings);
    try t.expectEqual(759, loaded.world.state.funds);
}

test "guest journeys predict exact arrival, waiting and departure while IDs are reused" {
    var g = try Game.init(t.allocator);
    defer g.deinit();
    try expand(&g);
    var cells: [land.count]u32 = undefined;
    var admissions: usize = 0;
    var departures: usize = 0;
    var swaps: usize = 0;
    const Arrival = struct { id: geo.entity.Id, tick: u64, goal: u32 };
    var due: [reserve.limits.slots]?Arrival = @splat(null);
    var last: [reserve.limits.slots]u32 = @splat(0);
    for (0..1200) |_| {
        const now = g.world.clock.tick;
        for (&due) |*pending| if (pending.*) |arrival| {
            const visitor = g.world.entities.get(arrival.id);
            if (arrival.tick > now) {
                try t.expect(visitor != null and visitor.?.goal == arrival.goal);
                continue;
            }
            if (arrival.goal == land.lodge) {
                try t.expect(visitor == null and try g.journey(arrival.id, &cells) == null);
                departures += 1;
            } else {
                try t.expectEqual(land.lodge, visitor.?.goal);
                try t.expectEqual(arrival.goal, visitor.?.walk.cell);
                try t.expectEqual(55, visitor.?.wait);
                admissions += 1;
            }
            pending.* = null;
        };
        for (g.world.entities.rows()) |row| {
            const trip = try g.journey(row.id, &cells);
            if (row.value.deer) {
                try t.expect(trip == null);
                continue;
            }
            const i = row.id.slot;
            const path = trip.?.cells;
            try t.expectEqual(row.value.walk.target, path[0]);
            try t.expectEqual(row.value.goal, path[path.len - 1]);
            const arrival = Arrival{ .id = row.id, .tick = now + trip.?.ticks, .goal = row.value.goal };
            if (due[i]) |earlier| try t.expectEqualDeep(earlier, arrival);
            due[i] = arrival;
            if (last[i] != 0 and last[i] != row.id.generation) swaps += 1;
            last[i] = row.id.generation;
        }
        try g.step();
    }
    try t.expect(admissions > 25 and departures > 15 and swaps > 10);
}
