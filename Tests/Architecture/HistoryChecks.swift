import Foundation
import SQLite3
import Observation
import Synchronization

@MainActor
enum HistoryChecks {
    static func run(_ root: URL) async throws {
        try checkUnreadableLegacy(root)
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

    private static func checkBusyJournal(_ root: URL) async throws {
        let file = root.appending(path: "busy.json")
        let old = ArchitectureCheck.track("old")
        let new = ArchitectureCheck.track("new")
        let initial = HistoryStore(file: file, defaults: MemoryDefaults())
        initial.listened(old, seconds: 3)
        initial.flush()
        var db: OpaquePointer?
        guard sqlite3_open(file.appendingPathExtension("sqlite").path, &db) == SQLITE_OK else {
            throw CocoaError(.fileReadUnknown)
        }
        defer { sqlite3_close(db) }
        ArchitectureCheck.require(sqlite3_exec(db, "BEGIN EXCLUSIVE", nil, nil, nil) == SQLITE_OK,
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
        ArchitectureCheck.require(sqlite3_exec(db, "COMMIT", nil, nil, nil) == SQLITE_OK,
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
