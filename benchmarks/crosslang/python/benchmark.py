
#!/usr/bin/env python3

import statistics
import sys
import time
from pathlib import Path
from typing import NamedTuple

ROOT = Path(__file__).resolve().parents[3]
sys.path.insert(0, str(ROOT / "bindings" / "python"))

import asmgrep


class NativeMatch(NamedTuple):
    line_number: int
    text: str


def decode_line(line: bytes) -> str:
    return line.decode("utf-8", "surrogateescape")


def native_search(data: bytes, pattern: bytes) -> int:
    matches = 0
    cursor = 0
    length = len(data)

    while cursor < length:
        newline = data.find(b"\n", cursor)
        end = newline if newline != -1 else length

        if data.find(pattern, cursor, end) != -1:
            matches += 1

        if newline == -1:
            break

        cursor = newline + 1

    return matches


def native_materialized(data: bytes, pattern: bytes) -> list:
    results = []
    cursor = 0
    line_number = 1
    length = len(data)

    while cursor < length:
        newline = data.find(b"\n", cursor)
        end = newline if newline != -1 else length

        line = data[cursor:end]

        if line.find(pattern) != -1:
            results.append(NativeMatch(
                line_number,
                decode_line(line)
            ))

        if newline == -1:
            break

        cursor = newline + 1
        line_number += 1

    return results


def native_materialized_search(data: bytes, pattern: bytes) -> int:
    results = native_materialized(data, pattern)

    # Consume the result contents so materialization is observable.
    checksum = len(results)
    for match in results:
        checksum += match.line_number + len(match.text)

    if checksum < 0:
        raise RuntimeError("Invalid result checksum")

    return len(results)


def asmgrep_search(data: bytes, pattern: bytes) -> int:
    return len(asmgrep.search_bytes(pattern, data))


def measure_ms(function):
    start = time.perf_counter_ns()
    result = function()
    end = time.perf_counter_ns()

    if result < 0:
        raise RuntimeError("Invalid match count")

    return (end - start) / 1_000_000


def median(values):
    return statistics.median(values)


def print_result(name, matches, milliseconds, size):
    mib = size / (1024 * 1024)
    throughput = mib / (milliseconds / 1000) if milliseconds else 0

    print(
        f"{name:<29}"
        f"matches={matches} "
        f"median={milliseconds:.3f} ms "
        f"throughput={throughput:.2f} MiB/s"
    )


def main():
    if len(sys.argv) not in (3, 4):
        print(
            f"Usage: {sys.argv[0]} <file> <pattern> [rounds]",
            file=sys.stderr
        )
        return 2

    path = Path(sys.argv[1])
    pattern = sys.argv[2].encode("utf-8", "surrogateescape")
    rounds = int(sys.argv[3]) if len(sys.argv) == 4 else 7

    if not 1 <= rounds <= 1000:
        print("Rounds must be between 1 and 1000", file=sys.stderr)
        return 2

    data = path.read_bytes()

    native_count = native_search(data, pattern)
    native_check = native_materialized(data, pattern)
    asm_check = asmgrep.search_bytes(pattern, data)

    valid = (
        native_count == len(native_check)
        and native_count == len(asm_check)
    )

    if valid:
        for native_match, asm_match in zip(native_check, asm_check):
            if (
                native_match.line_number != asm_match.line_number
                or native_match.text != asm_match.text
            ):
                valid = False
                break

    print(f"File: {path}")
    print(f"Bytes: {len(data)}")
    print(f"Pattern: {sys.argv[2]!r} ({len(pattern)} bytes)")

    if not valid:
        print("Correctness: FAIL")
        print(f"Python native count: {native_count}")
        print(f"Python materialized: {len(native_check)}")
        print(f"asmgrep: {len(asm_check)}")
        return 1

    print(
        f"Correctness: PASS ({native_count} matching lines; "
        "contents and line numbers verified)\n"
    )

    # Warm up all three implementations.
    warmups = 2

    for _ in range(warmups):
        native_search(data, pattern)
        native_materialized_search(data, pattern)
        asmgrep_search(data, pattern)

    count_times = []
    materialized_times = []
    asmgrep_times = []

    # Rotate execution order to reduce systematic ordering bias.
    for i in range(rounds):
        run_count = lambda: measure_ms(
            lambda: native_search(data, pattern)
        )
        run_materialized = lambda: measure_ms(
            lambda: native_materialized_search(data, pattern)
        )
        run_asmgrep = lambda: measure_ms(
            lambda: asmgrep_search(data, pattern)
        )

        if i % 3 == 0:
            count_times.append(run_count())
            materialized_times.append(run_materialized())
            asmgrep_times.append(run_asmgrep())
        elif i % 3 == 1:
            materialized_times.append(run_materialized())
            asmgrep_times.append(run_asmgrep())
            count_times.append(run_count())
        else:
            asmgrep_times.append(run_asmgrep())
            count_times.append(run_count())
            materialized_times.append(run_materialized())

    print_result(
        "Python-native-count",
        native_count,
        median(count_times),
        len(data)
    )

    print_result(
        "Python-native-materialized",
        native_count,
        median(materialized_times),
        len(data)
    )

    print_result(
        "asmgrep-Python-API",
        native_count,
        median(asmgrep_times),
        len(data)
    )

    return 0


if __name__ == "__main__":
    raise SystemExit(main())
