#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ -n "${MUZIKA_PLAYBACK_REVIEW_ONLY+set}" || -n "${MUZIKA_PLAYBACK_CHARACTERIZE_BASELINE+set}" ]]; then
    printf 'Playback selection through environment variables is unsupported.\n' >&2
    exit 2
fi
if [[ "$#" == 0 ]]; then set -- --fixtures; fi
mode="$1"
case "${mode}:$#" in
    --fixtures:1|--build-only:1) ;;
    transport:4)
        if [[ ! -f "$2" || ! -f "$3" || ! -d "$4" ]]; then
            printf 'Expected two fixture files and a report directory.\n' >&2
            exit 2
        fi
        ;;
    *)
        printf 'Usage: bash Tests/Playback/run.sh [--fixtures | --build-only | transport FIXTURE_FLAC EXCERPT_FLAC REPORT_DIR]\n' >&2
        exit 2
        ;;
esac

bash "${root}/Scripts/check-swift.sh" Playback
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-playback.XXXXXXXX")"
scratch="$(cd "${scratch}" && pwd -P)"
if [[ "${mode}" == --fixtures ]]; then
    report="${scratch}/report"
    formats="${report}/media/formats"
    fixtures="${root}/Tests/Playback/Fixtures"
    mkdir -p "${formats}"
    cp "${fixtures}/Full.flac" "${fixtures}/Excerpt.flac" "${scratch}"
    cp "${fixtures}/High-rate.flac" "${formats}"
    export PATH="/opt/homebrew/bin:${PATH}"
    python3.15 -Werror -I "${root}/Tests/Playback/stereo.py" "${formats}/Stereo.wav"
    set -- transport "${scratch}/Full.flac" "${scratch}/Excerpt.flac" "${report}"
fi
app="${scratch}/ConfirmedPlaybackCheck.app"
mkdir -p "${app}/Contents/MacOS"
cat > "${app}/Contents/Info.plist" <<'PLIST'
<?xml version="1.0" encoding="UTF-8"?>
<!DOCTYPE plist PUBLIC "-//Apple//DTD PLIST 1.0//EN" "http://www.apple.com/DTDs/PropertyList-1.0.dtd">
<plist version="1.0">
<dict>
    <key>CFBundleExecutable</key><string>ConfirmedPlaybackCheck</string>
    <key>CFBundleIdentifier</key><string>local.muzika.ConfirmedPlaybackCheck</string>
    <key>CFBundleName</key><string>ConfirmedPlaybackCheck</string>
    <key>CFBundlePackageType</key><string>APPL</string>
    <key>LSBackgroundOnly</key><true/>
</dict>
</plist>
PLIST

files=()
find "${root}/muzika" -name '*.swift' ! -path "${root}/muzika/App/MuzikaApp.swift" -print0 > "${scratch}/inputs"
while IFS= read -r -d "" file; do files+=("${file}"); done < "${scratch}/inputs"
xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -O -whole-module-optimization -parse-as-library -D MUZIKA_PLAYBACK_TESTS \
    -target arm64-apple-macosx27.0 \
    -module-cache-path "${MUZIKA_PLAYBACK_MODULE_CACHE:-${scratch}/module-cache}" \
    "${root}/Tests/Playback/"*.swift "${files[@]}" -o "${app}/Contents/MacOS/ConfirmedPlaybackCheck"
codesign --sign - "${app}"
codesign --verify --deep --strict "${app}"
if [[ "${mode}" == --build-only ]]; then
    printf '%s\n' "${app}"
    exit 0
fi
player="${app}/Contents/MacOS/ConfirmedPlaybackCheck"
if [[ "${mode}" == --fixtures ]]; then
    bash "${root}/Tests/Playback/check-fixtures.sh" "${player}" "$2" "$3" "${formats}" "${scratch}/negative"
fi
state="$(mktemp -d "$4/transport.XXXXXXXX")"
"${player}" "$2" "$3" "$4" "${state}"
