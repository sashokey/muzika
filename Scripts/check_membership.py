from collections import Counter
import os
from pathlib import Path
import re
import shlex
import subprocess
import sys
import unicodedata
import xml.etree.ElementTree as ET


ROOT = Path(__file__).resolve().parents[1]
ROOTS = ("muzika",)
RESOURCES = "muzika/Resources"
MAIN = "muzika/App/MuzikaApp.swift"
LOCALES = "ar de en es fr hi id ja ko pt ru th tr vi zh-Hans zh-Hant".split()
TESTS = {
    "Architecture": ("ArchitectureCheck AudioConcurrencyChecks CatalogChecks HistoryChecks "
                     "LibraryChecks MetadataChecks NativeActionsCheck PlaybackChecks"),
    "Lyrics": "InstrumentalTransitionCheck",
    "Performance": "HomeScrollCheck PerformanceProbe PerformanceScenario",
    "Playback": "ConfirmedPlaybackCheck PlaybackScenario",
}
LYRICS = ("LyricsParser LyricsTTMLParser LyricsLoader AudioTrack AudioCodec AudioFileMetadata "
          "FLACMetadata LibraryFileAccess LibraryScanner TrackIdentity LyricsDocument LyricsGeometry "
          "LyricsCountdownLayer LyricsRendering TimedLyricsScrollView LyricsPanel UntimedLyricsScrollDriver").split()
POLICY = ["Scripts/SwiftPolicy.swift", "Tests/Performance/PerformanceScenario.swift"]
APP = {
    "muzika/App/Window": (
        "MainWindow PlayerWindowChrome WindowTitlebar"
    ),
    "muzika/App": (
        "ApplicationMetadata AppShortcuts AppState ButtonPointer CenteredControlSymbol "
        "HistoryJournal HistoryStore LibraryScanSchedule LibrarySearchField LiquidGlassHover "
        "MuzikaApp SystemPlayback"
    ),
    "muzika/Browse": (
        "ArtworkPlayback ArtworkSpectrumBadge BrowseGroupGrid BrowseHeaderMenus BrowseSearch "
        "BrowseSupport BrowseTrackActions BrowseTrackCollections BrowseTrackTable "
        "FolderBrowserPage GridCardPool GroupGridHover HomeShuffleButton LibraryBrowseSnapshot "
        "LibrarySearchPage LibraryShell ListeningBrowser NativeGroupCard TrackBrowser "
        "TrackTableScrollEdge"
    ),
    "muzika/Library": (
        "AudioCodec AudioFileMetadata AudioTrack FLACMetadata LibraryArtworkCache "
        "LibraryFileAccess LibraryIndexFile LibraryIndexWriter LibraryScanCoordinator "
        "LibraryScanner LibrarySourceWatcher LibraryStore TrackIdentity"
    ),
    "muzika/Lyrics": (
        "LyricsCountdownLayer LyricsDocument LyricsGeometry LyricsLoader LyricsPanel "
        "LyricsParser LyricsRendering LyricsTTMLParser TimedLyricsScrollView "
        "UntimedLyricsScrollDriver"
    ),
    "muzika/NowPlaying": (
        "NowPlayingView PlayerControls PlayingTrackCredits QueuePanel SmoothSeekSlider "
        "TrackInfoView WaveBackground WaveMapTextures WavePalette WaveScene"
    ),
    "muzika/Playback": (
        "AudioInfoSpectrum FrequencySpectrum PCMPlayback PCMStream PlaybackController "
        "PlaybackOccurrence PlaybackQueue PlaybackRouter PlaybackSessionStore PlaybackSettings "
        "PlaybackTimeLabels PlaybackTransport QueuePlayback SpatialPCMOutput"
    ),
    "muzika/Preferences": (
        "Preferences PreferencesView"
    ),
}

DOWNSTREAM = {
    "App": "Library Playback UI",
    "Browse": "Library Playback UI",
    "Library": "",
    "Lyrics": "",
    "NowPlaying": "Library Lyrics Playback UI",
    "Playback": "Library",
    "Preferences": "Library Lyrics Playback UI",
}

CYCLE_LINKS = {
    "AppShortcuts": "BrowseSupport",
    "AppState": "BrowseSupport LibraryShell Preferences",
    "ArtworkPlayback": "WaveBackground WavePalette WaveScene",
    "BrowseSupport": "PlayerControls Preferences",
    "BrowseTrackCollections": "Preferences TrackInfoView",
    "BrowseTrackTable": "Preferences TrackInfoView",
    "FolderBrowserPage": "Preferences WindowTitlebar",
    "LibrarySearchPage": "AppShortcuts LibrarySearchField Preferences TrackInfoView",
    "LibraryShell": "AppState Preferences WindowTitlebar",
    "LibraryStore": "LyricsLoader",
    "ListeningBrowser": "HistoryStore Preferences",
    "LyricsLoader": "AudioFileMetadata AudioTrack LibraryScanner",
    "MainWindow": "BrowseSupport LibraryShell NowPlayingView PlayerControls Preferences PreferencesView",
    "NowPlayingView": "AppState ArtworkSpectrumBadge BrowseSupport PlayerWindowChrome Preferences",
    "PlayerControls": "AppState BrowseSupport",
    "PlayingTrackCredits": "BrowseSupport",
    "Preferences": "BrowseSupport LibraryShell",
    "PreferencesView": "AppShortcuts AppState ApplicationMetadata HistoryStore LibrarySearchField",
    "QueuePanel": "ArtworkSpectrumBadge BrowseSupport",
    "TrackBrowser": "Preferences WindowTitlebar",
    "WindowTitlebar": "BrowseSupport",
}

SOURCES = {stem: f"{folder}/{stem}.swift" for folder, stems in APP.items() for stem in stems.split()}
MODULES = {path: "UI" if stem in {"ButtonPointer", "CenteredControlSymbol", "LiquidGlassHover"}
           else path.split("/")[1] for stem, path in SOURCES.items()}
APP_INPUTS = sorted((p for p in MODULES if p != MAIN), key=os.fsencode)
TEST_INPUTS = {role: [f"Tests/{role}/{stem}.swift" for stem in stems.split()] for role, stems in TESTS.items()}


def same(label: str, actual: list[str], expected: list[str], ordered: bool = True) -> None:
    seen: set[str] = set()
    for path in actual:
        key = unicodedata.normalize("NFC", path.casefold())
        if key in seen:
            raise ValueError(f"{label}: duplicate input {path}")
        seen.add(key)
    extra = Counter(actual) - Counter(expected)
    missing = Counter(expected) - Counter(actual)
    if extra or missing:
        raise ValueError(f"{label}: unexpected {sorted(extra)}, missing {sorted(missing)}")
    if ordered and actual != expected:
        first = next(i for i, p in enumerate(actual) if expected[i] != p)
        raise ValueError(f"{label}: expected {expected[first]} before {actual[first]}")


def inventory() -> None:
    scripts = "SwiftPolicy.swift check-swift.sh check-tools.sh check_membership.py check_types.py checks.lock package.sh pip.lock"
    expected = list(MODULES) + [f"Scripts/{p}" for p in scripts.split()]
    expected.extend(path for group in TEST_INPUTS.values() for path in group)
    expected.extend(f"Tests/{role}/run.sh" for role in TESTS)
    expected.extend(["Tests/run.sh", "Tests/SwiftPolicy/check.py", "Tests/Playback/check-fixtures.sh", "Tests/Playback/stereo.py"])
    expected.extend(f"Tests/Playback/Fixtures/{name}.flac" for name in ("Full", "Excerpt", "High-rate"))
    expected.extend(f"{RESOURCES}/Localizations/{name}.lproj/Localizable.strings" for name in LOCALES)
    expected.extend(f"{RESOURCES}/Branding/{path}" for path in
                    ("OkayegTitle.webp", "AppIcon.icon/icon.json", "AppIcon.icon/Assets/Waveform.png"))
    actual: list[str] = []
    for folder in (*ROOTS, "Tests", "Scripts"):
        path = ROOT / folder
        if not path.is_dir() or path.is_symlink():
            raise ValueError(f"invalid source folder {folder}")
        actual.extend(contents(path, ROOT))
    same("source inventory", actual, expected, ordered=False)


def contents(folder: Path, base: Path) -> list[str]:
    result: list[str] = []
    if folder.is_symlink() or not folder.is_dir():
        raise ValueError(f"invalid folder {folder}")
    for path in folder.rglob("*"):
        if path.is_symlink() or path.name.startswith(".") or not (path.is_dir() or path.is_file()):
            raise ValueError(f"unsupported entry {path}")
        if path.is_dir() and (path.suffix == ".swift" or not any(path.iterdir())):
            raise ValueError(f"unsupported directory {path}")
        if path.is_file():
            result.append(path.relative_to(base).as_posix())
    return result


def inputs(role: str, sources: list[str]) -> None:
    if role == "SwiftPolicy":
        expected = POLICY
    elif role == "App":
        expected = APP_INPUTS + [MAIN]
    elif role == "Lyrics":
        expected = TEST_INPUTS[role] + [SOURCES[name] for name in LYRICS]
    else:
        expected = TEST_INPUTS["Lyrics" if role == "LyricsWide" else role] + APP_INPUTS
    same(role, sources, [str(ROOT / p) for p in expected])


def links(dump: Path) -> None:
    prefix = re.escape(os.fsencode(ROOT) + b"/")
    source = re.compile(rb'^\(source_file "' + prefix + rb'([^"]+)"')
    address = b"@" + os.fsencode(ROOT) + b"/"
    attribute = re.compile(rb'\b(decl|bind)="([^"]+)"')
    location = re.compile(rb'([^":]+\.swift):[1-9]\d*:[1-9]\d*(?: \[|$)')
    identifier = re.compile(rb'\(type_(?:un)?qualified_ident id="[^"]+" (?:bind="[^"]+"|unbound)(?=[ )\n])')
    expression = re.compile(rb'^\s*\((?:[a-z_]+=)?(?:declref_expr|member_ref_expr)\b')
    owners: list[str] = []
    owner = ""
    found: set[tuple[str, str]] = set()
    resolved: set[bytes] = set()
    with dump.open("rb") as stream:
        for line in stream:
            if line.startswith(b"(source_file "):
                match = source.match(line)
                if match is None:
                    raise ValueError("unrecognized AST source")
                owner = os.fsdecode(match[1])
                owners.append(owner)
            if b"qualified_ident " in line:
                count = line.count(b"(type_qualified_ident ") + line.count(b"(type_unqualified_ident ")
                if sum(1 for _ in identifier.finditer(line)) != count:
                    raise ValueError(f"{owner}: missing bind on a typed identifier")
            if b"ref_expr " in line and expression.match(line) and not re.search(rb'\bdecl="[^"]+"', line):
                raise ValueError(f"{owner}: missing decl on a resolved reference")
            if address not in line:
                continue
            for binding in attribute.finditer(line):
                value = binding.group()[:-1]
                if address not in value:
                    continue
                match = location.match(value.rpartition(address)[2])
                if match is None:
                    raise ValueError(f"{owner}: unresolved project reference")
                target = os.fsdecode(match[1])
                if owner != target:
                    found.add((owner, target))
                    resolved.add(binding[1])
    same("typed AST", owners, list(MODULES), ordered=False)
    if resolved != {b"decl", b"bind"}:
        raise ValueError("missing resolved Swift decl or bind references")
    for origin, target in sorted(found):
        start = MODULES[origin]
        end = MODULES[target]
        if start == end or end in DOWNSTREAM.get(start, "").split():
            continue
        if Path(target).stem not in CYCLE_LINKS.get(Path(origin).stem, "").split():
            raise ValueError(f"unexpected dependency {origin} -> {target}")


def file_list(target: Path) -> None:
    generated = target / "DerivedSources/GeneratedAssetSymbols.swift"
    listing = target / "Objects-normal/arm64/MUZIKA?.SwiftFileList"
    if listing.is_symlink() or listing.resolve() != listing or generated.resolve() != generated:
        raise ValueError("invalid Xcode source list or generator")
    ordered: list[str] = []
    for line in listing.read_text().splitlines():
        if line.startswith(('"', "'")) or "\\ " in line:
            fields = shlex.split(line)
            if len(fields) != 1:
                raise ValueError(f"invalid Xcode input {line}")
            line = fields[0]
        ordered.append(line)
    expected = [str(ROOT / p) for p in MODULES] + [str(generated)]
    same("Xcode SwiftFileList", ordered, expected)
    for name in ordered:
        path = Path(name)
        if not path.exists():
            raise ValueError(f"missing Xcode source {path}")
        if path.is_symlink() or not path.is_file() or path.stat().st_size == 0:
            raise ValueError(f"invalid Xcode source {path}")


def strings(file: Path) -> bytes:
    return subprocess.check_output(["/usr/bin/plutil", "-convert", "xml1", "-o", "-", file])


def bundle(folder: Path) -> None:
    locales = [f"{name}.lproj/Localizable.strings" for name in LOCALES]
    expected = locales + ["AppIcon.icns", "Assets.car", "OkayegTitle.webp"]
    same("bundle resources", contents(folder, folder), expected, ordered=False)
    for path in locales:
        if strings(folder / path) != strings(ROOT / RESOURCES / "Localizations" / path):
            raise ValueError(f"changed localization {path}")
    if (folder / "OkayegTitle.webp").read_bytes() != (ROOT / RESOURCES / "Branding/OkayegTitle.webp").read_bytes():
        raise ValueError("changed title artwork")
    icon = folder / "AppIcon.icns"
    data = icon.read_bytes()
    if data[:4] != b"icns" or len(data) < 16 or int.from_bytes(data[4:8]) != len(data):
        raise ValueError("invalid AppIcon.icns")
    catalog = folder / "Assets.car"
    with catalog.open("rb") as stream:
        header = stream.read(32)
    if len(header) != 32 or not header.startswith(b"BOMStore"):
        raise ValueError("invalid Assets.car")
    size = subprocess.check_output(["/usr/bin/sips", "-g", "pixelWidth", "-g", "pixelHeight", icon])
    if not all(re.search(field + rb":\s+[1-9][0-9]*", size) for field in [b"pixelWidth", b"pixelHeight"]):
        raise ValueError("unreadable AppIcon.icns")
    info = subprocess.check_output(["/usr/bin/assetutil", "--info", catalog])
    xml = subprocess.check_output(["/usr/bin/plutil", "-convert", "xml1", "-o", "-", "-"], input=info)
    records: set[tuple[str, str]] = set()
    for entry in ET.fromstring(xml).findall("./array/dict"):
        fields = {k.text: v.text or "" for k, v in zip(entry[::2], entry[1::2], strict=True)}
        records.add((fields.get("AssetType", ""), fields.get("Name", "")))
    if not {("Icon Image", "AppIcon"), ("Image", "AppIcon_Assets/Waveform")} <= records:
        raise ValueError("missing AppIcon assets in Assets.car")


def main(args: list[str]) -> None:
    if len(args) == 3 and args[0] == "--package":
        inventory()
        file_list(Path(args[1]))
        bundle(Path(args[2]))
    elif args == ["--inventory"]:
        inventory()
    elif len(args) > 2:
        role, dump, *sources = args
        inputs(role, sources)
        if role != "SwiftPolicy":
            inventory()
        if role == "App":
            links(Path(dump))
    else:
        raise ValueError("missing membership inputs")


if __name__ == "__main__":
    try:
        main(sys.argv[1:])
        print(sys.argv[1])
    except (ValueError, KeyError, OSError, ET.ParseError, subprocess.SubprocessError) as error:
        sys.exit(f"membership: error: {error}")
