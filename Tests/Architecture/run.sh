#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ "$#" -gt 1 || ( "$#" == 1 && "$1" != --typecheck ) ]]; then
    printf 'Usage: bash Tests/Architecture/run.sh [--typecheck]\n' >&2
    exit 2
fi
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-architecture.XXXXXXXX")"
bash "${root}/Scripts/check-swift.sh" Architecture "${scratch}" "$@"
if [[ "$#" == 0 ]]; then
    "${scratch}/ArchitectureCheck" "${scratch}"
fi
