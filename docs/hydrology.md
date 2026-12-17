# Erosion, shorelines and water access

Use `geo.hydrology` to apply rainfall to a height field and answer two separate questions. Which water belongs to the sea? Which pools can an agent enter from a particular land region? A covered channel can connect a pond to the sea while blocking surface travel.

## Preview erosion and undo it

Start with a [height field](world.md), an allocator and the mutable `corners` slice borrowed by the field. Use one drop per starting sample. The caller owns the random stream and its draw order.

```zig
const hydro = geo.hydrology;
var rain: [1024]hydro.Drop = undefined;
for (&rain, 0..) |*drop, i| {
    var stream = geo.rng.at(seed, i, 0, 71);
    drop.* = .{
        .pick = @truncate(stream.next()),
        .x = @floatCast(stream.float()),
        .z = @floatCast(stream.float()),
    };
}
var edit = geo.terrain.Edit.init(allocator);
defer edit.deinit();
const erosion = hydro.Erosion{ .start_above = level + 1, .cutoff = level - 0.5 };
if (try erosion.preview(field, null, &rain, &edit)) |dirty| {
    try edit.apply(corners, .forward);
    try refreshTerrain(field, dirty);
}
```

- The field needs at least three cells per axis. The optional mask replaces `null` with one strength from zero to one per **corner**. Zero protects a corner from change.
- Each drop selects an eligible corner by reducing `pick` modulo the number of unprotected corners strictly above `start_above`. Eligible corners are enumerated in row-major order before the first drop. X and Z samples range from zero to one, with 0.5 centered on the chosen corner.
- A step travels one cell along the slope with inertia. A downhill drop can lift sediment under a 3 × 3 brush and deposit it at four nearby corners as it slows or climbs. Motion uses bilinear slopes in double precision. Each write rounds to a 32-bit height. Later drops see earlier changes. Keep the original rain order when reproducing a map.
- `vertical_scale` converts height units into simulation units by division. `cutoff` stops a drop before it enters deep water. This model has no persistent water volume or sediment budget.
- The preview uses temporary height and start-index buffers, plus the retained edit plan. An empty rain list, zero steps or no eligible starts produce no changes. Failure clears the plan. Applying `.reverse` to the same layer restores the changed corners after a commit. Refresh the affected [terrain patches](scene.md#build-indexed-terrain), navigation and water data after either direction.

## Survey a map

```zig
const tiles = try allocator.alloc(hydro.Tile, field.width * field.depth);
defer allocator.free(tiles);
try hydro.classify(field, level, tiles);
// Add barriers and structures before taking the snapshot.
var survey = try hydro.Survey.init(allocator, field.width, field.depth, tiles);
defer survey.deinit();
var search = hydro.Search{ .allocator = allocator };
defer search.deinit();
if (survey.regionAt(origin)) |region| {
    const pool = try search.find(&survey, region, .{ .fresh_only = true });
    for (pool) |hop| recordReturnStep(hop.cell, hop.previous);
}
```

`classify` initializes every tile from the mean of its four corner heights. A mean strictly below `level` produces water. The terrain picker uses triangles, so an individual point on that tile can still be dry. Set tile kinds and barriers after classification or construct the entire tile array yourself.

| Kind | Ground travel | Surface travel | Carries sea connectivity |
| --- | --- | --- | --- |
| `.land` | Yes | No | No |
| `.obstacle` | No | No | No |
| `.water` | No | Yes | Yes |
| `.covered` | No | No | Yes |
| `.crossing` | Yes | No | Yes |

A barrier on either side of an edge blocks ground and surface travel in both directions. Sea connectivity follows all cardinally connected wet tiles touching the map edge, including covered water and crossings. It ignores movement barriers.

The survey owns a snapshot. Rebuild it after changes. Region IDs follow the first walkable cell in row-major order. The largest region wins by cell count with ties going to the first. Each region contains ordered `cells`, dry `shore` cells next to accessible non-walkable water, and the subset `fresh` with an adjacent inland wet tile. That last adjacency includes covered or fenced water. Use `Search.find` to establish actual access.

A query visits shore cells in region order and expands water east, west, south and north. An open edge to the outside rejects the entire pool. With `fresh_only`, even a fenced sea inlet is excluded. By default a pool touching another walkable region is rejected. To admit secondary islands, pass `.islands` with one boolean per region. Each other bank must be enabled and have no unfenced contact with water outside that pool, including covered water. The game decides which source regions and islands are eligible.

Each accepted cell appears once. Its `previous` is an earlier water cell or the original entry bank. Follow these links for a route home. The result borrows search scratch until the next query or deinitialization. Concurrent readers can share a survey with one search per worker.

## Check a trusted reference

Run `bash tools/compare-hydrology.sh /path/to/dinosaur-park` against the root of a trusted game snapshot. The script stages reference sources in a temporary directory and binds the survey's host allocator to the standalone allocator. No game dependency enters the normal build.

At game revision `0fc46c02882d7283ea657a120ea6b1f0b00cb339` the comparison uses four standalone generated islands with sides 64, 127, 128 and 192. It checks the water classification, all height bytes after 1,024 weighted drops per island, and exact undo. Region IDs, sea membership, ordered banks, accepted pools and return links are compared on those islands and on 48 additional grids before and after barrier edits. Public access and bridge policy stay in the test adapter. The fixtures exercise individual systems and do not establish full-game replay parity.
