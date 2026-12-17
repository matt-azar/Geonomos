//! Preview a whole construction transaction without retaining drafts.
//! The application supplies the pricing and eligibility rules.
const std = @import("std");
const t = std.testing;
pub const Price = struct {
    cost: u64 = 0,
    refund: u64 = 0,
    pub fn balance(p: Price, cash: u64) !u64 {
        const result = @as(i128, cash) + p.refund - p.cost;
        if (result < 0) return error.InsufficientFunds;
        return std.math.cast(u64, result) orelse error.BalanceOverflow;
    }
};
pub const Quote = struct {
    price: Price = .{},
    remaining: ?u64 = null,
    reason: ?anyerror = null,
    cell: ?usize = null,
};

/// T must be a value type. price(ctx,index,before,after) must be pure and
/// return !Price. Change the revision on edits to rules, costs or terrain.
pub fn Project(comptime T: type) type {
    return struct {
        const Self = @This();
        plan: @import("layout.zig").Plan(T),
        cached: ?struct { revision: u64, cash: u64, quote: Quote } = null,
        pub fn init(a: std.mem.Allocator) Self {
            return .{ .plan = .init(a) };
        }
        pub fn deinit(self: *Self) void {
            self.plan.deinit();
        }
        pub fn clear(self: *Self) void {
            self.cached = null;
            self.plan.clear();
        }
        pub fn stage(self: *Self, layer: []const T, index: usize, value: T) !void {
            self.cached = null;
            try self.plan.set(layer, index, value);
        }
        fn evaluate(self: *const Self, layer: []const T, cash: u64, ctx: anytype, comptime price: anytype) Quote {
            if (self.plan.changes().len == 0) return .{ .reason = error.EmptyPlan };
            var sum = Price{};
            for (self.plan.changes()) |c| {
                if (c.index >= layer.len or !std.meta.eql(layer[c.index], c.before)) return .{ .reason = error.Conflict, .cell = c.index };
                const part: Price = price(ctx, c.index, c.before, c.after) catch |err| return .{ .reason = err, .cell = c.index };
                sum.cost = std.math.add(u64, sum.cost, part.cost) catch return .{ .reason = error.PriceOverflow };
                sum.refund = std.math.add(u64, sum.refund, part.refund) catch return .{ .reason = error.PriceOverflow };
            }
            const remaining = sum.balance(cash) catch |err| return .{ .price = sum, .reason = err };
            return .{ .price = sum, .remaining = remaining };
        }
        pub fn preview(self: *Self, revision: u64, layer: []const T, cash: u64, ctx: anytype, comptime price: anytype) Quote {
            if (self.cached) |cache| if (cache.revision == revision and cache.cash == cash) return cache.quote;
            const q = self.evaluate(layer, cash, ctx, price);
            self.cached = .{ .revision = revision, .cash = cash, .quote = q };
            return q;
        }
        /// Reject a changed price even when the new amount is affordable.
        /// No world state changes until all validation has succeeded.
        pub fn commit(self: *Self, layer: []T, cash: *u64, ctx: anytype, comptime price: anytype) !Price {
            const seen = self.cached orelse return error.PreviewRequired;
            self.cached = null;
            const q = self.evaluate(layer, cash.*, ctx, price);
            if (q.reason) |err| return err;
            if (seen.quote.reason != null or !std.meta.eql(q.price, seen.quote.price)) return error.QuoteChanged;
            try self.plan.apply(layer, .forward);
            cash.* = q.remaining.?;
            self.clear();
            return q.price;
        }
    };
}

test "retrace, stale preview, partial refund and failed commits are atomic" {
    const Rules = struct {
        fn price(unit: u64, index: usize, old: u8, new: u8) !Price {
            if (index == 2) return error.Protected;
            return .{ .cost = if (new > 0) unit else 0, .refund = if (old > 0) 4 else 0 };
        }
    };
    var p = Project(u8).init(t.allocator);
    defer p.deinit();
    var layer = [_]u8{ 1, 0, 0 };
    var cash: u64 = 7;
    try p.stage(&layer, 0, 0);
    try p.stage(&layer, 1, 1);
    try p.stage(&layer, 1, 2);
    try t.expectEqual(1, p.preview(1, &layer, cash, 10, Rules.price).remaining.?);
    try t.expectError(error.QuoteChanged, p.commit(&layer, &cash, 9, Rules.price));
    try p.stage(&layer, 2, 1);
    try t.expectEqual(2, p.preview(2, &layer, cash, 9, Rules.price).cell.?);
    try t.expectError(error.Protected, p.commit(&layer, &cash, 9, Rules.price));
    try t.expectEqual(7, cash);
    try t.expectEqual(1, layer[0]);
    try p.stage(&layer, 2, 0);
    try t.expect(p.preview(3, &layer, cash, 12, Rules.price).reason.? == error.InsufficientFunds);
    _ = p.preview(4, &layer, cash, 10, Rules.price);
    layer[1] = 3;
    try t.expectError(error.Conflict, p.commit(&layer, &cash, 10, Rules.price));
    layer[1] = 0;
    _ = p.preview(5, &layer, cash, 10, Rules.price);
    _ = try p.commit(&layer, &cash, 10, Rules.price);
    try t.expectEqual(1, cash);
    try t.expectEqualSlices(u8, &.{ 0, 2, 0 }, &layer);
    try t.expectError(error.PreviewRequired, p.commit(&layer, &cash, 10, Rules.price));
}
