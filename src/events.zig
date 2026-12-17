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

/// A bounded, single-owner observation stream. Use Queue for future work
/// that must run and Stream for notifications to a slower consumer. Values
/// are shallow copies, so borrowed data must remain live until consumed.
pub fn Stream(comptime T: type, comptime capacity: usize) type {
    return ObservedStream(T, capacity, void);
}

/// An optional value-owned observer receives every emission before the
/// transient FIFO can overflow. Draining or clearing the FIFO preserves it.
pub fn ObservedStream(comptime T: type, comptime capacity: usize, comptime Observer: type) type {
    if (capacity == 0) @compileError("an observation stream needs at least one slot");
    return struct {
        const Self = @This();
        log: Observer = if (Observer == void) {} else .{},
        buffer: [capacity]T = undefined,
        read: usize = 0,
        write_at: usize = 0,
        len: usize = 0,
        dropped: u64 = 0,

        /// Keep the most recent observations, even if the host is suspended.
        pub fn emit(self: *Self, value: T) void {
            if (Observer != void) self.log.record(value);
            self.buffer[self.write_at] = value;
            self.write_at = (self.write_at + 1) % capacity;
            if (self.len < capacity) {
                self.len += 1;
            } else {
                self.read = self.write_at;
                self.dropped +|= 1;
            }
        }

        /// The two slices are the FIFO, split only at ring wrap. Borrowed
        /// until the next mutation.
        pub fn view(self: *const Self) [2][]const T {
            const n = @min(self.len, capacity - self.read);
            return .{ self.buffer[self.read..][0..n], self.buffer[0 .. self.len - n] };
        }

        pub fn pop(self: *Self) ?T {
            if (self.len == 0) return null;
            const i = self.read;
            self.read = (i + 1) % capacity;
            self.len -= 1;
            return self.buffer[i];
        }

        fn line(out: *std.Io.Writer, value: anytype) !void {
            try std.json.Stringify.value(value, .{}, out);
            try out.writeByte('\n');
        }

        /// Emit JSON Lines. Commit each record only after its newline. A
        /// failed destination may contain an incomplete line, so retry on
        /// a fresh writer or truncate that fragment first.
        pub fn write(self: *Self, out: *std.Io.Writer) std.Io.Writer.Error!void {
            if (self.dropped > 0) {
                try line(out, .{ .kind = "overflow", .dropped = self.dropped });
                self.dropped = 0;
            }
            while (self.len > 0) {
                try line(out, self.buffer[self.read]);
                _ = self.pop();
            }
        }

        pub fn clear(self: *Self) void {
            self.read = self.write_at;
            self.len = 0;
            self.dropped = 0;
        }
    };
}

test "stream wraps, counts overwritten events and retries incomplete lines" {
    const t = std.testing;
    var s = Stream(u32, 3){};
    for (0..11) |i| s.emit(@intCast(i));
    const view = s.view();
    try t.expectEqualSlices(u32, &.{8}, view[0]);
    try t.expectEqualSlices(u32, &.{ 9, 10 }, view[1]);
    try t.expectEqual(8, s.dropped);
    var buf: [128]u8 = undefined;
    var short = std.Io.Writer.fixed(buf[0..6]);
    try t.expectError(error.WriteFailed, s.write(&short));
    try t.expectEqual(8, s.dropped);
    const notice = "{\"kind\":\"overflow\",\"dropped\":8}\n";
    var partial = std.Io.Writer.fixed(buf[0 .. notice.len + 3]);
    try t.expectError(error.WriteFailed, s.write(&partial));
    try t.expectEqualStrings(notice ++ "8\n9", partial.buffered());
    try t.expectEqual(0, s.dropped);
    try t.expectEqual(2, s.len);
    var out = std.Io.Writer.fixed(&buf);
    try s.write(&out);
    try t.expectEqualStrings("9\n10\n", out.buffered());
    try t.expect(s.pop() == null);
    s.emit(11);
    s.clear();
    try t.expect(s.pop() == null);
    s.emit(12);
    try t.expectEqual(12, s.pop().?);
}
