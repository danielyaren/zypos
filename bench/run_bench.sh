#!/usr/bin/env bash
set -euo pipefail

# Benchmark zypos vs crate-ci/typos using hyperfine.
# Usage:
#   ./bench/run_bench.sh <target-directory>

TARGET_DIR="${1:-.}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZYPOS_BIN="${REPO_ROOT}/zig-out/bin/zypos"

if ! command -v hyperfine >/dev/null 2>&1; then
    echo "error: hyperfine is not installed (e.g. brew install hyperfine)" >&2
    exit 1
fi

if ! command -v typos >/dev/null 2>&1; then
    echo "error: typos is not installed (e.g. brew install typos-cli or cargo install typos-cli)" >&2
    exit 1
fi

if [[ ! -x "${ZYPOS_BIN}" ]]; then
    echo "Building zypos (ReleaseFast)..."
    (cd "${REPO_ROOT}" && zig build -Doptimize=ReleaseFast)
fi

echo "Benchmarking on: ${TARGET_DIR}"
hyperfine \
    --warmup 3 \
    --ignore-failure \
    --export-markdown "${REPO_ROOT}/bench/latest.md" \
    "typos --isolated '${TARGET_DIR}'" \
    "'${ZYPOS_BIN}' --isolated '${TARGET_DIR}'"
