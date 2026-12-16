# Architecture and contributions

A game imports the `geonomos` Zig module. The module has no dependency on a game, rendering API or global world. Its current public entry point is [src/root.zig](../src/root.zig). Keep simulation code usable from tests, command-line programs and graphical clients.

## Replaying a decision

`rng.at(seed, id, tick, purpose)` returns a fresh SplitMix64 stream. The seed identifies a run, the ID identifies an entity, the tick identifies a simulation step and the purpose identifies a decision. Use persistent IDs so that sorting or compacting storage leaves decisions unchanged.

Keep a local stream for successive draws. Calling `at` again with the same four inputs restarts it. In the reserve, purpose 0 controls movement and 1 controls hunger. Animals can skip movement entirely and still draw the same hunger values. The example sums each meadow's demand before allocating grass, so changing iteration order also preserves the shared resource totals.

The stream API provides `next()` for a 64-bit integer, `float()` for a fraction in [0, 1), `range(lo, hi)` for floating-point interpolation and `below(n)` for integers from 0 through n − 1. Supply a positive n. Modulo reduction in `below` retains the original simulation's bias for bounds that do not divide 2⁶⁴. For exact uniform sampling, introduce a separate method with its own tests. Floating-point rounding can produce the upper endpoint in `range`.

## Making changes

- Add a small use case or test for new public behavior. Keep game rules and assets in the consuming project.
- Run `zig fmt --check build.zig build.zig.zon src examples bench tools`, `zig build test` and `zig build run` with Zig 0.17.1.
- Treat changes to reference outputs as replay compatibility changes. Explain how existing saves and simulations are affected before updating fixtures.
- For performance work, run the release benchmark several times on the same hardware. Report the compiler, target, median time and checksum. Wall time varies by machine. The benchmark checks the result independently of timing.
