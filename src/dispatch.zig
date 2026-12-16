//! Match available workers to simultaneous tasks. Maximize the number
//! assigned, then minimize their combined cost. The host supplies eligibility,
//! costs and stable ordering. No game-specific priorities or travel rules.
const std = @import("std");
const t = std.testing;

/// Null means unavailable. Every u64 value, including zero and the largest
/// possible path cost, is a legal offer.
pub const Cost = ?u64;
pub const Pair = struct {
    worker: usize,
    task: usize,
    cost: u64,

    fn byWorker(_: void, a: Pair, b: Pair) bool {
        return a.worker < b.worker;
    }
};

const inf = std.math.maxInt(i128);
const Column = struct {
    row: usize = 0,
    price: i128 = 0,
    slack: i128 = inf,
    predecessor: usize = 0,
    visited: bool = false,
};

const Matrix = struct {
    tasks: usize,
    costs: []const Cost,
    transpose: bool,

    /// The Hungarian algorithm indexes both sides starting at one. Use
    /// the smaller dimension as rows without allocating another matrix.
    fn pair(self: Matrix, i: usize, j: usize) ?Pair {
        const worker = if (self.transpose) j - 1 else i - 1;
        const task = if (self.transpose) i - 1 else j - 1;
        const cost = self.costs[worker * self.tasks + task] orelse return null;
        return .{ .worker = worker, .task = task, .cost = cost };
    }
};

/// Reusable scratch for a single writer. Excluding the input matrix, space
/// is linear in workers + tasks. A solve takes O(min(W,T)^2 * max(W,T)).
pub const Plan = struct {
    allocator: std.mem.Allocator,
    prices: std.ArrayList(i128) = .empty,
    columns: std.ArrayList(Column) = .empty,
    pairs: std.ArrayList(Pair) = .empty,
    total: u128 = 0,

    pub fn deinit(self: *Plan) void {
        self.prices.deinit(self.allocator);
        self.columns.deinit(self.allocator);
        self.pairs.deinit(self.allocator);
        self.* = undefined;
    }

    /// Rows are workers, columns are tasks. Input index w * tasks + t is
    /// the cost of sending worker w to task t. Results are sorted by worker,
    /// and borrow this plan until the next successful solve or deinit.
    /// Failure preserves the last result. Inputs are never retained.
    pub fn solve(self: *Plan, workers: usize, tasks: usize, costs: []const Cost) ![]const Pair {
        const size = std.math.mul(usize, workers, tasks) catch return error.InvalidDimensions;
        if (size != costs.len) return error.InvalidDimensions;
        const n = @min(workers, tasks);
        const m = @max(workers, tasks);
        if (n == 0) {
            self.pairs.clearRetainingCapacity();
            self.total = 0;
            return self.pairs.items;
        }

        // Only scratch arrays can move before the last fallible call.
        try self.prices.resize(self.allocator, n + 1);
        try self.columns.resize(self.allocator, m + 1);
        try self.pairs.ensureTotalCapacity(self.allocator, n);
        const matrix = Matrix{ .tasks = tasks, .costs = costs, .transpose = workers > tasks };
        const prices = self.prices.items;
        const cols = self.columns.items;
        @memset(prices, 0);
        @memset(cols, .{});

        // Any partial assignment can be extended via missing edges. Each
        // missing edge costs more than every possible real edge together,
        // so it is always preferable to fill another task. The smaller axis
        // fits within sqrt(maxInt(usize)) because the matrix is a real slice.
        const missing = @as(i128, n) * std.math.maxInt(u64) + 1;
        for (1..n + 1) |row| {
            for (cols) |*col| {
                col.visited = false;
                col.slack = inf;
            }
            cols[0].row = row;
            var j: usize = 0;
            while (true) {
                cols[j].visited = true;
                const i = cols[j].row;
                var delta: i128 = inf;
                var next: usize = 0;
                for (cols[1..], 1..) |*col, k| {
                    if (col.visited) continue;
                    const price: i128 = if (matrix.pair(i, k)) |p| p.cost else missing;
                    const reduced = price - prices[i] - col.price;
                    if (reduced < col.slack) {
                        col.slack = reduced;
                        col.predecessor = j;
                    }
                    // Prefer an immediately free endpoint at equal slack.
                    // Otherwise keep the first column in stable input order.
                    if (col.slack < delta or (col.slack == delta and col.row == 0 and cols[next].row != 0)) {
                        delta = col.slack;
                        next = k;
                    }
                }
                std.debug.assert(next != 0 and delta >= 0);
                for (cols, 0..) |*col, k| {
                    if (col.visited) {
                        prices[col.row] += delta;
                        if (k != 0) col.price -= delta;
                    } else col.slack -= delta;
                }
                j = next;
                if (cols[j].row == 0) break;
            }

            // Follow the alternating path back to the new row.
            while (j != 0) {
                const prev = cols[j].predecessor;
                cols[j].row = cols[prev].row;
                j = prev;
            }
        }

        self.pairs.clearRetainingCapacity();
        self.total = 0;
        for (cols[1..], 1..) |col, j| {
            if (col.row == 0) continue;
            const selected = matrix.pair(col.row, j) orelse continue;
            self.total += selected.cost;
            self.pairs.appendAssumeCapacity(selected);
        }
        if (!matrix.transpose) std.mem.sort(Pair, self.pairs.items, {}, Pair.byWorker);
        return self.pairs.items;
    }
};

test "only one worker can reach the last job, even at maximum cost" {
    var plan: Plan = .{ .allocator = t.allocator };
    defer plan.deinit();
    const max = std.math.maxInt(u64);
    const costs = [_]Cost{
        0,   0,    max,
        max, null, null,
        1,   max,  null,
    };
    const pairs = try plan.solve(3, 3, &costs);
    try t.expectEqualSlices(Pair, &.{
        .{ .worker = 0, .task = 2, .cost = max },
        .{ .worker = 1, .task = 0, .cost = max },
        .{ .worker = 2, .task = 1, .cost = max },
    }, pairs);
    try t.expectEqual(3 * @as(u128, max), plan.total);
    try t.expectError(error.InvalidDimensions, plan.solve(3, 4, &costs));
    try t.expectError(error.InvalidDimensions, plan.solve(std.math.maxInt(usize), 2, &.{}));
    try t.expectEqual(3 * @as(u128, max), plan.total);
    try t.expectEqual(3, pairs.len);
    try t.expectEqual(0, (try plan.solve(13, 0, &.{})).len);
    try t.expectEqual(0, plan.total);
}

test "ties, unavailable tasks, and rectangular matrices are stable after reuse" {
    var backing: [4096]u8 = undefined;
    var fixed = std.heap.FixedBufferAllocator.init(&backing);
    var plan: Plan = .{ .allocator = fixed.allocator() };
    defer plan.deinit();
    const costs: [12]Cost = @splat(0);
    const expected = [_]Pair{
        .{ .worker = 0, .task = 0, .cost = 0 },
        .{ .worker = 1, .task = 1, .cost = 0 },
        .{ .worker = 2, .task = 2, .cost = 0 },
    };
    try t.expectEqualSlices(Pair, &expected, try plan.solve(4, 3, &costs));
    const used = fixed.end_index;
    try t.expectEqualSlices(Pair, &expected, try plan.solve(3, 4, &costs));
    try t.expectEqual(used, fixed.end_index);
    const huge: [256]Cost = @splat(3);
    try t.expectError(error.OutOfMemory, plan.solve(1, 256, &huge));
    try t.expectEqualSlices(Pair, &expected, plan.pairs.items);
    try t.expectEqual(0, (try plan.solve(1, 2, &.{ null, null })).len);
    const single = try plan.solve(4, 1, &.{ 6, null, 1, 3 });
    try t.expectEqualSlices(Pair, &.{.{ .worker = 2, .task = 0, .cost = 1 }}, single);
}

const Score = struct {
    filled: usize = 0,
    cost: u128 = 0,
    fn better(a: Score, b: Score) bool {
        return a.filled > b.filled or (a.filled == b.filled and a.cost < b.cost);
    }
};

// Independent oracle for small matrices. Enumerate every subset and
// assignment, including the choice of leaving a worker idle.
fn exhaustive(tasks: usize, costs: []const Cost, taken: u8) Score {
    if (costs.len == 0) return .{};
    var best = exhaustive(tasks, costs[tasks..], taken);
    for (costs[0..tasks], 0..) |value, j| {
        const price = value orelse continue;
        const mask = @as(u8, 1) << @intCast(j);
        if (taken & mask != 0) continue;
        var score = exhaustive(tasks, costs[tasks..], taken | mask);
        score.cost += price;
        score.filled += 1;
        if (score.better(best)) best = score;
    }
    return best;
}

fn check(plan: *Plan, workers: usize, tasks: usize, costs: []const Cost) !void {
    const answer = try plan.solve(workers, tasks, costs);
    var used: [6]bool = @splat(false);
    var actual = Score{};
    for (answer, 0..) |pair, i| {
        try t.expect(pair.worker < workers and pair.task < tasks);
        if (i > 0) try t.expect(answer[i - 1].worker < pair.worker);
        try t.expect(!used[pair.task]);
        used[pair.task] = true;
        try t.expectEqual(costs[pair.worker * tasks + pair.task].?, pair.cost);
        actual.filled += 1;
        actual.cost += pair.cost;
    }
    try t.expectEqual(plan.total, actual.cost);
    try t.expectEqualDeep(exhaustive(tasks, costs, 0), actual);
}

test "every three-by-three access pattern and varied costs agree with exhaustive assignment" {
    var plan: Plan = .{ .allocator = t.allocator };
    defer plan.deinit();
    var costs: [36]Cost = undefined;
    var r = @import("rng.zig").at(729, 1, 2, 3);
    for (0..512) |mask| {
        for (costs[0..9], 0..) |*cost, i| {
            cost.* = if (mask & (@as(usize, 1) << @intCast(i)) == 0) null else r.below(7);
        }
        try check(&plan, 3, 3, costs[0..9]);
    }
    for (0..7) |workers| for (0..7) |tasks| {
        const offers = costs[0 .. workers * tasks];
        for (0..12) |_| {
            for (offers) |*cost| {
                cost.* = switch (r.below(6)) {
                    0, 1 => null,
                    2 => std.math.maxInt(u64),
                    3 => 0,
                    4 => r.below(12),
                    else => r.next(),
                };
            }
            try check(&plan, workers, tasks, offers);
        }
    };
}

fn allocate(a: std.mem.Allocator) !void {
    var plan: Plan = .{ .allocator = a };
    defer plan.deinit();
    try check(&plan, 3, 2, &.{ 8, 3, null, 1, 4, 6 });
    try check(&plan, 2, 3, &.{ 8, 3, null, 1, 4, 6 });
}

test "partial allocation failures release all dispatch scratch" {
    try t.checkAllAllocationFailures(t.allocator, allocate, .{});
}
