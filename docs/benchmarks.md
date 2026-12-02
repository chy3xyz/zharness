# Benchmarks

zharness ships a small, self-contained benchmark harness so performance claims
can be checked instead of asserted.

## Run it

```bash
zig build bench                      # measures the Debug install
zig build bench -Doptimize=ReleaseFast
zig build bench -Doptimize=ReleaseSmall
```

`bench` always compiles the harness itself with `ReleaseFast` (timings from a
Debug build are meaningless); the install mode only changes the `zh` binary
whose size and startup are measured.

## Methodology

- **Machine**: macOS 27.0.1 (build 26A434), Apple M1 Pro (10 cores), aarch64.
- **Allocator**: `std.heap.c_allocator` (the harness links libc). Earlier
  versions used `page_allocator`, whose per-allocation `mmap` inflated
  allocation-heavy cases by roughly 40x; those numbers are not comparable.
- **Micro-cases**: each case runs 9 times and the minimum is reported.
- **Startup**: `zig-out/bin/zh --help` is spawned 9 times; the minimum wall
  time is reported (exec + dynamic linking + `--help`).
- **`log.append (with fs)`**: one open/write/close per line, so it measures
  the filesystem path, not just encoding.
- **`log.readMessages (1k msgs)`**: the 1,000-message log is built once
  outside the timed region.

## Snapshot (2026-12-03)

Binary size and startup by install mode (same machine):

| Build | Size | Startup (`zh --help`, best of 9) |
|---|---:|---:|
| Debug | 8,334,288 B (8.3 MB) | 4.59 ms |
| ReleaseFast | 2,868,704 B (2.9 MB) | 2.88 ms |
| ReleaseSmall | 1,305,088 B (1.3 MB) | 3.53 ms |

Hot paths (ReleaseFast harness, median of three runs):

| Case | ns/op | Throughput |
|---|---:|---:|
| `model.escape` (4 KiB JSON string) | ~4,970 | ~825 MB/s |
| `registry.buildToolsJson` (all builtins) | ~1,590 | ~630k/s |
| `log.messageLine` (one event) | ~65 | ~15M/s |
| `log.append` (with fs) | ~47,000 | ~21k/s |
| `log.readMessages` (1k messages) | ~814,000 | ~1.2M msgs/s |

## Caveats

- These are **one machine, one moment**. Laptop frequency scaling, background
  load, and filesystem cache move single-run numbers by up to about 2x; compare
  relative numbers from the same run, not absolutes across machines.
- Startup is dominated by dynamic linking and process setup, not zharness
  logic; it is not a proxy for model latency.
- There is **no competitor comparison** here. To compare, run an equivalent
  workload against the other harness on the same machine and publish the
  command and raw output.
