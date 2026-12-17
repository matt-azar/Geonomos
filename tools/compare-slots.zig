//! Compare player-save behavior in two temporary profile directories.
//! The reference module supplies the original writer, parser and directory.
//! Test table bytes exercise the container only, not a playable game state.
const std = @import("std");
const t = std.testing;
const geo = @import("geonomos");
const reference = @import("reference");

const Table = struct {
    pub fn writeState(_: Table, writer: *std.Io.Writer) !void {
        try writer.writeByte(1);
    }
};

fn check(_: std.mem.Allocator, bytes: []const u8, _: geo.snapshot.Limits) geo.slots.ValidationError!geo.slots.Preview {
    const data = reference.format.Capture.parse(bytes) catch return error.InvalidCheckpoint;
    if (data.kind != .save) return error.InvalidCheckpoint;
    return .{ .tick = data.tick, .seed = data.seed };
}

test "save directory names, generations, automatic slots and recovery" {
    var left = t.tmpDir(.{});
    defer left.cleanup();
    var right = t.tmpDir(.{});
    defer right.cleanup();
    const game = reference.slots.Store{ .alloc = t.allocator, .io = t.io, .dir = left.dir };
    const store = geo.slots.Store{
        .allocator = t.allocator,
        .io = t.io,
        .dir = right.dir,
        .schema = .{ .name = "TEST".*, .version = 1 },
        .validate = check,
    };
    const data = try reference.save.encode(t.allocator, .{
        .kind = .save,
        .seed = 123,
        .tick = 0,
        .graph_version = 0,
        .map = "m",
        .scenery = "s",
        .routes = "",
        .guests = "",
        .time = .{},
    }, .{ .tick = 571 }, Table{}, Table{}, Table{});
    defer t.allocator.free(data);

    const summary = std.mem.zeroes(reference.slots.Summary);
    const world = store.newId();
    const title = "Forest / Spring";
    const m = try game.put(world, 0, .manual, null, title, summary, data);
    const n = try store.put(data, .{ .world = world, .name = title });
    try t.expectEqualStrings(m.name(), n.name());
    try t.expectEqual(m.tick, n.slot.preview.tick);
    try t.expectEqual(m.seed, n.slot.preview.seed);
    const wide = @as([91]u8, @splat('x')) ++ "éème";
    const suffix = @as([92]u8, @splat('s')) ++ " (2)";
    for ([_][]const u8{ title, "forest spring", wide, wide, suffix, suffix }) |name| {
        const a = try game.put(world, 0, .manual, null, name, summary, data);
        const b = try store.put(data, .{ .world = world, .name = name });
        try t.expectEqualStrings(a.name(), b.name());
    }

    for ([_]geo.slots.Kind{ .auto, .exit, .quick }) |kind| {
        const ref_kind = std.meta.stringToEnum(reference.slots.Kind, @tagName(kind)).?;
        const request = geo.slots.Request{ .world = world, .manual_id = n.slot.id, .kind = kind };
        const a = try game.put(world, m.id, ref_kind, null, "", summary, data);
        const b = try store.put(data, request);
        try t.expectEqualStrings(a.name(), b.name());
        try t.expectEqual(m.id, a.current);
        try t.expectEqual(n.slot.id, b.slot.manual_id);
        const again = try game.put(world, m.id, ref_kind, null, "", summary, data);
        const repeat = try store.put(data, request);
        try t.expectEqual(a.id, again.id);
        try t.expectEqual(b.slot.id, repeat.slot.id);
        try t.expectError(error.ProtectedSlot, game.put(world, m.id, .manual, again, title, summary, data));
        try t.expectError(error.ProtectedSlot, store.put(data, .{ .world = world, .replace = repeat }));

        try left.dir.writeFile(t.io, .{ .sub_path = &reference.slots.filename(a.id), .data = "short" });
        try right.dir.writeFile(t.io, .{ .sub_path = &geo.slots.filename(b.slot.id), .data = "short" });
        const next = try game.put(world, m.id, ref_kind, null, "", summary, data);
        const fresh = try store.put(data, request);
        try t.expect(next.id != a.id);
        try t.expect(fresh.slot.id != b.slot.id);
        const x = try game.read(next);
        defer t.allocator.free(x);
        const y = try store.read(fresh);
        defer t.allocator.free(y);
        try t.expectEqualSlices(u8, x, y);
    }

    _ = try game.put(world, 0, .manual, m, "New title", summary, data);
    _ = try store.put(data, .{ .world = world, .replace = n, .name = "New title" });
    try t.expectError(error.StaleSlot, game.delete(m));
    try t.expectError(error.StaleSlot, store.delete(n));
    const game_rows = try game.list();
    defer t.allocator.free(game_rows);
    const engine_rows = try store.list();
    defer t.allocator.free(engine_rows);
    try t.expectEqual(game_rows.len, engine_rows.len);
    var game_broken: usize = 0;
    var engine_broken: usize = 0;
    for (game_rows, engine_rows) |a, b| {
        game_broken += @intFromBool(a.damaged);
        engine_broken += @intFromBool(b.damaged);
    }
    try t.expectEqual(3, game_broken);
    try t.expectEqual(game_broken, engine_broken);
}
