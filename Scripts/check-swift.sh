#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
if [[ "$#" -gt 1 && ( "$#" != 2 || "$1" != --test || -z "${MUZIKA_TEST_RUN:-}" || "$2" != "${MUZIKA_TEST_RUN}" ) ]]; then
    exit 2
fi
scratch="$(mktemp -d "${TEMP_DIR:-${TMPDIR:-/tmp}}/muzika-swift.XXXXXXXX")"
trap 'rm -rf "${scratch}"' EXIT
export MUZIKA_WHEELS="${MUZIKA_WHEELS:-${root}/.build/checks}"
export PATH="/opt/homebrew/bin:${PATH}"
if [[ -n "${ADDITIONAL_SWIFT_DRIVER_FLAGS:-}" || "${OTHER_SWIFT_FLAGS:-}" == *@* ]]; then
    printf '%s\n' 'Unexpected Swift driver override or response file.' >&2
    exit 1
fi
swift="$(xcrun --find swift)"
host="$(dirname "${swift}")/../lib/swift/host"
scenarios="${root}/Tests/Performance/PerformanceScenario.swift"
xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -I "${host}" -L "${host}" -Xlinker -rpath -Xlinker "${host}" \
    -parse-as-library "${root}/Scripts/SwiftPolicy.swift" "${scenarios}" -o "${scratch}/SwiftPolicy"
"${scratch}/SwiftPolicy" "${root}"
bash "${root}/Scripts/check-tools.sh" "${scratch}"
if [[ ! -f "${scratch}/report/checked" ]]; then
    printf 'Incomplete tool checks\n' >&2
    exit 1
fi

check_types() {
    local module=$1
    shift
    local sources=()
    local argument
    for argument in "$@"; do
        if [[ "${argument}" == *.swift ]]; then sources+=("${argument}"); fi
    done
    local dump="${scratch}/${module}.ast"
    if ! xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny \
        -dump-ast -j 4 -module-name "${module}" "$@" > "${dump}" 2>&1; then
        LC_ALL=C grep -aE ' (error|warning):' "${dump}" >&2
        return 1
    fi
    LC_ALL=C grep -aE '^\(source_file |^ +\((pattern_named|parameter|parameter_list) ' "${dump}" > "${scratch}/bindings"
    "${scratch}/SwiftPolicy" --types "${sources[@]}" < "${scratch}/bindings"
}

check_types SwiftPolicy -parse-as-library -I "${host}" "${root}"/Scripts/*.swift "${scenarios}"
files=()
find "${root}/muzika" -type f -name '*.swift' ! -path "${root}/muzika/App/MuzikaApp.swift" -print0 > "${scratch}/inputs"
while IFS= read -r -d "" file; do files+=("${file}"); done < "${scratch}/inputs"
check_suite() {
    local suite=$1
    local sources=("${files[@]}" "${root}/Tests/${suite}/"*.swift)
    if [[ "${suite}" == Playback ]]; then sources+=(-D MUZIKA_PLAYBACK_TESTS); fi
    check_types Muzika -parse-as-library -target arm64-apple-macosx27.0 "${sources[@]}"
}

case "${1:-}" in
    ""|--test)
        check_types Muzika -parse-as-library -target arm64-apple-macosx27.0 "${files[@]}" "${root}/muzika/App/MuzikaApp.swift"
        for suite in Architecture Lyrics Performance Playback; do check_suite "${suite}"; done ;;
    Architecture|Lyrics|Performance|Playback) check_suite "$1" ;;
    *) exit 2 ;;
esac
if [[ "${1:-}" == --test ]]; then
    python3.15 -Werror -I "${root}/Tests/SwiftPolicy/check.py" "${scratch}/SwiftPolicy"
    if [[ "$#" == 2 ]]; then
        ln "${scratch}/SwiftPolicy" "$2/RunValidator"
    fi
fi
