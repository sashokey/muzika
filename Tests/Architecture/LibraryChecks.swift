import Foundation

@MainActor
enum LibraryChecks {
    private static let shortWave = Data(base64Encoded:
        "UklGRkQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YSAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA==")!
    private static let longWave = Data(base64Encoded:
        "UklGRmQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA")!

    static func run(_ root: URL) async throws {
        let directory = root.appending(path: "library-checks", directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await checkIndexProtection(in: directory)
        try await checkFolderSelection(in: directory)
        try await checkUnavailableRemoval(in: directory)
        try await checkRescan(in: directory)
        try await checkLyricsSearch(in: directory)
    }

    private static func checkUnavailableRemoval(in directory: URL) async throws {
        let absent = directory.appending(path: "offline", directoryHint: .isDirectory)
        let song = ArchitectureCheck.track("offline", in: absent)
        let source = LibrarySource(url: absent)
        let index = directory.appending(path: "offline.json")
        try LibraryIndexFile.write(.init(
            version: 1, sources: [source], files: [IndexedAudioFile(track: song, stamp: nil)],
            lastCompletedScan: .distantPast, issues: []
        ), to: index)
        let store = LibraryStore(storageURL: index)
        let restricted = ArchitectureCheck.track("private", in: directory.appending(path: "blocked.musiclibrary"))
        do {
            _ = try await store.lyrics(for: restricted)
            ArchitectureCheck.require(false, "An inaccessible track reports a lyric read error")
        } catch is CocoaError {}
        let cancelled = Task { @MainActor in try await store.lyrics(for: restricted) }
        cancelled.cancel()
        do {
            _ = try await cancelled.value
            ArchitectureCheck.require(false, "A cancelled lookup stops before reading an unavailable track")
        } catch is CancellationError {}
        var notified = false
        store.onCatalogChange = { notified = true }
        store.removeSource(source)
        ArchitectureCheck.require(store.track(id: song.id) == nil && notified,
                                  "Removing an offline source still notifies queue reconciliation")
    }

    private static func checkLyricsSearch(in directory: URL) async throws {
        let folder = try makeFolder("lyrics", in: directory)
        let sidecar = folder.appending(path: "song.lrc")
        try Data("[00:00.00]First".utf8).write(to: sidecar)
        let store = LibraryStore(storageURL: directory.appending(path: "lyrics.json"))
        await store.addSource(folder)
        guard let song = store.tracks.first else { fatalError("Missing song with lyrics") }
        let groups = LibraryGroupIndex()
        await groups.prepare(store, revision: .init(of: store))
        let key = BrowseArtwork.thumbnailKey(for: song, in: store, pixelSize: 88)
        var index = BrowseLyricsIndex(revision: store.lyricsRevision)
        _ = index.add(await store.rawLyrics(for: song), for: song.id)
        await store.rescan()
        index.useRevision(store.lyricsRevision)
        ArchitectureCheck.require(index[song.id] == "first", "Unchanged scans retain the lyrics index")
        try Data("[00:00.00]Replacement".utf8).write(to: sidecar, options: .atomic)
        await store.rescan()
        index.useRevision(store.lyricsRevision)
        ArchitectureCheck.require(index[song.id] == nil, "A changed lyric sidecar invalidates cached search results")
        let replacement = index.add(await store.rawLyrics(for: song), for: song.id)
        ArchitectureCheck.require(replacement == "replacement", "Reindexing uses the replacement sidecar")
        ArchitectureCheck.require(groups.snapshot(for: .init(of: store)) != nil
                                      && key == BrowseArtwork.thumbnailKey(for: song, in: store, pixelSize: 88),
                                  "Changed lyrics preserve groups and artwork")
    }

    private static func checkIndexProtection(in directory: URL) async throws {
        let inputs = [
            #"{"version":1,"sources":[],"files":[{"incompatible":true}]}"#,
            #"{"version":8}"#,
            "invalid"
        ]
        for (number, input) in inputs.enumerated() {
            let url = directory.appending(path: "invalid-\(number).json")
            let original = Data(input.utf8)
            try original.write(to: url)
            let store = LibraryStore(storageURL: url)
            let error = store.scanError
            ArchitectureCheck.require(error != nil, "Unreadable index reports a failure")
            await store.addSource(directory)
            await store.rescan(force: true)
            store.clearIndex()
            let saved = try Data(contentsOf: url)
            ArchitectureCheck.require(saved == original, "Index rejected on load survives subsequent writes")
            ArchitectureCheck.require(store.scanError == error && store.sources.isEmpty,
                                      "Blocked writes preserve the original error without registering unsaved sources")
        }
        let parentFile = directory.appending(path: "blocked-parent")
        try Data().write(to: parentFile)
        let blocked = LibraryStore(storageURL: parentFile.appending(path: "library.json"))
        ArchitectureCheck.require(blocked.scanError != nil, "An inaccessible path is not a new library")
    }

    private static func checkFolderSelection(in directory: URL) async throws {
        let first = try makeFolder("one", in: directory)
        let second = try makeFolder("two", in: directory)
        let store = LibraryStore(storageURL: directory.appending(path: "selection.json"))
        await store.addSources([first, first.appending(path: "song.wav"), second, first])
        ArchitectureCheck.require(store.sources.map(\.url.path) == [first.path, second.path],
                                  "Multi-selection keeps each folder once and preserves order")
        ArchitectureCheck.require(store.tracks.count == 2 && Set(store.tracks.map(\.addedAt)).count == 1,
                                  "New tracks from one folder selection share one scan")
        ArchitectureCheck.require(store.scanError != nil, "A rejected item remains visible alongside accepted folders")
        let completed = store.lastCompletedScan
        await store.addSources([second, first])
        ArchitectureCheck.require(completed != nil && store.lastCompletedScan == completed,
                                  "An entirely duplicate selection starts no scan")
        try Data([1]).write(to: first.appending(path: "cover.png"))
        let scan = Task.immediate { @MainActor in await store.rescan() }
        store.removeSource(store.sources[0])
        await scan.value
        let artworkRevision = store.artworkRevision
        await store.rescan()
        ArchitectureCheck.require(store.artworkRevision == artworkRevision,
                                  "Removing a folder mid-scan discards its sidecars before publication")
    }

    private static func checkRescan(in directory: URL) async throws {
        let folder = try makeFolder("album", in: directory)
        let file = folder.appending(path: "song.wav")
        let cover = folder.appending(path: "cover.png")
        let first = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAIAAADwyuo0AAAAEElEQVR4nGMQCe2BIwZkDgBf4gepNINS1AAAAABJRU5ErkJggg==")!
        let second = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAcAAAACCAIAAAAb/VE3AAAAEElEQVR4nGMQCe3BRAxYRQEgbw1naEWGzAAAAABJRU5ErkJggg==")!
        try first.write(to: cover)
        let index = directory.appending(path: "rescan.json")
        let store = LibraryStore(storageURL: index)
        await store.addSource(folder)
        guard let song = store.tracks.first else { fatalError("Missing indexed song") }
        let groups = LibraryGroupIndex()
        await groups.prepare(store, revision: .init(of: store))
        let initial = await BrowseArtwork.loadThumbnail(for: song, in: store, pixelSize: 88)
        let originalKey = BrowseArtwork.thumbnailKey(for: song, in: store, pixelSize: 88)
        ArchitectureCheck.require(initial?.width == 4, "Initial artwork comes from the sidecar")

        try first.write(to: folder.appending(path: "unrelated.png"))
        await store.rescan()
        ArchitectureCheck.require(groups.snapshot(for: .init(of: store)) != nil, "Unchanged scans retain prepared groups")
        ArchitectureCheck.require(originalKey == BrowseArtwork.thumbnailKey(for: song, in: store, pixelSize: 88),
                                  "Unchanged scans retain thumbnail identities")
        await checkReopenedArtwork(for: song, index: index)

        try second.write(to: cover, options: .atomic)
        await store.rescan()
        let changedKey = BrowseArtwork.thumbnailKey(for: song, in: store, pixelSize: 88)
        let replaced = await BrowseArtwork.loadThumbnail(for: song, in: store, pixelSize: 88)
        ArchitectureCheck.require(originalKey != changedKey && replaced?.width == 7,
                                  "A sidecar replacement refreshes visible thumbnails at the same size")
        ArchitectureCheck.require(groups.snapshot(for: .init(of: store)) != nil, "Sidecar changes retain prepared groups")

        try longWave.write(to: file, options: .atomic)
        await store.rescan()
        guard let changed = store.tracks.first else { fatalError("Missing replacement song") }
        ArchitectureCheck.require(changed.duration != song.duration && groups.snapshot(for: .init(of: store)) == nil,
                                  "Changed tracks invalidate prepared groups")
        ArchitectureCheck.require(changedKey != BrowseArtwork.thumbnailKey(for: changed, in: store, pixelSize: 88)
                                      && BrowseArtwork.cachedThumbnail(for: changed, in: store, pixelSize: 88) == nil,
                                  "An audio replacement invalidates the old thumbnail")

        await checkInvalidationDuringLoad(for: changed, in: store)
        await store.rescan()
        let cached = await store.artwork(for: changed)
        ArchitectureCheck.require(cached == second, "The new scan repopulates raw artwork")
        await checkInvalidationDuringLoad(for: changed, in: store)
    }

    private static func checkReopenedArtwork(for song: AudioTrack, index: URL) async {
        let reopened = LibraryStore(storageURL: index)
        let restored = await BrowseArtwork.loadThumbnail(for: song, in: reopened, pixelSize: 88)
        let restoredKey = BrowseArtwork.thumbnailKey(for: song, in: reopened, pixelSize: 88)
        await reopened.rescan()
        let currentKey = BrowseArtwork.thumbnailKey(for: song, in: reopened, pixelSize: 88)
        ArchitectureCheck.require(restored?.width == 4 && restoredKey == currentKey,
                                  "A first unchanged scan after reopening preserves the decoded cover")
    }

    private static func checkInvalidationDuringLoad(for song: AudioTrack, in store: LibraryStore) async {
        let loading = Task.immediate { @MainActor in
            await BrowseArtwork.loadThumbnail(for: song, in: store, pixelSize: 64)
        }
        store.clearIndex()
        let stale = await loading.value
        let cached = BrowseArtwork.cachedThumbnail(for: song, in: store, pixelSize: 64)
        ArchitectureCheck.require(stale == nil && cached == nil, "A late result cannot restore an invalidated thumbnail")
    }

    private static func makeFolder(_ name: String, in directory: URL) throws -> URL {
        let folder = directory.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        try shortWave.write(to: folder.appending(path: "song.wav"))
        return folder
    }
}
