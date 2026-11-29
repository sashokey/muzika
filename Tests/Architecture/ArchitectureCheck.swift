import Foundation

@main
enum ArchitectureCheck {
    @MainActor
    static func main() throws {
        try checkQueue()
        try checkLibraryIndex()
        try checkAppState()
        checkArtistsArrangement()
        print("Architecture checks passed")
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
        let issue = LibraryScanIssue(sourceID: nil, sourceName: nil, url: song.url, message: "Fixture")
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
    private static func checkAppState() throws {
        let defaults = MemoryDefaults()
        defaults.set(false, forKey: "appearance.heroAnimations")
        defaults.set(false, forKey: "appearance.continueListening")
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
        let song = track("history")
        playback.onTrackStarted?(song)
        playback.onListen?(song, 2)
        require(history.events.first?.trackID == song.id && history.events.first?.seconds == 2,
                "App state routes track callbacks to the supplied history")
        state.navigate(.songs)
        state.back()
        require(state.route == .home, "Back restores the initial route")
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

    static func track(_ name: String, temporary: Bool = false) -> AudioTrack {
        let url = URL(filePath: "/fixture/\(name).aiff")
        return AudioTrack(id: url.path, url: url, title: name, artist: "", album: "", albumArtist: "", genre: "",
                          discNumber: 0, trackNumber: 0, year: nil, duration: 60, codec: "AIFF", bitDepth: nil,
                          sampleRate: nil, bitrate: nil, channels: nil, addedAt: .distantPast, isTemporary: temporary)
    }

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) {
        guard condition() else { fatalError(message) }
    }
}

private final class MemoryDefaults: UserDefaults, @unchecked Sendable {
    private var values: [String: Any] = [:]

    override func object(forKey defaultName: String) -> Any? { values[defaultName] }
    override func data(forKey defaultName: String) -> Data? { values[defaultName] as? Data }
    override func bool(forKey defaultName: String) -> Bool { values[defaultName] as? Bool ?? false }
    override func string(forKey defaultName: String) -> String? { values[defaultName] as? String }
    override func set(_ value: Any?, forKey defaultName: String) { values[defaultName] = value }
}
