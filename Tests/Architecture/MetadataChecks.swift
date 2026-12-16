import Foundation

@MainActor
enum MetadataChecks {
    static func run(_ root: URL) async throws {
        let directory = root.resolvingSymlinksInPath().appending(path: "metadata", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        ArchitectureCheck.require(AudioTrack.artistNames("A Feat. B x C") == ["A", "B", "C"], "Lost guest artist")
        ArchitectureCheck.require(AudioTrack.artistNames(" A;B FT c with D X É ") == ["A", "B", "c", "D", "É"],
                                  "Changed mixed-case artist separators")
        ArchitectureCheck.require(AudioTrack.artistNames("XTC, Earth & Wind") == ["XTC, Earth & Wind"], "Split a group")
        try await checkRepeatedComments(in: directory)
        try await checkArtistBoundaries(in: directory)
        try await checkAU(in: directory)
        try checkCodecPolicy()
    }

    private static func checkRepeatedComments(in directory: URL) async throws {
        let file = directory.appending(path: "credits.flac")
        let data = try ArchitectureCheck.fixture(
            "ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAAmQAAAAAJAAAACQAAAFRJVExFPUE9Qg8AAABU" +
            "SVRMRT1BbHRlcm5hdGULAAAAQVJUSVNUPUphenoNAAAAYXJ0aXN0PSBSb2NrIAkAAABBUlRJU1Q9ICAMAAAAR0VOUkU9RnVz" +
            "aW9uCQAAAEdFTlJFPVBvcA8AAABBTEJVTUFSVElTVD1EdW8QAAAAQUxCVU1BUlRJU1Q9VHJpb//4qRgABwAAAAAAAHZG"
        )
        try data.write(to: file)
        let track = try await AudioFileMetadata.read(file, addedAt: .distantPast, isTemporary: false)
        ArchitectureCheck.require(BrowseGroup.artistCredits(track) == ["Jazz", "Rock"],
                                  "Repeated, mixed-case ARTIST tags lost a credit or included a blank")
        ArchitectureCheck.require(track.albumArtist == "Duo, Trio" && track.genre == "Fusion, Pop",
                                  "Repeated album artists and genres must survive in file order")
        ArchitectureCheck.require(track.title == "A=B", "A later title displaced the first value or split at a second equals sign")

        let index = directory.appending(path: "index.json")
        let stamp = LibraryFileStamp(try file.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileIdentifierKey]))
        let previous = IndexedAudioFile(track: sample("FLAC", url: file), stamp: stamp, metadataVersion: 2)
        try LibraryIndexFile.write(.init(version: 1, sources: [LibrarySource(url: directory)], files: [previous],
                                         lastCompletedScan: .now, issues: []), to: index)
        let library = LibraryStore(storageURL: index)
        await library.rescan()
        ArchitectureCheck.require(BrowseGroup.artists(library.tracks).map(\.title) == ["Jazz", "Rock"]
                                  && library.matchingTracks("Rock") == [track],
                                  "An unchanged file kept stale credits after updating the metadata reader")

        var damaged = data
        guard let invalid = damaged.range(of: Data("Alternate".utf8)) else { throw CocoaError(.fileReadCorruptFile) }
        damaged[invalid.lowerBound] = 0xff
        let other = directory.appending(path: "invalid-comment.flac")
        try damaged.write(to: other)
        let recovered = try await AudioFileMetadata.read(other, addedAt: .now, isTemporary: false)
        ArchitectureCheck.require(BrowseGroup.artistCredits(recovered) == ["Jazz", "Rock"],
                                  "One invalid UTF-8 comment hid later valid credits")
    }

    private static func checkArtistBoundaries(in directory: URL) async throws {
        let album = directory.appending(path: "artists", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: album, withIntermediateDirectories: false)
        let band = "Earth, Wind & Fire"
        let duo = "Simon & Garfunkel"
        let cases: [(String, [String])] = [
            ("ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAAJQAAAAABAAAAGQAAAEFSVElTVD1FYXJ0aCwgV2luZCAmIEZpcmX/+KkYAAcAAAAAAAB2Rg==", [band]),
            ("ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAAQQAAAAACAAAAGQAAAEFSVElTVD1FYXJ0aCwgV2luZCAmIEZpcmUYAAAAQVJUSVNUPVNpbW9uICYgR2FyZnVua2Vs//ipGAAHAAAAAAAAdkY=", [band, duo]),
            ("ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAATAAAAAACAAAAHgAAAEFMQlVNQVJUSVNUPUVhcnRoLCBXaW5kICYgRmlyZR4AAABBTEJVTSBBUlRJU1Q9U2ltb24gJiBHYXJmdW5rZWz/+KkYAAcAAAAAAAB2Rg==", [band, duo]),
            ("ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAAIgAAAAABAAAAFgAAAEFSVElTVD1BbGljZSBmZWF0LiBCb2L/+KkYAAcAAAAAAAB2Rg==", ["Alice", "Bob"]),
            ("ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAALgAAAAACAAAADAAAAEFSVElTVD1FYXJ0aBIAAABBUlRJU1Q9V2luZCAmIEZpcmX/+KkYAAcAAAAAAAB2Rg==", ["Earth", "Wind & Fire"])
        ]
        let historyFile = directory.appending(path: "credits.json")
        let history = HistoryStore(file: historyFile, defaults: MemoryDefaults())
        var failures: [String] = []
        for (index, item) in cases.enumerated() {
            let file = album.appending(path: "\(index).flac")
            guard let data = Data(base64Encoded: item.0) else { throw CocoaError(.fileReadCorruptFile) }
            try data.write(to: file)
            let track = try await AudioFileMetadata.read(file, addedAt: .now, isTemporary: false)
            history.listened(track, seconds: 1)
            if BrowseGroup.artistCredits(track) != item.1 { failures.append("FLAC \(index) split a name or lost a tag") }
            if index == 0 && history.summarize().artistCount != 1 { failures.append("One band counted as \(history.summarize().artistCount)") }
        }
        history.flush()
        let read = HistoryStore(file: historyFile, defaults: MemoryDefaults())
        if read.summarize().artistCount != 6 { failures.append("History lost credit boundaries after reopening") }
        let index = directory.appending(path: "artists.json")
        let priorURL = album.appending(path: "1.flac")
        let priorStamp = LibraryFileStamp(try priorURL.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileIdentifierKey]))
        let prior = IndexedAudioFile(track: sample("FLAC", url: priorURL), stamp: priorStamp, metadataVersion: 3)
        try LibraryIndexFile.write(.init(version: 1, sources: [LibrarySource(url: album)], files: [prior],
                                         lastCompletedScan: .distantPast, issues: []), to: index)
        let library = LibraryStore(storageURL: index)
        await library.rescan()
        let restored = LibraryStore(storageURL: index)
        let groups = BrowseGroup.artists(restored.tracks)
        let sameLabel = restored.tracks.filter { $0.artist == band }
        let albums = BrowseGroup.albums(sameLabel)
        if sameLabel.count != 2 || Set(albums.map(\.route)).count != 2 {
            failures.append("Identical album labels with different artist tags shared one destination")
        }
        var collaboration = sample("FLAC")
        collaboration.artistTags = ["Alice feat. Bob", duo]
        if BrowseGroup.artistCredits(collaboration) != ["Alice", "Bob", duo] {
            failures.append("Repeated artist tags hid a featured artist")
        }
        if Set(groups.map(\.title)) != [band, duo, "Alice", "Bob", "Earth", "Wind & Fire"] ||
            groups.first(where: { $0.title == band })?.tracks.count != 3 ||
            restored.matchingTracks("Garfunkel").count != 2 {
            failures.append("Index, grouping and search disagree on the artist names")
        }
        let legacy = directory.appending(path: "legacy-artists.json")
        let events = [band, duo, "Alice", "Bob", "Álice, Bob", "ALICE ft. Bob", ""].map {
            ListeningEvent(trackID: $0, timestamp: .now, title: $0, artist: $0, seconds: 1, started: true)
        }
        try JSONEncoder().encode(events).write(to: legacy)
        let old = HistoryStore(file: legacy, defaults: MemoryDefaults())
        if old.summarize().artistCount != 4 { failures.append("Legacy groups, collaborations or empty credits were miscounted") }
        let combined = ListeningEvent(trackID: "duet", timestamp: .now, title: "", artist: "\(band), \(duo)",
                                      seconds: 1, started: true)
        let mixedFile = directory.appending(path: "mixed-list.json")
        try JSONEncoder().encode([combined]).write(to: mixedFile)
        let mixed = HistoryStore(file: mixedFile, defaults: MemoryDefaults())
        guard let pair = restored.tracks.first(where: { $0.url.lastPathComponent == "1.flac" }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        mixed.listened(pair, seconds: 1)
        mixed.flush()
        if HistoryStore(file: mixedFile, defaults: MemoryDefaults()).summarize().artistCount != 2 {
            failures.append("Legacy list split a confirmed band at its internal comma")
        }
        if !failures.isEmpty {
            FileHandle.standardError.write(Data((failures.joined(separator: "\n") + "\n").utf8))
            exit(1)
        }
    }

    private static func checkAU(in directory: URL) async throws {
        for (name, encoding) in [("linear.au", UInt32(3)), ("linear.snd", 3), ("companded.au", 1)] {
            let file = directory.appending(path: name)
            var data = Data()
            for value: UInt32 in [0x2e736e64, 24, 1600, encoding, 8000, 1] {
                for shift in [24, 16, 8, 0] { data.append(UInt8(truncatingIfNeeded: value >> shift)) }
            }
            data.append(Data(count: 1600))
            try data.write(to: file)
            let track = try await AudioFileMetadata.read(file, addedAt: .now, isTemporary: false)
            ArchitectureCheck.require(OfflineTrackFilters.Quality.cd.matches(track) == (encoding == 3)
                                      && OfflineTrackFilters.Quality.lossy.matches(track) == (encoding == 1),
                                      "AU quality must come from the audio stream for \(name)")
        }
    }

    private static func checkCodecPolicy() throws {
        let router = PlaybackRouter(mode: .realtime)
        _ = try router.prepare(for: sample("FLAC"), gapless: true, spatial: true) { _ in }
        let lossless = ["FLAC", "ALAC", "PCM", "WAV", "WAVE", "AIFF", "AIF", "AIFC", "CAF", "AU", "SND"]
        let lossy = ["MP3", "MP2", "AAC", "AC-3", "E-AC-3", "Opus"]
        for name in lossless + lossy + ["Audio", "WMA"] {
            let track = sample(name)
            ArchitectureCheck.require(OfflineTrackFilters.Quality.cd.matches(track) == lossless.contains(name)
                                      && OfflineTrackFilters.Quality.lossy.matches(track) == lossy.contains(name),
                                      "Unexpected quality for \(name)")
            let shared = lossless.contains(name) || ["AAC", "MP3"].contains(name)
            ArchitectureCheck.require(router.accepts(track, gapless: false) == shared,
                                      "Unexpected playback transport for \(name)")
        }
    }

    private static func sample(_ codec: String, url: URL = URL(filePath: "/fixture/audio")) -> AudioTrack {
        AudioTrack(id: url.path, url: url, title: "A=B", artist: "Jazz", album: "", albumArtist: "", genre: "",
                   discNumber: 0, trackNumber: 0, year: nil, duration: 1, codec: codec, bitDepth: 16,
                   sampleRate: 44_100, bitrate: nil, channels: 2, addedAt: .distantPast, isTemporary: false)
    }
}
