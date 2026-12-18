# Cell and graph physics

`geonomos.physics` provides allocation-free integer calculations for fixed-step simulations. The caller owns the grid or graph, active region, update frequency and saved state. The parameters are illustrative. Calibrate them against the material and cell size you want to simulate.

## Soil and water

`Soil` takes compaction and saturation percentages from 0 to 100. Its density combines the mass of grains with the mass of water in the pores. The default densities are in kg/m³. Strength combines a friction term with an intermediate-moisture cohesion peak. The resulting strength, permeability and slope limits are relative units.

```zig
var top: u8 = 90;
var bottom: u8 = 45;
const soil = geo.physics.Soil{ .compaction = 60, .saturation = top };
const drained = geo.physics.flow(&top, &bottom, 32, 55, soil.permeability());
// Six units move down. The reservoirs now hold 84 and 51.
```

Give each reservoir equal capacity (100 units). Positive drop adds downhill head in the same units, and negative drop favors the reverse direction. Use zero retention for open water. Positive retention limits gravity-driven drainage to mobile water while allowing capillary exchange. Conductance caps the transfer per call. Omit impermeable edges. Process pairs in a reproducible order as each call changes both reservoirs. Track water entering and leaving at boundaries separately.

`slump` moves whole units down a height difference, with a caller-defined repose limit and movement budget. Each move reduces gravitational potential. Visit only changed cells and their neighbors, or iterate to equilibrium for a static pile.

## Structural support

1. Construct a `Roof` for each supported opening. Width is in tenths of a cell. Depth and arch depth use whole cells. Arch depth limits how much of the column bears on the opening. Surcharge adds extra column weight in units of one cell of water. Stress scales with gravity and the square of the width.
2. Initialize each `Span` with that stress as load and the local strength. For each undirected support link, call `a.connect(&b, degree_a, degree_b)` once. Count only participating links. This transfers up to half the overload to neighbors without reusing incoming load during the same step.
3. Call `advance` on each span with its persistent damage counter and failure limit. Record failures before changing topology. Rebuild transient spans each step. The caller decides what happens to failed material and how supports change.

## Movement

Use one `Passage` per constrained destination or lane. Clear usage each tick and call `admit` in deterministic order. Set size and capacity in the same units. Provide independent lanes for opposing traffic where needed. This bounds simultaneous entries and allows several occupants in a cell.

`canStep` converts available grip, relative payload and uphill grade into a travel rate. Supply a phase from 0 to 99 that cycles through the full range over time. A loaded mover on a 100% grade with its own mass in cargo and full grip advances on half the steps. Test traction before reserving a lane.
