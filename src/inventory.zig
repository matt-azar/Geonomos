//! Atomic stock movements and bounded work in progress. A reservation
//! protects both its inputs and the space needed to receive its outputs.
//! The host decides recipes, prices, working hours and who gets priority.
const std = @import("std");
const t = std.testing;

pub const Ticket = struct { slot: u16, generation: u32 };

/// A fixed-size, snapshot-safe book for a set of cooperating stores.
/// Quantities are unsigned integer units. Use minor units for currency.
pub fn Book(comptime Item: type, comptime sites: usize, comptime max_pending: usize) type {
    if (sites == 0 or sites > 65536 or max_pending > 65536) @compileError("inventory indices must fit in u16");
    const names = @typeInfo(Item).@"enum".field_names;
    if (names.len == 0) @compileError("declare at least one kind of stock");
    return struct {
        const Self = @This();
        pub const Goods = std.enums.EnumFieldStruct(Item, u64, 0);
        pub const Capacity = std.enums.EnumFieldStruct(Item, u64, std.math.maxInt(u64));
        pub const Store = struct { stock: Goods = .{}, capacity: Capacity = .{} };
        pub const Order = struct {
            /// Inputs are held here. Outputs go to the same site unless a
            /// separate destination is supplied.
            site: u16,
            destination: ?u16 = null,
            take: Goods = .{},
            give: Goods = .{},

            pub fn transfer(from: u16, to: u16, goods: Goods) Order {
                return .{ .site = from, .destination = to, .take = goods, .give = goods };
            }

            fn target(order: Order) u16 {
                return order.destination orelse order.site;
            }

            /// A same-site transaction can reuse the space its own inputs
            /// release. It may never rely on another job completing first.
            fn space(order: Order, comptime name: []const u8) u64 {
                const produced = @field(order.give, name);
                return if (order.site == order.target()) produced -| @field(order.take, name) else produced;
            }
        };
        pub const Shortfall = struct {
            site: u16,
            item: Item,
            reason: enum { stock, capacity },
            missing: u64,
        };
        pub const Balance = struct {
            stock: Goods,
            available: Goods,
            room: Goods,
        };

        const Claims = struct { inputs: Goods = .{}, space: Goods = .{} };
        const Slot = struct { generation: u32 = 1, order: ?Order = null };

        stores: [sites]Store,
        claims: [sites]Claims = @splat(.{}),
        slots: [max_pending]Slot = @splat(.{}),

        pub fn init(stores: [sites]Store) !Self {
            const result: Self = .{ .stores = stores };
            try result.validate();
            return result;
        }

        pub fn balance(self: *const Self, site: u16) !Balance {
            if (site >= sites) return error.InvalidSite;
            const bin = &self.stores[site];
            const held = &self.claims[site];
            var b = Balance{ .stock = bin.stock, .available = .{}, .room = .{} };
            inline for (names) |name| {
                const n = @field(bin.stock, name);
                @field(b.available, name) = n - @field(held.inputs, name);
                @field(b.room, name) = @field(bin.capacity, name) - n - @field(held.space, name);
            }
            return b;
        }

        pub fn setCapacity(self: *Self, site: u16, capacity: Capacity) !void {
            if (site >= sites) return error.InvalidSite;
            inline for (names) |name| {
                const needed = @field(self.stores[site].stock, name) + @field(self.claims[site].space, name);
                if (@field(capacity, name) < needed) return error.NoRoom;
            }
            self.stores[site].capacity = capacity;
        }

        fn check(order: Order) !void {
            if (order.site >= sites or order.target() >= sites) return error.InvalidSite;
            inline for (names) |name| {
                if (@field(order.take, name) != 0 or @field(order.give, name) != 0) return;
            }
            return error.EmptyOrder;
        }

        /// Identify a shortage without modifying any account. Inputs take
        /// precedence, followed by output space, each in declaration order.
        pub fn shortfall(self: *const Self, order: Order) !?Shortfall {
            try check(order);
            const from = order.site;
            const to = order.target();
            inline for (names) |name| {
                const available = @field(self.stores[from].stock, name) - @field(self.claims[from].inputs, name);
                const need = @field(order.take, name);
                if (need > available) return .{
                    .site = from,
                    .item = @field(Item, name),
                    .reason = .stock,
                    .missing = need - available,
                };
            }
            inline for (names) |name| {
                const bin = &self.stores[to];
                const room = @field(bin.capacity, name) - @field(bin.stock, name) - @field(self.claims[to].space, name);
                const need = order.space(name);
                if (need > room) return .{
                    .site = to,
                    .item = @field(Item, name),
                    .reason = .capacity,
                    .missing = need - room,
                };
            }
            return null;
        }

        fn require(self: *const Self, order: Order) !void {
            const problem = try self.shortfall(order) orelse return;
            return switch (problem.reason) {
                .stock => error.OutOfStock,
                .capacity => error.NoRoom,
            };
        }

        fn apply(self: *Self, order: Order) void {
            inline for (names) |name| {
                @field(self.stores[order.site].stock, name) -= @field(order.take, name);
                @field(self.stores[order.target()].stock, name) += @field(order.give, name);
            }
        }

        /// Immediate transactions respect all previously queued work.
        pub fn execute(self: *Self, order: Order) !void {
            try self.require(order);
            self.apply(order);
        }

        /// No stock moves until completion. The slot can later be reused
        /// without a stale event completing someone else's order.
        pub fn reserve(self: *Self, order: Order) !Ticket {
            try self.require(order);
            for (&self.slots, 0..) |*slot, index| {
                if (slot.order != null or slot.generation == 0) continue;
                inline for (names) |name| {
                    @field(self.claims[order.site].inputs, name) += @field(order.take, name);
                    @field(self.claims[order.target()].space, name) += order.space(name);
                }
                slot.order = order;
                return .{ .slot = @intCast(index), .generation = slot.generation };
            }
            return error.QueueFull;
        }

        pub fn count(self: *const Self) usize {
            var n: usize = 0;
            for (&self.slots) |*slot| n += @intFromBool(slot.order != null);
            return n;
        }

        pub fn lookup(self: *const Self, ticket: Ticket) ?Order {
            if (ticket.slot >= max_pending) return null;
            const slot = &self.slots[ticket.slot];
            if (ticket.generation == 0 or ticket.generation != slot.generation) return null;
            return slot.order;
        }

        /// Release a claim. A late delivery for this ticket will be rejected.
        pub fn cancel(self: *Self, ticket: Ticket) !Order {
            const order = self.lookup(ticket) orelse return error.StaleTicket;
            inline for (names) |name| {
                @field(self.claims[order.site].inputs, name) -= @field(order.take, name);
                @field(self.claims[order.target()].space, name) -= order.space(name);
            }
            const slot = &self.slots[ticket.slot];
            slot.order = null;
            slot.generation +%= 1;
            return order;
        }

        pub fn complete(self: *Self, ticket: Ticket) !Order {
            const order = try self.cancel(ticket);
            self.apply(order);
            return order;
        }

        /// Run after decoding and before reading balances. Recompute every
        /// claim from the live orders without trusting saved totals.
        pub fn validate(self: *const Self) !void {
            for (self.slots) |slot| {
                if (slot.order) |order| {
                    if (slot.generation == 0) return error.InvalidTicket;
                    try check(order);
                }
            }
            for (&self.stores, &self.claims, 0..) |*bin, *held, i| {
                inline for (names) |name| {
                    const stock = @field(bin.stock, name);
                    const capacity = @field(bin.capacity, name);
                    if (stock > capacity) return error.NoRoom;
                    var inputs: u64 = 0;
                    var space: u64 = 0;
                    for (&self.slots) |*slot| {
                        const order = slot.order orelse continue;
                        if (order.site == i) inputs = try std.math.add(u64, inputs, @field(order.take, name));
                        if (order.target() == i) space = try std.math.add(u64, space, order.space(name));
                    }
                    if (inputs > stock or space > capacity - stock or
                        inputs != @field(held.inputs, name) or space != @field(held.space, name)) return error.InvalidClaims;
                }
            }
        }
    };
}

const Timber = Book(enum(u8) { logs, planks, workers, cash }, 2, 3);

fn sawmill() !Timber {
    return Timber.init(.{
        .{ .stock = .{ .logs = 9, .planks = 4, .workers = 2, .cash = 50 }, .capacity = .{ .workers = 2, .planks = 8 } },
        .{ .capacity = .{ .planks = 5 } },
    });
}

test "supply and capacity are reserved together across sites without spending early" {
    var b = try sawmill();
    const order = Timber.Order.transfer(0, 1, .{ .planks = 4 });
    const ticket = try b.reserve(order);
    try t.expectEqual(4, (try b.balance(0)).stock.planks);
    try t.expectEqual(0, (try b.balance(0)).available.planks);
    try t.expectEqual(0, (try b.balance(1)).stock.planks);
    try t.expectEqual(1, (try b.balance(1)).room.planks);
    const before = b;
    try t.expectError(error.OutOfStock, b.execute(order));
    try t.expectError(error.NoRoom, b.execute(.{ .site = 1, .give = .{ .planks = 2 } }));
    try t.expectError(error.NoRoom, b.setCapacity(1, .{ .planks = 3 }));
    const issue = (try b.shortfall(.{ .site = 0, .take = .{ .planks = 2, .cash = 300 } })).?;
    try t.expectEqual(.planks, issue.item);
    try t.expectEqual(.stock, issue.reason);
    try t.expectEqual(2, issue.missing);
    try t.expectEqualDeep(before, b);
    try b.execute(.{ .site = 1, .give = .{ .planks = 1 } });
    try t.expectEqualDeep(order, try b.complete(ticket));
    try t.expectEqual(5, (try b.balance(1)).stock.planks);
    try t.expectEqual(0, (try b.balance(0)).stock.planks);
    try t.expectError(error.StaleTicket, b.complete(ticket));
    try b.validate();
}

test "same-site recipes may borrow equipment and reuse input space in any completion order" {
    const recipe = Timber.Order{
        .site = 0,
        .take = .{ .logs = 3, .cash = 4, .workers = 1 },
        .give = .{ .planks = 2, .workers = 1 },
    };
    var first = try sawmill();
    const a = try first.reserve(recipe);
    const b = try first.reserve(recipe);
    try t.expectEqual(0, (try first.balance(0)).available.workers);
    try t.expectError(error.OutOfStock, first.reserve(recipe));
    try first.execute(.{ .site = 0, .take = .{ .logs = 3, .cash = 42 } });
    try t.expectError(error.NoRoom, first.execute(.{ .site = 0, .give = .{ .planks = 1 } }));
    var second = first;
    _ = try first.complete(a);
    _ = try first.complete(b);
    _ = try second.complete(b);
    _ = try second.complete(a);
    try t.expectEqualDeep(first, second);
    const result = try first.balance(0);
    try t.expectEqual(0, result.stock.logs);
    try t.expectEqual(8, result.stock.planks);
    try t.expectEqual(2, result.available.workers);
    try t.expectEqual(0, result.stock.cash);
    try first.validate();
}

test "canceling and reusing a ticket cannot redirect a pending delivery" {
    var b = try sawmill();
    const shipment = Timber.Order.transfer(0, 1, .{ .planks = 1 });
    const stale = try b.reserve(shipment);
    _ = try b.cancel(stale);
    const alive = try b.reserve(shipment);
    try t.expectEqual(stale.slot, alive.slot);
    try t.expect(stale.generation != alive.generation);
    try t.expectError(error.StaleTicket, b.complete(stale));
    _ = try b.reserve(shipment);
    _ = try b.reserve(shipment);
    try t.expectError(error.QueueFull, b.reserve(shipment));
    try t.expectEqualDeep(shipment, try b.complete(alive));
    try t.expectError(error.InvalidSite, b.reserve(.{ .site = 2, .give = .{ .cash = 2 } }));
    try t.expectError(error.EmptyOrder, b.execute(.{ .site = 1 }));
    b.slots[0].generation = std.math.maxInt(u32);
    _ = try b.complete(try b.reserve(shipment));
    try t.expectError(error.QueueFull, b.reserve(.{ .site = 0, .take = .{ .cash = 1 } }));
    try b.validate();
}

test "decoded claims, site references, overflows and maximum quantities are checked" {
    const max = std.math.maxInt(u64);
    var b = try sawmill();
    try b.execute(.{ .site = 1, .give = .{ .cash = max } });
    try t.expectError(error.NoRoom, b.execute(.{ .site = 1, .give = .{ .cash = 1 } }));
    const order = Timber.Order.transfer(1, 0, .{ .cash = max - 50 });
    const hold = try b.reserve(order);
    try b.validate();
    var bad = b;
    bad.claims[1].inputs.cash -= 1;
    try t.expectError(error.InvalidClaims, bad.validate());
    bad = b;
    bad.slots[0].order.?.destination = 7;
    try t.expectError(error.InvalidSite, bad.validate());
    bad = b;
    bad.slots[0].generation = 0;
    try t.expectError(error.InvalidTicket, bad.validate());
    bad = b;
    bad.slots[1] = bad.slots[0];
    try t.expectError(error.Overflow, bad.validate());
    _ = try b.complete(hold);
    try t.expectEqual(max, (try b.balance(0)).stock.cash);
    try t.expectEqual(50, (try b.balance(1)).stock.cash);
    try b.validate();
}

test "completion order and immediate trades preserve guarantees under contention" {
    const B = Book(enum { parts, coins }, 3, 8);
    var book = try B.init(@splat(.{ .stock = .{ .parts = 8, .coins = 18 }, .capacity = .{ .parts = 20, .coins = 32 } }));
    var rng = @import("rng.zig").at(8, 55, 1, 14);
    var accepted: usize = 0;
    var refused: usize = 0;
    var active: [8]?Ticket = @splat(null);
    for (0..4096) |step| {
        const before = book;
        const site: u16 = @intCast(rng.below(3));
        const dest: u16 = @intCast(rng.below(3));
        const order = B.Order{
            .site = site,
            .destination = dest,
            .take = .{ .parts = rng.below(6), .coins = rng.below(6) },
            .give = .{ .parts = rng.below(6), .coins = rng.below(6) },
        };
        const op = rng.below(5);
        if (op < 2) {
            if (book.reserve(order)) |ticket| {
                try t.expect(active[ticket.slot] == null);
                active[ticket.slot] = ticket;
                accepted += 1;
            } else |_| {
                try t.expectEqualDeep(before, book);
                refused += 1;
            }
        } else if (op == 2) {
            book.execute(order) catch {
                try t.expectEqualDeep(before, book);
            };
        } else {
            const slot = rng.below(8);
            if (active[slot]) |ticket| {
                if (op == 3) _ = try book.complete(ticket) else _ = try book.cancel(ticket);
                active[slot] = null;
            }
        }
        try book.validate();
        if (step % 41 == 0) {
            var forward = book;
            var reverse = book;
            for (0..active.len) |i| {
                if (active[i]) |ticket| _ = try forward.complete(ticket);
                if (active[active.len - i - 1]) |ticket| _ = try reverse.complete(ticket);
            }
            try forward.validate();
            try reverse.validate();
            try t.expectEqualDeep(forward, reverse);
            try t.expectEqual(0, forward.count());
        }
    }
    try t.expect(accepted > 100 and refused > 100);
}
