//! Player or script requests for future tick boundaries. Unlike the
//! simulation's value-only event heap, a command owns any nested strings
//! and arrays, and keeps its canonical payload for a later checkpoint.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Writer = std.Io.Writer;

pub const Limits = struct {
    pending: u32 = 4096,
    payload: u32 = 4 << 20,
    last_tick: u64 = std.math.maxInt(i64),
};

fn checkSchema(comptime T: type, comptime depth: usize) void {
    if (depth > 64) @compileError("use finite command records, at most 64 levels deep");
    switch (@typeInfo(T)) {
        .pointer => |p| {
            if (!p.attrs.@"const") @compileError("commands borrow immutable data, use []const or *const");
            checkSchema(p.child, depth + 1);
        },
        inline .optional, .array => |info| checkSchema(info.child, depth + 1),
        inline .@"struct", .@"union" => |info| for (info.field_types) |field| checkSchema(field, depth + 1),
        .int => |i| if (i.bits > 64) @compileError("use command integers of at most 64 bits"),
        else => {},
    }
}

/// Action must round-trip through std.json and provide a pure validate()
/// method. Use a single allocator for the lifetime of a queue. A Record
/// borrows its payload until its command is discarded or cancelled.
pub fn Queue(comptime Action: type, comptime limits: Limits) type {
    comptime {
        @setEvalBranchQuota(20_000);
        checkSchema(Action, 0);
    }
    return struct {
        const Self = @This();
        pub const Request = struct { tick: u64, action: Action };
        pub const Record = struct { tick: u64, id: u64, action: Action };

        const Owned = struct {
            record: Record,
            json: []const u8,
            arena: std.heap.ArenaAllocator,

            fn init(a: Allocator, id: u64, tick: u64, input: union(enum) { action: Action, json: []const u8 }, budget: usize) !Owned {
                var arena = std.heap.ArenaAllocator.init(a);
                errdefer arena.deinit();
                const mem = arena.allocator();
                const bytes = switch (input) {
                    .action => |value| try encode(mem, value, budget),
                    .json => |data| try mem.dupe(u8, data),
                };
                const value = try std.json.parseFromSliceLeaky(Action, mem, bytes, .{});
                try value.validate();
                if (input == .json) {
                    // Reject alternate representations, including omitted
                    // defaults and numbers silently coerced from strings.
                    const compact = try encode(a, value, budget);
                    defer a.free(compact);
                    if (!std.mem.eql(u8, compact, bytes)) return error.NonCanonicalCommand;
                }
                return .{
                    .record = .{ .id = id, .tick = tick, .action = value },
                    .arena = arena,
                    .json = bytes,
                };
            }

            fn after(_: void, a: Owned, b: Owned) bool {
                return if (a.record.tick == b.record.tick)
                    a.record.id > b.record.id
                else
                    a.record.tick > b.record.tick;
            }
        };

        // The next action is at the end. Sorting only moves the small owner
        // records, leaving their arenas and all outstanding borrows intact.
        items: std.ArrayList(Owned) = .empty,
        next_id: u64 = 1,
        payload_bytes: usize = 0,

        fn encode(a: Allocator, value: Action, budget: usize) ![]u8 {
            var buffer: [512]u8 = undefined;
            var size = Writer.Discarding.init(&buffer);
            try std.json.Stringify.value(value, .{}, &size.writer);
            if (size.fullCount() > budget) return error.CommandPayloadTooLarge;
            const result = try a.alloc(u8, @intCast(size.fullCount()));
            errdefer a.free(result);
            var dst = Writer.fixed(result);
            try std.json.Stringify.value(value, .{}, &dst);
            if (dst.buffered().len != result.len) return error.NonCanonicalCommand;
            return result;
        }

        fn checkTick(now: u64, tick: u64) !void {
            if (tick < now or tick > limits.last_tick) return error.InvalidCommandTick;
        }

        pub fn deinit(self: *Self, a: Allocator) void {
            for (self.items.items) |*item| item.arena.deinit();
            self.items.deinit(a);
            self.* = .{};
        }

        pub fn count(self: *const Self) usize {
            return self.items.items.len;
        }

        pub fn front(self: *const Self) ?Record {
            return (self.items.getLastOrNull() orelse return null).record;
        }

        pub fn due(self: *const Self, tick: u64) ?Record {
            const first = self.front() orelse return null;
            return if (first.tick <= tick) first else null;
        }

        fn release(self: *Self, item: Owned) void {
            self.payload_bytes -= item.json.len;
            item.arena.deinit();
        }

        /// Consume only after the application has handled the command.
        pub fn discard(self: *Self, _: Allocator) void {
            self.release(self.items.pop() orelse return);
        }

        pub fn cancel(self: *Self, id: u64) bool {
            for (self.items.items, 0..) |*entry, i| {
                if (entry.record.id != id) continue;
                self.release(self.items.orderedRemove(i));
                return true;
            }
            return false;
        }

        fn append(self: *Self, item: Owned) void {
            self.items.appendAssumeCapacity(item);
            self.payload_bytes += item.json.len;
        }

        /// IDs increase from next_id in submission order. No ID or command
        /// survives a failed batch. Slices in requests may be reused on return.
        pub fn schedule(self: *Self, a: Allocator, now: u64, requests: []const Request) !void {
            const prior = self.count();
            if (requests.len == 0) return;
            if (requests.len > limits.pending - prior) return error.CommandQueueFull;
            const next = std.math.add(u64, self.next_id, requests.len) catch return error.CommandIdOverflow;
            if (self.next_id == 0) return error.CommandIdOverflow;
            for (requests) |r| {
                try checkTick(now, r.tick);
                try r.action.validate();
            }
            try self.items.ensureUnusedCapacity(a, requests.len);
            errdefer while (self.count() != prior) self.discard(a);
            for (requests, 0..) |r, offset| {
                self.append(try Owned.init(a, self.next_id + offset, r.tick, .{ .action = r.action }, limits.payload - self.payload_bytes));
            }
            self.next_id = next;
            std.mem.sortUnstable(Owned, self.items.items, {}, Owned.after);
        }

        /// Write the portable command section in execution order. Embed it
        /// inside a versioned, checksummed save with its own Action schema.
        pub fn writeState(self: *const Self, out: *Writer) !void {
            try out.writeInt(u64, self.next_id, .little);
            try out.writeInt(u32, @intCast(self.count()), .little);
            for (0..self.count()) |i| {
                const row = &self.items.items[self.count() - 1 - i];
                try out.writeInt(u64, row.record.id, .little);
                try out.writeInt(u64, row.record.tick, .little);
                try out.writeInt(u32, @intCast(row.json.len), .little);
                try out.writeAll(row.json);
            }
        }

        pub fn restore(a: Allocator, bytes: []const u8, now: u64) !Self {
            if (bytes.len < 12) return error.InvalidCommandLength;
            var source = std.Io.Reader.fixed(bytes);
            var result = Self{ .next_id = try source.takeInt(u64, .little) };
            errdefer result.deinit(a);
            if (result.next_id == 0) return error.InvalidCommandId;
            const n: usize = try source.takeInt(u32, .little);
            if (n > limits.pending) return error.CommandQueueFull;
            if (n > source.bufferedLen() / 21) return error.InvalidCommandLength;
            if (source.bufferedLen() - 20 * n > limits.payload) return error.CommandPayloadTooLarge;
            var seen: std.AutoHashMapUnmanaged(u64, void) = .empty;
            defer seen.deinit(a);
            try result.items.ensureTotalCapacityPrecise(a, n);
            for (0..n) |_| {
                if (source.bufferedLen() < 20) return error.InvalidCommandLength;
                const id = try source.takeInt(u64, .little);
                const tick = try source.takeInt(u64, .little);
                const len = try source.takeInt(u32, .little);
                if (id == 0 or id >= result.next_id) return error.InvalidCommandId;
                try checkTick(now, tick);
                if (result.front()) |prev| {
                    if (tick < prev.tick or (tick == prev.tick and id <= prev.id)) return error.InvalidCommandOrder;
                }
                if ((try seen.getOrPut(a, id)).found_existing) return error.InvalidCommandId;
                if (len == 0 or len > source.bufferedLen()) return error.InvalidCommandLength;
                const budget = limits.payload - result.payload_bytes;
                if (len > budget) return error.CommandPayloadTooLarge;
                result.append(try Owned.init(a, id, tick, .{ .json = try source.take(len) }, budget));
            }
            if (source.bufferedLen() != 0) return error.InvalidCommandLength;
            std.mem.reverse(Owned, result.items.items);
            return result;
        }
    };
}

const t = std.testing;
const Change = struct {
    names: []const []const u8,
    pub fn validate(c: Change) !void {
        if (c.names.len == 0) return error.NoTargets;
    }
};
const TestQueue = Queue(Change, .{ .pending = 5, .payload = 96 });
const base = TestQueue.Request{ .tick = 11, .action = .{ .names = &.{ "a", "b" } } };

fn roundTrip(a: Allocator) !void {
    var q = TestQueue{};
    defer q.deinit(a);
    var name = "orchard".*;
    try q.schedule(a, 3, &.{ base, .{ .tick = 4, .action = .{ .names = &.{&name} } }, base });
    @memset(&name, 'x');
    try t.expect(q.due(3) == null);
    try t.expectEqualStrings("orchard", q.due(4).?.action.names[0]);
    var out = Writer.Allocating.init(a);
    defer out.deinit();
    q.writeState(&out.writer) catch return error.OutOfMemory;
    var copy = try TestQueue.restore(a, out.written(), 3);
    defer copy.deinit(a);
    @memset(out.written(), 0);
    try t.expectEqualStrings("orchard", copy.front().?.action.names[0]);
    try t.expect(copy.cancel(1));
    try t.expect(!copy.cancel(1));
    for ([_]u64{ 2, 3 }) |id| {
        try t.expectEqual(id, copy.front().?.id);
        copy.discard(a);
    }
    try t.expectEqual(0, copy.payload_bytes);
    try t.expectEqual(4, copy.next_id);
}

test "owned nested requests, ordering, cancellation and allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, roundTrip, .{});
}

test "a rejected batch is invisible and restores reject partial or noncanonical input" {
    const a = t.allocator;
    var q = TestQueue{};
    defer q.deinit(a);
    try q.schedule(a, 0, &.{base});
    const old = q.payload_bytes;
    try t.expectError(error.CommandPayloadTooLarge, q.schedule(a, 0, &.{ base, .{ .tick = 8, .action = .{ .names = &.{&@as([70]u8, @splat('z'))} } } }));
    try t.expectError(error.InvalidCommandTick, q.schedule(a, 12, &.{base}));
    try t.expectError(error.CommandQueueFull, q.schedule(a, 0, &(@as([5]TestQueue.Request, @splat(base)))));
    try t.expectEqual(old, q.payload_bytes);
    try t.expectEqual(2, q.next_id);
    try q.schedule(a, 0, &.{.{ .tick = 12, .action = base.action }});
    var out = Writer.Allocating.init(a);
    defer out.deinit();
    try q.writeState(&out.writer);
    const data = out.written();
    for (0..data.len) |i| try t.expectError(error.InvalidCommandLength, TestQueue.restore(a, data[0..i], 0));
    try t.expectError(error.InvalidCommandTick, TestQueue.restore(a, data, 12));
    const offset = 32 + q.payload_bytes / 2;
    data[offset] = 1;
    try t.expectError(error.InvalidCommandId, TestQueue.restore(a, data, 0));
    data[offset] = 2;
    const last = data.len - 1;
    data[last] = '?';
    try t.expectError(error.SyntaxError, TestQueue.restore(a, data, 0));
    data[last] = '}';
    @memcpy(data[last - 9 .. last], "[       ]");
    try t.expectError(error.NoTargets, TestQueue.restore(a, data, 0));
    @memcpy(data[last - 9 .. last], "[\"a\",\"b\"]");
    std.mem.writeInt(u64, data[12..20], 2, .little);
    std.mem.writeInt(u64, data[offset..][0..8], 1, .little);
    std.mem.writeInt(u64, data[offset + 8 ..][0..8], 11, .little);
    try t.expectError(error.InvalidCommandOrder, TestQueue.restore(a, data, 0));
    std.mem.writeInt(u64, data[12..20], 1, .little);
    std.mem.writeInt(u64, data[offset..][0..8], 2, .little);
    const index = std.mem.indexOf(u8, data, "[\"a\",\"b\"]").?;
    @memcpy(data[index..][0..9], "[\"a\"   ] ");
    try t.expectError(error.NonCanonicalCommand, TestQueue.restore(a, data, 0));
}
