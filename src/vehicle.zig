//! Fixed-step, allocation-free vehicle motion on the routing grid. A Leg
//! borrows the path, lane geometry and nearby barriers. A Driver owns all
//! mutable progress, including the current chord through a turn.
const std = @import("std");
const network = @import("network.zig");

const pi = std.math.pi;
const epsilon = 1e-7;
const chords = 4;

pub const Point = struct {
    x: f64,
    z: f64,

    pub const zero = Point{ .x = 0, .z = 0 };

    pub fn valid(a: Point) bool {
        return magnitude(a.x) and magnitude(a.z);
    }

    pub fn plus(a: Point, b: Point) Point {
        return .{ .x = a.x + b.x, .z = a.z + b.z };
    }

    pub fn minus(a: Point, b: Point) Point {
        return .{ .x = a.x - b.x, .z = a.z - b.z };
    }

    pub fn scale(a: Point, k: f64) Point {
        return .{ .x = a.x * k, .z = a.z * k };
    }

    fn dot(a: Point, b: Point) f64 {
        return a.x * b.x + a.z * b.z;
    }

    fn normal(a: Point) Point {
        return .{ .x = a.z, .z = -a.x };
    }

    pub fn length(a: Point) f64 {
        return @sqrt(a.dot(a));
    }

    /// Project an authored track point onto a circular lane center line.
    pub fn onArc(a: Point, center: Point, radius: f64) !Point {
        const spoke = a.minus(center);
        const d = spoke.length();
        if (!a.valid() or !center.valid() or !positive(radius) or d < epsilon) return error.InvalidArc;
        const result = center.plus(spoke.scale(radius / d));
        if (!result.valid()) return error.InvalidArc;
        return result;
    }
};

/// The engine keeps physics in f64. Restrict input magnitudes so squared
/// speeds, distances and discriminants stay finite.
fn magnitude(x: f64) bool {
    return @abs(x) <= 1e30;
}

fn positive(x: f64) bool {
    return x >= epsilon and magnitude(x);
}

fn angle(radians: f64) f64 {
    const r = @mod(radians + pi, 2.0 * pi);
    return if (r == 0) pi else r - pi;
}

pub const Pose = struct {
    position: Point,
    /// Radians from +Z toward +X.
    yaw: f64,
};

pub const Body = struct {
    length: f64,
    width: f64,

    fn valid(self: Body) bool {
        return positive(self.length) and positive(self.width);
    }

    /// Check a rectangular body throughout a straight translation while
    /// interpolating yaw on its shortest arc. Include barriers along both
    /// flanks and the rear. Invalid inputs always fail closed.
    pub fn clear(self: Body, from: Pose, to: Pose, barriers: []const Barrier) bool {
        if (!self.valid() or !from.position.valid() or !to.position.valid() or
            !std.math.isFinite(from.yaw) or !std.math.isFinite(to.yaw) or
            !std.math.isFinite(to.yaw - from.yaw)) return false;
        for (barriers) |b| if (!b.valid()) return false;
        return self.sweep(from, to, barriers, false);
    }

    fn sweep(self: Body, from: Pose, to: Pose, barriers: []const Barrier, docking: bool) bool {
        if (barriers.len == 0) return true;
        const delta = to.position.minus(from.position);
        const turn = angle(to.yaw - from.yaw);
        const reach = 0.5 * @sqrt(self.length * self.length + self.width * self.width);
        // Each angular interval covers at most three degrees. Inflate the
        // swept rectangle by the greatest corner displacement relative
        // to the interval's midpoint orientation. No fixed distance samples.
        const n: usize = @intFromFloat(@max(1, @ceil(@abs(turn) * (60.0 / pi))));
        const piece = 1 / @as(f64, @floatFromInt(n));
        const half_step = delta.scale(piece * 0.5);
        const margin = 2 * reach * @sin(@abs(turn) * piece * 0.25);
        for (0..n) |i| {
            const fraction = piece * (@as(f64, @floatFromInt(i)) + 0.5);
            const center = from.position.plus(delta.scale(fraction));
            const yaw = from.yaw + turn * fraction;
            const forward = Point{ .x = @sin(yaw), .z = @cos(yaw) };
            const right = forward.normal();
            for (barriers) |barrier| {
                if (docking and barrier.dock) continue;
                const r = reach + barrier.radius;
                if (@max(barrier.a.x, barrier.b.x) < center.x - @abs(half_step.x) - r or
                    @min(barrier.a.x, barrier.b.x) > center.x + @abs(half_step.x) + r or
                    @max(barrier.a.z, barrier.b.z) < center.z - @abs(half_step.z) - r or
                    @min(barrier.a.z, barrier.b.z) > center.z + @abs(half_step.z) + r) continue;
                // The swept rectangle is the sum of three segments. On
                // any separating axis the projected radii must add up to
                // less than the distance between the projected centers.
                const gap = barrier.a.plus(barrier.b).scale(0.5).minus(center);
                const wall = barrier.b.minus(barrier.a).scale(0.5);
                for ([_]Point{ forward, right, half_step.normal(), wall.normal() }) |axis| {
                    const extent = @abs(axis.dot(forward)) * self.length * 0.5 +
                        @abs(axis.dot(right)) * self.width * 0.5 + @abs(axis.dot(half_step)) +
                        @abs(axis.dot(wall)) + (barrier.radius + margin) * axis.length();
                    if (@abs(axis.dot(gap)) > extent) break;
                } else return false;
            }
        }
        return true;
    }
};

pub const Barrier = struct {
    a: Point,
    b: Point,
    radius: f64 = 0,
    /// The bumper may stop short of a destination behind this surface.
    /// A solid barrier or illegal route still prevents arrival.
    dock: bool = false,

    fn valid(b: Barrier) bool {
        return b.a.valid() and b.b.valid() and b.radius >= 0 and magnitude(b.radius);
    }
};

pub const Profile = struct {
    body: Body,
    /// Optional envelope for solid barriers, separate from traffic spacing.
    envelope: ?Body = null,
    top_speed: f64,
    acceleration: f64,
    braking: f64,
    turn_rate: f64 = 3,
    corner_speed: f64 = 2.5,
    off_road_fraction: f64 = 1,
    /// Null means wait indefinitely at occupied crossings.
    creep: ?struct { delay: f64, speed: f64 } = null,
    /// Maximum integration interval in seconds is the reciprocal of this.
    hz: u16 = 15,

    pub fn valid(self: Profile) bool {
        if (!self.body.valid() or !(self.envelope orelse self.body).valid() or self.hz == 0 or
            !positive(self.top_speed) or !positive(self.acceleration) or !positive(self.braking) or
            !positive(self.turn_rate) or !positive(self.corner_speed) or
            !(self.off_road_fraction > 0 and self.off_road_fraction <= 1)) return false;
        if (self.creep) |c| if (!positive(c.delay) or !positive(c.speed)) return false;
        return true;
    }

    /// Estimate whether a vehicle starting from rest can clear a crossing
    /// before approaching traffic arrives. Nearby turn clearance applies
    /// even to parked vehicles. Pedestrians are handled during movement.
    pub fn canEnter(self: Profile, position: Point, crossing_width: f64, contacts: []const Contact) bool {
        if (!self.valid() or !position.valid() or !positive(crossing_width)) return false;
        const distance = crossing_width + self.body.length;
        const accelerating = self.top_speed / self.acceleration;
        const to_cruise = self.top_speed * accelerating * 0.5;
        const exposure = if (distance <= to_cruise)
            @sqrt(2 * distance / self.acceleration)
        else
            accelerating + (distance - to_cruise) / self.top_speed;
        for (contacts) |c| {
            if (!c.valid()) return false;
            const other = c.vehicle orelse continue;
            const separation = position.minus(c.position);
            const bumpers = 0.5 * (self.body.length + other.body.length) + 0.5;
            if (separation.length() < bumpers + other.turn_clearance) return false;
            const speed = other.velocity.length();
            if (speed < 0.01) continue;
            const along = separation.dot(other.velocity) / speed;
            const reach = exposure * @max(speed, other.approach_speed);
            if (along <= 0 or along > bumpers + reach) continue;
            const offset = @abs(separation.dot(other.velocity.normal())) / speed;
            if (offset < (self.body.width + other.body.width) * 0.5 + 0.1) return false;
        }
        return true;
    }
};

/// Contacts are a snapshot from the same traffic layer. Filter out the
/// current driver, hidden objects, passengers and other decks in the host.
pub const Contact = struct {
    position: Point,
    /// Null marks a pedestrian crossing. Vehicles never permit creeping.
    vehicle: ?struct {
        body: Body,
        velocity: Point = .zero,
        /// Optional risk margins for Profile.canEnter. Approach speed
        /// accounts for acceleration, clearance for a turning rear end.
        approach_speed: f64 = 0,
        turn_clearance: f64 = 0,
    } = null,

    fn valid(self: Contact) bool {
        if (!self.position.valid()) return false;
        if (self.vehicle) |v| return v.body.valid() and v.velocity.valid() and
            magnitude(v.approach_speed) and v.approach_speed >= 0 and
            magnitude(v.turn_clearance) and v.turn_clearance >= 0;
        return true;
    }
};

/// A path as returned by route.Search, usually with the starting cell
/// removed. Keep the slices stable for the duration of a trip. The map
/// itself may change between simulation ticks.
pub const Leg = struct {
    map: *const network.Map,
    cells: []const u32,
    cell_size: f64,
    gates: bool = false,
    /// Supply one center-line position per cell for wide or curved tracks.
    anchors: ?[]const Point = null,
    barriers: []const Barrier = &.{},

    fn valid(self: Leg) bool {
        if (!positive(self.cell_size) or self.cells.len > std.math.maxInt(u32)) return false;
        if (!magnitude(self.cell_size * @as(f64, @floatFromInt(@max(self.map.grid.width, self.map.grid.height))))) return false;
        if (self.anchors) |points| if (points.len != self.cells.len) return false;
        for (self.barriers) |b| if (!b.valid()) return false;
        return true;
    }

    /// The geometric cell center, independent of any custom lane anchors.
    pub fn center(self: Leg, id: u32) ?Point {
        const grid = self.map.grid;
        if (id >= grid.cells.len or !positive(self.cell_size)) return null;
        return .{
            .x = (@as(f64, @floatFromInt(id % grid.width)) + 0.5) * self.cell_size,
            .z = (@as(f64, @floatFromInt(id / grid.width)) + 0.5) * self.cell_size,
        };
    }

    fn cell(self: Leg, p: Point) ?u32 {
        const grid = self.map.grid;
        const x = p.x / self.cell_size;
        const z = p.z / self.cell_size;
        if (!(x >= 0 and x < @as(f64, @floatFromInt(grid.width)) and
            z >= 0 and z < @as(f64, @floatFromInt(grid.height)))) return null;
        return @intCast(@as(usize, @intFromFloat(z)) * grid.width + @as(usize, @intFromFloat(x)));
    }

    fn point(self: Leg, index: usize) ?Point {
        const id = self.cells[index];
        const data = self.map.grid.cells;
        if (id >= data.len or data[id].weight == 0) return null;
        const custom = self.anchors orelse return self.center(id);
        const p = custom[index];
        if (!p.valid() or self.cell(p) == null) return null;
        return p;
    }

    fn step(self: Leg, a: u32, b: u32) bool {
        const grid = self.map.grid;
        if (a >= grid.cells.len or b >= grid.cells.len or grid.cells[b].weight == 0) return false;
        if (a == b) return true;
        const delta = @as(isize, @intCast(b)) - @as(isize, @intCast(a));
        var mask = grid.cells[a].mask(self.gates);
        const offsets = network.offsets(grid.width);
        while (mask != 0) : (mask &= mask - 1) {
            if (offsets[@ctz(mask)] == delta) return true;
        }
        return false;
    }
};

pub const Status = enum { moving, waiting, arrived, blocked };

// Solve for the speed at the end of this substep. Subtract both the
// distance consumed during it and the distance still needed to brake.
fn approach(room: f64, speed: f64, brake: f64, dt: f64) f64 {
    const q = brake * (dt * 0.5);
    const discriminant = q * q + 2 * brake * room - 2 * q * speed;
    return @max(0, @sqrt(@max(discriminant, 0)) - q);
}

const Constraint = struct {
    speed: f64,
    room: f64 = std.math.inf(f64),
    crossing: bool = false,

    fn include(self: *Constraint, driver: Driver, config: Profile, heading: Point, dt: f64, contact: Contact) void {
        const separation = contact.position.minus(driver.position);
        const ahead = separation.dot(heading);
        if (ahead <= epsilon) return;
        const lateral = @abs(separation.dot(heading.normal())) - 0.5 * config.body.width;
        const gap = ahead - 0.5 * config.body.length;
        const brake = config.braking;
        if (contact.vehicle) |v| {
            // Project a moving rectangle onto our longitudinal and lateral
            // axes. Stationary vehicles are assumed parallel to the lane.
            const along = heading.dot(v.velocity);
            const rate = v.velocity.length();
            const cosine = if (rate <= epsilon) 1 else @min(1, @abs(along) / rate);
            const sine = @sqrt(1 - cosine * cosine);
            if (lateral > (v.body.width * cosine + v.body.length * sine) * 0.5 + 0.1) return;
            const space = @max(0, gap - v.body.length * 0.5 * cosine - v.body.width * 0.5 * sine - 0.5);
            const lead = @max(0, along);
            const available = @max(0, space - lead * 0.25) + lead * lead / (2 * brake);
            self.speed = @min(self.speed, approach(available, driver.speed, brake, dt));
            self.room = @min(self.room, space);
        } else {
            if (lateral > 0.4 or gap < -0.5) return;
            const space = @max(0, gap - 0.7);
            if (space < 1) {
                self.crossing = true;
                if (config.creep) |c| {
                    if (driver.waited >= c.delay) {
                        self.speed = @min(self.speed, c.speed);
                        return;
                    }
                }
            }
            self.speed = @min(self.speed, approach(space, driver.speed, brake, dt));
            self.room = @min(self.room, space);
        }
    }
};

const Target = struct {
    point: Point,
    final: bool = true,
};

pub const Driver = struct {
    origin: Point,
    position: Point,
    velocity: Point = .zero,
    speed: f64 = 0,
    yaw: f64 = 0,
    oriented: bool = false,
    waited: f64 = 0,
    index: u32 = 0,
    chord: u8 = 0,

    pub fn init(origin: Point) Driver {
        return .{ .position = origin, .origin = origin };
    }

    /// Structural checkpoint check. Map edits and path legality are checked
    /// separately by advance before each move.
    pub fn valid(self: Driver, count: usize, profile: Profile) bool {
        return profile.valid() and count <= std.math.maxInt(u32) and self.index <= count and
            self.chord <= chords and (self.index < count or self.chord == 0) and
            self.origin.valid() and self.position.valid() and self.velocity.valid() and
            self.speed >= 0 and self.speed <= profile.top_speed and @abs(self.yaw) <= pi and
            self.waited >= 0 and self.waited <= (if (profile.creep) |c| c.delay else 0);
    }

    fn target(self: Driver, path: Leg) ?Target {
        const i: usize = self.index;
        const here = path.point(i) orelse return null;
        const prev = if (i == 0) self.origin else path.point(i - 1) orelse return null;
        // Check the intended edge even when the round-off means the
        // physical trajectory never touches its exact cell center.
        if (i != 0) {
            if (!path.step(path.cells[i - 1], path.cells[i])) return null;
        } else if (path.anchors == null) {
            if (!path.step(path.cell(prev) orelse return null, path.cells[i])) return null;
        } else if (prev.minus(here).length() > 3 * path.cell_size) return null;

        if (i + 1 == path.cells.len) return .{ .point = here };
        const next = path.point(i + 1) orelse return null;
        const entry = prev.minus(here);
        const exit = next.minus(here);
        const a = entry.length();
        const b = exit.length();
        if (@min(a, b) < epsilon or @abs(entry.dot(exit)) >= 0.9999 * a * b)
            return .{ .point = here };

        // A quadratic Bézier with control point 'here'. Use local
        // offsets so the rounding distance is independent of map origin.
        const u = @as(f64, @floatFromInt(self.chord)) / chords;
        const r = @min(0.45 * @min(a, b), 0.46 * path.cell_size);
        const inbound = entry.scale(r * (1 - u) * (1 - u) / a);
        const outbound = exit.scale(r * u * u / b);
        return .{ .point = here.plus(inbound.plus(outbound)), .final = self.chord == chords };
    }

    fn speedLimit(self: Driver, path: Leg, profile: Profile, at: u32, dt: f64) ?f64 {
        const on_road = path.map.grid.cells[at].far == 0;
        var limit = profile.top_speed * (if (on_road) 1 else profile.off_road_fraction);
        var dist: f64 = 0;
        var prev = self.position;
        var heading = Point.zero;
        // Look ahead in the grid frame even when following an offset
        // lane. Only the final approach aims at the actual stopping point.
        const tail = path.cells[self.index..];
        for (tail, 0..) |id, j| {
            const p = path.center(id) orelse return null;
            const delta = p.minus(prev);
            const len = delta.length();
            if (len > epsilon) {
                const dir = delta.scale(1 / len);
                if (j != 0 and dir.dot(heading) < 0.85) {
                    const corner = profile.corner_speed;
                    limit = @min(limit, @sqrt(corner * corner + 2 * profile.braking * dist));
                }
                heading = dir;
                dist += len;
            }
            if (j + 1 == tail.len) {
                if (j == 0) {
                    const end = path.point(path.cells.len - 1) orelse return null;
                    dist = end.minus(self.position).length();
                }
                limit = @min(limit, approach(dist, self.speed, profile.braking, dt));
                break;
            }
            if (dist > 12 or j == 8) break;
            prev = p;
        }
        return limit;
    }

    fn steering(self: Driver, path: Leg, profile: Profile, dest: Point, want: f64, elapsed: f64) ?f64 {
        const turn = elapsed * profile.turn_rate;
        const full = std.math.clamp(angle(want - self.yaw), -turn, turn);
        const from = Pose{ .position = self.position, .yaw = self.yaw };
        const body = profile.envelope orelse profile.body;
        for ([_]f64{ 1, 0.5, 0 }) |share| {
            const heading = angle(self.yaw + share * full);
            if (share < 1 and (@abs(full) < epsilon or @abs(angle(want - heading)) > pi / 3.0)) break;
            if (body.sweep(from, .{ .position = dest, .yaw = heading }, path.barriers, false)) return heading;
        }
        return null;
    }

    // The destination is allowed to be a loading surface. Test the
    // remaining approach against every solid barrier and every map edge.
    fn canDock(self: Driver, path: Leg, profile: Profile, at: u32, goal: Point, dest: Point) bool {
        const tail = path.cells[self.index..];
        const body = profile.envelope orelse profile.body;
        // Test proximity at the attempted step so a fast vehicle cannot
        // skip the entire stopping window between integration samples.
        if (tail.len > 2 or dest.minus(goal).length() > body.length * 0.5 + 0.1) return false;
        var approach_path = path;
        approach_path.gates = false;
        var cell_id = at;
        for (tail) |id| {
            if (!approach_path.step(cell_id, id)) return false;
            cell_id = id;
        }
        for (path.barriers) |b| {
            if (!b.dock) continue;
            const start = Pose{ .position = self.position, .yaw = self.yaw };
            const end = Pose{ .position = goal, .yaw = self.yaw };
            if (!body.sweep(start, end, &.{b}, false)) return body.sweep(start, end, path.barriers, true);
        }
        return false;
    }

    fn halt(self: *Driver, status: Status) Status {
        self.speed = 0;
        self.velocity = .zero;
        return status;
    }

    /// Time is in seconds, up to one per call. Intervals at most 1e-7
    /// are treated as zero. Invalid configuration returns an error before movement. A blocked step leaves the driver at its last
    /// clear position. Use the same Leg when resuming from waiting.
    pub fn advance(self: *Driver, path: Leg, profile: Profile, contacts: []const Contact, seconds: f64) !Status {
        if (!(seconds >= 0 and seconds <= 1)) return error.InvalidTime;
        if (!path.valid()) return error.InvalidLeg;
        if (!self.valid(path.cells.len, profile)) return error.InvalidDriver;
        for (contacts) |contact| if (!contact.valid()) return error.InvalidContact;
        if (self.index == path.cells.len) return self.halt(.arrived);
        if (seconds <= epsilon) return .waiting;
        const goal = path.point(path.cells.len - 1) orelse return self.halt(.blocked);
        const initial = self.position;
        const step_seconds = 1 / @as(f64, @floatFromInt(profile.hz));
        var budget = seconds;
        while (budget > epsilon and self.index < path.cells.len) {
            const at = path.cell(self.position) orelse return self.halt(.blocked);
            const aim = self.target(path) orelse return self.halt(.blocked);
            const delta = aim.point.minus(self.position);
            const length = delta.length();
            if (length >= epsilon) {
                const heading = delta.scale(1 / length);
                const facing = std.math.atan2(heading.x, heading.z);
                if (!self.oriented) {
                    self.oriented = true;
                    self.yaw = facing;
                }
                const dt = @min(budget, step_seconds);
                const limit = self.speedLimit(path, profile, at, dt) orelse return self.halt(.blocked);
                var lane: Constraint = .{ .speed = limit };
                for (contacts) |c| lane.include(self.*, profile, heading, dt, c);
                const next_speed = std.math.clamp(lane.speed, @max(0, self.speed - profile.braking * dt), self.speed + profile.acceleration * dt);
                const distance = @min(lane.room, length, (self.speed + next_speed) * dt * 0.5);
                // A chord may end partway through a substep. Integrate
                // acceleration over that distance to recover the time used.
                var elapsed = dt;
                if (distance == length) {
                    const accel = (next_speed - self.speed) / dt;
                    const exit = @sqrt(@max(0, self.speed * self.speed + 2 * accel * distance));
                    if (self.speed + exit > epsilon) elapsed = @min(dt, 2 * distance / (self.speed + exit));
                }
                if (profile.creep) |creep| {
                    self.waited = if (lane.crossing) @min(creep.delay, self.waited + elapsed) else 0;
                }
                const dest = self.position.plus(heading.scale(distance));
                // A fractional bumper gap may round to the current position.
                // Such a driver is waiting, even if its residual gap is positive.
                if (dest.x == self.position.x and dest.z == self.position.z) return self.halt(.waiting);
                const to = path.cell(dest) orelse return self.halt(.blocked);
                if (!path.step(at, to)) return self.halt(.blocked);
                const yaw = self.steering(path, profile, dest, facing, elapsed) orelse {
                    if (!self.canDock(path, profile, at, goal, dest)) return self.halt(.blocked);
                    self.index = @intCast(path.cells.len);
                    self.chord = 0;
                    return self.halt(.arrived);
                };
                self.position = dest;
                self.yaw = yaw;
                self.speed = std.math.clamp(next_speed, @max(0, self.speed - profile.braking * elapsed), self.speed + profile.acceleration * elapsed);
                budget -= elapsed;
                if (distance < length) continue;
            }
            if (aim.final) {
                self.index += 1;
                self.chord = 0;
            } else self.chord += 1;
        }
        if (self.index == path.cells.len) return self.halt(.arrived);
        self.velocity = .{ .x = (self.position.x - initial.x) / seconds, .z = (self.position.z - initial.z) / seconds };
        return .moving;
    }
};

const t = std.testing;
const test_seconds = 1.0 / 15.0;
const test_profile = Profile{
    .body = .{ .length = 2.0, .width = 1.2 },
    .top_speed = 6,
    .acceleration = 3,
    .braking = 5,
};

test "round turns, cap acceleration, brake to rest and resume exactly mid-corner" {
    var map = try network.Map.init(t.allocator, 12, 7);
    defer map.deinit();
    const path = Leg{ .map = &map, .cell_size = 2, .cells = &.{ 1, 2, 3, 4, 16, 28, 40, 52, 53, 54, 55, 56, 56 } };
    var d = Driver.init(path.center(0).?);
    var resumed: ?Driver = null;
    var slowing = false;
    for (0..200) |_| {
        const prior = d;
        const outcome = try d.advance(path, test_profile, &.{}, test_seconds);
        try t.expect(d.valid(path.cells.len, test_profile));
        if (resumed) |*other| {
            try t.expectEqual(outcome, try other.advance(path, test_profile, &.{}, test_seconds));
            try t.expectEqualDeep(d, other.*);
        }
        if (d.chord > 0 and resumed == null) resumed = d;
        if (outcome == .arrived) {
            try t.expect(resumed != null and slowing);
            try t.expectEqualDeep(path.center(56).?, d.position);
            try t.expectEqualDeep(Point.zero, d.velocity);
            try t.expectEqual(0, d.speed);
            try t.expectEqual(.arrived, try d.advance(path, test_profile, &.{}, test_seconds));
            return;
        }
        try t.expectEqual(.moving, outcome);
        try t.expect(d.speed <= prior.speed + test_profile.acceleration * test_seconds + epsilon);
        try t.expect(d.speed >= prior.speed - test_profile.braking * test_seconds - epsilon);
        if (prior.oriented) try t.expect(@abs(angle(d.yaw - prior.yaw)) <= test_profile.turn_rate * test_seconds + epsilon);
        if (d.speed < prior.speed - epsilon) slowing = true;
    }
    return error.Stalled;
}

test "map edits, cardinal gate permission and diagonal shoulders apply to active trips" {
    var map = try network.Map.init(t.allocator, 4, 3);
    defer map.deinit();
    var path = Leg{ .map = &map, .cell_size = 3, .cells = &.{ 1, 2, 3 } };
    var d = Driver.init(path.center(0).?);
    try t.expectEqual(.moving, try d.advance(path, test_profile, &.{}, test_seconds));
    try map.setEdge(0, 1, .gate);
    const before = d.position;
    try t.expectEqual(.blocked, try d.advance(path, test_profile, &.{}, test_seconds));
    try t.expectEqualDeep(before, d.position);
    path.gates = true;
    try t.expectEqual(.moving, try d.advance(path, test_profile, &.{}, test_seconds));
    d = .init(path.center(0).?);
    path.cells = &.{5};
    try t.expectEqual(.blocked, try d.advance(path, test_profile, &.{}, test_seconds));
    try map.setEdge(0, 1, .open);
    try map.setWeight(4, 0);
    try t.expectEqual(.blocked, try d.advance(path, test_profile, &.{}, test_seconds));
    try map.setWeight(4, 1);
    try t.expectEqual(.moving, try d.advance(path, test_profile, &.{}, test_seconds));
    try map.setWeight(5, 0);
    try t.expectEqual(.blocked, try d.advance(path, test_profile, &.{}, test_seconds));
}

test "traffic preserves spacing and pauses before an optional slow crossing" {
    var map = try network.Map.init(t.allocator, 10, 1);
    defer map.deinit();
    const path = Leg{ .map = &map, .cell_size = 3, .cells = &.{ 1, 2, 3, 4, 5, 6, 7, 8, 9 } };
    var d = Driver.init(path.center(0).?);
    const lead = Contact{ .position = path.center(5).?, .vehicle = .{ .body = .{ .length = 3, .width = 1.5 } } };
    const adjacent = Contact{ .position = .{ .x = 5, .z = 5 }, .vehicle = .{ .body = test_profile.body } };
    var stops: usize = 0;
    for (0..150) |_| {
        const status = try d.advance(path, test_profile, &.{ adjacent, lead }, test_seconds);
        if (status == .waiting) stops += 1;
        try t.expect(lead.position.x - d.position.x >= 3 - epsilon);
    }
    try t.expect(stops > 50);
    try t.expectEqual(.moving, try d.advance(path, test_profile, &.{adjacent}, test_seconds));

    d = .init(path.center(0).?);
    const person = Contact{ .position = .{ .x = d.position.x + 1.25, .z = d.position.z } };
    for (0..3) |_| try t.expectEqual(.waiting, try d.advance(path, test_profile, &.{person}, 1));
    var config = test_profile;
    config.creep = .{ .delay = 0.5, .speed = 0.8 };
    for (0..8) |_| try t.expectEqual(.waiting, try d.advance(path, config, &.{person}, test_seconds));
    try t.expectEqual(.moving, try d.advance(path, config, &.{person}, test_seconds));
    const car = Contact{ .position = person.position, .vehicle = .{ .body = test_profile.body } };
    try t.expectEqual(.waiting, try d.advance(path, config, &.{ car, person }, test_seconds));
}

test "sweeps catch narrow obstacles between endpoints and rotating tails" {
    const shape = Body{ .length = 4, .width = 1 };
    const origin = Pose{ .position = .zero, .yaw = 0 };
    const turn = Pose{ .position = .zero, .yaw = pi / 2.0 };
    const post = Point{ .x = 1.3, .z = 1.3 };
    const wall = Barrier{ .a = post, .b = post };
    try t.expect(shape.clear(origin, origin, &.{wall}));
    try t.expect(shape.clear(turn, turn, &.{wall}));
    try t.expect(!shape.clear(origin, turn, &.{wall}));
    const travel = Pose{ .position = .{ .x = 0, .z = 10000 }, .yaw = 0 };
    const line = Barrier{ .a = .{ .x = -2, .z = 44.321 }, .b = .{ .x = 4, .z = 44.321 } };
    try t.expect(!shape.clear(origin, travel, &.{line}));
    const side = Barrier{ .a = .{ .x = 0.65, .z = 10 }, .b = .{ .x = 0.65, .z = 12 } };
    try t.expect(shape.clear(origin, travel, &.{side}));
    var thick = side;
    thick.radius = 0.2;
    try t.expect(!shape.clear(origin, travel, &.{thick}));
    const behind = Pose{ .position = .zero, .yaw = pi - 0.008 };
    const across = Pose{ .position = .zero, .yaw = -pi + 0.008 };
    try t.expect(shape.clear(behind, across, &.{wall}));
}

test "a loading face permits an early stop only with a clear final approach" {
    var map = try network.Map.init(t.allocator, 6, 1);
    defer map.deinit();
    const dock = Barrier{ .a = .{ .x = 11, .z = 0 }, .b = .{ .x = 11, .z = 2 }, .dock = true };
    const wall = Barrier{ .a = .{ .x = 11.1, .z = 0 }, .b = .{ .x = 11.1, .z = 2 } };
    const rows = [_][]const Barrier{ &.{dock}, &.{ dock, wall }, &.{wall} };
    for (rows, [_]Status{ .arrived, .blocked, .blocked }) |barriers, expected| {
        const path = Leg{ .map = &map, .cells = &.{ 1, 2, 3, 4, 5 }, .cell_size = 2, .barriers = barriers };
        var d = Driver.init(path.center(0).?);
        var result: Status = .moving;
        for (0..90) |_| {
            result = try d.advance(path, test_profile, &.{}, test_seconds);
            if (result != .moving) break;
        }
        try t.expectEqual(expected, result);
        try t.expect(d.position.x < barriers[0].a.x - 1);
        try t.expectEqual(0, d.speed);
    }
}

test "track anchors, invalid parameters, malformed checkpoints and empty paths" {
    var map = try network.Map.init(t.allocator, 3, 2);
    defer map.deinit();
    var path = Leg{ .map = &map, .cells = &.{ 1, 2 }, .cell_size = 2 };
    var d = Driver.init(path.center(0).?);
    const start = d;
    try t.expectEqual(.waiting, try d.advance(path, test_profile, &.{}, 0));
    try t.expectError(error.InvalidTime, d.advance(path, test_profile, &.{}, std.math.nan(f64)));
    var bad = test_profile;
    bad.acceleration = 0;
    try t.expectError(error.InvalidDriver, d.advance(path, bad, &.{}, test_seconds));
    var contact = Contact{ .position = .zero };
    contact.position.z = std.math.inf(f64);
    try t.expectError(error.InvalidContact, d.advance(path, test_profile, &.{contact}, test_seconds));
    path.anchors = &.{.zero};
    try t.expectError(error.InvalidLeg, d.advance(path, test_profile, &.{}, test_seconds));
    try t.expectEqualDeep(start, d);
    path.anchors = null;
    path.cells = &.{42};
    try t.expectEqual(.blocked, try d.advance(path, test_profile, &.{}, test_seconds));
    path.cells = &.{};
    try t.expectEqual(.arrived, try d.advance(path, test_profile, &.{}, test_seconds));
    try t.expectError(error.InvalidArc, Point.zero.onArc(.zero, 1));
    const edge = Point{ .x = 3, .z = 4 };
    try t.expectEqualDeep(Point{ .x = 6, .z = 8 }, try edge.onArc(.zero, 10));
    d.chord = 1;
    try t.expect(!d.valid(0, test_profile));
    d.chord = 5;
    try t.expect(!d.valid(1, test_profile));
    d.chord = 0;
    d.yaw = std.math.nan(f64);
    try t.expect(!d.valid(1, test_profile));
}

test "entry uses the approaching lane, rear clearance and speed-limited crossing time" {
    const observer = Point.zero;
    var car = Contact{
        .position = .{ .x = 1, .z = 15 },
        .vehicle = .{ .body = .{ .length = 5, .width = 2 }, .velocity = .{ .x = 0, .z = -2 }, .approach_speed = 8 },
    };
    try t.expect(!test_profile.canEnter(observer, 6, &.{car}));
    car.vehicle.?.velocity.z = 2;
    try t.expect(test_profile.canEnter(observer, 6, &.{car}));
    car.vehicle.?.velocity.z = -2;
    car.position.x = 3;
    try t.expect(test_profile.canEnter(observer, 6, &.{car}));
    car.position.z = 4;
    car.vehicle.?.turn_clearance = 3;
    try t.expect(!test_profile.canEnter(observer, 6, &.{car}));
    var slow = test_profile;
    slow.top_speed = 1;
    car.position = .{ .x = 0, .z = 45 };
    try t.expect(test_profile.canEnter(observer, 6, &.{car}));
    try t.expect(!slow.canEnter(observer, 6, &.{car}));
}

test "drivers follow the lane between cells and a tight platform eases steering" {
    var map = try network.Map.init(t.allocator, 6, 2);
    defer map.deinit();
    const lane = Leg{ .map = &map, .cell_size = 2, .cells = &.{ 1, 2, 3, 4 }, .anchors = &.{
        .{ .x = 4, .z = 2 }, .{ .x = 6, .z = 2 }, .{ .x = 8, .z = 2 }, .{ .x = 10, .z = 2 },
    } };
    var d = Driver.init(.{ .x = 2, .z = 2 });
    for (0..100) |_| {
        const status = try d.advance(lane, test_profile, &.{}, test_seconds);
        try t.expectEqual(2, d.position.z);
        if (status == .arrived) break;
    }
    try t.expectEqualDeep(lane.anchors.?[3], d.position);
    try t.expectEqual(0, d.speed);

    // The negative-X flank remains close to a platform during a right
    // turn. The full turn clips it but a smaller step clears the edge.
    d = Driver.init(.{ .x = 1, .z = 1 });
    d.oriented = true;
    const path = Leg{ .map = &map, .cell_size = 2, .cells = &.{1}, .barriers = &.{
        .{ .a = .{ .x = 0.24, .z = 0 }, .b = .{ .x = 0.24, .z = 2 } },
    } };
    const yaw = d.steering(path, test_profile, .{ .x = 1, .z = 1.1 }, 0.3, 0.1).?;
    try t.expect(yaw < 0.3 and yaw >= 0);
}
