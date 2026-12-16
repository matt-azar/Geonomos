# Geonomos

Geonomos is an open-source 3D simulation and management game engine in development, written in Zig.

**0.1.0-dev** includes deterministic random streams, allocator-owned grids, parallel jobs, spatial indexing, weighted pathfinding and terrain sampling. The headless example uses it to ask a simple management question. If 64 animals can graze in a second meadow, how many more meals can they find in a day?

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

The [valley example](examples/crossing.zig) samples terrain and counts nearby visitors to set the cost of each cell. It then finds a route to the other bank, opens a bridge and searches again. With 96 visitors the trip drops from 52 steps to 47. The test compares the same plan using one and four workers.

## Use the library

From a Zig project with a package manifest, fetch the development branch. Zig records the revision and package hash in your manifest.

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
| `zig build` | Install both example executables in `zig-out/bin` |
| `zig build test` | Check the engine modules and both examples |
| `zig build bench -Doptimize=ReleaseFast` | Time 4,194,304 streams with one draw each and verify the checksum |

The 3D viewer and game-specific movement rules still live in Dinosaur Park. See the [architecture and contribution guide](docs/architecture.md) and [separation roadmap](docs/separation.md).

[MIT License](LICENSE)
