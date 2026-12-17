# Cash, profit and borrowing

Can a workshop make an operating profit while losing cash? A workshop starts with 30, takes out a loan of 120 and buys a lathe for 145. Orders bring in 70 and materials cost 40. The owner sells scrap for 4, repays 15 and pays 2 in interest.

| End of period | Amount | Calculation |
| --- | ---: | --- |
| Operating profit | 30 | 70 − 40 |
| Net borrowing | 105 | 120 − 15 |
| Cash flow | −8 | 30 + 105 + 4 − 145 − 2 |
| Closing cash | 22 | 30 − 8 |

Use `geo.finance.Ledger` to track these figures from one set of postings. The game names each account, assigns its class and chooses the length of the history. Use one integer unit consistently, such as cents.

```zig
const std = @import("std");
const geo = @import("geonomos");

const Account = enum { orders, materials, scrap, lathe, draw, repay, fees };
const Shop = geo.finance.Ledger(Account, .{
    .orders = .revenue,
    .materials = .expense,
    .scrap = .other_in,
    .lathe = .other_out,
    .draw = .borrowing,
    .repay = .repayment,
    .fees = .other_out,
}, 12);

test "finance the lathe and close the first period" {
    var book = try Shop.init(.{ .opening_cash = 30, .credit_limit = 120 });
    const purchase = [_]Shop.Line{
        .{ .account = .draw, .amount = 120 },
        .{ .account = .lathe, .amount = 145 },
    };
    const quote = try book.preview(&purchase);
    try std.testing.expectEqual(5, quote.cash);
    try book.post(&purchase);
    try book.post(&.{
        .{ .account = .orders, .amount = 70 },
        .{ .account = .materials, .amount = 40 },
        .{ .account = .repay, .amount = 15 },
        .{ .account = .scrap, .amount = 4 },
    });
    const fee = try geo.finance.charge(book.balance.debt, 100);
    const row = try book.close(&.{.{ .account = .fees, .amount = fee, .allow_overdraft = true }});
    const report = row.totals.report();
    try std.testing.expectEqual(30, report.profit);
    try std.testing.expectEqual(-8, report.cash_flow);
    try std.testing.expectEqual(105, row.balance.debt);
    try std.testing.expectEqual(22, row.balance.cash);
}
```

## Post a transaction

- Each `Line` has an unsigned amount. Its class determines the sign. `revenue` and `expense` affect operating profit. `other_in` and `other_out` cover other receipts and payments. `borrowing` and `repayment` move cash and debt together.
- `preview(lines)` returns the projected balance. It leaves funds available to other commands. `post(lines)` checks every line again in order and commits the entire batch atomically. A failed purchase leaves the loan undrawn.
- Debt starts at zero. Set `credit_limit` to allow borrowing. Borrowing and repayment amounts must be positive. A repayment requires sufficient cash and cannot exceed outstanding debt.
- Compulsory expenses and other payments can opt into `allow_overdraft`. Free actions still work when cash is negative. Use `charge(amount, basis_points)` for a percentage rounded up to one whole unit. The game decides the rate, the schedule and the account.
- The maximum lifetime total per account is `Shop.max_per_account`. Use `account_limit` for a lower ceiling. This keeps every report within signed 64-bit range. A change that would overflow the actual cash balance also fails.

## Close a period and resume

`close(lines)` posts any final bills, records the closing balance and totals, then starts the next period. Pass `&.{}` for an empty close. On failure the entire period remains open and unchanged. The first period defaults to 1. The game decides whether a period means a day, a week or a month.

Use `book.current`, `book.lifetime` or `try book.recent(n)` to obtain totals for the open period, the full run or the last `n` completed periods. Each offers `get(account)` and `report()`. The ring retains `book.historyLen()` statements. `book.statement(period)` returns a borrowed row or null for the current period, future periods and expired history. Copy a row before its slot is reused.

The ledger owns no pointers. Include it in [world snapshots](simulation.md) and run `book.validate()` before using decoded state. Validation checks the history order, closing balances, credit and account limits, lifetime totals and current balance. Expired periods contribute a single aggregate. Their individual transactions cannot be recovered. Verify the opening settings and period against your game's configuration and clock. Version the save schema when changing the account numbers, classes or history capacity.

## Reference comparison

[The isolated comparison](../tools/compare-finance.zig) adapts the standalone game's account enum to the ledger. It compares each account, operating result, net cash flow, net borrowing and every retained statement over four full history windows. Only the optional comparison needs the standalone game's `engine/finance.zig`. The game keeps its own pricing rules, event log and save format.

```sh
zig test --dep geonomos --dep reference -Mroot=tools/compare-finance.zig \
  -Mgeonomos=src/root.zig -Mreference=/path/to/engine/finance.zig
```
