//! Price repeated trips by destination and movement profile. The caller
//! sets the field limit. A moving origin never invalidates a destination.
const std = @import("std");
const route = @import("route.zig");
const flow = @import("flow.zig");
const jobs = @import("jobs.zig");
const t = std.testing;
const none = std.math.maxInt(usize);

const Key = struct { goal: u32, policy: route.Policy };
const Slot = struct {
    field: flow.Field,
    key: ?Key = null,
    keep: bool = false,
    retry: bool = false,
};

const Work = struct {
    map: *const route.Map,
    slots: []Slot,
    pending: []const usize,

    fn build(self: *const Work, lane: usize, stride: usize) void {
        var i = lane;
        while (i < self.pending.len) : (i += stride) {
            const slot = &self.slots[self.pending[i]];
            const key = slot.key.?;
            slot.field.rebuildBounded(self.map, &.{key.goal}, key.policy) catch |err| switch (err) {
                error.OutOfMemory => slot.retry = true,
                // Policies and goals were checked on the caller.
                else => unreachable,
            };
        }
    }
};

pub const Cache = struct {
    allocator: std.mem.Allocator,
    /// Maximum retained fields. Set at initialization, before first use.
    limit: usize,
    slots: std.ArrayList(Slot) = .empty,
    groups: std.AutoArrayHashMapUnmanaged(Key, usize) = .empty,
    indices: std.ArrayList(usize) = .empty,
    pending: std.ArrayList(usize) = .empty,
    source: ?*const route.Map = null,
    revision: u64 = 0,
    /// How many destination fields were built on the last successful call.
    rebuilt: usize = 0,
    retries: usize = 0,

    pub fn deinit(self: *Cache) void {
        for (self.slots.items) |*slot| slot.field.deinit();
        self.slots.deinit(self.allocator);
        self.groups.deinit(self.allocator);
        self.indices.deinit(self.allocator);
        self.pending.deinit(self.allocator);
        self.* = undefined;
    }

    /// Forget all maps and keys, preserving storage. Clear the cache before
    /// destroying the map or replacing it at the same address.
    pub fn clear(self: *Cache) void {
        self.source = null;
        self.rebuilt = 0;
        self.retries = 0;
        self.groups.clearRetainingCapacity();
        self.indices.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
        for (self.slots.items) |*slot| {
            slot.key = null;
            slot.field.source = null;
        }
    }

    /// Number of distinct passable goal and policy combinations requested.
    pub fn count(self: *const Cache) usize {
        return self.groups.count();
    }

    /// Total retained step and frontier storage, including idle fields.
    /// Excludes the index, requests and allocator bookkeeping.
    pub fn fieldBytes(self: *const Cache) usize {
        var total: usize = 0;
        for (self.slots.items) |*slot| total += slot.field.retainedBytes();
        return total;
    }

    /// Borrow a requested field until the next call to runCosts, clear or
    /// deinit. As with a standalone Field, map mutations invalidate steps.
    pub fn get(self: *const Cache, goal: u32, policy: route.Policy) ?*const flow.Field {
        const index = self.groups.get(.{ .goal = goal, .policy = policy }) orelse return null;
        return &self.slots.items[index].field;
    }

    // Group before selecting eviction slots. A new key must never evict a
    // field needed by a later request in the same round.
    fn group(self: *Cache, map: *const route.Map, requests: []const route.Request) !void {
        self.groups.clearRetainingCapacity();
        self.pending.clearRetainingCapacity();
        try self.indices.resize(self.allocator, requests.len);
        const cells = map.grid.cells;
        for (requests, self.indices.items) |q, *index| {
            if (q.start >= cells.len or q.goal >= cells.len) return error.InvalidCell;
            try map.validate(q.policy);
            if (cells[q.goal].weight == 0) {
                index.* = none;
                continue;
            }
            const item = try self.groups.getOrPut(self.allocator, .{ .goal = @intCast(q.goal), .policy = q.policy });
            if (!item.found_existing) {
                if (self.groups.count() > self.limit) return error.TooManyFields;
                item.value_ptr.* = none;
            }
            index.* = item.index;
        }

        try self.slots.ensureTotalCapacityPrecise(self.allocator, self.count());
        while (self.slots.items.len < self.count()) {
            self.slots.appendAssumeCapacity(.{ .field = .{ .allocator = self.allocator } });
        }
        for (self.slots.items, 0..) |*slot, i| {
            slot.keep = false;
            const key = slot.key orelse continue;
            const index = self.groups.getPtr(key) orelse continue;
            index.* = i;
            slot.keep = true;
        }

        var cursor: usize = 0;
        const reserve = @min(cells.len, 4 * (map.grid.width + map.grid.height));
        for (self.groups.keys(), self.groups.values()) |key, *index| {
            if (index.* != none) continue;
            while (self.slots.items[cursor].keep) cursor += 1;
            const slot = &self.slots.items[cursor];
            index.* = cursor;
            slot.key = key;
            slot.keep = true;
            slot.retry = false;
            try slot.field.reserve(cells.len, reserve);
            try self.pending.append(self.allocator, cursor);
            cursor += 1;
        }
    }

    /// Quote one cost per request in input order. A map edit invalidates
    /// all fields. Caller-owned output is unchanged on failure. For a round
    /// with too many distinct keys, use route.Batch.runCosts instead.
    pub fn runCosts(self: *Cache, io: std.Io, workers: usize, map: *const route.Map, requests: []const route.Request, output: []?u64) !void {
        errdefer self.clear();
        if (requests.len != output.len) return error.SizeMismatch;
        _ = try jobs.laneCount(workers, requests.len);
        if (map != self.source or map.revision != self.revision) self.clear();
        self.source = map;
        self.revision = map.revision;
        try self.group(map, requests);

        const work = Work{ .map = map, .slots = self.slots.items, .pending = self.pending.items };
        try jobs.lanes(io, workers, work.pending.len, &work, Work.build);
        self.rebuilt = work.pending.len;
        self.retries = 0;
        for (work.pending) |i| {
            const slot = &work.slots[i];
            if (!slot.retry) continue;
            self.retries += 1;
            const key = slot.key.?;
            try slot.field.rebuild(map, &.{key.goal}, key.policy);
        }

        const slots = self.groups.values();
        for (requests, self.indices.items, output) |q, index, *price| {
            if (index == none) {
                // The only valid trip to a blocked goal is a stationary one
                // under the explicit leave_blocked convention.
                price.* = if (q.start == q.goal and q.policy.leave_blocked) 0 else null;
                continue;
            }
            const field = &self.slots.items[slots[index]].field;
            const step = field.step(q.start) catch unreachable;
            price.* = if (step) |s| s.cost else null;
        }
    }
};

fn check(cache: *Cache, search: *route.Search, workers: usize, map: *const route.Map, requests: []const route.Request) !void {
    var buffer: [192]?u64 = undefined;
    const prices = buffer[0..requests.len];
    try cache.runCosts(t.io, workers, map, requests, prices);
    for (requests, prices) |q, price| {
        const path = try search.findWith(map, q.start, q.goal, q.policy);
        try t.expectEqual(if (path) |p| @as(?u64, p.cost) else null, price);
        if (cache.get(@intCast(q.goal), q.policy)) |field| {
            var cells: [1024]u32 = undefined;
            const traced = try field.trace(q.start, &cells);
            try t.expectEqual(path != null, traced != null);
            if (traced) |p| {
                try t.expectEqual(price.?, p.cost);
                try t.expectEqual(q.start, p.cells[0]);
                try t.expectEqual(q.goal, p.cells[p.cells.len - 1]);
            }
        } else try t.expectEqual(0, map.grid.cells[q.goal].weight);
    }
}

test "moving drivers and reordered requests reuse profiles, edits and changed goals rebuild" {
    var tracked = t.FailingAllocator.init(t.allocator, .{});
    const a = tracked.allocator();
    const width = 24;
    const n = width * 19;
    var map = try route.Map.init(t.allocator, width, 19);
    defer map.deinit();
    var cache: Cache = .{ .allocator = a, .limit = 24 };
    defer cache.deinit();
    var search: route.Search = .{ .allocator = t.allocator };
    defer search.deinit();
    for (0..n) |i| {
        if (i % 11 == 1) try map.setRoad(i, true);
        if (i % 17 == 2 and i > 24) try map.setWeight(i, 0);
        if (i % width == 11) try map.setEdge(i, i + 1, if (i / width == 10) .gate else .wall);
    }
    map.prepareRoads();
    var qs: [192]route.Request = undefined;
    for (&qs, 0..) |*q, i| {
        q.* = .{
            .start = (i * 53) % n,
            .goal = i % 12,
            .policy = .{ .gates = (i / 12) % 2 == 1, .off_road = 12, .leave_blocked = true },
        };
    }
    try check(&cache, &search, 4, &map, &qs);
    try t.expectEqual(24, cache.count());
    try t.expectEqual(24, cache.rebuilt);
    try t.expect(cache.fieldBytes() >= n * 24 * @sizeOf(flow.Step));
    const allocations = tracked.alloc_index;
    const resizes = tracked.resize_index;
    for (&qs) |*q| q.start = (q.start + 11) % n;
    std.mem.reverse(route.Request, &qs);
    try check(&cache, &search, 1, &map, &qs);
    try t.expectEqual(allocations, tracked.alloc_index);
    try t.expectEqual(resizes, tracked.resize_index);
    try t.expectEqual(0, cache.rebuilt);
    for (&qs) |*q| if (q.goal == 11) {
        q.goal = 19;
    };
    try check(&cache, &search, 3, &map, &qs);
    try t.expectEqual(2, cache.rebuilt);
    const old = cache.get(19, qs[0].policy).?;
    try map.setEdge(10 * width + 11, 10 * width + 12, .wall);
    try t.expectError(error.StaleField, old.step(1));
    try check(&cache, &search, 4, &map, &qs);
    try t.expectEqual(24, cache.rebuilt);
    try map.setWeight(19, 0);
    try check(&cache, &search, 4, &map, &qs);
    try t.expectEqual(22, cache.rebuilt);
    try t.expect(cache.get(19, qs[0].policy) == null);
    cache.clear();
    try check(&cache, &search, 2, &map, &qs);
    try t.expectEqual(22, cache.rebuilt);
}

test "blocked destinations, stationary requests and limits preserve output on failure" {
    const a = t.allocator;
    var map = try route.Map.init(a, 8, 5);
    defer map.deinit();
    var cache = Cache{ .allocator = a, .limit = 2 };
    defer cache.deinit();
    var search: route.Search = .{ .allocator = a };
    defer search.deinit();
    try map.setWeight(0, 0);
    const qs = [_]route.Request{
        .{ .start = 0, .goal = 0, .policy = .{ .leave_blocked = true } },
        .{ .start = 0, .goal = 0 },
        .{ .start = 1, .goal = 0, .policy = .{ .leave_blocked = true } },
        .{ .start = 0, .goal = 1, .policy = .{ .leave_blocked = true } },
        .{ .start = 0, .goal = 1 },
        .{ .start = 1, .goal = 2 },
    };
    try check(&cache, &search, 1, &map, qs[0..5]);
    try t.expectEqual(2, cache.count());
    var prices: [qs.len]?u64 = @splat(645);
    const before = prices;
    try t.expectError(error.TooManyFields, cache.runCosts(t.io, 1, &map, &qs, &prices));
    try t.expectEqual(0, cache.count());
    try t.expectError(error.InvalidWorkerCount, cache.runCosts(t.io, 0, &map, &qs, &prices));
    try t.expectError(error.SizeMismatch, cache.runCosts(t.io, 2, &map, qs[0..2], &prices));
    try t.expectError(error.InvalidCell, cache.runCosts(t.io, 2, &map, &.{.{ .start = 1, .goal = 40 }}, prices[0..1]));
    try t.expectError(error.InvalidWeight, cache.runCosts(t.io, 2, &map, &.{.{ .start = 1, .goal = 1, .policy = .{ .off_road = 0 } }}, prices[0..1]));
    try t.expectEqualDeep(before, prices);
    try check(&cache, &search, 1, &map, &.{});
    try t.expectEqual(0, cache.count());
}

fn allocate(a: std.mem.Allocator) !void {
    var map = try route.Map.init(t.allocator, 17, 11);
    defer map.deinit();
    var cache = Cache{ .allocator = a, .limit = 16 };
    defer cache.deinit();
    var qs: [16]route.Request = undefined;
    for (&qs, 0..) |*q, i| q.* = .{ .start = 180, .goal = i };
    var prices: [16]?u64 = @splat(42);
    const before = prices;
    cache.runCosts(t.io, 2, &map, &qs, &prices) catch |err| {
        try t.expectEqual(0, cache.count());
        try t.expectEqualDeep(before, prices);
        return err;
    };
    try t.expectEqual(16, cache.count());
}

test "cache growth failure publishes neither incomplete fields nor partial costs" {
    try t.checkAllAllocationFailures(t.allocator, allocate, .{});
}

test "many slow side streets exhaust the initial frontier and retry once on the caller" {
    const side = 96;
    var map = try route.Map.init(t.allocator, side, side);
    defer map.deinit();
    // Over a thousand cul-de-sacs sit one expensive step from the street.
    // The reverse frontier must hold them until after the streets are done.
    for (0..side / 3) |z| for (0..side / 3) |x| {
        const end = (z * 3 + 1) * side + x * 3 + 2;
        try map.setWeight(end - 1, route.max_weight);
        try map.setEdge(end, end - side, .wall);
        try map.setEdge(end, end + side, .wall);
        if (end % side + 1 < side) try map.setEdge(end, end + 1, .wall);
    };
    var cache: Cache = .{ .allocator = t.allocator, .limit = 2 };
    defer cache.deinit();
    const qs = [_]route.Request{
        .{ .start = side + 2, .goal = 0 },
        .{ .start = side * side - 1, .goal = 1 },
    };
    var prices: [qs.len]?u64 = undefined;
    try cache.runCosts(t.io, 2, &map, &qs, &prices);
    try t.expectEqual(2, cache.retries);
    try t.expectEqual(2, cache.rebuilt);
    try t.expectEqual(route.max_weight * route.straight + route.diagonal, prices[0].?);
    const expected = prices;
    cache.clear();
    try cache.runCosts(t.io, 1, &map, &qs, &prices);
    try t.expectEqual(0, cache.retries);
    try t.expectEqualDeep(expected, prices);
}
