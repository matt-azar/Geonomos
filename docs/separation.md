# Separating Geonomos from Dinosaur Park

Geonomos owns reusable simulation primitives. Dinosaur Park owns the park's rules, content, interfaces and saves. Both projects can keep working independently while each module is evaluated.

## First compatibility check

The random stream tests use reference values generated from `native/src/rng.zig` at Dinosaur Park revision `46a560158cb419f37d6541108f7180e6dd412c0e` (file SHA-256 `55ccf67df99cf56ed001f582d2bc6df1c24da82a265112ff56ada0e89aae1f99`). The package tests use fixed vectors and need only this repository.

For a broader comparison, supply a trusted local copy of that Zig file to the optional test. It runs 65,536 keys through four operations each. This compiles the reference code locally and leaves both source trees unchanged.

```sh
zig test --dep geonomos --dep reference \
  -Mroot=tools/compare.zig -Mgeonomos=src/root.zig \
  -Mreference=/path/to/rng.zig
```

Dinosaur Park still uses its own generator. Coordinate the first switch with the game's maintainers and repeat this check against their current revision before changing either build.

## Proposed order

1. **Streams.** Pin a tested Geonomos revision. Check both the standalone build and the Godot native build, which currently have separate entry points. Preserve the existing import surface during the switch. Compare seeded game checksums, then retire the old implementation in the same game change.
2. **Storage and jobs.** Identify the allocator and threading interfaces needed by the native host. Keep Godot bindings in the game. Compare single-thread and multithread output before moving scheduling.
3. **Spatial queries and routes.** Separate grid lookup from animal flags and movement policy. Test neighbor sets, path tie ordering, blocked paths and map edits. The game continues to define roads, fences and species behavior.
4. **Terrain and presentation.** Move independently testable mesh generation first. Keep rendering optional and demonstrate it with distributable example data. Verify the headless build still works without graphics dependencies.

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

Run these checks from a Geonomos checkout. The first needs only Zig, Git and Python 3. The second also uses an installed 64-bit Godot 4.7 editor and a C toolchain through Zig. CI verifies the SHA-256 digest of the official Linux x86-64 Godot 4.7.2 archive before running both hosts on the packaged source.

```sh
python3 tools/check-consumer.py
python3 tools/check-consumer.py --godot
python3 tools/check-consumer.py --godot /path/to/godot --optimize safe
```

The [runner](../tools/check-consumer.py) creates a temporary directory inside `.zig-cache`. It packages the current contents of tracked files and runs `zig fetch --save` in a second Zig project. Its [build](../tools/consumer/build.zig) uses only the exported package module. This catches missing manifest paths and dependencies that would be invisible to tests run from inside the engine.

The [consumer](../tools/consumer/probe.zig) borrows a 48 × 32 byte map and 49 × 33 float heights. It generates a deterministic crowd, builds a spatial index, computes tile weights in independent chunks and routes around a river. A road bit and the two crossings belong to this small test application. It compares reports from the four-worker CLI and a synchronous native entry point. Each report includes the number of cells, expansion count, full integer cost and every ordered path cell.

| Map | Route cells | Expansions |
| --- | ---: | ---: |
| Both crossings open | 45 | 91 |
| First crossing closed | 64 | 1,102 |
| Remaining crossing flooded | 0 | 767 |

The same consumer builds a clockwise [indexed terrain patch](scene.md#build-indexed-terrain), lowers one corner below the waterline and refreshes the nine affected vertices. It compares every byte with a separate full rebuild through the native export. The test-only little-endian buffer contains two u32 counts, eight f32 values per vertex and one u32 per index.

### Optional Godot host

The runner asks the installed editor for its GDExtension header, storage sizes and method hashes. It builds the [test adapter](../tools/consumer/adapter.c) and runs a headless editor import and [GDScript checks](../tools/consumer/verify.gd) in an isolated project. No generated bindings or Godot headers are required by Geonomos. The test borrows inputs from `PackedByteArray` and `PackedFloat32Array`, fills a Godot-owned `PackedInt32Array` and releases all temporaries before returning. Typed and dynamic calls both match the CLI. It checks unchanged inputs, independent results and rejection of short and non-finite input.

**Host scope.** This fixture targets little-endian 64-bit editors. Local verification used Linux x86-64 and Godot 4.7.2. When the editor discovered and loaded an exposed class midway through a first file scan it could abort at shutdown. A minimal class-only C extension reproduced the abort without any simulation or Zig code. The runner starts from an empty project cache and makes two passes. First `--headless --import --recovery-mode` lets Godot discover files without running extensions. The test checks that the editor itself recorded the extension. Then a normal `--headless --import` loads the extension at startup, followed by the GDScript checks. Single-pass cold loading remains a known limitation of this fixture. The runner only operates in its disposable project.

For both original and edited terrain, GDScript calls `GeonomosProbe.terrain(heights)` through the typed and dynamic interfaces. It validates positions, upward unit normals, UVs, every triangle's winding and both buffers against the CLI. It then creates an `ArrayMesh` with 1,617 vertices and 3,072 triangles. This checks a headless mesh upload. It does not measure drawing performance.

The adapter demonstrates the boundary only. Production bindings, project-specific flags, memory lifetimes across frames and application checksums still need validation in the consuming game. Keep gameplay and host lifecycle decisions in that application. Before migrating a system, compare the pinned package against the target revision and keep a rollback point.
