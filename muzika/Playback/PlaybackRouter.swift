@MainActor
final class PlaybackRouter {
    private static let sharedPCMCodecs: Set<String> = [
        "AAC", "AIF", "AIFC", "AIFF", "ALAC", "CAF", "FLAC", "MP3", "PCM", "WAV", "WAVE",
    ]

    let mode: PlaybackMode
    private(set) var transport: (any PlaybackTransport)?
    private var pcm: PCMPlayback? { transport as? PCMPlayback }

    init(mode: PlaybackMode) {
        self.mode = mode
    }

    func prepare(
        for track: AudioTrack, gapless: Bool, spatial: Bool, configure: (any PlaybackTransport) -> Void
    ) throws -> any PlaybackTransport {
        if let transport, accepts(track, gapless: gapless) { return transport }
        let engine: any PlaybackTransport = if usesPCM(for: track, gapless: gapless) {
            try PCMPlayback(mode: mode, spatial: spatial, primesSuccessor: gapless)
        } else {
            QueuePlayback(spatial: spatial)
        }
        configure(engine)
        transport = engine
        return engine
    }

    func accepts(_ track: AudioTrack, gapless: Bool) -> Bool {
        transport != nil && usesPCM(for: track, gapless: gapless) == (pcm != nil)
    }

    func setGapless(_ enabled: Bool) {
        pcm?.setPrimesSuccessor(enabled)
    }

    func renderOffline() throws -> Bool {
        guard mode == .offline, let pcm else { return false }
        pcm.poll()
        guard pcm.readyForOfflineRender else { return false }
        _ = try pcm.render(128)
        return true
    }

    func discardTransport() {
        transport?.reset()
        transport = nil
    }

    private func usesPCM(for track: AudioTrack, gapless: Bool) -> Bool {
        if gapless || mode == .offline { return true }
        guard let channels = track.channels, (1...Int(PCMStreamFormat.channels)).contains(channels),
              let sampleRate = track.sampleRate, sampleRate > 0, sampleRate <= PCMStreamFormat.sampleRate else { return false }
        return Self.sharedPCMCodecs.contains(track.codec)
    }
}
