import Foundation
import Observation

@MainActor
@Observable
final class PlaybackSettings {
    private struct Snapshot: Codable {
        let volume: Double
        let shuffle: Bool
        let repeatMode: RepeatMode
        let locked: Bool
        let preventDuplicates: Bool
        let gapless: Bool?
        let spatialAudio: Bool?
    }

    private static let key = "muzika.playback.settings.v1"
    private let defaults: UserDefaults

    var volume: Double { didSet { save() } }
    var shuffle: Bool { didSet { save() } }
    var repeatMode: RepeatMode { didSet { save() } }
    var queueLocked: Bool { didSet { save() } }
    var preventDuplicates: Bool { didSet { save() } }
    var gapless: Bool { didSet { save() } }
    var spatialAudio: Bool { didSet { save() } }

    init(defaults: UserDefaults) {
        self.defaults = defaults
        let snapshot = defaults.data(forKey: Self.key).flatMap { try? JSONDecoder().decode(Snapshot.self, from: $0) }
        volume = min(1, max(0, snapshot?.volume ?? 1))
        shuffle = snapshot?.shuffle ?? false
        repeatMode = snapshot?.repeatMode ?? .off
        queueLocked = snapshot?.locked ?? false
        preventDuplicates = snapshot?.preventDuplicates ?? false
        gapless = snapshot?.gapless ?? true
        spatialAudio = snapshot?.spatialAudio ?? false
    }

    private func save() {
        let snapshot = Snapshot(
            volume: volume, shuffle: shuffle, repeatMode: repeatMode, locked: queueLocked,
            preventDuplicates: preventDuplicates, gapless: gapless, spatialAudio: spatialAudio
        )
        guard let data = try? JSONEncoder().encode(snapshot) else { return }
        defaults.set(data, forKey: Self.key)
    }
}
