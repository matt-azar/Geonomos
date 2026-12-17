//! Persistent player records. Keep these outside world save slots.
const std = @import("std");
const snapshot = @import("snapshot.zig");
const Result = @import("scenario.zig").Result;
const t = std.testing;

pub const Entry = struct {
    id: u32,
    day: u32,
    best: ?u64 = null,
};
pub const Change = enum { unchanged, unlocked, improved };

/// Stable, nonzero game-defined IDs. Keep unknown records from older
/// catalogs. One entry may hold both a first unlock and a best duration.
pub fn Book(comptime capacity: u16) type {
    if (capacity == 0) @compileError("empty achievement book");
    return struct {
        const Self = @This();
        entries: [capacity]Entry = undefined,
        len: u16 = 0,

        fn lower(self: *const Self, id: u32) usize {
            var lo: usize = 0;
            var hi: usize = self.len;
            while (lo < hi) {
                const mid = lo + (hi - lo) / 2;
                if (self.entries[mid].id < id) lo = mid + 1 else hi = mid;
            }
            return lo;
        }
        pub fn find(self: *const Self, id: u32) ?Entry {
            const i = self.lower(id);
            return if (i < self.len and self.entries[i].id == id) self.entries[i] else null;
        }
        fn add(self: *Self, e: Entry) !Change {
            if (e.id == 0 or e.day == 0 or e.best == 0) return error.InvalidAchievement;
            const i = self.lower(e.id);
            if (i < self.len and self.entries[i].id == e.id) {
                const old = &self.entries[i];
                if (e.best) |ticks| if (old.best == null or ticks < old.best.?) {
                    old.best = ticks;
                    return .improved;
                };
                return .unchanged;
            }
            if (self.len == capacity) return error.ProfileFull;
            std.mem.copyBackwards(Entry, self.entries[i + 1 .. @as(usize, self.len) + 1], self.entries[i..self.len]);
            self.entries[i] = e;
            self.len += 1;
            return .unlocked;
        }
        /// The host supplies a positive UTC day. Repeated evidence from an
        /// old world cannot change the original date.
        pub fn unlock(self: *Self, id: u32, day: u32) !Change {
            return self.add(.{ .id = id, .day = day });
        }
        pub fn finish(self: *Self, id: u32, day: u32, outcome: Result, practice: bool, elapsed: ?u64) !Change {
            if (practice or outcome.status != .won) return .unchanged;
            if (outcome.failure != null) return error.InvalidOutcome;
            return self.add(.{ .id = id, .day = day, .best = elapsed });
        }
        pub fn write(self: *const Self, out: *snapshot.Encoder) !void {
            try out.write(self.len);
            for (self.entries[0..self.len]) |entry| try out.write(entry);
        }
        pub fn restore(in: *snapshot.Decoder) !Self {
            const n = try in.read(u16);
            if (n > capacity) return error.ProfileFull;
            var result = Self{};
            var previous: u32 = 0;
            for (0..n) |_| {
                const e = try in.read(Entry);
                if (e.id <= previous) return error.InvalidAchievement;
                _ = try result.add(e);
                previous = e.id;
            }
            return result;
        }
    };
}

test "practice, losses and later finishes preserve the first unlock and fastest time" {
    var book = Book(2){};
    const won = Result{ .status = .won, .tick = 400 };
    try t.expectEqual(Change.unchanged, try book.finish(18, 6, won, true, 90));
    try t.expectEqual(Change.unchanged, try book.finish(18, 6, .{ .status = .lost, .tick = 400 }, false, 80));
    try t.expectEqual(Change.unlocked, try book.finish(18, 7, won, false, 100));
    try t.expectEqual(Change.unlocked, try book.unlock(2, 9));
    try t.expectError(error.ProfileFull, book.unlock(3, 10));
    try t.expectError(error.InvalidAchievement, book.finish(18, 11, won, false, 0));
    try t.expectEqual(Change.improved, try book.finish(18, 11, won, false, 95));
    try t.expectEqual(Change.unchanged, try book.finish(18, 10, won, false, 96));
    try t.expectEqualDeep(Entry{ .id = 18, .day = 7, .best = 95 }, book.find(18).?);
    try t.expectEqual(2, book.len);
}

test "record IDs survive catalog changes and repeated records fail to load" {
    const schema = snapshot.Schema{ .name = "BOOK".*, .version = 1 };
    var book = Book(2){};
    _ = try book.unlock(123, 94);
    _ = try book.unlock(11, 95);
    var out = try snapshot.Encoder.init(t.allocator, schema, 512);
    defer out.deinit();
    try book.write(&out);
    try out.write(@as(u16, 2));
    try out.write(book.entries[0]);
    try out.write(book.entries[0]);
    const data = try out.finish();
    defer t.allocator.free(data);
    var in = try snapshot.Decoder.init(data, schema, 512);
    const restored = try Book(8).restore(&in);
    try t.expectEqual(94, restored.find(123).?.day);
    try t.expectEqual(95, restored.find(11).?.day);
    try t.expectError(error.InvalidAchievement, Book(8).restore(&in));
    try in.finish();
}
