#!/usr/bin/env bash
set -euo pipefail

REPO_ROOT="$(cd "$(dirname "${BASH_SOURCE[0]}")/.." && pwd)"
ZYPOS="${REPO_ROOT}/zig-out/bin/zypos"

if [[ ! -x "${ZYPOS}" ]]; then
    echo "error: ${ZYPOS} not built; run zig build -Doptimize=ReleaseFast" >&2
    exit 1
fi

compare_stdin() {
    local name="$1"
    local input="$2"
    shift 2
    local extra_args=("$@")

    local typos_out zypos_out typos_rc=0 zypos_rc=0
    typos_out="$(printf '%s' "${input}" | typos --isolated ${extra_args[@]+"${extra_args[@]}"} --format json - 2>/dev/null)" || typos_rc=$?
    zypos_out="$(printf '%s' "${input}" | "${ZYPOS}" --isolated ${extra_args[@]+"${extra_args[@]}"} --format json - 2>/dev/null)" || zypos_rc=$?

    if [[ "${typos_rc}" != "${zypos_rc}" ]]; then
        echo "FAIL [${name}]: exit code mismatch (typos=${typos_rc}, zypos=${zypos_rc})" >&2
        exit 1
    fi

    if [[ "${typos_out}" != "${zypos_out}" ]]; then
        echo "FAIL [${name}]: JSON output mismatch!" >&2
        diff -u <(printf '%s\n' "${typos_out}") <(printf '%s\n' "${zypos_out}") || true
        exit 1
    fi
    echo "PASS [${name}] (rc=${zypos_rc})"
}

# 1. Identifiers, camelCase, acronyms, hex, UUID, escapes, URLs, emails, digits
compare_stdin "heuristics" \
'camelCaseTeh HTTPServerTeh snake_case_teh SCREAMING_TEH 0xdeadbeef 0xbaad 550e8400-e29b-41d4-a716-446655440000 "\nteh" "\x74eh" https://teh.example.com/teh teh@example.com don'\''t v2teh
'

# 2. Multi-line code sample
compare_stdin "multiline_code" \
'fn main() {
    let recieve_buffer = "aaplication";
    // This coment has a seperate mispelling.
    let ok_var = 0xCAFEBABE;
    let url = "https://recieve.example.com/mispelling";
}
'

# 3. Clean code (exit code 0)
compare_stdin "clean_code" \
'const std = @import("std");
pub fn main() void {
    const value: usize = 42;
    _ = value;
}
'

# 4. Locale en-us
compare_stdin "locale_en_us" \
'color colour organize organise analyze analyse center centre
' --locale en-us

# 5. Locale en-gb
compare_stdin "locale_en_gb" \
'color colour organize organise analyze analyse center centre
' --locale en-gb

echo "All differential tests passed with 100% byte-for-byte JSON parity!"
