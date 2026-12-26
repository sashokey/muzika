import Foundation

@MainActor
enum LibraryChecks {
    private static let shortWave = "UklGRkQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YSAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA=="
    private static let longWave = "UklGRmQAAABXQVZFZm10IBAAAAABAAEAQB8AAIA+AAACABAAZGF0YUAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAAA"

    static func run(_ root: URL) async throws {
        let directory = root.appending(path: "library-checks", directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        try await checkIndexProtection(in: directory)
        try await checkFolderSelection(in: directory)
        try await checkUnavailableRemoval(in: directory)
        try await checkRescan(in: directory)
        try await checkLyricsSearch(in: directory)
        try await checkReopenedSidecars(in: directory)
        try await checkRestoredSidecars(in: directory)
        try await checkReturningSidecars(in: directory)
        for order in [["A", "B"], ["B", "A"]] {
            try await checkReturningSidecars(in: directory, order: order)
            try await checkReturningSidecars(in: directory, order: order, restart: true)
        }
        try await checkSidecarsDuringScan(in: directory)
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

    private static func checkReopenedSidecars(in directory: URL) async throws {
        let folder = try makeFolder("reopen", in: directory)
        let restricted = try makeFolder("restricted", in: folder)
        let audio = folder.appending(path: "song.wav")
        let otherAudio = folder.appending(path: "other.wav")
        try ArchitectureCheck.fixture(shortWave).write(to: otherAudio)
        try Data("[00:00.00]Neighbour".utf8).write(to: folder.appending(path: "other.lrc"))
        let volume = try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let ignoresCase = volume.volumeSupportsCaseSensitiveNames == false
        let lyrics = folder.appending(path: ignoresCase ? "song.LrC" : "song.LRC")
        let cover = folder.appending(path: ignoresCase ? "COVER.JPG" : "Cover.jpg")
        let (first, second) = try ArchitectureCheck.artworkPair()
        try first.write(to: cover)
        let store = LibraryStore(storageURL: directory.appending(path: "reopen.json"), watchSources: false)
        await store.addSource(folder)
        guard let song = store.tracks.first(where: { $0.url.path == audio.path }),
              let other = store.tracks.first(where: { $0.url.path == otherAudio.path }) else { fatalError("Missing indexed WAV") }
        let scan = store.lastCompletedScan
        let revision = store.revision
        let cached = await store.artwork(for: song)
        let otherCached = await store.artwork(for: other)
        ArchitectureCheck.require(cached == first && otherCached == first, "Missing initial cover")
        var index = BrowseLyricsIndex(revision: store.lyricsRevision)
        _ = index.add(await store.rawLyrics(for: song), for: song.id)

        func reopen(_ action: String, text: String, image: Data?, lyricsChanged: Bool, artworkChanged: Bool) async {
            let oldLyrics = store.lyricsRevision
            let oldArtwork = store.artworkRevision
            let opened = await store.indexTemporary([audio])
            ArchitectureCheck.require(opened == [song] && store.revision == revision && store.lastCompletedScan == scan,
                                      "\(action) changed the catalog or scanned the library")
            index.useRevision(store.lyricsRevision)
            ArchitectureCheck.require((index[song.id] == nil) == lyricsChanged, "\(action) invalidated the wrong lyrics")
            ArchitectureCheck.require((oldLyrics != store.lyricsRevision) == lyricsChanged,
                                      "\(action) left an incorrect lyrics request key")
            if index[song.id] == nil { _ = index.add(await store.rawLyrics(for: song), for: song.id) }
            ArchitectureCheck.require(index[song.id] == text, "\(action) left stale lyrics in search")
            let artwork = await store.artwork(for: song)
            let otherArtwork = await store.artwork(for: other)
            ArchitectureCheck.require((oldArtwork != store.artworkRevision) == artworkChanged && artwork == image &&
                                      otherArtwork == image,
                                      "\(action) left an incorrect artwork key or cover")
        }

        await reopen("Unchanged open", text: "", image: first, lyricsChanged: false, artworkChanged: false)
        try Data("[00:00.00]First".utf8).write(to: lyrics)
        await reopen("Added LRC", text: "first", image: first, lyricsChanged: true, artworkChanged: false)
        try Data("[00:00.00]Other".utf8).write(to: lyrics, options: .atomic)
        await reopen("Replaced LRC", text: "other", image: first, lyricsChanged: true, artworkChanged: false)
        let overlay = folder.appending(path: "song.mlrc")
        try Data("[x-translation:0:T25l]\n[00:00.00]Other".utf8).write(to: overlay)
        await reopen("Added MLRC", text: "other\none", image: first, lyricsChanged: true, artworkChanged: false)
        try Data("[x-translation:0:VHdv]\n[00:00.00]Other".utf8).write(to: overlay, options: .atomic)
        await reopen("Replaced MLRC", text: "other\ntwo", image: first, lyricsChanged: true, artworkChanged: false)
        try FileManager.default.removeItem(at: overlay)
        await reopen("Removed MLRC", text: "other", image: first, lyricsChanged: true, artworkChanged: false)
        try second.write(to: cover, options: .atomic)
        await reopen("Replaced cover", text: "other", image: second, lyricsChanged: false, artworkChanged: true)
        await reopen("Repeated open", text: "other", image: second, lyricsChanged: false, artworkChanged: false)
        try FileManager.default.removeItem(at: lyrics)
        await reopen("Removed LRC", text: "", image: second, lyricsChanged: true, artworkChanged: false)
        try FileManager.default.removeItem(at: cover)
        await reopen("Removed cover", text: "", image: nil, lyricsChanged: false, artworkChanged: true)
        try first.write(to: cover)
        await reopen("Added cover", text: "", image: first, lyricsChanged: false, artworkChanged: true)
        let unchangedLyrics = store.lyricsRevision
        let unchangedArtwork = store.artworkRevision
        let opened = await store.indexTemporary([otherAudio])
        let text = await store.rawLyrics(for: other)
        ArchitectureCheck.require(opened == [other] && text == ["Neighbour"] && store.lyricsRevision == unchangedLyrics &&
                                  store.artworkRevision == unchangedArtwork, "Reopening an unchanged album neighbour invalidated caches")
        await store.rescan()
        ArchitectureCheck.require(store.lyricsRevision == unchangedLyrics && store.artworkRevision == unchangedArtwork,
                                  "A subsequent scan repeated a sidecar invalidation")

        try Data("[00:00.00]Updated".utf8).write(to: lyrics)
        try FileManager.default.setAttributes([.posixPermissions: 0o111], ofItemAtPath: restricted.path)
        defer { try? FileManager.default.setAttributes([.posixPermissions: 0o755], ofItemAtPath: restricted.path) }
        let batch = await store.indexTemporary([restricted.appending(path: "song.wav"), audio])
        ArchitectureCheck.require(batch.count == 2 && batch.last == song && store.lyricsRevision != unchangedLyrics &&
                                  store.artworkRevision == unchangedArtwork, "A restricted folder masked a change in another album")
    }

    private static func checkRestoredSidecars(in directory: URL) async throws {
        let folder = try makeFolder("restored-sidecars", in: directory)
        let audio = folder.appending(path: "song.wav")
        let volume = try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let ignoresCase = volume.volumeSupportsCaseSensitiveNames == false
        let lyrics = folder.appending(path: ignoresCase ? "song.LrC" : "song.LRC")
        let cover = folder.appending(path: ignoresCase ? "COVER.JPG" : "Cover.jpg")
        let (image, _) = try ArchitectureCheck.artworkPair()
        let index = directory.appending(path: "restored-sidecars.json")
        let initial = LibraryStore(storageURL: index)
        await initial.addSource(folder)
        guard let song = initial.tracks.first else { fatalError("Missing indexed WAV") }
        try image.write(to: cover)
        try Data("[00:00.00]First".utf8).write(to: lyrics)
        let loaded = await initial.artwork(for: song)
        let text = try await initial.lyrics(for: song)
        ArchitectureCheck.require(loaded == image && text?.lines.first?.text == "First", "Missing newly read sidecars")

        let snapshot = directory.appending(path: "original-spelling.json")
        let scanned = LibraryStore(storageURL: snapshot)
        await scanned.addSource(folder)
        scanned.flush()
        let cold = LibraryStore(storageURL: snapshot)
        let previous = try originalIndex(snapshot, artwork: [cover], lyrics: lyrics)
        try LibraryIndexFile.write(previous, to: snapshot)
        let legacyIndex = directory.appending(path: "cold-legacy.json")
        try LibraryIndexFile.write(previous, to: legacyIndex)
        let legacy = LibraryStore(storageURL: legacyIndex)
        let unchanged = LibraryStore(storageURL: snapshot)
        let keys = (unchanged.artworkRevision, unchanged.lyricsRevision)
        _ = await unchanged.indexTemporary([audio])
        ArchitectureCheck.require(keys == (unchanged.artworkRevision, unchanged.lyricsRevision),
                                  "Restored sidecar spelling invalidated unchanged files")
        let restored = LibraryStore(storageURL: snapshot)
        _ = await restored.artwork(for: song)
        _ = await restored.rawLyrics(for: song)
        guard case .snapshot(var partial, _) = try LibraryIndexFile.read(from: snapshot) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        partial.sidecars = try JSONDecoder().decode(LibrarySidecars.self, from: Data(#"{"artwork":{},"lyrics":{}}"#.utf8))
        let incomplete = directory.appending(path: "unknown-stamps.json")
        try LibraryIndexFile.write(partial, to: incomplete)
        let recovered = LibraryStore(storageURL: incomplete)
        _ = await recovered.indexTemporary([audio])
        let recoveredKeys = (recovered.artworkRevision, recovered.lyricsRevision)
        _ = await recovered.indexTemporary([audio])
        ArchitectureCheck.require(recoveredKeys == (recovered.artworkRevision, recovered.lyricsRevision),
                                  "Repeated opens kept invalidating recovered sidecar stamps")
        try FileManager.default.removeItem(at: cover)
        try FileManager.default.removeItem(at: lyrics)
        for store in [legacy, cold, initial, restored] {
            let old = (store.artworkRevision, store.lyricsRevision)
            _ = await store.indexTemporary([audio])
            let artwork = await store.artwork(for: song)
            let search = await store.rawLyrics(for: song)
            ArchitectureCheck.require(store.artworkRevision != old.0 && store.lyricsRevision != old.1 &&
                                      artwork == nil && search == [], "Removed sidecars survived reopening")
            let after = (store.artworkRevision, store.lyricsRevision)
            store.flush()
            if store === legacy {
                let restarted = LibraryStore(storageURL: legacyIndex)
                let before = (restarted.artworkRevision, restarted.lyricsRevision)
                _ = await restarted.indexTemporary([audio])
                let nextArtwork = await restarted.artwork(for: song)
                let nextText = await restarted.rawLyrics(for: song)
                await restarted.rescan()
                ArchitectureCheck.require(before == (restarted.artworkRevision, restarted.lyricsRevision) &&
                                          nextArtwork == nil && nextText == [], "Removed sidecars returned after restart")
            }
            await store.rescan()
            let rescannedArtwork = await store.artwork(for: song)
            let rescannedText = await store.rawLyrics(for: song)
            ArchitectureCheck.require(after == (store.artworkRevision, store.lyricsRevision) &&
                                      rescannedArtwork == nil && rescannedText == [],
                                      "The scan repeated a deletion already observed on open")
        }
    }

    private static func originalIndex(
        _ snapshot: URL, artwork: [URL], lyrics: URL
    ) throws -> LibraryIndexFile.Snapshot {
        func stamp(_ url: URL) throws -> LibraryFileStamp {
            let values = try url.resourceValues(forKeys: [.fileSizeKey, .contentModificationDateKey, .fileIdentifierKey])
            guard let stamp = LibraryFileStamp(values) else { throw CocoaError(.fileReadUnknown) }
            return stamp
        }
        guard case .snapshot(var previous, _) = try LibraryIndexFile.read(from: snapshot) else {
            throw CocoaError(.fileReadCorruptFile)
        }
        let saved = ["artwork": ["stamps": try Dictionary(uniqueKeysWithValues: artwork.map { ($0.path, try stamp($0)) })],
                     "lyrics": ["stamps": [lyrics.path: try stamp(lyrics)]]]
        previous.sidecars = try JSONDecoder().decode(LibrarySidecars.self, from: JSONEncoder().encode(saved))
        return previous
    }

    private static func checkReturningSidecars(in directory: URL, order: [String] = [], restart: Bool = false) async throws {
        let name = "returning-\(order.joined())-\(restart)"
        let root = directory.appending(path: name, directoryHint: .isDirectory)
        let folder = try makeFolder(order.last ?? "album", in: root)
        let audio = folder.appending(path: "song.wav")
        let next = folder.appending(path: "next.wav")
        try ArchitectureCheck.fixture(shortWave).write(to: next)
        let volume = try folder.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey])
        let mixedCase = !order.isEmpty && volume.volumeSupportsCaseSensitiveNames == false
        let lyrics = folder.appending(path: mixedCase ? "song.LrC" : "song.lrc")
        let cover = folder.appending(path: mixedCase ? "COVER.JPG" : "cover.png")
        let alternative = folder.appending(path: "folder.png")
        let (primary, fallback) = try ArchitectureCheck.artworkPair()
        try primary.write(to: cover)
        try fallback.write(to: alternative)
        try Data("[00:00.00]Returned".utf8).write(to: lyrics)
        let snapshot = root.appending(path: "index.json")
        var store = LibraryStore(storageURL: snapshot)
        if let firstName = order.first {
            let first = try makeFolder(firstName, in: root)
            await store.addSources([first, folder].sorted { $0.path < $1.path })
            store.flush()
            let prior = try originalIndex(snapshot, artwork: [cover, alternative], lyrics: lyrics)
            try LibraryIndexFile.write(prior, to: snapshot)
            store = LibraryStore(storageURL: snapshot)
            if restart { try Data("[00:00.00]Added".utf8).write(to: first.appending(path: "song.lrc")) }
            let opened = await store.indexTemporary([first.appending(path: "song.wav")])
            ArchitectureCheck.require(opened.count == 1, "Missing first album before opening the second")
            if restart {
                store.flush()
                store = LibraryStore(storageURL: snapshot)
            }
        } else {
            await store.addSource(folder)
        }
        guard let song = store.tracks.first(where: { $0.url.path == audio.path }),
              let other = store.tracks.first(where: { $0.url.path == next.path }) else { throw CocoaError(.fileNoSuchFile) }
        for file in [cover, lyrics] { try FileManager.default.moveItem(at: file, to: file.appendingPathExtension("bak")) }
        var index = BrowseLyricsIndex(revision: store.lyricsRevision)
        _ = index.add(await store.rawLyrics(for: song), for: song.id)
        let cached = await store.artwork(for: song)
        ArchitectureCheck.require(index[song.id] == "" && cached == fallback, "Expected missing lyrics and fallback artwork")
        for file in [cover, lyrics] { try FileManager.default.moveItem(at: file.appendingPathExtension("bak"), to: file) }
        let panel = try await store.lyrics(for: song)
        let neighbour = await store.artwork(for: other)
        ArchitectureCheck.require(panel?.lines.first?.text == "Returned" && neighbour == primary,
                                  "Independent readers did not see the returned sidecars")
        _ = await store.indexTemporary([audio])
        index.useRevision(store.lyricsRevision)
        if index[song.id] == nil { _ = index.add(await store.rawLyrics(for: song), for: song.id) }
        let image = await store.artwork(for: song)
        ArchitectureCheck.require(index[song.id] == "returned" && image == primary,
                                  "Returned files left stale fallback data in \(name)")
        let keys = (store.lyricsRevision, store.artworkRevision)
        _ = await store.indexTemporary([audio])
        ArchitectureCheck.require(keys == (store.lyricsRevision, store.artworkRevision),
                                  "Unchanged open invalidated the second album in \(name)")
        store.flush()
    }

    private static func checkSidecarsDuringScan(in directory: URL) async throws {
        let (first, second) = try ArchitectureCheck.artworkPair()
        for move in [false, true] {
            let folder = try makeFolder("album-\(move)", in: directory)
            let other = try makeFolder("neighbour-\(move)", in: directory)
            let target = move ? directory.appending(path: "moved-album", directoryHint: .isDirectory) : folder
            let audio = target.appending(path: "song.wav")
            let store = LibraryStore(storageURL: directory.appending(path: "overlap-\(move).json"))
            func write(_ text: String, _ cover: Data, in folder: URL) throws {
                try Data("[00:00.00]\(text)".utf8).write(to: folder.appending(path: "song.lrc"), options: .atomic)
                try cover.write(to: folder.appending(path: "cover.png"), options: .atomic)
            }
            try write("First", first, in: folder)
            try write("Neighbour", first, in: other)
            await store.addSources([folder, other])
            guard let original = store.tracks.first(where: { $0.url.deletingLastPathComponent().path == folder.path }) else {
                throw CocoaError(.fileNoSuchFile)
            }
            var search = BrowseLyricsIndex(revision: store.lyricsRevision)
            _ = search.add(await store.rawLyrics(for: original), for: original.id)
            let cached = await store.artwork(for: original)
            ArchitectureCheck.require(search[original.id] == "first" && cached == first, "Missing initial album data")
            try write("Intermediate", first, in: folder)
            let scan = Task.immediate { @MainActor in await store.rescan() }
            let deadline = ContinuousClock.now + .seconds(2)
            while store.scanProgress?.completedSources != 1 && store.isScanning && .now < deadline { await Task.yield() }
            store.pauseScan()
            defer { store.resumeScan() }
            ArchitectureCheck.require(store.isScanPaused && store.scanProgress?.completedSources == 1,
                                      "The first album did not finish before pausing")
            if move { try FileManager.default.moveItem(at: folder, to: target) }
            try write("Latest", second, in: target)
            let tracks = await store.indexTemporary([audio])
            guard let song = tracks.first, song.id == original.id, song.url.path == audio.path else {
                throw CocoaError(.fileNoSuchFile)
            }
            let refreshed = (store.artworkRevision, store.lyricsRevision)
            search.useRevision(store.lyricsRevision)
            if search[song.id] == nil { _ = search.add(await store.rawLyrics(for: song), for: song.id) }
            let artwork = await store.artwork(for: song)
            ArchitectureCheck.require(search[song.id] == "latest" && artwork == second, "Open retained the old album data")
            store.resumeScan()
            await scan.value
            _ = await store.indexTemporary([audio])
            search.useRevision(store.lyricsRevision)
            let repeated = await store.artwork(for: song)
            ArchitectureCheck.require(refreshed == (store.artworkRevision, store.lyricsRevision) &&
                                      search[song.id] == "latest" && repeated == second,
                                      "An overlapping scan reverted the album data, moved = \(move)")
            store.flush()
        }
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
        let (first, second) = try ArchitectureCheck.artworkPair()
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

        try ArchitectureCheck.fixture(longWave).write(to: file, options: .atomic)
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
        try ArchitectureCheck.fixture(shortWave).write(to: folder.appending(path: "song.wav"))
        return folder
    }
}
