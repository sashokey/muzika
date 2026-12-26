import Foundation

nonisolated struct TrackIdentity: Sendable {
    private(set) var aliases: [String: AudioTrack.ID]
    private let reserved: Set<AudioTrack.ID>

    init(remembering aliases: [String: AudioTrack.ID], locations: [String: IndexedAudioFile]) {
        let moved = locations.filter { $0.key != $0.value.track.id }
        let current = Set(moved.values.map(\.track.id))
        var paths = aliases.filter { path, id in
            locations[path] == nil && !current.contains(id) && locations[id]?.track.id != id
        }
        for (path, file) in moved { paths[path] = file.track.id }
        self.aliases = paths
        reserved = Set(paths.values)
    }

    func id(for path: String) -> AudioTrack.ID {
        if let id = aliases[path] { return id }
        var candidate = path
        while reserved.contains(candidate) { candidate = "file:" + candidate }
        return candidate
    }
}
