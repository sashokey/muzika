#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd)"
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
xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -I "${host}" -L "${host}" -Xlinker -rpath -Xlinker "${host}" \
    "${root}/Scripts/SwiftPolicy.swift" -o "${scratch}/SwiftPolicy"
"${scratch}/SwiftPolicy" "${root}"
bash "${root}/Scripts/check-tools.sh" "${scratch}"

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

check_types SwiftPolicy -I "${host}" "${root}"/Scripts/*.swift
files=()
find "${root}/muzika" -type f -name '*.swift' ! -name MuzikaApp.swift -print0 > "${scratch}/inputs"
while IFS= read -r -d "" file; do files+=("${file}"); done < "${scratch}/inputs"
case "${1:-}" in
    ""|--test) files+=("${root}/muzika/App/MuzikaApp.swift") ;;
    Architecture|Lyrics|Performance|Playback)
        files+=("${root}/Tests/$1/"*.swift)
        if [[ "$1" == Playback ]]; then files+=(-D MUZIKA_PLAYBACK_TESTS); fi ;;
    *) exit 2 ;;
esac
check_types Muzika -parse-as-library -target arm64-apple-macosx27.0 "${files[@]}"
if [[ "${1:-}" == --test ]]; then
    python3.15 -Werror -I "${root}/Tests/SwiftPolicy/check.py" "${scratch}/SwiftPolicy"
fi
