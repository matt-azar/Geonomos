# A delivery through a sliding gate

Should a freight depot pay $4 to call the gate before a van leaves? Run the [headless example](../examples/depot.zig) with Zig 0.17.1.

```sh
zig build depot
```

A shipment earns $55 plus $20 for arriving by tick 165. The van leaves at tick 25, spends $8 on fuel and drives the same route in both runs. The depot starts with $30.

| Gate request | Ticks stopped | Arrival tick | Profit | Closing cash |
| --- | ---: | ---: | ---: | ---: |
| Approach sensor | 19 | 191 | $47 | $77 |
| Booked at tick 1 | 0 | 147 | $63 | $93 |

Booking saves 44 ticks and earns **$16 more**. The sensor van also spends time braking and accelerating again, so its delay exceeds the time it spends stationary. Change `deadline` to 200 and the sensor van earns the bonus too. In that case booking costs $4 for the same revenue.

## How it works

1. [Route search](navigation.md) plans a path across a wall with two adjacent gate edges. The van has permission to use the gate. A search without permission finds no path.
2. `commands.Queue` issues the optional advance request and the dispatch order at their scheduled ticks. The advance request calls one leaf while the van uses the other. `gates.Controller` groups the leaves into a single motor. Full travel takes 42 ticks and passage requires 39.
3. The [driver](vehicle.md) treats the closed gate as a stopped vehicle. The sensor requests opening within eight world units. The host converts position and dimensions to cell units for `holdNear` so the motor stays open until the rear clears. Crossing a closed gate fails the run.
4. The [ledger](finance.md) charges booking and fuel when ordered, then closes the period with the freight payment and any bonus on arrival. The simulation continues until tick 300 so the gate has time to close in both runs.

## Checkpoint and replay

The example keeps its checkpoints in memory. The booked run saves at tick 16 while the motor is opening and the dispatch order is still queued. The sensor run saves at tick 100 with the driver waiting. Each checkpoint stores clock, driver, accounts, active gate and pending commands in a checksummed `YARD` snapshot. Both runs retain the same fixed map and planned route.

The original and restored simulations compare state and gate progress every remaining tick, then compare the final snapshot bytes. The integration tests also resume after payment and during travel, verify that only one freight payment is posted, and reject a corrupted checkpoint.
