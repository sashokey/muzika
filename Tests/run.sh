#!/bin/bash
set -euo pipefail

if [[ "$#" != 0 ]]; then
    printf 'Usage: bash Tests/run.sh\n' >&2
    exit 2
fi
root="$(cd "$(dirname "$0")/.." && pwd)"
run="$(mktemp -d "${TMPDIR:-/tmp}/muzika-tests.XXXXXXXX")"
trap 'rm -rf "${run}"' EXIT
export MUZIKA_TEST_RUN="${run}" TMPDIR="${run}" TEMP_DIR="${run}"

run_suites() {
    bash "${root}/Tests/Architecture/run.sh"
    bash "${root}/Tests/Lyrics/run.sh"
    bash "${root}/Tests/Playback/run.sh" --fixtures
    bash "${root}/Tests/Performance/run.sh" "${run}/suite.json" suite
    bash "${root}/Tests/Performance/run.sh" "${run}/home.json" home
}

bash "${root}/Scripts/check-swift.sh" --test "${run}" &
policy=$!
run_suites &
suites=$!
status=0
wait "${policy}" || status=1
wait "${suites}" || status=1
if [[ "${status}" != 0 ]]; then exit 1; fi
"${run}/RunValidator" --verify-run "${run}"
printf 'All checks passed\n'
