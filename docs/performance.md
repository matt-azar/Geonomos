# Measuring the simulation

Run the portable benchmarks with Zig 0.17.1. They verify their results and report elapsed wall time. CI checks correctness without enforcing a machine-dependent timing threshold.

```sh
zig build bench -Doptimize=ReleaseFast
zig build bench-routes -Doptimize=ReleaseFast
```

For a paired run against the original, provide a trusted local copy of the reference modules described in [the migration notes](separation.md).

```sh
./tools/compare-systems.sh /path/to/native/src --bench
```

The optional [comparison program](../tools/measure.zig) drops one warm-up pair, alternates order and reports the median of seven samples per implementation in nanoseconds. It stops on a signature mismatch. The script runs the untimed comparison tests first. It builds the reference only in a temporary directory.

## One reference run

Linux x86-64 cloud VM, Xeon Platinum 8573C, four CPUs of quota, Zig 0.17.1 ReleaseFast, December 16, 2026. Times below are milliseconds per **whole batch**. Repeat locally for decisions about performance. The data is synthetic, and shared hardware, cache state and scheduling introduce noise.

| Workload | Original | Geonomos |
| --- | ---: | ---: |
| Clone a 64 KiB grid 512 times | 11.82 | 11.54 |
| 262,144 terrain samples | 3.52 | 2.00 |
| Spatial rebuild + 8,192 lookups, host filters rows | 1.55 | 3.21 |
| Same, filtered iterator | 1.69 | 3.28 |
| Same, collect matching IDs | 1.64 | 1.20 |
| 128 batches of 8,192 random draws, 1 worker | 3.53 | 3.46 |
| Same, 4 workers | 8.82 | 7.26 |
| 128 unweighted ground paths | 32.94 | 29.69 |
| 128 road-preferring paths with gate access | 20.04 | 16.65 |
| Same requests without gate access | 76.40 | 59.21 |

Each spatial row compares the same ordered ID checksum on a 512×512 world with integer positions, bucket width 16 and query radius 14. Choose `Index.gather` with a reusable output slice for repeated dense ID queries. It returns only the matched prefix. `Index.near` can stop on the first useful hit and provides full entries. `Index.candidates` yields contiguous bucket rows for custom filtering. The iterator and row scan were slower here. The circle queries compute distance in f64, while the reference and host filtering use f32. Include boundary cases when adapting a simulation that relies on rounding.

Worker setup is outside the timed region. The job workload is intentionally small per row. Scheduling cost dominated the four-worker run on this machine. Use the inline single-worker path for inexpensive jobs unless end-to-end measurements justify concurrency.

Each route row uses the same 128 origin/destination pairs on a 128×128 obstacle grid. Checksums include expansions and ordered cells, including unsuccessful requests. The original reads game flags directly. Geonomos uses a pretranslated movement map. Initial fixture translation here took 0.72–1.14 ms per class, reported separately as a single sample. Timed searches reuse allocations. A live game also pays for edits and cache invalidation.

For a shared goal, compare `bench-routes` separately. It includes a reverse field build and 1,024 next-step lookups on one side and 1,024 complete A* paths on the other. It is a different workload from requests with unrelated destinations. None of these measurements establish frame time, memory use or parity for a full game.

## Independent destinations

```sh
zig build bench-batch -Doptimize=ReleaseFast
zig build bench-batch -Doptimize=ReleaseFast -- --large
```

[This benchmark](../bench/batch.zig) generates independent endpoint pairs on maps with roads, barriers, gates and obstacles. It alternates movement profiles, includes unsuccessful trips and leaves optional region labels unprepared. It compares each path cell, cost and expansion count with individual A* before and after timing. The checksum covers the same data. The benchmark warms storage and rotates the order of worker counts over seven samples. A run includes job dispatch, synchronization, searching and storing complete paths. It excludes map construction, initial allocations and result verification.

On the Linux VM above, medians of four runs of that seven-sample test were as follows. All times are milliseconds per batch.

| Map | Trips | 1 worker | 2 workers | 4 workers | Checksum |
| --- | ---: | ---: | ---: | ---: | --- |
| 96 × 96 | 384 | 78.48 | 41.46 | 27.98 | `815ca311690800cf` |
| 512 × 512 | 48 | 323.55 | 172.90 | 139.33 | `ee4cf2259ade2d92` |

The main node array now uses 16 bytes per cell. Repeating both workloads with a 24-byte version in alternating order produced the same checksums. Four-worker medians for that version were 32.87 ms and 129.94 ms respectively. The memory reduction is predictable. Its timing effect varied by workload. Both tests used zero caller retries after warm-up. Use `retainedBytes()` to track the actual array capacities for the workload you supply. The [navigation guide](navigation.md#independent-destinations) covers storage lifetimes and retries.

## Filtered neighborhoods

Run `zig build bench-spatial -Doptimize=ReleaseFast`. This [independent benchmark](../bench/spatial.zig) places 8,192 agents at fractional positions. Each agent excludes its own ID and one flag bit, queries a 14-unit radius and sees about 9.5 eligible neighbors on average. The workload yields 77,920 ordered matches with checksum `6267e7215bdd5128`. The index already exists at the start of each sample.

| Operation across 8,192 agents | Median ms |
| --- | ---: |
| Count by iterating full entries | 3.03 |
| Count only | 1.33 |
| Collect IDs into one reusable buffer | 1.54 |
| Store all neighborhoods, one worker | 2.94 |
| Store all neighborhoods, four workers | 1.59 |

These are medians of six runs on the VM above. Each run rotates operation order and reports a median of nine samples. Counting and collecting evaluate flag, ID and distance predicates together. An earlier version that skipped the distance test on a rejected flag took 3.26 ms to count and 3.41 ms to collect on this mixed population. The [cached lists](spatial.md#cache-a-set-of-lists) need both a count and a fill pass. Use them when multiple systems need the same results. For one pass the individual queries use less memory.

## Delivery assignments

Run `zig build bench-dispatch -Doptimize=ReleaseFast`. The [fixture](../bench/dispatch.zig) evaluates 64 drivers against 24 stops on the 96 × 96 road map. Each has one of two gate policies. It checks all 1,536 costs, including unreachable destinations, then fills every job with assignment checksum `d5ecd0c5ca48fb8a`. The following medians come from five runs on the VM above. Each run rotates the order of methods over seven samples. The map, road transform and regions are ready before timing.

| Operation | Median ms |
| --- | ---: |
| Four workers, full A* paths and cost extraction | 54.32 |
| Four workers, A* costs only | 53.59 |
| One worker, rebuild 48 reverse fields and read costs | 70.04 |
| Four workers, rebuild all 48 cached fields and read costs | 28.52 |
| Reuse the existing fields and read all costs | 0.026 |
| Solve the assignment from existing costs | 0.010 |

The estimate for one [assignment](dispatch.md) averages 100 solves per sample. Computing the matrix dominated this workload. The cost-only batch retained 933,256 bytes across its internal arrays. Asking for full paths grew the same batch to 1,987,976 bytes. Both reuse the node and heap scratch. This excludes input requests and the caller's cost matrix. Skipping path storage made a larger difference to memory than to wall time.

The [field cache](navigation.md#reuse-several-destination-fields) retained 8,106,752 bytes of steps and work queues, plus indexing storage. The rebuild row clears the keys while keeping those buffers. Reuse measures another round on an unchanged map and roster. It still groups all requests and looks up each cost. Moving origins can also reuse the fields. Map edits or new profiles can require rebuilding. Storage grows with map area and the number of distinct goals and policies, so the best choice depends on both memory and the frequency of edits.
