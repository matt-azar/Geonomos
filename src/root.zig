//! Geonomos provides deterministic building blocks for simulation and
//! management games. Import this module as `geonomos`.
//!
//! Start with `World` for fixed-step state, entities, events and saves.
//! Use `route` for individual and parallel paths, `flow` for destinations
//! shared by many agents and `spatial` for proximity queries. `dispatch`
//! assigns workers and `inventory` reserves goods and storage. Terrain,
//! editing, model import and animation work without a graphics device.
//! Queue player input with `commands`, track payments with `finance` and
//! use `service` for admission, queues and timed visits.
//! Each module can also be used independently.
pub const World = @import("world.zig").World;
pub const Clock = @import("clock.zig").Clock;
pub const entity = @import("entity.zig");
pub const bindings = @import("bindings.zig");
pub const commands = @import("commands.zig");
pub const notices = @import("notices.zig");
pub const events = @import("events.zig");
pub const snapshot = @import("snapshot.zig");
pub const replay = @import("replay.zig");
pub const slots = @import("slots.zig");
pub const rng = @import("rng.zig");
pub const storage = @import("storage.zig");
pub const profile = @import("profile.zig");
pub const jobs = @import("jobs.zig");

pub const inventory = @import("inventory.zig");
pub const dispatch = @import("dispatch.zig");
pub const scenario = @import("scenario.zig");
pub const achievements = @import("achievements.zig");
pub const analytics = @import("analytics.zig");
pub const finance = @import("finance.zig");
pub const service = @import("service.zig");
pub const gates = @import("gates.zig");
pub const vehicle = @import("vehicle.zig");
pub const docking = @import("docking.zig");
pub const motion = @import("motion.zig");
pub const spatial = @import("spatial.zig");
pub const route = @import("route.zig");
pub const flow = @import("flow.zig");

pub const terrain = @import("terrain.zig");
pub const hydrology = @import("hydrology.zig");
pub const physics = @import("physics.zig");
pub const surface = @import("surface.zig");
pub const geometry = @import("geometry.zig");
pub const construction = @import("construction.zig");
pub const layout = @import("layout.zig");
pub const overlay = @import("overlay.zig");
pub const perspective = @import("perspective.zig");

pub const resources = @import("resources.zig");
pub const png = @import("png.zig");
pub const scene = @import("scene.zig");
pub const detail = @import("detail.zig");
pub const model = @import("model.zig");
pub const glb = @import("glb.zig");
pub const animation = @import("animation.zig");
pub const sound = @import("sound.zig");
pub const audio = @import("audio.zig");

test {
    _ = World;
    _ = Clock;
    _ = entity;
    _ = bindings;
    _ = commands;
    _ = notices;
    _ = events;
    _ = snapshot;
    _ = replay;
    _ = slots;
    _ = rng;
    _ = storage;
    _ = profile;
    _ = jobs;
    _ = inventory;
    _ = dispatch;
    _ = scenario;
    _ = achievements;
    _ = analytics;
    _ = finance;
    _ = service;
    _ = gates;
    _ = vehicle;
    _ = docking;
    _ = motion;
    _ = spatial;
    _ = spatial.Neighborhoods;
    _ = route;
    _ = route.Batch;
    _ = flow;
    _ = flow.Cache;
    _ = terrain;
    _ = hydrology;
    _ = physics;
    _ = surface;
    _ = geometry;
    _ = construction;
    _ = layout;
    _ = overlay;
    _ = perspective;
    _ = resources;
    _ = png;
    _ = scene;
    _ = detail;
    _ = model;
    _ = glb;
    _ = animation;
    _ = sound;
    _ = audio;
    _ = audio.wav;
}
