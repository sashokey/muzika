import Foundation
import Observation
import Synchronization

@main
enum ArchitectureCheck {
    static func fixture(_ base64: String) throws -> Data {
        guard let data = Data(base64Encoded: base64) else { throw CocoaError(.fileReadCorruptFile) }
        return data
    }

    static func artworkPair() throws -> (Data, Data) {
        let first = try fixture("iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAIAAADwyuo0AAAAEElEQVR4nGMQCe2BIwZkDgBf4gepNINS1AAAAABJRU5ErkJggg==")
        let second = try fixture("iVBORw0KGgoAAAANSUhEUgAAAAcAAAACCAIAAAAb/VE3AAAAEElEQVR4nGMQCe3BRAxYRQEgbw1naEWGzAAAAABJRU5ErkJggg==")
        return (first, second)
    }

    @MainActor
    static func main() async throws {
        let versionResults = PreferencesItem.matching("Version").filter { $0.page == .about }
        require(versionResults.contains(.bundleVersion) && !versionResults.contains { $0.rawValue == "Version" },
                "Settings search should return Bundle Version and omit the obsolete Version row")
        try checkQueue()
        try checkLibraryIndex()
        try checkHistoryRecovery()
        try await checkThumbnailRefresh()
        try checkRecentTrackAvailability()
        try checkAppState()
        try checkPlaybackCheckpoint()
        try await PlaybackChecks.run(URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory))
        try checkHomeListeningUpdates()
        try await checkHomeRepeatEarlyWake()
        try checkHomeRepeatDurationTie()
        checkArtistsArrangement()
        try await LibraryChecks.run(URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory))
        try await checkReviewRegressions()
        try await checkArtistMetadata()
        try await MetadataChecks.run(URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory))
        try await HistoryChecks.run(URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory))
        do {
            try NativeActionsCheck.run(URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory))
        } catch {
            FileHandle.standardError.write(Data("Native actions: \(error)\n".utf8))
            exit(1)
        }
        if let folder = ProcessInfo.processInfo.environment["MUZIKA_TEST_RUN"] {
            let run = URL(filePath: folder, directoryHint: .isDirectory)
            try Data(run.lastPathComponent.utf8).write(to: run.appending(path: "Architecture"), options: .withoutOverwriting)
        }
        print("Architecture checks passed")
    }

    @MainActor
    private static func checkReviewRegressions() async throws {
        let root = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory).resolvingSymlinksInPath()
        var failures: [String] = []
        func check(_ value: Bool, _ message: String) {
            if !value { failures.append(message) }
        }
        try checkDisconnectedQueue(root, check)
        try checkHistoryChanges(root, check)
        try checkInterruptedHistory(root, check)
        try await checkDisappearingSource(root, check)
        try await CatalogChecks.run(root, check)
        let defaults = MemoryDefaults()
        let settingsFile = root.appending(path: "settings.json")
        let history = HistoryStore(file: settingsFile, defaults: defaults)
        history.continueListening = false
        check(!HistoryStore(file: settingsFile, defaults: defaults).continueListening,
              "Continue listening did not use the injected preferences")
        checkQualitySorting(check)
        checkUntimedLyricsPreferences(check)
        checkWordHighlightingPreference(check)
        check(PreferencesItem.matching("GPL-3.0").isEmpty,
              "Search returned a license row with no bundled license")
        if !failures.isEmpty {
            FileHandle.standardError.write(Data((failures.joined(separator: "\n") + "\n").utf8))
            exit(1)
        }
    }

    @MainActor
    private static func checkUntimedLyricsPreferences(_ check: (Bool, String) -> Void) {
        for label in ["First line", "Last line"] {
            check(PreferencesItem.matching(label).first?.page == .lyrics,
                  "Settings search should find \(label) on the Lyrics page")
        }
        let defaults = MemoryDefaults()
        let preferences = Preferences(defaults: defaults)
        check(preferences.untimedFirstLine == .center && preferences.untimedLastLine == .center,
              "Untimed lyrics should start and end at Center by default")
        preferences.untimedFirstLine = .top
        let first = Preferences(defaults: defaults)
        check(first.untimedFirstLine == .top && first.untimedLastLine == .center,
              "Changing the first line should preserve the last line position")
        first.untimedLastLine = .bottom
        let both = Preferences(defaults: defaults)
        check(both.untimedFirstLine == .top && both.untimedLastLine == .bottom,
              "Both untimed line positions should survive relaunch")
        defaults.set("bottom", forKey: "lyrics.untimedFirstLine")
        let invalidFirst = Preferences(defaults: defaults)
        check(invalidFirst.untimedFirstLine == .center && invalidFirst.untimedLastLine == .bottom,
              "An invalid first line position should reset only that position")
        defaults.set("top", forKey: "lyrics.untimedLastLine")
        check(Preferences(defaults: defaults).untimedLastLine == .center,
              "An invalid last line position should fall back to Center")
    }

    @MainActor
    private static func checkWordHighlightingPreference(_ check: (Bool, String) -> Void) {
        let defaults = MemoryDefaults()
        let preferences = Preferences(defaults: defaults)
        check(!preferences.animatesWordHighlighting, "Animated word highlighting should default to off")
        for enabled in [true, false] {
            preferences.animatesWordHighlighting = enabled
            check(Preferences(defaults: defaults).animatesWordHighlighting == enabled,
                  "An explicit word highlighting choice should survive relaunch")
        }
    }

    @MainActor
    private static func checkDisconnectedQueue(_ root: URL, _ check: (Bool, String) -> Void) throws {
        let local = root.appending(path: "local", directoryHint: .isDirectory)
        let other = root.appending(path: "external", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: local, withIntermediateDirectories: false)
        let offline = track("other", in: other)
        let present = track("local", in: local)
        try Data().write(to: present.url)
        let url = root.appending(path: "disconnected-queue.json")
        let indexed = [offline, present].map { IndexedAudioFile(track: $0, stamp: nil, metadataVersion: 1) }
        try LibraryIndexFile.write(.init(version: 1, sources: [LibrarySource(url: local), LibrarySource(url: other)],
                                         files: indexed, lastCompletedScan: .now, issues: []), to: url)
        let defaults = MemoryDefaults()
        let library = LibraryStore(storageURL: url)
        let initial = PlaybackController(library: library, defaults: defaults, mode: .offline)
        initial.addToQueue([offline, present, offline], next: false)
        let order = initial.queue
        initial.seek(to: 5)
        initial.flush()
        let detached = PlaybackController(library: library, defaults: defaults, mode: .offline)
        detached.restore()
        detached.reconcileLibrary()
        detached.flush()
        check(detached.queue == order && detached.position == 5,
              "Temporary disconnection discarded queued occurrences or the resume position")
        try FileManager.default.createDirectory(at: other, withIntermediateDirectories: false)
        try Data().write(to: offline.url)
        let reconnected = PlaybackController(library: LibraryStore(storageURL: url), defaults: defaults, mode: .offline)
        reconnected.restore()
        check(reconnected.queue == order && reconnected.currentEntryID == order.first?.id && reconnected.position == 5,
              "Reconnection did not recover the selected occurrence")
        reconnected.remove(order[2])
        let edited = PlaybackController(library: library, defaults: defaults, mode: .offline)
        edited.restore()
        check(edited.queue == Array(order.prefix(2)), "Explicit removal was lost")
    }

    private static func checkArtistMetadata() async throws {
        let root = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let url = root.appending(path: "artist-only.flac")
        let fixture =
            "ZkxhQwAAACIEAAQAAAAOAAAQCsRC8AAABAAAAAAAAAAAAAAAAAAAAAAAhAAAagAAAAAGAAAACwAAAEFSVElTVD1Tb2xv" +
            "EAAAAEFMQlVNPUNvbGxlY3Rpb24PAAAAVFJBQ0tOVU1CRVI9MS8xDgAAAERJU0NOVU1CRVI9MS8xCQAAAEdFTlJFPVBv" +
            "cAkAAABEQVRFPTIwMjT/+KkYAAcAAAAAAAB2Rg=="
        guard let data = Data(base64Encoded: fixture) else { throw CocoaError(.fileReadCorruptFile) }
        try data.write(to: url, options: .withoutOverwriting)
        let track = try await AudioFileMetadata.read(url, addedAt: .now, isTemporary: false)
        require(track.artist == "Solo" && track.albumArtist.isEmpty, "A missing album artist must remain missing")
        require(track.albumKey.artist == AudioTrack.artistKey("Solo"), "Grouping still uses the track artist")
        require(OfflineTrackFilters.Metadata.albumArtist.matches(track)
                && !OfflineTrackFilters.Metadata.complete.matches(track), "Missing Album Artist filter")
    }

    private static func checkQualitySorting(_ check: (Bool, String) -> Void) {
        func sample(_ codec: String, _ depth: Int, _ rate: Double, _ bitrate: Int) -> AudioTrack {
            AudioTrack(id: codec, url: URL(filePath: "/fixture/" + codec), title: codec, artist: "", album: "",
                       albumArtist: "", genre: "", discNumber: 1, trackNumber: 1, year: nil, duration: 12,
                       codec: codec, bitDepth: depth, sampleRate: rate, bitrate: bitrate, channels: 2,
                       addedAt: .distantPast, isTemporary: false)
        }
        let high = sample("FLAC", 24, 96_000, 900_000)
        let low = sample("WAV", 16, 44_100, 1_411_200)
        let tracks = [high, low]
        let order = TrackSortOrder(key: .quality)
        check(order.displaying(.sampleRate).sorted(tracks) == [low, high], "Sample rate was sorted by codec")
        check(order.displaying(.bitDepth).sorted(tracks) == [low, high], "Bit depth was sorted by codec")
        check(order.displaying(.bitrate).sorted(tracks) == [high, low], "Bitrate was sorted as text")
        check(order.displaying(.fileFormat).sorted(tracks) == [high, low], "File format sorting changed")
        var reverse = order.displaying(.sampleRate)
        reverse.descending = true
        check(reverse.sorted(tracks) == [high, low] && reverse.compare(high, low) == .orderedAscending,
              "Descending sample rate and the header comparator disagree")
        check(OfflineTrackFilters.Quality.all.matches(low) && OfflineTrackFilters.Quality.highResolution.matches(high)
              && !OfflineTrackFilters.Quality.highResolution.matches(low), "Unexpected quality filter")
    }

    @MainActor
    private static func checkHistoryChanges(_ root: URL, _ check: (Bool, String) -> Void) throws {
        let file = root.appending(path: "legacy-history.json")
        let old = ListeningEvent(trackID: "previous", timestamp: .distantPast, title: "Older",
                                 artist: "Artist", seconds: 45, started: true)
        let legacy = try JSONEncoder().encode([old])
        try legacy.write(to: file)
        let defaults = MemoryDefaults()
        let history = HistoryStore(file: file, defaults: defaults)
        let song = track("updated")
        history.started(song)
        history.listened(song, seconds: 4)
        history.flush()
        history.listened(song, seconds: 3)
        history.started(song)
        history.listened(song, seconds: 2)
        history.flush()
        history.flush()
        check(try Data(contentsOf: file) == legacy, "Saving a new event rewrote unrelated legacy data")
        let read = HistoryStore(file: file, defaults: defaults)
        check(read.events.map(\.seconds) == [45, 7, 2] && read.events.map(\.id) == history.events.map(\.id),
              "Repeated flushes duplicated or reordered events")
        let rows = read.rankings(in: [song])
        check(rows.first?.count == 2 && rows.first?.seconds == 9, "History totals changed after reopening")
    }

    @MainActor
    private static func checkInterruptedHistory(_ root: URL, _ check: (Bool, String) -> Void) throws {
        for damaged in [false, true] {
            let file = root.appending(path: "interrupted-\(damaged).json")
            let database = file.appendingPathExtension("sqlite")
            let old = ListeningEvent(trackID: "previous", timestamp: .distantPast, title: "Older",
                                     artist: "Artist", seconds: 45, started: true)
            try JSONEncoder().encode([old]).write(to: file)
            let bytes = damaged ? Data("incompatible content".utf8) : Data()
            try bytes.write(to: database)
            let history = HistoryStore(file: file, defaults: MemoryDefaults())
            check(history.events.first?.id == old.id, "An interrupted database hid valid older plays")
            history.listened(track("new"), seconds: 3)
            history.flush()
            if damaged {
                check(try Data(contentsOf: database) == bytes, "Opening a damaged journal replaced it")
            } else {
                let read = HistoryStore(file: file, defaults: MemoryDefaults())
                check(read.events.map(\.seconds) == [45, 3], "An interrupted initial write blocked future saves")
            }
        }
    }

    @MainActor
    private static func checkDisappearingSource(_ root: URL, _ check: (Bool, String) -> Void) async throws {
        let first = root.appending(path: "removable", directoryHint: .isDirectory)
        let second = root.appending(path: "fixed", directoryHint: .isDirectory)
        let moved = root.appending(path: "detached", directoryHint: .isDirectory)
        for url in [first, second] {
            try FileManager.default.createDirectory(at: url, withIntermediateDirectories: false)
        }
        let song = track("disappearing", in: first)
        let previous = IndexedAudioFile(track: song, stamp: nil, metadataVersion: 1)
        let sources = [LibrarySource(url: first), LibrarySource(url: second)]
        let result = await LibraryScanner.scan(sources, reusing: [song.id: previous]) { progress in
            if progress.completedSources == 1, progress.currentSourceName == "fixed" {
                try? FileManager.default.moveItem(at: first, to: moved)
            }
        }
        check(FileManager.default.fileExists(atPath: moved.path), "Did not simulate an unmounted source")
        check(result.files[song.id]?.track == song && result.sources.first?.status == .unavailable,
              "A drive that vanished before publication lost its indexed tracks")
    }

    private static func checkQueue() throws {
        let first = track("first")
        let second = track("second")
        let third = track("third")
        let temporary = track("temporary", temporary: true)
        let duplicates = PlaybackQueue.makeEntries([first, first, second], preventDuplicates: false)
        require(duplicates.count == 3 && Set(duplicates.map(\.id)).count == 3, "Distinct occurrences for duplicate tracks")
        require(PlaybackQueue.makeEntries([first, first, second], preventDuplicates: true).map(\.track) == [first, second],
                "Duplicate filtering retains first occurrence")

        let a = QueueEntry(track: first)
        let b = QueueEntry(track: second)
        let c = QueueEntry(track: third)
        let t = QueueEntry(track: temporary)
        var queue = PlaybackQueue()
        require(queue.replace(with: [a, b, c], startingAt: first.id, shuffled: false) == a, "Replace selects supplied track")
        require(queue.index(of: b.id) == 1 && queue.index(of: nil) == nil, "Occurrence lookup")
        let next = queue.makeAdditions([first, temporary], preventDuplicates: true)
        require(next.map(\.track) == [temporary], "Append filtering looks at all queued tracks")
        queue.insert([t], nextTo: a.id)
        require(queue.entries == [a, t, b, c], "Play Next insertion")
        queue.reorderUpcoming(after: a.id, shuffled: true)
        require(queue.entries.first == a, "Shuffle preserves played prefix")
        queue.reorderUpcoming(after: a.id, shuffled: false)
        require(queue.entries == [a, t, b, c], "Shuffle off recovers original upcoming order")
        queue.move(from: [1, 3], to: 4)
        require(queue.entries == [a, b, t, c], "Move accounts for source offsets before the insertion point")
        queue.remove(at: 1)
        require(queue.entries == [a, t, c], "Remove by occurrence")
        queue.reorderUpcoming(after: a.id, shuffled: false)
        require(queue.entries == [a, t, c], "Custom order persists after removing an occurrence")
        queue.retain([a, c], byID: [a.id: a, c.id: c])
        require(queue.entries == [a, c], "Reconcile keeps available occurrences")

        var visited: [UUID] = []
        let wrapped: QueueEntry? = queue.successor(after: c.id, repeatMode: .all, excluding: []) {
            visited.append($0.id)
            return $0 == c ? $0 : nil
        }
        require(wrapped == c && visited == [a.id, c.id], "Repeat all wraps through current after inaccessible tracks")
        visited.removeAll()
        let inaccessible: QueueEntry? = queue.successor(after: a.id, repeatMode: .one, excluding: []) {
            visited.append($0.id)
            return nil
        }
        require(inaccessible == nil && visited == [a.id], "Repeat one stops when current occurrence is inaccessible")
        let afterFailure = queue.successor(after: a.id, repeatMode: .one, excluding: [a.id]) { $0 }
        require(afterFailure == c, "Repeat one skips a failed occurrence")
        require(queue.successor(after: c.id, repeatMode: .off, excluding: []) { $0 } == nil, "Repeat off ends the queue")

        _ = queue.replace(with: [a, t, c], startingAt: nil, shuffled: false)
        let saved = queue.session(current: t.id, position: { fatalError("Unused temporary playback position") }, ended: true)
        require(saved?.entries.map(\.id) == [a.id, c.id] && saved?.originalOrder == [a.id, c.id],
                "Only permanent occurrences persist")
        require(saved?.current == c.id && saved?.position == 0 && saved?.ended == false,
                "Temporary current falls forward to a permanent occurrence")
        let session = queue.session(current: a.id, position: { 19 }, ended: true)
        let bytes = try JSONEncoder().encode(session)
        let decoded = try JSONDecoder().decode(PlaybackQueue.Session.self, from: bytes)
        let same = PlaybackQueue.restore(decoded, using: [first.id: first, third.id: third])
        require(same?.entry == a && same?.position == 19 && same?.ended == true, "Restore same occurrence and saved position")
        let fallback = PlaybackQueue.restore(decoded, using: [third.id: third])
        require(fallback?.entry == c && fallback?.position == 0 && fallback?.ended == false, "Restore falls forward past a missing track")
        require(PlaybackQueue.restore(decoded, using: [:]) == nil, "Restore with no accessible tracks has no selection")

        let originalSession = #"""
        {"entries":[{"id":"\#(a.id.uuidString)","trackID":"\#(first.id)"}],
         "originalOrder":["\#(a.id.uuidString)"],"current":"\#(a.id.uuidString)","position":11}
        """#
        let legacy = try JSONDecoder().decode(PlaybackQueue.Session.self, from: Data(originalSession.utf8))
        let legacyRestored = PlaybackQueue.restore(legacy, using: [first.id: first])
        require(legacyRestored?.entry == a && legacyRestored?.position == 11 && legacyRestored?.ended == false,
                "A v1 session without an ended field restores as resumable")
    }

    private static func checkLibraryIndex() throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let path = parent.appending(path: "library-index/library.json")
        if case .missing = try LibraryIndexFile.read(from: path) {} else {
            fatalError("Missing index returns the missing result")
        }

        let song = track("library")
        let file = IndexedAudioFile(track: song, stamp: LibraryFileStamp(modifiedAt: .distantPast, size: 4096))
        let issue = LibraryScanIssue(sourceID: nil, url: song.url, message: "Fixture")
        let snapshot = LibraryIndexFile.Snapshot(
            version: 1, sources: [], files: [file], lastCompletedScan: .distantPast, issues: [issue]
        )
        try LibraryIndexFile.write(snapshot, to: path)
        if case let .snapshot(decoded, migration) = try LibraryIndexFile.read(from: path) {
            require(!migration && decoded.files.first?.track == song && decoded.files.first?.stamp == file.stamp,
                    "Version 1 preserves track and stamp")
            require(decoded.issues == [issue] && decoded.lastCompletedScan == .distantPast, "Version 1 preserves scan state")
        } else {
            fatalError("Version 1 snapshot could not be read")
        }

        try Data(#"{"sources":[],"files":[]}"#.utf8).write(to: path)
        if case let .snapshot(legacy, migration) = try LibraryIndexFile.read(from: path) {
            require(migration && legacy.version == nil && legacy.issues == nil, "Version 0 without optional fields is supported")
        } else {
            fatalError("Version 0 snapshot could not be read")
        }

        try Data(#"{"version":7}"#.utf8).write(to: path)
        if case .unsupported(7) = try LibraryIndexFile.read(from: path) {} else {
            fatalError("Unsupported versions are recognized before payload decoding")
        }

        try Data("invalid".utf8).write(to: path)
        do {
            _ = try LibraryIndexFile.read(from: path)
            fatalError("Corrupt JSON is reported as an error")
        } catch is DecodingError {}
        do {
            try LibraryIndexFile.write(snapshot, to: path.appending(path: "invalid.json"))
            fatalError("Writing under an existing file fails")
        } catch is CocoaError {}
    }

    @MainActor
    private static func checkHistoryRecovery() throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let path = parent.appending(path: "history-recovery/listening.json")
        let defaults = MemoryDefaults()
        let song = track("history-recovery")
        let newHistory = HistoryStore(file: path, defaults: defaults)
        newHistory.listened(song, seconds: 2)
        newHistory.flush()
        let reopened = HistoryStore(file: path, defaults: defaults)
        require(reopened.events.first?.seconds == 2, "A new history file is written and restored")

        let unreadable = Data(#"[{"trackID":"fixture","seconds":"incompatible"}]"#.utf8)
        try unreadable.write(to: path)
        let recovered = HistoryStore(file: path, defaults: defaults)
        recovered.listened(song, seconds: 1)
        recovered.flush()
        let preserved = try Data(contentsOf: path)
        require(preserved == unreadable, "An incompatible history file survives listening and quitting")
    }

    @MainActor
    private static func checkThumbnailRefresh() async throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let directory = parent.appending(path: "thumbnail-refresh", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let song = track("artwork", in: directory)
        try Data().write(to: song.url)
        let cover = directory.appending(path: "cover.png")
        let (first, replacement) = try ArchitectureCheck.artworkPair()
        try first.write(to: cover)
        let store = LibraryStore(storageURL: directory.appending(path: "index.json"))
        let initial = await BrowseArtwork.loadThumbnail(for: song, in: store, pixelSize: 88)
        require(initial?.width == 4, "An initial thumbnail is loaded")
        try replacement.write(to: cover, options: .atomic)
        store.clearArtworkCache()
        let refreshed = await BrowseArtwork.loadThumbnail(for: song, in: store, pixelSize: 88)
        require(refreshed?.width == 7, "Clear refreshes the thumbnail for the same track")
    }

    @MainActor
    private static func checkRecentTrackAvailability() throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory).resolvingSymlinksInPath()
        let connected = parent.appending(path: "connected", directoryHint: .isDirectory)
        let disconnected = parent.appending(path: "disconnected", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: connected, withIntermediateDirectories: true)
        let available = track("known", in: connected)
        let missing = track("missing", in: disconnected)
        try Data().write(to: available.url)
        let index = parent.appending(path: "availability.json")
        try LibraryIndexFile.write(.init(
            version: 1, sources: [LibrarySource(url: connected), LibrarySource(url: disconnected)],
            files: [available, missing].map { IndexedAudioFile(track: $0, stamp: nil, metadataVersion: 1) },
            lastCompletedScan: .distantPast, issues: []
        ), to: index)
        let library = LibraryStore(storageURL: index)
        require(library.track(id: missing.id) == missing, "The index retains a track from a disconnected drive")
        require(library.availableTrack(id: available.id) == available, "Recently Opened can still display available songs")
        require(library.availableTrack(id: missing.id) == nil, "Recently Opened excludes disconnected songs")
    }

    @MainActor
    private static func checkAppState() throws {
        let defaults = MemoryDefaults()
        defaults.set(false, forKey: "appearance.heroAnimations")
        defaults.set(false, forKey: "appearance.continueListening")
        let legacyScan = Date(timeIntervalSinceReferenceDate: 86_400)
        defaults.set(legacyScan, forKey: "library.lastScan")
        let preferences = Preferences(defaults: defaults)
        require(!preferences.heroAnimations && preferences.showsNowPlayingAlbum, "Preferences read isolated values and defaults")
        preferences.showsNowPlayingAlbum = false
        require(defaults.object(forKey: "appearance.nowPlayingAlbum") as? Bool == false, "Preferences persist to the same store")

        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let library = LibraryStore(storageURL: parent.appending(path: "state-library.json"))
        let history = HistoryStore(file: parent.appending(path: "state-history.json"), defaults: defaults)
        let playback = PlaybackController(library: library, defaults: defaults, mode: .offline)
        let state = AppState(library: library, history: history, preferences: preferences, playback: playback)
        require(state.library === library && state.history === history && state.preferences === preferences,
                "App state owns the supplied stores")
        require(state.playback === playback && !history.continueListening, "Playback and history use the fixture configuration")
        require(state.scanSchedule.lastCompletion == legacyScan, "The schedule can read the legacy last scan date")
        let song = track("history")
        playback.onTrackStarted?(song)
        playback.onListen?(song, 2)
        require(history.events.first?.trackID == song.id && history.events.first?.seconds == 2,
                "App state routes track callbacks to the supplied history")
        state.navigate(.songs)
        state.back()
        require(state.route == .home, "Back restores the initial route")
        state.navigate(.artists)
        state.navigate(.albums)
        state.back()
        require(state.route == .artists && preferences.lastLibraryView == .artists,
                "Back records the last visited library view")
        state.forward()
        require(state.route == .albums && preferences.lastLibraryView == .albums,
                "Forward records the last visited library view")
        state.navigate(.settings)
        state.openLibrary()
        require(state.route == .albums, "Library opens the last used section after visiting Settings")
    }

    @MainActor
    private static func checkPlaybackCheckpoint() throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let directory = parent.appending(path: "saved-queue", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let directoryURL = directory.resolvingSymlinksInPath()
        let first = track("first", in: directoryURL)
        let second = track("second", in: directoryURL)
        try Data().write(to: first.url)
        try Data().write(to: second.url)
        let index = directory.appending(path: "index.json")
        try LibraryIndexFile.write(.init(
            version: 1, sources: [LibrarySource(url: directoryURL)],
            files: [first, second].map { IndexedAudioFile(track: $0, stamp: nil, metadataVersion: 1) },
            lastCompletedScan: .distantPast, issues: []
        ), to: index)
        let library = LibraryStore(storageURL: index)
        let defaults = MemoryDefaults()
        let sessionKey = "muzika.playback.session.v1"
        let checkpointKey = "muzika.playback.checkpoint.v1"
        let playback = PlaybackController(library: library, defaults: defaults, mode: .offline)
        playback.addToQueue([first, second], next: false)
        let structuralWrites = defaults.writes[sessionKey, default: 0]
        playback.seek(to: 17)
        playback.flush()
        require(structuralWrites > 0 && defaults.writes[sessionKey, default: 0] == structuralWrites,
                "Saving playback position leaves the serialized queue alone")
        let staleCheckpoint = defaults.data(forKey: checkpointKey)

        let restored = PlaybackController(library: library, defaults: defaults, mode: .offline)
        restored.restore()
        require(restored.queue.map(\.track) == [first, second] && restored.position == 17 && !restored.playing,
                "The saved queue combines with its checkpoint when it is restored")

        restored.seek(to: 24)
        restored.remove(restored.queue[1])
        defaults.set(staleCheckpoint, forKey: checkpointKey)
        let afterRemoval = PlaybackController(library: library, defaults: defaults, mode: .offline)
        afterRemoval.restore()
        require(afterRemoval.queue.map(\.track) == [first] && afterRemoval.position == 24,
                "A checkpoint from an older queue cannot overwrite a newer queue's progress")

        let id = UUID()
        let legacy = #"""
        {"entries":[{"id":"\#(id.uuidString)","trackID":"\#(first.id)"}],
         "originalOrder":["\#(id.uuidString)"],"current":"\#(id.uuidString)","position":9}
        """#
        defaults.set(Data(legacy.utf8), forKey: sessionKey)
        let fromLegacy = PlaybackController(library: library, defaults: defaults, mode: .offline)
        fromLegacy.restore()
        require(fromLegacy.current == first && fromLegacy.position == 9, "Legacy saved queues restore their original position")
    }

    @MainActor
    private static func checkHomeListeningUpdates() throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let file = parent.appending(path: "home-listening.json")
        let first = track("alpha")
        let second = track("beta")
        let now = Date.now
        let yesterday = now.addingTimeInterval(-86_400)
        let seeded = [(second, 9.0), (first, 5), (first, 5)].map { song, seconds in
            ListeningEvent(trackID: song.id, timestamp: yesterday, title: song.title, artist: song.artist,
                           seconds: seconds, started: true)
        }
        try JSONEncoder().encode(seeded).write(to: file)
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        let tracks = [second, first]
        require(history.homeSections(in: tracks).recent == [first, second], "Home restores recency from saved history")

        history.started(second)
        history.listened(second, seconds: 0.25)
        require(history.homeSections(in: tracks).repeated == [first, second], "On Repeat uses time to break equal play counts")
        history.listened(second, seconds: 1)
        require(history.homeSections(in: tracks).repeated == [second, first], "Listening time can move a song up in On Repeat")

        let invalidated = Mutex(false)
        withObservationTracking {
            _ = history.homeSections(in: tracks)
        } onChange: {
            invalidated.withLock { $0 = true }
        }
        history.listened(second, seconds: 0.25)
        require(!invalidated.withLock { $0 }, "A duration change with the same Home sections does not invalidate the view")
        history.refreshHomeRepeat(now: now.addingTimeInterval(8 * 86_400))
        require(history.homeSections(in: tracks).repeated.isEmpty, "On Repeat drops events outside the rolling week")
        require(history.homeSections(in: tracks).recent == [second, first], "Recently Played has no seven-day cutoff")
    }

    @MainActor
    private static func checkHomeRepeatEarlyWake() async throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let file = parent.appending(path: "home-early-wake.json")
        let song = track("alpha")
        let initialTime = Date.now
        guard let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: initialTime) else {
            throw CocoaError(.formatting)
        }
        let events = (1...2).map { seconds in
            ListeningEvent(trackID: song.id, timestamp: cutoff.addingTimeInterval(10), title: song.title,
                           artist: song.artist, seconds: Double(seconds), started: true)
        }
        try JSONEncoder().encode(events).write(to: file)
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        var simulatedTime = initialTime
        var sleeps = 0
        await history.waitForHomeRepeatRefresh(now: { simulatedTime }) { _ in
            sleeps += 1
            simulatedTime = initialTime.addingTimeInterval(sleeps == 1 ? -5 : 7200)
        }
        require(sleeps == 2 && history.homeSections(in: [song]).repeated.isEmpty,
                "Home re-arms expiry when a clock rollback causes an early wake")
    }

    @MainActor
    private static func checkHomeRepeatDurationTie() throws {
        let parent = URL(filePath: CommandLine.arguments[1], directoryHint: .isDirectory)
        let file = parent.appending(path: "home-repeat-tie.json")
        let first = track("alpha")
        let second = track("beta")
        let timestamp = Date.now.addingTimeInterval(-60)
        let events = [(first, 180.1), (second, 180.1), (second, 2.068)].map { song, seconds in
            ListeningEvent(trackID: song.id, timestamp: timestamp, title: song.title, artist: song.artist,
                           seconds: seconds, started: true)
        }
        try JSONEncoder().encode(events).write(to: file)
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        history.started(first)
        history.listened(first, seconds: 1.034)
        history.listened(first, seconds: 1.034)
        require(history.homeSections(in: [second, first]).repeated == [first, second],
                "Equal whole-occurrence totals use the title tie-breaker during playback")
    }

    @MainActor
    private static func checkArtistsArrangement() {
        let defaults = MemoryDefaults()
        let preferences = Preferences(defaults: defaults)
        let key = "library.artistsArrangement"
        require(preferences.artistsArrangement == .title, "Fresh Artists sort defaults to Title")

        let choices: [(GroupArrangement, String)] = [
            (.recentlyAdded, "recentlyAdded"),
            (.trackCount, "trackCount"),
            (.title, "title")
        ]
        for (choice, storedValue) in choices {
            preferences.artistsArrangement = choice
            require(defaults.string(forKey: key) == storedValue, "Artists sort stores the stable value")
            require(Preferences(defaults: defaults).artistsArrangement == choice, "New preferences restore Artists sort")
        }
        defaults.set("unknown", forKey: key)
        require(Preferences(defaults: defaults).artistsArrangement == .title, "Invalid Artists sort falls back to Title")
    }

    static func track(_ name: String, temporary: Bool = false,
                      in directory: URL = URL(filePath: "/fixture", directoryHint: .isDirectory)) -> AudioTrack {
        let url = directory.appending(path: "\(name).aiff")
        return AudioTrack(id: url.path, url: url, title: name, artist: "", album: "", albumArtist: "", genre: "",
                          discNumber: 0, trackNumber: 0, year: nil, duration: 60, codec: "AIFF", bitDepth: nil,
                          sampleRate: nil, bitrate: nil, channels: nil, addedAt: .distantPast, isTemporary: temporary)
    }

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }
}

final class MemoryDefaults: UserDefaults {
    private enum Value {
        case data(Data)
        case string(String)
        case number(NSNumber)
        case date(Date)
    }

    private var values: [String: Value] = [:]
    private(set) var writes: [String: Int] = [:]

    override func object(forKey defaultName: String) -> Any? {
        switch values[defaultName] {
        case let .data(data): data
        case let .string(string): string
        case let .number(number): number
        case let .date(date): date
        case nil: nil
        }
    }
    override func data(forKey defaultName: String) -> Data? { object(forKey: defaultName) as? Data }
    override func bool(forKey defaultName: String) -> Bool { object(forKey: defaultName) as? Bool ?? false }
    override func string(forKey defaultName: String) -> String? { object(forKey: defaultName) as? String }
    override func set(_ value: Any?, forKey defaultName: String) {
        switch value {
        case let data as Data: values[defaultName] = .data(data)
        case let string as String: values[defaultName] = .string(string)
        case let number as NSNumber: values[defaultName] = .number(number)
        case let date as Date: values[defaultName] = .date(date)
        case nil: values[defaultName] = nil
        default: fatalError("Unsupported defaults value for \(defaultName)")
        }
        writes[defaultName, default: 0] += 1
    }
}
