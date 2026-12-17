# Animated GLB models

Use `geo.glb.decode` to import a binary glTF 2.0 scene and `geo.model.Pose` to place a copy in the world. Loading, animation, bounds and triangle picking all run without a graphics context. The [model viewer](../examples/models/main.zig) uses these same APIs with a [perspective camera](perspective.md).

## Sample a clip

This example turns the sails on the [windmill](../examples/models/windmill.glb). Supply its bytes from a file, `@embedFile` or `pack.get("models/windmill.glb", .model)` in a [resource pack](resources.md).

```zig
const std = @import("std");
const geo = @import("geonomos");

fn sailsAt(a: std.mem.Allocator, bytes: []const u8, seconds: f32) !geo.geometry.Transform {
    var asset = try geo.glb.decode(a, bytes, .{});
    defer asset.deinit();
    const clip = asset.findClip("Turn") orelse return error.MissingClip;
    const sails = asset.findNode("Sails") orelse return error.MissingNode;

    var pose = try geo.model.Pose.init(a, &asset);
    defer pose.deinit();
    const root = geo.geometry.Transform.at(.init(11, 0, 9));
    try pose.sample(root, .{ .clip = clip, .seconds = seconds });
    return pose.world[sails];
}
```

In a game, decode once per distinct model and keep a pose per independently animated copy. The returned `Asset` owns its geometry, names and clips. Release the source bytes after decoding. Each pose borrows a pointer to the asset, so keep the asset at a stable address until all poses have been destroyed. Avoid copying either owning value after initialization.

Select a scene with `.scene_index`. The default uses the file's declared scene, then the first scene, or all roots if the document has no scene list. Node IDs stay in file order. `asset.order` lists parents before children. Name lookups return the first exact match.

## Animate and place the model

- `pose.sample(root, .{})` restores the rest pose. Pass a clip index and seconds to animate. Playback loops by default and accepts negative times. Set `.loop = false` to clamp at the first or last key.
- `pose.blend(root, from, to, weight)` crossfades two playbacks in local space. Weight zero selects `from` and one selects `to`. Both playbacks can use their own clip and time.
- After sampling, edit `pose.locals[node]` and call `pose.update(root)` to apply a procedural adjustment. The next sample restores all locals before applying the clip. Nodes with a fixed matrix keep that matrix.
- `pose.world[node]` gives the world transform for an attachment. `pose.bounds` encloses the current draw geometry. `pose.pick(ray)` returns the nearest hit with its node, mesh-local part index, triangle and ray parameter. A unit direction gives a distance in world units.

Sampling, blending, updating and picking reuse storage allocated by `Pose.init`. A rigid mesh shares vertices between all its instances. A skinned mesh uses a private vertex stream per pose. Each joint contributes its current model-space transform multiplied by its inverse bind matrix. The mesh node's own transform is ignored for skinning, as specified by glTF. The draw instance applies `root` once. Vertex normals use the inverse transpose of the blended linear transform. A collapsed normal falls back to the rest normal.

`pose.palettes[skin][joint]` exposes the model-space affine transform for one skin-local palette entry. `asset.skins[skin].joints[joint].node` maps it back to the source node ID. The CPU path deforms every visible skinned vertex on each update and recalculates its bounds. Cost and per-pose memory therefore grow with mesh size.

## Bind a texture

`pose.draws` groups visible nodes by mesh and has one draw per primitive. `pose.parts` gives the corresponding immutable source part at each draw index. A draw includes its current vertices, optional indices and instances. Its `albedo` binding persists across updates. Keep the [decoded PNG](png.md) alive while the draw references its pixels.

```zig
fn bind(pose: *geo.model.Pose, i: usize, image: geo.png.Image) !void {
    const part = pose.parts[i];
    const map = geo.scene.Albedo{
        .uv = part.uv,
        .pixels = image.pixels,
        .width = image.width,
        .height = image.height,
        .repeat = part.material.repeat,
    };
    if (!map.valid(part.vertices.len)) return error.InvalidMapping;
    pose.draws[i].albedo = map;
}
```

The application resolves `part.material.albedo` relative to its own model directory or pack key. A null name means the material has no base-color texture. The importer also preserves `normal` and `orm` names for clients that implement normal and metallic/roughness maps. The linear base-color factor has already been multiplied into the vertex colors and encoded as sRGB. Do not multiply it a second time. Change the renderer's scene revision if you replace the mesh layout, indices, UV mapping or texture.

## Supported export profile

| Feature | Accepted data |
| --- | --- |
| Container | GLB 2.0 with a single embedded binary buffer. External buffers, sparse accessors and required extensions are unsupported. |
| Geometry | Triangle lists, with optional 8-, 16- or 32-bit unsigned indices. Positions and normals are float vectors. Missing normals generate flat faces, expanding indexed triangles. |
| Attributes | Primary vertex color and up to two UV sets as floats or normalized unsigned bytes or shorts. Interleaved vertex data is supported. |
| Materials | Opaque surfaces, with optional double-sided rendering. Sibling PNG names may contain ASCII letters, digits, dots, underscores and hyphens. A name must start with a character other than a dot and fit in 255 bytes. Embedded images, subdirectories and URL schemes are unsupported. |
| Sampling | All maps on one material use UV set zero and the same repeat or clamp-to-edge mode on both axes. `part.uv2` retains UV set one for custom use. |
| Skinning | One set of four influences per vertex. Joint IDs are unsigned bytes or shorts. Weights are floats or normalized unsigned bytes or shorts and must sum to one within 0.001. Each mesh uses one skin binding across its instances. A missing inverse bind accessor uses identity. |
| Animation | Translation, rotation and scale tracks with step, linear or cubic spline interpolation. Linear rotations use shortest-arc quaternion interpolation. Morph targets and animation of fixed matrix nodes are unsupported. |

`geo.glb.Options` limits the input bytes, JSON size, temporary memory, node and part counts, expanded vertices, indices, animation keys and total joints. The default joint budget is 65,536 across all skins. A failed decode or pose initialization releases all its allocations.

## Verify against the standalone game

`zig test src/glb.zig` includes a generated two-joint triangle, an out-of-order hierarchy, interleaved attributes, animated picking, malformed inputs and allocation failures. It needs no game files.

For trusted local reference files, run the [comparison](../tools/compare-glb.zig) with the standalone viewer directory and one or more single-mesh rigged models.

```sh
bash tools/compare-glb.sh /path/to/engine/viewer /path/to/assets/models/*.glb
```

The reference fixture expects synchronized linear tracks and uniform joint scales. It compares the two decoders' geometry, UVs, material references, joint weights, hierarchy, inverse binds and clips. For each clip it samples five phases, computes the viewer's joint matrices, and checks the resulting vertex positions against Geonomos within 0.0005 model units. This measures the imported clips before any game-specific procedural motion. It does not test lighting, GPU shading or game behavior. The [separation checks](separation.md) also support `--models` for a pinned revision.

## Distant detail

The [model viewer](../examples/models/main.zig) builds one additional index list per part at load time with `geo.detail.reduce(allocator, part, 48)`. Free the returned slice with the same allocator. The viewer switches lists using projected coverage and hysteresis so a small camera movement near the boundary does not repeatedly switch detail.

Reduction groups nearby vertices, keeps duplicate positions separate and respects dominant joints. The coarse list reuses the original vertices and skinning work. Check silhouettes, seams and joint motion on your assets before choosing a resolution. Use [frame samples](management.md#inspect-a-running-world) to measure the effect on your renderer.

## Walk around a model

Press **F** in `zig build inspect` to enter first-person mode at the current camera position. Use **WASD** to move horizontally, drag to look around and scroll to change eye height. Press **F** again to restore the previous orbit. **Home** resets the view.

`geo.perspective.FirstPerson.fromCamera` derives heading and pitch from a perspective view. `turn` takes angular changes in radians. `movement` computes a horizontal displacement and limits diagonal speed. A game can check the proposed step for collisions, sample ground height and pass the resulting eye position to `camera`. The viewer allows free movement for inspecting geometry.
