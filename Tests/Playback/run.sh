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

scratch="$(mktemp -d /tmp/muzika-playback.XXXXXXXX)"
if [[ "$mode" == --fixtures ]]; then
    report="$scratch/report"
    formats="$report/media/formats"
    fixtures="$root/Tests/Playback/Fixtures"
    mkdir -p "$formats"
    cp "$fixtures/Full.flac" "$fixtures/Excerpt.flac" "$scratch"
    cp "$fixtures/High-rate.flac" "$formats"
    python3 - "$formats/Stereo.wav" <<'PY'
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
python3 - "$root/muzika" "$scratch" <<'PY'
from pathlib import Path
import sys

source, scratch = map(Path, sys.argv[1:])
pcm = (source / "Playback" / "PCMPlayback.swift").read_text()
controller = (source / "Playback" / "PlaybackController.swift").read_text()

def insert_before(text, anchor, addition):
    if text.count(anchor) != 1:
        raise SystemExit(f"Cannot instrument playback fixture at {anchor}")
    return text.replace(anchor, addition + "\n" + anchor)

output_start = "outputStartFrame" if "private var outputStartFrame" in pcm else "0"
pcm = insert_before(
    pcm, "                audioInfoBlocks.append(SpectrumBlock",
    f"""                ConfirmedPlaybackTrace.submit(segment.source.id, start: scheduledFrame,
                                               buffer: chunk.buffer, renderFrame: renderedFrame,
                                               outputStart: {output_start})""")
pcm = insert_before(
    pcm, "            segment.finalFrame = scheduledFrame\n            segment.decoder = nil",
    "            ConfirmedPlaybackTrace.final(segment.source.id, frame: scheduledFrame)")
completion = "        completedFrame = max(completedFrame, frame)"
if completion in pcm:
    pcm = insert_before(pcm, completion, "        ConfirmedPlaybackTrace.completed(frame)")
pcm = insert_before(
    pcm, "        guard started else { return reportedFrame }",
    """        if let following = segments.dropFirst().first, ConfirmedPlaybackTrace.successorClockID == following.source.id {
            return following.startFrame
        }""")
pcm = insert_before(
    pcm, "                    stream = try await Self.openStream",
    """                    await ConfirmedPlaybackTrace.waitIfHeld(segment.source.id)
                    guard !Task.isCancelled else { return }""")
pcm = pcm.replace("            started = true\n", """            started = true
            if let following = segments.dropFirst().first { ConfirmedPlaybackTrace.onSuccessorStart?(following.source.id) }
""", 1)
pcm = pcm + """
extension PCMPlayback {
    func confirmedInterruptOutput() -> (before: Double, after: Double)? {
        guard let engine, engine.isRunning, let before = livePosition else { return nil }
        let through = scheduledFrame
        engine.stop()
        bufferDidPlay(through: through, generation: renderGeneration)
        return (before, livePosition ?? before)
    }
}
"""
controller = controller + """
extension PlaybackController {
    var confirmedUsesPCM: Bool { transport is PCMPlayback }

    func confirmedInterruptOutput() -> (before: Double, after: Double)? {
        (transport as? PCMPlayback)?.confirmedInterruptOutput()
    }
}
"""
(scratch / "PCMPlayback.swift").write_text(pcm)
(scratch / "PlaybackController.swift").write_text(controller)
PY

files=()
while IFS= read -r -d "" file; do files+=("$file"); done < <(
    find "$root/muzika" -name '*.swift' ! -name MuzikaApp.swift \
        ! -name PCMPlayback.swift ! -name PlaybackController.swift -print0
)
xcrun swiftc -O -whole-module-optimization -parse-as-library -swift-version 6 -target arm64-apple-macosx27.0 \
    -Xfrontend -disable-sandbox -module-cache-path "${MUZIKA_PLAYBACK_MODULE_CACHE:-$scratch/module-cache}" \
    "$root/Tests/Playback/ConfirmedPlaybackCheck.swift" "$scratch/PCMPlayback.swift" \
    "$scratch/PlaybackController.swift" "${files[@]}" -o "$app/Contents/MacOS/ConfirmedPlaybackCheck"
codesign --sign - "$app"
codesign --verify --deep --strict "$app"
if [[ "$mode" == --build-only ]]; then
    printf '%s\n' "$app"
    exit 0
fi
state="$(mktemp -d "$4/transport.XXXXXXXX")"
"$app/Contents/MacOS/ConfirmedPlaybackCheck" "$2" "$3" "$4" "$state"
