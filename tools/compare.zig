//! Optional comparison against a locally supplied reference module.
//! See docs/separation.md. The package and CI never fetch the game.
const std = @import("std");
const original = @import("reference");
const geo = @import("geonomos");

test "integer and floating-point draws match the reference" {
    for (0..65536) |i| {
        var expected = original.at(137 * i, i % 251, i / 251, i % 5);
        var actual = geo.rng.at(137 * i, i % 251, i / 251, i % 5);
        errdefer std.debug.print("Divergence at case {d}\n", .{i});
        try std.testing.expectEqual(expected.next(), actual.next());
        try std.testing.expectEqual(expected.below(37), actual.below(37));
        try std.testing.expectEqual(expected.float(), actual.float());
        try std.testing.expectEqual(expected.range(-5, 100), actual.range(-5, 100));
    }
}
