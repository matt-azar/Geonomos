//! A headless management experiment. Bees select flowering plots in parallel.
//! The writer resolves competition in row order and schedules return flights.
const std = @import("std");
const geo = @import("geonomos");

const bees = 1024;
const plots = 64;
const State = struct {
    nectar: [plots]u16 = @splat(40),
    delivered: u64 = 0,
    empty_visits: u64 = 0,
};
const Bee = struct { flying: bool = false };
const Flight = struct { bee: geo.entity.Id, carrying: bool };
const Orchard = geo.World(State, Bee, Flight, .{ .name = "BEES".*, .version = 1 });
const limits = geo.snapshot.Limits{ .bytes = 256 * 1024, .slots = bees, .events = bees };

fn plant(allocator: std.mem.Allocator, seed: u64) !Orchard {
    var orchard = try Orchard.init(allocator, 15, seed, .{});
    errdefer orchard.deinit();
    try orchard.entities.reserve(bees);
    for (0..bees) |_| _ = try orchard.entities.spawn(.{});
    return orchard;
}

const Plan = struct {
    orchard: *const Orchard,
    targets: [bees]?u8 = undefined,

    fn decide(self: *Plan, _: usize, start: usize, end: usize) void {
        const o = self.orchard;
        for (o.entities.rows()[start..end], start..) |bee, i| {
            if (bee.value.flying) {
                self.targets[i] = null;
                continue;
            }
            var stream = geo.rng.at(o.seed, bee.id.key(), o.clock.tick, 0);
            const left: u8 = @intCast(stream.below(plots));
            const right: u8 = @intCast(stream.below(plots));
            self.targets[i] = if (o.state.nectar[left] >= o.state.nectar[right]) left else right;
        }
    }
};

fn tick(io: std.Io, o: *Orchard, workers: usize) !void {
    _ = try o.clock.step();
    while (o.popDue()) |returning| {
        const bee = o.entities.getMut(returning.value.bee) orelse continue;
        bee.flying = false;
        if (returning.value.carrying) o.state.delivered +|= 1;
    }
    for (&o.state.nectar) |*stock| stock.* = @min(40, stock.* +| 2);

    var choices: Plan = .{ .orchard = o };
    try geo.jobs.each(io, workers, o.entities.count(), &choices, Plan.decide);
    for (o.entities.rowsMut(), 0..) |*row, i| {
        const target = choices.targets[i] orelse continue;
        const has_nectar = o.state.nectar[target] != 0;
        _ = try o.scheduleAfter(3 + target / 8, .{ .bee = row.id, .carrying = has_nectar });
        row.value.flying = true;
        if (has_nectar) o.state.nectar[target] -= 1 else o.state.empty_visits +|= 1;
    }
}

fn restore(allocator: std.mem.Allocator, bytes: []const u8) !Orchard {
    var orchard = try Orchard.load(allocator, bytes, limits);
    errdefer orchard.deinit();
    if (orchard.clock.hz != 15 or orchard.entities.count() != bees or orchard.queue.count() != bees)
        return error.InvalidOrchard;
    var seen: [bees]bool = @splat(false);
    for (orchard.queue.pending()) |event| {
        const id = event.value.bee;
        const bee = orchard.entities.get(id) orelse return error.InvalidOrchard;
        if (!bee.flying or seen[id.slot] or event.tick <= orchard.clock.tick or event.tick - orchard.clock.tick > 10)
            return error.InvalidOrchard;
        seen[id.slot] = true;
    }
    for (orchard.state.nectar) |stock| if (stock > 40) return error.InvalidOrchard;
    return orchard;
}

const usage =
    \\orchard [--ticks N] [--workers 1..64] [--seed N | --load FILE] [--save FILE]
    \\Advance by N ticks (default 600). --save atomically replaces FILE.
    \\
;

pub fn main(init: std.process.Init) !void {
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    var load: ?[]const u8 = null;
    var save: ?[]const u8 = null;
    var ticks: u32 = 600;
    var workers: u8 = 1;
    var seed: ?u64 = null;
    var i: usize = 1;
    while (i < args.len) : (i += 2) {
        const option = args[i];
        if (std.mem.eql(u8, option, "--help")) return std.debug.print("{s}", .{usage});
        if (i + 1 >= args.len) return error.MissingValue;
        const v = args[i + 1];
        if (std.mem.eql(u8, option, "--ticks")) {
            ticks = try std.fmt.parseInt(u32, v, 10);
        } else if (std.mem.eql(u8, option, "--workers")) {
            workers = try std.fmt.parseInt(u8, v, 10);
        } else if (std.mem.eql(u8, option, "--seed")) {
            seed = try std.fmt.parseInt(u64, v, 10);
        } else if (std.mem.eql(u8, option, "--load")) {
            load = v;
        } else if (std.mem.eql(u8, option, "--save")) {
            save = v;
        } else return error.UnknownOption;
    }
    if (ticks == 0 or workers == 0 or workers > 64 or (seed != null and load != null)) return error.InvalidArguments;
    const cwd = std.Io.Dir.cwd();
    var orchard = if (load) |path| blk: {
        const bytes = try cwd.readFileAlloc(init.io, path, init.gpa, .limited(limits.bytes + 1));
        defer init.gpa.free(bytes);
        break :blk try restore(init.gpa, bytes);
    } else try plant(init.gpa, seed orelse 73);
    defer orchard.deinit();
    for (0..ticks) |_| try tick(init.io, &orchard, workers);
    const bytes = try orchard.save(init.gpa, limits);
    defer init.gpa.free(bytes);
    if (save) |path| try geo.snapshot.replace(cwd, init.io, path, bytes);
    std.debug.print("Tick {d} | nectar delivered {d} | empty visits {d} | in flight {d} | CRC {x:0>8}\n", .{
        orchard.clock.tick,
        orchard.state.delivered,
        orchard.state.empty_visits,
        orchard.queue.count(),
        std.mem.readInt(u32, bytes[16..20], .little),
    });
}

test "save midway and finish with different workers" {
    const t = std.testing;
    var a = try plant(t.allocator, 73);
    defer a.deinit();
    for (0..17) |_| try tick(t.io, &a, 1);
    const checkpoint = try a.save(t.allocator, limits);
    defer t.allocator.free(checkpoint);
    var b = try restore(t.allocator, checkpoint);
    defer b.deinit();
    for (0..43) |_| {
        try tick(t.io, &a, 1);
        try tick(t.io, &b, 4);
    }
    const first = try a.save(t.allocator, limits);
    defer t.allocator.free(first);
    const second = try b.save(t.allocator, limits);
    defer t.allocator.free(second);
    try t.expectEqualSlices(u8, first, second);
    try t.expect(a.state.delivered > 0);
}
