enum PlaybackScenario: String, CaseIterable {
    case transport
    case formats
    case primedSubmission
    case primedTails
    case primedRepeat
    case primedQueue
    case drainedSubmission
    case drainedTails
    case drainedRepeat
    case drainedQueue
    case handoff
    case finalBuffer = "final PCM buffer acknowledged before stop"
    case pauseFinal = "pause during final PCM buffer"
    case offline = "offline PCM reaches EOF without a device callback"
    case reconnected = "reconnected successor"
    case disconnected = "unavailable paused source"
    case mixed = "mixed-route failures"
    case boundaryRoute = "route at primed boundary"
    case interrupted = "interrupted output completion"
    case pausedHandoff = "pause during unprimed handoff"
    case removal = "removal at unprimed boundary"

    static var boundaries: [Self] {
        Array(allCases.drop(while: { $0 != .finalBuffer }))
    }

    static func isComplete(_ completed: [Self]) -> Bool {
        completed == allCases
    }
}

struct PlaybackFormatCase: Hashable {
    let id: String
    let spatial: Bool
    let gapless: Bool

    static func required(excerpt: AudioTrack, formats: [AudioTrack]) -> Set<Self> {
        var required = Set<Self>()
        for audio in [excerpt] + formats {
            for gapless in [true, false] {
                required.insert(Self(id: audio.id, spatial: false, gapless: gapless))
                if audio.id == excerpt.id || (audio.channels ?? 0) > 2 {
                    required.insert(Self(id: audio.id, spatial: true, gapless: gapless))
                }
            }
        }
        return required
    }
}
