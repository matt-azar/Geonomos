# Scenes and animation

`geonomos.scene` builds CPU-side meshes and instance data. No window, graphics API or JavaScript runtime is required to generate or test a scene. Coordinates are right-handed with Y up. The [reserve models](../examples/valley/models.zig) and [scene assembly](../examples/valley/display.zig) are complete examples.

For authored meshes, the [model guide](model.md) explains importing a GLB scene, skinning, crossfading clips, attaching textures and picking animated triangles. The [native viewer](desktop.md#inspect-an-animated-model) submits indexed draws directly. The reserve's WebAssembly interface continues to export untextured batches in its original five-word layout.

## Build and place a mesh

```zig
var trees = geo.scene.Batch.init(allocator);
defer trees.deinit();
try trees.mesh.revolve(.identity, 8, &.{
    .{ .y = 0, .radius = 0 },
    .{ .y = 0, .radius = 0.6 },
    .{ .y = 2, .radius = 0 },
}, .rgb(0x289859));
try trees.place(.at(.init(2, 0, 1)), .white);
try trees.place(geo.geometry.Transform.at(.init(5, 0, 3)).uniform(0.8), .rgb(0xffcf9f));
```

A mesh is a list of counterclockwise triangles. Each vertex carries a position, face normal, RGB color and an application-defined material byte. A batch pairs a mesh with a list of transforms and tint colors. Use `batch.reset()` to clear just the instances, or `batch.mesh.clear()` to clear just the vertices. Both retain allocation capacity. After an append, reacquire any borrowed slices that might have moved.

Use `mesh.terrainCell` to copy the exact two triangles used by picking and sampling. The other primitives are triangles, quads, centered unit boxes and revolved profiles. A profile runs from bottom to top, with zero-radius rings where it closes. Mesh builders skip zero-area faces and return an error if a face normal cannot be computed from finite data.

## Build indexed terrain

Use `geo.surface.Patch` for smooth terrain with one vertex per corner. Use `scene.Mesh.terrainCell` when each face needs its own normal or color. Both follow the same NW–SE diagonal and the same Y-up coordinate convention as the picker. The renderer can use either approach.

```zig
var tiles = try geo.surface.Tiles.init(field, 32);
while (tiles.next()) |cells| {
    var patch = try geo.surface.Patch.init(allocator, field, cells, .counterclockwise);
    defer patch.deinit();
    try uploadMesh(patch.vertices, patch.indices, patch.box);
}
```

Each patch covers a half-open rectangle of cells, including the final corner row and column. Edge patches may be smaller. Vertices are row-major, with eight f32 values each. The first three are position, then three for an area-weighted unit normal, then UV coordinates in [0, 1] across the whole field. Each local u32 index refers to a patch vertex. Select `.clockwise` for Godot. Normals always point up, independent of winding. Vertices on shared edges use the same neighboring faces, even when those faces lie in another patch.

To update existing geometry in place, keep the patch alive after upload. When committing or undoing a [terrain brush](world.md#preview-commit-and-undo), pass its dirty **cell** rectangle to every patch. A patch sharing only the edge of that rectangle can still need new normals. A return value of null means no upload is needed.

```zig
if (try patch.update(field, dirty)) |change| {
    for (0..change.rows) |row| {
        const first = change.offset(row);
        try uploadVertices(first, patch.vertices[first..][0..change.width]);
    }
    updateBounds(patch.box);
}
```

The vertex and index addresses remain stable during updates. Indices never change. The engine validates proposed vertices in reusable staging storage before publishing them and recomputes the patch bounds. A failure leaves that patch unchanged. Coordinate publication across multiple patches on the host. If field dimensions or spacing change, create new patches. See the [Godot check](separation.md#optional-godot-host) for an independent consumer.

## Place parts relative to one another

`geometry.Transform` stores three basis columns and a translation, each a `Vec3`. Points include translation. Vectors ignore it. For a pivot on a moving parent, compose the child frame with `parent.compose(child)`. Local operations apply from right to left, so `Transform.at(p).yaw(angle).scaled(size)` scales first, rotates around Y, then translates. All angles are radians. Use positive, nonzero dimensions to preserve winding.

Use `Transform.beam(a, b, width)` for a box joining two points. To pick an oriented box, invert its frame, transform the ray and call `Bounds.intersect` on the local bounds. The transformed ray preserves the original hit parameter, so results from differently scaled objects can be compared directly.

## Articulate a character

`animation.gait(cycles, cycle_distance, lift, stance)` returns a local foot offset. During stance, the foot moves backward relative to the body so its world position stays fixed if body speed matches travel per cycle. Offset the phases of different legs. During swing, sample a surface at the desired foot position and add the returned height.

`animation.twoBone(root, target, bend, upper, lower)` solves the intermediate joint and actual endpoint for two links. The bend vector selects the direction of the joint. Targets outside reach are clamped, including points too close to the origin for unequal link lengths. The result indicates whether the target had to move.

For reproducibility, use the simulation tick plus `Clock.alpha()` for animation. Rebuild poses from simulation data and keep cosmetic state out of snapshots.

## Send a scene to a browser

The [native renderer](desktop.md) consumes the same `scene.Draw` records directly from Zig. Both clients share the [lighting functions](../desktop/shaders) and the example's [material functions](../examples/valley/shaders).

The optional [WebGL 2 renderer](../web/renderer.js) consumes batches through a narrow [WebAssembly adapter](../examples/valley/wasm.zig). A vertex occupies 28 bytes, an instance 52. Each descriptor holds five little-endian 32-bit words in order. These are the vertex byte address, vertex count, instance byte address, instance count and flags. A memory growth can invalidate all JavaScript typed arrays, so acquire views after the last allocating call and copy persistent values such as camera vectors.

The renderer builds a depth map from all static shadow casters when the landscape version changes. For the color pass, use `mesh.bounds()` and `batch.visible(camera, bounds, margin, output)` to drop instances outside the camera's projected rectangle. Bounds include translation, rotation and scale. Set a margin for shader displacement. The test is conservative, and it does not consider occlusion by other meshes.

A stationary camera reuses the opaque landscape's color and depth. The river, visitors, animals and overlays still render every moving frame. A slow host can request a lower-resolution pass without small decorations while moving the camera. Lighting for moving actors uses the landscape depth map and contact shadows. The renderer does not rebuild the light map for each footstep.

| Flag | Meaning |
| ---: | --- |
| 1 | Instances change each frame |
| 2 | The mesh changes each frame |
| 4 | Draw in the blended pass |
| 8 | Skip the shadow map |
| 16 | The material changes with time |
| 32 | Draw both sides of a face |
| 64 | Omit small scenery in preview mode |
| 128 | Allow a cutaway through opaque static scenery while following a subject |

To follow a subject, position the camera center at its body and pass a positive radius in world units as the fourth argument of `renderer.draw(camera, time, preview, radius)`. Foreground fragments of flagged batches fade through a dithered edge. The terrain, unflagged meshes and shadow map remain intact. Returning the radius to zero restores the normal view even if the camera is stationary. [Alder Reach](alder-reach.md#watch-a-journey) uses the same interpolated transform for models, picking and tracking. The optional `onPan` callback on `GeoOrbit` lets the host release tracking on manual movement.

The host declares the material behavior, camera controls, audio events and file actions. The standalone Zig module has no browser dependencies.
