//! Deterministic queues for grouped, timed services. The game owns the
//! customer's wallet, prices and the effects of completing each service.
//! One queue models one provider. All times are absolute simulation ticks.
const std = @import("std");

pub const Ticket = u64;
pub const Wallet = struct { customer: u64, cash: u64 };

pub const Request = struct {
    ticket: Ticket,
    customer: u64,
    size: u8,
    joined: u64,
    deadline: u64,

    fn before(a: Request, b: Request) bool {
        return if (a.joined == b.joined) a.customer < b.customer else a.joined < b.joined;
    }

    fn all(self: Request) u64 {
        return @as(u64, std.math.maxInt(u64)) >> @intCast(64 - self.size);
    }
};

pub const Terms = struct {
    ticks: u64,
    /// Null selects the full group. Bit zero is the first member.
    served: ?u64 = null,
};

pub const Payment = struct { amount: u64, before: u64, after: u64 };
pub const Session = struct {
    started: u64,
    due: u64,
    served: u64,
    payment: ?Payment,
};

pub const Record = struct {
    request: Request,
    session: ?Session = null,

    fn due(self: Record) u64 {
        return if (self.session) |s| s.due else self.request.deadline;
    }

    fn earlier(_: void, a: Record, b: Record) bool {
        const x = a.due();
        const y = b.due();
        return if (x == y) a.request.customer < b.request.customer else x < y;
    }
};

pub const Progress = struct {
    waiting: bool,
    elapsed: u64,
    remaining: u64,
};

pub const Load = struct {
    waiting: u32 = 0,
    occupied: u32 = 0,
    groups_in_service: u32 = 0,
};

/// Capacity bounds all waiting and admitted groups together. Seats bound
/// simultaneous occupancy in people, including companions.
pub fn Queue(comptime capacity: usize) type {
    if (capacity == 0 or capacity > 65535) @compileError("choose 1 through 65535 group slots");
    return struct {
        const Self = @This();

        seats: u32,
        now: u64 = 0,
        peak_waiting: u32 = 0,
        next_ticket: Ticket = 1,
        eligible: ?Ticket = null,
        slots: [capacity]?Record = @splat(null),

        pub fn init(seats: u32) !Self {
            if (seats == 0) return error.InvalidCapacity;
            return .{ .seats = seats };
        }

        fn index(self: *const Self, ticket: Ticket) ?usize {
            for (&self.slots, 0..) |*slot, i| {
                if (slot.*) |*r| if (r.request.ticket == ticket) return i;
            }
            return null;
        }

        pub fn lookup(self: *const Self, ticket: Ticket) ?Record {
            return self.slots[self.index(ticket) orelse return null];
        }

        pub fn progress(self: *const Self, ticket: Ticket) ?Progress {
            const r = self.lookup(ticket) orelse return null;
            const since = if (r.session) |s| s.started else r.request.joined;
            return .{ .waiting = r.session == null, .elapsed = self.now - since, .remaining = r.due() - self.now };
        }

        pub fn load(self: *const Self) Load {
            var result = Load{};
            for (&self.slots) |*slot| {
                const row = slot.* orelse continue;
                if (row.session == null) {
                    result.waiting += row.request.size;
                } else {
                    result.occupied += row.request.size;
                    result.groups_in_service += 1;
                }
            }
            return result;
        }

        /// Customers need a stable ID unique among live groups here.
        /// Each admission attempt uses a fresh, queue-local ticket.
        pub fn join(self: *Self, customer: u64, size: u8, patience: u64) !Ticket {
            if (size == 0 or size > 64 or size > self.seats) return error.InvalidSize;
            if (patience == 0) return error.InvalidPatience;
            const deadline = try std.math.add(u64, self.now, patience);
            const ticket = self.next_ticket;
            const next = try std.math.add(u64, ticket, 1);
            var free: ?usize = null;
            var waiting: u32 = size;
            for (&self.slots, 0..) |*slot, i| {
                const row = slot.* orelse {
                    if (free == null) free = i;
                    continue;
                };
                if (row.request.customer == customer) return error.DuplicateCustomer;
                if (row.session == null) waiting += row.request.size;
            }
            self.slots[free orelse return error.QueueFull] = .{ .request = .{
                .ticket = ticket,
                .customer = customer,
                .size = size,
                .joined = self.now,
                .deadline = deadline,
            } };
            self.next_ticket = next;
            self.peak_waiting = @max(self.peak_waiting, waiting);
            return ticket;
        }

        /// A refusal, detour or closure can cancel a waiting group. A
        /// service already started always completes, including when free.
        pub fn cancel(self: *Self, ticket: Ticket) !Request {
            const i = self.index(ticket) orelse return error.StaleTicket;
            const row = self.slots[i].?;
            if (row.session != null) return error.InService;
            if (self.eligible == ticket) self.eligible = null;
            self.slots[i] = null;
            return row.request;
        }

        /// Take one decision snapshot per tick. A group that times out at
        /// this tick still held its place at the start of the tick. Likewise
        /// seats released this tick become available on the next tick.
        /// Completed records carry their session. Expired records do not.
        /// Drain and apply these results before saving the game.
        pub fn advance(self: *Self, tick: u64, output: []Record) ![]const Record {
            if (tick < self.now) return error.TimeReversed;
            if (tick == self.now) return output[0..0];
            var count: usize = 0;
            var first: ?Request = null;
            var occupied: u32 = 0;
            for (&self.slots) |*slot| {
                const row = slot.* orelse continue;
                const due = row.due();
                if (due <= tick) count += 1;
                if (due < tick) continue;
                if (row.session != null) {
                    occupied += row.request.size;
                } else if (first == null or row.request.before(first.?)) {
                    first = row.request;
                }
            }
            if (count > output.len) return error.BufferTooSmall;
            self.now = tick;
            self.eligible = null;
            if (first) |head| {
                if (head.deadline > tick and head.size <= self.seats - occupied)
                    self.eligible = head.ticket;
            }

            if (count == 0) return output[0..0];
            var n: usize = 0;
            for (&self.slots) |*slot| {
                const row = slot.* orelse continue;
                if (row.due() > tick) continue;
                output[n] = row;
                n += 1;
                slot.* = null;
            }
            std.mem.sortUnstable(Record, output[0..n], {}, Record.earlier);
            return output[0..n];
        }

        /// Only the earliest waiting group may enter. Same-tick arrivals
        /// break ties by customer ID, independent of storage slots.
        pub fn ready(self: *const Self) ?Request {
            const ticket = self.eligible orelse return null;
            return self.lookup(ticket).?.request;
        }

        const Admission = struct { row: *Record, session: Session };

        fn begin(self: *Self, ticket: Ticket, terms: Terms) !Admission {
            const slot = self.index(ticket) orelse return error.StaleTicket;
            const row = &self.slots[slot].?;
            if (row.session != null) return error.InService;
            if (self.eligible != ticket) return error.NotReady;
            if (terms.ticks == 0) return error.InvalidDuration;
            const served = terms.served orelse row.request.all();
            if (served == 0 or served & ~row.request.all() != 0) return error.InvalidSelection;
            return .{ .row = row, .session = .{
                .started = self.now,
                .due = try std.math.add(u64, self.now, terms.ticks),
                .served = served,
                .payment = null,
            } };
        }

        fn commit(self: *Self, admission: Admission) void {
            admission.row.session = admission.session;
            self.eligible = null;
        }

        pub fn admitFree(self: *Self, ticket: Ticket, terms: Terms) !void {
            self.commit(try self.begin(ticket, terms));
        }

        /// Use a geo.finance.Ledger and one revenue or other_in account.
        /// The game supplies the price for all selected members together.
        /// No fallible work remains after the single ledger posting.
        pub fn admit(self: *Self, ticket: Ticket, terms: Terms, price: u64, wallet: *Wallet, ledger: anytype, account: anytype) !void {
            var admission = try self.begin(ticket, terms);
            if (wallet.customer != admission.row.request.customer) return error.WrongCustomer;
            if (price > wallet.cash) return error.InsufficientFunds;
            if (price != 0) {
                const lines = [_]@TypeOf(ledger.*).Line{.{ .account = account, .amount = price }};
                const result = try ledger.preview(&lines);
                if (result.debt != ledger.balance.debt or result.cash <= ledger.balance.cash) return error.InvalidAccount;
                admission.session.payment = .{ .amount = price, .before = wallet.cash, .after = wallet.cash - price };
                try ledger.post(&lines);
                wallet.cash -= price;
            }
            self.commit(admission);
        }

        /// Check a decoded queue before querying or advancing it. The host
        /// also verifies customer IDs and wallets against the same save.
        pub fn validate(self: *const Self) !void {
            if (self.seats == 0) return error.InvalidCapacity;
            if (self.next_ticket == 0) return error.InvalidTicket;
            const usage = self.load();
            if (usage.occupied > self.seats or usage.waiting > self.peak_waiting or
                self.peak_waiting > capacity * @min(self.seats, 64)) return error.InvalidLoad;
            var first: ?Request = null;
            for (&self.slots, 0..) |*slot, i| {
                const row = slot.* orelse continue;
                const r = row.request;
                if (r.ticket == 0 or r.ticket >= self.next_ticket) return error.InvalidTicket;
                if (r.size == 0 or r.size > 64 or r.size > self.seats) return error.InvalidSize;
                // Every live group entered the line. Occupancies may
                // overlap even when their waiting times did not.
                if (r.size > self.peak_waiting) return error.InvalidLoad;
                if (r.joined > self.now or r.deadline <= r.joined) return error.InvalidTime;
                if (row.session) |s| {
                    if (s.started <= r.joined or s.started >= r.deadline or s.started > self.now or s.due <= self.now)
                        return error.InvalidTime;
                    if (s.served == 0 or s.served & ~r.all() != 0) return error.InvalidSelection;
                    if (s.payment) |p| {
                        if (p.amount == 0 or p.amount > p.before or p.after != p.before - p.amount)
                            return error.InvalidPayment;
                    }
                    if (s.started == self.now and self.eligible != null) return error.InvalidOrder;
                } else {
                    if (r.deadline <= self.now) return error.InvalidTime;
                    if (first == null or r.before(first.?)) first = r;
                }
                for (self.slots[0..i]) |other_slot| {
                    const other = other_slot orelse continue;
                    const q = other.request;
                    if (q.customer == r.customer) return error.DuplicateCustomer;
                    if (q.ticket == r.ticket) return error.InvalidTicket;
                    if (q.joined != r.joined and (q.joined < r.joined) != (q.ticket < r.ticket)) return error.InvalidOrder;
                    const earlier, const later = if (r.before(q)) .{ row, other } else .{ other, row };
                    if (later.session) |b| {
                        const a = earlier.session orelse return error.InvalidOrder;
                        if (a.started >= b.started) return error.InvalidOrder;
                    }
                }
            }
            if (self.eligible) |ticket| {
                const head = first orelse return error.InvalidOrder;
                if (head.ticket != ticket or head.joined == self.now or head.size > self.seats - usage.occupied)
                    return error.InvalidOrder;
            }
        }
    };
}

const t = std.testing;
const finance = @import("finance.zig");
const Counter = finance.Ledger(enum { purchases, charges, loans }, .{
    .purchases = .revenue,
    .charges = .expense,
    .loans = .borrowing,
}, 2);

test "oldest group first, stable ties after slot reuse and no same-tick readmission" {
    var q = try Queue(4).init(4);
    const stale = try q.join(91, 1, 3);
    const first = try q.join(51, 3, 12);
    _ = try q.cancel(stale);
    const at_front = try q.join(50, 2, 12);
    try t.expectError(error.StaleTicket, q.cancel(stale));
    try t.expectError(error.DuplicateCustomer, q.join(50, 1, 1));
    try t.expectError(error.NotReady, q.admitFree(at_front, .{ .ticks = 2 }));
    var out: [4]Record = undefined;
    _ = try q.advance(1, &out);
    try t.expectEqual(at_front, q.ready().?.ticket);
    try t.expectError(error.NotReady, q.admitFree(first, .{ .ticks = 2 }));
    try q.admitFree(at_front, .{ .ticks = 2, .served = 1 });
    try t.expectEqual(2, q.load().occupied);
    try t.expectEqual(5, q.peak_waiting);
    const late = try q.join(1, 1, 12);
    _ = try q.advance(2, &out);
    // One person would fit but cannot pass the group of three.
    try t.expect(q.ready() == null);
    try t.expectError(error.NotReady, q.admitFree(late, .{ .ticks = 2 }));
    const done = try q.advance(3, &out);
    try t.expectEqual(1, done.len);
    try t.expectEqual(at_front, done[0].request.ticket);
    try t.expectEqual(1, done[0].session.?.served);
    try t.expect(q.ready() == null);
    _ = try q.advance(4, &out);
    try t.expectEqual(first, q.ready().?.ticket);
    _ = try q.cancel(first);
    try t.expect(q.ready() == null);
    _ = try q.advance(5, &out);
    try t.expectEqual(late, q.ready().?.ticket);
    try q.validate();
}

test "patience expires before admission and output exhaustion never loses events" {
    var q = try Queue(5).init(4);
    const a = try q.join(35, 2, 2);
    const b = try q.join(10, 2, 2);
    const c = try q.join(50, 2, 8);
    var out: [5]Record = undefined;
    _ = try q.advance(1, &out);
    try t.expectEqual(b, q.ready().?.ticket);
    const saved = q;
    try t.expectError(error.BufferTooSmall, q.advance(2, out[0..1]));
    try t.expectEqualDeep(saved, q);
    const expired = try q.advance(2, &out);
    try t.expectEqual(2, expired.len);
    try t.expectEqual(b, expired[0].request.ticket);
    try t.expectEqual(a, expired[1].request.ticket);
    try t.expect(expired[0].session == null and expired[1].session == null);
    try t.expectError(error.StaleTicket, q.admitFree(b, .{ .ticks = 1 }));
    try t.expectEqual(0, (try q.advance(2, &out)).len);
    try t.expect(q.ready() == null);
    _ = try q.advance(3, &out);
    try t.expectEqual(c, q.ready().?.ticket);
    try t.expectEqual(Progress{ .waiting = true, .elapsed = 3, .remaining = 5 }, q.progress(c).?);
    try t.expectError(error.TimeReversed, q.advance(2, &out));
    try q.validate();
}

test "wallet, revenue and seat allocation commit together or stay unchanged" {
    var q = try Queue(3).init(5);
    var out: [3]Record = undefined;
    var ledger = try Counter.init(.{ .account_limit = 10, .credit_limit = 10 });
    var wallet = Wallet{ .customer = 2, .cash = 12 };
    const ticket = try q.join(2, 3, 10);
    _ = try q.advance(1, &out);
    const prior = q;
    const balances = ledger;
    const terms = Terms{ .ticks = 5, .served = 0b101 };
    try t.expectError(error.InvalidSelection, q.admit(ticket, .{ .ticks = 2, .served = 8 }, 8, &wallet, &ledger, .purchases));
    try t.expectError(error.InvalidSelection, q.admitFree(ticket, .{ .ticks = 2, .served = 0 }));
    try t.expectError(error.InvalidDuration, q.admitFree(ticket, .{ .ticks = 0 }));
    var other = Wallet{ .customer = 3, .cash = 10 };
    try t.expectError(error.WrongCustomer, q.admit(ticket, terms, 8, &other, &ledger, .purchases));
    try t.expectError(error.InsufficientFunds, q.admit(ticket, terms, 13, &wallet, &ledger, .purchases));
    try t.expectError(error.AccountLimit, q.admit(ticket, terms, 11, &wallet, &ledger, .purchases));
    try t.expectError(error.InvalidAccount, q.admit(ticket, terms, 5, &wallet, &ledger, .loans));
    try t.expectEqualDeep(prior, q);
    try t.expectEqualDeep(balances, ledger);
    try t.expectEqual(12, wallet.cash);

    try q.admit(ticket, terms, 8, &wallet, &ledger, .purchases);
    try t.expectError(error.InService, q.cancel(ticket));
    try t.expectError(error.InService, q.admit(ticket, terms, 8, &wallet, &ledger, .purchases));
    try t.expectEqual(4, wallet.cash);
    try t.expectEqual(8, ledger.current.get(.purchases));
    try t.expectEqual(3, q.load().occupied);
    try t.expectEqual(Payment{ .before = 12, .after = 4, .amount = 8 }, q.lookup(ticket).?.session.?.payment.?);
    try q.validate();
    try ledger.validate();
}

test "a checkpoint after payment completes the selected members exactly once" {
    const snapshot = @import("snapshot.zig");
    const schema = snapshot.Schema{ .name = "LINE".*, .version = 1 };
    const State = struct { q: Queue(3), book: Counter, wallet: Wallet };
    var game = State{
        .q = try .init(4),
        .book = try .init(.{}),
        .wallet = .{ .customer = 44, .cash = 200 },
    };
    const ticket = try game.q.join(44, 4, 2);
    var out: [3]Record = undefined;
    _ = try game.q.advance(1, &out);
    try game.q.admit(ticket, .{ .ticks = 8, .served = 0b1101 }, 60, &game.wallet, &game.book, .purchases);
    _ = try game.q.advance(5, &out);
    try t.expectEqual(Progress{ .waiting = false, .elapsed = 4, .remaining = 4 }, game.q.progress(ticket).?);
    var encoder = try snapshot.Encoder.init(t.allocator, schema, 2048);
    defer encoder.deinit();
    try encoder.write(game);
    const data = try encoder.finish();
    defer t.allocator.free(data);
    var decoder = try snapshot.Decoder.init(data, schema, 2048);
    var resumed = try decoder.read(State);
    try decoder.finish();
    try resumed.q.validate();
    try resumed.book.validate();
    try t.expectError(error.InService, resumed.q.admitFree(ticket, .{ .ticks = 1 }));
    for ([_]*State{ &game, &resumed }) |state| {
        try t.expectEqual(0, (try state.q.advance(8, &out)).len);
        const done = try state.q.advance(9, &out);
        try t.expectEqual(1, done.len);
        try t.expectEqual(0b1101, done[0].session.?.served);
        try t.expectEqual(60, done[0].session.?.payment.?.amount);
        try t.expectEqual(0, (try state.q.advance(9, &out)).len);
        try t.expectEqual(0, (try state.q.advance(10, &out)).len);
        try t.expect(state.q.lookup(ticket) == null);
        try t.expectEqual(140, state.wallet.cash);
        try t.expectEqual(60, state.book.balance.cash);
    }
    try t.expectEqualDeep(game, resumed);
}

test "bad tickets, receipts, timing and forged queue order fail validation" {
    var q = try Queue(4).init(8);
    var out: [4]Record = undefined;
    var ledger = try Counter.init(.{});
    var wallet = Wallet{ .customer = 20, .cash = 50 };
    const ticket = try q.join(20, 3, 9);
    _ = try q.join(21, 4, 12);
    _ = try q.join(22, 1, 12);
    _ = try q.advance(1, &out);
    try q.admit(ticket, .{ .ticks = 5 }, 8, &wallet, &ledger, .purchases);
    _ = try q.advance(2, &out);
    try q.validate();
    var bad = q;
    bad.slots[0].?.session.?.payment.?.after += 1;
    try t.expectError(error.InvalidPayment, bad.validate());
    bad = q;
    bad.slots[0].?.session.?.served = 8;
    try t.expectError(error.InvalidSelection, bad.validate());
    bad = q;
    bad.slots[0].?.session.?.due = q.now;
    try t.expectError(error.InvalidTime, bad.validate());
    bad = q;
    bad.slots[1].?.request.ticket = ticket;
    try t.expectError(error.InvalidTicket, bad.validate());
    bad = q;
    bad.slots[1].?.request.customer = 20;
    try t.expectError(error.DuplicateCustomer, bad.validate());
    bad = q;
    bad.eligible = q.slots[2].?.request.ticket;
    try t.expectError(error.InvalidOrder, bad.validate());
    bad = q;
    bad.slots[2].?.request.customer = 1;
    try t.expectError(error.InvalidOrder, bad.validate());
    bad = q;
    bad.seats = 2;
    try t.expectError(error.InvalidLoad, bad.validate());
}

test "clock exhaustion and group limits are checked before admission" {
    const max = std.math.maxInt(u64);
    var q = try Queue(1).init(64);
    var out: [1]Record = undefined;
    try t.expectError(error.InvalidSize, q.join(34, 0, 5));
    try t.expectError(error.InvalidSize, q.join(34, 65, 5));
    try t.expectError(error.InvalidPatience, q.join(34, 1, 0));
    _ = try q.advance(max - 3, &out);
    try t.expectError(error.Overflow, q.join(34, 1, 4));
    const ticket = try q.join(34, 64, 3);
    try t.expectError(error.QueueFull, q.join(35, 1, 2));
    _ = try q.advance(max - 2, &out);
    try t.expectError(error.Overflow, q.admitFree(ticket, .{ .ticks = 3 }));
    try q.admitFree(ticket, .{ .ticks = 2 });
    try q.validate();
    const done = try q.advance(max, &out);
    try t.expectEqual(max, done[0].session.?.served);
}

test "concurrent services release their parties once in deadline and customer order" {
    var q = try Queue(5).init(6);
    var out: [5]Record = undefined;
    const a = try q.join(30, 1, 10);
    _ = try q.advance(1, &out);
    try q.admitFree(a, .{ .ticks = 7 });
    const b = try q.join(20, 3, 10);
    _ = try q.advance(2, &out);
    try q.admitFree(b, .{ .ticks = 6 });
    const c = try q.join(40, 2, 10);
    _ = try q.advance(3, &out);
    try q.admitFree(c, .{ .ticks = 3 });
    const d = try q.join(42, 2, 2);
    try q.validate();
    try t.expectEqual(6, q.load().occupied);
    try t.expectEqual(3, q.load().groups_in_service);
    const done = try q.advance(10, &out);
    try t.expectEqual(4, done.len);
    for (done, [_]Ticket{ d, c, b, a }) |row, expected| try t.expectEqual(expected, row.request.ticket);
    try t.expect(done[0].session == null);
    try t.expectEqual(Load{}, q.load());
    try t.expectEqual(0, (try q.advance(11, &out)).len);
    try q.validate();
}

test "the waiting peak must cover admitted groups even when the line is empty" {
    var q = try Queue(2).init(6);
    var out: [2]Record = undefined;
    const first = try q.join(1, 4, 9);
    _ = try q.advance(1, &out);
    try q.admitFree(first, .{ .ticks = 8 });
    try t.expectEqual(0, q.load().waiting);
    try q.validate();
    var bad = q;
    bad.peak_waiting = 0;
    try t.expectError(error.InvalidLoad, bad.validate());
    bad.peak_waiting = 3;
    try t.expectError(error.InvalidLoad, bad.validate());

    // These groups waited at different times, so the peak may be
    // smaller than their combined occupancy.
    const next = try q.join(2, 2, 9);
    _ = try q.advance(2, &out);
    try q.admitFree(next, .{ .ticks = 8 });
    try t.expectEqual(4, q.peak_waiting);
    try t.expectEqual(6, q.load().occupied);
    try q.validate();
}
