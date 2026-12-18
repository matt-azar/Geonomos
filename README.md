# Geonomos

Geonomos is an open-source 3D simulation and management game engine in development, written in Zig.

**0.7.0-dev** runs as a native desktop game, a headless simulation or a WebAssembly application. Build a world with stable entities, scheduled events and deterministic random streams. Record and replay decisions, route crowds and edit terrain in real time. Use **Zig 0.17.1**.

## Manage Alder Reach

![Guests crossing a river between forest lookouts in Alder Reach](docs/alder-reach.jpg)

Run the reserve in a native window. The [desktop runtime](docs/desktop.md) needs SDL2 and OpenGL 3.3. No editor, browser or game checkout is required.

```sh
zig build play
```

Press **F1** for the guide and **M** to enable [sound](docs/audio.md). Press **G** for the live visitor map and **P** for frame statistics. Drag to lay trails, add a lookout and select a visitor to follow their journey. `zig build desktop` installs the standalone executable in `zig-out/bin`.

For an offline browser copy, use Zig 0.17.1 and Python 3.

```sh
zig build web
```

Open `zig-out/web/alder-reach.html` in a browser with WebGL 2. Extend a trail, place a lookout and click a guest to [follow their journey](docs/alder-reach.md#watch-a-journey). Drag with Inspect to pan, right-drag to orbit and scroll to zoom. The flag opens the field guide. You can [record and replay](docs/alder-reach.md#replay-a-session) your decisions in either the browser or the headless simulator.

### Compare two layouts

Should a small nature reserve spend $110 on a new trail and lookout? Run both layouts for six simulated minutes.

```sh
zig build valley -- --ticks 5400
zig build valley -- --expand --ticks 5400
```

The expansion increases visits from 133 to 171 and leaves the reserve $248 ahead. [Alder Reach](docs/alder-reach.md) shows how to combine the engine systems and compare changes using the same seed. The [world editing guide](docs/world.md) covers terrain brushes, building previews, undo, picking and movement.

### Test a business decision

`zig build market` compares one market stall with two over five days. The second stall serves 13 more customers and leaves $7 more in cash after construction. The [management guide](docs/management.md) walks through the construction quote, sales reports, cash objective and notification history.

## Plan deliveries and production

`zig build dispatch` assigns three drivers to three deliveries. Only one driver has a gate key. Sending the nearest driver to each job leaves one stop unserved, while the [dispatcher](docs/dispatch.md) covers all three in 12 steps.

`zig build mill` compares one worker with two under identical demand. A second worker costs $85. The mill is $67 behind at tick 60 and $38 ahead at tick 240. [Inventory and work in progress](docs/inventory.md) explains how to reserve tools, materials and storage space while a job runs.

`zig build depot` tests whether paying $4 to open a gate early is worthwhile. The [delivery van](docs/depot.md) arrives 44 ticks sooner, earns a bonus and leaves the depot $16 ahead. The example combines [scheduled commands](docs/commands.md), [vehicle movement](docs/vehicle.md) and [accounting](docs/finance.md). For businesses that serve groups, [timed services](docs/service.md) covers queues, capacity and charging customers once.

## Inspect a 3D model

`zig build inspect` opens an animated windmill in a native window. Drag to orbit, scroll to zoom and press Space to pause. Press **F** to walk around the model with **WASD**. Use `zig build inspect -- path/to/model.glb` for your own [GLB models and animations](docs/model.md). The viewer uses a [perspective camera](docs/perspective.md), indexed geometry and [PNG textures](docs/png.md).

Use [cell and graph physics](docs/physics.md) for soil loads, damage, water flow and constrained movement. For larger worlds, [hydrology](docs/hydrology.md) covers erosion, coastlines and finding accessible water. Ship selected assets in a [resource pack](docs/resources.md) and keep player progress in [save slots](docs/slots.md).

## Save a simulation and resume it

```sh
zig build orchard -- --ticks 237 --workers 4 --save orchard.geo
zig build orchard -- --load orchard.geo --ticks 363 --workers 1
```

The [orchard](examples/orchard.zig) simulates 1,024 bees competing for nectar. After 600 ticks, the result matches an uninterrupted run even when the worker count changes. See [simulation and saves](docs/simulation.md) for the replay check and APIs.

## Run the reserve

Use **Zig 0.17.1**. No game checkout, graphics libraries or assets are required.

```sh
zig build run
```

```text
64 grazers, 24 hours, seed 73
Gate closed: 324 missed meals, grass remaining west 0, east 100
Gate open: 0 missed meals, grass remaining west 54, east 76
```

Both runs use the same hunger decisions. Opening the gate adds movement decisions without changing when an animal gets hungry. Try changing the grass growth rate in [the example](examples/reserve.zig) and run it again.

## Plan a river crossing

```sh
zig build crossing
```

The [crossing example](examples/crossing.zig) samples terrain and counts nearby visitors to set the cost of each cell. It then finds a route to the other bank, opens a bridge and searches again. With 96 visitors the trip drops from 52 steps to 47. The test compares the same plan using one and four workers.

Use the [spatial index](docs/spatial.md) to count nearby visitors, locate the nearest eligible agent or cache their neighborhoods. For agents heading to shared destinations, [navigation fields](docs/navigation.md) compute each cell's cheapest next step. Profiles can favor roads, use gates or leave a newly blocked origin. See [comparative benchmarks](docs/performance.md) for measured costs and limitations.

## Use the library

For a small native game you can modify, [Pine Grove](examples/starter) fits into one source file. Run `python3 tools/check-consumer.py --desktop --package` to build and verify `zig-out/pine-grove.zip`. Extract it and run `zig build run`. Click to plant a tree or clear a plot.

From a Zig project with a package manifest, fetch the development branch. Zig records the revision and package hash in your manifest. The [setup guide](docs/getting-started.md) includes a minimal application, offline packages and a searchable API reference.

```sh
zig fetch --save git+https://github.com/matt-azar/Geonomos.git#dev
```

If your network requires Git's configured proxy or credentials, clone the branch alongside your project and use a local path instead.

```sh
git clone --branch dev https://github.com/matt-azar/Geonomos.git ../geonomos
```

Add `.geonomos = .{ .path = "../geonomos" },` under `.dependencies` in `build.zig.zon`. Local paths follow the checkout as you edit it.

In your build function, pass your target and optimization mode and attach the module to your application's root module.

```zig
const geo = b.dependency("geonomos", .{ .target = target, .optimize = optimize });
exe.root_module.addImport("geonomos", geo.module("geonomos"));
```

In your application, give each decision a stable purpose number.

```zig
const geo = @import("geonomos");

fn wantsToGraze(seed: u64, animal_id: u64, tick: u64) bool {
    var hunger = geo.rng.at(seed, animal_id, tick, 1);
    return hunger.below(2) == 0;
}
```

## Development

| Command | Result |
| --- | --- |
| `zig build` | Install the headless example executables in `zig-out/bin` |
| `zig build test` | Check the engine modules and examples |
| `zig build check-desktop` | Exercise native windows, animated models, textures, input, edits, saves and replay |
| `zig build check-replay` | Compare native and WebAssembly simulations with six reference hashes using Node.js 22.2+ |
| `python3 tools/check-consumer.py --package` | Verify a fresh consumer and write `zig-out/geonomos.tar.gz` |
| `zig build docs` | Generate the searchable Zig API reference in `zig-out/docs` |
| `zig build web` | Package the reserve as a standalone HTML file and build its WebAssembly module |
| `zig build valley` | Run the same world without graphics |
| `zig build bench-routes -Doptimize=ReleaseFast` | Compare 1,024 paths with shared navigation |
| `zig build bench-batch -Doptimize=ReleaseFast` | Verify independent routes with one, two and four workers |
| `zig build bench-dispatch -Doptimize=ReleaseFast` | Compare travel costs and match 64 drivers to 24 stops |
| `zig build bench-spatial -Doptimize=ReleaseFast` | Compare proximity queries for 8,192 agents |
| `zig build bench -Doptimize=ReleaseFast` | Time 4,194,304 streams with one draw each and verify the checksum |

See the [architecture and contribution guide](docs/architecture.md), [scene and animation guide](docs/scene.md) and [standalone engine roadmap](docs/separation.md). The reserve is independent of Dinosaur Park. Integration with that game remains a separate step.

[MIT License](LICENSE)
