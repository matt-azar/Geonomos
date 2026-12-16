//! Compare cost matrices for the same couriers, gate policies and requests.
//! Timing excludes all warm-up allocations. Final choices must be identical.
const std = @import("std");
const geo = @import("geonomos");
const terrain = @import("routes.zig");

const drivers = 64;
const stops = 24;
const threads = 4;
const count = drivers * stops;
const Costs = [count]geo.dispatch.Cost;
const samples = 7;
const Series = [samples]i96;
const Mode = enum { routes, costs, fields, rebuild, reuse };

const Work = struct {
    map: *const geo.route.Map,
    batch: geo.route.Batch,
    field: geo.flow.Field,
    cache: geo.flow.Cache,
    qs: [count]geo.route.Request = undefined,

    fn setup(self: *Work) void {
        var goals: [stops]usize = undefined;
        for (&goals, 0..) |*goal, j| {
            var r = geo.rng.at(73, j, 0, 1);
            while (true) {
                goal.* = @intCast(r.below(self.map.grid.cells.len));
                if (self.map.grid.cells[goal.*].weight != 0) break;
            }
        }
        for (0..drivers) |worker| {
            var r = geo.rng.at(73, worker, 0, 2);
            const origin: usize = @intCast(r.below(self.map.grid.cells.len));
            for (goals, 0..) |goal, j| {
                self.qs[worker * stops + j] = .{
                    .start = origin,
                    .goal = goal,
                    .policy = .{ .gates = worker % 3 == 0, .off_road = 12, .leave_blocked = true },
                };
            }
        }
    }

    fn run(self: *Work, io: std.Io, mode: Mode, costs: *Costs) !void {
        switch (mode) {
            .routes => {
                try self.batch.run(io, threads, self.map, &self.qs);
                for (costs, 0..) |*price, i| {
                    const path = (try self.batch.get(i)).path;
                    price.* = if (path) |p| p.cost else null;
                }
            },
            .costs => try self.batch.runCosts(io, threads, self.map, &self.qs, costs),
            .fields => {
                for (0..stops) |j| for ([_]bool{ false, true }) |access| {
                    const sample = self.qs[if (access) j else stops + j];
                    try self.field.rebuild(self.map, &.{@intCast(sample.goal)}, sample.policy);
                    for (0..drivers) |i| {
                        const k = i * stops + j;
                        if (self.qs[k].policy.gates != access) continue;
                        const step = try self.field.step(self.qs[k].start);
                        costs[k] = if (step) |s| s.cost else null;
                    }
                };
            },
            .rebuild, .reuse => {
                if (mode == .rebuild) self.cache.clear();
                try self.cache.runCosts(io, threads, self.map, &self.qs, costs);
                if (mode == .reuse and self.cache.rebuilt != 0) return error.ExpectedReuse;
            },
        }
    }
};

fn median(series: Series) i96 {
    var data = series;
    std.mem.sort(i96, &data, {}, std.sort.asc(i96));
    return data[samples / 2];
}

fn check(expected: *const Costs, actual: *const Costs) !void {
    for (expected, actual) |a, b| if (a != b) return error.CostMismatch;
}

pub fn main(init: std.process.Init) !void {
    const a = init.gpa;
    const io = init.io;
    var map = try geo.route.Map.init(a, terrain.width, terrain.width);
    defer map.deinit();
    try terrain.populate(&map);
    _ = try map.prepareRegions(false);
    _ = try map.prepareRegions(true);
    var work = Work{
        .map = &map,
        .batch = .{ .allocator = a },
        .field = .{ .allocator = a },
        .cache = .{ .allocator = a, .limit = stops * 2 },
    };
    defer work.batch.deinit();
    defer work.field.deinit();
    defer work.cache.deinit();
    work.setup();

    const modes = [_]Mode{ .costs, .routes, .fields, .rebuild, .reuse };
    var reference: Costs = undefined;
    var matrix: Costs = undefined;
    try work.run(io, .costs, &reference);
    const without_paths = work.batch.retainedBytes();
    for (modes) |mode| {
        try work.run(io, mode, &matrix);
        try check(&reference, &matrix);
    }
    const with_paths = work.batch.retainedBytes();
    var plan: geo.dispatch.Plan = .{ .allocator = a };
    defer plan.deinit();
    const expected = try plan.solve(drivers, stops, &reference);
    if (expected.len != stops) return error.Unfilled;
    var checksum: u64 = 0;
    for (expected) |p| checksum = ((checksum *% 31 +% p.worker) *% 31 +% p.task) *% 31 +% p.cost;
    if (checksum != 0xd5ecd0c5ca48fb8a) return error.ChangedWorkload;

    var times: [modes.len]Series = undefined;
    var matching: Series = undefined;
    for (0..samples) |sample| {
        for (0..modes.len) |i| {
            const index = (sample + i) % modes.len;
            const start = std.Io.Clock.awake.now(io);
            try work.run(io, modes[index], &matrix);
            times[index][sample] = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
            try check(&reference, &matrix);
        }
        const loops = 100;
        const start = std.Io.Clock.awake.now(io);
        for (0..loops) |_| {
            const pairs = try plan.solve(drivers, stops, &matrix);
            std.mem.doNotOptimizeAway(pairs.ptr);
        }
        matching[sample] = @divTrunc(start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds(), loops);
        var actual: u64 = 0;
        for (plan.pairs.items) |p| actual = ((actual *% 31 +% p.worker) *% 31 +% p.task) *% 31 +% p.cost;
        if (actual != checksum) return error.ChangedAssignment;
    }
    std.debug.print("{d} drivers, {d} stops, {d} quotes, {d} samples, checksum 0x{x}\n", .{ drivers, stops, count, samples, checksum });
    for (modes, times) |mode, series| std.debug.print("{s} | median {d} ns\n", .{ @tagName(mode), median(series) });
    std.debug.print("{d} cached fields | {d} bytes of steps and frontier storage\n", .{ work.cache.count(), work.cache.fieldBytes() });
    std.debug.print("matching | median {d} ns | scratch costs {d} bytes, paths {d} bytes\n", .{ median(matching), without_paths, with_paths });
}
