import Foundation

@MainActor
enum MetadataChecks {
    static func run(_ root: URL) async throws {
        let directory = root.resolvingSymlinksInPath().appending(path: "metadata", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        try await checkRepeatedComments(in: directory)
        try await checkAU(in: directory)
        try checkCodecPolicy()
    }

    private static func checkRepeatedComments(in directory: URL) async throws {
        let file = directory.appending(path: "credits.flac")
        let data = Data(base64Encoded:
            "ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAAmQAAAAAJAAAACQAAAFRJVExFPUE9Qg8AAABU" +
            "SVRMRT1BbHRlcm5hdGULAAAAQVJUSVNUPUphenoNAAAAYXJ0aXN0PSBSb2NrIAkAAABBUlRJU1Q9ICAMAAAAR0VOUkU9RnVz" +
            "aW9uCQAAAEdFTlJFPVBvcA8AAABBTEJVTUFSVElTVD1EdW8QAAAAQUxCVU1BUlRJU1Q9VHJpb//4qRgABwAAAAAAAHZG"
        )!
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
        let invalid = damaged.range(of: Data("Alternate".utf8))!
        damaged[invalid.lowerBound] = 0xff
        let other = directory.appending(path: "invalid-comment.flac")
        try damaged.write(to: other)
        let recovered = try await AudioFileMetadata.read(other, addedAt: .now, isTemporary: false)
        ArchitectureCheck.require(BrowseGroup.artistCredits(recovered) == ["Jazz", "Rock"],
                                  "One invalid UTF-8 comment hid later valid credits")
    }

    private static func checkAU(in directory: URL) async throws {
        for (name, encoding) in [("linear.au", UInt32(3)), ("linear.snd", 3), ("companded.au", 1)] {
            let file = directory.appending(path: name)
            var data = Data()
            for value: UInt32 in [0x2e736e64, 24, 1600, encoding, 8000, 1] {
                withUnsafeBytes(of: value.bigEndian) { data.append(contentsOf: $0) }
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
