# Driving a route

`geo.vehicle` moves one rectangular vehicle along a [navigation path](navigation.md). The driver accelerates from rest, brakes before corners and stops, rounds bends, and checks the route against edits as it travels. It borrows nearby traffic and barriers each tick and performs no heap allocation.

## A first trip

The following function uses two world units per cell and fifteen simulation steps per second. Pass a prepared map, a search object, and two accessible cells. The search owns the path for the duration of the trip.

```zig
const geo = @import("geonomos");
const v = geo.vehicle;

fn trip(map: *const geo.route.Map, search: *geo.route.Search, from: u32, to: u32) !v.Point {
    const route = try search.find(map, from, to) orelse return error.NoPath;
    const leg = v.Leg{ .map = map, .cell_size = 2, .cells = route.cells[1..] };
    const van = v.Profile{
        .body = .{ .length = 3.6, .width = 1.8 },
        .top_speed = 9,
        .acceleration = 4,
        .braking = 8,
        .off_road_fraction = 0.7,
    };
    var driver = v.Driver.init(leg.center(from).?);
    while (true) {
        switch (try driver.advance(leg, van, &.{}, 1.0 / 15.0)) {
            .moving => continue,
            .waiting => return error.Waiting,
            .blocked => return error.RouteChanged,
            .arrived => return driver.position,
        }
    }
}
```

In a running game, call `advance` once per simulation tick and retain the driver. If the path must survive another search, copy its cells first. Keep the same route and anchors until arrival or replanning. Set `leg.gates` to the permission used for the search. The driver accepts repeated cells, including the starting tile. An empty leg arrives immediately.

- `moving` gives a new position and an average XZ velocity for this tick. Yaw is in radians, zero toward +Z and positive toward +X. Sample the appropriate terrain or deck separately for elevation.
- `waiting` preserves progress. Supply a fresh traffic snapshot next tick. A duration of zero also returns this status on an active route.
- `blocked` leaves the driver at the last clear position with zero velocity. A closed edge, a newly invalid waypoint or a failed steering sweep can cause this. Replan from that position and initialize a fresh driver.
- `arrived` stops the vehicle at its final anchor or just short of a designated loading face.

To save and resume mid-turn, serialize the entire `Driver`, including `origin`, `index`, `chord` and `waited`, with the same route and profile. Check `driver.valid(leg.cells.len, profile)` before use. The host owns the save schema and the association between driver and trip.

## Tuning and limits

Use seconds, world units and radians. `Profile.hz` caps each integration interval and defaults to 15. One call accepts up to one second. Intervals at or below 100 nanoseconds are treated as zero. For repeatable play, keep the simulation step and contact snapshot cadence fixed. The driver carries unused time across all four chords of a rounded bend. It looks up to nine waypoints ahead, ending after the distance exceeds 12 units. For a fast vehicle, choose cell scale and braking so it can normally stop within that range. A substep that would skip an entire cell is blocked.

`Leg.anchors` accepts one XZ point per waypoint. For a two-cell track laid to the east and south of each route cell, offset each center by half a cell on both axes. Use `point.onArc(bend_center, radius)` to project those points onto a circular bend. The host determines the bend geometry. Out-of-map anchors fail the trip when reached.

## Clearance and traffic

The grid checks the center's movement, including gate permissions and both shoulders on diagonals. To check a vehicle's full footprint, pass the relevant wall segments to `Leg.barriers`. Include nearby off-path obstacles within reach of its front, rear and sides. A barrier can represent a fence, a post with matching endpoints, or a building edge. Set `radius` for thickness. Keep barrier data consistent with gate state and the vehicle's layer.

The body sweep tests the entire translation, dividing a turn into intervals of at most three degrees and allowing for the outer corner's swing. It can conservatively reject a very tight fit. A driver tries reduced steering before giving up. Use `body.clear(from, to, barriers)` for placement and independent sweeps. Use `profile.envelope` for a collision footprint that differs from traffic spacing. Mark only the intended destination's loading face with `dock = true`. The driver can stop early there if the final approach clears every solid barrier and needs no gate crossing.

Pass nearby `Contact` records from the same level, excluding the driver itself, passengers and hidden actors. A moving vehicle projects its body width and length into the lane. For moving traffic supply the current velocity. Stopped vehicles are treated as parallel to the lane. A contact without a vehicle represents a crossing pedestrian. By default the driver waits indefinitely. A game can opt into a slow crossing after a delay with `.creep = .{ .delay = 4, .speed = 1.2 }`. A vehicle ahead always maintains a bumper gap.

Before entering a road from rest, call `profile.canEnter(position, road_width, contacts)`. It estimates the time to clear the crossing and the rear of the vehicle. For approaching traffic supply `approach_speed` to allow for acceleration and `turn_clearance` for rear swing. This check considers only vehicles. The host still decides which vehicles have priority and when to release a trip.

## Reference comparison

`tools/compare-vehicle.sh /path/to/trusted/game` runs two optional comparisons against the standalone implementation. It stages the required Zig files in a temporary directory. With Dinosaur Park revision `43f63fa58a27a601330645c3b1c9cb9093dc128b`, the fixture also checks the same entry decisions for a visible vehicle inside its bay. The game owns the maneuver out of the garage.

Twelve synthetic trips cover straight driving, repeated points, bends with changes in surface speed, stopped traffic, a pedestrian crossing, a two-cell curved track and a fence stop. Each scenario runs with fixed and uneven time intervals. Each step compares position, velocity, speed, yaw, waypoint, turn progress, crossing delay and status exactly. Another 675 comparisons exercise entry decisions at different offsets, distances and approach speeds. The fixture supplies its own flat map and vehicle profiles. The tests do not establish parity for every collision, elevation, crowd or loading policy in a full game.

## Park in a loading bay

After the routed trip ends, [the depot](../examples/depot.zig) passes the driver's pose to `geo.docking.Bay.approach`. Set the target position and heading, required final straight distance and turn radius in meters. Pass the van body and wall segments. The planner tries four combinations of left and right turns joined by a straight line. Set `reverse` to allow backing out by half or all of that distance if no forward approach is clear.

A null result means none of these approaches fit. For a successful plan, call `path.advance(meters, body, walls)` with fresh barriers on each tick. A blocked move consumes no distance. Read `path.current()` for the pose. Save the entire `geo.docking.Path`, validate after loading and confirm it still belongs to the intended bay. Use the route planner to reach the yard first. The bay search only handles local maneuvers.
