# Commands and observations

Use `geo.commands.Queue` to keep scheduled input through a save and restart. A [depot](depot.md) can book a gate opening now and dispatch the van on tick 25. The UI can return its input buffers immediately after scheduling.

```zig
const std = @import("std");
const geo = @import("geonomos");

const Delivery = struct {
    address: []const u8,
    pub fn validate(self: Delivery) !void {
        if (self.address.len == 0) return error.MissingAddress;
    }
};

test "resume with a delivery pending" {
    const Orders = geo.commands.Queue(Delivery, .{});
    const a = std.testing.allocator;
    var orders = Orders{};
    defer orders.deinit(a);
    try orders.schedule(a, 1, &.{.{ .tick = 25, .action = .{ .address = "Mill" } }});

    var bytes = std.Io.Writer.Allocating.init(a);
    defer bytes.deinit();
    try orders.writeState(&bytes.writer);
    var resumed = try Orders.restore(a, bytes.written(), 16);
    defer resumed.deinit(a);
    try std.testing.expect(resumed.due(24) == null);
    const next = resumed.due(25).?;
    try std.testing.expectEqualStrings("Mill", next.action.address);
    resumed.discard(a);
}
```

## Apply a batch

- Use one allocator throughout the queue's lifetime. Choose a finite record or tagged union that round-trips through Zig JSON. Use immutable slices for variable-length data, integers up to 64 bits and a pure `validate` method. Validate any application limits and reject non-finite numbers there.
- Schedule requests for the current or a future tick. A failed batch leaves all prior requests and IDs intact. The default limits are 4,096 pending commands and 4 MiB of encoded payload across the queue. The queue also allocates space for its records and parsed values.
- At a tick boundary, process `due(tick)` until it returns null. Records execute by tick, then by increasing submission ID. Check game rules against the world at execution time. Call `discard` after handling each record, including gameplay refusals. Use `cancel(id)` to withdraw a pending request. Copy any strings or arrays you want to keep before releasing their command.
- Include `writeState` in the game's versioned [snapshot](simulation.md#saves). Restore with the saved tick and the same action schema. The loader checks ordering, unique IDs, remaining lengths and canonical JSON. Changing action field names, order or defaults can require a migration.

## Separate work from notifications

Use `geo.events.Queue(T)` for internal scheduled events with value payloads. Use `geo.events.Stream(T, capacity)` to report observations to a slower consumer. Each `emit` copies one value. Keep any borrowed data alive until consumed. When full, the stream replaces the oldest event and increments `dropped`. `view()` returns two slices in reading order until the next mutation. `write` drains JSON Lines and reports overflow first. Keep authoritative decisions in simulation state so a stalled observer cannot lose work.

For kernels that use physical row numbers, `geo.storage.Rows(T)` keeps fixed-width rows in one allocation and a separate occupancy mask. `remove` leaves other indices unchanged. `add` reuses the lowest free slot and fills every column. Check `taken()` when scanning `all()` and reacquire both slices after growth. Use [generational IDs](simulation.md) for references that must survive reuse.
