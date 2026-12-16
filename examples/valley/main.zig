//! A headless runner for exactly the same reserve as the interactive example.
const std = @import("std");
const geo = @import("geonomos");
const reserve = @import("reserve.zig");
const Game = reserve.Game;
const land = @import("land.zig");
const cell = land.cell;
const editor = @import("editor.zig");
const t = std.testing;

const usage =
    \\zig build valley -- [--expand] [--ticks N] [--load FILE] [--save FILE]
    \\Run 900 ticks by default. --expand adds an eastern trail and a lookout.
    \\--ticks 0 only inspects or edits the starting state.
    \\
;

fn expand(game: *Game) !void {
    _ = try game.build(.{ .tool = .trail, .start = cell(22, 17), .end = cell(22, 20) }, true);
    _ = try game.build(single(.lookout, cell(22, 21)), true);
}

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var load: ?[]const u8 = null;
    var save: ?[]const u8 = null;
    var ticks: u32 = 900;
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
        } else return error.UnknownOption;
    }
    const cwd = std.Io.Dir.cwd();
    var game = if (load) |path| blk: {
        const bytes = try cwd.readFileAlloc(init.io, path, init.gpa, .limited(reserve.limits.bytes + 1));
        defer init.gpa.free(bytes);
        break :blk try Game.load(init.gpa, bytes);
    } else try Game.init(init.gpa);
    defer game.deinit();
    if (extend) try expand(&game);
    for (0..ticks) |_| try game.step();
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
