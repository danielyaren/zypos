#!/usr/bin/env bash
set -euo pipefail

# Sync upstream spelling assets from crate-ci/typos into assets/upstream/.
# Usage:
#   ./tools/sync_upstream.sh [git-ref]
# Example:
#   ./tools/sync_upstream.sh master
#   ./tools/sync_upstream.sh <commit-sha>

REF="${1:-master}"
REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
OUT_DIR="${REPO_ROOT}/assets/upstream"
BASE_URL="https://raw.githubusercontent.com/crate-ci/typos/${REF}"

mkdir -p "${OUT_DIR}"

echo "Syncing upstream crate-ci/typos assets (ref: ${REF})..."

fetch_asset() {
    local remote_path="$1"
    local local_name="$2"
    local tmp_path="${OUT_DIR}/${local_name}.tmp"
    curl -fsSL "${BASE_URL}/${remote_path}" -o "${tmp_path}"
    if [[ ! -s "${tmp_path}" ]]; then
        echo "error: downloaded ${local_name} is empty" >&2
        rm -f "${tmp_path}"
        exit 1
    fi
    mv "${tmp_path}" "${OUT_DIR}/${local_name}"
}

fetch_asset "crates/typos-dict/assets/words.csv" "words.csv"
fetch_asset "crates/typos-dict/assets/allowed.csv" "allowed.csv"
fetch_asset "crates/typos-dict/assets/english.csv" "english.csv"
fetch_asset "crates/varcon/assets/varcon.txt" "varcon.txt"

# Record resolved commit SHA if ref is a branch/tag (best-effort via GitHub API)
RESOLVED_SHA="$(curl -fsSL "https://api.github.com/repos/crate-ci/typos/commits/${REF}" 2>/dev/null | sed -n 's/^[[:space:]]*"sha":[[:space:]]*"\([0-9a-f]\{40\}\)".*/\1/p' | head -n 1 || true)"
{
    echo "repo=crate-ci/typos"
    echo "ref=${REF}"
    echo "sha=${RESOLVED_SHA:-unknown}"
    echo "synced_at=$(date -u +%Y-%m-%dT%H:%M:%SZ)"
} > "${OUT_DIR}/UPSTREAM_REV"

echo "Synced successfully (revision: ${RESOLVED_SHA:-${REF}}):"
for f in words.csv allowed.csv english.csv varcon.txt; do
    printf "  %-12s %s lines\n" "${f}" "$(wc -l < "${OUT_DIR}/${f}" | tr -d ' ')"
done
