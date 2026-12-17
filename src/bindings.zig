//! Device-neutral action mapping. Zero denotes an empty key slot.
//! Contexts are individual bits. A binding may be shared across disjoint modes.
const std = @import("std");
const snap = @import("snapshot.zig");
pub const Keys = [3]u32;
pub const Binding = struct {
    action: u32,
    contexts: u32,
    keys: Keys,
};
pub const Change = struct { action: u32, keys: Keys };

pub fn Map(comptime defaults: []const Binding) type {
    return struct {
        const Self = @This();
        entries: [defaults.len]Binding = defaults[0..defaults.len].*,
        pub fn init() !Self {
            const m = Self{};
            try m.validate();
            return m;
        }
        fn index(id: u32) !usize {
            for (defaults, 0..) |d, i| if (d.action == id) return i;
            return error.UnknownAction;
        }
        fn validate(self: *const Self) !void {
            for (self.entries, 0..) |e, i| {
                if (e.contexts == 0 or try index(e.action) != i) return error.InvalidBinding;
                for (e.keys, 0..) |key, j| {
                    if (key == 0) continue;
                    if (std.mem.indexOfScalar(u32, e.keys[0..j], key) != null) return error.DuplicateKey;
                    for (self.entries[0..i]) |other| {
                        if (e.contexts & other.contexts != 0 and std.mem.indexOfScalar(u32, &other.keys, key) != null) return error.KeyConflict;
                    }
                }
            }
        }
        /// Change a whole set atomically, including swaps.
        pub fn rebind(self: *Self, changes: []const Change) !void {
            var next = self.*;
            var seen = std.StaticBitSet(defaults.len).empty;
            for (changes) |c| {
                const i = try index(c.action);
                if (seen.isSet(i)) return error.DuplicateAction;
                seen.set(i);
                next.entries[i].keys = c.keys;
            }
            try next.validate();
            self.* = next;
        }
        pub fn reset(self: *Self, action: u32) !void {
            try self.rebind(&.{.{ .action = action, .keys = defaults[try index(action)].keys }});
        }
        pub fn hit(self: *const Self, context: u32, key: u32) ?u32 {
            if (key == 0 or @popCount(context) != 1) return null;
            for (self.entries) |e| if (e.contexts & context != 0 and std.mem.indexOfScalar(u32, &e.keys, key) != null) return e.action;
            return null;
        }
        pub fn held(self: *const Self, context: u32, action: u32, down: []const u32) bool {
            for (down) |key| if (self.hit(context, key) == action) return true;
            return false;
        }
        /// Persist only overrides with stable application IDs.
        pub fn write(self: *const Self, out: *snap.Encoder) !void {
            try self.validate();
            var count: u32 = 0;
            for (self.entries, defaults) |e, d| {
                if (!std.meta.eql(e.keys, d.keys)) count += 1;
            }
            try out.write(count);
            for (self.entries, defaults) |e, d| {
                if (!std.meta.eql(e.keys, d.keys)) try out.write(Change{ .action = e.action, .keys = e.keys });
            }
        }
        pub fn restore(in: *snap.Decoder) !Self {
            const count = try in.read(u32);
            if (count > defaults.len) return error.InvalidCount;
            var changes: [defaults.len]Change = undefined;
            for (changes[0..count]) |*c| c.* = try in.read(Change);
            var m = try init();
            try m.rebind(changes[0..count]);
            return m;
        }
    };
}
const t = std.testing;
test "context reuse, conflicts, swaps, key-up and persistent overrides" {
    const M = Map(&.{
        .{ .action = 1, .contexts = 1, .keys = .{ 10, 11, 0 } },
        .{ .action = 2, .contexts = 2, .keys = .{ 10, 0, 0 } },
        .{ .action = 3, .contexts = 3, .keys = .{ 12, 0, 0 } },
    });
    var m = try M.init();
    try t.expectEqual(2, m.hit(2, 10).?);
    try t.expectError(error.KeyConflict, m.rebind(&.{.{ .action = 1, .keys = .{ 12, 0, 0 } }}));
    try t.expect(m.held(1, 1, &.{11}));
    try m.rebind(&.{ .{ .action = 1, .keys = .{ 12, 0, 0 } }, .{ .action = 3, .keys = .{ 11, 0, 0 } } });
    try t.expect(!m.held(1, 1, &.{11}));
    try t.expect(!m.held(1, 1, &.{}));
    try t.expectError(error.KeyConflict, m.reset(1));
    try t.expect(m.hit(3, 10) == null and m.hit(1, 0) == null);
    const schema = snap.Schema{ .name = "KEYS".*, .version = 1 };
    var out = try snap.Encoder.init(t.allocator, schema, 512);
    defer out.deinit();
    try m.write(&out);
    const data = try out.finish();
    defer t.allocator.free(data);
    var in = try snap.Decoder.init(data, schema, 512);
    try t.expectEqualDeep(m, try M.restore(&in));
    try in.finish();
}
