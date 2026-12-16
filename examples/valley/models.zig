//! Original low-poly models assembled from engine primitives. All dimensions
//! are in cell units. People and animals face their local positive Z axis.
const std = @import("std");
const geo = @import("geonomos");
const Mesh = geo.scene.Mesh;
const Transform = geo.geometry.Transform;
const V = geo.geometry.Vec3;
const v = V.init;
const rgb = geo.scene.Color.rgb;
const Ring = geo.scene.Ring;
const pi = std.math.pi;

pub const Material = enum(u8) { solid, leaves, river, grass, cursor, invalid, shadow, ground, route };

pub const Kind = enum(u32) {
    land,
    water,
    trail,
    fir,
    alder,
    rock,
    grass,
    flowers,
    rushes,
    cabin,
    tower,
    bridge,
    sign,
    // Everything from here is animated or interactive.
    shadow,
    jacket,
    head,
    sleeve,
    boot,
    stag,
    muzzle,
    antlers,
    thigh,
    shin,
    marker,
    pub const count = @typeInfo(Kind).@"enum".field_names.len;
    pub const dynamic = @backingInt(Kind.shadow);
};

fn box(m: *Mesh, center: V, size: V, color: u24) !void {
    try m.box(Transform.at(center).scaled(size), .rgb(color));
}
fn beam(m: *Mesh, a: V, b: V, size: f32, color: u24) !void {
    try m.box(Transform.beam(a, b, size).?, .rgb(color));
}

const round = [_]Ring{
    .{ .y = -0.5, .radius = 0 },
    .{ .y = -0.25, .radius = 0.46 },
    .{ .y = 0.16, .radius = 0.5 },
    .{ .y = 0.41, .radius = 0.32 },
    .{ .y = 0.5, .radius = 0 },
};
fn lump(m: *Mesh, center: V, size: V, color: u24) !void {
    try m.revolve(Transform.at(center).scaled(size), 6, &round, .rgb(color));
}
fn leaf(m: *Mesh, center: V, size: V, color: u24) !void {
    try m.revolve(Transform.at(center).scaled(size), 7, &round, rgb(color).tagged(@backingInt(Material.leaves)));
}

fn fir(m: *Mesh) !void {
    try box(m, v(0, 0.35, 0), v(0.14, 1.1, 0.14), 0x704931);
    const needles = [_]Ring{
        .{ .y = -0.06, .radius = 0 },   .{ .y = 0, .radius = 0.54 },
        .{ .y = 0.31, .radius = 0.31 }, .{ .y = 1, .radius = 0 },
    };
    const colors = [_]u24{ 0x175848, 0x227556, 0x329263, 0x50aa68 };
    for (colors, 0..) |color, i| {
        const a: f32 = @floatFromInt(i);
        const frame = Transform.at(v(0, 0.4 + a * 0.42, 0)).yaw(0.44 * a).scaled(v(1.25 - a * 0.21, 1.25 - a * 0.08, 1.23 - a * 0.21));
        try m.revolve(frame, 8, &needles, rgb(color).tagged(@backingInt(Material.leaves)));
    }
}

fn alder(m: *Mesh) !void {
    try beam(m, v(0, -0.23, 0), v(0, 1.18, 0), 0.135, 0x825438);
    try beam(m, v(0, 0.53, 0), v(0.38, 1.13, 0.14), 0.09, 0x906140);
    try beam(m, v(0, 0.69, 0), v(-0.4, 1.35, -0.17), 0.08, 0x906140);
    try leaf(m, v(0.28, 1.16, 0.14), v(0.95, 0.92, 1.1), 0xcad24f);
    try leaf(m, v(-0.36, 1.35, -0.16), v(0.99, 1.2, 1.11), 0xe7df61);
    try leaf(m, v(-0.26, 1.39, 0.32), v(0.81, 1.06, 0.79), 0xf8e866);
    try leaf(m, v(0.1, 1.81, -0.11), v(1.05, 1.25, 1.07), 0xfff382);
}

fn grasses(m: *Mesh, flower: bool, marsh: bool) !void {
    const tones = [_]u24{ 0x749b42, 0x8fb84d, 0xa9c956, 0x6a943b, 0xc2d561 };
    for (tones, 0..) |tone, i| {
        const a: f32 = @floatFromInt(i);
        const offset = Transform.identity.yaw(2.47 * a).translated(v(0, -0.02, 0.08 + 0.012 * a));
        const h: f32 = (if (marsh) @as(f32, 0.36) else 0.1) + 0.029 * a;
        const color = rgb(tone).tagged(@backingInt(Material.grass));
        try m.triangle(offset.point(v(-0.046, 0, 0)), offset.point(v(0.046, 0, 0)), offset.point(v(0.02, h, 0.085)), color);
        if (marsh and i % 2 == 0) {
            try m.box(offset.translated(v(0.01, h - 0.03, 0.05)).pitch(0.16).scaled(v(0.04, 0.17, 0.04)), .rgb(0x9b6335));
        }
        if (flower and i % 2 == 1) {
            try m.box(offset.translated(v(0.02, h, 0.078)).scaled(v(0.093, 0.054, 0.09)), .rgb(if (i == 1) 0xffbc32 else 0xfff6df));
        }
    }
}

fn cabin(m: *Mesh) !void {
    const trim = 0xffe7b5;
    try box(m, v(0, 0.04, 0), v(2.64, 0.38, 1.89), 0x685041);
    try box(m, v(0, 0.71, 0), v(2.36, 1, 1.54), 0xcf713d);
    for (0..6) |i| {
        const y = 0.27 + @as(f32, @floatFromInt(i)) * 0.16;
        try box(m, v(0, y, 0), v(2.39, 0.041, 1.56), 0xae542e);
    }
    for ([_]f32{ -1, 1 }) |d| {
        const edge = d * 1.17;
        try box(m, v(edge, 0.73, 0.77), v(0.104, 1, 0.086), trim);
        try box(m, v(edge, 0.73, -0.77), v(0.104, 1, 0.086), trim);
        for ([_]f32{ -1, 1 }) |side| {
            const x = side * 0.76;
            try box(m, v(x, 0.79, d * 0.8), v(0.54, 0.58, 0.05), trim);
            try box(m, v(x, 0.79, d * 0.84), v(0.44, 0.48, 0.04), 0x284958);
            try box(m, v(x, 0.79, d * 0.865), v(0.04, 0.48, 0.035), trim);
            try box(m, v(x, 0.81, d * 0.865), v(0.48, 0.04, 0.035), trim);
        }
        try m.triangle(v(edge, 1.18, -0.77), v(edge, 1.18, 0.77), v(edge, 1.85, 0), .rgb(0xe9a155));
        try box(m, v(edge, 0.8, 0), v(0.06, 0.56, 0.72), trim);
        try box(m, v(d * 1.22, 0.8, 0), v(0.045, 0.46, 0.6), 0x30566a);
        try box(m, v(d * 1.25, 0.8, 0), v(0.038, 0.46, 0.045), trim);
        try box(m, v(d * 1.25, 0.8, 0), v(0.038, 0.048, 0.66), trim);
        const roof = Transform.at(v(0, 1.48, d * 0.51)).pitch(d * 0.651);
        try m.box(roof.scaled(v(2.96, 0.15, 1.34)), .rgb(0xa73728));
        for (0..9) |i| {
            const x = @as(f32, @floatFromInt(i)) * 0.354 - 1.41;
            try m.box(roof.translated(v(x, 0.088, 0)).scaled(v(0.044, 0.043, 1.34)), .rgb(0xde6040));
        }
        try m.box(roof.translated(v(0, -0.027, d * 0.67)).scaled(v(3, 0.15, 0.052)), .rgb(0xf99b61));
    }
    try box(m, v(0, 1.92, 0), v(3, 0.13, 0.15), 0xd45435);
    try box(m, v(0, 0.63, 0.84), v(0.49, 0.85, 0.1), trim);
    try box(m, v(0, 0.61, 0.9), v(0.39, 0.8, 0.07), 0x28514a);
    try box(m, v(0.12, 0.59, 0.96), v(0.055, 0.06, 0.06), 0xffbc4a);
    try box(m, v(0, 0.17, 1.02), v(1.28, 0.23, 0.42), 0xb47843);
    try box(m, v(0, 0.07, 1.32), v(1.47, 0.15, 0.24), 0xc89159);
    try box(m, v(-0.72, 1.84, -0.36), v(0.34, 0.97, 0.34), 0x704b41);
    try box(m, v(-0.72, 2.34, -0.36), v(0.44, 0.14, 0.44), 0x473e39);
}

fn tower(m: *Mesh) !void {
    const oak = 0x83512d;
    const rail = 0xd99855;
    for ([_]f32{ -1, 1 }) |sign| {
        for ([_]f32{ -1, 1 }) |s| {
            try beam(m, v(s * 0.49, -0.28, sign * 0.49), v(s * 0.39, 1.34, sign * 0.39), 0.112, oak);
            try box(m, v(s * 0.47, 1.78, sign * 0.47), v(0.079, 0.95, 0.079), oak);
            try beam(m, v(s * 0.43, 0.16, sign * 0.45), v(-s * 0.42, 1.16, sign * 0.394), 0.065, rail);
            try beam(m, v(sign * 0.45, 0.16, s * 0.43), v(sign * 0.394, 1.16, -s * 0.42), 0.065, rail);
        }
        try box(m, v(0, 1.66, sign * 0.49), v(1.1, 0.081, 0.072), rail);
        try box(m, v(sign * 0.49, 1.66, 0), v(0.072, 0.081, 1.1), rail);
        try beam(m, v(sign * 0.21, 0, 0.89), v(sign * 0.21, 1.32, 0.56), 0.059, oak);
    }
    for (0..6) |i| {
        const y = 0.1 + @as(f32, @floatFromInt(i)) * 0.21;
        try box(m, v(0, y, 0.89 - y * 0.25), v(0.49, 0.048, 0.085), rail);
    }
    try box(m, v(0, 1.28, 0), v(1.23, 0.166, 1.23), oak);
    try box(m, v(0, 1.37, 0), v(1.26, 0.073, 1.26), 0xf2ba70);
    try box(m, v(0, 2.18, 0), v(1.5, 0.105, 1.5), 0x8d4a2c);
    try m.revolve(Transform.identity.yaw(pi / 4.0), 4, &.{
        .{ .y = 2.22, .radius = 1.16 }, .{ .y = 2.55, .radius = 0.29 }, .{ .y = 2.6, .radius = 0 },
    }, .rgb(0xfbb43e));
    try box(m, v(0, 2.84, 0), v(0.047, 0.66, 0.047), 0x5d4830);
    try m.triangle(v(0, 3.13, 0), v(0, 2.85, 0), v(0.48, 3.05, 0.015), rgb(0xe44727).tagged(@backingInt(Material.leaves)));
}

fn bridge(m: *Mesh) !void {
    for (0..5) |i| {
        const x = -0.4 + @as(f32, @floatFromInt(i)) * 0.2;
        try box(m, v(x, -0.04, 0), v(0.188, 0.1, 0.93), if (i % 2 == 0) 0xecaf69 else 0xd19255);
    }
    for ([_]f32{ -1, 1 }) |s| {
        try box(m, v(0, -0.13, s * 0.33), v(1, 0.11, 0.13), 0x804927);
        try box(m, v(0, -0.21, s * 0.421), v(0.124, 1.29, 0.124), 0x82502b);
        try box(m, v(0, 0.37, s * 0.421), v(1.01, 0.081, 0.083), 0xda8b40);
        try box(m, v(0, 0.18, s * 0.421), v(1.01, 0.049, 0.053), 0xad6b39);
        try box(m, v(0, 0.46, s * 0.421), v(0.147, 0.055, 0.147), 0xffcc81);
    }
}

fn signpost(m: *Mesh) !void {
    try box(m, v(0, 0.34, 0), v(0.073, 0.88, 0.074), 0x6d4533);
    try box(m, v(0, 0.62, 0), v(0.59, 0.25, 0.065), 0xf4c785);
    try box(m, v(0, 0.62, 0), v(0.53, 0.19, 0.077), 0x246353);
    try box(m, v(0, 0.62, 0), v(0.26, 0.032, 0.086), 0xfff0ba);
    try m.triangle(v(0.085, 0.56, 0.045), v(0.18, 0.62, 0.045), v(0.085, 0.68, 0.045), .rgb(0xfff0ba));
}

fn jacket(m: *Mesh) !void {
    try box(m, v(0, 0.128, 0), v(0.205, 0.263, 0.157), 0xffffff);
    try box(m, v(0, 0.15, -0.112), v(0.162, 0.213, 0.086), 0x886947);
    try box(m, v(0, 0.19, -0.153), v(0.178, 0.063, 0.026), 0xf8c26c);
}
fn head(m: *Mesh) !void {
    try lump(m, v(0, 0.096, 0.012), v(0.209, 0.221, 0.207), 0xffc998);
    try box(m, v(0, 0.129, -0.053), v(0.174, 0.123, 0.097), 0x563c2f);
    for ([_]f32{ -0.038, 0.038 }) |x| try box(m, v(x, 0.103, 0.104), v(0.022, 0.022, 0.015), 0x33281c);
    try box(m, v(0, 0.183, 0.019), v(0.247, 0.024, 0.239), 0xfac16a);
    try box(m, v(0, 0.216, 0), v(0.171, 0.058, 0.17), 0xfad592);
}

fn stag(m: *Mesh) !void {
    try lump(m, v(0, 0.045, 0), v(0.29, 0.329, 0.642), 0xc67c45);
    try lump(m, v(0, 0.12, 0.215), v(0.235, 0.289, 0.239), 0xcf854d);
    try m.box(Transform.at(v(0, 0.124, -0.315)).pitch(-0.68).scaled(v(0.089, 0.141, 0.082)), .rgb(0xffefd1));
    for ([_]f32{ -1, 1 }) |s| {
        for (0..4) |i| {
            const z = @as(f32, @floatFromInt(i)) * 0.093 - 0.18;
            try box(m, v(0.132 * s, if (i % 2 == 0) 0.1 else 0.071, z), v(0.02, 0.026, 0.034), 0xffe9bd);
        }
    }
}
fn muzzle(m: *Mesh) !void {
    try beam(m, v(0, 0, 0), v(0, 0.27, 0.105), 0.131, 0xba6a36);
    try lump(m, v(0, 0.278, 0.131), v(0.188, 0.201, 0.227), 0xe09552);
    try lump(m, v(0, 0.251, 0.241), v(0.138, 0.116, 0.166), 0xffc782);
    try box(m, v(0, 0.261, 0.318), v(0.081, 0.052, 0.047), 0x3d2b23);
    for ([_]f32{ -1, 1 }) |s| {
        try box(m, v(0.078 * s, 0.303, 0.195), v(0.029, 0.032, 0.032), 0x2e1f1a);
        try m.revolve(Transform.at(v(0.103 * s, 0.377, 0.087)).roll(-0.71 * s).scaled(v(0.073, 0.176, 0.066)), 4, &round, .rgb(0xb97042));
    }
}
fn antlers(m: *Mesh) !void {
    for ([_]f32{ -1, 1 }) |s| {
        try beam(m, v(0.035 * s, 0.335, 0.13), v(0.141 * s, 0.55, 0.048), 0.026, 0x77422c);
        try beam(m, v(0.086 * s, 0.43, 0.089), v(0.116 * s, 0.544, 0.159), 0.021, 0xb27f4d);
        try beam(m, v(0.119 * s, 0.504, 0.064), v(0.196 * s, 0.606, 0.094), 0.018, 0xdca465);
    }
}

pub fn make(kind: Kind, m: *Mesh) !void {
    switch (kind) {
        .land, .water, .trail, .marker => {},
        .fir => try fir(m),
        .alder => try alder(m),
        .rock => try m.revolve(Transform.identity.roll(0.17), 5, &round, .rgb(0xb2aea0)),
        .grass, .flowers, .rushes => try grasses(m, kind == .flowers, kind == .rushes),
        .cabin => try cabin(m),
        .tower => try tower(m),
        .bridge => try bridge(m),
        .sign => try signpost(m),
        .shadow => try m.revolve(.identity, 12, &.{
            .{ .y = 0, .radius = 0.5 }, .{ .y = 0, .radius = 0 },
        }, rgb(0x30291d).tagged(@backingInt(Material.shadow))),
        .jacket => try jacket(m),
        .head => try head(m),
        .sleeve => {
            try box(m, v(0, -0.08, 0), v(0.068, 0.169, 0.09), 0xffffff);
            try box(m, v(0, -0.183, 0), v(0.054, 0.057, 0.055), 0xffc998);
        },
        .boot => {
            try box(m, v(0, -0.107, 0), v(0.072, 0.219, 0.093), 0x39465a);
            try box(m, v(0, -0.218, 0.016), v(0.079, 0.064, 0.137), 0x553628);
        },
        .stag => try stag(m),
        .muzzle => try muzzle(m),
        .antlers => try antlers(m),
        .thigh => try lump(m, v(0, -0.077, 0), v(0.098, 0.266, 0.123), 0xb2683a),
        .shin => {
            try box(m, v(0, -0.098, 0), v(0.045, 0.218, 0.054), 0x965332);
            try box(m, v(0, -0.197, 0.006), v(0.056, 0.065, 0.079), 0x45291d);
        },
    }
}

test "every static model is a finite triangle list" {
    var mesh = Mesh.init(std.testing.allocator);
    defer mesh.deinit();
    for (0..Kind.count) |index| {
        const kind = std.enums.fromInt(Kind, @as(u32, @intCast(index))).?;
        mesh.clear();
        try make(kind, &mesh);
        if (kind == .land or kind == .water or kind == .trail or kind == .marker) continue;
        try std.testing.expect(mesh.vertices.items.len >= 3);
        try std.testing.expectEqual(0, mesh.vertices.items.len % 3);
        for (mesh.vertices.items) |vertex| try std.testing.expect(vertex.position.finite() and vertex.normal.finite());
    }
}
