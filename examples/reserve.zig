//! Compare two grazing plans for the same herd on the same day.
const std = @import("std");
const geo = @import("geonomos");

const Plan = enum { closed, open };
const Reserve = struct {
    // Start the herd in the west meadow. The east meadow is across a gate.
    east: [64]bool = @splat(false),
    grass: [2]usize = .{ 100, 100 },
    missed_meals: usize = 0,

    fn hour(self: *Reserve, plan: Plan, tick: u64, reverse: bool) void {
        var demand: [2]usize = .{ 0, 0 };
        for (0..self.east.len) |i| {
            const id = if (reverse) self.east.len - 1 - i else i;
            var move = geo.rng.at(73, id, tick, 0);
            var graze = geo.rng.at(73, id, tick, 1);
            if (plan == .open and move.below(4) == 0) self.east[id] = !self.east[id];
            if (graze.below(2) == 0) demand[@intFromBool(self.east[id])] += 1;
        }
        // Resolve shared resources only after every animal has decided.
        for (&self.grass, demand) |*grass, wanted| {
            const available = @min(grass.* + 16, 100);
            self.missed_meals += wanted -| available;
            grass.* = available -| wanted;
        }
    }
};

fn simulate(plan: Plan, reverse: bool) Reserve {
    var reserve: Reserve = .{};
    for (0..24) |tick| reserve.hour(plan, tick, reverse);
    return reserve;
}

pub fn main() void {
    std.debug.print("64 grazers, 24 hours, seed 73\n", .{});
    for ([_]Plan{ .closed, .open }) |plan| {
        const day = simulate(plan, false);
        std.debug.print("Gate {s}: {d} missed meals, grass remaining west {d}, east {d}\n", .{
            @tagName(plan), day.missed_meals, day.grass[0], day.grass[1],
        });
    }
}

test "reversing the herd order preserves every decision" {
    for ([_]Plan{ .closed, .open }) |plan| {
        try std.testing.expectEqualDeep(simulate(plan, false), simulate(plan, true));
    }
}

test "opening the gate gives the herd access to more forage" {
    const closed = simulate(.closed, false);
    const open = simulate(.open, false);
    try std.testing.expectEqual(100, closed.grass[1]);
    try std.testing.expect(open.missed_meals < closed.missed_meals);
}
