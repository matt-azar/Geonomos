# Separating Geonomos from Dinosaur Park

The goal is to run Dinosaur Park directly on Geonomos. Geonomos owns reusable simulation, presentation and platform services. Dinosaur Park owns its rules, content, UI design and save schema. Extract stable systems against a reviewed game revision while both projects evolve. Switch the game only when its own build can pass the relevant comparisons, including timing on representative saves.

## Reproduce the comparison

Read the [game integration ledger](https://github.com/matt-azar/dinosaur-park/blob/dev/docs/handoffs/geonomos.md) and review changes to `engine/` and `native/src/` on the game's `dev` branch. Run the following from a clean Geonomos checkout with Zig 0.17.1, Bash, Git, Python 3 and an authenticated GitHub CLI with read access to the game.

```sh
tools/compare-park.sh
rev=29f8b2d951ef4ef274a0886abe0e612096428a8f
tools/compare-park.sh "$rev" --standalone --models
```

The first command only reports the current game revision. A full commit ID opts into **compiling and running code from that revision**. The script verifies each download against the pinned Git blob ID in a temporary directory under `.zig-cache` and removes that directory on exit. No local game checkout is used. The normal build, tests and CI require no access to Dinosaur Park.

- Omit both flags to compare individual systems. The tests cover random draws, scheduling, [commands, events and rows](commands.md), [finance](finance.md), [packs](resources.md), [images](png.md), storage, jobs, terrain, spatial queries, routes, [water and erosion](hydrology.md), [driver motion](vehicle.md), [save directories](slots.md) and [camera and picking](perspective.md).
- `--standalone` builds the original simulator and a second [disposable build](../tools/standalone.py) that uses Geonomos for random streams, the command queue, observation stream, clock pacing, worker chunks, row storage, pack I/O and gate motor updates. The game still supplies the save schema, command types, game rules, map and approach behavior. The adapter keeps the game's pack identifier. A focused gate test covers paired leaves, saving and closing even if no vehicle opens a gate in the scenario.
- The same flag runs the game's other example schedules. Follow the ordinary opening with `year.json`, comparing a single-worker control to a run that changes builds at ticks 84,400 and 148,000. The second handoff happens during a storm repair at the revision below. Compare the concatenated event stream, final checkpoint and verification, finance, operations, visitor and wildlife reports.
- `--models` additionally compares the game's [rigged models](model.md#verify-against-the-standalone-game) and external textures with its viewer code. It checks geometry and animation before game-specific procedural adjustments. Rendering performance, UI, lighting and final pixels need a separate comparison on the target hardware.

The adapters deliberately depend on specific source declarations and a known scenario. Review changed files and update the adapters when the game moves. Preserve the original as a control and record both revisions. A match on the sample cannot establish compatibility with every save or later game version.

## Geonomos 0.7 at game revision [29f8b2d](https://github.com/matt-azar/dinosaur-park/commit/29f8b2d951ef4ef274a0886abe0e612096428a8f)

The [management comparisons](../tools/compare-management.zig) check default key bindings, frame statistics, stereo gains at 4,096 positions and tree placement across 448 brush settings. The camera comparison also checks foliage obstruction. When the reference contains vehicle docking, the driver comparison checks turn lengths and curvature for 4,096 combinations of poses, radii and steering directions. These checks use reference functions from the pinned game. The [market example](management.md) tests the engine's own pricing, reporting and objective APIs separately.

The disposable simulator connects `geo.events.ObservedStream` to the game's existing log. This preserves game-specific message formatting and saves. Geonomos tests its own notification history separately.

| Check | Linux x86-64 |
| --- | --- |
| Ordinary opening and year | 1,771 opening events plus 8,341 further events through tick 172,800. Both builds produced identical logs, the same checkpoint and five matching reports. |
| Annual checkpoint SHA-256 | `669a11b9380e17231a4ca558ef94c7ef9fd2901af6f79952ca100fbeaf89c6e1` |
| Modified worker stress scenario | 1,025 animals released, 6,178 events through tick 603. Logs and checkpoints matched. |
| Distant geometry | 12 models, 457,968 full triangles and 195,446 distant triangles at resolution 48. The comparison checks the reduced indices and compares the original animation against the reference. |

Triangle counts measure geometry submitted. Visual quality and frame time still need testing on target hardware. The game checkout and its shipped executable are unchanged.

## Observations at game revision [45aaae5](https://github.com/matt-azar/dinosaur-park/commit/45aaae516c94960f6101e0d08530d4c071584f1c)

| Check | Result on Linux x86-64 |
| --- | --- |
| Standalone CLI | Identical packs, listings, new island and paced checkpoints at 3 and 59 FPS |
| Park opening | Seed 12345, map size 128, the original `engine/examples/park.json` and 41,200 ticks. The single-worker control and four-worker candidate produced the same 1,667 events and final save byte for byte. |
| Resume | Both builds loaded the other's save at tick 1,100 with commands still pending. Both concatenated logs and both final saves matched the uninterrupted control. |
| Full year | 172,800 ticks, 9,776 events including the opening. The annual save and all five reports matched. Fence damage occurred at tick 147,943 and the repair finished at tick 148,275. |
| Other examples | Sandbox opening, attractions, operations, dispatch, follow-up rounds and research matched across one and four workers. Each stage produced identical logs and checkpoints. |
| [Worker stress test](../tools/stress_park.py) | 1,025 animals released, five removed, 6,182 events through tick 603. Logs and saves matched and helper threads processed work. This temporary sandbox increases starting funds and accelerates incubation. |
| Asset comparison | 12 GLBs, 242 joints and 24 clips. Maximum position difference below 0.0000032 model units over 2,952,700 samples. Decoded pixels matched for 36 PNGs and 108 resizes. |

For the ordinary opening, the final save SHA-256 was `2f7f1d88a96a82eac86791d7935952632119b4a416d3ccf5bdf75e0147e83d53` and the event log SHA-256 was `d0df79d8ca49488a59318e91e2829c94d2104afe26c15c23aad149b2fae240a6`.

The clock comparison includes 16,384 frames with long stalls, speed changes, pauses and single steps. To match the game, use a 15 Hz clock, call `accumulateLimited(elapsed_ns, 8)` and consume all due ticks before drawing. This preserves fractional time while dropping excess whole ticks. Ordinary `accumulate` queues all ticks.

The [depot](depot.md) exercises the generic gate controller, vehicle and ledger together. [Timed services](service.md) have independent tests. Guest choices, pricing, the game's full save directory format and its viewer still belong to the game. The standalone comparison leaves those components in place.

## First compatibility check

The random stream tests use reference values generated from `native/src/rng.zig` at Dinosaur Park revision `46a560158cb419f37d6541108f7180e6dd412c0e` (file SHA-256 `55ccf67df99cf56ed001f582d2bc6df1c24da82a265112ff56ada0e89aae1f99`). The package tests use fixed vectors and need only this repository.

For a broader comparison, supply a trusted local copy of that Zig file to the optional test. It runs 65,536 keys through four operations each. This compiles the reference code locally and leaves both source trees unchanged.

```sh
zig test --dep geonomos --dep reference \
  -Mroot=tools/compare.zig -Mgeonomos=src/root.zig \
  -Mreference=/path/to/rng.zig
```

Dinosaur Park still uses its own generator. Repeat this check against its current revision when the game migration starts.

## Proposed order

1. **Standalone runtime.** Exercise window lifecycle, input, a fixed simulation step, rendering, UI and sound in Geonomos. A packaged client should be able to start with no editor or browser. Keep a headless executable for regression checks.
2. **Streams, storage and jobs.** Pin a tested Geonomos revision in the game's native build. Preserve the existing import surface during the switch. Compare seeded game checksums and single-thread and multithread output before retiring the old implementations.
3. **Spatial queries and routes.** Separate grid lookup from animal flags and movement policy. Test neighbor sets, path tie ordering, blocked paths and map edits. The game continues to define roads, fences and species behavior.
4. **Terrain and presentation.** Render an editable portion of the park directly from its simulation state. Exercise camera controls, placement, feedback, audio and save/load with game data. Move one playable interaction at a time until the game can drop the temporary Godot front end. Verify the headless build still works without graphics dependencies.

For each step, capture correctness and timing baselines before switching the consumer. Keep the prior working game revision available for rollback. A passing library test alone cannot establish gameplay or performance parity.

## First five modules on dev

The [crossing example](../examples/crossing.zig) exercises all five with no game dependencies. The original implementations remain in use in Dinosaur Park. To compare against the original code, use a trusted copy of `native/src` from revision `a6a2e20cae5747151d33084ad73f7fa8ee6a7f1e` with Zig 0.17.1.

```sh
./tools/compare-systems.sh /path/to/native/src
```

This optional script copies nine Zig files into a temporary directory and compiles the comparisons there using the Geonomos module. It neither downloads game code nor writes to the reference directory. The standard build and CI use only this repository.

| Module | What the comparison covers | Remaining integration work |
| --- | --- | --- |
| Storage | One-row byte grid growth, shrinkage and independent snapshots | Check the game allocator and persistent packed-array ownership |
| Jobs | Chunk IDs and row boundaries at six sizes, including empty and partial batches | Profile runtime scheduling and game event merges under load |
| Spatial | 256 ordered radius queries over 2,048 entries, including outliers | Translate game-specific IDs and flags. Geonomos filters in double precision, so check borderline fractional distances |
| Routing | 768 endpoint pairs on open and edited 32×32 grids, comparing every path cell and expansion count | Translate movement rules and handle blocked stationary origins at the adapter |
| Terrain | 10,201 height samples over a 16×16 field including out-of-bounds positions | Compare mesh and edit output and the cost of rendering on game data |

The independent weighted routing test checks 640 results against exhaustive relaxation. None of these checks measure game frame time. Before replacing a subsystem, repeat the checks against the current game revision and compare seeded runs and timings in both game builds.

## Policy comparisons

The optional [traffic fixture](../tools/traffic.zig) translates terrain, buildings, bridges, automatic gates and hand-placed gates into generic weights and edge types. It compares legal steps at every cell and 1,800 searches (three modes, two map states, 300 pairs each) including blocked origins, water, road edits and barrier removal. Travel penalties rotate through 1, 12 and 1,000. Each result must match the ordered route and expansion count. The adapter enables a stationary path on a blocked cell for the game's same-origin convention. The library's default rejects a blocked origin.

The [paired benchmark](performance.md) times all five systems separately. The integration decision still needs representative save data, edit patterns and end-to-end tests in the game when migration begins.

## Exercise a downstream build

Run the same standalone consumer check as CI from a Geonomos checkout with Zig, Git and Python 3.

```sh
python3 tools/check-consumer.py --package
```

Add `--desktop` to test [Pine Grove](../examples/starter) as a separate graphical client. The runner generates a new manifest, embeds the local source archive and tests the extracted ZIP. Both clients must pin the same package hash. The [desktop window test](desktop.md#reproduce-the-checks) also exercises the full reserve.

The [runner](../tools/check-consumer.py) creates a temporary directory inside `.zig-cache`. It packages the current contents of tracked files and runs `zig fetch --save` in a second Zig project. Its [build](../tools/consumer/build.zig) uses only the exported package module. This catches missing manifest paths and dependencies that would be invisible to tests run from inside the engine.

The [consumer](../tools/consumer/probe.zig) borrows a 48 × 32 byte map and 49 × 33 float heights. It generates a deterministic crowd, builds a spatial index, computes tile weights in independent chunks and routes around a river. A road bit and the two crossings belong to this small test application. It compares reports from the four-worker CLI and a synchronous native entry point. Each report includes the number of cells, expansion count, full integer cost and every ordered path cell.

| Map | Route cells | Expansions |
| --- | ---: | ---: |
| Both crossings open | 45 | 91 |
| First crossing closed | 64 | 1,102 |
| Remaining crossing flooded | 0 | 767 |

The same consumer builds a clockwise [indexed terrain patch](scene.md#build-indexed-terrain), lowers one corner below the waterline and refreshes the nine affected vertices. It compares every byte with a separate full rebuild through the native export. The test-only little-endian buffer contains two u32 counts, eight f32 values per vertex and one u32 per index.

### Optional Godot host

This local comparison covers a temporary front end. It is separate from the standalone engine, its dependencies and CI. With an installed 64-bit Godot 4.7 editor, run `python3 tools/check-consumer.py --godot`.

The runner asks the installed editor for its GDExtension header, storage sizes and method hashes. It builds the [test adapter](../tools/consumer/adapter.c) and runs a headless editor import and [GDScript checks](../tools/consumer/verify.gd) in an isolated project. No generated bindings or Godot headers are required by Geonomos. The test borrows inputs from `PackedByteArray` and `PackedFloat32Array`, fills a Godot-owned `PackedInt32Array` and releases all temporaries before returning. Typed and dynamic calls both match the CLI. It checks unchanged inputs, independent results and rejection of short and non-finite input.

**Host scope.** This fixture targets little-endian 64-bit editors. Local verification used Linux x86-64 and Godot 4.7.2. When the editor discovered and loaded an exposed class midway through a first file scan it could abort at shutdown. A minimal class-only C extension reproduced the abort without any simulation or Zig code. The runner starts from an empty project cache and makes two passes. First `--headless --import --recovery-mode` lets Godot discover files without running extensions. The test checks that the editor itself recorded the extension. Then a normal `--headless --import` loads the extension at startup, followed by the GDScript checks. Single-pass cold loading remains a known limitation of this fixture. The runner only operates in its disposable project.

For both original and edited terrain, GDScript calls `GeonomosProbe.terrain(heights)` through the typed and dynamic interfaces. It validates positions, upward unit normals, UVs, every triangle's winding and both buffers against the CLI. It then creates an `ArrayMesh` with 1,617 vertices and 3,072 triangles. This checks a headless mesh upload. It does not measure drawing performance.

The adapter is a test fixture. There is no production Godot binding on the migration path. Validate application checksums and gameplay in the native game.
