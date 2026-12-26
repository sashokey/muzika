#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ -n "${MUZIKA_PERFORMANCE_BUILD_ONLY+set}" || -n "${MUZIKA_PERFORMANCE_ACTIONS+set}" ]]; then
    printf 'Performance selection through environment variables is unsupported.\n' >&2
    exit 2
fi
if [[ "$#" == 1 && "$1" == --build-only ]]; then
    mode=--build-only
elif [[ "$#" -ge 1 && "$#" -le 2 && "$1" == /* && ( "${2-suite}" == suite || "${2-suite}" == home ) ]]; then
    report="$1"
    mode="${2-suite}"
else
    printf 'Usage: bash Tests/Performance/run.sh ABSOLUTE_REPORT.json [suite|home] or --build-only\n' >&2
    exit 2
fi
bash "${root}/Scripts/check-swift.sh" Performance
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-performance.XXXXXXXX")"

files=()
find "${root}/muzika" -type f -name '*.swift' ! -path "${root}/muzika/App/MuzikaApp.swift" -print0 > "${scratch}/inputs"
while IFS= read -r -d "" file; do files+=("${file}"); done < "${scratch}/inputs"
xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -O -parse-as-library -target arm64-apple-macosx27.0 \
    -module-cache-path "${MUZIKA_PERFORMANCE_MODULE_CACHE:-${scratch}/module-cache}" \
    "${root}/Tests/Performance/"*.swift \
    "${files[@]}" -o "${scratch}/MuzikaPerformance"
if [[ "${mode}" == --build-only ]]; then
    printf '%s\n' "${scratch}"
    exit 0
fi
"${scratch}/MuzikaPerformance" "${scratch}" "${report}" "${mode}"
