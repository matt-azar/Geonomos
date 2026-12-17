//! Pair synthetic workloads with the standalone command, output and row APIs.
const std = @import("std");
const geo = @import("geonomos");
const ref = @import("reference");
const t = std.testing;
const Work = struct {
    ticket: u32,
    note: []const u8,

    pub fn validate(self: Work) !void {
        if (self.ticket == 0) return error.InvalidTicket;
    }
};

fn checkpoint(queue: anytype) ![]u8 {
    var out = std.Io.Writer.Allocating.init(t.allocator);
    defer out.deinit();
    try queue.writeState(&out.writer);
    return out.toOwnedSlice();
}

test "runtime comparison: commands own payloads and cross-load with stable IDs" {
    const a = t.allocator;
    const A = ref.commands.Queue(Work);
    const B = geo.commands.Queue(Work, .{});
    var old = A{};
    defer old.deinit(a);
    var new = B{};
    defer new.deinit(a);
    var label = "south\nfield".*;
    for (0..512) |i| {
        const action = Work{ .ticket = @intCast(i + 1), .note = &label };
        const time = 111 + (i * 17) % 25;
        try old.schedule(a, 70, &.{.{ .action = action, .tick = time }});
        try new.schedule(a, 70, &.{.{ .action = action, .tick = time }});
        label[0] +%= 1;
        if (label[0] > 'z') label[0] = 'a';
    }
    for (0..91) |_| {
        old.discard(a);
        new.discard(a);
    }
    const left = try checkpoint(&old);
    defer a.free(left);
    const right = try checkpoint(&new);
    defer a.free(right);
    try t.expectEqualSlices(u8, left, right);
    var x = try B.restore(a, left, 111);
    defer x.deinit(a);
    var y = try A.restore(a, right, 111);
    defer y.deinit(a);
    while (x.front()) |item| {
        const original = y.front().?;
        try t.expectEqual(original.id, item.id);
        try t.expectEqual(original.tick, item.tick);
        try t.expectEqualDeep(original.action, item.action);
        x.discard(a);
        y.discard(a);
    }
    try t.expect(y.front() == null);
}

test "runtime comparison: event streams wrap and report losses identically" {
    var reference = ref.events.Stream{};
    var port = geo.events.Stream(ref.events.Event, ref.events.capacity){};
    for (0..8000) |i| {
        const event = ref.events.Event{ .tick = i / 4, .id = i, .kind = .marker, .detail = "north\nbank" };
        reference.emit(event);
        port.emit(event);
        if (i % 3 == 0) try t.expectEqualDeep(reference.pop(), port.pop());
    }
    try t.expectEqual(reference.dropped, port.dropped);
    var a = std.Io.Writer.Allocating.init(t.allocator);
    defer a.deinit();
    var b = std.Io.Writer.Allocating.init(t.allocator);
    defer b.deinit();
    try reference.write(&a.writer);
    try port.write(&b.writer);
    try t.expectEqualStrings(a.written(), b.written());
}

test "runtime comparison: stable rows and holes through 10,000 edits" {
    var old: ref.rows.Table = undefined;
    old.init(5);
    defer old.deinit();
    var new = try geo.storage.Rows(f64).init(t.allocator, 5, 0);
    defer new.deinit();
    var rng = geo.rng.at(9, 2, 11, 8);
    for (0..10000) |i| {
        if (i % 5 < 2 and old.slots != 0) {
            const id = rng.below(@intCast(old.slots));
            old.remove(id);
            _ = new.remove(id);
        } else {
            const id = old.add();
            try t.expectEqual(id, try new.add());
            const a = old.row(@intCast(id)).?;
            const b = new.row(id).?;
            try t.expectEqualSlices(f64, a, b);
            a[i % 5] = @floatFromInt(i);
            b[i % 5] = a[i % 5];
        }
        try t.expectEqual(old.used, new.used);
        try t.expectEqual(old.slots, new.capacity());
        if (i % 103 == 0 or i == 9999) {
            try t.expectEqualSlices(u8, old.taken(), new.taken());
            try t.expectEqualSlices(f64, old.all(), new.all());
        }
    }
}

test "persistent history tracks unread notices independently of event delivery" {
    if (comptime !@hasField(ref.events.Stream, "log")) return error.SkipZigTest;
    var reference = ref.events.Stream{};
    var history = geo.notices.History(200, 96){};
    for (0..2100) |i| {
        const minor = i % 3 == 0;
        const event = ref.events.Event{ .tick = i / 2, .kind = if (minor) .storm_passed else .storm_started, .detail = "north" };
        reference.emit(event);
        const id = try history.append(.{ .tick = i / 2, .severity = if (minor) .success else .warning, .minor = minor, .text = "north" });
        if (i % 421 == 0) {
            reference.log.read();
            history.markRead();
        }
        if (i % 4 == 0) reference.clear();
        try t.expectEqual(reference.log.unread, history.unread);
        try t.expectEqual(reference.log.count(), history.count());
        try t.expectEqual(reference.log.total, id);
        for ([_]u64{ id, id -| 199, id -| 200 }) |serial| {
            const old = reference.log.find(serial);
            const row = history.find(serial);
            try t.expectEqual(old == null, row == null);
            if (old) |e| {
                try t.expectEqual(e.tick, row.?.tick);
                try t.expectEqualStrings(e.detail(), row.?.text());
                try t.expectEqual(e.display().minor, row.?.minor);
            }
        }
    }
}
