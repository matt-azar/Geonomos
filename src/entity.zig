//! Sparse, generational handles over dense rows. Handles outlive reallocation
//! and swap removal. Pointers into rows are only valid between structural edits.
const std = @import("std");
const Allocator = std.mem.Allocator;
const t = std.testing;
const none = std.math.maxInt(u32);

pub const Id = struct {
    slot: u32,
    generation: u32,

    /// Stable 64-bit key for random streams, including after slot reuse.
    pub fn key(self: Id) u64 {
        return (@as(u64, self.generation) << 32) | self.slot;
    }
};

/// A slot with generation zero is retired. A live slot points at its dense
/// row, and a vacant one links to the next free slot.
pub const Slot = struct {
    generation: u32 = 1,
    index: u32,
    live: bool = true,
};

/// Values are managed by the caller. If T owns resources, release each
/// removed value and all remaining rows before deinitializing the pool.
pub fn Pool(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Row = struct { id: Id, value: T };

        allocator: Allocator,
        slots: std.ArrayList(Slot) = .empty,
        dense: std.ArrayList(Row) = .empty,
        free: u32 = none,

        pub fn init(allocator: Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.slots.deinit(self.allocator);
            self.dense.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) usize {
            return self.dense.items.len;
        }

        /// Stable iteration order until removal. Never change IDs directly.
        pub fn rows(self: *const Self) []const Row {
            return self.dense.items;
        }

        pub fn rowsMut(self: *Self) []Row {
            return self.dense.items;
        }

        pub fn reserve(self: *Self, capacity: usize) !void {
            if (capacity > none) return error.PoolFull;
            try self.slots.ensureTotalCapacity(self.allocator, capacity);
            try self.dense.ensureTotalCapacity(self.allocator, capacity);
        }

        pub fn spawn(self: *Self, value: T) !Id {
            return self.spawnBounded(value, none);
        }

        /// Keep the entire slot table within a save or host limit. Retired
        /// slots count toward the limit. Reserve this many slots up front for
        /// an allocation-free population between structural checkpoints.
        pub fn spawnBounded(self: *Self, value: T, slot_limit: u32) !Id {
            const fresh = self.free == none;
            const n = self.slots.items.len;
            if (n > slot_limit or (fresh and n == slot_limit)) return error.PoolFull;
            try self.dense.ensureUnusedCapacity(self.allocator, 1);
            const slot = if (fresh) @as(u32, @intCast(self.slots.items.len)) else self.free;
            const index: u32 = @intCast(self.count());
            if (fresh) {
                try self.slots.append(self.allocator, .{ .index = index });
            } else {
                const s = &self.slots.items[slot];
                self.free = s.index;
                s.index = index;
                s.live = true;
            }
            const id = Id{ .slot = slot, .generation = self.slots.items[slot].generation };
            self.dense.appendAssumeCapacity(.{ .id = id, .value = value });
            return id;
        }

        fn locate(self: *const Self, id: Id) ?u32 {
            if (id.slot >= self.slots.items.len) return null;
            const slot = self.slots.items[id.slot];
            if (!slot.live or slot.generation != id.generation) return null;
            return slot.index;
        }

        pub fn get(self: *const Self, id: Id) ?*const T {
            const i = self.locate(id) orelse return null;
            return &self.dense.items[i].value;
        }

        pub fn getMut(self: *Self, id: Id) ?*T {
            const i = self.locate(id) orelse return null;
            return &self.dense.items[i].value;
        }

        /// The last row moves into the hole. Old handles never alias a new
        /// entity, even when the generation counter reaches its limit.
        pub fn remove(self: *Self, id: Id) ?T {
            const index = self.locate(id) orelse return null;
            const row = self.dense.swapRemove(index);
            if (index < self.count()) {
                const moved = self.dense.items[index].id;
                self.slots.items[moved.slot].index = index;
            }
            const slot = &self.slots.items[id.slot];
            slot.generation +%= 1;
            slot.live = false;
            slot.index = none;
            if (slot.generation != 0) {
                slot.index = self.free;
                self.free = id.slot;
            }
            return row.value;
        }
    };
}

test "swap removal repairs handles, slot reuse invalidates stale handles" {
    var pool = Pool(u32).init(t.allocator);
    defer pool.deinit();
    const a = try pool.spawn(1);
    const b = try pool.spawn(2);
    const c = try pool.spawn(3);
    try t.expectEqual(2, pool.remove(b).?);
    pool.getMut(c).?.* = 33;
    try t.expectEqual(33, pool.rows()[1].value);
    const d = try pool.spawn(4);
    try t.expectEqual(b.slot, d.slot);
    try t.expect(b.key() != d.key());
    try t.expect(pool.remove(b) == null and pool.get(b) == null);
    try t.expectEqual(1, pool.get(a).?.*);
    try t.expectEqual(33, pool.get(c).?.*);
    try t.expectEqual(4, pool.get(d).?.*);
    try t.expect(pool.get(.{ .slot = none, .generation = 1 }) == null);
}

test "exhausted generations retire their slot" {
    var pool = Pool(u8).init(t.allocator);
    defer pool.deinit();
    const first = try pool.spawn(5);
    pool.slots.items[first.slot].generation = none;
    pool.rowsMut()[0].id.generation = none;
    const last = pool.rows()[0].id;
    try t.expectEqual(5, pool.remove(last).?);
    try t.expectError(error.PoolFull, pool.spawnBounded(7, 1));
    const next = try pool.spawn(6);
    try t.expect(next.slot != first.slot);
    try t.expect(pool.get(first) == null and pool.get(last) == null);
}

test "bounded spawn reuses vacant IDs without allocation, never exceeding the slot limit" {
    var pool = Pool(u8).init(t.allocator);
    defer pool.deinit();
    try t.expectError(error.PoolFull, pool.spawnBounded(1, 0));
    try pool.reserve(2);
    pool.allocator = .failing;
    defer pool.allocator = t.allocator;
    const first = try pool.spawnBounded(11, 2);
    const second = try pool.spawnBounded(12, 2);
    try t.expectError(error.PoolFull, pool.spawnBounded(13, 2));
    _ = pool.remove(first);
    try t.expectError(error.PoolFull, pool.spawnBounded(13, 1));
    const third = try pool.spawnBounded(13, 2);
    try t.expectEqual(first.slot, third.slot);
    try t.expectEqual(12, pool.get(second).?.*);
    try t.expectEqual(13, pool.get(third).?.*);
    try t.expect(pool.get(first) == null);
}
