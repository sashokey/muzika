#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/.." && pwd -P)"
export LC_ALL=C
build=""
case "${1:-}:$#" in
    :0|--test:1|Architecture:1|Lyrics:1|Performance:1|Playback:1) ;;
    --test:2) [[ -n "${MUZIKA_TEST_RUN:-}" && "$2" == "${MUZIKA_TEST_RUN}" ]] || exit 2 ;;
    Architecture:2|Architecture:3|Lyrics:2|Performance:2|Playback:2)
        [[ -d "$2" && ( "$#" == 2 || "$3" == --typecheck ) ]] || exit 2
        build="$(cd "$2" && pwd -P)" ;;
    *) exit 2 ;;
esac
scratch="$(mktemp -d "${TEMP_DIR:-${TMPDIR:-/tmp}}/muzika-swift.XXXXXXXX")"
trap 'rm -rf "${scratch}"' EXIT
export MUZIKA_WHEELS="${MUZIKA_WHEELS:-${root}/.build/checks}"
export PATH="/opt/homebrew/bin:${PATH}"
if [[ -n "${ADDITIONAL_SWIFT_DRIVER_FLAGS:-}" || "${OTHER_SWIFT_FLAGS:-}" == *@* ]]; then
    printf '%s\n' 'Unexpected Swift driver override or response file.' >&2
    exit 1
fi

log="${scratch}/compiler.log"
compile_swift() {
    xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -parse-as-library "$@" "${sources[@]}" > "${log}" 2>&1 || {
        local status=$?
        if [[ "$1" == -dump-ast ]]; then
            grep -aE ' (error|warning):' "${log}" >&2 || head -c 8192 "${log}" >&2
        else
            cat "${log}" >&2
        fi
        return "${status}"
    }
    if [[ "$1" != -dump-ast ]]; then cat "${log}" >&2; fi
}

check_types() {
    local role=$1 module=Muzika
    if [[ "${role}" == SwiftPolicy ]]; then module=SwiftPolicy; fi
    shift
    compile_swift -dump-ast -j 4 -module-name "${module}" "$@"
    grep -aE '^\(source_file |^ +\((pattern_named|parameter|parameter_list) ' "${log}" > "${scratch}/bindings"
    "${scratch}/SwiftPolicy" --types "${root}" "${sources[@]}" < "${scratch}/bindings"
    local verified
    verified="$(python3.15 -Werror -I "${root}/Scripts/check_membership.py" "${role}" "${log}" "${sources[@]}")"
    if [[ "${verified}" != "${role}" ]]; then
        printf '%s\n' 'Incomplete source membership checks' >&2
        exit 1
    fi
}

swift="$(xcrun --find swift)"
host="$(dirname "${swift}")/../lib/swift/host"
scenarios="${root}/Tests/Performance/PerformanceScenario.swift"
sources=("${root}/Scripts/SwiftPolicy.swift" "${scenarios}")
compile_swift -I "${host}" -L "${host}" -Xlinker -rpath -Xlinker "${host}" -o "${scratch}/SwiftPolicy"
"${scratch}/SwiftPolicy" "${root}"
bash "${root}/Scripts/check-tools.sh" "${scratch}"
if [[ ! -f "${scratch}/report/checked" ]]; then
    printf 'Incomplete tool checks\n' >&2
    exit 1
fi
sources=("${root}"/Scripts/*.swift "${scenarios}")
check_types SwiftPolicy -I "${host}"

main="${root}/App/MuzikaApp.swift"
files=()
find "${root}/App" "${root}/UI" "${root}/Modules" -type f -name '*.swift' -print0 | sort -z > "${scratch}/inputs"
while IFS= read -r -d "" file; do
    if [[ "${file}" != "${main}" ]]; then files+=("${file}"); fi
done < "${scratch}/inputs"
target=(-target arm64-apple-macosx27.0)
check_suite() {
    local suite="$1" cache output
    local options=("${target[@]}")
    local tests=("${root}/Tests/${suite}/"*.swift)
    sources=("${tests[@]}" "${files[@]}")
    case "${suite}" in
        Architecture)
            cache="${MUZIKA_ARCHITECTURE_MODULE_CACHE:-}"
            output=ArchitectureCheck ;;
        Lyrics)
            check_types LyricsWide "${options[@]}"
            local lyrics="${root}/Modules/Lyrics"
            sources=("${tests[@]}"
                "${lyrics}"/{LyricsParser,LyricsTTMLParser,LyricsLoader}.swift
                "${root}"/Modules/Library/{AudioTrack,AudioCodec,AudioFileMetadata,FLACMetadata,LibraryFileAccess,LibraryScanner,TrackIdentity}.swift
                "${lyrics}"/{LyricsDocument,LyricsGeometry,LyricsCountdownLayer,LyricsRendering,TimedLyricsScrollView,LyricsPanel,UntimedLyricsScrollDriver}.swift)
            cache="${MUZIKA_LYRICS_MODULE_CACHE:-}"
            output=InstrumentalTransitionCheck ;;
        Performance)
            cache="${MUZIKA_PERFORMANCE_MODULE_CACHE:-}"
            output=MuzikaPerformance ;;
        Playback)
            options+=(-D MUZIKA_PLAYBACK_TESTS)
            cache="${MUZIKA_PLAYBACK_MODULE_CACHE:-}"
            output=ConfirmedPlaybackCheck.app/Contents/MacOS/ConfirmedPlaybackCheck ;;
        *) exit 2 ;;
    esac
    check_types "${suite}" "${options[@]}"
    if [[ -z "${build}" ]]; then return; fi
    options+=(-module-cache-path "${cache:-${build}/module-cache}")
    if [[ "${2:-}" == --typecheck ]]; then
        compile_swift -typecheck "${options[@]}"
    else
        if [[ "${suite}" == Architecture || "${suite}" == Playback ]]; then
            options+=(-whole-module-optimization)
        fi
        compile_swift -O "${options[@]}" -o "${build}/${output}"
    fi
}

case "${1:-}" in
    ""|--test)
        sources=("${files[@]}" "${main}")
        check_types App "${target[@]}"
        for suite in Architecture Lyrics Performance Playback; do check_suite "${suite}"; done ;;
    *) check_suite "$1" "${3:-}" ;;
esac
if [[ "${1:-}" == --test ]]; then
    python3.15 -Werror -I "${root}/Tests/SwiftPolicy/check.py" "${scratch}/SwiftPolicy"
    if [[ "$#" == 2 ]]; then
        ln "${scratch}/SwiftPolicy" "$2/RunValidator"
    fi
fi
