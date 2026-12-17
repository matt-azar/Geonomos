//! Per-venue statistics. Supply net receipts and operating costs in the
//! same currency units as the application's ledger. No money moves here.
const std = @import("std");
pub const Period = struct {
    parties: u64 = 0,
    customers: u64 = 0,
    refused: u64 = 0,
    units: u64 = 0,
    revenue: u64 = 0,
    cost: u64 = 0,
    reviews: u64 = 0,
    stars: u64 = 0,
    peak_queue: u32 = 0,
    pub fn profit(self: Period) i128 {
        return @as(i128, self.revenue) - self.cost;
    }
    pub fn rating(self: Period) ?f64 {
        return if (self.reviews == 0) null else @as(f64, @floatFromInt(self.stars)) / @as(f64, @floatFromInt(self.reviews));
    }
    fn merge(self: Period, b: Period) !Period {
        var result = self;
        inline for (.{ "parties", "customers", "refused", "units", "revenue", "cost", "reviews", "stars" }) |field| {
            @field(result, field) = try std.math.add(u64, @field(self, field), @field(b, field));
        }
        result.peak_queue = @max(self.peak_queue, b.peak_queue);
        return result;
    }
    pub fn validate(self: Period) !void {
        if (self.parties > self.customers or (self.parties == 0 and (self.revenue != 0 or self.units != 0 or self.customers != 0)) or self.stars < self.reviews or self.stars > @as(u128, self.reviews) * 5) return error.InvalidReport;
    }
};

pub const Event = union(enum) {
    sale: struct { customers: u32, units: u32, amount: u64 },
    refused: u32,
    queue: u32,
    review: u8,
    cost: u64,
};
pub fn Venue(comptime keep: u16) type {
    if (keep == 0) @compileError("retain at least one period");
    return struct {
        const Self = @This();
        current: Period = .{},
        lifetime: Period = .{},
        closed: u64 = 0,
        history: [keep]Period = @splat(.{}),
        pub fn record(self: *Self, event: Event) !void {
            const delta: Period = switch (event) {
                .sale => |s| if (s.customers == 0) return error.EmptyParty else .{ .parties = 1, .customers = s.customers, .units = s.units, .revenue = s.amount },
                .refused => |q| .{ .refused = q },
                .queue => |q| .{ .peak_queue = q },
                .review => |stars| if (stars < 1 or stars > 5) return error.InvalidRating else .{ .reviews = 1, .stars = stars },
                .cost => |amount| .{ .cost = amount },
            };
            const total = try self.lifetime.merge(delta);
            self.current = try self.current.merge(delta);
            self.lifetime = total;
        }
        /// Period IDs are one based. A close happens even on an idle day.
        pub fn close(self: *Self) !u64 {
            if (self.closed == std.math.maxInt(u64)) return error.PeriodExhausted;
            self.history[self.closed % keep] = self.current;
            self.current = .{};
            self.closed += 1;
            return self.closed;
        }
        pub fn period(self: *const Self, id: u64) ?Period {
            if (id == 0 or id > self.closed or self.closed - id >= keep) return null;
            return self.history[(id - 1) % keep];
        }
        /// Compute a weighted rating by summing reviews before division.
        pub fn recent(self: *const Self, count: u16) !Period {
            if (count > keep or count > self.closed) return error.MissingHistory;
            var sum = Period{};
            for (0..count) |i| sum = try sum.merge(self.period(self.closed - i).?);
            return sum;
        }
        pub fn validate(self: *const Self) !void {
            try self.lifetime.validate();
            try self.current.validate();
            for (self.history, 0..) |p, i| {
                try p.validate();
                if (i >= self.closed and !std.meta.eql(p, Period{})) return error.InvalidReport;
            }
            const visible = try self.current.merge(try self.recent(@intCast(@min(keep, self.closed))));
            if (self.closed <= keep and !std.meta.eql(visible, self.lifetime)) return error.InvalidReport;
            inline for (@typeInfo(Period).@"struct".field_names) |field| {
                if (@field(visible, field) > @field(self.lifetime, field)) return error.InvalidReport;
            }
        }
    };
}
test "groups, weighted reviews, closing and expiry" {
    const t = std.testing;
    var v = Venue(2){};
    try v.record(.{ .sale = .{ .customers = 2, .units = 5, .amount = 35 } });
    try v.record(.{ .cost = 15 });
    try v.record(.{ .review = 2 });
    _ = try v.close();
    try v.record(.{ .review = 5 });
    try v.record(.{ .review = 5 });
    try v.record(.{ .queue = 7 });
    try v.record(.{ .queue = 1 });
    _ = try v.close();
    const r = try v.recent(2);
    try t.expectEqual(4, r.rating().?);
    try t.expectEqual(20, r.profit());
    try t.expectEqual(7, r.peak_queue);
    try v.validate();
    _ = try v.close();
    try t.expect(v.period(1) == null);
    try t.expectEqual(2, v.lifetime.customers);
    try t.expectError(error.InvalidRating, v.record(.{ .review = 0 }));
    try t.expectError(error.Overflow, v.record(.{ .cost = std.math.maxInt(u64) }));
    try t.expectEqual(0, v.current.cost);
    v.lifetime.reviews = 0;
    try t.expectError(error.InvalidReport, v.validate());
}
