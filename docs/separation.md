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
