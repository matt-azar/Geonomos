# Architecture and contributions

A game imports [geonomos](../src/root.zig) for the simulation and [geonomos_desktop](../desktop/root.zig) for the optional native window, frame loop, input, renderer and UI. The simulation has no dependency on a game, rendering API or global world. Keep it usable from tests, command-line programs and graphical clients. See the [desktop guide](desktop.md) for the boundary between the game and the runtime.

## Replaying a decision

`rng.at(seed, id, tick, purpose)` returns a fresh SplitMix64 stream. The seed identifies a run, the ID identifies an entity, the tick identifies a simulation step and the purpose identifies a decision. Use persistent IDs so that sorting or compacting storage leaves decisions unchanged.

Keep a local stream for successive draws. Calling `at` again with the same four inputs restarts it. In the reserve, purpose 0 controls movement and 1 controls hunger. Animals can skip movement entirely and still draw the same hunger values. The example sums each meadow's demand before allocating grass, so changing iteration order also preserves the shared resource totals.

The stream API provides `next()` for a 64-bit integer, `float()` for a fraction in [0, 1), `range(lo, hi)` for floating-point interpolation and `below(n)` for integers from 0 through n − 1. Supply a positive n. Modulo reduction in `below` retains the original simulation's bias for bounds that do not divide 2⁶⁴. For exact uniform sampling, introduce a separate method with its own tests. Floating-point rounding can produce the upper endpoint in `range`.

## Making changes

- Add a small use case or test for new public behavior. Keep game rules and assets in the consuming project.
- Run `zig fmt --check build.zig build.zig.zon src desktop examples bench tools`, `zig build test` and `zig build run` with Zig 0.17.1. For native presentation changes, run `zig build check-desktop` too.
- Run `zig build check-replay` with Node.js 22.2 or newer to compare the orchard and Alder Reach against the [reference digests](../tools/check-replay.mjs). Treat changes to reference outputs as replay compatibility changes. Explain how existing saves and simulations are affected before updating fixtures.
- For performance work, run the release benchmark several times on the same hardware. Report the compiler, target, median time and checksum. Wall time varies by machine. The benchmark checks the result independently of timing.

## Running a simulation step

The [valley crossing](../examples/crossing.zig) shows how to combine the five modules. The application supplies the allocator, I/O runtime and simulation rules. The example decides that negative heights mean water and nearby visitors increase travel costs.

1. Allocate corner heights with `storage.Grid(f32).init(allocator, width + 1, depth + 1, fill)`. Grids own their cells. Use `clone` for an independent snapshot, and `deinit` once per owner. Resizing preserves the overlapping rectangle and fills new cells. It invalidates views on success.
2. Borrow that slice with `terrain.HeightField.init(corners, width, depth, cell_size)`. Heights are in row-major order. `heightAt(x, z)` samples the triangles on the NW–SE diagonal in double precision. Coordinates clamp to the grid, with a 0.001-cell inset on its far sides. In-place corner edits show up immediately. Recreate the view after replacing or resizing the backing grid.
3. Build a `spatial.Index` with dimensions in buckets and a bucket size in world units. `rebuild(entries)` copies the entries into stable bucket order. Each entry carries an application ID, position and optional flags. `near(x, z, radius)` includes points on the circle and returns entries in row, column and insertion order. The index and all borrowed iterators must stay unchanged while jobs read them. See [finding nearby agents](spatial.md) for filters, nearest matches and parallel queries.
4. Use `jobs.each(io, workers, rows, context, callback)` to process fixed chunks of 256 rows. The callback receives the context, chunk ID, first row and exclusive end. Request 1–64 workers including the caller. Zig's I/O runtime may schedule fewer helpers. A request for one runs inline. Workers may read snapshots and write disjoint outputs. For shared effects, give each chunk a result slot and merge in increasing chunk order after success. Discard partial outputs if canceled.
5. Apply movement costs with `route.Map.setWeight(cell, weight)` on the writer. Cells are numbered `z * width + x`. Zero blocks a cell and 1–2000 multiply the cost of entering it. Only edit through this method so the eight-direction masks stay current. Readers can share the map between edits. Each concurrent search needs its own `route.Search{ .allocator = allocator }`. The returned path includes both endpoints. Copy its cells before reusing or freeing the search.

For expensive jobs that need persistent scratch, `jobs.laneCount(workers, items)` gives the number of nonempty partitions. `jobs.lanes(io, workers, items, context, callback)` runs once per lane. Its callback receives context, lane index and lane count. Process indices `lane`, `lane + count`, and so on. Store per-lane scratch separately from outputs, which should be indexed by the original item. The partition can change with worker count. Keep simulation decisions independent of lane index.

### Route ordering

Maps allow up to 1,024 cells per axis. A diagonal needs both flank cells open. The default A* estimate uses octile distance. [Road-aware profiles](navigation.md) add a lower bound on off-road penalties. Integer weights keep it consistent, so a closed cell stays closed. A four-way heap orders candidates by total estimated cost, distance remaining in sixteenths, deviation from the start–goal line and cell number. Search stamps let repeated queries reuse storage.

Path cost uses integer units. Divide by `route.straight` for display. For straight cost Q and diagonal cost P, P² − 2Q² = 1. Since P and Q are coprime, a nonzero difference in diagonal coefficients smaller than Q cannot make an integer tie. Replacing √2 with P/Q changes such a difference by less than 1/Q, so it cannot reverse the sign of a nonzero integer-key difference either. Compile-time bounds cover the supported dimensions and weights.

See [simulation and saves](simulation.md) for clocks, stable entity IDs, event ordering and snapshots. See [navigation](navigation.md) for road preparation, access policies, editing and shared routes. The [benchmark notes](performance.md) explain how to choose a spatial query and reproduce comparisons.
