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
