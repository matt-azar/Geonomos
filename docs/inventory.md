# Inventory and work in progress

Should a sawmill hire a second worker for $85? Run `zig build mill`. Both trials use the same starting materials, one wagon, the same customers and the same storage limits.

| Tick | Workers | Planks sold | Unfilled requests | Cash |
| ---: | ---: | ---: | ---: | ---: |
| 60 | 1 | 15 | 20 | $278 |
| 60 | 2 | 19 | 16 | $211 |
| 240 | 1 | 76 | 67 | $599 |
| 240 | 2 | 100 | 43 | $637 |

At tick 60 the new worker has earned back only part of the cost. At tick 240 the owner is $38 ahead. With two workers the shop still misses 43 sales. The wagon carries one four-plank load every six ticks, and both sites have room for eight planks. Change the freight delay in [the example](../examples/mill.zig) to test a faster wagon.

## Reserve materials and space together

Define the stock types, number of sites and maximum simultaneous reservations at compile time. Sites are numbered from zero. Each item has its own capacity at each site. Omitted quantities start at zero. An omitted capacity allows up to the maximum `u64` quantity. Use integers for countable goods and minor currency units for prices.

```zig
const geo = @import("geonomos");
const Book = geo.inventory.Book(enum { logs, planks, workers }, 2, 3);

var book = try Book.init(.{
    .{ .stock = .{ .logs = 2, .workers = 1 }, .capacity = .{ .planks = 8, .workers = 1 } },
    .{ .capacity = .{ .planks = 8 } },
});

const cut = Book.Order{
    .site = 0,
    .take = .{ .logs = 2, .workers = 1 },
    .give = .{ .planks = 4, .workers = 1 },
};
const saw = try book.reserve(cut);
// Stock still includes the logs and worker. None are available for another job.
_ = try book.complete(saw);
const haul = try book.reserve(Book.Order.transfer(0, 1, .{ .planks = 4 }));
// The shop now has space for at most four additional planks.
_ = try book.cancel(haul);
```

- `balance(site)` returns the physical `stock`, the unclaimed `available` portion and the remaining `room` after all promised deliveries.
- `shortfall(order)` reports the first missing input or storage shortage, in item declaration order. It only checks goods and space. A subsequent `reserve` can still fail with `QueueFull`.
- `execute(order)` applies an immediate change. `reserve(order)` issues a ticket and holds quantities until `complete` moves the stock or `cancel` frees the claims. A failed operation leaves the book unchanged.
- An order can both take and return a worker or tool. At a single site the order can reuse the space released by its **own** inputs of the same kind. Other orders must stand on their own, so they can finish in any order.
- `setCapacity(site, capacity)` replaces the entire capacity for one site. Reductions must accommodate current stock and all outstanding deliveries.

A ticket belongs to one book. Late or repeated completions are rejected even after the slot is reused. Slot generations retire at wraparound. Use a single writer to settle competing requests in a stable order.

## Schedule jobs and save progress

The [sawmill](../examples/mill.zig) uses a `geo.World` with a book in its state and tickets as event values. Each step finishes due work first, processes sales, dispatches an available wagon, then starts new batches. Change this order deliberately since it controls who can use the available stock.

The example copies the small book, reserves against the copy, schedules a completion, then commits the book. Even an allocation failure in the event queue leaves the original ticket sequence intact. To cancel a job, release its reservation and cancel its scheduled event or handle the resulting `StaleTicket` at delivery.

A book has no allocator or pointers. Its size grows with item count, site count and job slots. It works best for a bounded set of stores. Large games can split stores into independent books but each transaction is atomic only within one book. Treat its internal arrays as read-only.

After [loading a world](simulation.md#saves), call `book.validate()` before reading balances or accepting work. It recomputes the claims from pending orders. The host must still validate its recipes, funds, staffing and correspondence between tickets and scheduled events. In the example test, one batch and a wagon are in progress at tick 20. A restored world finishes tick 240 with the same bytes as the uninterrupted run.

The example limits saves to 4 KiB, no entity slots and at most three simultaneous completion events. Its sales counters can cover at most 2³² − 1 ticks. Restore rejects impossible demand, altered capacities and inconsistent deliveries even when the file has a valid checksum.
