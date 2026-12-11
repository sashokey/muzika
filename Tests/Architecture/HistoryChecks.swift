import Foundation

@MainActor
enum HistoryChecks {
    static func run(_ root: URL) async throws {
        try checkUnreadableLegacy(root)
        checkRepeatRanking()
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
