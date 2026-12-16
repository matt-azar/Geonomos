//! Full, ordered A* results for many independent start and goal pairs.
//! The calling thread owns all allocation. Workers only touch their own
//! lane's scratch space and their assigned result descriptors.
const std = @import("std");
const jobs = @import("jobs.zig");
const route = @import("route.zig");
const Allocator = std.mem.Allocator;
const t = std.testing;

pub const Request = struct {
    start: usize,
    goal: usize,
    policy: route.Policy = .{},
};

pub const Result = struct {
    path: ?route.Path,
    expanded: usize,
};

// Keep offsets until every lane has finished growing. Addresses of cells
// must never escape during a potential retry.
const Span = struct {
    first: usize = 0,
    end: usize = 0,
    expanded: usize = 0,
    cost: u64 = 0,
    retry: bool = false,
    reachable: bool = false,
};

const Lane = struct {
    search: route.Search,
    paths: std.ArrayList(u32) = .empty,

    fn prepare(self: *Lane, map: *const route.Map, requests: usize, costs_only: bool) !void {
        const n = map.grid.cells.len;
        const side_sum = map.grid.width + map.grid.height;
        const path_size = if (costs_only) 0 else @min(n, 2 * side_sum);
        self.paths.clearRetainingCapacity();
        try self.search.reserve(n, @min(n * 4, 8 * side_sum), path_size);
        try self.paths.ensureTotalCapacityPrecise(self.search.allocator, @min(65536, requests *| path_size));
    }

    fn query(self: *Lane, map: *const route.Map, q: Request, comptime bounded: bool, costs_only: bool) !Span {
        if (costs_only) {
            const price = if (bounded)
                try self.search.costBounded(map, q.start, q.goal, q.policy)
            else
                try self.search.cost(map, q.start, q.goal, q.policy);
            return .{ .cost = price orelse 0, .reachable = price != null, .expanded = self.search.expanded };
        }
        const result = if (bounded)
            try self.search.findBounded(map, q.start, q.goal, q.policy)
        else
            try self.search.findWith(map, q.start, q.goal, q.policy);
        const path = result orelse return .{ .expanded = self.search.expanded };
        const first = self.paths.items.len;
        if (bounded) {
            try self.paths.appendSliceBounded(path.cells);
        } else {
            try self.paths.appendSlice(self.search.allocator, path.cells);
        }
        return .{ .first = first, .end = self.paths.items.len, .expanded = self.search.expanded, .cost = path.cost, .reachable = true };
    }
};

const Work = struct {
    map: *const route.Map,
    requests: []const Request,
    lanes: []Lane,
    spans: []Span,
    costs_only: bool,

    fn process(self: *const Work, lane: usize, stride: usize) void {
        var i = lane;
        while (i < self.requests.len) : (i += stride) {
            self.spans[i] = self.lanes[lane].query(self.map, self.requests[i], true, self.costs_only) catch |err| switch (err) {
                error.OutOfMemory => .{ .retry = true },
                // All endpoints and policies were checked on the caller.
                error.InvalidCell, error.InvalidWeight, error.RoadsNotPrepared => unreachable,
            };
        }
    }
};

pub const Batch = struct {
    allocator: Allocator,
    lanes: std.ArrayList(Lane) = .empty,
    spans: std.ArrayList(Span) = .empty,
    active: usize = 0,
    /// Number of queries that needed more storage on the most recent run.
    retries: usize = 0,
    revision: u64 = 0,

    pub fn deinit(self: *Batch) void {
        for (self.lanes.items) |*lane| {
            lane.search.deinit();
            lane.paths.deinit(self.allocator);
        }
        self.spans.deinit(self.allocator);
        self.lanes.deinit(self.allocator);
        self.* = undefined;
    }

    pub fn count(self: *const Batch) usize {
        return if (self.active == 0) 0 else self.spans.items.len;
    }

    /// Bytes retained by all dynamic arrays, including currently idle lanes.
    /// Excludes the borrowed inputs and the allocator's own bookkeeping.
    pub fn retainedBytes(self: *const Batch) usize {
        var total = self.lanes.capacity * @sizeOf(Lane) + self.spans.capacity * @sizeOf(Span);
        for (self.lanes.items) |lane| {
            total += lane.search.nodes.capacity * route.node_bytes;
            total += lane.search.heap.capacity * @sizeOf(u128);
            total += (lane.search.path.capacity + lane.paths.capacity) * @sizeOf(u32);
        }
        return total;
    }

    /// Stable until the next run or deinit. The map can be edited again
    /// after run returns. These paths are for the recorded revision only.
    pub fn get(self: *const Batch, index: usize) !Result {
        if (index >= self.count()) return error.InvalidRequest;
        const span = self.spans.items[index];
        const paths = self.lanes.items[index % self.active].paths.items;
        return .{
            .expanded = span.expanded,
            .path = if (!span.reachable) null else .{
                .cells = paths[span.first..span.end],
                .cost = span.cost,
            },
        };
    }

    /// Invalidates previous results, including on failure. No partial batch
    /// is published if validation, allocation or the job group fails.
    pub fn run(self: *Batch, io: std.Io, workers: usize, map: *const route.Map, requests: []const Request) !void {
        return self.compute(io, workers, map, requests, null);
    }

    /// Write one optional cost per request, without building any paths.
    /// The caller owns the output. It is unchanged on failure. As with run,
    /// this invalidates prior batch results and requires stable inputs.
    pub fn runCosts(self: *Batch, io: std.Io, workers: usize, map: *const route.Map, requests: []const Request, output: []?u64) !void {
        return self.compute(io, workers, map, requests, output);
    }

    fn compute(self: *Batch, io: std.Io, workers: usize, map: *const route.Map, requests: []const Request, output: ?[]?u64) !void {
        self.active = 0;
        self.retries = 0;
        if (output) |costs| if (costs.len != requests.len) return error.SizeMismatch;
        const n = try jobs.laneCount(workers, requests.len);
        self.revision = map.revision;
        if (n == 0) return;
        for (requests) |q| {
            if (q.start >= map.grid.cells.len or q.goal >= map.grid.cells.len) return error.InvalidCell;
            try map.validate(q.policy);
        }
        try self.spans.resize(self.allocator, requests.len);
        try self.lanes.ensureTotalCapacityPrecise(self.allocator, n);
        while (self.lanes.items.len < n) {
            self.lanes.appendAssumeCapacity(.{ .search = .{ .allocator = self.allocator } });
        }
        const lanes = self.lanes.items[0..n];
        for (lanes, 0..) |*lane, i| {
            try lane.prepare(map, 1 + (requests.len - 1 - i) / n, output != null);
        }
        const work = Work{ .map = map, .requests = requests, .lanes = lanes, .spans = self.spans.items, .costs_only = output != null };
        try jobs.lanes(io, workers, requests.len, &work, Work.process);

        // Retry only the requests that exceeded a capacity estimate. A
        // subsequent run of this workload reuses the larger allocations.
        for (self.spans.items, requests, 0..) |*span, req, i| {
            if (!span.retry) continue;
            self.retries += 1;
            span.* = try lanes[i % n].query(map, req, false, output != null);
        }
        if (output) |costs| {
            for (costs, self.spans.items) |*price, span| price.* = if (span.reachable) span.cost else null;
        } else self.active = n;
    }
};

test "ordered paths, costs and expansions match serial searches across edits and policies" {
    const width = 31;
    const n = width * 19;
    var map = try route.Map.init(t.allocator, width, 19);
    defer map.deinit();
    for (0..n) |i| {
        if (i % 23 == 0) try map.setWeight(i, 0);
        if (i % width == 15 or i / width == 9) try map.setRoad(i, true);
        if (i % width == 11) try map.setEdge(i - 1, i, if (i / width == 5) .gate else .wall);
    }
    var qs: [139]Request = undefined;
    for (&qs, 0..) |*q, id| {
        var r = @import("rng.zig").at(928, id, 10, 9);
        q.* = .{
            .start = @intCast(r.below(n)),
            .goal = @intCast(r.below(n)),
            .policy = .{ .gates = id % 2 == 0, .off_road = if (id % 3 == 0) 12 else 1, .leave_blocked = id % 5 == 0 },
        };
    }
    qs[0] = .{ .start = 0, .goal = 0, .policy = .{ .leave_blocked = true } };
    qs[1] = .{ .start = 1, .goal = 0 };
    qs[2] = .{ .start = 0, .goal = 1, .policy = .{ .leave_blocked = true } };
    var batch: Batch = .{ .allocator = t.allocator };
    defer batch.deinit();
    var search: route.Search = .{ .allocator = t.allocator };
    defer search.deinit();
    try t.expectError(error.RoadsNotPrepared, batch.run(t.io, 4, &map, &qs));
    map.prepareRoads();
    _ = try map.prepareRegions(false);
    _ = try map.prepareRegions(true);
    for ([_]usize{ 1, 2, 4, 7, 3, 1 }, 0..) |workers, k| {
        if (k == 3) {
            try map.setEdge(10, 11, .open);
            try map.setWeight(width + 1, 0);
            try t.expect(batch.revision != map.revision);
        }
        try batch.run(t.io, workers, &map, &qs);
        try t.expectEqual(qs.len, batch.count());
        try t.expectEqual(map.revision, batch.revision);
        var costs: [qs.len]?u64 = undefined;
        for (qs, 0..) |q, i| {
            const expected = try search.findWith(&map, q.start, q.goal, q.policy);
            const result = try batch.get(i);
            costs[i] = if (result.path) |path| path.cost else null;
            try t.expectEqual(search.expanded, result.expanded);
            if (expected) |p| {
                const actual = result.path orelse return error.MissingPath;
                try t.expectEqual(p.cost, actual.cost);
                try t.expectEqualSlices(u32, p.cells, actual.cells);
            } else try t.expect(result.path == null);
        }
        var actual: [qs.len]?u64 = undefined;
        try batch.runCosts(t.io, workers, &map, &qs, &actual);
        try t.expectEqualSlices(?u64, &costs, &actual);
        try t.expectEqual(0, batch.count());
        try t.expectError(error.InvalidRequest, batch.get(0));
    }
    try t.expectError(error.InvalidRequest, batch.get(qs.len));
    try batch.run(t.io, 64, &map, qs[0..3]);
    try t.expectEqual(3, batch.count());
    try batch.run(t.io, 1, &map, &.{});
    try t.expectEqual(0, batch.count());
    try t.expectError(error.InvalidWorkerCount, batch.run(t.io, 0, &map, &.{}));
    qs[3].goal = n;
    try t.expectError(error.InvalidCell, batch.run(t.io, 4, &map, &qs));
    try t.expectError(error.InvalidRequest, batch.get(0));
}

fn longDetour(a: Allocator) !void {
    const width = 23;
    const n = width * 21;
    var map = try route.Map.init(a, width, 21);
    defer map.deinit();
    for (0..n) |i| {
        const row = i / width;
        if (row % 2 == 0 or (row % 4 == 1 and i % width == width - 1) or
            (row % 4 == 3 and i % width == 0)) continue;
        try map.setWeight(i, 0);
    }
    var batch: Batch = .{ .allocator = a };
    defer batch.deinit();
    errdefer std.debug.assert(batch.count() == 0);
    const requests: [8]Request = @splat(.{ .start = 0, .goal = n - 1 });
    var costs: [requests.len]?u64 = @splat(123);
    try batch.runCosts(t.io, 2, &map, &requests, &costs);
    for (costs) |price| try t.expectEqual((11 * width + 9) * route.straight, price.?);
    try t.expectEqual(0, batch.retries);
    for (batch.lanes.items) |lane| {
        try t.expectEqual(0, lane.paths.capacity);
        try t.expectEqual(0, lane.search.path.capacity);
    }
    try batch.run(t.io, 2, &map, &requests);
    try t.expectEqual(requests.len, batch.retries);
    try batch.run(t.io, 2, &map, &requests);
    try t.expectEqual(0, batch.retries);
    for (0..requests.len) |i| {
        const cells = (try batch.get(i)).path.?.cells;
        try t.expectEqual(11 * width + 10, cells.len);
        try t.expectEqual(0, cells[0]);
        try t.expectEqual(n - 1, cells[cells.len - 1]);
    }
}

test "oversized detours retry on the caller and failed growth publishes no paths" {
    try t.checkAllAllocationFailures(t.allocator, longDetour, .{});
}

test "bounded searches never allocate and can be retried after each capacity error" {
    var map = try route.Map.init(t.allocator, 8, 8);
    defer map.deinit();
    var search: route.Search = .{ .allocator = t.allocator };
    defer search.deinit();
    try t.expectError(error.OutOfMemory, search.findBounded(&map, 0, 63, .{}));
    try search.reserve(64, 1, 1);
    try t.expectError(error.OutOfMemory, search.findBounded(&map, 0, 63, .{}));
    try search.reserve(64, 256, 1);
    try t.expectError(error.OutOfMemory, search.findBounded(&map, 0, 63, .{}));
    try t.expectEqual(route.diagonal * 7, (try search.costBounded(&map, 0, 63, .{})).?);
    try search.reserve(64, 256, 8);
    search.allocator = .failing;
    defer search.allocator = t.allocator;
    try t.expectEqualSlices(u32, &.{ 0, 9, 18, 27, 36, 45, 54, 63 }, (try search.findBounded(&map, 0, 63, .{})).?.cells);
}

test "repeating the same batch after warm-up needs no allocator and preserves storage" {
    var tracked = std.testing.FailingAllocator.init(t.allocator, .{});
    const a = tracked.allocator();
    var map = try route.Map.init(a, 15, 8);
    defer map.deinit();
    var batch: Batch = .{ .allocator = a };
    defer batch.deinit();
    try t.expectEqual(0, batch.retainedBytes());
    const qs: [20]Request = @splat(.{ .start = 0, .goal = 119 });
    try batch.run(t.io, 4, &map, &qs);
    const kept = batch.retainedBytes();
    const allocations = tracked.alloc_index;
    const resizes = tracked.resize_index;
    try t.expect(kept >= 4 * route.node_bytes * map.grid.cells.len);
    try batch.run(t.io, 4, &map, &qs);
    try t.expectEqual(0, batch.retries);
    try t.expectEqual(kept, batch.retainedBytes());
    try batch.run(t.io, 1, &map, qs[0..1]);
    try t.expectEqual(kept, batch.retainedBytes());
    try t.expectEqual(allocations, tracked.alloc_index);
    try t.expectEqual(resizes, tracked.resize_index);
}

test "a failed cost batch leaves caller output unchanged" {
    var map = try route.Map.init(t.allocator, 8, 8);
    defer map.deinit();
    var batch: Batch = .{ .allocator = .failing };
    defer batch.deinit();
    var costs: [2]?u64 = .{ 5, 0 };
    var qs: [2]Request = @splat(.{ .start = 0, .goal = 1 });
    try t.expectError(error.SizeMismatch, batch.runCosts(t.io, 1, &map, &qs, costs[0..1]));
    try t.expectError(error.OutOfMemory, batch.runCosts(t.io, 1, &map, &qs, &costs));
    qs[1].goal = 64;
    try t.expectError(error.InvalidCell, batch.runCosts(t.io, 1, &map, &qs, &costs));
    try t.expectEqualSlices(?u64, &.{ 5, 0 }, &costs);
}
