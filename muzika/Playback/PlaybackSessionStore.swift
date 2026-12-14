import Foundation

@MainActor
final class PlaybackSessionStore {
    private static let sessionKey = "muzika.playback.session.v1"
    private static let checkpointKey = "muzika.playback.checkpoint.v1"

    private struct Checkpoint: Codable {
        let revision: UUID
        let current: UUID
        let position: Double
        let ended: Bool
    }

    private let defaults: UserDefaults
    private var savedSession: (revision: UUID, entry: UUID, focus: UUID?)?

    init(defaults: UserDefaults) {
        self.defaults = defaults
    }

    func invalidate() {
        savedSession = nil
    }

    func restore(using library: LibraryStore) -> PlaybackQueue.Restoration? {
        guard let data = defaults.data(forKey: Self.sessionKey),
              var session = try? JSONDecoder().decode(PlaybackQueue.Session.self, from: data) else { return nil }
        if let revision = session.revision, let data = defaults.data(forKey: Self.checkpointKey),
           let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: data),
           checkpoint.revision == revision, session.entries.contains(where: { $0.id == checkpoint.current }) {
            session.current = checkpoint.current
            session.position = checkpoint.position
            session.ended = checkpoint.ended
        }
        var tracks: [String: AudioTrack] = [:]
        for id in Set(session.entries.map(\.trackID)) {
            if let track = library.track(id: id), !track.isTemporary { tracks[id] = track }
        }
        return PlaybackQueue.restore(session, using: tracks)
    }

    func save(_ queue: PlaybackQueue, currentEntryID: UUID?, ended: Bool, position: () -> Double) {
        guard let currentEntryID else { return }
        if var savedSession {
            if savedSession.entry != currentEntryID {
                savedSession.entry = currentEntryID
                savedSession.focus = queue.savedFocus(for: currentEntryID)
                self.savedSession = savedSession
            }
            guard let focus = savedSession.focus else { return }
            let checkpoint = Checkpoint(
                revision: savedSession.revision, current: focus,
                position: focus == currentEntryID ? position() : 0,
                ended: focus == currentEntryID && ended
            )
            if let data = try? JSONEncoder().encode(checkpoint) {
                defaults.set(data, forKey: Self.checkpointKey)
            }
            return
        }

        let revision = UUID()
        guard var session = queue.session(current: currentEntryID, position: position, ended: ended) else {
            clear()
            savedSession = (revision, currentEntryID, nil)
            return
        }
        session.revision = revision
        guard let data = try? JSONEncoder().encode(session) else { return }
        defaults.set(data, forKey: Self.sessionKey)
        defaults.set(nil, forKey: Self.checkpointKey)
        savedSession = (revision, currentEntryID, session.current)
    }

    func clear() {
        defaults.set(nil, forKey: Self.sessionKey)
        defaults.set(nil, forKey: Self.checkpointKey)
        savedSession = nil
    }
}
