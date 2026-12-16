//! Independent goals, mixed access profiles. Compare every path with the
//! serial reference before reporting timings of repeated warm batches.
const std = @import("std");
const geo = @import("geonomos");
const terrain = @import("routes.zig");
const route = geo.route;
const repeats = 7;
const Samples = [repeats]i96;

fn requests(queries: []route.Request, width: usize) void {
    for (queries, 0..) |*query, i| {
        var rng = geo.rng.at(73, i, 12, 9);
        query.* = .{
            .start = @intCast(rng.below(width * width)),
            .goal = @intCast(rng.below(width * width)),
            .policy = .{
                .gates = i % 3 != 1,
                .off_road = if (i % 3 == 0) 1 else 12,
                .leave_blocked = i % 7 == 0,
            },
        };
    }
}

fn median(samples: Samples) i96 {
    var copy = samples;
    std.mem.sort(i96, &copy, {}, std.sort.asc(i96));
    return copy[repeats / 2];
}

fn verify(batch: *const route.Batch, reference: *route.Search, map: *const route.Map, qs: []const route.Request) !u64 {
    if (batch.count() != qs.len) return error.IncompleteBatch;
    var sum: u64 = 0;
    for (qs, 0..) |q, i| {
        const expected = try reference.findWith(map, q.start, q.goal, q.policy);
        const result = try batch.get(i);
        if (result.expanded != reference.expanded) return error.ExpansionMismatch;
        sum = sum *% 31 +% result.expanded;
        if (expected) |path| {
            const actual = result.path orelse return error.MissingRoute;
            if (actual.cost != path.cost) return error.CostMismatch;
            if (!std.mem.eql(u32, actual.cells, path.cells)) return error.ChangedPath;
            sum = sum *% 31 +% path.cost;
            for (path.cells) |cell| sum = sum *% 31 +% cell;
        } else if (result.path != null) return error.UnexpectedRoute;
    }
    return sum;
}

pub fn main(init: std.process.Init) !void {
    const io = init.io;
    const args = try init.minimal.args.toSlice(init.arena.allocator());
    const large = args.len == 2 and std.mem.eql(u8, args[1], "--large");
    if (args.len != 1 and !large) return error.ExpectedLargeOption;
    const width: usize = if (large) 512 else terrain.width;
    var map = try route.Map.init(init.gpa, width, width);
    defer map.deinit();
    try terrain.populate(&map);
    var buffer: [384]route.Request = undefined;
    const qs = buffer[0..if (large) @as(usize, 48) else buffer.len];
    requests(qs, width);
    var reference: route.Search = .{ .allocator = init.gpa };
    defer reference.deinit();
    const workers = [_]usize{ 1, 2, 4 };
    var batches: [workers.len]route.Batch = @splat(.{ .allocator = init.gpa });
    defer for (&batches) |*batch| batch.deinit();
    var checksum: u64 = 0;
    for (&batches, workers) |*batch, count| {
        try batch.run(io, count, &map, qs);
        const sum = try verify(batch, &reference, &map, qs);
        if (count != 1 and sum != checksum) return error.Mismatch;
        checksum = sum;
    }
    const expected: u64 = if (large) 0xee4cf2259ade2d92 else 0x815ca311690800cf;
    if (checksum != expected) return error.ChangedWorkload;
    var samples: [workers.len]Samples = undefined;
    for (0..repeats) |sample| {
        for (0..workers.len) |i| {
            const k = (sample + i) % workers.len;
            const start = std.Io.Clock.awake.now(io);
            try batches[k].run(io, workers[k], &map, qs);
            samples[k][sample] = start.durationTo(std.Io.Clock.awake.now(io)).toNanoseconds();
        }
    }
    std.debug.print("{d}x{d}, {d} independent requests, {d} samples, checksum 0x{x}\n", .{ width, width, qs.len, repeats, checksum });
    for (&batches, workers, samples) |*batch, count, times| {
        if (try verify(batch, &reference, &map, qs) != checksum) return error.Mismatch;
        std.debug.print("Workers {d} | median {d} ns | caller retries {d} | retained {d} bytes\n", .{ count, median(times), batch.retries, batch.retainedBytes() });
    }
}
