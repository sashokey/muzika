#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
mode="${1:---fixtures}"
case "$mode" in
    --fixtures) [[ "$#" -le 1 ]] ;;
    --build-only) [[ "$#" == 1 ]] ;;
    transport) [[ "$#" == 4 && -f "$2" && -f "$3" && -d "$4" ]] ;;
    *)
        printf 'Usage: bash Tests/Playback/run.sh [--fixtures | --build-only | transport FIXTURE_FLAC EXCERPT_FLAC REPORT_DIR]\n' >&2
        exit 2
        ;;
esac

bash "$root/Scripts/check-swift.sh" Playback
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-playback.XXXXXXXX")"
scratch="$(cd "$scratch" && pwd -P)"
if [[ "$mode" == --fixtures ]]; then
    report="$scratch/report"
    formats="$report/media/formats"
    fixtures="$root/Tests/Playback/Fixtures"
    mkdir -p "$formats"
    cp "$fixtures/Full.flac" "$fixtures/Excerpt.flac" "$scratch"
    cp "$fixtures/High-rate.flac" "$formats"
    python3 -Werror - "$formats/Stereo.wav" <<'PY'
import sys
import wave

with wave.open(sys.argv[1], "wb") as file:
    file.setparams((2, 2, 48_000, 0, "NONE", "not compressed"))
    file.writeframes(bytes(48_000 * 2 * 4))
PY
    set -- transport "$scratch/Full.flac" "$scratch/Excerpt.flac" "$report"
fi
app="$scratch/ConfirmedPlaybackCheck.app"
mkdir -p "$app/Contents/MacOS"
cat > "$app/Contents/Info.plist" <<'PLIST'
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
while IFS= read -r -d "" file; do files+=("$file"); done < <(
    find "$root/muzika" -name '*.swift' ! -name MuzikaApp.swift -print0
)
xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -O -whole-module-optimization -parse-as-library -D MUZIKA_PLAYBACK_TESTS \
    -target arm64-apple-macosx27.0 \
    -Xfrontend -disable-sandbox -module-cache-path "${MUZIKA_PLAYBACK_MODULE_CACHE:-$scratch/module-cache}" \
    "$root/Tests/Playback/ConfirmedPlaybackCheck.swift" "${files[@]}" -o "$app/Contents/MacOS/ConfirmedPlaybackCheck"
codesign --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ "$mode" == --build-only ]]; then
    printf '%s\n' "$app"
    exit 0
fi
state="$(mktemp -d "$4/transport.XXXXXXXX")"
"$app/Contents/MacOS/ConfirmedPlaybackCheck" "$2" "$3" "$4" "$state"
