# Navigation

Choose `route.Search` to reconstruct one path. For a crowd going to the same destination or the nearest of several destinations, build a `flow.Field` and look up each next step. Both accept the same map, gate permissions and entry costs. They agree on minimum cost and can choose different paths at equal cost.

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

Run `zig build bench-routes -Doptimize=ReleaseFast` to compare the two approaches for 1,024 origins on one 96×96 map. The benchmark checks every result. Individual searches produce complete paths. The field computation returns next steps and costs for a shared destination. The timing includes construction of the field, and excludes map generation for both approaches.
