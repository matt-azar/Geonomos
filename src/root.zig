//! Geonomos provides deterministic building blocks for simulation and
//! management games. Import this module as `geonomos`.
//!
//! Start with `World` for fixed-step state, entities, events and saves.
//! Use `route` for individual and parallel paths, `flow` for destinations
//! shared by many agents and `spatial` for proximity queries. `dispatch`
//! assigns workers and `inventory` reserves goods and storage. Terrain,
//! editing, scene generation and animation work without a graphics device.
//! Each module can also be used independently.
pub const rng = @import("rng.zig");
pub const storage = @import("storage.zig");
pub const inventory = @import("inventory.zig");
pub const dispatch = @import("dispatch.zig");
pub const jobs = @import("jobs.zig");
pub const terrain = @import("terrain.zig");
pub const surface = @import("surface.zig");
pub const geometry = @import("geometry.zig");
pub const scene = @import("scene.zig");
pub const animation = @import("animation.zig");
pub const audio = @import("audio.zig");
pub const layout = @import("layout.zig");
pub const motion = @import("motion.zig");
pub const spatial = @import("spatial.zig");
pub const route = @import("route.zig");
pub const flow = @import("flow.zig");

pub const Clock = @import("clock.zig").Clock;
pub const entity = @import("entity.zig");
pub const events = @import("events.zig");
pub const snapshot = @import("snapshot.zig");
pub const replay = @import("replay.zig");
pub const World = @import("world.zig").World;

test {
    _ = Clock;
    _ = entity;
    _ = events;
    _ = snapshot;
    _ = replay;
    _ = World;
    _ = rng;
    _ = storage;
    _ = inventory;
    _ = dispatch;
    _ = jobs;
    _ = terrain;
    _ = surface;
    _ = geometry;
    _ = scene;
    _ = animation;
    _ = audio;
    _ = audio.wav;
    _ = layout;
    _ = motion;
    _ = spatial;
    _ = spatial.Neighborhoods;
    _ = route;
    _ = route.Batch;
    _ = flow;
    _ = flow.Cache;
}
