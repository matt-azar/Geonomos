//! Saved player messages independent of the transient event stream.
const std = @import("std");
const snap = @import("snapshot.zig");
pub const Severity = enum(u8) { info, success, warning, alert };
pub const Message = struct {
    tick: u64,
    severity: Severity = .info,
    subject: ?u64 = null,
    minor: bool = false,
    text: []const u8,
};

/// Storage is inline. Use the same capacity and byte budget for restore.
pub fn History(comptime capacity: u16, comptime bytes: u16) type {
    if (capacity == 0 or bytes == 0) @compileError("nonempty history required");
    return struct {
        const Self = @This();
        pub const Entry = struct {
            tick: u64,
            severity: Severity,
            subject: ?u64,
            minor: bool,
            size: u16,
            buffer: [bytes]u8,
            pub fn text(self: *const Entry) []const u8 {
                return self.buffer[0..self.size];
            }
        };
        rows: [capacity]Entry = undefined,
        total: u64 = 0,
        read_at: u64 = 0,
        unread: u16 = 0,

        pub fn count(self: *const Self) usize {
            return @intCast(@min(capacity, self.total));
        }
        pub fn markRead(self: *Self) void {
            self.read_at = self.total;
            self.unread = 0;
        }
        pub fn find(self: *const Self, id: u64) ?*const Entry {
            if (id == 0 or id > self.total or self.total - id >= capacity) return null;
            return &self.rows[(id - 1) % capacity];
        }
        pub fn append(self: *Self, msg: Message) !u64 {
            if (self.total == std.math.maxInt(u64)) return error.IdExhausted;
            if (self.find(self.total)) |last| if (msg.tick < last.tick) return error.InvalidTick;
            if (msg.text.len > bytes or !std.unicode.utf8ValidateSlice(msg.text)) return error.InvalidMessage;
            var entry = Entry{ .tick = msg.tick, .subject = msg.subject, .severity = msg.severity, .minor = msg.minor, .size = @intCast(msg.text.len), .buffer = undefined };
            @memcpy(entry.buffer[0..msg.text.len], msg.text);
            const dest = &self.rows[self.total % capacity];
            if (self.total - self.read_at >= capacity and !dest.minor) self.unread -= 1;
            dest.* = entry;
            self.total += 1;
            if (!msg.minor) self.unread += 1;
            return self.total;
        }
        pub fn write(self: *const Self, out: *snap.Encoder) !void {
            try out.write(self.total);
            try out.write(@as(u16, @intCast(@min(capacity, self.total - self.read_at))));
            for (0..self.count()) |i| {
                const entry = self.find(self.total - self.count() + i + 1).?;
                try out.write(entry.tick);
                try out.write(entry.severity);
                try out.write(entry.subject);
                try out.write(entry.minor);
                try out.writeBytes(entry.text());
            }
        }
        pub fn restore(in: *snap.Decoder, now: u64) !Self {
            const total = try in.read(u64);
            const recent = try in.read(u16);
            const n = @min(total, capacity);
            if (recent > n) return error.InvalidHistory;
            var result = Self{};
            // Rebuild by serial number without inspecting uninitialized slots.
            for (0..n) |i| {
                const tick = try in.read(u64);
                if (tick > now) return error.InvalidTick;
                _ = try result.append(.{ .tick = tick, .severity = try in.read(Severity), .subject = try in.read(?u64), .minor = try in.read(bool), .text = try in.readBytes(bytes) });
                if (i + 1 == n - recent) result.markRead();
            }
            if (total > n) std.mem.rotate(Entry, &result.rows, capacity - total % capacity);
            result.total = total;
            result.read_at = total - recent;
            return result;
        }
    };
}
const t = std.testing;
test "unread excludes quiet rows, owns text and survives multiple wraps and restart" {
    const H = History(3, 8);
    var h = H{};
    for (0..7) |i| _ = try h.append(.{ .tick = i, .minor = i % 2 == 0, .text = "note" });
    try t.expectEqual(1, h.unread);
    try t.expect(h.find(4) == null);
    h.markRead();
    var msg = "storm".*;
    const id = try h.append(.{ .tick = 7, .severity = .alert, .text = &msg });
    msg[0] = 'x';
    try t.expectError(error.InvalidTick, h.append(.{ .tick = 6, .text = "old" }));
    try t.expectError(error.InvalidMessage, h.append(.{ .tick = 8, .text = "too large" }));
    const schema = snap.Schema{ .name = "NEWS".*, .version = 1 };
    var out = try snap.Encoder.init(t.allocator, schema, 1024);
    defer out.deinit();
    try h.write(&out);
    const data = try out.finish();
    defer t.allocator.free(data);
    var input = try snap.Decoder.init(data, schema, 1024);
    var copy = try H.restore(&input, 7);
    try input.finish();
    try t.expectEqualStrings("storm", copy.find(id).?.text());
    try t.expectEqual(1, copy.unread);
    for (6..9) |i| try t.expectEqual(i - 1, copy.find(i).?.tick);
    for (8..11) |i| _ = try copy.append(.{ .tick = i, .minor = true, .text = "ok" });
    try t.expectEqual(0, copy.unread);
    input = try snap.Decoder.init(data, schema, 1024);
    try t.expectError(error.InvalidTick, H.restore(&input, 6));
}
