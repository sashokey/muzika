#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ "$#" -gt 1 || ( "$#" == 1 && "$1" != --typecheck ) ]]; then
    printf 'Usage: bash Tests/Architecture/run.sh [--typecheck]\n' >&2
    exit 2
fi
bash "${root}/Scripts/check-swift.sh" Architecture
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-architecture.XXXXXXXX")"
files=()
find "${root}/muzika" -name '*.swift' ! -path "${root}/muzika/App/MuzikaApp.swift" -print0 > "${scratch}/inputs"
while IFS= read -r -d "" file; do files+=("${file}"); done < "${scratch}/inputs"
options=(-parse-as-library -target arm64-apple-macosx27.0
    -module-cache-path "${MUZIKA_ARCHITECTURE_MODULE_CACHE:-${scratch}/module-cache}")
if [[ "${1:-}" == --typecheck ]]; then
    xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -typecheck "${options[@]}" "${root}/Tests/Architecture/"*.swift "${files[@]}"
else
    xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -O -whole-module-optimization "${options[@]}" "${root}/Tests/Architecture/"*.swift \
        "${files[@]}" -o "${scratch}/ArchitectureCheck"
    "${scratch}/ArchitectureCheck" "${scratch}"
fi
