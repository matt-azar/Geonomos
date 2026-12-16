//! A minimal simulation state. Game code owns the tick logic. This type owns
//! the parts that must agree across replay, including free slots and timers.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Clock = @import("clock.zig").Clock;
const entity = @import("entity.zig");
const events = @import("events.zig");
const snapshot = @import("snapshot.zig");
const none = std.math.maxInt(u32);

/// Application-specific data must be composed of snapshot-safe values.
/// Bump schema.version when a field, its order, or its meaning changes.
pub fn World(comptime State: type, comptime Agent: type, comptime Message: type, comptime schema: snapshot.Schema) type {
    return struct {
        const Self = @This();
        const Registry = entity.Pool(Agent);
        const Timeline = events.Queue(Message);
        const Event = Timeline.Event;

        clock: Clock,
        seed: u64,
        state: State,
        entities: Registry,
        queue: Timeline,

        pub fn init(allocator: Allocator, hz: u16, seed: u64, state: State) !Self {
            return .{
                .clock = try Clock.init(hz),
                .seed = seed,
                .state = state,
                .entities = Registry.init(allocator),
                .queue = Timeline.init(allocator),
            };
        }

        pub fn deinit(self: *Self) void {
            self.entities.deinit();
            self.queue.deinit();
            self.* = undefined;
        }

        pub fn scheduleAfter(self: *Self, delay: u64, value: Message) !u64 {
            const deadline = try std.math.add(u64, self.clock.tick, delay);
            return self.queue.schedule(deadline, value);
        }

        pub fn popDue(self: *Self) ?Event {
            return self.queue.popDue(self.clock.tick);
        }

        fn earlier(_: void, a: Event, b: Event) bool {
            return a.serial < b.serial;
        }

        /// Snapshot between jobs. Canonicalize the event heap so its internal
        /// layout has no effect on checksums or round trips.
        pub fn save(self: *const Self, allocator: Allocator, limits: snapshot.Limits) ![]u8 {
            if (!self.clock.valid()) return error.InvalidClock;
            const pool = &self.entities;
            try checkSizes(pool.slots.items.len, pool.count(), self.queue.count(), limits);
            var writer = try snapshot.Encoder.init(allocator, schema, limits.bytes);
            defer writer.deinit();
            try writer.write(self.clock);
            try writer.write(self.seed);
            try writer.write(self.state);
            try writer.write(@as(u32, @intCast(pool.slots.items.len)));
            try writer.write(@as(u32, @intCast(pool.count())));
            try writer.write(@as(u32, @intCast(self.queue.count())));
            try writer.write(pool.free);
            try writer.write(self.queue.next_serial);
            for (pool.slots.items) |slot| try writer.write(slot);
            for (pool.rows()) |row| try writer.write(row);
            const pending = try allocator.dupe(Event, self.queue.heap.items);
            defer allocator.free(pending);
            std.mem.sort(Event, pending, {}, earlier);
            for (pending) |event| try writer.write(event);
            return writer.finish();
        }

        fn checkSizes(slots: usize, rows: usize, pending: usize, limits: snapshot.Limits) !void {
            if (rows > slots) return error.InvalidRegistry;
            if (slots > limits.slots or pending > limits.events) return error.TooLarge;
            const storage = @as(u128, slots) * @sizeOf(entity.Slot) + @as(u128, rows) * @sizeOf(Registry.Row) + @as(u128, pending) * @sizeOf(Event);
            if (storage > limits.storage or storage > std.math.maxInt(usize)) return error.TooLarge;
        }

        /// Returns a fully checked owner. Callers can validate game-specific
        /// invariants on the result before deinitializing their previous world.
        pub fn load(allocator: Allocator, bytes: []const u8, limits: snapshot.Limits) !Self {
            var reader = try snapshot.Decoder.init(bytes, schema, limits.bytes);
            const clock = try reader.read(Clock);
            if (!clock.valid()) return error.InvalidClock;
            const seed = try reader.read(u64);
            const state = try reader.read(State);
            var world = try Self.init(allocator, clock.hz, seed, state);
            errdefer world.deinit();
            world.clock = clock;

            const slots = try reader.read(u32);
            const rows = try reader.read(u32);
            const pending = try reader.read(u32);
            try checkSizes(slots, rows, pending, limits);
            const pool = &world.entities;
            pool.free = try reader.read(u32);
            world.queue.next_serial = try reader.read(u64);
            // Before allocating, check even empty payloads would fit. Each
            // slot uses two u32s and a bool, each row an ID, each event two u64s.
            const minimum = @as(u64, slots) * 9 + @as(u64, rows) * 8 + @as(u64, pending) * 16;
            if (minimum > reader.rest.len) return error.Truncated;
            try pool.slots.ensureTotalCapacityPrecise(allocator, slots);
            try pool.dense.ensureTotalCapacityPrecise(allocator, rows);
            var live: u32 = 0;
            var vacant: u32 = 0;
            for (0..slots) |_| {
                const slot = try reader.read(entity.Slot);
                if (slot.live) {
                    if (slot.generation == 0 or slot.index >= rows) return error.InvalidRegistry;
                    live += 1;
                } else if (slot.generation != 0) {
                    vacant += 1;
                } else if (slot.index != none) return error.InvalidRegistry;
                pool.slots.appendAssumeCapacity(slot);
            }
            if (live != rows) return error.InvalidRegistry;

            // Every vacant slot must be reachable exactly once. The explicit
            // bound rejects cycles without a visited allocation.
            var at = pool.free;
            for (0..vacant) |_| {
                if (at >= slots) return error.InvalidRegistry;
                const s = pool.slots.items[at];
                if (s.live or s.generation == 0) return error.InvalidRegistry;
                at = s.index;
            }
            if (at != none) return error.InvalidRegistry;
            for (0..rows) |i| {
                const row = try reader.read(Registry.Row);
                if (row.id.slot >= slots) return error.InvalidRegistry;
                const s = pool.slots.items[row.id.slot];
                if (!s.live or s.index != i or s.generation != row.id.generation) return error.InvalidRegistry;
                pool.dense.appendAssumeCapacity(row);
            }

            {
                const items = try allocator.alloc(Event, pending);
                errdefer allocator.free(items);
                for (items, 0..) |*item, i| {
                    item.* = try reader.read(Event);
                    if (item.serial >= world.queue.next_serial or (i > 0 and item.serial <= items[i - 1].serial)) return error.InvalidQueue;
                }
                world.queue.heap = @TypeOf(world.queue.heap).fromOwnedSlice(items, {});
            }
            try reader.finish();
            return world;
        }
    };
}

const t = std.testing;
const Sample = World(u16, u32, ?entity.Id, .{ .name = "DEMO".*, .version = 1 });

fn roundTrip(a: Allocator) !void {
    var original = try Sample.init(a, 15, 42, 3);
    defer original.deinit();
    try original.clock.accumulate(79_000_000);
    original.clock.paused = true;
    const one = try original.entities.spawn(5);
    const two = try original.entities.spawn(6);
    const three = try original.entities.spawn(7);
    const four = try original.entities.spawn(8);
    _ = original.entities.remove(two);
    _ = original.entities.remove(one);
    _ = try original.scheduleAfter(5, four);
    _ = try original.scheduleAfter(2, two);
    const skip = try original.scheduleAfter(2, null);
    _ = try original.scheduleAfter(2, three);
    _ = original.queue.cancel(skip);

    const bytes = try original.save(a, .{});
    defer a.free(bytes);
    var loaded = try Sample.load(a, bytes, .{});
    defer loaded.deinit();
    const copy = try loaded.save(a, .{});
    defer a.free(copy);
    try t.expectEqualSlices(u8, bytes, copy);
    try t.expectEqualDeep(original.clock, loaded.clock);
    for (0..3) |_| try t.expectEqualDeep(try original.entities.spawn(12), try loaded.entities.spawn(12));
    try t.expect(loaded.entities.get(two) == null);
    try t.expectEqual(8, loaded.entities.get(four).?.*);
    for (0..6) |_| {
        _ = try original.clock.step();
        _ = try loaded.clock.step();
        while (original.popDue()) |event| try t.expectEqualDeep(event, loaded.popDue().?);
        try t.expect(loaded.popDue() == null);
    }
    try t.expectEqual(try original.scheduleAfter(1, null), try loaded.scheduleAfter(1, null));
}

test "world round trip preserves ID allocation, pending timers and time debt under allocation failures" {
    try t.checkAllAllocationFailures(t.allocator, roundTrip, .{});
}

test "reject inconsistent registries and queues even with a valid checksum" {
    var world = try Sample.init(t.allocator, 15, 1, 0);
    defer world.deinit();
    const first = try world.entities.spawn(1);
    _ = try world.entities.spawn(4);
    _ = world.entities.remove(first);
    world.entities.slots.items[first.slot].index = first.slot;
    const cycle = try world.save(t.allocator, .{});
    defer t.allocator.free(cycle);
    try t.expectError(error.InvalidRegistry, Sample.load(t.allocator, cycle, .{}));
    world.entities.slots.items[first.slot].index = none;
    _ = try world.scheduleAfter(4, null);
    world.queue.next_serial = 0;
    const invalid = try world.save(t.allocator, .{});
    defer t.allocator.free(invalid);
    try t.expectError(error.InvalidQueue, Sample.load(t.allocator, invalid, .{}));
    try t.expectError(error.TooLarge, Sample.load(t.allocator, invalid, .{ .slots = 1 }));
    try t.expectError(error.TooLarge, Sample.load(t.allocator, invalid, .{ .events = 0 }));
    try t.expectError(error.TooLarge, Sample.load(t.allocator, invalid, .{ .storage = 8 }));
    try t.expectError(error.TooLarge, world.save(t.allocator, .{ .bytes = 28 }));
}

test "empty world, retired slots, and mismatched size limits" {
    var world = try Sample.init(t.allocator, 60, 425, 2);
    defer world.deinit();
    const empty = try world.save(t.allocator, .{});
    defer t.allocator.free(empty);
    var loaded = try Sample.load(t.allocator, empty, .{ .slots = 0, .events = 0, .storage = 0 });
    defer loaded.deinit();
    try t.expectEqual(0, loaded.entities.count());
    try t.expectError(error.TooLarge, Sample.load(t.allocator, empty, .{ .bytes = empty.len - 1 }));
    _ = try loaded.entities.spawn(123);
    loaded.entities.slots.items[0].generation = none;
    loaded.entities.rowsMut()[0].id.generation = none;
    _ = loaded.entities.remove(loaded.entities.rows()[0].id);
    const bytes = try loaded.save(t.allocator, .{});
    defer t.allocator.free(bytes);
    var retired = try Sample.load(t.allocator, bytes, .{});
    defer retired.deinit();
    try t.expectEqual(1, (try retired.entities.spawn(5)).slot);
}

test "reject every truncation and single-bit corruption of a small world" {
    var w = try Sample.init(t.allocator, 60, 7, 30);
    defer w.deinit();
    _ = try w.scheduleAfter(2, try w.entities.spawn(8));
    const file = try w.save(t.allocator, .{});
    defer t.allocator.free(file);
    for (0..file.len) |i| {
        if (Sample.load(t.allocator, file[0..i], .{})) |valid| {
            var bad = valid;
            bad.deinit();
            return error.TruncationAccepted;
        } else |_| {}
        for (0..8) |bit| {
            file[i] ^= @as(u8, 1) << @intCast(bit);
            defer file[i] ^= @as(u8, 1) << @intCast(bit);
            if (Sample.load(t.allocator, file, .{})) |valid| {
                var bad = valid;
                bad.deinit();
                return error.CorruptionAccepted;
            } else |_| {}
        }
    }
}
