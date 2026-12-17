//! Compare account classification, balances and history against a trusted
//! standalone finance module. See docs/finance.md for the scope.
const std = @import("std");
const finance = @import("geonomos").finance;
const source = @import("reference");
const t = std.testing;

// The mapping lives in this optional adapter. The library has no built-in
// category names, bank rules or assumptions about the length of a period.
const Ledger = finance.Ledger(source.Category, .{
    .staff_rent = .revenue,
    .food = .revenue,
    .tickets = .revenue,
    .museum = .revenue,
    .tours = .revenue,
    .resort = .revenue,
    .souvenirs = .revenue,
    .marketing = .expense,
    .upkeep = .expense,
    .staff_transport = .expense,
    .staff_work = .expense,
    .salaries = .expense,
    .compensation = .expense,
    .rewards = .other_in,
    .grants = .other_in,
    .sales = .other_in,
    .fossil_sales = .other_in,
    .refunds = .other_in,
    .theft = .other_out,
    .construction = .other_out,
    .research = .other_out,
    .incubation = .other_out,
    .interest = .other_out,
    .borrowed = .borrowing,
    .repaid = .repayment,
}, source.history_days);
const categories = std.enums.values(source.Category);

fn match(a: *const source.Totals, b: *const Ledger.Totals) !void {
    for (categories) |key| try t.expectEqual(a.get(key), b.get(key));
    const report = b.report();
    try t.expectEqual(a.income(), report.income);
    try t.expectEqual(a.expenses(), report.expenses);
    try t.expectEqual(a.profit(), report.profit);
    try t.expectEqual(a.net(), report.cash_flow);
    try t.expectEqual(a.principal(), report.net_borrowing);
}

fn add(all: *source.Totals, current: *source.Totals, account: source.Category, amount: u64) !void {
    const line = source.Line{ .category = account, .amount = amount };
    try all.check(line);
    all.record(line);
    current.record(line);
}

test "standalone finance accounts, cash, borrowing and four history windows" {
    const start = 1_000_000;
    const first = 17;
    var all = source.Totals{};
    var history = source.History{};
    var ledger = try Ledger.init(.{
        .opening_cash = start,
        .first_period = first,
        .account_limit = source.max_amount,
        .credit_limit = source.credit_limit,
    });
    for (first..first + source.history_days * 4) |period| {
        var current = source.Totals{};
        for (categories, 0..) |account, i| {
            const amount: u64 = switch (account) {
                .interest => continue,
                .borrowed => 160 + period % 27,
                .repaid => 75 + period % 54,
                else => (period * (i + 19) + i * i) % 431,
            };
            try add(&all, &current, account, amount);
            const line = [_]Ledger.Line{.{ .account = account, .amount = amount }};
            try ledger.post(&line);
            try match(&current, &ledger.current);
            try match(&all, &ledger.lifetime);
            try t.expectEqual(start + all.net(), ledger.balance.cash);
            try t.expectEqual(@as(u64, @intCast(all.principal())), ledger.balance.debt);
        }
        try history.validate(start, first, period, &current, &all);
        try ledger.validate();

        const debt: u32 = @intCast(all.principal());
        const fee = source.interest(debt);
        try add(&all, &current, .interest, fee);
        history.append(.{ .day = period, .cash = start + all.net(), .debt = debt, .fee = 0, .peak = 0, .totals = current });
        _ = try ledger.close(&.{.{ .account = .interest, .amount = try finance.charge(ledger.balance.debt, 100) }});
        try ledger.validate();
        try history.validate(start, first, period + 1, &.{}, &all);
        try t.expectEqual(history.rows().len, ledger.historyLen());
        var trailing = source.Totals{};
        for (history.rows()) |*row| {
            const actual = ledger.statement(row.day) orelse return error.MissingStatement;
            try match(&row.totals, &actual.totals);
            try t.expectEqual(row.cash, actual.balance.cash);
            try t.expectEqual(row.debt, actual.balance.debt);
            for (categories) |key| trailing.record(.{ .category = key, .amount = row.totals.get(key) });
        }
        try match(&trailing, &try ledger.recent(history.rows().len));
        try match(&all, &ledger.lifetime);
    }
    const rest = source.max_amount - all.get(.food);
    try t.expectError(error.AccountLimit, all.check(.{ .category = .food, .amount = rest + 1 }));
    try t.expectError(error.AccountLimit, ledger.post(&.{.{ .account = .food, .amount = rest + 1 }}));
}
