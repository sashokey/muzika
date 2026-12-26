import Foundation

nonisolated struct QueueEntry: Identifiable, Hashable, Sendable {
    let id: UUID
    let track: AudioTrack

    init(id: UUID = UUID(), track: AudioTrack) {
        self.id = id
        self.track = track
    }
}

nonisolated enum RepeatMode: String, Codable, Sendable {
    case off, all, one
}

nonisolated struct PlaybackQueue {
    struct SavedEntry: Codable {
        let id: UUID
        let trackID: String
    }

    struct Session: Codable {
        let entries: [SavedEntry]
        let originalOrder: [UUID]
        var current: UUID
        var position: Double
        var ended: Bool?
        var revision: UUID? = nil
    }

    struct Restoration {
        let queue: PlaybackQueue
        let entry: QueueEntry
        let position: Double
        let ended: Bool
    }

    private(set) var entries: [QueueEntry] = []
    private var originalOrder: [UUID] = []

    func index(of id: UUID?) -> Int? {
        guard let id else { return nil }
        return entries.firstIndex { $0.id == id }
    }

    static func makeEntries(_ tracks: [AudioTrack], preventDuplicates: Bool) -> [QueueEntry] {
        makeEntries(tracks, excluding: [], preventDuplicates: preventDuplicates)
    }

    func makeAdditions(_ tracks: [AudioTrack], preventDuplicates: Bool) -> [QueueEntry] {
        let existing = preventDuplicates ? Set(entries.map(\.track.id)) : []
        return Self.makeEntries(tracks, excluding: existing, preventDuplicates: preventDuplicates)
    }

    private static func makeEntries(
        _ tracks: [AudioTrack], excluding existing: Set<AudioTrack.ID>, preventDuplicates: Bool
    ) -> [QueueEntry] {
        var seen = existing
        return tracks.compactMap { track in
            guard !preventDuplicates || seen.insert(track.id).inserted else { return nil }
            return QueueEntry(track: track)
        }
    }

    mutating func replace(
        with entries: [QueueEntry], startingAt startID: AudioTrack.ID?, shuffled: Bool
    ) -> QueueEntry? {
        originalOrder = entries.map(\.id)
        let start = startID.flatMap { id in entries.first { $0.track.id == id } }
        if shuffled, let start {
            self.entries = [start] + entries.filter { $0.id != start.id }.shuffled()
        } else {
            self.entries = shuffled ? entries.shuffled() : entries
        }
        return start ?? self.entries.first
    }

    mutating func insert(_ additions: [QueueEntry], nextTo current: UUID?) {
        let target = index(of: current).map { $0 + 1 } ?? 0
        let originalTarget = current.flatMap { originalOrder.firstIndex(of: $0) }.map { $0 + 1 } ?? 0
        entries.insert(contentsOf: additions, at: target)
        originalOrder.insert(contentsOf: additions.map(\.id), at: originalTarget)
    }

    mutating func append(_ additions: [QueueEntry]) {
        entries.append(contentsOf: additions)
        originalOrder.append(contentsOf: additions.map(\.id))
    }

    mutating func remove(at index: Int) {
        let id = entries.remove(at: index).id
        originalOrder.removeAll { $0 == id }
    }

    mutating func move(from indexes: IndexSet, to destination: Int) {
        let moved = indexes.map { entries[$0] }
        let target = destination - indexes.filter { $0 < destination }.count
        for index in indexes.reversed() { entries.remove(at: index) }
        entries.insert(contentsOf: moved, at: target)
        originalOrder = entries.map(\.id)
    }

    mutating func retain(_ available: [QueueEntry], byID: [UUID: QueueEntry]) {
        entries = available
        originalOrder.removeAll { byID[$0] == nil }
    }

    mutating func reorderUpcoming(after current: UUID?, shuffled: Bool) {
        let split = index(of: current).map { $0 + 1 } ?? 0
        let prefix = Array(entries.prefix(split))
        let upcoming = Array(entries.dropFirst(split))
        if shuffled {
            entries = prefix + upcoming.shuffled()
        } else {
            let ranks = Dictionary(uniqueKeysWithValues: originalOrder.enumerated().map { ($1, $0) })
            entries = prefix + upcoming.sorted {
                (ranks[$0.id] ?? Int.max) < (ranks[$1.id] ?? Int.max)
            }
        }
    }

    func successor<Source>(
        after id: UUID, repeatMode: RepeatMode, excluding failures: Set<UUID> = [], resolve: (QueueEntry) -> Source?
    ) -> Source? {
        guard let index = index(of: id) else { return nil }
        if repeatMode == .one, !failures.contains(id) {
            return resolve(entries[index])
        }
        let next = repeatMode == .all ? Direction.wrappingForward : .forward
        return playable(from: index + 1, direction: next, excluding: failures, resolve: resolve)
    }

    enum Direction {
        case forward, wrappingForward, backward
    }

    func playable<Source>(
        from start: Int, direction: Direction, excluding failures: Set<UUID> = [], resolve: (QueueEntry) -> Source?
    ) -> Source? {
        var unavailable = Set<AudioTrack.ID>()
        var index = start
        for _ in entries.indices {
            if direction == .wrappingForward && index == entries.count { index = 0 }
            guard entries.indices.contains(index) else { break }
            let entry = entries[index]
            index += direction == .backward ? -1 : 1
            guard !failures.contains(entry.id), !unavailable.contains(entry.track.id) else { continue }
            if let source = resolve(entry) { return source }
            unavailable.insert(entry.track.id)
        }
        return nil
    }

    func session(current: UUID, position: () -> Double, ended: Bool) -> Session? {
        let saved = entries.filter { !$0.track.isTemporary }
        guard let focus = savedFocus(for: current) else { return nil }
        let ids = Set(saved.map(\.id))
        return Session(
            entries: saved.map { SavedEntry(id: $0.id, trackID: $0.track.id) },
            originalOrder: originalOrder.filter { ids.contains($0) },
            current: focus,
            position: focus == current ? position() : 0,
            ended: focus == current && ended
        )
    }

    func savedFocus(for current: UUID) -> UUID? {
        entries.suffix(from: index(of: current) ?? 0).first { !$0.track.isTemporary }?.id
            ?? entries.first { !$0.track.isTemporary }?.id
    }

    static func restore(_ session: Session, using tracks: [AudioTrack.ID: AudioTrack]) -> Restoration? {
        let ids = Set(session.entries.lazy.map(\.id))
        guard ids.count == session.entries.count, session.originalOrder.count == ids.count,
              Set(session.originalOrder) == ids else { return nil }
        let entries: [QueueEntry] = session.entries.compactMap { saved in
            guard let track = tracks[saved.trackID] else { return nil }
            return QueueEntry(id: saved.id, track: track)
        }
        let byID = Dictionary(uniqueKeysWithValues: entries.map { ($0.id, $0) })
        let savedIndex = session.entries.firstIndex { $0.id == session.current } ?? 0
        let following = session.entries.dropFirst(savedIndex + 1).lazy.compactMap { byID[$0.id] }.first
        guard let entry = byID[session.current] ?? following ?? entries.first else { return nil }
        var queue = PlaybackQueue()
        queue.entries = entries
        queue.originalOrder = session.originalOrder.filter { byID[$0] != nil }
        let restoresSameItem = entry.id == session.current
        return Restoration(
            queue: queue, entry: entry, position: restoresSameItem ? session.position : 0,
            ended: restoresSameItem && session.ended == true
        )
    }
}
