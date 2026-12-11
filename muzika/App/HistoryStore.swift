import Foundation
import Observation

struct ListeningEvent: Codable, Identifiable, Sendable {
    var id = UUID()
    let trackID: String
    let timestamp: Date
    let title: String
    let artist: String
    var seconds: Double
    var started: Bool
}

struct ListeningSummary {
    let count: Int
    let seconds: Double
    let trackCount: Int
    let artistCount: Int
}

struct TrackListening: Identifiable {
    var id: String { track.id }
    let track: AudioTrack
    let count: Int
    let seconds: Double
}

@MainActor
@Observable
final class HistoryStore {
    private(set) var events: [ListeningEvent]
    var continueListening: Bool {
        didSet { defaults.set(continueListening, forKey: Self.continueKey) }
    }
    private static let continueKey = "appearance.continueListening"
    @ObservationIgnored private let defaults: UserDefaults
    private var recentTrackIDs: [AudioTrack.ID]
    private var homeRepeatGroups: HomeRepeatIndex.Groups = []
    private(set) var homeRepeatRefreshDate: Date?
    @ObservationIgnored private var homeRepeat = HomeRepeatIndex()
    @ObservationIgnored private var pendingStart: (id: String, date: Date)?
    @ObservationIgnored private var currentEventIndex: Int?
    @ObservationIgnored private let journal: HistoryJournal
    @ObservationIgnored private var firstChangedEvent: Int?
    @ObservationIgnored private let canSave: Bool
    @ObservationIgnored private var pendingSave: Task<Void, Never>?

    init(file: URL? = nil, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        continueListening = defaults.object(forKey: Self.continueKey) as? Bool ?? true
        let target = file ?? URL.applicationSupportDirectory
            .appending(path: "muzika", directoryHint: .isDirectory)
            .appending(path: "listening.json")
        let journal = HistoryJournal(file: target)
        self.journal = journal
        let loaded = journal.restore()
        events = loaded.events
        canSave = loaded.canSave
        var seen = Set<AudioTrack.ID>()
        recentTrackIDs = loaded.events.reversed().compactMap { event in
            seen.insert(event.trackID).inserted ? event.trackID : nil
        }
        refreshHomeRepeat()
    }

    func started(_ track: AudioTrack) {
        pendingStart = (track.id, .now)
        currentEventIndex = nil
    }

    func listened(_ track: AudioTrack, seconds: Double) {
        guard seconds.isFinite, seconds > 0 else { return }
        refreshHomeRepeat()
        let event: ListeningEvent
        let newOccurrence: Bool
        if let index = currentEventIndex, events[index].trackID == track.id {
            events[index].seconds += seconds
            event = events[index]
            newOccurrence = false
        } else {
            let date = pendingStart?.id == track.id ? pendingStart?.date ?? .now : .now
            event = ListeningEvent(
                trackID: track.id, timestamp: date, title: track.title, artist: track.artist,
                seconds: seconds, started: true
            )
            events.append(event)
            currentEventIndex = events.indices.last
            pendingStart = nil
            newOccurrence = true
            if recentTrackIDs.first != track.id {
                var ids = recentTrackIDs
                ids.removeAll { $0 == track.id }
                ids.insert(track.id, at: 0)
                recentTrackIDs = ids
            }
        }
        let groups = homeRepeat.record(event, newOccurrence: newOccurrence)
        if newOccurrence { updateHomeRefreshDate() }
        if let groups { updateHomeRepeatGroups(groups) }
        if firstChangedEvent == nil { firstChangedEvent = currentEventIndex }
        scheduleSave()
    }

    func recent(in library: [AudioTrack]) -> [AudioTrack] {
        let available = Dictionary(library.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return recentTrackIDs.compactMap { available[$0] }
    }

    func homeSections(in library: [AudioTrack]) -> (recent: [AudioTrack], repeated: [AudioTrack], hasHistory: Bool) {
        let available = Dictionary(library.enumerated().map { ($0.element.id, $0) }, uniquingKeysWith: { first, _ in first })
        let recent = recentTrackIDs.compactMap { available[$0]?.element }
        let repeated = homeRepeatGroups.flatMap { group in
            group.compactMap { available[$0] }.sorted {
                let comparison = $0.element.title.localizedStandardCompare($1.element.title)
                return comparison == .orderedSame ? $0.offset < $1.offset : comparison == .orderedAscending
            }.map(\.element)
        }
        return (recent, repeated, !recentTrackIDs.isEmpty)
    }

    func refreshHomeRepeat(now: Date = .now) {
        let cutoff = Calendar.current.date(byAdding: .day, value: -7, to: now) ?? .distantPast
        guard let groups = homeRepeat.refresh(events, since: cutoff) else { return }
        updateHomeRefreshDate()
        updateHomeRepeatGroups(groups)
    }

    func systemTimeDidChange() {
        refreshHomeRepeat()
        updateHomeRefreshDate()
    }

    func waitForHomeRepeatRefresh(
        now: () -> Date = { .now },
        sleep: (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) async {
        while !Task.isCancelled {
            let current = now()
            refreshHomeRepeat(now: current)
            guard let nextRefresh = homeRepeatRefreshDate else { return }
            let remaining = nextRefresh.timeIntervalSince(current)
            let delay = remaining > 0 ? min(60, remaining + 0.01) : 60
            do {
                try await sleep(.seconds(delay))
            } catch {
                return
            }
        }
    }

    private func updateHomeRefreshDate() {
        let date = homeRepeat.oldest.flatMap { Calendar.current.date(byAdding: .day, value: 7, to: $0) }
        if date != homeRepeatRefreshDate { homeRepeatRefreshDate = date }
    }

    private func updateHomeRepeatGroups(_ groups: HomeRepeatIndex.Groups) {
        if groups != homeRepeatGroups { homeRepeatGroups = groups }
    }

    func rankings(in library: [AudioTrack], since: Date? = nil) -> [TrackListening] {
        let grouped = Dictionary(grouping: events(since: since), by: \.trackID)
        return library.compactMap { track in
            guard let plays = grouped[track.id] else { return nil }
            return TrackListening(
                track: track, count: plays.filter(\.started).count,
                seconds: plays.reduce(0) { $0 + $1.seconds }
            )
        }.sorted {
            if $0.count != $1.count { return $0.count > $1.count }
            if $0.seconds != $1.seconds { return $0.seconds > $1.seconds }
            return $0.track.title.localizedStandardCompare($1.track.title) == .orderedAscending
        }
    }

    func summarize(since: Date? = nil) -> ListeningSummary {
        let plays = events(since: since)
        return ListeningSummary(
            count: plays.filter(\.started).count,
            seconds: plays.reduce(0) { $0 + $1.seconds },
            trackCount: Set(plays.map(\.trackID)).count,
            artistCount: Set(plays.map { $0.artist.folding(options: [.caseInsensitive, .diacriticInsensitive], locale: .current) }).count
        )
    }

    func flush() {
        pendingSave?.cancel()
        pendingSave = nil
        enqueueChanges()
        journal.waitForWrites()
    }

    private func enqueueChanges() {
        guard canSave else { return }
        let updates = firstChangedEvent.map { Array(events[$0...]) } ?? []
        firstChangedEvent = nil
        journal.enqueue(updates)
    }

    private func events(since: Date?) -> [ListeningEvent] {
        guard let since else { return events }
        return events.filter { $0.timestamp >= since }
    }

    private func scheduleSave() {
        guard canSave, pendingSave == nil else { return }
        pendingSave = Task { [weak self] in
            do {
                try await Task.sleep(for: .seconds(10))
                self?.pendingSave = nil
                self?.enqueueChanges()
            } catch {}
        }
    }
}

struct HomeRepeatIndex {
    typealias Groups = [[AudioTrack.ID]]

    private struct Total: Equatable {
        var count = 0
        var seconds = 0.0
    }

    private struct ActivePlay {
        let id: UUID
        let trackID: AudioTrack.ID
        let priorSeconds: Double
        var nextRankSeconds: Double?
    }

    private var cutoff = Date.distantFuture
    private(set) var oldest: Date?
    private var totals: [AudioTrack.ID: Total] = [:]
    private var latest: ActivePlay?

    mutating func refresh(_ events: [ListeningEvent], since date: Date) -> Groups? {
        let expired = oldest.map { $0 < date } ?? false
        let movedEarlier = date < cutoff
        cutoff = date
        guard expired || movedEarlier else { return nil }
        oldest = nil
        latest = nil
        totals.removeAll(keepingCapacity: true)
        for event in events where event.timestamp >= cutoff {
            _ = add(event)
        }
        return rebuildGroups()
    }

    mutating func record(_ event: ListeningEvent, newOccurrence: Bool) -> Groups? {
        guard event.timestamp >= cutoff else { return nil }
        if newOccurrence {
            let total = add(event)
            return total.count > 1 ? rebuildGroups() : nil
        }
        guard let latest, latest.id == event.id, var total = totals[event.trackID] else { return nil }
        let seconds = latest.priorSeconds + event.seconds
        guard seconds > total.seconds else { return nil }
        total.seconds = seconds
        totals[event.trackID] = total
        guard let threshold = latest.nextRankSeconds, seconds >= threshold else { return nil }
        return rebuildGroups()
    }

    private mutating func add(_ event: ListeningEvent) -> Total {
        var total = totals[event.trackID, default: Total()]
        latest = ActivePlay(id: event.id, trackID: event.trackID, priorSeconds: total.seconds)
        total.seconds += event.seconds
        if event.started { total.count += 1 }
        oldest = min(oldest ?? event.timestamp, event.timestamp)
        totals[event.trackID] = total
        return total
    }

    private mutating func rebuildGroups() -> Groups {
        let ranked = totals.filter { $0.value.count > 1 }.sorted {
            if $0.value.count != $1.value.count { return $0.value.count > $1.value.count }
            if $0.value.seconds != $1.value.seconds { return $0.value.seconds > $1.value.seconds }
            return $0.key < $1.key
        }
        if let id = latest?.trackID, let current = totals[id] {
            latest?.nextRankSeconds = ranked.last {
                $0.key != id && $0.value.count == current.count && $0.value.seconds >= current.seconds
            }?.value.seconds
        }
        var result: [[AudioTrack.ID]] = []
        var previous: Total?
        for (id, total) in ranked {
            if previous == total {
                result[result.count - 1].append(id)
            } else {
                result.append([id])
                previous = total
            }
        }
        return result
    }
}
