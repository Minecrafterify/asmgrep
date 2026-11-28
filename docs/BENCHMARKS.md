# Benchmarks

`benchmarks/benchmark.sh` compares `asmgrep` with GNU grep (`grep -F` and
`grep`) using hyperfine. `make benchmark` runs it with defaults;
`benchmarks/benchmark.sh SIZE_MB RUNS` changes the large-file size and run
count. `benchmarks/generate_data.sh` creates the inputs deterministically
(fixed awk seed).

## Test machine

| | |
|---|---|
| CPU | Intel Core i3-1115G4 @ 3.00 GHz |
| Architecture | x86-64 |
| SIMD | SSE2 |
| OS | Arch Linux |
| Build | `make` (no extra flags) |
| Memory | 8 GB RAM |
| ripgrep | 15.2.0 |
| Benchmark tool | hyperfine 2.0.0 |

## asmgrep vs ripgrep vs GNU grep

### Method

- Inputs: synthetic request-log lines (about 60 bytes each).
  `small` = 1 MB, `medium` = 32 MB, and `large_*` = 256 MB.
- `sparse` has `ERROR` on one line in 1000, `dense` has matches on every
  second line, and `nomatch` contains no `ERROR` matches.
- The long-pattern no-match workload searches for
  `request handled in 1000 ms and then some`.
- All comparisons use fixed-string matching:
  - asmgrep: default search mode.
  - ripgrep: `rg -F --color never`.
  - GNU grep: `grep -F`.
- hyperfine options: `-N` (no shell), `--warmup 5`, `--runs 100`,
  `--output=pipe`.
- Output goes to a pipe, not `/dev/null`: GNU grep can stop after the
  first match when stdout is `/dev/null`, making match-heavy timings
  meaningless.
- The machine was restarted before this benchmark. Warmup runs were
  performed before measurement. These are warm-cache measurements;
  cold-cache behavior was not tested.
- Each of the 8 workloads was tested with all 3 programs, with 100
  measured runs per program.
- Total: **2,400 measured executions**, plus 120 warmup executions
  (5 warmups × 3 programs × 8 workloads), for **2,520 executions**.
- Statistics below are arithmetic mean ± standard deviation (σ).
  The raw hyperfine JSON results are retained separately.

### Results (mean ± σ, 100 runs)

| Workload | asmgrep | ripgrep | grep -F |
|---|---:|---:|---:|
| small (1 MB), sparse | 0.339 ms ± 0.177 | 1.218 ms ± 0.059 | 0.452 ms ± 0.042 |
| medium (32 MB), sparse | 3.419 ms ± 0.081 | 4.747 ms ± 0.149 | 4.327 ms ± 0.029 |
| large (256 MB), sparse | 29.353 ms ± 0.249 | 31.298 ms ± 0.303 | 31.536 ms ± 0.170 |
| large (256 MB), dense | 78.355 ms ± 3.821 | 194.871 ms ± 13.059 | 260.751 ms ± 12.918 |
| large (256 MB), no match | 27.055 ms ± 0.387 | 27.800 ms ± 0.273 | 28.419 ms ± 0.113 |
| large, long-pattern no match | 37.003 ms ± 0.864 | 35.452 ms ± 0.416 | 73.180 ms ± 0.714 |
| large (256 MB), sparse, `-c` | 31.789 ms ± 0.552 | 33.659 ms ± 0.274 | 32.270 ms ± 0.195 |
| large (256 MB), sparse, `-n` | 40.897 ms ± 0.232 | 42.961 ms ± 0.296 | 59.437 ms ± 0.307 |

### Speed comparison against ripgrep

| Workload | asmgrep speed relative to ripgrep |
|---|---:|
| 1 MB sparse | 3.59x faster |
| 32 MB sparse | 1.39x faster |
| 256 MB sparse | 1.07x faster |
| 256 MB dense | 2.49x faster |
| 256 MB no match | 1.03x faster |
| 256 MB long-pattern no match | 0.96x (ripgrep is about 1.04x faster) |
| 256 MB sparse, `-c` | 1.06x faster |
| 256 MB sparse, `-n` | 1.05x faster |

asmgrep was faster in **7 of the 8 workloads**. ripgrep was slightly
faster on the long-pattern no-match workload.

### Memory usage

Peak resident memory reported by hyperfine:

| Workload | asmgrep | ripgrep | GNU grep |
|---|---:|---:|---:|
| 1 MB sparse | 3.4 MiB | 6.8 MiB | 3.7 MiB |
| 32 MB sparse | 32.0 MiB | 37.8 MiB | 3.8 MiB |
| 256 MB sparse | 256.0 MiB | 261.8 MiB | 3.7 MiB |
| 256 MB dense | 256.0 MiB | 261.8 MiB | 3.7 MiB |
| 256 MB no match | 256.0 MiB | 261.8 MiB | 3.6 MiB |

asmgrep and ripgrep use memory proportional to the mapped/read file size
in these tests. GNU grep uses substantially less resident memory because
it streams the input instead of mapping the entire file.

### Reading the numbers

- asmgrep is substantially faster on the dense 256 MB workload, averaging
  78.355 ms against ripgrep's 194.871 ms.
- On large sparse inputs, asmgrep is approximately 6% faster than ripgrep.
- On no-match inputs, the difference is small.
- The long-pattern no-match workload remains a weakness: ripgrep is
  slightly faster.
- Count and line-number output are both faster in asmgrep in this test.
- The small-file result has higher asmgrep timing variance than the
  larger-file results, so its 3.59x speed advantage should be interpreted
  with that variability in mind.
- GNU grep has a significant memory-usage advantage on large files.
- These results describe fixed-string, single-file workloads on one
  machine. They do not establish an overall performance advantage in
  recursive directory traversal, parallel multi-file searching, regex
  searching, cold-cache workloads, or other machines.

### Raw results

The 100-run hyperfine JSON files from this run were saved at:

`/tmp/asmgrep-ripgrep-100x-20261129-eoNgCi`

This directory contains the individual measurements for all 8 workloads
and all 3 programs.

## Adaptive anchor optimization

`benchmarks/experiments/bench_search_optimization.py` compares three implementations:

- **Original:** the implementation before adaptive anchor selection.
- **Adaptive:** adaptive anchor selection performed for each search.
- **Cached:** adaptive anchor selection with the selected anchor reused
  across line searches within a scan.

The benchmark checks that all three implementations produce identical
results before reporting timings. It uses 50 paired benchmark rounds and
reports median timings and 95% bootstrap confidence intervals.

### Results

Results from a separate benchmark run on the Intel Core i3-1115G4:

| Workload | Original median | Adaptive median | Cached median |
|---|---:|---:|---:|
| Sparse long match | 102.163 ms | 98.968 ms | 100.001 ms |
| Dense long match | 58.133 ms | 828.321 ms | 48.973 ms |
| Long no match | 33.194 ms | 32.999 ms | 33.017 ms |

### Cached speedup over original

| Workload | Speedup | 95% bootstrap CI |
|---|---:|---:|
| Sparse long match | 1.026x | [1.016x, 1.034x] |
| Dense long match | 1.190x | [1.186x, 1.201x] |
| Long no match | 1.001x | [0.999x, 1.004x] |

### Interpretation

Caching is especially useful for dense matching workloads. In this test,
the cached implementation was approximately 19% faster than the original
implementation.

The uncached adaptive implementation was substantially slower on dense
matches because it repeatedly paid the sampling cost. Caching removes
that repeated overhead.

The sparse workload showed a smaller improvement. The no-match workload
was effectively unchanged within the measured confidence interval.

These results describe specific workloads on one machine. They do not
establish a universal speed advantage over GNU grep or other search
implementations.