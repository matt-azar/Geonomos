# Timed services and group queues

A group of three rents two pairs of skates at a staffed rink. All three take space inside, while only the first and third members receive equipment. The cashier collects 12 once, on admission. A save halfway through the rental keeps the selected members and their receipt.

```zig
const std = @import("std");
const geo = @import("geonomos");
const service = geo.service;
const Ledger = geo.finance.Ledger(enum { rentals }, .{ .rentals = .revenue }, 7);

test "charge at admission and finish on the due tick" {
    var book = try Ledger.init(.{});
    var rink = try service.Queue(8).init(6);
    var exits: [8]service.Record = undefined;
    var wallet = service.Wallet{ .customer = 32, .cash = 50 };
    const ticket = try rink.join(wallet.customer, 3, 10);

    try std.testing.expectEqual(0, (try rink.advance(1, &exits)).len);
    const request = rink.ready().?;
    try std.testing.expectEqual(ticket, request.ticket);
    try rink.admit(ticket, .{ .ticks = 20, .served = 0b101 }, 12, &wallet, &book, .rentals);
    try std.testing.expectEqual(38, wallet.cash);
    try std.testing.expectEqual(12, book.balance.cash);
    try std.testing.expectEqual(3, rink.load().occupied);

    try std.testing.expectEqual(0, (try rink.advance(11, &exits)).len);
    try std.testing.expectEqual(10, rink.progress(ticket).?.remaining);
    const done = try rink.advance(21, &exits);
    try std.testing.expectEqual(1, done.len);
    try std.testing.expectEqual(0b101, done[0].session.?.served);
    try std.testing.expectEqual(0, (try rink.advance(21, &exits)).len);
}
```

## Run one queue per provider

`Queue(8)` stores up to eight groups across both phases. `init(6)` allows six people in service at once. Each group has a stable customer ID and 1–64 members. Keep member indices stable through the visit. Queue tickets are unique within that provider. Rejoining issues a new ticket.

1. **Advance the queue.** Call `advance(tick, output)` once per simulation tick. It emits due records ordered by deadline or completion tick, then customer ID. A null `session` means patience ran out. A non-null session means the service finished. Apply its effects only to the bits in `served`. Repeating a tick yields no additional exits. A short output slice returns `BufferTooSmall` without advancing or consuming anything.
2. **Handle the front group.** `ready()` returns at most one candidate per tick. The earliest arrival has priority, with lower customer ID breaking ties. The whole group must fit. A smaller party behind it cannot pass. A group whose patience runs out on this tick leaves before it can pay. Seats freed this tick and positions vacated by cancellation or timeout become available on the next tick.
3. **Admit or decline.** Pass the game's price for the selected members to `admit` with their shared wallet and a [finance ledger](finance.md) revenue or other receipt account. A rejected payment leaves the wallet, ledger and queue unchanged. Use `admitFree` to start an unpaid service. Omit `served` to include everyone. Use `cancel(ticket)` for a refusal or detour. Only waiting tickets can be cancelled.
4. **Join new arrivals.** `join(customer, size, patience)` uses the queue's current tick. Waiting expires exactly at `joined + patience`. A new group can first enter on the next tick. Deliberately skipping ticks drains overdue work but also skips intermediate admission opportunities.

Use `load()` for waiting and occupied people and the number of groups in service. `peak_waiting` counts people. `lookup(ticket)` returns the live request and optional session. `progress(ticket)` reports elapsed and remaining ticks in the current phase. Either returns null after exit.

## Save without charging twice

Consume the output before reusing its buffer. Apply completion effects in the same simulation step, before the next checkpoint. Save the queue, wallets, ledger and game-owned member data together. Each successful admission records the service interval and member mask. Paid sessions include the amount and balances before and after the debit. The game can close the facility to new arrivals while existing services run to completion.

After decoding, call `queue.validate()` and `book.validate()`. The queue checks ordering, occupancy, IDs, times, selected members and receipt arithmetic. The game must also verify customer references, membership, the queue tick and payment records against its own state. Resume existing sessions by advancing the queue. Repeating admission while a session is active returns `InService`.

The queue uses fixed storage for small providers and scans its slots during a tick. Restore validation checks pairs of live records for duplicate identities and queue order. Each provider owns its queue. Global limits across providers remain the game's responsibility.
