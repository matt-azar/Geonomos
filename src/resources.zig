//! Build portable packs of named resources, then look up their bytes without
//! allocation or file I/O. Every payload stays at a stable address for the
//! lifetime of the store. The digest detects damage but does not prove origin.
const std = @import("std");
const Allocator = std.mem.Allocator;
const Dir = std.Io.Dir;
const Sha256 = std.crypto.hash.sha2.Sha256;
const header_size = 12;
const prefix_size = 8;
const overhead = header_size + Sha256.digest_length;

pub const Kind = enum(u8) { data = 1, model, image, audio, font, shader, binary };
pub const max_name = 512;

pub const Options = struct {
    /// Choose the same identifier and classification function when reading
    /// and writing. A game can use its own eight-byte format identifier.
    magic: [8]u8 = "GEOASST1".*,
    classify: *const fn ([]const u8) Kind = kindOf,
    /// Inclusive upper bounds, applied before allocating the directory.
    max_entries: u32 = 65535,
    max_bytes: usize = 512 << 20,
    max_asset: u32 = 128 << 20,
};

/// Empty components, leading or trailing dots and OS-specific separators
/// have no meaning in a pack. The full name is an ASCII lookup key.
pub fn validateName(name: []const u8) !void {
    if (name.len == 0 or name.len > max_name) return error.InvalidAssetName;
    var length: usize = 0;
    var dot = false;
    for (name) |c| {
        if (c == '/') {
            if (length == 0 or dot) return error.InvalidAssetName;
            length = 0;
            continue;
        }
        switch (c) {
            'a'...'z', 'A'...'Z', '0'...'9', '_', '-' => {},
            '.' => if (length == 0) return error.InvalidAssetName,
            else => return error.InvalidAssetName,
        }
        length += 1;
        if (length > 255) return error.InvalidAssetName;
        dot = c == '.';
    }
    if (length == 0 or dot) return error.InvalidAssetName;
}

/// The kind identifies the intended consumer. It does not validate a codec.
pub fn kindOf(name: []const u8) Kind {
    const ext = std.fs.path.extension(name);
    const groups = [_]struct { Kind, []const []const u8 }{
        .{ .data, &.{ ".csv", ".json", ".txt", ".md", ".hits" } },
        .{ .image, &.{ ".png", ".jpg", ".jpeg", ".webp" } },
        .{ .model, &.{ ".gltf", ".glb" } },
        .{ .audio, &.{ ".wav", ".mp3", ".ogg" } },
        .{ .shader, &.{ ".frag", ".vert", ".spv" } },
        .{ .font, &.{ ".ttf", ".otf" } },
    };
    for (groups) |group| {
        for (group[1]) |suffix| if (std.ascii.eqlIgnoreCase(ext, suffix)) return group[0];
    }
    return .binary;
}

pub const Source = struct { name: []const u8, data: []const u8 };

pub const Entry = struct {
    name: []const u8,
    data: []const u8,
    kind: Kind,

    fn compare(key: []const u8, entry: Entry) std.math.Order {
        return std.mem.order(u8, key, entry.name);
    }
};

fn digest(body: []const u8) [Sha256.digest_length]u8 {
    var result: [Sha256.digest_length]u8 = undefined;
    Sha256.hash(body, &result, .{});
    return result;
}

// Byte order keeps case significant at lookup. Use a separate index to
// reject case collisions anywhere in the list without reordering the data.
fn checkUnique(a: Allocator, items: anytype) !void {
    if (items.len < 2) return;
    const Index = struct {
        fn less(records: @TypeOf(items), i: u32, j: u32) bool {
            return std.ascii.lessThanIgnoreCase(records[i].name, records[j].name);
        }
    };
    const order = try a.alloc(u32, items.len);
    defer a.free(order);
    for (order, 0..) |*id, i| id.* = @intCast(i);
    std.mem.sortUnstable(u32, order, items, Index.less);
    for (order[1..], 0..) |id, i| {
        if (std.ascii.eqlIgnoreCase(items[id].name, items[order[i]].name)) return error.DuplicateAsset;
    }
}

pub const Store = struct {
    allocator: Allocator,
    bytes: []const u8,
    entries: []const Entry,
    owned: bool,

    /// Borrow immutable bytes, for example from @embedFile. The caller
    /// keeps the bytes alive and unchanged until after deinit.
    pub fn init(a: Allocator, bytes: []const u8, options: Options) !Store {
        if (bytes.len < overhead or bytes.len > options.max_bytes) return error.InvalidPackSize;
        if (!std.mem.eql(u8, bytes[0..8], &options.magic)) return error.UnknownPackVersion;
        const n = std.mem.readInt(u32, bytes[8..12], .little);
        // A record includes at least one name byte and one payload byte.
        if (n == 0 or n > options.max_entries or n > (bytes.len - overhead) / (prefix_size + 2))
            return error.InvalidAssetCount;
        const end = bytes.len - Sha256.digest_length;
        if (!std.mem.eql(u8, bytes[end..], &digest(bytes[0..end]))) return error.CorruptPack;

        const entries = try a.alloc(Entry, n);
        errdefer a.free(entries);
        var rest = bytes[header_size..end];
        for (entries, 0..) |*item, index| {
            if (rest.len < prefix_size) return error.Truncated;
            const key_len = std.mem.readInt(u16, rest[0..2], .little);
            const tag = rest[2];
            if (rest[3] != 0) return error.UnsupportedAssetFlags;
            const size = std.mem.readInt(u32, rest[4..8], .little);
            if (size == 0 or size > options.max_asset) return error.InvalidAssetSize;
            rest = rest[prefix_size..];
            if (key_len > rest.len or size > rest.len - key_len) return error.Truncated;
            const key = rest[0..key_len];
            try validateName(key);
            const kind = options.classify(key);
            if (tag != @backingInt(kind)) return error.InvalidAssetType;
            if (index > 0) {
                const prev = entries[index - 1].name;
                if (std.mem.lessThan(u8, key, prev)) return error.UnsortedAssets;
            }
            rest = rest[key_len..];
            item.* = .{ .name = key, .kind = kind, .data = rest[0..size] };
            rest = rest[size..];
        }
        if (rest.len != 0) return error.TrailingPackData;
        try checkUnique(a, entries);
        return .{ .allocator = a, .entries = entries, .bytes = bytes, .owned = false };
    }

    /// Consume a buffer allocated with a. Even on failure the caller must
    /// no longer use or free it.
    pub fn initOwned(a: Allocator, bytes: []u8, options: Options) !Store {
        errdefer a.free(bytes);
        var store = try init(a, bytes, options);
        store.owned = true;
        return store;
    }

    /// Load a pack from a caller-selected file. Paths stored inside the
    /// pack are never used to open files.
    pub fn open(a: Allocator, io: std.Io, dir: Dir, path: []const u8, options: Options) !Store {
        const bytes = dir.readFileAlloc(io, path, a, .limited(options.max_bytes +| 1)) catch |err| switch (err) {
            error.StreamTooLong => return error.InvalidPackSize,
            else => return err,
        };
        return initOwned(a, bytes, options);
    }

    pub fn deinit(self: *Store) void {
        self.allocator.free(self.entries);
        if (self.owned) self.allocator.free(self.bytes);
        self.* = undefined;
    }

    /// Exact, case-sensitive search. Returned views expire at deinit.
    pub fn lookup(self: *const Store, name: []const u8) !Entry {
        try validateName(name);
        const i = std.sort.binarySearch(Entry, self.entries, name, Entry.compare) orelse return error.AssetNotFound;
        return self.entries[i];
    }

    pub fn get(self: *const Store, name: []const u8, kind: Kind) ![]const u8 {
        const item = try self.lookup(name);
        if (kind != item.kind) return error.WrongAssetKind;
        return item.data;
    }

    /// SHA-256 of the encoded contents, excluding the digest itself.
    pub fn checksum(self: *const Store) [Sha256.digest_length]u8 {
        return self.bytes[self.bytes.len - Sha256.digest_length ..][0..Sha256.digest_length].*;
    }
};

const Record = struct {
    name: []const u8,
    source: usize,
    size: usize = 0,
    stamp: Stamp = undefined,

    fn less(_: void, x: Record, y: Record) bool {
        return std.mem.lessThan(u8, x.name, y.name);
    }
};

const Stamp = struct {
    inode: std.Io.File.INode,
    size: u64,
    modified: i128,

    fn from(stat: std.Io.File.Stat) !Stamp {
        if (stat.kind != .file) return error.InvalidAssetType;
        return .{ .inode = stat.inode, .size = stat.size, .modified = stat.mtime.nanoseconds };
    }
};

const Files = struct {
    root: Dir,
    io: std.Io,
    names: []const []const u8,

    fn count(self: Files) usize {
        return self.names.len;
    }

    fn nameAt(self: Files, i: usize) []const u8 {
        return self.names[i];
    }

    // A no-follow flag on a multi-component path would still allow links in
    // parent directories. Resolve each path from its already-open parent.
    fn open(self: Files, key: []const u8) !std.Io.File {
        var parent = self.root;
        var borrowed = true;
        defer if (!borrowed) parent.close(self.io);
        var path = key;
        while (std.mem.indexOfScalar(u8, path, '/')) |slash| {
            const part = path[0..slash];
            const info = try parent.statFile(self.io, part, .{ .follow_symlinks = false });
            if (info.kind != .directory) return error.InvalidAssetType;
            const next = try parent.openDir(self.io, part, .{ .follow_symlinks = false });
            if (!borrowed) parent.close(self.io);
            parent = next;
            borrowed = false;
            path = path[slash + 1 ..];
        }
        const info = try parent.statFile(self.io, path, .{ .follow_symlinks = false });
        if (info.kind != .file) return error.InvalidAssetType;
        return parent.openFile(self.io, path, .{ .follow_symlinks = false });
    }

    fn measure(self: Files, record: *Record) !u64 {
        const file = try self.open(record.name);
        defer file.close(self.io);
        record.stamp = try .from(try file.stat(self.io));
        return record.stamp.size;
    }

    fn copy(self: Files, record: Record, dest: []u8) !void {
        const file = try self.open(record.name);
        defer file.close(self.io);
        if (!std.meta.eql(try Stamp.from(try file.stat(self.io)), record.stamp)) return error.AssetChanged;
        if (try file.readPositionalAll(self.io, dest, 0) != dest.len) return error.AssetChanged;
        if (!std.meta.eql(try Stamp.from(try file.stat(self.io)), record.stamp)) return error.AssetChanged;
    }
};

const Memory = struct {
    sources: []const Source,

    fn count(self: Memory) usize {
        return self.sources.len;
    }

    fn nameAt(self: Memory, i: usize) []const u8 {
        return self.sources[i].name;
    }

    fn measure(self: Memory, record: *Record) !u64 {
        return self.sources[record.source].data.len;
    }

    fn copy(self: Memory, record: Record, dest: []u8) !void {
        @memcpy(dest, self.sources[record.source].data);
    }
};

fn encode(a: Allocator, inputs: anytype, options: Options) ![]u8 {
    const count = inputs.count();
    if (count == 0 or count > options.max_entries) return error.InvalidAssetCount;
    if (options.max_bytes < overhead or count > (options.max_bytes - overhead) / (prefix_size + 2))
        return error.InvalidPackSize;
    const list = try a.alloc(Record, count);
    defer a.free(list);
    for (list, 0..) |*record, i| {
        const name = inputs.nameAt(i);
        try validateName(name);
        record.* = .{ .name = name, .source = i };
    }
    try checkUnique(a, list);
    std.mem.sortUnstable(Record, list, {}, Record.less);
    var total: usize = overhead;
    for (list) |*record| {
        const size = try inputs.measure(record);
        if (size == 0 or size > options.max_asset) return error.InvalidAssetSize;
        const added = size + prefix_size + record.name.len;
        if (added > options.max_bytes - total) return error.InvalidPackSize;
        total += @intCast(added);
        record.size = @intCast(size);
    }

    const result = try a.alloc(u8, total);
    errdefer a.free(result);
    @memcpy(result[0..8], &options.magic);
    std.mem.writeInt(u32, result[8..12], @intCast(count), .little);
    var rest = result[header_size..];
    for (list) |record| {
        std.mem.writeInt(u16, rest[0..2], @intCast(record.name.len), .little);
        rest[2] = @backingInt(options.classify(record.name));
        rest[3] = 0;
        std.mem.writeInt(u32, rest[4..8], @intCast(record.size), .little);
        rest = rest[prefix_size..];
        @memcpy(rest[0..record.name.len], record.name);
        rest = rest[record.name.len..];
        try inputs.copy(record, rest[0..record.size]);
        rest = rest[record.size..];
    }
    std.debug.assert(rest.len == Sha256.digest_length);
    @memcpy(rest, &digest(result[0 .. result.len - Sha256.digest_length]));
    return result;
}

/// Pack in-memory data deterministically. Free the result with a or pass
/// it to Store.initOwned. Inputs are borrowed only for this call.
pub fn build(a: Allocator, sources: []const Source, options: Options) ![]u8 {
    return encode(a, Memory{ .sources = sources }, options);
}

/// Pack explicitly named regular files under a trusted, stable directory.
/// The caller owns the result. No file outside the list is included.
pub fn buildFiles(a: Allocator, io: std.Io, root: Dir, names: []const []const u8, options: Options) ![]u8 {
    return encode(a, Files{ .io = io, .root = root, .names = names }, options);
}

const t = std.testing;
const sample = [_]Source{
    .{ .name = "wave.wav", .data = "\x00\x01\xff" },
    .{ .name = "Tree.GLB", .data = "XYZ" },
    .{ .name = "biome/map.csv", .data = "1,2" },
};

test "portable digest, canonical order and borrowed views" {
    const bytes = try build(t.allocator, &sample, .{});
    defer t.allocator.free(bytes);
    const reversed = try build(t.allocator, &.{ sample[2], sample[1], sample[0] }, .{});
    defer t.allocator.free(reversed);
    try t.expectEqualSlices(u8, bytes, reversed);
    try t.expectEqual(106, bytes.len);

    var store = try Store.init(t.allocator, bytes, .{});
    defer store.deinit();
    try t.expectEqualStrings("0c9fe2e494b72ab04b4e476fa58e5ac03679af7f3779f3c275c110b22a4261e2", &std.fmt.bytesToHex(store.checksum(), .lower));
    try t.expectEqualStrings("Tree.GLB", store.entries[0].name);
    const model = try store.get("Tree.GLB", .model);
    try t.expect(model.ptr == bytes[28..].ptr);
    try t.expectEqualStrings("XYZ", model);
    try t.expectEqualSlices(u8, sample[0].data, try store.get("wave.wav", .audio));
    try t.expectEqualStrings("1,2", try store.get("biome/map.csv", .data));
    try t.expectError(error.AssetNotFound, store.lookup("tree.glb"));
    try t.expectError(error.InvalidAssetName, store.lookup("../tree.glb"));
    try t.expectError(error.WrongAssetKind, store.get("Tree.GLB", .image));
}

test "key grammar, classification and duplicate rejection before file I/O" {
    const accept = @as([255]u8, @splat('a')) ++ "/" ++ @as([254]u8, @splat('b')) ++ "/c";
    try validateName(accept);
    try t.expectError(error.InvalidAssetName, validateName(accept ++ "d"));
    const bad = [_][]const u8{ "", "b/", "b//c", "/a", "a./b", "a/..", "./b", ".x", "x.", "a:b", "a b", "a\\b", "x\n", "\x00", &@as([256]u8, @splat('a')) };
    for (bad) |name| try t.expectError(error.InvalidAssetName, validateName(name));
    const keys = [_][]const u8{ "a.txt", "dir.X/b.GLTF", "c.weBp", "d.Mp3", "e.otf", "d.vert", "README" };
    for (keys, 1..) |key, tag| try t.expectEqual(tag, @as(usize, @backingInt(kindOf(key))));
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try t.expectError(error.DuplicateAsset, buildFiles(t.allocator, t.io, tmp.dir, &.{ "A.txt", "B.txt", "a.TXT" }, .{}));
    try t.expectError(error.InvalidAssetName, buildFiles(t.allocator, t.io, tmp.dir, &.{ "1", "dir/../dir" }, .{}));
    try t.expectError(error.DuplicateAsset, build(t.allocator, &.{ sample[0], sample[0] }, .{}));
}

test "shared inclusive bounds include per-record metadata and the digest" {
    const opts = Options{ .max_entries = 3, .max_bytes = 106, .max_asset = 3 };
    const bytes = try build(t.allocator, &sample, opts);
    defer t.allocator.free(bytes);
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.writeFile(t.io, .{ .sub_path = "world.pack", .data = bytes });
    var store = try Store.open(t.allocator, t.io, tmp.dir, "world.pack", opts);
    defer store.deinit();
    try t.expectEqual(3, store.entries.len);
    try t.expectError(error.InvalidPackSize, Store.open(t.allocator, t.io, tmp.dir, "world.pack", .{ .max_bytes = 105 }));
    try t.expectError(error.InvalidAssetCount, build(t.allocator, &.{}, .{}));
    try t.expectError(error.InvalidAssetSize, build(t.allocator, &.{.{ .name = "zero", .data = "" }}, .{}));
    const Case = struct { Options, anyerror };
    for ([_]Case{
        .{ .{ .max_bytes = 105 }, error.InvalidPackSize },
        .{ .{ .max_bytes = 0 }, error.InvalidPackSize },
        .{ .{ .max_entries = 2 }, error.InvalidAssetCount },
        .{ .{ .max_asset = 2 }, error.InvalidAssetSize },
    }) |value| {
        try t.expectError(value[1], build(t.allocator, &sample, value[0]));
        try t.expectError(value[1], Store.init(t.allocator, bytes, value[0]));
    }
}

test "custom format identifiers and classification require a matching reader" {
    const Custom = struct {
        fn classify(name: []const u8) Kind {
            return if (std.mem.endsWith(u8, name, ".glsl")) .shader else kindOf(name);
        }
    };
    const opts = Options{ .classify = Custom.classify, .magic = "MYGAME01".* };
    const bytes = try build(t.allocator, &.{.{ .name = "water.glsl", .data = "void main() {}" }}, opts);
    defer t.allocator.free(bytes);
    try t.expectError(error.UnknownPackVersion, Store.init(t.allocator, bytes, .{}));
    try t.expectError(error.InvalidAssetType, Store.init(t.allocator, bytes, .{ .magic = opts.magic }));
    var store = try Store.init(t.allocator, bytes, opts);
    defer store.deinit();
    try t.expectEqualStrings("void main() {}", try store.get("water.glsl", .shader));
}

test "mutated and truncated inputs are rejected even with fresh checksums" {
    const bytes = try build(t.allocator, &.{
        .{ .name = "A", .data = "1" },
        .{ .name = "B", .data = "2" },
        .{ .name = "c", .data = "3" },
    }, .{});
    defer t.allocator.free(bytes);
    for (0..bytes.len) |i| {
        if (Store.init(t.allocator, bytes[0..i], .{})) |valid| {
            var store = valid;
            defer store.deinit();
            return error.TruncationAccepted;
        } else |_| {}
    }
    bytes[21] ^= 1;
    try t.expectError(error.CorruptPack, Store.init(t.allocator, bytes, .{}));
    bytes[21] ^= 1;
    const Mutation = struct { usize, u8, anyerror };
    for ([_]Mutation{
        .{ 8, 0, error.InvalidAssetCount }, .{ 8, 255, error.InvalidAssetCount },
        .{ 8, 2, error.TrailingPackData },  .{ 12, 255, error.Truncated },
        .{ 14, 0, error.InvalidAssetType }, .{ 15, 1, error.UnsupportedAssetFlags },
        .{ 16, 0, error.InvalidAssetSize }, .{ 20, '/', error.InvalidAssetName },
        .{ 30, 'A', error.DuplicateAsset }, .{ 40, 'a', error.DuplicateAsset },
        .{ 40, '1', error.UnsortedAssets }, .{ 36, 2, error.Truncated },
    }) |m| {
        const invalid = try t.allocator.dupe(u8, bytes);
        invalid[m[0]] = m[1];
        const end = invalid.len - Sha256.digest_length;
        @memcpy(invalid[end..], &digest(invalid[0..end]));
        try t.expectError(m[2], Store.initOwned(t.allocator, invalid, .{}));
    }
}

test "file builds match memory, reject special nodes, and detect size changes between passes" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    const dir = tmp.dir;
    try dir.createDirPath(t.io, "biome");
    for (sample) |asset| try dir.writeFile(t.io, .{ .sub_path = asset.name, .data = asset.data });
    const files = try buildFiles(t.allocator, t.io, dir, &.{ "biome/map.csv", "Tree.GLB", "wave.wav" }, .{});
    defer t.allocator.free(files);
    const memory = try build(t.allocator, &sample, .{});
    defer t.allocator.free(memory);
    try t.expectEqualSlices(u8, memory, files);
    try t.expectError(error.InvalidAssetType, buildFiles(t.allocator, t.io, dir, &.{"biome"}, .{}));
    try t.expectError(error.FileNotFound, buildFiles(t.allocator, t.io, dir, &.{"biome/missing"}, .{}));
    const input = Files{ .root = dir, .io = t.io, .names = &.{"biome/map.csv"} };
    var r = Record{ .name = "biome/map.csv", .source = 0 };
    try t.expectEqual(3, try input.measure(&r));
    try dir.writeFile(t.io, .{ .sub_path = "biome/map.csv", .data = "" });
    var buf: [3]u8 = undefined;
    try t.expectError(error.AssetChanged, input.copy(r, &buf));
    try t.expectError(error.InvalidAssetSize, buildFiles(t.allocator, t.io, dir, input.names, .{}));
}

test "file builds do not follow symbolic links" {
    var tmp = t.tmpDir(.{});
    defer tmp.cleanup();
    try tmp.dir.createDirPath(t.io, "art");
    try tmp.dir.writeFile(t.io, .{ .sub_path = "art/leaf.png", .data = "pixels" });
    tmp.dir.symLink(t.io, "art", "alias", .{ .is_directory = true }) catch |err| switch (err) {
        error.PermissionDenied, error.AccessDenied => return error.SkipZigTest,
        else => return err,
    };
    try tmp.dir.symLink(t.io, "art/leaf.png", "leaf.png", .{});
    try t.expectError(error.InvalidAssetType, buildFiles(t.allocator, t.io, tmp.dir, &.{"alias/leaf.png"}, .{}));
    try t.expectError(error.InvalidAssetType, buildFiles(t.allocator, t.io, tmp.dir, &.{"leaf.png"}, .{}));
}

fn exerciseOwnership(a: Allocator) !void {
    var store = try Store.initOwned(a, try build(a, &sample, .{}), .{});
    defer store.deinit();
    for (sample) |item| try t.expectEqualSlices(u8, item.data, (try store.lookup(item.name)).data);
}

test "construction and ownership release storage under allocation failure" {
    try t.checkAllAllocationFailures(t.allocator, exerciseOwnership, .{});
}
