# Management systems in Geonomos 0.7

## Can a second stall pay for itself?

Run `zig build market` with Zig 0.17.1. The [market](../examples/market.zig) tries two layouts with the same 34 potential customers over five days. Both start with $100. Building the second stall costs $24 and returns $4 in salvage.

| Layout | Served | Turned away | Operating profit | Ending cash |
| --- | ---: | ---: | ---: | ---: |
| One stall | 20 | 14 | $55 | $155 |
| Two stalls | 33 | 1 | $82 | $162 |

The extra $27 in operating profit covers the $20 investment and clears the $160 goal. Each run also saves after day two and checks that resuming produces the same final state.

### Preview construction

1. Create a `geo.construction.Project(T)` for a layer of cells and call `stage` for each proposed change. Call `deinit` when finished.
2. Supply a pure `price(ctx, index, before, after)` function returning `!geo.construction.Price`. It can reject a cell or return a cost and refund in the same integer units as cash.
3. Show the `preview` quote, including its projected balance or rejection reason and optional cell. Increment the revision whenever the layer, permissions or prices change. Staging another edit or changing cash also invalidates the cached quote.
4. On confirmation, `commit` checks the whole plan again before changing cells and cash. A stale plan or unaffordable purchase leaves both intact.

### Track the business and decide the outcome

Use `geo.analytics.Venue(keep)` per business. Call `record` for sales, costs, refused customers, queue lengths and reviews. The game handles payment through its [ledger](finance.md). Call `close` at a day or month boundary. `recent` aggregates completed periods and weights ratings by review count. Lifetime totals survive when old periods roll out of the history.

Use `geo.scenario.Challenge(metrics, goals, hazards)` for integer objectives. Call `observe` at each relevant tick with the current metric values in a fixed order. All goals must hold together by the deadline, including the deadline tick. A failure condition wins a tie. Only the first win or loss returns a result, so the game can announce the outcome once.

### Retain messages

`geo.notices.History(capacity, bytes)` owns a bounded UTF-8 copy of each message, with a stable ID, severity and optional subject. Call `markRead` when the user reads the log. `find` returns null for evicted entries. Use `write` and `restore` for snapshots. The separate `geo.events.ObservedStream` lets a host record events as they arrive even if it drains the simulation queue before opening the log. The host chooses which events become player messages.

## Inspect a running world

Run `zig build play` and press **G** in [Alder Reach](desktop.md). Look for concentrations of visitors along trails and around lookouts. Scroll over the map to zoom, press **Home** to reset it and click to move the camera. **Esc** closes the map. Press **P** to toggle frame statistics. These desktop controls leave the simulation replay unchanged.

- [Map overlays](../src/overlay.zig) use `geo.overlay.View` for world and screen coordinates, clipping, pointer-anchored zoom and picking. `deposit` spreads an observation into a grid. [The survey panel](../examples/valley/survey.zig) rebuilds visitor density from current positions.
- [Key bindings](../src/bindings.zig) map stable action IDs to up to three key codes. Zero means unbound. Pass one active context bit to `hit` or `held`. Disjoint contexts can share a key. Submit both sides of a swap in one `rebind` call. `write` stores overrides and `restore` validates them against current defaults. The example uses default bindings for G and P.
- [Profiling](../src/profile.zig) uses nanoseconds. Push frame, update and draw samples into `geo.profile.Window(240)`. Pass a frame budget and scratch space for 240 integers to `report`. The panel shows mean and 95th percentile frame intervals plus peak triangle count. `Stats.measure` sorts its input in place and also reports slowest 1% throughput and frames over budget.

## Edit, render and hear the world

- [Terrain](world.md) brushes support a locked vertex mask, strength, edge weight and quartic or smoothstep falloff. Preview and inspect the dirty cells before applying the reversible edit. `geo.terrain.Scatter.plan` uses a stroke ID, density, spacing and blocked cells to produce repeatable planting sites in caller-owned storage.
- [Distant models](model.md) can use a reduced index buffer generated at load time. Run `zig build inspect` and zoom out. `geo.detail.Foliage` also provides distance selection with hysteresis and a camera obstruction weight that a host can apply to foliage materials.
- [Spatial audio](audio.md) places loops, effects and speech relative to a listener. The host supplies clips, chooses priorities and updates the listener when the camera moves.

See [the comparison procedure](separation.md) for what has been checked against the standalone Dinosaur Park simulator and viewer.

## Keep player achievements across saves

The [market](../examples/market.zig) uses one `geo.achievements.Book(4)` for both layouts. The player keeps the best winning time even after returning to a world where the goal has yet to be met. Use stable, nonzero IDs, a positive UTC day for the first unlock and a consistent unit for elapsed time. `unlock` records a milestone and `finish` accepts a scenario result. Practice runs and losses have no effect.

Store the book with `write` in a separate [snapshot](simulation.md) per player, outside individual [save slots](slots.md). Call `restore` when opening the profile. Unknown IDs remain in the book if a later catalog hides a milestone. The example keeps its book in memory for the duration of the comparison.
