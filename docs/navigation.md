# Navigation

Use `route.Search` to reconstruct one path. For many unrelated destinations use `route.Batch`. For a crowd going to the same destination or the nearest of several destinations, build a `flow.Field` and look up each next step. They accept the same map, gate permissions and entry costs. Search and batch return identical paths. The field agrees on minimum cost and can choose a different path at equal cost.

## Map edits

```zig
var map = try geo.route.Map.init(allocator, 64, 32);
defer map.deinit();
try map.setWeight(1, 0);     // water
try map.setWeight(2, 3);     // slow ground
try map.setEdge(4, 5, .wall);
try map.setEdge(6, 7, .gate);
for (64..128) |cell| try map.setRoad(cell, true);
map.prepareRoads();

const profile = geo.route.Policy{ .gates = true, .off_road = 12 };
var search = geo.route.Search{ .allocator = allocator };
defer search.deinit();
if (try search.findWith(&map, 0, 127, profile)) |path| {
    // Both endpoints are included. Copy cells before reusing the search.
    process(path.cells, path.cost);
}
```

Cells use row-major numbering, starting at zero. The map allows 1–1,024 cells per axis. Use `setWeights` for a full replacement and `setWeight` for local edits. Only write through the methods. An edge joins two orthogonally adjacent cells. A gate allows authorized agents to cross straight through. No diagonal may step around a closed corner or cross a gate. Removing an edge restriction uses `.open`.

A base weight of zero blocks entry, even on a road. Entering a traversable road costs one unit of weight. Other weights are multiplied by `off_road` and capped at 2,000. A profile with `leave_blocked` can start inside a newly blocked cell. It can stay in place or step out but cannot enter another blocked cell. Give different movement classes separate maps if passability itself differs, for example swimmers and walkers.

After road edits, call `prepareRoads` before any search with an off-road multiplier greater than one. The map computes a Chebyshev distance transform in two passes. A* compares two lower bounds on the extra penalty. A route avoiding roads pays the extra multiplier over at least the octile distance. A route using roads pays at least the number of non-road entries needed to reach a road and then leave one at the destination end. The smaller bound is safe even with obstacles.

Optionally call `try map.prepareRegions(profile.gates)` on the writer. It labels connected components for that gate policy. Disconnected requests then fail immediately. Edge and blocking changes invalidate those labels, and searches keep working without the shortcut until the writer rebuilds them. Each worker needs its own search scratch. Do not mutate or release the map while reading it.

## Independent destinations

```zig
var batch: geo.route.Batch = .{ .allocator = allocator };
defer batch.deinit();
const trips = [_]geo.route.Request{
    .{ .start = 0, .goal = 127, .policy = profile },
    .{ .start = 15, .goal = 83 },
};
try batch.run(io, 4, &map, &trips);
for (0..batch.count()) |i| {
    const result = try batch.get(i);
    if (result.path) |path| followTrip(i, path.cells, path.cost);
}
```

The batch returns a complete path or null for each input, in input order. `expanded` counts the cells visited by that search. Results borrow batch storage until the next run or deinitialization. The map and requests need to remain stable only while the call runs. Before following an old path after an edit, check `batch.revision == map.revision` against the same map.

Each active lane keeps its own search arrays and a contiguous list of path cells. The caller allocates this memory so you can use a single-threaded allocator. Worker calls to `findBounded` cannot grow their buffers. When a large frontier or detour exceeds a capacity estimate, the caller retries that request with normal growth after all workers have joined. Inspect `batch.retries` to see how often that happened. Further runs reuse the larger buffers. A failed run exposes no partial results.

Worker count is capped at the number of requests. Each active lane needs one 16-byte node per map cell, plus the search frontier and stored paths. At the largest map size the node array alone takes 16 MiB per lane. `batch.retainedBytes()` reports dynamic array capacities including lanes that are currently idle. The batch keeps allocations from previous runs until deinitialized. Limit workers on large maps or keep issuing serial searches if memory is tight. With a custom scheduler, use `Search.reserve(cell_count, heap_entries, path_cells)` before `findBounded`. Handle `error.OutOfMemory` by retrying with larger scratch or calling `findWith` on the writer.

Run `zig build bench-batch -Doptimize=ReleaseFast` for a fixed set of independent requests and mixed profiles. The [benchmark](../bench/batch.zig) also verifies the ordered cells, costs and expansions against serial searches.

### Compare costs alone

Use `try search.cost(&map, start, goal, profile)` or `costBounded` to skip path reconstruction. The latter only requires space for nodes and the heap. For a batch, pass one output entry per request. Unreachable trips yield null. A successful call fills the slice in request order. Failure leaves the caller's output unchanged. Either way, a cost run invalidates previous path views from the batch.

```zig
var costs: [trips.len]?u64 = undefined;
try batch.runCosts(io, 4, &map, &trips, &costs);
```

The [dispatch example](dispatch.md) uses those costs to select drivers. It obtains full paths only for the selected jobs. Existing buffers in a reused batch retain their capacity even after a cost-only call.

## Shared destinations

```zig
var field = geo.flow.Field{ .allocator = allocator };
defer field.deinit();
try field.rebuild(&map, &.{ 70, 108 }, profile);
if (try field.step(origin)) |move| {
    // move.goal identifies the chosen destination.
    // move.next == origin means we have arrived.
    follow(move.next, move.goal, move.cost);
}
```

The field borrows the map at a stable address until rebuilt or deinitialized. A valid edit changes its revision. The next lookup returns `error.StaleField` until you rebuild. Unreachable origins return null. The reverse search charges each edge using its **forward destination** weight. An equal-cost tie goes to the lower destination ID, then the lower next cell. The result does not depend on destination list order.

### Inspect a journey

Use `trace` when you need the particular route that a crowd member will follow. It walks the existing field without allocating or launching a second search.

```zig
var buffer: [64 * 32]u32 = undefined;
if (try field.trace(origin, &buffer)) |trip| {
    drawRoute(trip.cells, trip.cost);
}
```

The returned `route.Path` borrows the buffer and includes both endpoints. One slot per map cell is sufficient. A shorter slice can return `error.BufferTooSmall` after filling the prefix. No route returns null. After a map change, rebuild the field and request a new route. For motion already in progress, start the trace at the committed segment's target.

In [Alder Reach](alder-reach.md#watch-a-journey), each guest's remaining duration includes any wait, the unfinished step and each later step at the guest's speed. This is separate from the path cost, which describes the agent's routing preferences.

Run `zig build bench-routes -Doptimize=ReleaseFast` to compare the two approaches for 1,024 origins on one 96×96 map. The benchmark checks every result. Individual searches produce complete paths. The field computation returns next steps and costs for a shared destination. The timing includes construction of the field, and excludes map generation for both approaches.

## Reuse several destination fields

When origin cells change more often than destinations, use `geo.flow.Cache` to price many trips in the same order as `route.Batch.runCosts`. This version keeps up to eight destination and policy combinations.

```zig
var cache = geo.flow.Cache{ .allocator = allocator, .limit = 8 };
defer cache.deinit();
var prices: [trips.len]?u64 = undefined;
try cache.runCosts(io, 4, &map, &trips, &prices);
if (cache.get(127, profile)) |destination| {
    if (try destination.step(0)) |move| follow(move.next, move.goal, move.cost);
}
```

- A field covers every origin for one destination and one complete movement policy. The cache groups requests before replacing old fields. New drivers or a different request order can use the same fields. Changing a goal or profile can require a new one. All map edits invalidate prior fields when the map revision changes.
- The map is borrowed at a stable address. Call `cache.clear()` before destroying or replacing that map. Clearing forgets the keys and keeps the buffers for reuse. Use `deinit` to release storage. `get` returns a field only from the last successful request set. That pointer is invalid after any new run, clear or deinitialization. A step on a field after an edit returns `StaleField`.
- Blocked destinations have no field. Their costs follow A* semantics, including a stationary trip with `leave_blocked`. More distinct passable keys than `limit` gives `TooManyFields`. A failed run clears the lookup table and leaves the output unchanged. Use a smaller set of goals or fall back to `route.Batch.runCosts`.
- Each field needs a 16-byte step per cell and a work queue. A 512 × 512 field alone needs at least 4 MiB. Choose a limit for your map size. `fieldBytes()` counts all retained step and queue buffers, including idle fields. The request index and allocator overhead are additional. `rebuilt` counts newly computed fields on the last successful call. `retries` counts fields that needed larger queues.
- The caller reserves scratch before dispatching workers. Each worker computes a distinct field through `Field.rebuildBounded`. The caller retries exceptionally wide frontiers with normal growth after joining. Standalone users can use `Field.reserve` and `rebuildBounded` with a custom scheduler.

For numbers from a fixed workload, see the [delivery benchmark](performance.md#delivery-assignments).
