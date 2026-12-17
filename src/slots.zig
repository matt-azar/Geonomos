//! Profile-local player saves. A checked, fixed-size directory record wraps
//! a game-owned checkpoint. Browsing never runs the game loader.
const std = @import("std");
const snapshot = @import("snapshot.zig");
const Allocator = std.mem.Allocator;
const Io = std.Io;
const Sha256 = std.crypto.hash.sha2.Sha256;
const Text = []const u8;

pub const Id = u128;
pub const Kind = enum(u8) { manual, quick, auto, exit };
pub const name_limit = 96;
pub const Preview = struct {
    tick: u64,
    seed: u64,
    /// The game decides which four counters to display, including their units.
    counters: [4]i64 = @splat(0),
};

pub const ValidationError = error{ OutOfMemory, InvalidCheckpoint };
/// Derive a reproducible preview from the actual checkpoint. This callback
/// must leave the running simulation unchanged, including on failure.
pub const Validator = *const fn (Allocator, Text, snapshot.Limits) ValidationError!Preview;

/// Use the complete World.load checks for games without extra invariants.
pub fn worldValidator(comptime World: type) Validator {
    return struct {
        fn check(a: Allocator, data: Text, limits: snapshot.Limits) ValidationError!Preview {
            var world = World.load(a, data, limits) catch |err| switch (err) {
                error.OutOfMemory => return error.OutOfMemory,
                else => return error.InvalidCheckpoint,
            };
            defer world.deinit();
            return .{ .tick = world.clock.tick, .seed = world.seed };
        }
    }.check;
}

const envelope = snapshot.Schema{ .name = "SLOT".*, .version = 1 };
pub const header_size = 290;

pub const Slot = struct {
    schema: snapshot.Schema,
    id: Id,
    world: Id,
    /// For automatic saves, the manual save selected when writing, or zero.
    manual_id: Id,
    generation: Id,
    saved_ns: i128,
    kind: Kind,
    preview: Preview,
    length: u32,
    digest: [Sha256.digest_length]u8,
    label: Label,
};

/// Keep this value intact while waiting for a player's confirmation.
pub const Entry = struct {
    slot: Slot,
    damaged: bool = false,
    /// Additional identity when no complete checkpoint is available.
    damage: ?struct { size: u64, modified: i96, inode: Io.File.INode } = null,

    pub fn name(self: *const Entry) Text {
        return if (self.slot.label.len == 0) "Damaged save" else self.slot.label.text();
    }

    fn newest(_: void, a: Entry, b: Entry) bool {
        if (a.slot.saved_ns == b.slot.saved_ns) return a.slot.id > b.slot.id;
        return a.slot.saved_ns > b.slot.saved_ns;
    }

    fn alphabetical(_: void, a: Entry, b: Entry) bool {
        return std.ascii.lessThanIgnoreCase(a.name(), b.name());
    }

    fn compare(key: Text, row: Entry) std.math.Order {
        return std.ascii.orderIgnoreCase(key, row.name());
    }
};

pub const Request = struct {
    world: Id,
    kind: Kind = .manual,
    name: Text = "",
    manual_id: Id = 0,
    /// Only manual saves can name a target for replacement.
    replace: ?Entry = null,
};

pub const Filter = struct { world: ?Id = null, kind: ?Kind = null };
pub const Loaded = struct { entry: Entry, bytes: []u8 };

const suffix = ".geoslot";
pub fn filename(id: Id) [32 + suffix.len]u8 {
    var path: [32 + suffix.len]u8 = undefined;
    _ = std.fmt.bufPrint(&path, "{x:0>32}" ++ suffix, .{id}) catch unreachable;
    return path;
}

fn parseId(path: Text) ?Id {
    if (path.len != 32 + suffix.len or !std.mem.endsWith(u8, path, suffix)) return null;
    for (path[0..32]) |ch| switch (ch) {
        'a'...'f', '0'...'9' => {},
        else => return null,
    };
    const id = std.fmt.parseInt(Id, path[0..32], 16) catch return null;
    return if (id == 0) null else id;
}

const Label = struct {
    len: u8 = 0,
    bytes: [name_limit]u8 = @splat(0),

    fn text(self: *const Label) Text {
        return self.bytes[0..self.len];
    }

    fn separator(ch: u8) bool {
        return std.ascii.isControl(ch) or ch == '/' or ch == '\\' or ch == ' ';
    }

    fn valid(self: *const Label) bool {
        if (self.len == 0 or self.len > name_limit) return false;
        if (!std.unicode.utf8ValidateSlice(self.text())) return false;
        for (self.text()) |c| if (c != ' ' and separator(c)) return false;
        return true;
    }

    fn from(raw: Text) !Label {
        const utf8 = try std.unicode.Utf8View.init(raw);
        var it = utf8.iterator();
        var label = Label{};
        var pending: usize = 0;
        while (it.nextCodepointSlice()) |cp| {
            if (separator(cp[0])) {
                pending = @intFromBool(label.len > 0);
                continue;
            }
            const end = label.len + pending + cp.len;
            if (end > name_limit) break;
            if (pending != 0) label.bytes[label.len] = ' ';
            @memcpy(label.bytes[end - cp.len .. end], cp);
            label.len = @intCast(end);
            pending = 0;
        }
        return label;
    }

    fn unique(base: Label, entries: []const Entry, id: Id) !Label {
        var candidate = base;
        // Two suffixes may produce the same result if the original title
        // already ends in a numbered suffix at the byte limit.
        for (0..entries.len + 2) |n| {
            if (n > 0) {
                var buf: [32]u8 = undefined;
                const tail = try std.fmt.bufPrint(&buf, " ({d})", .{n + 1});
                var end = @min(base.len, name_limit - tail.len);
                while (end < base.len and (base.bytes[end] & 0xc0) == 0x80) end -= 1;
                candidate = .{ .len = @intCast(end + tail.len) };
                @memcpy(candidate.bytes[0..end], base.bytes[0..end]);
                @memcpy(candidate.bytes[end..][0..tail.len], tail);
            }
            const key = candidate.text();
            const first = std.sort.lowerBound(Entry, entries, key, Entry.compare);
            for (entries[first..]) |other| {
                if (Entry.compare(key, other) != .eq) return candidate;
                if (other.slot.id != id) break;
            } else return candidate;
        }
        return error.NameExhausted;
    }
};

fn title(request: Request, parent: ?*const Entry) !Label {
    const chosen = try Label.from(request.name);
    if (chosen.len != 0) return chosen;
    const fallback = switch (request.kind) {
        .manual => "Untitled",
        .auto => "Autosave",
        .quick => "Quick save",
        .exit => "Last visit",
    };
    if (parent) |row| {
        var buf: [name_limit + 24]u8 = undefined;
        return Label.from(try std.fmt.bufPrint(&buf, "{s} • {s}", .{ fallback, row.name() }));
    }
    return Label.from(fallback);
}

fn digest(bytes: Text) [32]u8 {
    var result: [32]u8 = undefined;
    Sha256.hash(bytes, &result, .{});
    return result;
}

fn encode(a: Allocator, slot: Slot) ![]u8 {
    var encoder = try snapshot.Encoder.init(a, envelope, header_size);
    defer encoder.deinit();
    try encoder.write(slot);
    const header = try encoder.finish();
    std.debug.assert(header.len == header_size);
    return header;
}

fn decode(bytes: Text, id: Id) !Slot {
    var decoder = try snapshot.Decoder.init(bytes, envelope, header_size);
    const slot = try decoder.read(Slot);
    try decoder.finish();
    if (slot.id != id or slot.world == 0 or slot.generation == 0 or
        (slot.kind == .manual) != (slot.manual_id == id) or slot.length == 0 or
        !slot.label.valid()) return error.InvalidHeader;
    return slot;
}

pub const Store = struct {
    allocator: Allocator,
    io: Io,
    /// Borrowed profile directory. Each scan opens its own iterator.
    dir: Io.Dir,
    schema: snapshot.Schema,
    validate: Validator,
    limits: snapshot.Limits = .{},
    max_entries: usize = 4096,

    pub fn newId(self: Store) Id {
        var id: Id = 0;
        while (id == 0) self.io.random(std.mem.asBytes(&id));
        return id;
    }

    fn open(self: Store, id: Id) !Io.File {
        if (id == 0) return error.InvalidId;
        return self.dir.openFile(self.io, &filename(id), .{ .follow_symlinks = false, .allow_directory = false });
    }

    fn inspect(self: Store, file: Io.File, id: Id) !Entry {
        var buffer: [header_size]u8 = undefined;
        const n = try file.readPositionalAll(self.io, &buffer, 0);
        if (n >= 12 and std.mem.eql(u8, buffer[0..8], "GEO1SLOT") and
            std.mem.readInt(u32, buffer[8..12], .little) != envelope.version) return error.IncompatibleSlot;
        const stat = try file.stat(self.io);
        // Keep unreadable records visible. Use the header's fingerprint in
        // place of a payload digest when the directory record itself is bad.
        const slot = decode(buffer[0..n], id) catch Slot{
            .schema = self.schema,
            .id = id,
            .world = 0,
            .manual_id = 0,
            .generation = 0,
            .saved_ns = 0,
            .kind = .manual,
            .preview = .{ .tick = 0, .seed = 0 },
            .length = 0,
            .digest = digest(buffer[0..n]),
            .label = .{},
        };
        if (!std.meta.eql(slot.schema, self.schema)) return error.IncompatibleSlot;
        if (slot.length != 0 and stat.size == header_size + @as(u64, slot.length)) return .{ .slot = slot };
        return .{ .slot = slot, .damaged = true, .damage = .{
            .size = stat.size,
            .modified = stat.mtime.toNanoseconds(),
            .inode = stat.inode,
        } };
    }

    fn current(self: Store, id: Id) !Entry {
        const file = try self.open(id);
        defer file.close(self.io);
        return self.inspect(file, id);
    }

    /// Return a newest-first directory listing. Free it with self.allocator.
    /// A good header cannot by itself guarantee that the payload is intact.
    pub fn list(self: Store) ![]Entry {
        var result: std.ArrayList(Entry) = .empty;
        defer result.deinit(self.allocator);
        const dir = try self.dir.openDir(self.io, ".", .{ .iterate = true });
        defer dir.close(self.io);
        var entries = dir.iterate();
        while (try entries.next(self.io)) |file| {
            if (file.kind != .file) continue;
            const id = parseId(file.name) orelse continue;
            const row = self.current(id) catch |err| switch (err) {
                error.IncompatibleSlot, error.FileNotFound, error.AccessDenied, error.PermissionDenied, error.InputOutput, error.IsDir, error.WouldBlock, error.SymLinkLoop => continue,
                else => return err,
            };
            if (result.items.len == self.max_entries) return error.DirectoryFull;
            try result.append(self.allocator, row);
        }
        std.mem.sort(Entry, result.items, {}, Entry.newest);
        return result.toOwnedSlice(self.allocator);
    }

    /// Verify the same generation, exact byte count, digest and all preview
    /// fields. The caller owns the returned checkpoint.
    pub fn read(self: Store, row: Entry) ![]u8 {
        if (row.damaged) return error.DamagedSlot;
        const slot = row.slot;
        const file = try self.open(slot.id);
        defer file.close(self.io);
        const disk = try self.inspect(file, slot.id);
        if (disk.damaged) return error.DamagedSlot;
        if (!std.meta.eql(row, disk)) return error.StaleSlot;
        if (slot.length > self.limits.bytes) return error.TooLarge;
        const bytes = try self.allocator.alloc(u8, slot.length);
        errdefer self.allocator.free(bytes);
        if (try file.readPositionalAll(self.io, bytes, header_size) != bytes.len or
            !std.meta.eql(digest(bytes), slot.digest)) return error.DamagedSlot;
        const preview = try self.validate(self.allocator, bytes, self.limits);
        if (!std.meta.eql(slot.preview, preview)) return error.DamagedSlot;
        return bytes;
    }

    fn candidate(self: Store, row: Entry) !?[]u8 {
        if (row.damaged) return null;
        return self.read(row) catch |err| switch (err) {
            error.FileNotFound, error.StaleSlot, error.DamagedSlot, error.InvalidCheckpoint, error.IncompatibleSlot, error.TooLarge => null,
            error.AccessDenied, error.PermissionDenied, error.InputOutput, error.IsDir, error.WouldBlock, error.SymLinkLoop => null,
            else => return err,
        };
    }

    /// Return the newest checkpoint that passes the loader, skipping broken
    /// or stale files without modifying them. Free loaded.bytes after use.
    pub fn latest(self: Store, filter: Filter) !?Loaded {
        const rows = try self.list();
        defer self.allocator.free(rows);
        for (rows) |row| {
            if (filter.world) |world| if (row.slot.world != world) continue;
            if (filter.kind) |kind| if (row.slot.kind != kind) continue;
            if (try self.candidate(row)) |bytes| return .{ .entry = row, .bytes = bytes };
        }
        return null;
    }

    fn lock(self: Store) !Io.File {
        return self.dir.createFile(self.io, ".geoslot.lock", .{
            .lock = .exclusive,
            .truncate = false,
            .resolve_beneath = true,
        });
    }

    fn destination(self: Store, req: Request, rows: []const Entry) !?Id {
        if (req.replace) |old| {
            if (req.kind != .manual or old.slot.kind != .manual) return error.ProtectedSlot;
            if (old.slot.world != req.world) return error.WrongWorld;
            self.allocator.free(try self.read(old));
            return old.slot.id;
        }
        if (req.kind == .manual) return null;
        // Reuse only a readable generation. A truncated or corrupted
        // automatic save remains available for separate recovery.
        for (rows) |row| {
            if (row.slot.kind != req.kind or row.slot.world != req.world) continue;
            const bytes = try self.candidate(row) orelse continue;
            self.allocator.free(bytes);
            return row.slot.id;
        }
        return null;
    }

    /// Serialize cooperating writers. Publish a fully synced file only
    /// after validation, name selection and stale-generation checks pass.
    pub fn put(self: Store, bytes: Text, req: Request) !Entry {
        if (req.world == 0) return error.InvalidId;
        if (bytes.len == 0) return error.InvalidCheckpoint;
        if (bytes.len > self.limits.bytes or bytes.len > std.math.maxInt(u32)) return error.TooLarge;
        const preview = try self.validate(self.allocator, bytes, self.limits);
        const writer = try self.lock();
        defer writer.close(self.io);
        const rows = try self.list();
        defer self.allocator.free(rows);
        const replace = try self.destination(req, rows);
        if (replace == null and rows.len >= self.max_entries) return error.DirectoryFull;
        const id = replace orelse self.newId();

        std.mem.sort(Entry, rows, {}, Entry.alphabetical);
        var parent: ?*const Entry = null;
        if (req.kind != .manual and req.manual_id != 0) {
            for (rows) |*row| {
                if (!row.damaged and row.slot.world == req.world and row.slot.kind == .manual and row.slot.id == req.manual_id) {
                    parent = row;
                    break;
                }
            }
        }
        const base = try title(req, parent);
        const slot = Slot{
            .schema = self.schema,
            .id = id,
            .world = req.world,
            .generation = self.newId(),
            .manual_id = if (req.kind == .manual) id else if (parent) |p| p.slot.id else 0,
            .saved_ns = Io.Timestamp.now(self.io, .real).toNanoseconds(),
            .kind = req.kind,
            .preview = preview,
            .length = @intCast(bytes.len),
            .label = try base.unique(rows, id),
            .digest = digest(bytes),
        };
        const header = try encode(self.allocator, slot);
        defer self.allocator.free(header);
        const path = filename(id);
        var temp = try self.dir.createFileAtomic(self.io, &path, .{ .replace = replace != null });
        defer temp.deinit(self.io);
        try temp.file.writeStreamingAll(self.io, header);
        try temp.file.writeStreamingAll(self.io, bytes);
        try temp.file.sync(self.io);
        if (replace != null) try temp.replace(self.io) else try temp.link(self.io);
        return .{ .slot = slot };
    }

    pub fn delete(self: Store, row: Entry) !void {
        const writer = try self.lock();
        defer writer.close(self.io);
        if (!std.meta.eql(row, try self.current(row.slot.id))) return error.StaleSlot;
        try self.dir.deleteFile(self.io, &filename(row.slot.id));
    }
};

const t = std.testing;
const test_schema = snapshot.Schema{ .name = "TREE".*, .version = 9 };
const Orchard = @import("world.zig").World(u64, u8, u8, test_schema);

fn orchardPreview(a: Allocator, bytes: Text, limits: snapshot.Limits) ValidationError!Preview {
    var preview = try worldValidator(Orchard)(a, bytes, limits);
    if (preview.seed == 0) return error.InvalidCheckpoint;
    preview.counters[0] = -30;
    return preview;
}

fn storeIn(dir: Io.Dir) Store {
    return .{ .allocator = t.allocator, .io = t.io, .dir = dir, .schema = test_schema, .validate = orchardPreview };
}

fn checkpoint(tick: u64, seed: u64) ![]u8 {
    var world = try Orchard.init(t.allocator, 15, seed, 12);
    defer world.deinit();
    world.clock.tick = tick;
    _ = try world.entities.spawn(7);
    _ = try world.scheduleAfter(5, 1);
    return world.save(t.allocator, .{});
}

test "directory previews and manual confirmations follow the exact generation" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = storeIn(tmp.dir);
    const bytes = try checkpoint(301, 55);
    defer t.allocator.free(bytes);
    const world = store.newId();
    const first = try store.put(bytes, .{ .world = world, .name = "South Orchard" });
    try t.expectEqual(world, first.slot.world);
    try t.expectEqual(first.slot.id, first.slot.manual_id);
    try t.expectEqual(301, first.slot.preview.tick);
    try t.expectEqual(55, first.slot.preview.seed);
    try t.expectEqual(-30, first.slot.preview.counters[0]);
    const listing = try store.list();
    defer t.allocator.free(listing);
    try t.expectEqual(1, listing.len);
    try t.expectEqualDeep(first, listing[0]);

    const changed = try store.put(bytes, .{ .world = world, .name = first.name(), .replace = first });
    try t.expectEqual(first.slot.id, changed.slot.id);
    try t.expect(first.slot.generation != changed.slot.generation);
    try t.expectEqualStrings(first.name(), changed.name());
    try t.expectError(error.StaleSlot, store.read(first));
    try t.expectError(error.StaleSlot, store.delete(listing[0]));
    try t.expectError(error.StaleSlot, store.put(bytes, .{ .world = world, .replace = first }));
    try t.expectError(error.WrongWorld, store.put(bytes, .{ .world = store.newId(), .replace = changed }));

    const bad = try checkpoint(777, 0);
    defer t.allocator.free(bad);
    try t.expectError(error.InvalidCheckpoint, store.put(bad, .{ .world = world, .replace = changed }));
    const restored = try store.read(changed);
    defer t.allocator.free(restored);
    try t.expectEqualSlices(u8, bytes, restored);
    try store.delete(changed);
    try t.expect(try store.latest(.{}) == null);
}

test "label sanitization never uses user text as a file name or splits UTF-8" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = storeIn(tmp.dir);
    const data = try checkpoint(1, 838);
    defer t.allocator.free(data);
    const id = store.newId();
    try t.expectError(error.InvalidUtf8, store.put(data, .{ .world = id, .name = "bad\xff" }));
    const first = try store.put(data, .{ .world = id, .name = " \tValley///\\South / " });
    const next = try store.put(data, .{ .world = id, .name = "valley south" });
    try t.expectEqualStrings("Valley South", first.name());
    try t.expectEqualStrings("valley south (2)", next.name());
    try t.expectEqual(first.slot.id, parseId(&filename(first.slot.id)).?);
    const wide = @as([91]u8, @splat('x')) ++ "ééé";
    const long = try store.put(data, .{ .world = id, .name = wide });
    const other = try store.put(data, .{ .world = id, .name = wide });
    try t.expectEqual(95, long.name().len);
    try t.expectEqualStrings(wide[0..91] ++ " (2)", other.name());
    const numbered = @as([92]u8, @splat('x')) ++ " (2)";
    _ = try store.put(data, .{ .world = id, .name = numbered });
    const serial = try store.put(data, .{ .world = id, .name = numbered });
    try t.expectEqualStrings(numbered[0..92] ++ " (3)", serial.name());
    const empty = try store.put(data, .{ .world = id, .name = " / " });
    try t.expectEqualStrings("Untitled", empty.name());
}

fn change(dir: Io.Dir, id: Id, offset: u64, bytes: Text) !void {
    const file = try dir.openFile(t.io, &filename(id), .{ .mode = .write_only });
    defer file.close(t.io);
    try file.writePositionalAll(t.io, bytes, offset);
}

test "quick, automatic and exit records rotate per world, preserving corrupted saves" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = storeIn(tmp.dir);
    const first = try checkpoint(7, 1234);
    defer t.allocator.free(first);
    const next = try checkpoint(11, 1234);
    defer t.allocator.free(next);
    const world = store.newId();
    const home = try store.put(first, .{ .world = world, .name = "Farm" });
    const quick = Request{ .world = world, .kind = .quick, .manual_id = home.slot.id };
    const one = try store.put(first, quick);
    const two = try store.put(next, quick);
    try t.expectEqual(one.slot.id, two.slot.id);
    try t.expectEqual(home.slot.id, two.slot.manual_id);
    try t.expectEqualStrings("Quick save • Farm", two.name());
    try t.expectError(error.ProtectedSlot, store.put(next, .{ .world = world, .replace = two }));
    try t.expectError(error.ProtectedSlot, store.put(next, .{ .world = world, .replace = home, .kind = .auto }));
    try t.expectError(error.StaleSlot, store.read(one));
    try change(tmp.dir, two.slot.id, header_size, "broken");
    // Header scans remain cheap even when the checkpoint itself is corrupt.
    try t.expectEqualDeep(two, try store.current(two.slot.id));
    try t.expectError(error.DamagedSlot, store.read(two));
    try t.expect(try store.latest(.{ .world = world, .kind = .quick }) == null);
    const fallback = (try store.latest(.{ .world = world })).?;
    defer t.allocator.free(fallback.bytes);
    try t.expectEqualDeep(home, fallback.entry);
    try t.expectEqualSlices(u8, first, fallback.bytes);

    const fresh = try store.put(next, quick);
    try t.expect(fresh.slot.id != two.slot.id);
    try t.expectError(error.DamagedSlot, store.read(two));
    const again = try store.put(first, quick);
    try t.expectEqual(fresh.slot.id, again.slot.id);
    const separate = try store.put(next, .{ .world = store.newId(), .kind = .quick, .manual_id = home.slot.id });
    try t.expectEqual(0, separate.slot.manual_id);
    try t.expect(separate.slot.id != fresh.slot.id);
    const auto = try store.put(next, .{ .world = world, .kind = .auto });
    const exit = try store.put(next, .{ .world = world, .kind = .exit });
    try t.expect(auto.slot.id != exit.slot.id and auto.slot.id != fresh.slot.id);
    const last = (try store.latest(.{ .world = world, .kind = .quick })).?;
    defer t.allocator.free(last.bytes);
    try t.expectEqualDeep(again, last.entry);
    try t.expectEqualSlices(u8, first, last.bytes);
}

test "damaged directory records stay deletable and future versions remain untouched" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = storeIn(tmp.dir);
    const bytes = try checkpoint(5, 9);
    defer t.allocator.free(bytes);
    const req = Request{ .world = store.newId(), .kind = .auto };
    const original = try store.put(bytes, req);
    const path = filename(original.slot.id);
    const header = try encode(t.allocator, original.slot);
    defer t.allocator.free(header);
    try tmp.dir.writeFile(t.io, .{ .sub_path = &path, .data = header });
    const truncated = try store.current(original.slot.id);
    try t.expect(truncated.damaged);
    try t.expectEqualDeep(original.slot, truncated.slot);
    try t.expectError(error.DamagedSlot, store.read(truncated));
    const fresh = try store.put(bytes, req);
    try t.expect(fresh.slot.id != original.slot.id);

    try tmp.dir.writeFile(t.io, .{ .sub_path = &path, .data = "broken header" });
    try t.expectError(error.StaleSlot, store.delete(truncated));
    const broken = try store.current(original.slot.id);
    try t.expect(broken.damaged);
    try t.expectEqualStrings("Damaged save", broken.name());
    try store.delete(broken);

    const future = "GEO1SLOT\x02\x00\x00\x00";
    try tmp.dir.writeFile(t.io, .{ .sub_path = &filename(fresh.slot.id), .data = future });
    try t.expectError(error.IncompatibleSlot, store.delete(fresh));
    try tmp.dir.writeFile(t.io, .{ .sub_path = &filename(0), .data = "zero" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "Offsite.geoslot", .data = "extra" });
    try tmp.dir.writeFile(t.io, .{ .sub_path = "0000000000000000000000000000000F.geoslot", .data = "case" });
    if (@import("builtin").os.tag == .linux) try tmp.dir.symLink(t.io, "Offsite.geoslot", &filename(27), .{});
    const rows = try store.list();
    defer t.allocator.free(rows);
    try t.expectEqual(0, rows.len);
    const alternate = try store.put(bytes, req);
    try t.expect(alternate.slot.id != fresh.slot.id);
    var check: [32]u8 = undefined;
    try t.expectEqualStrings(future, try tmp.dir.readFile(t.io, &filename(fresh.slot.id), &check));
}

test "every directory bit, lengths and loader-derived preview are verified" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const store = storeIn(tmp.dir);
    const bytes = try checkpoint(19, 1234);
    defer t.allocator.free(bytes);
    const world = store.newId();
    const record = try store.put(bytes, .{ .world = world });
    const header = try encode(t.allocator, record.slot);
    defer t.allocator.free(header);
    const id = record.slot.id;
    try t.expectEqual(header_size, header.len);
    for (0..header.len) |i| {
        if (decode(header[0..i], id)) |_| return error.AcceptedShortHeader else |_| {}
        for (0..8) |b| {
            const mask = @as(u8, 1) << @intCast(b);
            header[i] ^= mask;
            defer header[i] ^= mask;
            if (decode(header, id)) |_| return error.AcceptedBitFlip else |_| {}
        }
    }
    try t.expectError(error.InvalidHeader, decode(header, 0));
    var altered = record.slot;
    altered.preview.tick += 1;
    const reencoded = try encode(t.allocator, altered);
    defer t.allocator.free(reencoded);
    try change(tmp.dir, id, 0, reencoded);
    const stale = try store.current(id);
    try t.expect(!stale.damaged);
    try t.expectError(error.DamagedSlot, store.read(stale));
    try t.expectError(error.DamagedSlot, store.put(bytes, .{ .world = world, .replace = stale }));
    try t.expect(try store.latest(.{}) == null);
}

test "byte limits, directory quota and independent game schemas" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    var store = storeIn(tmp.dir);
    const bytes = try checkpoint(66, 471);
    defer t.allocator.free(bytes);
    const id = store.newId();
    store.max_entries = 1;
    try t.expectError(error.InvalidId, store.put(bytes, .{ .world = 0 }));
    try t.expectError(error.InvalidCheckpoint, store.put("", .{ .world = id }));
    const entry = try store.put(bytes, .{ .world = id });
    try t.expectError(error.DirectoryFull, store.put(bytes, .{ .world = id }));
    const replacement = try store.put(bytes, .{ .world = id, .replace = entry });
    var limited = store;
    limited.limits.bytes = bytes.len - 1;
    try t.expectError(error.TooLarge, limited.put(bytes, .{ .world = id }));
    try t.expectError(error.TooLarge, limited.read(replacement));
    limited.max_entries = 0;
    try t.expectError(error.DirectoryFull, limited.list());
    var future = store;
    future.schema.version += 1;
    try t.expectError(error.IncompatibleSlot, future.delete(replacement));
    try t.expect(try future.latest(.{}) == null);
    const later = try future.put(bytes, .{ .world = id });
    try t.expectError(error.IncompatibleSlot, store.read(later));
    const current = (try store.latest(.{})).?;
    defer t.allocator.free(current.bytes);
    try t.expectEqualDeep(replacement, current.entry);
}

fn attemptReplace(a: Allocator, bytes: Text) !void {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const safe = storeIn(tmp.dir);
    const id = safe.newId();
    const row = try safe.put(bytes, .{ .world = id });
    var limited = safe;
    limited.allocator = a;
    _ = limited.put(bytes, .{ .world = id, .name = "Changed", .replace = row }) catch |err| {
        const old = try safe.read(row);
        defer t.allocator.free(old);
        try t.expectEqualSlices(u8, bytes, old);
        return err;
    };
}

test "failed allocations leave the confirmed manual slot intact" {
    const bytes = try checkpoint(82, 275);
    defer t.allocator.free(bytes);
    try t.checkAllAllocationFailures(t.allocator, attemptReplace, .{bytes});
}
