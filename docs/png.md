# PNG textures and data maps

Use `geo.png` to read a PNG from a [resource pack](resources.md), a file or embedded bytes. Both the decoder and resizer run without a graphics device. This example makes a copy small enough for a thumbnail and releases the full image before returning.

```zig
const std = @import("std");
const geo = @import("geonomos");

fn thumbnail(a: std.mem.Allocator, pack: *const geo.resources.Store) !geo.png.Image {
    const bytes = try pack.get("art/field.png", .image);
    var source = try geo.png.decode(a, bytes, .{});
    defer source.deinit(a);
    return geo.png.resize(a, source, 256);
}
```

The caller owns the returned `Image` and calls `image.deinit(a)` once. Each image has `width` and `height` in pixels and tightly packed `pixels` in RGBA8 order. Rows run from top to bottom. Red for pixel `(x, y)` starts at `4 * (y * width + x)`. Decoded images retain no reference to their input.

## Decoding

The decoder accepts non-interlaced PNGs with all five row filters and supports these sample depths.

| Channels | Bits per sample |
| --- | --- |
| Grayscale | 1, 2, 4, 8, 16 |
| Indexed palette | 1, 2, 4, 8 |
| RGB, grayscale with alpha, RGBA | 8, 16 |

Transparency keys use the full source sample, including the low byte of a 16-bit value. Sixteen-bit channels retain their high byte on output. The decoder expands low-bit grayscale to the full 0–255 range and handles partial palette transparency. Color values stay in the authored space with straight alpha. Apply any required color management, normal vector normalization or alpha premultiplication when preparing the material.

`png.Limits` defaults to 128 MiB of input, 8,192 pixels per side and 16,777,216 total pixels. A 2,048 × 8,192 atlas fits. A full 8,192 × 8,192 image exceeds the default pixel budget. Adjust `max_bytes`, `max_dimension` and `max_pixels` for the target. The default output limit is 64 MiB, plus two scanlines and the decompression window. A streaming reader feeds consecutive IDAT chunks into the inflater directly from the input.

Checks cover chunk lengths, ordering of critical chunks, CRCs, palette indices, transparency, the zlib envelope and Adler-32, and the exact amount of decoded data. Unknown critical chunks and interlacing fail. The decoder skips ancillary metadata including color profiles.

## Resizing

`png.resize(a, source, limit)` fits within a square, rounding the shorter side to the nearest whole pixel with a minimum of one. The limit must be positive. Smaller inputs return an independent copy at their original dimensions. The filter averages each channel with integer weights proportional to covered area. For example, shrinking a three-pixel row to two gives the first output pixel two thirds of the first input and one third of the second. Independent channel averaging preserves a separate mask in alpha.

## Verification

Run `zig test src/png.zig` for the decoder and resizer checks. The optional [standalone comparison](../tools/compare-png.zig) checks all 15 color and depth combinations and seven requested sizes on generated data. The [separation checks](separation.md) with `--models` also compare model textures and reductions to 256, 385 and 1,024 pixels against the selected game revision. The package includes no game textures.
