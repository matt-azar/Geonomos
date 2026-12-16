# Assign workers to jobs

Run `zig build dispatch`. Three drivers receive simultaneous orders for Meadow, Nursery and Hilltop. Rae is closest to Meadow and the only driver with a key to reach Hilltop. If Meadow takes Rae first, one order goes unfilled.

| Driver | Meadow | Nursery | Hilltop |
| --- | ---: | ---: | ---: |
| Rae | 1 | 2 | 8 |
| Kai | 3 | 6 | Unreachable |
| Jo | 2 | 1 | Unreachable |

Planning the whole shift sends Kai to Meadow, Jo to Nursery and Rae to Hilltop. All three trips take 12 steps combined. When the gate is sealed, the best plan serves two orders in two steps. When it opens to everyone, even the nearest-first rule can serve all three.

## Make a plan

```zig
var plan = geo.dispatch.Plan{ .allocator = allocator };
defer plan.deinit();
const costs = [_]geo.dispatch.Cost{
    1, 2, 8,
    3, 6, null,
    2, 1, null,
};
const pairs = try plan.solve(3, 3, &costs);
for (pairs) |pair| {
    assign(pair.worker, pair.task, pair.cost);
}
```

Provide one row per worker and one column per task. An entry at `worker * task_count + task` is a nonnegative integer cost. Use `null` when someone lacks a qualification, has no route or cannot finish in time. Zero and the full `u64` range are valid costs. Keep the same units throughout a solve. If travel speeds differ, projected travel time may be a better cost than path length.

The plan fills as many tasks as possible, then minimizes the total cost among those assignments. No worker or task appears twice. `plan.total` is a `u128` sum. Results are returned in worker order and remain valid until the next successful solve or deinitialization. The plan retains no input references. Invalid dimensions or allocation failure leave the previous assignment intact.

A stable input order gives reproducible ties. Sort by persistent worker and task IDs before solving if the original slices come from an unordered source. This is a single round of one-to-one assignments. The host decides when to rebalance, which jobs need priority, and what to do when a driver or a job disappears. Already dispatched workers and jobs should usually be excluded from the next round.

## Combine dispatch with navigation

The [example](../examples/dispatch.zig) runs `route.Batch.runCosts` for all candidate pairs, passing each driver's actual gate permissions. It runs full [path searches](navigation.md#independent-destinations) only for selected trips. A game with many drivers sharing the same goals and permissions can also use [`flow.Cache.runCosts`](navigation.md#reuse-several-destination-fields) with the same inputs. It builds one field per destination and access profile. A single field with several destinations gives the cheapest one for each origin, which loses the alternatives needed for dispatch.

1. Read a stable map and roster. Build a rectangular matrix in worker order.
2. Solve, then recheck the roster and map revision before committing if either could change.
3. [Reserve materials and destination space](inventory.md) and schedule the work on the writer. Keep the order, driver ID and route in application state. For competing claims on the same small book, try all reservations on a copy and publish only once the matching events are scheduled.
4. When a driver finishes or an order is canceled, release the reservation and mark the worker available again.

The [implementation](../src/dispatch.zig) uses the rectangular Hungarian algorithm. It puts the smaller side in rows and assigns unavailable pairs a penalty larger than the maximum possible total cost of all real pairs. After optimization it removes unavailable pairs. With W workers and T tasks, the worst case takes O(min(W,T)² × max(W,T)) time and O(W + T) extra space beyond the matrix. Keep very large rosters in smaller groups when their tasks are independent. See the [dispatch benchmark](performance.md#delivery-assignments) for an example workload.
