#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
report="${1:?Usage: bash Tests/Performance/run.sh ABSOLUTE_REPORT.json [suite|home]}"
mode="${2:-suite}"
if [[ "$#" -gt 2 ]]; then
    printf 'Usage: bash Tests/Performance/run.sh ABSOLUTE_REPORT.json [suite|home]\n' >&2
    exit 2
fi
case "${mode}" in
    suite|home) ;;
    *) printf '%s\n' "Unknown test mode: ${mode}" >&2; exit 2 ;;
esac
case "${report}" in /*) ;; *) printf '%s\n' "The report path must be absolute." >&2; exit 2 ;; esac
bash "${root}/Scripts/check-swift.sh" Performance
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-performance.XXXXXXXX")"

files=()
find "${root}/muzika" -type f -name '*.swift' ! -name MuzikaApp.swift -print0 > "${scratch}/inputs"
while IFS= read -r -d "" file; do files+=("${file}"); done < "${scratch}/inputs"
xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -O -parse-as-library -target arm64-apple-macosx27.0 \
    -Xfrontend -disable-sandbox -module-cache-path "${MUZIKA_PERFORMANCE_MODULE_CACHE:-${scratch}/module-cache}" \
    "${root}/Tests/Performance/PerformanceProbe.swift" "${root}/Tests/Performance/HomeScrollCheck.swift" \
    "${files[@]}" -o "${scratch}/MuzikaPerformance"
if [[ "${MUZIKA_PERFORMANCE_BUILD_ONLY:-0}" == 1 ]]; then
    printf '%s\n' "${scratch}"
    exit 0
fi
"${scratch}/MuzikaPerformance" "${scratch}" "${report}" "${mode}"
