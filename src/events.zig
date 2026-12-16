//! Deferred effects. Only the writer touches the queue. Jobs can produce
//! disjoint slices of requests, then the writer submits them in chunk order.
const std = @import("std");

pub fn Queue(comptime T: type) type {
    return struct {
        const Self = @This();
        pub const Request = struct { tick: u64, value: T };
        pub const Event = struct {
            tick: u64,
            serial: u64,
            value: T,

            fn compare(_: void, a: Event, b: Event) std.math.Order {
                if (a.tick != b.tick) return std.math.order(a.tick, b.tick);
                return std.math.order(a.serial, b.serial);
            }
        };
        const Heap = std.PriorityQueue(Event, void, Event.compare);

        allocator: std.mem.Allocator,
        heap: Heap = .empty,
        next_serial: u64 = 0,

        pub fn init(allocator: std.mem.Allocator) Self {
            return .{ .allocator = allocator };
        }

        pub fn deinit(self: *Self) void {
            self.heap.deinit(self.allocator);
            self.* = undefined;
        }

        pub fn count(self: *const Self) usize {
            return self.heap.count();
        }

        /// Heap order, for validation and inspection only. Invalidated by mutation.
        pub fn pending(self: *const Self) []const Event {
            return self.heap.items;
        }

        pub fn peek(self: *const Self) ?Event {
            return self.heap.peek();
        }

        /// The returned serial can be used to cancel this particular event.
        pub fn schedule(self: *Self, tick: u64, value: T) !u64 {
            if (self.next_serial == std.math.maxInt(u64)) return error.SerialOverflow;
            const serial = self.next_serial;
            try self.heap.push(self.allocator, .{ .tick = tick, .value = value, .serial = serial });
            self.next_serial += 1;
            return serial;
        }

        /// Atomic submission. Disjoint worker outputs must be passed in the
        /// same order on every run, independent of which worker finished first.
        pub fn merge(self: *Self, batches: []const []const Request) !void {
            var total: usize = 0;
            for (batches) |batch| total = try std.math.add(usize, total, batch.len);
            if (total > std.math.maxInt(u64) - self.next_serial) return error.SerialOverflow;
            const required = try std.math.add(usize, self.count(), total);
            try self.heap.ensureTotalCapacity(self.allocator, required);
            for (batches) |batch| {
                for (batch) |request| _ = self.schedule(request.tick, request.value) catch unreachable;
            }
        }

        /// Oldest due tick first, then insertion order.
        pub fn popDue(self: *Self, tick: u64) ?Event {
            const first = self.peek() orelse return null;
            return if (first.tick <= tick) self.heap.pop() else null;
        }

        /// Linear search for infrequent cancellation. For large numbers of
        /// despawns, checking a generational entity ID on delivery is cheaper.
        pub fn cancel(self: *Self, serial: u64) ?Event {
            for (self.heap.items, 0..) |e, i| {
                if (e.serial == serial) return self.heap.popIndex(i);
            }
            return null;
        }
    };
}

test "same-tick FIFO, out-of-order deadlines, cancellation and atomic batch" {
    const t = std.testing;
    const Q = Queue(u32);
    var q = Q.init(t.allocator);
    defer q.deinit();
    _ = try q.schedule(7, 4);
    const gone = try q.schedule(4, 99);
    _ = try q.schedule(4, 1);
    const a = [_]Q.Request{.{ .tick = 4, .value = 2 }};
    const b = [_]Q.Request{.{ .tick = 4, .value = 3 }};
    try q.merge(&.{ &a, &.{}, &b });
    try t.expectEqual(99, q.cancel(gone).?.value);
    try t.expect(q.cancel(gone) == null);
    try t.expect(q.popDue(3) == null);
    for (1..4) |n| try t.expectEqual(n, q.popDue(4).?.value);
    try t.expect(q.popDue(6) == null);
    q.next_serial = std.math.maxInt(u64) - 1;
    try t.expectError(error.SerialOverflow, q.merge(&.{ &a, &b }));
    try t.expectEqual(1, q.count());
    try t.expectEqual(4, q.popDue(12).?.value);
    try t.expect(q.popDue(12) == null);
}
