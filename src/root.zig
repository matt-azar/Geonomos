//! Deterministic building blocks for simulation games.
pub const rng = @import("rng.zig");
pub const storage = @import("storage.zig");
pub const jobs = @import("jobs.zig");
pub const terrain = @import("terrain.zig");
pub const spatial = @import("spatial.zig");
pub const route = @import("route.zig");
pub const flow = @import("flow.zig");

pub const Clock = @import("clock.zig").Clock;
pub const entity = @import("entity.zig");
pub const events = @import("events.zig");
pub const snapshot = @import("snapshot.zig");
pub const World = @import("world.zig").World;

test {
    _ = Clock;
    _ = entity;
    _ = events;
    _ = snapshot;
    _ = World;
    _ = rng;
    _ = storage;
    _ = jobs;
    _ = terrain;
    _ = spatial;
    _ = route;
    _ = flow;
}
