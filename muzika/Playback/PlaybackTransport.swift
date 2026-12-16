import Foundation

nonisolated enum PlaybackMode: Sendable {
    case realtime, offline
}

nonisolated struct PlaybackSource: Equatable, Sendable {
    let id: UUID
    let url: URL
    let stamp: LibraryFileStamp?
    let lease: SecurityScopeLease?

    func matches(url: URL, stamp: LibraryFileStamp?) -> Bool {
        self.url == url && self.stamp == stamp
    }

    static func == (lhs: Self, rhs: Self) -> Bool {
        lhs.id == rhs.id && lhs.matches(url: rhs.url, stamp: rhs.stamp)
    }
}

@MainActor
protocol PlaybackTransport: AnyObject {
    var source: PlaybackSource? { get }
    var volume: Double { get set }
    var livePosition: Double? { get }
    var isRendering: Bool { get }
    var successor: ((UUID, Set<UUID>) -> PlaybackSource?)? { get set }
    var onTransition: ((UUID) -> Void)? { get set }
    var onAdvance: ((UUID, Double) -> Void)? { get set }
    var onEnd: (() -> Void)? { get set }
    var onError: ((UUID, any Error) -> Void)? { get set }

    func begin(_ source: PlaybackSource, position: Double, play: Bool)
    func play()
    func pause()
    func reset()
    func poll()
    func refreshSuccessor()
    func setSpectrumEnabled(_ enabled: Bool)
    func spectrum() -> [Float]
    func setAudioInfoSpectrumEnabled(_ enabled: Bool)
    func audioInfoSpectrum() -> [Float]
}
