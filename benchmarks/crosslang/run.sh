#!/usr/bin/env bash
set -euo pipefail

SCRIPT_DIR="$(cd -- "$(dirname -- "${BASH_SOURCE[0]}")" && pwd)"
ROOT="$(cd -- "$SCRIPT_DIR/../.." && pwd)"
BUILD="$ROOT/build/crosslang"
JAVA_CLASSES="$BUILD/java-classes"

CC="${CC:-gcc}"
CXX="${CXX:-g++}"
PYTHON="${PYTHON:-python3}"
JAVAC="${JAVAC:-javac}"
JAVA="${JAVA:-java}"

mkdir -p "$BUILD" "$JAVA_CLASSES"

echo "========================================"
echo "       asmgrep Cross-Language Benchmark"
echo "========================================"
echo "Repository: $ROOT"
echo "System:     $(uname -srmo)"
echo "C:          $($CC --version | head -n 1)"
echo "C++:        $($CXX --version | head -n 1)"
echo "Python:     $($PYTHON --version 2>&1)"
echo "Java:       $($JAVA -version 2>&1 | head -n 1)"
echo

echo "========== BUILD =========="

make -C "$ROOT" -j"$(nproc)" all java

echo
echo "Building C benchmark..."
"$CC" -O3 -march=native -std=c11 -Wall -Wextra \
    -I"$ROOT/include" \
    "$SCRIPT_DIR/c/benchmark.c" \
    -L"$ROOT/build" -lasmgrep \
    -Wl,-rpath,"$ROOT/build" \
    -o "$BUILD/c-benchmark"

echo "Building C++ benchmark..."
"$CXX" -O3 -march=native -std=c++17 -Wall -Wextra \
    -I"$ROOT/include" \
    "$SCRIPT_DIR/cpp/benchmark.cpp" \
    -L"$ROOT/build" -lasmgrep \
    -Wl,-rpath,"$ROOT/build" \
    -o "$BUILD/cpp-benchmark"

echo "Building Java benchmark..."
"$JAVAC" --release 11 \
    -cp "$ROOT/build/asmgrep.jar" \
    -d "$JAVA_CLASSES" \
    "$SCRIPT_DIR/java/Benchmark.java"

echo
echo "All benchmark programs built successfully."

echo
echo "========== BENCHMARK CASES =========="

while IFS=$'\t' read -r dataset pattern rounds || [[ -n "${dataset:-}" ]]; do
    [[ -z "${dataset//[[:space:]]/}" ]] && continue
    [[ "$dataset" == \#* ]] && continue

    if [[ -z "${pattern:-}" || -z "${rounds:-}" ]]; then
        echo "Invalid benchmark case: $dataset"
        exit 1
    fi

    FILE="$ROOT/benchmarks/data/$dataset"

    if [[ ! -f "$FILE" ]]; then
        echo "Dataset not found: $FILE"
        exit 1
    fi

    echo
    echo "########################################"
    echo "Dataset: $dataset"
    echo "Pattern: $pattern"
    echo "Rounds:  $rounds"
    echo "########################################"

    echo
    echo "---------- C ----------"
    "$BUILD/c-benchmark" "$FILE" "$pattern" "$rounds"

    echo
    echo "---------- C++ ----------"
    "$BUILD/cpp-benchmark" "$FILE" "$pattern" "$rounds"

    echo
    echo "---------- Python ----------"
    "$PYTHON" "$SCRIPT_DIR/python/benchmark.py" \
        "$FILE" "$pattern" "$rounds"

    echo
    echo "---------- Java ----------"
    "$JAVA" \
        --enable-native-access=ALL-UNNAMED \
        -Djava.library.path="$ROOT/build" \
        -cp "$ROOT/build/asmgrep.jar:$JAVA_CLASSES" \
        Benchmark "$FILE" "$pattern" "$rounds"

done < "$SCRIPT_DIR/cases.txt"

echo
echo "========================================"
echo "       All benchmark cases completed"
echo "========================================"
