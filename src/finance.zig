//! Single-currency cash accounting. The game supplies its own accounts,
//! prices, credit policy and closing schedule. All amounts use integer
//! minor units. The ledger has fixed storage and takes no allocator.
const std = @import("std");

/// Revenue and expenses affect operating profit. The other four classes
/// affect cash only, with borrowing and repayment also changing debt.
pub const Class = enum {
    revenue,
    expense,
    other_in,
    other_out,
    borrowing,
    repayment,
};

pub const Report = struct {
    income: i64 = 0,
    expenses: i64 = 0,
    profit: i64 = 0,
    cash_flow: i64 = 0,
    net_borrowing: i64 = 0,
};

pub const Balance = struct { cash: i64, debt: u64 = 0 };

/// Round up once on the whole balance. 100 basis points is one percent.
/// The caller decides when to post the result and to which account.
pub fn charge(amount: u64, basis_points: u32) !u64 {
    const product = @as(u128, amount) * basis_points;
    return std.math.cast(u64, (product + 9999) / 10000) orelse error.Overflow;
}

/// Map every account in an exhaustive enum to one class. A period is any
/// game-defined interval. The ledger retains `capacity` completed periods
/// plus the current period and lifetime totals.
pub fn Ledger(
    comptime Account: type,
    comptime chart: std.enums.EnumFieldStruct(Account, Class, null),
    comptime capacity: usize,
) type {
    const info = @typeInfo(Account).@"enum";
    if (info.mode == .nonexhaustive or info.field_names.len == 0)
        @compileError("finance requires a nonempty, exhaustive account enum");
    if (capacity == 0) @compileError("reserve at least one statement");
    const Index = std.enums.EnumIndexer(Account);
    const classes = blk: {
        var result: [Index.count]Class = undefined;
        for (std.enums.values(Account)) |key| {
            result[Index.indexOf(key)] = @field(chart, @tagName(key));
        }
        break :blk result;
    };
    return struct {
        const Self = @This();
        /// Bound every possible sum of valid account values to signed i64.
        pub const max_per_account = std.math.maxInt(i64) / Index.count;

        pub const Options = struct {
            opening_cash: i64 = 0,
            first_period: u64 = 1,
            credit_limit: u64 = 0,
            account_limit: u64 = max_per_account,
        };

        pub const Line = struct {
            account: Account,
            amount: u64,
            /// Compulsory charges may leave cash negative. Debt is still
            /// subject to the credit limit and repayments require cash.
            allow_overdraft: bool = false,
        };

        pub const Totals = struct {
            amounts: [Index.count]u64 = @splat(0),

            pub fn get(self: *const Totals, account: Account) u64 {
                return self.amounts[Index.indexOf(account)];
            }

            pub fn report(self: *const Totals) Report {
                var r = Report{};
                for (self.amounts, classes) |n, class| {
                    const v: i64 = @intCast(n);
                    switch (class) {
                        .revenue => r.income += v,
                        .expense => r.expenses += v,
                        .borrowing => r.net_borrowing += v,
                        .repayment => r.net_borrowing -= v,
                        .other_in => r.cash_flow += v,
                        .other_out => r.cash_flow -= v,
                    }
                }
                r.profit = r.income - r.expenses;
                r.cash_flow += r.profit + r.net_borrowing;
                return r;
            }

            /// Only combine disjoint parts of a checked lifetime book.
            fn add(self: *Totals, other: *const Totals) void {
                for (&self.amounts, other.amounts) |*sum, n| sum.* += n;
            }

            fn include(self: *Totals, other: *const Totals, limit: u64) !void {
                for (&self.amounts, other.amounts) |*sum, n| {
                    if (n > limit - sum.*) return error.AccountLimit;
                    sum.* += n;
                }
            }
        };

        pub const Statement = struct {
            period: u64,
            balance: Balance,
            totals: Totals,
        };

        options: Options,
        balance: Balance,
        period: u64,
        current: Totals = .{},
        lifetime: Totals = .{},
        // Preserve the sum of expired rows to reconcile the entire book
        // even after wrapping. Statement lookup stays constant time.
        archived: Totals = .{},
        rows: [capacity]?Statement = @splat(null),

        pub fn init(options: Options) !Self {
            if (options.account_limit > max_per_account) return error.AccountLimit;
            return .{
                .options = options,
                .period = options.first_period,
                .balance = .{ .cash = options.opening_cash },
            };
        }

        fn project(self: *const Self, b: *Balance, line: Line, pending: u64) !void {
            const i = Index.indexOf(line.account);
            const class = classes[i];
            const n = line.amount;
            const room = self.options.account_limit - self.lifetime.amounts[i];
            if (n > room - pending) return error.AccountLimit;
            if (class == .borrowing) {
                if (n == 0 or n > self.options.credit_limit - b.debt) return error.CreditLimit;
                b.debt += n;
            } else if (class == .repayment) {
                if (n == 0 or n > b.debt) return error.InvalidRepayment;
                b.debt -= n;
            }
            const amount: i64 = @intCast(n);
            switch (class) {
                .revenue, .other_in, .borrowing => b.cash = try std.math.add(i64, b.cash, amount),
                .expense, .other_out, .repayment => {
                    if (n != 0 and b.cash < amount and (class == .repayment or !line.allow_overdraft))
                        return error.InsufficientFunds;
                    b.cash = try std.math.sub(i64, b.cash, amount);
                },
            }
        }

        /// Simulate a command without reserving funds. Lines execute in
        /// order, so a loan can fund a later purchase in the same batch.
        pub fn preview(self: *const Self, lines: []const Line) !Balance {
            var b = self.balance;
            // Most visitor purchases touch only one account. Avoid
            // clearing a full table of duplicate-line checks for each.
            if (lines.len == 1) {
                try self.project(&b, lines[0], 0);
                return b;
            }
            var pending = Totals{};
            for (lines) |line| {
                const subtotal = &pending.amounts[Index.indexOf(line.account)];
                try self.project(&b, line, subtotal.*);
                subtotal.* += line.amount;
            }
            return b;
        }

        /// Accept every posting together or leave the book unchanged.
        pub fn post(self: *Self, lines: []const Line) !void {
            self.balance = try self.preview(lines);
            for (lines) |line| {
                const i = Index.indexOf(line.account);
                self.current.amounts[i] += line.amount;
                self.lifetime.amounts[i] += line.amount;
            }
        }

        /// Apply the closing charges and advance one period atomically.
        pub fn close(self: *Self, lines: []const Line) !Statement {
            const next = try std.math.add(u64, self.period, 1);
            try self.post(lines);
            const result = Statement{ .period = self.period, .balance = self.balance, .totals = self.current };
            const slot = &self.rows[self.index(self.period)];
            if (slot.*) |*expired| self.archived.add(&expired.totals);
            slot.* = result;
            self.period = next;
            self.current = .{};
            return result;
        }

        fn index(self: *const Self, period: u64) usize {
            return @intCast((period - self.options.first_period) % capacity);
        }

        pub fn historyLen(self: *const Self) usize {
            return @intCast(@min(self.period - self.options.first_period, capacity));
        }

        /// Borrow a closed period until the ring slot is reused.
        pub fn statement(self: *const Self, period: u64) ?*const Statement {
            if (period >= self.period or period < self.period - self.historyLen()) return null;
            return &self.rows[self.index(period)].?;
        }

        /// Sum the last count completed periods, excluding the open one.
        pub fn recent(self: *const Self, count: usize) !Totals {
            if (count > self.historyLen()) return error.HistoryUnavailable;
            var result = Totals{};
            for (0..count) |i| result.add(&self.statement(self.period - 1 - i).?.totals);
            return result;
        }

        fn reconcile(self: *const Self, sum: *const Totals) !Balance {
            const r = sum.report();
            if (r.net_borrowing < 0 or r.net_borrowing > self.options.credit_limit) return error.UnbalancedLedger;
            return .{
                .cash = try std.math.add(i64, self.options.opening_cash, r.cash_flow),
                .debt = @intCast(r.net_borrowing),
            };
        }

        /// After decoding, check every retained statement against the
        /// aggregate of expired periods and all preceding retained rows.
        /// Also verify the current balance and each lifetime account.
        pub fn validate(self: *const Self) !void {
            if (self.options.account_limit > max_per_account) return error.AccountLimit;
            // Opening debt is always zero. With no credit, even a fully
            // repaid loan is impossible. Check gross activity as well as
            // the net principal reconstructed below.
            if (self.options.credit_limit == 0) {
                for (self.lifetime.amounts, classes) |amount, class| {
                    if (amount != 0 and (class == .borrowing or class == .repayment))
                        return error.UnbalancedLedger;
                }
            }
            if (self.period < self.options.first_period) return error.InvalidHistory;
            const len = self.historyLen();
            if (self.period - self.options.first_period <= capacity and
                !std.meta.eql(self.archived, Totals{})) return error.InvalidHistory;
            for (self.rows[len..]) |row| if (row != null) return error.InvalidHistory;
            var sum = Totals{};
            const limit = self.options.account_limit;
            try sum.include(&self.archived, limit);
            _ = try self.reconcile(&sum);
            for (0..len) |i| {
                const period = self.period - len + i;
                const row = &(self.rows[self.index(period)] orelse return error.InvalidHistory);
                if (row.period != period) return error.InvalidHistory;
                try sum.include(&row.totals, limit);
                if (!std.meta.eql(row.balance, try self.reconcile(&sum))) return error.UnbalancedLedger;
            }
            try sum.include(&self.current, limit);
            if (!std.meta.eql(self.lifetime, sum) or !std.meta.eql(self.balance, try self.reconcile(&sum)))
                return error.UnbalancedLedger;
        }
    };
}

const t = std.testing;
const Shop = Ledger(enum(u8) { orders = 21, materials = 7, scrap = 4, lathe = 12, draw = 14, repay = 2, fees = 1 }, .{
    .orders = .revenue,
    .materials = .expense,
    .scrap = .other_in,
    .lathe = .other_out,
    .draw = .borrowing,
    .repay = .repayment,
    .fees = .other_out,
}, 3);

test "a financed purchase affects cash, operating profit and principal independently" {
    var ledger = try Shop.init(.{ .opening_cash = 30, .credit_limit = 120 });
    const lines = [_]Shop.Line{
        .{ .account = .draw, .amount = 120 },
        .{ .account = .lathe, .amount = 145 },
        .{ .account = .orders, .amount = 70 },
        .{ .account = .materials, .amount = 40 },
        .{ .account = .repay, .amount = 15 },
        .{ .account = .scrap, .amount = 4 },
    };
    const expected = Balance{ .cash = 24, .debt = 105 };
    const initial = ledger;
    try t.expectEqual(expected, try ledger.preview(&lines));
    try t.expectEqualDeep(initial, ledger);
    try ledger.post(&lines);
    try t.expectEqual(expected, ledger.balance);
    try t.expectEqual(145, ledger.current.get(.lathe));
    try t.expectEqual(15, ledger.current.get(.repay));
    try t.expectEqual(2, try charge(ledger.balance.debt, 100));
    const row = try ledger.close(&.{.{ .account = .fees, .amount = try charge(ledger.balance.debt, 100) }});
    try t.expectEqual(Balance{ .cash = 22, .debt = 105 }, row.balance);
    try t.expectEqual(Report{ .income = 70, .expenses = 40, .profit = 30, .cash_flow = -8, .net_borrowing = 105 }, row.totals.report());
    try t.expectEqual(0, ledger.current.report().cash_flow);
    try t.expectEqual(-8, ledger.lifetime.report().cash_flow);
    try ledger.validate();
}

test "failed postings and period close are atomic, including duplicate lines" {
    var ledger = try Shop.init(.{ .opening_cash = 10, .account_limit = 25, .credit_limit = 8 });
    try ledger.post(&.{.{ .account = .draw, .amount = 7 }});
    const before = ledger;
    try t.expectError(error.CreditLimit, ledger.post(&.{.{ .account = .draw, .amount = 2 }}));
    try t.expectError(error.CreditLimit, ledger.post(&.{.{ .account = .draw, .amount = 0 }}));
    try t.expectError(error.InvalidRepayment, ledger.post(&.{.{ .account = .repay, .amount = 8 }}));
    try t.expectError(error.InvalidRepayment, ledger.post(&.{.{ .account = .repay, .amount = 0 }}));
    try t.expectError(error.InsufficientFunds, ledger.post(&.{
        .{ .account = .materials, .amount = 18 },
        .{ .account = .orders, .amount = 10 },
    }));
    try t.expectError(error.AccountLimit, ledger.close(&.{
        .{ .account = .orders, .amount = 24 },
        .{ .account = .orders, .amount = 2 },
    }));
    try t.expectEqualDeep(before, ledger);

    _ = try ledger.close(&.{.{ .account = .materials, .amount = 25, .allow_overdraft = true }});
    try t.expectEqual(-8, ledger.balance.cash);
    try ledger.post(&.{.{ .account = .lathe, .amount = 0 }});
    try t.expectError(error.InsufficientFunds, ledger.post(&.{.{ .account = .repay, .amount = 1, .allow_overdraft = true }}));
    try t.expectError(error.AccountLimit, ledger.post(&.{.{ .account = .materials, .amount = 1 }}));
    try ledger.validate();
}

test "history rollover reconciles each account and detects corrupted statements" {
    var ledger = try Shop.init(.{ .first_period = 92, .credit_limit = 300 });
    try ledger.post(&.{.{ .account = .draw, .amount = 50 }});
    for (0..10) |i| {
        _ = try ledger.close(&.{
            .{ .account = .orders, .amount = 1 + i },
            .{ .account = .repay, .amount = 5 },
        });
        try ledger.validate();
    }
    try t.expectEqual(3, ledger.historyLen());
    try t.expectEqual(102, ledger.period);
    try t.expectEqual(0, ledger.balance.debt);
    try t.expectEqual(55, ledger.balance.cash);
    try t.expect(ledger.statement(98) == null);
    try t.expect(ledger.statement(102) == null);
    try t.expectEqual(8, ledger.statement(99).?.totals.get(.orders));
    try ledger.post(&.{.{ .account = .orders, .amount = 1000 }});
    try t.expectEqual(27, (try ledger.recent(3)).report().profit);
    try t.expectEqual(19, (try ledger.recent(2)).report().profit);
    try t.expectEqual(0, (try ledger.recent(0)).report().profit);
    try t.expectError(error.HistoryUnavailable, ledger.recent(4));
    try ledger.validate();

    var bad = ledger;
    bad.rows[1] = null;
    try t.expectError(error.InvalidHistory, bad.validate());
    bad = ledger;
    bad.rows[2].?.period += 1;
    try t.expectError(error.InvalidHistory, bad.validate());
    bad = ledger;
    bad.archived.amounts[0] = std.math.maxInt(u64);
    try t.expectError(error.AccountLimit, bad.validate());
    bad = ledger;
    bad.rows[1].?.balance.debt += 1;
    try t.expectError(error.UnbalancedLedger, bad.validate());
    bad = ledger;
    bad.rows[0].?.balance.cash -= 1;
    try t.expectError(error.UnbalancedLedger, bad.validate());
    bad = ledger;
    bad.lifetime.amounts[0] += 1;
    try t.expectError(error.UnbalancedLedger, bad.validate());
}

test "limits reject invalid rates, account bounds, overflowing balances and period wrap" {
    const max = std.math.maxInt(u64);
    try t.expectEqual(max, try charge(max, 10000));
    try t.expectEqual(0, try charge(max, 0));
    try t.expectEqual(1, try charge(1, 1));
    try t.expectError(error.Overflow, charge(max, 10001));
    try t.expectError(error.AccountLimit, Shop.init(.{ .account_limit = Shop.max_per_account + 1 }));
    var ledger = try Shop.init(.{ .opening_cash = std.math.maxInt(i64), .first_period = max });
    const before = ledger;
    try t.expectError(error.Overflow, ledger.close(&.{.{ .account = .materials, .amount = 1 }}));
    try t.expectError(error.Overflow, ledger.post(&.{.{ .account = .orders, .amount = 1 }}));
    try t.expectEqualDeep(before, ledger);
    ledger = try Shop.init(.{ .opening_cash = std.math.minInt(i64) });
    try t.expectError(error.Overflow, ledger.post(&.{.{ .account = .materials, .amount = 1, .allow_overdraft = true }}));
    try ledger.validate();
}

test "a saved book resumes mid-period with identical closing statements" {
    const snapshot = @import("snapshot.zig");
    const schema = snapshot.Schema{ .name = "SHOP".*, .version = 1 };
    var ledger = try Shop.init(.{ .opening_cash = 200 });
    _ = try ledger.close(&.{.{ .account = .lathe, .amount = 80 }});
    try ledger.post(&.{.{ .account = .orders, .amount = 10 }});
    var writer = try snapshot.Encoder.init(t.allocator, schema, 1024);
    defer writer.deinit();
    try writer.write(ledger);
    const bytes = try writer.finish();
    defer t.allocator.free(bytes);
    var reader = try snapshot.Decoder.init(bytes, schema, 1024);
    var loaded = try reader.read(Shop);
    try reader.finish();
    try loaded.validate();
    const bill = [_]Shop.Line{.{ .account = .materials, .amount = 15 }};
    try t.expectEqualDeep(try ledger.close(&bill), try loaded.close(&bill));
    try t.expectEqualDeep(ledger, loaded);
}

test "a single retained period can start at zero and roll after a full-sized posting" {
    const Single = Ledger(enum { sales }, .{ .sales = .revenue }, 1);
    var ledger = try Single.init(.{ .first_period = 0 });
    try t.expect(ledger.statement(0) == null);
    _ = try ledger.close(&.{.{ .account = .sales, .amount = Single.max_per_account }});
    try t.expectEqual(std.math.maxInt(i64), ledger.statement(0).?.balance.cash);
    try ledger.validate();
    _ = try ledger.close(&.{});
    try t.expect(ledger.statement(0) == null);
    try t.expectEqual(0, ledger.statement(1).?.totals.report().profit);
    try t.expectError(error.AccountLimit, ledger.post(&.{.{ .account = .sales, .amount = 1 }}));
    try ledger.validate();
}

test "a decoded ledger rejects impossible opening, history and lifetime data" {
    var ledger = try Shop.init(.{ .first_period = 5, .credit_limit = 200 });
    _ = try ledger.close(&.{.{ .account = .draw, .amount = 190 }});
    var bad = ledger;
    bad.options.credit_limit = 189;
    try t.expectError(error.UnbalancedLedger, bad.validate());
    bad = ledger;
    bad.period = 4;
    try t.expectError(error.InvalidHistory, bad.validate());
    bad = ledger;
    bad.archived = ledger.lifetime;
    try t.expectError(error.InvalidHistory, bad.validate());
    bad = ledger;
    bad.rows[2] = ledger.rows[0];
    try t.expectError(error.InvalidHistory, bad.validate());
    bad = ledger;
    bad.current.amounts[0] = std.math.maxInt(u64);
    try t.expectError(error.AccountLimit, bad.validate());
    bad = ledger;
    bad.balance.debt -= 1;
    try t.expectError(error.UnbalancedLedger, bad.validate());
}

test "offsetting loans and repayments require credit even after the rows expire" {
    var ledger = try Shop.init(.{ .credit_limit = 1 });
    const cycle = [_]Shop.Line{
        .{ .account = .draw, .amount = 1 },
        .{ .account = .repay, .amount = 1 },
    };
    try ledger.post(&cycle);
    try t.expectEqual(Balance{ .cash = 0 }, ledger.balance);
    try ledger.validate();
    var bad = ledger;
    bad.options.credit_limit = 0;
    try t.expectError(error.UnbalancedLedger, bad.validate());

    // Credit limits apply to outstanding debt, not total loan volume.
    _ = try ledger.close(&cycle);
    for (0..3) |_| _ = try ledger.close(&.{});
    try t.expectEqual(2, ledger.archived.get(.draw));
    try ledger.validate();
    bad = ledger;
    bad.options.credit_limit = 0;
    try t.expectError(error.UnbalancedLedger, bad.validate());
}
