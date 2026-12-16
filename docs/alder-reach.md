# Alder Reach

A small nature reserve demonstrates how to build a management simulation with Geonomos. Its admission prices, landscape and animal behavior are example code in [examples/valley](../examples/valley). The engine never imports the example.

## Test an investment

With Zig 0.17.1, run both layouts for one minute and again for six minutes at 15 ticks per second.

```sh
zig build valley
zig build valley -- --expand
zig build valley -- --ticks 5400
zig build valley -- --expand --ticks 5400
```

| Duration | Lookouts | Visits | Wildlife sightings | Funds |
| --- | ---: | ---: | ---: | ---: |
| 1 min | 2 | 25 | 22 | $759 |
| 1 min | 3 | 27 | 23 | $666 |
| 6 min | 2 | 133 | 116 | $1,957 |
| 6 min | 3 | 171 | 140 | $2,205 |

Both start with $480. Three trail cells and a third lookout cost $110. Each lookout adds room for four guests. A guest pays $5 at their destination and another $7 if there's a deer within 2.75 cells at that instant. Providing more destinations increases capacity. Placing them far from habitat makes wildlife harder to see. The result above is for one fixed layout and seed.

## Continue a run

```sh
zig build valley -- --expand --ticks 311 --save partial.geo
zig build valley -- --load partial.geo --ticks 589 --save resumed.geo
zig build valley -- --expand --ticks 900 --save full.geo
cmp full.geo resumed.geo
```

Use `--ticks 0` to inspect a file without advancing it. Checkpoints include the terrain, buildings, funds, visitor trips, deer, next arrival, simulation time and random seed. Each host rebuilds routes and its wildlife index on load. Undo history is local to a session.

## How the example fits together

- [land.zig](../examples/valley/land.zig) generates 40 × 32 cells with shared corner heights. The river is defined by a table of bends and a shore profile.
- [reserve.zig](../examples/valley/reserve.zig) owns the world. Every tick it admits guests, moves deer, builds a spatial snapshot, resolves visits and then removes departures. Stable handles keep random decisions independent of storage order.
- [paths.zig](../examples/valley/paths.zig) holds one reverse search per destination. Guests on the same trip share all route work. The travellers on a segment finish that step before choosing the next one.
- [editor.zig](../examples/valley/editor.zig) calculates a price from unique changes. A draft goes into a private copy of the map. A second navigation cache checks lookout access and active journeys. A successful commit swaps caches, replaces the map and records the edit. A rejected edit changes none of the live data. The last 24 edits can be undone, with the same validation against current occupants.

Copying the map is inexpensive here. Large worlds can use the [editing APIs](world.md) with dirty rectangles or independently staged chunks.

## Check host compatibility

`zig build wasm` writes a freestanding WebAssembly module to `zig-out/web/valley.wasm`. It has no imports. After generating the files above, use Node.js 20 or newer for a cross-host check.

```sh
node tools/check-web.mjs zig-out/web/valley.wasm partial.geo full.geo web.geo
zig build valley -- --load web.geo --ticks 589 --save native.geo
cmp native.geo full.geo
```

The script builds the expansion through the host interface, checks a preview and a failed edit, compares the first 311 ticks, rejects a damaged checkpoint and then loads the native save. At tick 900 it compares every byte again. The last two commands check resuming in the opposite direction. This verifies simulation state. Rasterization and wall-clock input timing can vary between machines.
