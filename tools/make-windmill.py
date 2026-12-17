"""Rebuild the original Windmill Hill GLB fixture with Blender 4.3.

blender -b --factory-startup --python-exit-code 1 --python tools/make-windmill.py
"""

import random
from math import cos, pi, sin, tau
from pathlib import Path

import bpy
from mathutils import Matrix, Quaternion
from mathutils import Vector as V

bpy.ops.wm.read_factory_settings(use_empty=True)
scene = bpy.context.scene
scene.render.fps = 24
scene.frame_start, scene.frame_end = 0, 192
rng = random.Random(714)
identity = Matrix.Identity(3)


class Builder:
    def __init__(self):
        self.points, self.faces, self.colors = [], [], []

    def polygon(self, points, color):
        self.faces.append(tuple(range(len(self.points), len(self.points) + len(points))))
        self.points.extend(points)
        self.colors.append(color)

    def box(self, center, size, color, axes=identity):
        half = V(size) * 0.5
        p = [V(center) + axes @ V([half[j] if i & (1 << j) else -half[j] for j in range(3)]) for i in range(8)]
        for f in [(0, 2, 3, 1), (4, 5, 7, 6), (0, 1, 5, 4), (2, 6, 7, 3), (0, 4, 6, 2), (1, 3, 7, 5)]:
            self.polygon([p[i] for i in f], color)

    def beam(self, start, end, width, color):
        v = V(end) - V(start)
        self.box(
            (V(start) + V(end)) / 2, (width, width, v.length), color, v.to_track_quat("Z", "Y").to_matrix()
        )

    def turned(self, center, rings, colors, n=10, axes=identity, phase=0):
        def ring(h, r):
            return [
                V(center) + axes @ V((r * cos(i * tau / n + phase), r * sin(i * tau / n + phase), h))
                for i in range(n)
            ]

        prev = ring(*rings[0])
        self.polygon(prev[::-1], colors[0])
        for j, (h, r) in enumerate(rings[1:]):
            current = ring(h, r)
            for i in range(n):
                self.polygon([prev[i - 1], prev[i], current[i], current[i - 1]], colors[j])
            prev = current
        self.polygon(prev, colors[-1])

    def make(self, name, parent=None):
        mesh = bpy.data.meshes.new(name)
        mesh.from_pydata(self.points, [], self.faces)
        tint = mesh.color_attributes.new(name="Tint", type="BYTE_COLOR", domain="CORNER")
        mesh.color_attributes.active_color = tint
        for face, color in zip(mesh.polygons, self.colors):
            srgb = (*(v / 255 for v in bytes.fromhex(color)), 1)
            for i in face.loop_indices:
                tint.data[i].color_srgb = srgb
        obj = bpy.data.objects.new(name, mesh)
        scene.collection.objects.link(obj)
        obj.parent = parent
        return obj


def radial(r, angle, z):
    return V((sin(angle) * r, -cos(angle) * r, z))


def turn(angle):
    return Matrix.Rotation(angle, 3, "Z")


oak, wood, dark = "ad6538", "784331", "462d2b"
cream, white, glass = "f6d490", "ffe9c4", "27505a"
red, brass = "bf4933", "ffb937"
turquoise, teal, blue = "3c9990", "22616a", "234453"

hill = Builder()
hill.turned(
    (0, 0, 0),
    [(-0.85, 3.55), (-0.7, 4.05), (-0.19, 4.34), (-0.17, 4.42), (-0.045, 4.42), (0, 4.34)],
    ["725044", "a06c48", "596b42", "7ca845", "a5c953"],
    20,
)
for j in range(6):
    hill.box(
        (sin(j * 0.85) * 0.11, -1.52 - j * 0.48, 0.018),
        (1.16, 0.46, 0.055),
        rng.choice(["e9bf7b", "e5b780", "e8c78c"]),
        turn(rng.uniform(-0.09, 0.09)),
    )
for i in range(155):
    a, r = rng.random() * tau, rng.uniform(1.8, 4.0)
    p = radial(r, a, 0)
    if (abs(p.x) < 0.85 and p.y < 0) or (abs(p.x) > 1.65 and p.y > -1.4):
        continue
    col = rng.choice(["739e42", "608d3d", "ced454", "f9dd62", "8cbb3d"])
    h = rng.uniform(0.12, 0.34)
    for side in (-1, 1):
        hill.beam(p, p + V((side * h * 0.43, 0, h)), h * 0.17, col)
    if i % 3 == 0:
        hill.box(p + V((0, 0, h)), (0.099, 0.096, 0.085), rng.choice(["ffebb0", "ffb528", "e75933"]), turn(a))
for j in range(7):
    a, b = 0.34 + j * 0.31, 0.65 + j * 0.31
    hill.box(radial(3.83, a, 0.34), (0.135, 0.135, 0.68), oak, turn(a))
    hill.box(radial(3.83, a, 0.64), (0.19, 0.19, 0.075), cream, turn(a))
    if j < 6:
        for h in (0.21, 0.48):
            hill.beam(radial(3.83, a, h), radial(3.83, b, h), 0.085, wood)
for i in range(23):
    a = rng.uniform(0.35, tau - 0.35)
    p = radial(rng.uniform(3.65, 4.04), a, -0.01)
    r = rng.uniform(0.085, 0.34)
    color = rng.choice(["848574", "b6a995", "cbbea2"])
    hill.turned(p, [(0, r), (r * 0.7, r * 0.65), (r * 0.92, r * 0.3)], [color, color], 5, phase=a)
root = hill.make("Windmill Hill")

# Multiple scene nodes share a single pine mesh.
pine = Builder()
pine.turned((0, 0, 0), [(0, 0.09), (1.32, 0.065)], [wood], 6)
for j, tint in enumerate(["246051", "39854f", "60a34e"]):
    r = 0.62 - j * 0.11
    pine.turned(
        (0, 0, 0.48 + j * 0.48), [(0, r * 0.82), (0.07, r), (1.0, 0.03)], ["1f5748", tint], 7, phase=j * 0.36
    )
first = pine.make("Pine", root)
for i, (x, y, s) in enumerate(
    [(-2.55, 1.7, 1.54), (-3.36, 0.35, 1.03), (-2.37, -0.34, 0.72), (2.4, 2.1, 1.28), (0.8, 3.3, 0.81)]
):
    tree = first if not i else first.copy()
    if i:
        scene.collection.objects.link(tree)
    tree.location, tree.scale = (x, y, 0), (s, s, s)
    tree.rotation_euler.z = i

mill = Builder()


def layer(z, top, r, end, color):
    mill.turned((0, 0, 0), [(z, r), (top, end)], [color], 12, phase=pi / 12)


layer(0, 0.48, 1.48, 1.42, "948779")
layer(0.46, 0.58, 1.48, 1.45, "c6b69c")
layer(0.5, 4.76, 1.39, 0.94, white)
for h, r, c in [
    (2.01, 1.3, dark),
    (2.15, 1.8, oak),
    (2.28, 1.8, wood),
    (4.15, 1.09, wood),
    (4.46, 1.085, oak),
    (4.62, 1.31, dark),
]:
    layer(h, h + 0.13, r, r, c)
for i in range(12):
    a, b = (i + 0.5) * tau / 12, (i + 1.5) * tau / 12
    mill.beam(radial(1.22, a, 1.51), radial(1.72, a, 2.2), 0.105, wood)
    mill.box(radial(1.73, a, 2.685), (0.08, 0.08, 0.68), oak, turn(a))
    for h in (2.65, 3):
        mill.beam(radial(1.73, a, h), radial(1.73, b, h), 0.062, dark)
    mill.beam(radial(1.24, a, 2.36), radial(1.044, a, 4.25), 0.08, wood)
    mill.beam(radial(1.09, a, 4.27), radial(1.32, a, 4.65), 0.086, dark)
for i in range(0, 12, 2):
    a = i * tau / 12
    for top in [False, True]:
        if not top and not i:
            continue
        for x, z, y, w, d, h, tint in [
            (0, 0, 0, 0.51, 0.115, 0.75, dark),
            (0, 0, 0.065, 0.4, 0.06, 0.6, glass),
            (0, 0, 0.102, 0.04, 0.04, 0.6, cream),
            (0, 0.055, 0.106, 0.41, 0.04, 0.042, cream),
            (0, -0.39, 0.02, 0.69, 0.26, 0.073, oak),
            (0, 0.37, 0.02, 0.64, 0.22, 0.093, red),
            (-0.323, 0, 0, 0.14, 0.11, 0.68, red),
            (0.323, 0, 0, 0.14, 0.11, 0.68, red),
        ]:
            r = (1.07 if top else 1.246) + y
            mill.box(turn(a) @ V((x, -r, (3.52 if top else 1.28) + z)), (w, d, h), tint, turn(a))
mill.box((0, -1.326, 0.81), (0.95, 0.22, 1.59), dark)
for j in range(5):
    mill.box((0.148 * (j - 2), -1.448, 0.762), (0.139, 0.05, 1.42), [teal, turquoise][j % 2])
for z in (0.31, 1.22):
    mill.box((0, -1.48, z), (0.81, 0.06, 0.079), blue)
mill.box((0.25, -1.53, 0.71), (0.096, 0.094, 0.095), brass)
mill.box((0, -1.41, 1.62), (1.22, 0.44, 0.145), oak)
for z, top, r, r2, c in [
    (4.74, 4.84, 1.48, 1.48, blue),
    (4.84, 5.32, 1.5, 1.06, teal),
    (5.31, 5.68, 1.12, 0.7, "297f80"),
    (5.66, 6.03, 0.76, 0.18, turquoise),
    (6.02, 6.14, 0.21, 0.16, brass),
    (6.1, 6.77, 0.05, 0.05, dark),
]:
    layer(z, top, r, r2, c)
mill.box((0.37, 0, 6.56), (0.71, 0.065, 0.31), red)
mill.box((0.7, 0, 6.54), (0.083, 0.078, 0.31), brass)
mill.box((0, 0, 6.8), (0.15, 0.15, 0.15), brass)
shaft = Matrix.Rotation(pi / 2, 3, "X")
mill.turned((0, -0.91, 4.63), [(0, 0.16), (1.16, 0.16)], [dark], axes=shaft)
for i in range(4):
    p = (1.88 + (i % 2) * 0.6, -0.66 + (i // 2) * 0.56, 0.03)
    mill.turned(
        p,
        [(0, 0.25), (0.38, 0.33), (0.62, 0.16), (0.74, 0.097), (0.79, 0.15)],
        ["d8a050", "ecc579", wood, "ffd783"],
        8,
    )
    mill.turned(p, [(0.35, 0.335), (0.376, 0.34)], [oak], 8)
tower = mill.make("Mill", root)

# Place the axle at the origin of the moving child, clear of the gallery.
wheel = Builder()
for j in range(4):
    axes = Matrix.Rotation(pi / 4 + j * pi / 2, 3, "Y")

    def piece(x, y, z, w, d, h, color, axes=axes):
        wheel.box(axes @ V((x, y, z)), (w, d, h), color, axes)

    piece(0, 0, 1.66, 0.132, 0.147, 3.32, wood)
    piece(0.033, -0.087, 1.66, 0.06, 0.053, 3.32, oak)
    piece(0.583, 0, 2.101, 0.048, 0.064, 2.46, oak)
    for i in range(7):
        piece(0.315, 0, 1.05 + i * 0.34, 0.503, 0.038, 0.334, [red, cream, white, white, white, cream, red][i])
    for i in range(8):
        piece(0.26, -0.045, 0.88 + i * 0.34, 0.786, 0.055, 0.045, wood)
    for h in (0.84, 3.26):
        piece(0, 0, h, 0.157, 0.171, 0.117, brass)
wheel.turned(
    (0, 0.17, 0),
    [(0, 0.29), (0.32, 0.29), (0.38, 0.247), (0.48, 0.159), (0.512, 0.101)],
    [dark, oak, red, brass],
    axes=shaft,
)
rotor = wheel.make("Sails", tower)
rotor.location = (0, -2.06, 4.63)
rotor.rotation_mode = "QUATERNION"
for i in range(5):
    rotor.rotation_quaternion = Quaternion((0, 1, 0), tau * i / 4)
    rotor.keyframe_insert(data_path="rotation_quaternion", frame=i * 48)
action = rotor.animation_data.action
action.name = "Turn"
for curve in action.fcurves:
    for key in curve.keyframe_points:
        key.interpolation = "LINEAR"
scene.frame_set(0)
bpy.ops.export_scene.gltf(
    filepath=str(Path(__file__).resolve().parents[1] / "examples/models/windmill.glb"),
    export_format="GLB",
    export_texcoords=False,
    export_vertex_color="ACTIVE",
    export_active_vertex_color_when_no_material=True,
    export_materials="NONE",
    export_force_sampling=False,
    export_frame_range=True,
    export_optimize_animation_size=True,
    export_anim_slide_to_zero=True,
    export_cameras=False,
    export_lights=False,
)
