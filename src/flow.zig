//! Reverse, multi-source Dijkstra for large crowds moving toward a shared
//! set of destinations. One computation, then one lookup per moving agent.
const std = @import("std");
const network = @import("network.zig");
const route = @import("route.zig");
const absent = std.math.maxInt(u64);
const t = std.testing;

pub const Cache = @import("field_cache.zig").Cache;

pub const Step = struct {
    cost: u64 = absent,
    goal: u32 = 0,
    next: u32 = 0,

    fn better(a: Step, b: Step) bool {
        if (a.cost != b.cost) return a.cost < b.cost;
        if (a.goal != b.goal) return a.goal < b.goal;
        return a.next < b.next;
    }
};
const Work = struct {
    cost: u64,
    goal: u32,
    cell: u32,
    fn compare(_: void, a: Work, b: Work) std.math.Order {
        if (a.cost != b.cost) return std.math.order(a.cost, b.cost);
        if (a.goal != b.goal) return std.math.order(a.goal, b.goal);
        return std.math.order(a.cell, b.cell);
    }
};

pub const Field = struct {
    allocator: std.mem.Allocator,
    steps: std.ArrayList(Step) = .empty,
    frontier: std.PriorityQueue(Work, void, Work.compare) = .empty,
    source: ?*const network.Map = null,
    revision: u64 = 0,
    policy: network.Policy = .{},

    pub fn deinit(self: *Field) void {
        self.frontier.deinit(self.allocator);
        self.steps.deinit(self.allocator);
        self.* = undefined;
    }

    /// Reserve fixed storage on the caller before building on a worker.
    pub fn reserve(self: *Field, cells: usize, frontier: usize) !void {
        try self.steps.ensureTotalCapacityPrecise(self.allocator, cells);
        try self.frontier.ensureTotalCapacityPrecise(self.allocator, frontier);
    }

    /// Dynamic storage for the steps and work queue, including spare capacity.
    pub fn retainedBytes(self: *const Field) usize {
        return self.steps.capacity * @sizeOf(Step) + self.frontier.capacity() * @sizeOf(Work);
    }

    fn visit(self: *Field, cell: u32, option: Step, comptime bounded: bool) !void {
        const old = self.steps.items[cell];
        if (!option.better(old)) return;
        self.steps.items[cell] = option;
        if (option.cost != old.cost or option.goal != old.goal) {
            if (bounded and self.frontier.count() == self.frontier.capacity()) return error.OutOfMemory;
            try self.frontier.push(self.allocator, .{ .cost = option.cost, .goal = option.goal, .cell = cell });
        }
    }

    /// The map must stay alive at a stable address. Mutations invalidate the
    /// field. A failed rebuild leaves the field unavailable until rebuilt.
    pub fn rebuild(self: *Field, map: *const network.Map, goals: []const u32, policy: network.Policy) !void {
        return self.compute(map, goals, policy, false);
    }

    /// Never invokes the allocator. Retry with rebuild on the caller if
    /// either capacity is too small for this map and set of destinations.
    pub fn rebuildBounded(self: *Field, map: *const network.Map, goals: []const u32, policy: network.Policy) !void {
        return self.compute(map, goals, policy, true);
    }

    fn compute(self: *Field, map: *const network.Map, goals: []const u32, policy: network.Policy, comptime bounded: bool) !void {
        self.source = null;
        try map.validate(policy);
        if (goals.len == 0) return error.NoDestination;
        const cells = map.grid.cells;
        if (bounded and self.steps.capacity < cells.len) return error.OutOfMemory;
        try self.steps.resize(self.allocator, cells.len);
        @memset(self.steps.items, .{});
        self.frontier.clearRetainingCapacity();
        for (goals) |goal| {
            if (goal >= cells.len) return error.InvalidCell;
            if (cells[goal].weight == 0) return error.BlockedDestination;
            try self.visit(goal, .{ .cost = 0, .goal = goal, .next = goal }, bounded);
        }
        const delta = network.offsets(map.grid.width);
        while (self.frontier.pop()) |work| {
            const here = self.steps.items[work.cell];
            if (here.cost != work.cost or here.goal != work.goal) continue;
            // The forward move pays the cost of entering this cell,
            // independent of which predecessor the reverse search visits.
            const destination = cells[work.cell];
            const weight = destination.cost(policy);
            var mask = destination.mask(policy.gates);
            while (mask != 0) : (mask &= mask - 1) {
                const direction = @ctz(mask);
                const neighbor: u32 = @intCast(@as(isize, @intCast(work.cell)) + delta[direction]);
                const length = if (direction < 4) route.straight else route.diagonal;
                try self.visit(neighbor, .{ .cost = here.cost + length * weight, .goal = here.goal, .next = work.cell }, bounded);
            }
        }
        self.policy = policy;
        self.revision = map.revision;
        self.source = map;
    }

    /// A destination points to itself. Unreachable origins return null.
    pub fn step(self: *const Field, from: usize) !?Step {
        const map = self.source orelse return error.Unprepared;
        if (map.revision != self.revision) return error.StaleField;
        if (from >= self.steps.items.len) return error.InvalidCell;
        var best = self.steps.items[from];
        if (best.cost == absent and self.policy.leave_blocked and map.grid.cells[from].weight == 0) {
            const delta = network.offsets(map.grid.width);
            var mask = map.grid.cells[from].mask(self.policy.gates);
            while (mask != 0) : (mask &= mask - 1) {
                const d = @ctz(mask);
                const next: u32 = @intCast(@as(isize, @intCast(from)) + delta[d]);
                const nearby = self.steps.items[next];
                if (nearby.cost == absent) continue;
                const length = if (d < 4) route.straight else route.diagonal;
                const option = Step{ .cost = nearby.cost + length * map.grid.cells[next].cost(self.policy), .goal = nearby.goal, .next = next };
                if (option.better(best)) best = option;
            }
        }
        return if (best.cost == absent) null else best;
    }

    /// Copy the path implied by this field into caller storage, including
    /// both endpoints. Reuse the returned path after map edits only if you
    /// intentionally want the original route. On BufferTooSmall, the buffer
    /// contains the prefix. An unreachable origin leaves the buffer alone.
    pub fn trace(self: *const Field, from: usize, buffer: []u32) !?route.Path {
        const first = try self.step(from) orelse return null;
        var i: u32 = @intCast(from);
        var link = first;
        for (buffer, 0..) |*cell, n| {
            cell.* = i;
            if (i == first.goal) return .{ .cells = buffer[0 .. n + 1], .cost = first.cost };
            i = link.next;
            // Every successor is traversable, even when the origin is
            // blocked. Positive movement costs guarantee a finite chain.
            const next = self.steps.items[i];
            std.debug.assert(next.goal == first.goal and next.cost < link.cost);
            link = next;
        }
        return error.BufferTooSmall;
    }
};

test "multi-source ties, blocked starts, stale fields and gated regions" {
    var map = try network.Map.init(t.allocator, 9, 1);
    defer map.deinit();
    var field: Field = .{ .allocator = t.allocator };
    defer field.deinit();
    try field.rebuild(&map, &.{ 8, 0, 8 }, .{});
    try t.expectEqual(0, (try field.step(4)).?.goal);
    try t.expectEqual(3, (try field.step(4)).?.next);
    var buf: [5]u32 = @splat(100);
    try t.expectError(error.BufferTooSmall, field.trace(4, buf[0..3]));
    try t.expectEqualSlices(u32, &.{ 4, 3, 2, 100, 100 }, &buf);
    try t.expectEqualSlices(u32, &.{ 4, 3, 2, 1, 0 }, (try field.trace(4, &buf)).?.cells);
    try t.expectEqualSlices(u32, &.{8}, (try field.trace(8, buf[0..1])).?.cells);
    try map.setWeight(4, 0);
    try t.expectError(error.StaleField, field.step(3));
    try t.expectError(error.StaleField, field.trace(4, &buf));
    try map.setEdge(5, 6, .gate);
    try field.rebuild(&map, &.{8}, .{ .leave_blocked = true });
    try t.expect(try field.step(4) == null);
    try field.rebuild(&map, &.{8}, .{ .gates = true, .leave_blocked = true });
    try t.expectEqual(4 * route.straight, (try field.step(4)).?.cost);
    try t.expect(try field.step(3) == null);
    const path = (try field.trace(4, &buf)).?;
    try t.expectEqual(4 * route.straight, path.cost);
    try t.expect(try field.trace(3, &buf) == null);
    try t.expectEqualSlices(u32, &.{ 4, 5, 6, 7, 8 }, path.cells);
    try t.expectError(error.BlockedDestination, field.rebuild(&map, &.{4}, .{}));
    try t.expectError(error.Unprepared, field.step(5));
}

test "road-weighted A* and reverse field agree for every origin across mixed edits" {
    var map = try network.Map.init(t.allocator, 13, 11);
    defer map.deinit();
    var field: Field = .{ .allocator = t.allocator };
    defer field.deinit();
    var search: route.Search = .{ .allocator = t.allocator };
    defer search.deinit();
    for (0..8) |round| {
        for (1..map.grid.cells.len) |i| {
            var r = @import("rng.zig").at(111, i, round, 1);
            try map.setWeight(i, if (r.below(7) == 0) 0 else @intCast(1 + r.below(4)));
            try map.setRoad(i, r.below(5) == 0);
            if (i % 13 != 0) try map.setEdge(i, i - 1, switch (r.below(8)) {
                0 => .gate,
                1 => .wall,
                else => .open,
            });
        }
        map.prepareRoads();
        const policy: network.Policy = .{ .off_road = ([_]u16{ 1, 12, 1000, 2000 })[round % 4], .gates = round >= 4, .leave_blocked = true };
        try field.rebuild(&map, &.{0}, policy);
        for (0..map.grid.cells.len) |from| {
            const path = try search.findWith(&map, from, 0, policy);
            const choice = try field.step(from);
            try t.expectEqual(path != null, choice != null);
            var buf: [13 * 11]u32 = undefined;
            const traced = try field.trace(from, &buf);
            try t.expectEqual(path != null, traced != null);
            if (choice) |c| {
                try t.expectEqual(path.?.cost, c.cost);
                if (from != 0) try t.expect((try field.step(c.next)).?.cost < c.cost);
                const cells = traced.?.cells;
                try t.expectEqual(from, cells[0]);
                try t.expectEqual(0, cells[cells.len - 1]);
                try t.expectEqual(c.cost, traced.?.cost);
                for (cells[1..], 0..) |next, i| {
                    try t.expectEqual(next, (try field.step(cells[i])).?.next);
                }
            }
        }
    }
}

test "bounded fields abort cleanly on exhausted step and queue arrays" {
    var map = try network.Map.init(t.allocator, 8, 8);
    defer map.deinit();
    var field: Field = .{ .allocator = t.allocator };
    defer field.deinit();
    try t.expectError(error.OutOfMemory, field.rebuildBounded(&map, &.{0}, .{}));
    try field.reserve(64, 1);
    try t.expectError(error.OutOfMemory, field.rebuildBounded(&map, &.{0}, .{}));
    try t.expectError(error.Unprepared, field.step(1));
    try field.reserve(64, 256);
    const memory = field.retainedBytes();
    field.allocator = .failing;
    defer field.allocator = t.allocator;
    try field.rebuildBounded(&map, &.{0}, .{});
    try t.expectEqual(7 * route.diagonal, (try field.step(63)).?.cost);
    try t.expectEqual(memory, field.retainedBytes());
}
