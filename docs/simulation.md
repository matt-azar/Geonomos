# A reproducible simulation

[The orchard](../examples/orchard.zig) runs 1,024 bees at 15 ticks per simulated second. Each bee picks the richer of two plots. All bees see the same snapshot when they choose. The writer then allocates nectar in row order. A returning bee may find that the last drop went to an earlier visitor. That competition is why a change in scheduling could matter.

## Try two runs

```sh
zig build orchard -- --seed 73 --ticks 600 --workers 1 --save full.geo
zig build orchard -- --seed 73 --ticks 237 --workers 4 --save part.geo
zig build orchard -- --load part.geo --ticks 363 --workers 2 --save resumed.geo
cmp full.geo resumed.geo
```

The final two files should be byte-identical. The default experiment delivers 78,324 units of nectar and records 15,860 empty visits at tick 600. Each save replaces its named destination. The example uses the caller's working directory.

## Clock and update order

Use `geo.Clock.init(hz)` on its own or the clock in `geo.World`. The clock starts at tick zero. For each frame, pass the elapsed **nanoseconds** to `accumulate` once. A frame budget limits how much simulation work runs before drawing. Debt persists, including while paused.

```zig
try world.clock.accumulate(elapsed_ns);
for (0..8) |_| {
    const tick = world.clock.take() orelse break;
    try simulate(world, tick);
}
draw(world, world.clock.alpha());
```

Set `paused` to freeze automatic updates. `setSpeed(500)` means half speed, `1000` real time and `4000` four times real time. The integer phase avoids drift at rates such as 15 Hz that do not divide one billion evenly. For a headless run or a paused single step, use `try clock.step()` instead of `take`. Both calls advance the tick before returning. Recover from a failed application update using a known checkpoint.

## State and identity

```zig
const State = struct { deliveries: u64 = 0 };
const Worker = struct { busy: bool = false };
const Order = struct { worker: geo.entity.Id, units: u16 };
const Depot = geo.World(State, Worker, Order, .{ .name = "DEPO".*, .version = 1 });

var depot = try Depot.init(allocator, 15, 73, .{});
defer depot.deinit();
const worker = try depot.entities.spawn(.{});
const ticket = try depot.scheduleAfter(12, .{ .worker = worker, .units = 5 });
```

- The application chooses which fields belong to a world, an entity and an event. You can also use the typed `entity.Pool` and `events.Queue` separately.
- An ID has a slot and a generation. Pass `id.key()` to the random stream. A removed entity's ID stops resolving, even if a new worker takes its slot. An exhausted generation retires the slot.
- Iterate `rows()` for reads or edit only the `value` in `rowsMut()`. Spawns and removals can invalidate pointers and change row order. Collect structural changes during a job and apply them afterward on the writer.
- `scheduleAfter` returns a serial number. Use `queue.cancel(ticket)` for occasional cancellation. `popDue()` returns one due event at a time, earliest tick first and then earliest submission. Resolve its target through `entities.getMut` at delivery time. Scheduling a zero-delay event while draining the queue makes it eligible during that same tick.
- When workers produce events, use a separate output slice for each chunk and pass those slices in chunk order to `queue.merge`. Each request specifies an absolute tick.

## Saves

Call `world.save(allocator, limits)` between simulation steps. The caller owns the returned bytes. `geo.snapshot.replace(dir, io, path, bytes)` writes and syncs a temporary file before replacing the destination. `World.load` constructs a new owner without altering the old one. Validate application rules on the result before swapping. The orchard, for example, checks every live bee has exactly one return flight.

The 20-byte header contains the four bytes `GEO1`, the application's four-byte name, its u32 schema version, a u32 payload length and a CRC-32 over the first 16 bytes and payload. CRC detects accidental damage. It provides no authentication. The decoder checks lengths, limits, the clock, the entire free list, every dense-row mapping and pending event serials. General game invariants and the acceptability of non-finite floats belong to the application.

The payload stores clock, seed, state, slot/row/event counts, free-list head, next serial, slots, dense rows and events in serial order. It uses little-endian values and struct declaration order without native padding. Use fixed-width whole-byte integers, enums with an explicit whole-byte tag, booleans, f32/f64, optionals, regular arrays and structs of these. Store a count and bounded values or use the lower-level encoder/decoder for variable-length data. Keep pointers, host resources, render data and search caches outside saved state.

Change the application schema version whenever the wire layout or interpretation changes. Old versions are rejected unless the application explicitly loads them using its older types and translates the result. These development formats have no promised compatibility with future Geonomos versions or other games.
