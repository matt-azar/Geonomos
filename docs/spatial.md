# Finding nearby agents

Build one spatial snapshot after movement. Read it concurrently for the rest of the tick. An entry stores an application ID, a world position in the XZ plane and 32 flag bits. Each snapshot is independent of the source slice.

```zig
var index = try geo.spatial.Index.init(allocator, 32, 32, 16);
defer index.deinit();
try index.rebuild(entries);

const q = geo.spatial.Circle{
    .x = agent.x,
    .z = agent.z,
    .radius = 14,
    .filter = .{ .required = 1, .rejected = 4, .exclude = agent.id },
};
const nearby = try index.count(q);
if (try index.nearest(q)) |hit| {
    follow(hit.entry.id, hit.distance_squared);
}
```

The two dimensions count buckets. A 32 × 32 index with 16-unit buckets covers 512 × 512 world units starting at the origin. Entries outside that area go into edge buckets and keep their true coordinates. Smaller buckets reduce unrelated candidates at the expense of checking more buckets. Positions, radii and bucket sizes must be finite. The radius can be zero and points exactly on the circle are included. The index computes distances in double precision from the supplied single-precision coordinates.

## Choose a query

| Need | Operation |
| --- | --- |
| Just the number of matches | `try index.count(q)` |
| Closest eligible entry | `try index.nearest(q)` |
| Matching IDs in a reusable buffer | `try index.collect(q, ids)` |
| Unfiltered IDs | `try index.gather(x, z, radius, ids)` |
| Full entries, with optional early exit | `var it = try index.near(x, z, radius)`, then `it.next()` |
| A custom test over spans of entries | `var bins = try index.candidates(x, z, radius)`, then `bins.nextRow()` |
| All neighborhoods for use in several systems | `geo.spatial.Neighborhoods` |

A filter requires **every** bit in `required`, rejects **any** bit in `rejected` and skips entries with the given `exclude` ID. All three constraints are optional. Use `q.filter.accepts(entry)` to apply the same rules in a custom loop. IDs need not be unique. If your IDs are row indices, keep the original rows stable while resolving them. For generational handles you can map these IDs to a table of handles at snapshot time.

Lists follow bucket row, bucket column and then input order within each bucket. The nearest query breaks exact distance ties by smaller ID, then stable order. An iterator borrows the source until the next rebuild or deinitialization. A successful `collect` or `gather` returns the matched prefix of caller storage. Treat the entire supplied buffer as scratch, including on `error.NoSpaceLeft`.

## Cache a set of lists

```zig
var lists: geo.spatial.Neighborhoods = .{ .allocator = allocator };
defer lists.deinit();
try lists.rebuild(io, 4, &index, queries, 1_000_000);
for (0..lists.count()) |i| {
    for (try lists.get(i)) |id| interact(i, id);
}
```

The final argument caps the sum of all matching IDs. A parallel count pass gives each query an exact range. The caller computes offsets, checks the cap and reserves the result space. A second parallel pass fills those disjoint ranges. Each match uses four bytes plus a shared table of one offset per query and a final end offset. Memory is retained for the next call.

Lists borrow only the collection. Rebuilding the source index leaves old IDs available. Compare `lists.revision` with the same index's `revision` before using them against a newer tick. Rebuilding or freeing the collection invalidates its lists. An unsuccessful rebuild publishes no results. The [benchmark](../bench/spatial.zig) verifies the order for one and four workers against individual queries.
