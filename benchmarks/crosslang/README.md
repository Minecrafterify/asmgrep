# asmgrep Cross-Language Benchmarks

Compares asmgrep's public language interfaces against native fixed-string search implementations in C, C++, Python, and Java.

## Languages

| Language | Native baseline | asmgrep interface |
|---|---|---|
| C | `memchr()` + `memmem()` | C API |
| C++ | `std::string_view::find()` | C++ API |
| Python | `bytes.find()` | Python ctypes API |
| Java | Native byte-array matcher | Java JNI API |

All asmgrep interfaces ultimately call the same NASM search engine. These comparisons measure native baseline performance and the overhead of using each public asmgrep interface.

## Running

From the repository root:

```bash
./benchmarks/crosslang/run.sh
```

## Benchmark cases

`cases.txt` uses tab-separated fields:

```text
dataset<TAB>pattern<TAB>rounds
```

Datasets are loaded from `benchmarks/data/`.

## Measurement methodology

- Dataset loading occurs outside timed search operations.
- Correctness checks run before timing.
- C, C++, and Python use two warmup runs.
- Java uses five warmup runs to reduce JVM warmup effects.
- Execution order alternates between implementations.
- The median of repeated measurements is reported.
- Throughput is calculated in MiB/s.
- Results are consumed to prevent dead-code elimination.

## Matching semantics

- Exact, case-sensitive byte matching.
- Lines separated by LF (`\n`).
- LF excluded from matching line contents.
- CR bytes preserved.
- Each matching line counted once.
- Final unterminated line supported.
- Empty pattern matches every existing line.
- Empty input contains zero lines.

## Latest benchmark results

**Overall: 42 wins out of 52 comparisons (80.8%).**

A win means the asmgrep public API had a lower median runtime than that language's native materialized implementation. Count-only baselines are not included in this win percentage.

| Language | Wins | Comparisons | Win rate |
|---|---:|---:|---:|
| C | 13 | 13 | 100% |
| C++ | 5 | 13 | 38.5% |
| Python | 12 | 13 | 92.3% |
| Java | 12 | 13 | 92.3% |
| **Overall** | **42** | **52** | **80.8%** |

### Observations

- **C:** asmgrep won all 13 comparisons against the native materialized implementation.
- **C++:** asmgrep won 5 comparisons, including the sparse, dense, no-match, and long-match datasets.
- **Python:** asmgrep won 12 comparisons. The dense dataset was the only loss.
- **Java:** asmgrep won 12 comparisons. The dense dataset was the only loss.

The dense dataset contains 954,466 matching lines. Constructing and returning that many Python or Java match objects creates substantial API overhead. This is a result-materialization bottleneck, not an isolated measurement of the NASM search loop.

## Important interpretation notes

Native implementations use different algorithms and library primitives.

The Java baseline is a straightforward byte-array matcher. Python performs line traversal in Python and uses `bytes.find()` within lines.

asmgrep API timings include result construction and cleanup:

- C: result allocation and release.
- C++: result-set creation and RAII cleanup.
- Python: ctypes marshaling, Match creation, decoding, and cleanup.
- Java: JNI calls, Match/list creation, byte copying, and cleanup.

C validates matching counts. C++, Python, and Java additionally verify exact matching line numbers and contents.

These measurements compare complete public API usage against native language implementations. They do not isolate NASM instruction-level search time, and the results should not be interpreted as a universal ranking of the four languages.

## Benchmark environment

Results recorded from:

- OS: Linux 7.3.6-arch1-1 x86_64
- GCC/G++: 16.2.1
- Python: 3.14.10
- OpenJDK: 27.0.1.1
- Benchmark cases: 13

Performance results are machine- and runtime-dependent. Re-run the benchmarks on the target system before drawing conclusions about another environment.

## Reproducibility

Record CPU model, operating system, compiler versions, runtime versions, dataset sizes, patterns, and timed rounds when publishing new results.
# asmgrep Cross-Language Benchmarks

Compares asmgrep's public language interfaces against native fixed-string search implementations in C, C++, Python, and Java.

## Languages

| Language | Native baseline | asmgrep interface |
|---|---|---|
| C | `memchr()` + `memmem()` | C API |
| C++ | `std::string_view::find()` | C++ API |
| Python | `bytes.find()` | Python ctypes API |
| Java | Native byte-array matcher | Java JNI API |

All asmgrep interfaces ultimately call the same NASM search engine. These comparisons measure native baseline performance and the overhead of using each public asmgrep interface.

## Running

From the repository root:

```bash
./benchmarks/crosslang/run.sh
```

## Benchmark cases

`cases.txt` uses tab-separated fields:

```text
dataset<TAB>pattern<TAB>rounds
```

Datasets are loaded from `benchmarks/data/`.

## Measurement methodology

- Dataset loading occurs outside timed search operations.
- Correctness checks run before timing.
- C, C++, and Python use two warmup runs.
- Java uses five warmup runs to reduce JVM warmup effects.
- Execution order alternates between implementations.
- The median of repeated measurements is reported.
- Throughput is calculated in MiB/s.
- Results are consumed to prevent dead-code elimination.

## Matching semantics

- Exact, case-sensitive byte matching.
- Lines separated by LF (`\n`).
- LF excluded from matching line contents.
- CR bytes preserved.
- Each matching line counted once.
- Final unterminated line supported.
- Empty pattern matches every existing line.
- Empty input contains zero lines.

## Latest benchmark results

**Overall: 42 wins out of 52 comparisons (80.8%).**

A win means the asmgrep public API had a lower median runtime than that language's native materialized implementation. Count-only baselines are not included in this win percentage.

| Language | Wins | Comparisons | Win rate |
|---|---:|---:|---:|
| C | 13 | 13 | 100% |
| C++ | 5 | 13 | 38.5% |
| Python | 12 | 13 | 92.3% |
| Java | 12 | 13 | 92.3% |
| **Overall** | **42** | **52** | **80.8%** |

### Observations

- **C:** asmgrep won all 13 comparisons against the native materialized implementation.
- **C++:** asmgrep won 5 comparisons, including the sparse, dense, no-match, and long-match datasets.
- **Python:** asmgrep won 12 comparisons. The dense dataset was the only loss.
- **Java:** asmgrep won 12 comparisons. The dense dataset was the only loss.

The dense dataset contains 954,466 matching lines. Constructing and returning that many Python or Java match objects creates substantial API overhead. This is a result-materialization bottleneck, not an isolated measurement of the NASM search loop.

## Important interpretation notes

Native implementations use different algorithms and library primitives.

The Java baseline is a straightforward byte-array matcher. Python performs line traversal in Python and uses `bytes.find()` within lines.

asmgrep API timings include result construction and cleanup:

- C: result allocation and release.
- C++: result-set creation and RAII cleanup.
- Python: ctypes marshaling, Match creation, decoding, and cleanup.
- Java: JNI calls, Match/list creation, byte copying, and cleanup.

C validates matching counts. C++, Python, and Java additionally verify exact matching line numbers and contents.

These measurements compare complete public API usage against native language implementations. They do not isolate NASM instruction-level search time, and the results should not be interpreted as a universal ranking of the four languages.

## Benchmark environment

Results recorded from:

- OS: Linux 7.3.6-arch1-1 x86_64
- GCC/G++: 16.2.1
- Python: 3.14.10
- OpenJDK: 27.0.1.1
- Benchmark cases: 13

Performance results are machine- and runtime-dependent. Re-run the benchmarks on the target system before drawing conclusions about another environment.

## Reproducibility

Record CPU model, operating system, compiler versions, runtime versions, dataset sizes, patterns, and timed rounds when publishing new results.
