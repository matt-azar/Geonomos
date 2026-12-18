//! Integer, fixed-step mechanics for cell and graph simulations.
//! All lengths, loads and time steps use caller-defined model units.
//! See docs/physics.md for ranges and integration order.
const std = @import("std");
const t = std.testing;

/// Compaction and saturation are percentages. Dry density and the
/// density of the fluid share units. Pore space shrinks on compaction.
pub const Soil = struct {
    compaction: u8,
    saturation: u8,
    grain_density: u16 = 2650,
    fluid_density: u16 = 1000,

    pub fn density(s: Soil) u16 {
        const pores = 60 - @as(u32, @min(100, s.compaction)) * 35 / 100;
        return @intCast(((100 - pores) * s.grain_density + pores * s.fluid_density * @min(100, s.saturation) / 100) / 100);
    }

    /// Normalized shear resistance. Capillary bridges are strongest
    /// at intermediate saturation. Excess pore pressure reduces friction.
    pub fn strength(s: Soil) u16 {
        const wet: u32 = @min(100, s.saturation);
        const packing: u32 = @min(100, s.compaction);
        const cohesion = wet * (100 - wet) / 125;
        const effective = 100 - (wet -| 75) * 3;
        return @intCast(cohesion + (12 + packing) * effective / 100);
    }

    /// Discrete maximum stable height difference for loose grains.
    pub fn repose(s: Soil) u16 {
        return 1 + @as(u16, @intFromBool(s.strength() >= 46));
    }

    pub fn permeability(s: Soil) u8 {
        return 12 - @min(100, s.compaction) / 10;
    }
};

/// Static roof bending under distributed weight. Width is in tenths
/// of a cell. The effective column height approaches arch_depth as
/// surrounding material takes up the load. Gravity is in hundredths of g.
pub const Roof = struct {
    depth: u16,
    width: u8,
    arch_depth: u16,
    surcharge: u16 = 0,
    gravity: u8 = 100,

    pub fn stress(r: Roof, soil: Soil) u32 {
        const height = @as(u64, r.depth) * r.arch_depth * 100 / @max(1, @as(u32, r.depth) + r.arch_depth);
        const weight = height * soil.density() / 1000 + 100 * @as(u64, r.surcharge);
        return @intCast(weight * r.gravity * r.width * r.width / 1_000_000);
    }
};

/// Load sharing is simultaneous. First initialize every span, then
/// connect each undirected edge once, then integrate every span.
pub const Span = struct {
    load: u32,
    strength: u16,
    transferred: u32 = 0,
    received: u64 = 0,

    fn share(a: *Span, b: *Span, degree: u16) void {
        std.debug.assert(degree != 0);
        const amount = (a.load -| a.strength) / 2 / degree;
        a.transferred += amount;
        b.received += amount;
    }

    pub fn connect(a: *Span, b: *Span, degree_a: u16, degree_b: u16) void {
        a.share(b, degree_a);
        b.share(a, degree_b);
    }

    /// Integrate excess stress into damage. A supported span relaxes.
    pub fn advance(s: Span, damage: *u16, limit: u16) bool {
        const applied = @as(u64, s.load) - s.transferred + s.received;
        if (applied > s.strength) {
            damage.* +|= @intCast(@min(applied - s.strength, 65535));
        } else {
            damage.* -|= @intCast((s.strength - applied) / 2);
        }
        return damage.* >= limit;
    }
};

/// Move discrete grains until the slope is stable or the budget runs out.
/// A minimum difference of one prevents oscillation between equal cells.
pub fn slump(high: *u16, low: *u16, repose: u16, budget: u16) u16 {
    const excess = (high.* -| low.*) -| @max(1, repose);
    const amount = @min(budget, excess / 2 + excess % 2);
    high.* -= amount;
    low.* += amount;
    return amount;
}

/// Exchange equal-capacity reservoirs (0..100) by hydraulic head.
/// Positive drop favors a -> b. Only water above retention is mobile
/// under gravity, while a moisture gradient can also drive capillary flow.
/// Returns the signed volume moved from a to b.
pub fn flow(a: *u8, b: *u8, drop: i16, retention: u8, conductance: u8) i16 {
    std.debug.assert(a.* <= 100 and b.* <= 100);
    const head = @as(i32, a.*) - b.*;
    const gravity = if (retention == 0) @as(i32, drop) else if (drop >= 0) @min(@as(i32, drop), 2 * @as(i32, a.* -| retention)) else -@min(-@as(i32, drop), 2 * @as(i32, b.* -| retention));
    const wanted = @divTrunc(head + gravity, 2);
    const moved: i16 = @intCast(std.math.clamp(wanted, -@as(i32, @min(conductance, b.*, 100 - a.*)), @as(i32, @min(conductance, a.*, 100 - b.*))));
    a.* = @intCast(@as(i16, a.*) - moved);
    b.* = @intCast(@as(i16, b.*) + moved);
    return moved;
}

/// A cell's finite arrival capacity in one time step. Reset each step,
/// resolve in stable order and use separate lanes for opposing traffic.
pub const Passage = struct {
    used: u16 = 0,

    pub fn admit(p: *Passage, width: u16, size: u16) bool {
        if (size > width -| p.used) return false;
        p.used += size;
        return true;
    }
};

/// Fraction of steps available for forward motion (percent). Grip,
/// payload relative to body mass and upward grade are percentages.
/// A caller-supplied phase distributes pauses across independent movers.
pub fn canStep(grip: u8, payload: u8, grade: u8, phase: u8) bool {
    const effort = 100 + @as(u32, payload) * grade / 100;
    return @as(u32, phase % 100) * effort < @as(u32, grip) * 100;
}

test "water adds weight, extremes lose cohesion and packing changes permeability" {
    const moist = Soil{ .compaction = 60, .saturation = 45 };
    var wet = moist;
    wet.saturation = 100;
    var loose = moist;
    loose.compaction = 0;
    try t.expect(moist.strength() > wet.strength() and moist.strength() > loose.strength());
    try t.expect(moist.density() < wet.density() and loose.density() < moist.density());
    try t.expect(loose.permeability() > moist.permeability());
    var r = Roof{ .depth = 12, .width = 10, .arch_depth = 20 };
    const stress = r.stress(moist);
    r.width *= 2;
    try t.expect(r.stress(moist) >= 4 * stress);
    r.gravity = 0;
    try t.expectEqual(0, r.stress(moist));
}

test "load redistribution conserves force, weakens neighbors and permits recovery" {
    var a = Span{ .load = 100, .strength = 20 };
    var b = Span{ .load = 20, .strength = 30 };
    var c = b;
    a.connect(&b, 2, 1);
    c.connect(&a, 1, 2);
    try t.expectEqual(a.transferred, b.received + c.received);
    var damage: u16 = 0;
    try t.expect(!b.advance(&damage, 20));
    try t.expect(b.advance(&damage, 20));
    b.received = 0;
    try t.expect(!b.advance(&damage, 20));
}

test "hydraulic gradient, downhill drainage, saturation and barriers conserve water" {
    var a: u8 = 50;
    var b: u8 = 50;
    try t.expectEqual(0, flow(&a, &b, 30, 55, 10));
    try t.expectEqual(10, flow(&a, &b, 30, 0, 10));
    try t.expectEqual(-10, flow(&a, &b, 0, 0, 10));
    try t.expectEqual(0, flow(&a, &b, 100, 0, 0));
    a = 100;
    b = 99;
    try t.expectEqual(1, flow(&a, &b, 50, 0, 10));
    try t.expectEqual(199, @as(u16, a) + b);
}

test "granular relaxation, passage capacity and load-dependent travel" {
    var high: u16 = 13;
    var low: u16 = 1;
    try t.expectEqual(2, slump(&high, &low, 2, 2));
    try t.expectEqual(3, slump(&high, &low, 2, 100));
    try t.expectEqual(0, slump(&high, &low, 2, 100));
    try t.expectEqual(14, high + low);
    var lane = Passage{};
    try t.expect(lane.admit(3, 2));
    try t.expect(!lane.admit(3, 2));
    try t.expect(lane.admit(3, 1));
    try t.expect(canStep(100, 100, 0, 70));
    try t.expect(!canStep(100, 100, 100, 70));
    try t.expect(!canStep(50, 0, 0, 70));
}
