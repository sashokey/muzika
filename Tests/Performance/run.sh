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
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-performance.XXXXXXXX")"
bash "${root}/Scripts/check-swift.sh" Performance "${scratch}"
if [[ "${mode}" == --build-only ]]; then
    printf '%s\n' "${scratch}"
    exit 0
fi
"${scratch}/MuzikaPerformance" "${scratch}" "${report}" "${mode}"
