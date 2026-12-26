#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ "$#" -gt 1 || ( "$#" == 1 && "$1" != --build-only ) ]]; then
    printf 'Usage: bash Tests/Lyrics/run.sh [--build-only]\n' >&2
    exit 2
fi
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-lyrics.XXXXXXXX")"
bash "${root}/Scripts/check-swift.sh" Lyrics "${scratch}"
if [[ "${1:-}" == --build-only ]]; then
    printf '%s\n' "${scratch}/InstrumentalTransitionCheck"
else
    "${scratch}/InstrumentalTransitionCheck"
fi
