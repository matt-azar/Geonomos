//! Deterministic building blocks for simulation games.
pub const rng = @import("rng.zig");
pub const storage = @import("storage.zig");
pub const jobs = @import("jobs.zig");
pub const terrain = @import("terrain.zig");
pub const spatial = @import("spatial.zig");
pub const route = @import("route.zig");

test {
    _ = rng;
    _ = storage;
    _ = jobs;
    _ = terrain;
    _ = spatial;
    _ = route;
}
