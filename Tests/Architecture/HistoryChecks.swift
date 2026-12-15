import AppKit
import Foundation
import SQLite3
import Observation
import Synchronization

private extension HistoryStore {
    func finishForTermination() async -> HistoryJournal.SaveResult {
        await withCheckedContinuation { continuation in
            finishForTermination { continuation.resume(returning: $0) }
        }
    }
}

@MainActor
enum HistoryChecks {
    static func run(_ root: URL) async throws {
        try checkReboundPayloads(root)
        try checkUnreadableLegacy(root)
        do {
            try checkLockedQuit(root)
            try checkQuitDuringRestore(root)
            try await checkTerminationSave(root)
            try await checkAsyncQuitUnderLock(root)
            try await checkUnreadableRecovery(root)
            try await checkFailedBackupUpdate(root)
            try await checkModalQuit(root)
        } catch {
            FileHandle.standardError.write(Data("History recovery: \(error)\n".utf8))
            exit(1)
        }
        try await checkBusyJournal(root)
        try checkArtistCount(root)
        checkTimelineObservation(root)
        checkRepeatRanking()
    }

    private static func checkTimelineObservation(_ root: URL) {
        let history = HistoryStore(file: root.appending(path: "grid-history.json"), defaults: MemoryDefaults())
        let song = ArchitectureCheck.track("first")
        let next = ArchitectureCheck.track("second")
        let songs = [song, next]
        history.listened(song, seconds: 1)
        let grid = Mutex(false)
        let list = Mutex(false)
        withObservationTracking {
            _ = history.timeline(in: songs, grid: true)
        } onChange: { grid.withLock { $0 = true } }
        withObservationTracking {
            _ = history.timeline(in: songs, grid: false)
        } onChange: { list.withLock { $0 = true } }
        history.listened(song, seconds: 1)
        ArchitectureCheck.require(!grid.withLock { $0 } && list.withLock { $0 }, "Progress refreshed the grid or missed list updates")
        history.started(next)
        history.listened(next, seconds: 1)
        ArchitectureCheck.require(grid.withLock { $0 }, "A new play did not refresh the grid")
        guard case .songs(let recent) = history.timeline(in: songs, grid: true),
              case .unavailable = history.timeline(in: [], grid: true) else { fatalError("Missing timeline state") }
        ArchitectureCheck.require(recent == [next, song], "Grid lost recent ordering")
        history.flush()
    }

    private static func checkArtistCount(_ root: URL) throws {
        let file = root.appending(path: "artist-history.json")
        let plays = ["Alice", "Bob", "Álice, Bob", "ALICE feat. Bob"].map { name in
            ListeningEvent(trackID: name, timestamp: .now, title: name, artist: name, seconds: 1, started: true)
        }
        try JSONEncoder().encode(plays).write(to: file)
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        ArchitectureCheck.require(history.summarize().artistCount == 2, "Collaborations counted as extra artists")
    }

    private static func withExclusiveLock(on file: URL, perform: () throws -> Void) throws {
        var db: OpaquePointer?
        defer { unsafe sqlite3_close(db) }
        guard unsafe sqlite3_open(file.appendingPathExtension("sqlite").path, &db) == SQLITE_OK,
              unsafe sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileLocking)
        }
        try perform()
        guard unsafe sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileLocking) }
    }

    private static func checkLockedQuit(_ root: URL) throws {
        let file = root.appending(path: "locked-quit.json")
        let pending = file.appendingPathExtension("pending")
        let first = ArchitectureCheck.track("old")
        let last = ArchitectureCheck.track("last")
        var history: HistoryStore? = HistoryStore(file: file, defaults: MemoryDefaults())
        history?.listened(first, seconds: 3)
        history?.flush()
        let id = history?.events.first?.id
        try withExclusiveLock(on: file) {
            history?.listened(first, seconds: 1)
            history?.listened(last, seconds: 2)
            history?.flush()
            history = nil
        }
        let backup = try? Data(contentsOf: pending)
        let recovered = HistoryStore(file: file, defaults: MemoryDefaults())
        guard recovered.events.map(\.seconds) == [4, 2], recovered.events.first?.id == id,
              let backup, !FileManager.default.fileExists(atPath: pending.path) else {
            throw Failure("Locked exit lost or duplicated the last plays: \(recovered.events.map(\.seconds))")
        }
        var updated = recovered.events[1]
        updated.seconds = 6
        try JSONEncoder().encode([updated]).write(to: pending, options: .withoutOverwriting)
        let advanced = HistoryStore(file: file, defaults: MemoryDefaults())
        advanced.listened(first, seconds: 5)
        advanced.flush()
        let latest = advanced.events
        try backup.write(to: pending, options: .withoutOverwriting)
        let read = HistoryStore(file: file, defaults: MemoryDefaults())
        guard read.events.map(\.id) == latest.map(\.id), read.events.map(\.seconds) == [4, 6, 5] else {
            throw Failure("Replaying an acknowledged batch duplicated or reordered events")
        }
    }

    private static func checkTerminationSave(_ root: URL) async throws {
        let file = root.appending(path: "save-failure.json")
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        let song = ArchitectureCheck.track("unwritten")
        history.listened(song, seconds: 2)
        let db = file.appendingPathExtension("sqlite")
        let backup = file.appendingPathExtension("pending")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: false)
        try FileManager.default.createDirectory(at: backup, withIntermediateDirectories: false)
        guard case .failed = await history.finishForTermination() else {
            throw Failure("Quit reported success when neither destination was writable")
        }
        let settings = MemoryDefaults()
        let library = LibraryStore(storageURL: root.appending(path: "save-failure-library.json"))
        let state = AppState(library: library, history: history, preferences: Preferences(defaults: settings),
                             playback: PlaybackController(library: library, defaults: settings, mode: .offline))
        let shouldQuit = await withCheckedContinuation { continuation in
            state.prepareToQuit(confirmDiscard: { _ in false }) { continuation.resume(returning: $0) }
        }
        guard !shouldQuit else { throw Failure("A failed write must allow cancelling quit") }
        try FileManager.default.moveItem(at: db, to: root.appending(path: "db-blocker"))
        try FileManager.default.moveItem(at: backup, to: root.appending(path: "backup-blocker"))
        history.listened(song, seconds: 3)
        guard case .committed = await history.finishForTermination(),
              HistoryStore(file: file, defaults: MemoryDefaults()).events.map(\.seconds) == [5] else {
            throw Failure("A failed quit did not retain the active event for retry")
        }
    }

    private static func checkUnreadableRecovery(_ root: URL) async throws {
        let file = root.appending(path: "damaged-recovery.json")
        let pending = file.appendingPathExtension("pending")
        let oldBytes = Data("invalid recovery".utf8)
        let song = ArchitectureCheck.track("saved")
        let initial = HistoryStore(file: file, defaults: MemoryDefaults())
        initial.listened(song, seconds: 1)
        initial.flush()
        try oldBytes.write(to: pending, options: .withoutOverwriting)
        let reopened = HistoryStore(file: file, defaults: MemoryDefaults())
        reopened.listened(song, seconds: 2)
        guard case .committed = await reopened.finishForTermination(),
              try Data(contentsOf: pending) == oldBytes,
              HistoryStore(file: file, defaults: MemoryDefaults()).events.map(\.seconds) == [1, 2] else {
            throw Failure("An unreadable backup blocked a healthy SQLite journal or was overwritten")
        }
    }

    private static func checkFailedBackupUpdate(_ root: URL) async throws {
        let file = root.appending(path: "retry-backup.json")
        let pending = file.appendingPathExtension("pending")
        let db = file.appendingPathExtension("sqlite")
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        let song = ArchitectureCheck.track("retry")
        try FileManager.default.createDirectory(at: db, withIntermediateDirectories: false)
        history.listened(song, seconds: 1)
        guard case .staged = await history.finishForTermination() else { throw Failure("No backup on write failure") }
        try FileManager.default.moveItem(at: pending, to: root.appending(path: "first-backup"))
        guard case .staged = await history.finishForTermination(),
              FileManager.default.fileExists(atPath: pending.path) else {
            throw Failure("Quit acknowledged a missing backup")
        }
        try FileManager.default.moveItem(at: pending, to: root.appending(path: "second-backup"))
        try FileManager.default.createDirectory(at: pending, withIntermediateDirectories: false)
        guard case .failed = await history.finishForTermination() else {
            throw Failure("Quit acknowledged an unreadable backup without new progress")
        }
        history.listened(song, seconds: 2)
        for _ in 0..<2 {
            guard case .failed = await history.finishForTermination() else {
                throw Failure("A failed backup update was incorrectly acknowledged on retry")
            }
        }
        try FileManager.default.moveItem(at: db, to: root.appending(path: "blocked-retry"))
        guard case .committed = await history.finishForTermination(),
              FileManager.default.fileExists(atPath: pending.path),
              HistoryStore(file: file, defaults: MemoryDefaults()).events.map(\.seconds) == [3] else {
            throw Failure("Retry removed an unrelated path or dropped outstanding progress")
        }
    }

    private static func checkModalQuit(_ root: URL) async throws {
        let file = root.appending(path: "modal-quit.json")
        let defaults = MemoryDefaults()
        let history = HistoryStore(file: file, defaults: defaults)
        history.listened(ArchitectureCheck.track("modal"), seconds: 5)
        let library = LibraryStore(storageURL: root.appending(path: "modal-library.json"))
        let state = AppState(library: library, history: history, preferences: Preferences(defaults: defaults),
                             playback: PlaybackController(library: library, defaults: defaults, mode: .offline))
        let replied: Bool = await withCheckedContinuation { continuation in
            DispatchQueue.main.async {
                var accepted = false
                let timeout = Timer(timeInterval: 2, repeats: false) { _ in CFRunLoopStop(CFRunLoopGetMain()) }
                RunLoop.main.add(timeout, forMode: .modalPanel)
                state.prepareToQuit(confirmDiscard: { _ in false }) { shouldQuit in
                    accepted = shouldQuit
                    CFRunLoopStop(CFRunLoopGetMain())
                }
                _ = RunLoop.main.run(mode: .modalPanel, before: Date().addingTimeInterval(2))
                timeout.invalidate()
                continuation.resume(returning: accepted)
            }
        }
        guard replied, HistoryStore(file: file, defaults: defaults).events.map(\.seconds) == [5] else {
            throw Failure("No reply during AppKit's modal termination loop")
        }
    }

    private static func checkAsyncQuitUnderLock(_ root: URL) async throws {
        let file = root.appending(path: "async-exit.json")
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        let track = ArchitectureCheck.track("async")
        history.listened(track, seconds: 1)
        history.flush()
        var db: OpaquePointer?
        defer { unsafe sqlite3_close(db) }
        guard unsafe sqlite3_open(file.appendingPathExtension("sqlite").path, &db) == SQLITE_OK,
              unsafe sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK else {
            throw CocoaError(.fileLocking)
        }
        history.listened(track, seconds: 2)
        let save = Task.immediate { @MainActor in await history.finishForTermination() }
        try await Task.sleep(for: .milliseconds(30))
        guard unsafe sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK,
              case .committed = await save.value,
              !FileManager.default.fileExists(atPath: file.appendingPathExtension("pending").path),
              HistoryStore(file: file, defaults: MemoryDefaults()).events.map(\.seconds) == [3] else {
            throw Failure("Quit blocked the main actor or missed a transient lock release")
        }
    }

    private static func checkQuitDuringRestore(_ root: URL) throws {
        let file = root.appending(path: "locked-restore.json")
        let song = ArchitectureCheck.track("song")
        let initial = HistoryStore(file: file, defaults: MemoryDefaults())
        initial.listened(song, seconds: 3)
        initial.flush()
        try withExclusiveLock(on: file) {
            for seconds in [2.0, 4.0] {
                let history = HistoryStore(file: file, defaults: MemoryDefaults())
                history.listened(song, seconds: seconds)
                history.flush()
            }
        }
        let read = HistoryStore(file: file, defaults: MemoryDefaults())
        guard read.events.map(\.seconds) == [3, 2, 4] else {
            throw Failure("Successive exits during restoration lost pending events")
        }
    }

    private struct Failure: Error, CustomStringConvertible {
        let description: String
        init(_ description: String) { self.description = description }
    }

    private static func checkBusyJournal(_ root: URL) async throws {
        let file = root.appending(path: "busy.json")
        let old = ArchitectureCheck.track("old")
        let new = ArchitectureCheck.track("new")
        let initial = HistoryStore(file: file, defaults: MemoryDefaults())
        initial.listened(old, seconds: 3)
        initial.flush()
        var db: OpaquePointer?
        guard unsafe sqlite3_open(file.appendingPathExtension("sqlite").path, &db) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { unsafe sqlite3_close(db) }
        ArchitectureCheck.require(unsafe sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK,
                                  "Failed to lock the test history")
        let start = ContinuousClock.now
        let history = HistoryStore(file: file, defaults: MemoryDefaults())
        let elapsed = start.duration(to: .now)
        let background = HistoryStore(restoring: file, defaults: MemoryDefaults())
        background.listened(new, seconds: 4)
        try await Task.sleep(for: .milliseconds(50))
        ArchitectureCheck.require(background.events.map(\.seconds) == [4], "The lock should still be held")
        history.started(new)
        history.listened(new, seconds: 1)
        ArchitectureCheck.require(unsafe sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK,
                                  "Failed to unlock the test history")
        history.listened(new, seconds: 1)
        history.flush()
        let read = HistoryStore(file: file, defaults: MemoryDefaults())
        ArchitectureCheck.require(read.events.map(\.seconds) == [3, 2] && read.events.first?.id == initial.events.first?.id,
                                  "A temporary SQLite lock disabled subsequent saves")
        ArchitectureCheck.require(elapsed < .milliseconds(500), "History waited for the SQLite timeout on the main actor")
        history.listened(new, seconds: 1)
        history.flush()
        let final = HistoryStore(file: file, defaults: MemoryDefaults())
        ArchitectureCheck.require(final.events.map(\.seconds) == [3, 3], "Recovery lost the in-flight occurrence")
        let deadline = ContinuousClock.now + .seconds(3)
        while background.events.count < 2 && ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(15))
        }
        background.listened(new, seconds: 1)
        background.flush()
        let recovered = HistoryStore(file: file, defaults: MemoryDefaults())
        ArchitectureCheck.require(recovered.events.map(\.seconds) == [3, 3, 5] &&
                                  background.events.first?.id == initial.events.first?.id,
                                  "Restoring in the background lost plays or duplicated the pending event")
    }

    private static func checkReboundPayloads(_ root: URL) throws {
        let path = root.appending(path: "bindings.json")
        let journal = HistoryJournal(file: path)
        let events = ["🎶", String(repeating: "λ", count: 8192), "end"].enumerated().map { index, title in
            ListeningEvent(trackID: String(index), timestamp: Date(timeIntervalSince1970: Double(index)),
                           title: title, artist: "artist", seconds: Double(index + 1), started: true)
        }
        guard case .committed = journal.flush(events, canWrite: true),
              case let .ready(restored) = HistoryJournal(file: path).restore(), restored == events else {
            throw Failure("Rebinding a statement changed earlier payloads")
        }
    }

    private static func checkUnreadableLegacy(_ root: URL) throws {
        let invalid = Data("invalid".utf8)
        let song = ArchitectureCheck.track("journal")
        for existingJournal in [true, false] {
            let file = root.appending(path: "corrupt-legacy-\(existingJournal).json")
            let defaults = MemoryDefaults()
            if existingJournal {
                let initial = HistoryStore(file: file, defaults: defaults)
                initial.listened(song, seconds: 1)
                initial.flush()
            }
            try invalid.write(to: file, options: .withoutOverwriting)
            let history = HistoryStore(file: file, defaults: defaults)
            history.listened(song, seconds: 2)
            history.flush()
            history.listened(song, seconds: 3)
            history.flush()

            let reopened = HistoryStore(file: file, defaults: defaults)
            let expected: [Double] = existingJournal ? [1, 5] : [5]
            ArchitectureCheck.require(reopened.events.map(\.seconds) == expected &&
                                      reopened.events.map(\.id) == history.events.map(\.id),
                                      "Unreadable legacy JSON must not disable writes to a healthy journal")
            let preserved = try Data(contentsOf: file)
            ArchitectureCheck.require(preserved == invalid, "Saving playback must preserve the unreadable legacy file")
        }
    }

    private static func checkRepeatRanking() {
        let now = Date.now
        let earlier = now.addingTimeInterval(-60)
        func play(_ id: String, _ seconds: Double, at date: Date = now) -> ListeningEvent {
            ListeningEvent(trackID: id, timestamp: date, title: id, artist: "", seconds: seconds, started: true)
        }
        let previous = [
            play("leader", 1, at: earlier), play("leader", 9), play("leader", 9),
            play("high", 7), play("high", 7), play("low", 5), play("low", 5), play("song", 1)
        ]
        var index = HomeRepeatIndex()
        _ = index.refresh(previous, since: earlier)
        var song = play("song", 1)
        func advance(to seconds: Double) -> [[String]]? {
            song.seconds = seconds
            return index.record(song, newOccurrence: false)
        }

        let initial = index.record(song, newOccurrence: true)
        ArchitectureCheck.require(initial == [["leader"], ["high"], ["low"], ["song"]],
                                  "A second play enters On Repeat below longer plays")
        ArchitectureCheck.require(advance(to: 8) == nil,
                                  "Duration updates below the next rank must skip regrouping")
        ArchitectureCheck.require(advance(to: 9) == [["leader"], ["high"], ["low", "song"]],
                                  "Reaching a duration tie must group both tracks")
        ArchitectureCheck.require(advance(to: 10) == [["leader"], ["high"], ["song"], ["low"]],
                                  "The next duration update must break a tie")
        ArchitectureCheck.require(advance(to: 14) == [["leader"], ["song"], ["high"], ["low"]],
                                  "A duration update can pass another track without a tie")
        ArchitectureCheck.require(advance(to: 15) == nil,
                                  "A track with more starts cannot be overtaken by duration")
        let expired = index.refresh(previous + [song], since: now)
        ArchitectureCheck.require(expired == [["leader"], ["song"], ["high"], ["low"]],
                                  "Expiring an older start must rank the remaining plays by duration")
        ArchitectureCheck.require(advance(to: 17) == [["leader", "song"], ["high"], ["low"]],
                                  "Expiry must update the duration needed to tie the leader")
        ArchitectureCheck.require(advance(to: 18) == [["song"], ["leader"], ["high"], ["low"]],
                                  "The tie for first place must split when playback continues")
        let restored = index.refresh(previous + [song], since: earlier)
        ArchitectureCheck.require(restored == [["leader"], ["song"], ["high"], ["low"]],
                                  "Rolling the clock back must restore earlier plays")
        ArchitectureCheck.require(advance(to: 19) == nil,
                                  "Passing the duration of a track with more starts must skip regrouping")
    }
}
