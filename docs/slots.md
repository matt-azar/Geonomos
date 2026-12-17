# Player save slots

Use `geo.slots.Store` when players need named saves, quick saves, autosaves or a **Continue** button. A single folder can hold several independent worlds. Listing it reads one 290-byte header and file metadata per slot. Only loading and replacement run the checkpoint validator.

The system follows the standalone game’s [save directory behavior](https://github.com/matt-azar/dinosaur-park/blob/0fc46c02882d7283ea657a120ea6b1f0b00cb339/engine/slots.zig). Geonomos owns its own directory format. The application owns the bytes inside each record, the meaning of its preview counters, the profile path and the save schedule.

## Store a world and continue

Use the same [schema](simulation.md#saves) for a world and its save directory. The store borrows the allocator, I/O runtime and open profile directory. The following code assumes those handles are named `allocator`, `io` and `profile_dir`.

```zig
const schema = geo.snapshot.Schema{ .name = "TREE".*, .version = 1 };
const Orchard = geo.World(u64, u8, u8, schema);
const store = geo.slots.Store{
    .allocator = allocator,
    .io = io,
    .dir = profile_dir,
    .schema = schema,
    .validate = geo.slots.worldValidator(Orchard),
};

var game = try Orchard.init(allocator, 15, 73, 12);
defer game.deinit();
const world_id = store.newId();
const bytes = try game.save(allocator, store.limits);
defer allocator.free(bytes);
const manual = try store.put(bytes, .{ .world = world_id, .name = "South Orchard" });
_ = try store.put(bytes, .{
    .world = world_id,
    .kind = .quick,
    .manual_id = manual.slot.id,
});

if (try store.latest(.{ .world = world_id })) |loaded| {
    defer allocator.free(loaded.bytes);
    const next = try Orchard.load(allocator, loaded.bytes, store.limits);
    game.deinit();
    game = next;
}
```

Create a world ID once per new game. On resume, carry forward `loaded.entry.slot.world` and `loaded.entry.slot.manual_id`. Two games can have the same initial seed and independent save histories. Pass `.{}` to `latest` to continue the newest loadable game in the profile or `.{ .world = world_id, .kind = .quick }` for a quick load. A null result means no matching checkpoint passed the checks.

For a browser, use `const rows = try store.list()` and `defer allocator.free(rows)`. Each entry owns its label. Use `entry.name()` while the entry lives. The preview includes `tick`, `seed` and four signed `counters`. Results sort by save time in nanoseconds since the Unix epoch, newest first, with the slot ID as a tie breaker. A damaged header has no reliable timestamp or world ID. A damaged row stays visible so the player can choose to delete it.

## Confirm a change

Keep a copy of the selected entry until the player confirms. Each write creates a fresh generation, including saves with identical contents.

- `store.read(entry)` returns an owned checkpoint. Free it through the store allocator.
- `store.put(bytes, .{ .world = world_id, .replace = entry, .name = "West grove" })` requires a readable manual slot from the same world. The returned entry replaces the old one in your UI.
- `store.delete(entry)` rechecks the directory record before deletion. Refresh after `error.StaleSlot` or `error.FileNotFound`.
- `.quick`, `.auto` and `.exit` each reuse their own newest valid slot within a world. Rejected generations remain available for recovery. Manual overwrites cannot target an automatic save.
- Names are UTF-8, capped at 96 bytes on a code point boundary. Path separators and ASCII controls become spaces. Duplicate names receive numbered suffixes using ASCII case-insensitive comparisons. Only a random, nonzero 128-bit ID becomes a filename.

## Validation and recovery

`worldValidator(T)` runs the full `T.load` and releases its temporary owner. For additional game rules or a custom format, supply a `geo.slots.Validator`. It receives an allocator, checkpoint bytes and snapshot limits. Decode without changing live state. Return a deterministic `Preview`, `error.InvalidCheckpoint` for rejected data or `error.OutOfMemory` for allocation failures. Validate on a separate candidate before replacing the running session. Keep the callback free of slot writes because replacement can invoke it under a writer lock.

The directory record uses the `GEO1` snapshot envelope with tag `SLOT`, version 1 and a CRC-32. The checkpoint follows immediately. A complete read checks the length, SHA-256 of the checkpoint, validator result and all preview fields. The checks detect damage and mismatches. They provide no publisher authentication. A same-length payload change can pass a directory scan. `latest` skips files that fail the full check and tries older saves, preserving every rejected file. A recognizable future directory version or a different application schema stays outside the active listing.

`limits.bytes` caps each checkpoint before allocation and defaults to 64 MiB. The validator enforces any additional decoding limits. `max_entries` defaults to 4,096 matching rows including damaged entries. A new save at capacity returns `error.DirectoryFull`. Valid replacements still work. Writers share an advisory lock and sync a temporary file in the same directory before publishing it atomically. Store profiles in a private directory on a filesystem that supports locking and atomic file replacement.

## Compare with the standalone game

Use Zig 0.17.1 and a trusted source archive at `0fc46c02882d7283ea657a120ea6b1f0b00cb339`.

```sh
zig test src/slots.zig
tools/compare-slots.sh /path/to/game-source-root
```

The comparison builds an isolated copy of the original directory, writer and parser. It supplies tiny synthetic table sections through the original writer, then passes the same bytes to both stores in separate temporary profiles. It checks duplicate and truncated labels, preview time and seed, automatic save replacement, manual links, stale and protected operations, recovery after truncation and byte-identical checkpoint reads. The fixture exercises storage behavior only. A real game loader and its schema migrations need their own integration tests.
