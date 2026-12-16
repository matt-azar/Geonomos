//! Compare one sawyer with two while keeping demand and freight identical.
//! The mill and shop each have room for eight planks. The only wagon
//! carries four planks at a time and returns after six ticks.
const std = @import("std");
const geo = @import("geonomos");
const t = std.testing;

const mill = 0;
const shop = 1;
const Book = geo.inventory.Book(enum { logs, planks, workers, cash }, 2, 3);
const Ticket = geo.inventory.Ticket;
const State = struct {
    book: Book,
    wagon: ?Ticket = null,
    batches: u32 = 0,
    sold: u32 = 0,
    missed: u32 = 0,
};
const Mill = geo.World(State, struct {}, Ticket, .{ .name = "MILL".*, .version = 1 });
const limits = geo.snapshot.Limits{ .bytes = 4096, .slots = 0, .events = 3 };
const mill_capacity = Book.Capacity{ .workers = 2, .planks = 8 };
const shop_capacity = Book.Capacity{ .planks = 8 };
const recipe = Book.Order{
    .site = mill,
    .take = .{ .logs = 2, .workers = 1, .cash = 3 },
    .give = .{ .planks = 4, .workers = 1 },
};
const freight = Book.Order.transfer(mill, shop, .{ .planks = 4 });
const sale = Book.Order{ .site = shop, .destination = mill, .take = .{ .planks = 1 }, .give = .{ .cash = 6 } };

fn open(a: std.mem.Allocator, hire: bool) !Mill {
    var book = try Book.init(.{
        .{ .stock = .{ .logs = 120, .workers = 1, .cash = 200 }, .capacity = mill_capacity },
        .{ .capacity = shop_capacity },
    });
    if (hire) try book.execute(.{ .site = mill, .take = .{ .cash = 85 }, .give = .{ .workers = 1 } });
    return Mill.init(a, 1, 73, .{ .book = book });
}

// Stage the reservation by value. Failure to schedule a delivery cannot
// strand its inputs, its destination's capacity or even a ticket number.
fn start(w: *Mill, order: Book.Order, duration: u64) !Ticket {
    var candidate = w.state.book;
    const ticket = try candidate.reserve(order);
    _ = try w.scheduleAfter(duration, ticket);
    w.state.book = candidate;
    return ticket;
}

fn step(w: *Mill) !void {
    const tick = try w.clock.step();
    const state = &w.state;
    const book = &state.book;
    while (w.popDue()) |event| {
        const order = try book.complete(event.value);
        if (std.meta.eql(order, recipe)) {
            state.batches += 1;
        } else {
            state.wagon = null;
        }
    }

    // Demand depends only on the seed and tick. A lost sale cannot change
    // the next customer's order or the comparison between staffing levels.
    if (tick % 2 == 0) {
        var stream = geo.rng.at(w.seed, shop, tick, 1);
        const wanted = 1 + @as(usize, @intFromBool(stream.below(5) == 0));
        for (0..wanted) |_| {
            book.execute(sale) catch |err| switch (err) {
                error.OutOfStock => {
                    state.missed += 1;
                    continue;
                },
                else => return err,
            };
            state.sold += 1;
        }
    }
    if (state.wagon == null and try book.shortfall(freight) == null) {
        state.wagon = try start(w, freight, 6);
    }
    while (try book.shortfall(recipe) == null) {
        _ = try start(w, recipe, 12);
    }
}

fn check(w: *const Mill) !void {
    const s = &w.state;
    const book = &s.book;
    try book.validate();
    // There is one order of one or two planks every other tick. Bounding
    // the horizon by the counter width also keeps future sales safe.
    if (w.seed != 73 or w.clock.hz != 1 or w.clock.tick > std.math.maxInt(u32)) return error.InvalidMill;
    const demand = @as(u64, s.sold) + s.missed;
    if (demand < w.clock.tick / 2 or demand > w.clock.tick / 2 * 2) return error.InvalidDemand;
    const here = (try book.balance(mill)).stock;
    const there = (try book.balance(shop)).stock;
    if (!std.meta.eql(book.stores[mill].capacity, mill_capacity) or
        !std.meta.eql(book.stores[shop].capacity, shop_capacity) or
        there.cash != 0 or there.workers != 0 or there.logs != 0) return error.InvalidMill;
    if (here.workers != 1 and here.workers != 2) return error.InvalidMill;
    if (@as(u64, s.batches) * 2 + @as(u128, here.logs) != 120 or
        @as(u64, s.batches) * 4 != @as(u128, here.planks) + there.planks + s.sold) return error.MissingStock;
    const expense = @as(u64, s.batches) * 3 + @as(u64, if (here.workers == 2) 85 else 0);
    if (@as(u128, here.cash) + expense != 200 + @as(u64, s.sold) * 6) return error.InvalidCash;

    // Every open ticket has exactly one future completion event.
    if (book.count() != w.queue.count()) return error.MissingEvent;
    const delivered = s.sold + there.planks;
    if (delivered % 4 != 0) return error.MissingStock;
    const finished = s.batches + delivered / 4;
    if (w.queue.next_serial != finished + book.count()) return error.InvalidEvent;
    var reused: u64 = 0;
    for (book.slots) |slot| {
        if (slot.generation == 0) return error.InvalidTicket;
        reused += slot.generation - 1;
    }
    if (reused != finished) return error.InvalidTicket;
    var seen: [3]bool = @splat(false);
    var wagon: ?Ticket = null;
    for (w.queue.pending()) |event| {
        const ticket = event.value;
        const order = book.lookup(ticket) orelse return error.UnknownTicket;
        if (seen[ticket.slot] or event.tick <= w.clock.tick) return error.InvalidEvent;
        seen[ticket.slot] = true;
        const remaining = event.tick - w.clock.tick;
        if (std.meta.eql(order, freight)) {
            if (wagon != null or remaining > 6) return error.InvalidWagon;
            wagon = ticket;
        } else if (!std.meta.eql(order, recipe) or remaining > 12) return error.InvalidRecipe;
    }
    if (!std.meta.eql(wagon, s.wagon)) return error.InvalidWagon;
}

fn restore(a: std.mem.Allocator, data: []const u8) !Mill {
    var w = try Mill.load(a, data, limits);
    errdefer w.deinit();
    try check(&w);
    return w;
}

fn advance(w: *Mill, to: u64) !void {
    if (to > std.math.maxInt(u32)) return error.TimeLimit;
    while (w.clock.tick < to) try step(w);
    try check(w);
}

pub fn main(init: std.process.Init) !void {
    for ([_]bool{ false, true }) |hire| {
        var w = try open(init.gpa, hire);
        defer w.deinit();
        for ([_]u64{ 60, 240 }) |tick| {
            try advance(&w, tick);
            const stock = (try w.state.book.balance(mill)).stock;
            std.debug.print("Tick {d} | workers {d} | planks sold {d} | missed sales {d} | cash ${d}\n", .{
                tick, stock.workers, w.state.sold, w.state.missed, stock.cash,
            });
        }
    }
}

test "in-flight deliveries and running saws survive a checkpoint exactly" {
    const a = t.allocator;
    var w = try open(a, true);
    defer w.deinit();
    try advance(&w, 20);
    try t.expect(w.state.wagon != null);
    try t.expectEqual(2, w.state.book.count());
    try t.expectEqual(1, (try w.state.book.balance(mill)).available.workers);
    const data = try w.save(a, limits);
    defer a.free(data);
    var restored = try restore(a, data);
    defer restored.deinit();
    try advance(&w, 240);
    try advance(&restored, 240);
    const expected = try w.save(a, limits);
    defer a.free(expected);
    const actual = try restored.save(a, limits);
    defer a.free(actual);
    try t.expectEqualSlices(u8, expected, actual);
}

test "a failed event submission cannot spend stock or leave a reservation" {
    var w = try open(t.allocator, false);
    defer w.deinit();
    const before = w.state.book;
    w.queue.allocator = .failing;
    defer w.queue.allocator = t.allocator;
    try t.expectError(error.OutOfMemory, start(&w, recipe, 12));
    try t.expectEqualDeep(before, w.state.book);
    try t.expectEqual(0, w.queue.count());
}

test "identical purchase demand gives an early hiring cost and a later return" {
    var one = try open(t.allocator, false);
    defer one.deinit();
    var two = try open(t.allocator, true);
    defer two.deinit();
    for (1..241) |tick| {
        try advance(&one, tick);
        try advance(&two, tick);
        try t.expectEqual(one.state.sold + one.state.missed, two.state.sold + two.state.missed);
        if (tick == 60) {
            try t.expectEqual(278, (try one.state.book.balance(mill)).stock.cash);
            try t.expectEqual(211, (try two.state.book.balance(mill)).stock.cash);
        }
    }
    try t.expectEqual(76, one.state.sold);
    try t.expectEqual(100, two.state.sold);
    try t.expectEqual(599, (try one.state.book.balance(mill)).stock.cash);
    try t.expectEqual(637, (try two.state.book.balance(mill)).stock.cash);
}

test "a valid stock book still needs its host's completion events" {
    var w = try open(t.allocator, true);
    defer w.deinit();
    try advance(&w, 20);
    _ = w.queue.cancel(w.queue.peek().?.serial);
    try w.state.book.validate();
    try t.expectError(error.MissingEvent, check(&w));
    const data = try w.save(t.allocator, limits);
    defer t.allocator.free(data);
    try t.expectError(error.MissingEvent, restore(t.allocator, data));
}

test "reject impossible balances, exhausted tickets and demand even with a valid checksum" {
    var w = try open(t.allocator, true);
    defer w.deinit();
    try advance(&w, 20);
    const previous = w.state;
    w.state.book.stores[shop].stock.workers = 1;
    try t.expectError(error.InvalidMill, check(&w));
    w.state = previous;
    w.state.book.slots[2].generation = std.math.maxInt(u32);
    try t.expectError(error.InvalidTicket, check(&w));
    w.state = previous;
    w.state.missed = std.math.maxInt(u32);
    const data = try w.save(t.allocator, limits);
    defer t.allocator.free(data);
    try t.expectError(error.InvalidDemand, restore(t.allocator, data));
    w.state = previous;
    try t.expectError(error.TimeLimit, advance(&w, @as(u64, 1) << 32));
    try t.expectEqual(20, w.clock.tick);
}
