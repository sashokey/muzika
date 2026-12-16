#!/bin/bash
set -euo pipefail

root="$(cd "$(dirname "$0")/../.." && pwd)"
if [[ "$#" -gt 1 || ( "$#" == 1 && "$1" != --build-only ) ]]; then
    printf 'Usage: bash Tests/Lyrics/run.sh [--build-only]\n' >&2
    exit 2
fi
bash "${root}/Scripts/check-swift.sh" Lyrics
scratch="$(mktemp -d "${TMPDIR:-/tmp}/muzika-lyrics.XXXXXXXX")"
app="${root}/muzika/Lyrics"
xcrun swiftc -swift-version 6 -warnings-as-errors -strict-concurrency=complete -strict-memory-safety -require-explicit-sendable -warn-implicit-overrides -enforce-exclusivity=checked -enable-upcoming-feature ExistentialAny -O -parse-as-library -target arm64-apple-macosx27.0 \
    -Xfrontend -disable-sandbox -module-cache-path "${MUZIKA_LYRICS_MODULE_CACHE:-${scratch}/module-cache}" \
    "${root}/Tests/Lyrics/InstrumentalTransitionCheck.swift" \
    "${app}"/{LyricsParser,LyricsTTMLParser,LyricsLoader}.swift \
    "${root}"/muzika/Library/{AudioTrack,AudioCodec,AudioFileMetadata,FLACMetadata,LibraryFileAccess,LibraryScanner,TrackIdentity}.swift \
    "${app}"/{LyricsDocument,LyricsGeometry,LyricsCountdownLayer,LyricsRendering,TimedLyricsScrollView,LyricsPanel,UntimedLyricsScrollDriver}.swift \
    -o "${scratch}/InstrumentalTransitionCheck"
if [[ "${1:-}" == --build-only ]]; then
    printf '%s\n' "${scratch}/InstrumentalTransitionCheck"
else
    "${scratch}/InstrumentalTransitionCheck"
fi
