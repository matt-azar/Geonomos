//! Is an early gate opening worth the fee for this freight contract?
const std = @import("std");
const geo = @import("geonomos");
const Allocator = std.mem.Allocator;
const v = geo.vehicle;
const timing = geo.gates.Timing{ .travel = 42, .clearance = 39, .hold = 105 };
const van = v.Profile{ .body = .{ .length = 4, .width = 1.9 }, .acceleration = 4, .braking = 6, .top_speed = 8 };
const width = 16;
const depth = 7;
const size = 4;
const from = 3 * width + 1;
const to = 3 * width + 14;
const left = 3 * width + 7;
const gate_x = 8 * size;
const dispatch_at = 25;
const deadline = 165;
const end = 300;

fn yard(a: Allocator) !geo.route.Map {
    var map = try geo.route.Map.init(a, width, depth);
    errdefer map.deinit();
    for (0..depth) |row| {
        const x = row * width + 7;
        try map.setEdge(x, x + 1, if (row == 3 or row == 4) .gate else .wall);
    }
    return map;
}

const Book = geo.finance.Ledger(enum { fuel, booking, delivery, bonus }, .{
    .fuel = .expense,
    .booking = .expense,
    .delivery = .revenue,
    .bonus = .revenue,
}, 1);
const Order = enum {
    reserve,
    dispatch,

    pub fn validate(_: Order) !void {} // Both tags are legal, with no attached payload.
};
const Schedule = geo.commands.Queue(Order, .{ .pending = 2, .payload = 32, .last_tick = end });
const State = struct {
    clock: geo.Clock = .{ .hz = 15 },
    driver: v.Driver,
    book: Book,
    departed: bool = false,
    arrived: ?u64 = null,
    waited: u16 = 0,
};
const schema = geo.snapshot.Schema{ .name = "YARD".*, .version = 1 };

const Shift = struct {
    a: Allocator,
    leg: v.Leg,
    gate: geo.gates.Controller,
    schedule: Schedule = .{},
    state: State,

    fn init(a: Allocator, leg: v.Leg, early: bool) !Shift {
        var s = Shift{
            .a = a,
            .leg = leg,
            .gate = try .init(a, leg.map, timing),
            .state = .{ .driver = .init(leg.center(from).?), .book = try Book.init(.{ .opening_cash = 30 }) },
        };
        errdefer s.deinit();
        const orders = [_]Schedule.Request{
            .{ .tick = 1, .action = .reserve },
            .{ .tick = dispatch_at, .action = .dispatch },
        };
        try s.schedule.schedule(a, 0, if (early) &orders else orders[1..]);
        return s;
    }

    fn deinit(self: *Shift) void {
        self.schedule.deinit(self.a);
        self.gate.deinit();
    }

    fn step(self: *Shift) !void {
        const s = &self.state;
        const tick = try s.clock.step();
        const map = self.leg.map;
        self.gate.tick(map);
        while (self.schedule.due(tick)) |order| {
            switch (order.action) {
                .reserve => {
                    // Call the other leaf. Both belong to the same motor.
                    _ = try self.gate.request(map, left + width, left + width + 1);
                    try s.book.post(&.{.{ .account = .booking, .amount = 4 }});
                },
                .dispatch => {
                    try s.book.post(&.{.{ .account = .fuel, .amount = 8 }});
                    s.departed = true;
                },
            }
            self.schedule.discard(self.a);
        }
        if (!s.departed or s.arrived != null) return;

        const pos = s.driver.position;
        const ahead = gate_x - pos.x;
        if (ahead >= 0 and ahead <= 8) _ = try self.gate.request(map, left, left + 1);
        self.gate.holdNear(pos.x / size, pos.z / size, van.body.length / (2 * size), van.body.width / (2 * size));

        // The route has permission to cross. Represent the moving leaves
        // as a stationary queue leader until they physically clear the lane.
        const clear = if (try self.motor()) |active| active.motor.clear(timing) else false;
        const stop = v.Contact{
            .position = .{ .x = gate_x, .z = pos.z },
            .vehicle = .{ .body = .{ .length = 0.2, .width = 2 * size } },
        };
        const status = try s.driver.advance(self.leg, van, if (clear) &.{} else &.{stop}, 1.0 / 15.0);
        if (!clear and @abs(gate_x - s.driver.position.x) <= van.body.length / 2) return error.ClosedCrossing;
        switch (status) {
            .blocked => return error.RouteLost,
            .waiting => s.waited += 1,
            .moving => {},
            .arrived => {
                _ = try s.book.close(&.{
                    .{ .account = .delivery, .amount = 55 },
                    .{ .account = .bonus, .amount = if (tick <= deadline) 20 else 0 },
                });
                s.arrived = tick;
            },
        }
    }

    fn run(self: *Shift, until: u64) !void {
        while (self.state.clock.tick < until) try self.step();
    }

    fn motor(self: *const Shift) !?geo.gates.Run {
        return switch (self.gate.runs().len) {
            0 => null,
            1 => self.gate.runs()[0],
            else => error.ExtraGate,
        };
    }

    // The yard and its planned route are fixed in this scenario. Save the
    // dynamic state, the single active motor (if any), and pending orders.
    fn save(self: *const Shift) ![]u8 {
        var enc = try geo.snapshot.Encoder.init(self.a, schema, 1024);
        defer enc.deinit();
        try enc.write(self.state);
        try enc.write(try self.motor());
        var buffer: [128]u8 = undefined;
        var section = std.Io.Writer.fixed(&buffer);
        try self.schedule.writeState(&section);
        try enc.writeBytes(section.buffered());
        return enc.finish();
    }

    fn restore(a: Allocator, leg: v.Leg, bytes: []const u8) !Shift {
        var dec = try geo.snapshot.Decoder.init(bytes, schema, 1024);
        const s = try dec.read(State);
        const active = try dec.read(?geo.gates.Run);
        const orders = try dec.readBytes(128);
        try dec.finish();
        try s.book.validate();
        if (!s.clock.valid() or s.clock.hz != 15 or s.clock.tick > end or
            !s.driver.valid(leg.cells.len, van) or s.waited > s.clock.tick or
            s.departed != (s.clock.tick >= dispatch_at) or (s.arrived != null) != (s.driver.index == leg.cells.len)) return error.InvalidTrip;
        var result = Shift{ .a = a, .leg = leg, .state = s, .gate = try .init(a, leg.map, timing) };
        errdefer result.deinit();
        if (active) |run_state| try result.gate.restore(leg.map, &.{run_state});
        result.schedule = try Schedule.restore(a, orders, s.clock.tick + 1);
        return result;
    }
};

fn compare(a: Allocator, leg: v.Leg, early: bool, save_at: u64) !State {
    var original = try Shift.init(a, leg, early);
    defer original.deinit();
    try original.run(save_at);
    const bytes = try original.save();
    defer a.free(bytes);
    var replay = try Shift.restore(a, leg, bytes);
    defer replay.deinit();
    while (original.state.clock.tick < end) {
        try original.step();
        try replay.step();
        if (!std.meta.eql(original.state, replay.state) or
            !std.meta.eql(try original.motor(), try replay.motor())) return error.ReplayMismatch;
    }
    const expected = try original.save();
    defer a.free(expected);
    const actual = try replay.save();
    defer a.free(actual);
    if (!std.mem.eql(u8, expected, actual)) return error.ReplayMismatch;
    if (original.state.arrived == null or original.gate.runs().len != 0) return error.Unfinished;
    return original.state;
}

fn plan(map: *const geo.route.Map, search: *geo.route.Search) !v.Leg {
    const route = try search.findWith(map, from, to, .{ .gates = true }) orelse return error.Unreachable;
    return .{ .map = map, .cell_size = size, .cells = route.cells[1..], .gates = true };
}

// The freight contract ends at the yard. Park in the adjacent bay after
// payment, without affecting the route time, revenue or saved gate state.
fn park(driver: v.Driver) !void {
    const bay = geo.docking.Bay{
        .target = .{ .position = .{ .x = 61, .z = 24 }, .yaw = 0 },
        .straight = 4,
        .radius = 3,
    };
    const walls = [_]v.Barrier{
        .{ .a = .{ .x = 59, .z = 20 }, .b = .{ .x = 59, .z = 27 } },
        .{ .a = .{ .x = 63, .z = 20 }, .b = .{ .x = 63, .z = 27 } },
    };
    var path = try bay.approach(.{ .position = driver.position, .yaw = driver.yaw }, van.body, &walls) orelse return error.NoParking;
    while (true) switch (try path.advance(0.2, van.body, &walls)) {
        .moving => continue,
        .blocked => return error.BlockedBay,
        .arrived => break,
    };
    if (path.current().position.minus(bay.target.position).length() > 1e-6 or @abs(path.current().yaw) > 1e-6) return error.MissedBay;
}

pub fn main(init: std.process.Init) !void {
    var map = try yard(init.gpa);
    defer map.deinit();
    var search = geo.route.Search{ .allocator = init.gpa };
    defer search.deinit();
    const leg = try plan(&map, &search);
    for ([_]bool{ false, true }) |early| {
        const s = try compare(init.gpa, leg, early, if (early) 16 else 100);
        try park(s.driver);
        std.debug.print("{s} | waited {d} ticks | arrived {d} | profit ${d} | cash ${d}\n", .{
            if (early) "Booked" else "Sensor", s.waited, s.arrived.?, s.book.lifetime.report().profit, s.book.balance.cash,
        });
    }
    std.debug.print("Both deliveries replayed byte for byte through tick {d}.\n", .{end});
}

const t = std.testing;

test "both leaves share a motor, and restoring a pending dispatch preserves its payment" {
    var map = try yard(t.allocator);
    defer map.deinit();
    var search = geo.route.Search{ .allocator = t.allocator };
    defer search.deinit();
    try t.expect(try search.find(&map, from, to) == null);
    const leg = try plan(&map, &search);
    var shift = try Shift.init(t.allocator, leg, true);
    defer shift.deinit();
    try shift.run(16);
    try t.expectEqual(2, (try shift.motor()).?.count);
    const fraction = try shift.gate.fraction(&map, left, left + 1);
    try t.expect(fraction > 0 and fraction < 1);
    try t.expectEqual(fraction, try shift.gate.fraction(&map, left + width, left + width + 1));
    try t.expectEqual(26, shift.state.book.balance.cash);
    const bytes = try shift.save();
    defer t.allocator.free(bytes);
    var restored = try Shift.restore(t.allocator, leg, bytes);
    defer restored.deinit();
    try t.expectEqual(Order.dispatch, restored.schedule.front().?.action);
    try restored.run(dispatch_at);
    try t.expectEqual(0, restored.schedule.count());
    try t.expectEqual(18, restored.state.book.balance.cash);
    bytes[bytes.len - 1] ^= 1;
    try t.expectError(error.BadChecksum, Shift.restore(t.allocator, leg, bytes));
}

test "a stopped van resumes, clears the gate and collects the freight fee once" {
    var map = try yard(t.allocator);
    defer map.deinit();
    var search = geo.route.Search{ .allocator = t.allocator };
    defer search.deinit();
    const leg = try plan(&map, &search);
    const normal = try compare(t.allocator, leg, false, 100);
    try t.expectEqual(19, normal.waited);
    try t.expectEqual(191, normal.arrived.?);
    try t.expectEqual(47, normal.book.lifetime.report().profit);
    try t.expectEqual(0, normal.book.lifetime.get(.bonus));
    const booked = try compare(t.allocator, leg, true, 16);
    try t.expectEqual(0, booked.waited);
    try park(booked.driver);
    try t.expectEqual(147, booked.arrived.?);
    try t.expectEqual(20, booked.book.lifetime.get(.bonus));
    try t.expectEqual(16, booked.book.balance.cash - normal.book.balance.cash);
    for ([_]u64{ 0, 25, 89, 147, 230 }) |checkpoint| {
        const again = try compare(t.allocator, leg, true, checkpoint);
        try t.expectEqualDeep(booked, again);
        try t.expectEqual(55, again.book.lifetime.get(.delivery));
        try t.expectEqual(1, again.book.historyLen());
    }
}
