# Scenes and animation

`geonomos.scene` builds CPU-side meshes and instance data. No window, graphics API or JavaScript runtime is required to generate or test a scene. Coordinates are right-handed with Y up. The [reserve models](../examples/valley/models.zig) and [scene assembly](../examples/valley/display.zig) are complete examples.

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

## Place parts relative to one another

`geometry.Transform` stores three basis columns and a translation, each a `Vec3`. Points include translation. Vectors ignore it. For a pivot on a moving parent, compose the child frame with `parent.compose(child)`. Local operations apply from right to left, so `Transform.at(p).yaw(angle).scaled(size)` scales first, rotates around Y, then translates. All angles are radians. Use positive, nonzero dimensions to preserve winding.

Use `Transform.beam(a, b, width)` for a box joining two points. To pick an oriented box, invert its frame, transform the ray and call `Bounds.intersect` on the local bounds. The transformed ray preserves the original hit parameter, so results from differently scaled objects can be compared directly.

## Articulate a character

`animation.gait(cycles, cycle_distance, lift, stance)` returns a local foot offset. During stance, the foot moves backward relative to the body so its world position stays fixed if body speed matches travel per cycle. Offset the phases of different legs. During swing, sample a surface at the desired foot position and add the returned height.

`animation.twoBone(root, target, bend, upper, lower)` solves the intermediate joint and actual endpoint for two links. The bend vector selects the direction of the joint. Targets outside reach are clamped, including points too close to the origin for unequal link lengths. The result indicates whether the target had to move.

For reproducibility, use the simulation tick plus `Clock.alpha()` for animation. Rebuild poses from simulation data and keep cosmetic state out of snapshots.
