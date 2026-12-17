# Resource packs

Use `geo.resources` to ship a selection of files as one verified, read-only pack. A desktop or headless program can look up a model, font or configuration table without walking a directory tree. The pack preserves the original bytes. Its SHA-256 digest detects accidental changes. Obtain the pack from a trusted source, since anyone able to change it can also replace the digest.

## Build a pack

Run these commands from the Geonomos root with Zig 0.17.1. Pick an unused output name.

```sh
zig build pack -- create field.pack . docs/world.md examples/valley/FONT-LICENSE.txt
zig build pack -- list field.pack
zig build pack -- verify field.pack
```

`create OUTPUT ROOT PATH...` takes an explicit list of files relative to a trusted root. It sorts them by name and writes the complete pack to a new file atomically. Existing output is preserved. Changing argument order leaves the bytes identical. File timestamps and local absolute paths stay out of the pack. Keep the tree stable during the two passes. The writer checks regular files, refuses symlinks within the root, and compares file identity, length and modification time when copying. These checks cannot detect every concurrent edit.

`list` shows kind, payload size and name. Both `list` and `verify` check the structure and digest, then print the entry count, pack size and content digest. Decoding of individual payloads happens later in the game.

## Use a pack in Zig

```zig
const std = @import("std");
const assets = @import("geonomos").resources;

pub fn main(init: std.process.Init) !void {
    var store = try assets.Store.open(init.gpa, init.io, .cwd(), "field.pack", .{});
    defer store.deinit();
    const guide = try store.get("docs/world.md", .data);
    std.debug.print("Guide length {d} bytes\n", .{guide.len});
}
```

- `Store.open` owns the loaded bytes. `Store.initOwned(allocator, bytes, options)` consumes an allocated buffer even if validation fails. `Store.init(allocator, bytes, options)` borrows immutable memory such as an `@embedFile` result.
- All three allocate a sorted directory. `lookup(name)` returns an `Entry` containing the exact name, kind and data. `get(name, kind)` checks the kind before returning a byte slice. Both search by name in logarithmic time without allocating. Iterate `store.entries` for a full listing.
- The caller keeps borrowed input alive and unchanged. Call `deinit` once when all readers finish. Copy any names and payloads you need to retain beyond the lifetime of the store.
- `buildFiles` supplies the writer behind the command line. For generated content, pass an array of `Source` records to `build`. Both return a buffer owned by the caller.

```zig
const bytes = try assets.build(allocator, &.{
    .{ .name = "balance/fees.csv", .data = "admission,5\n" },
    .{ .name = "paths/grass.png", .data = grass_png },
}, .{});
var store = try assets.Store.initOwned(allocator, bytes, .{});
defer store.deinit();
const fees = try store.get("balance/fees.csv", .data);
```

## Names, kinds and limits

Keys are case sensitive. Names that differ only in ASCII case cannot coexist, even when another key sorts between them. Use slash-separated components of 1–255 ASCII letters, digits, dashes, underscores and internal dots. Names have a 512-byte limit. Absolute paths, backslashes, empty components, leading and trailing dots, and traversal are invalid. Lookup uses the exact key without filesystem access.

| Kind | Extensions, ignoring case |
| --- | --- |
| data | csv, json, txt, md, hits |
| model | glb, gltf |
| image | png, jpg, jpeg, webp |
| audio | wav, mp3, ogg |
| shader | frag, vert, spv |
| font | ttf, otf |
| binary | All others |

To change a mapping, supply the same deterministic `Options.classify` function to the writer and reader. Kind tags describe intended use independently of available codecs.

By default both sides enforce 1–65,535 entries, 1 byte to 128 MiB per payload, and 512 MiB for the entire file including names, headers and digest. Set `max_entries`, `max_asset` and `max_bytes` in `Options` to budget for your target. The directory and temporary duplicate-check index require additional memory proportional to entry count.

## Format and comparison

A pack starts with eight identifier bytes (`GEOASST1` by default) and a little-endian `u32` entry count. Each record stores a `u16` name length, a `u8` kind (1 through 7 in table order), a zero flags byte, a `u32` payload length, then the name and payload without padding or terminators. The last 32 bytes are SHA-256 of all preceding bytes. `store.checksum()` returns this value.

The [comparison](../tools/compare-resources.zig) uses the resource store and writer from Dinosaur Park's standalone engine with generated inputs. It checks exact pack bytes in both directions, lookup results, and reader acceptance after truncation, damage and edits with a recomputed checksum. See the [separation guide](separation.md) for the optional reference checks. For a compatible pack with another identifier, pass `.{ .magic = "DPASSET1".* }` as options or use `zig build pack -- --magic DPASSET1 verify FILE`. The identifier must match explicitly. No game assets are included.
