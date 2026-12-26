struct PlaybackOccurrence {
    enum Load {
        case new, resume, ended
    }

    private enum Phase {
        case waiting, started, ended
    }

    private var phase = Phase.waiting
    private var pendingSeconds = 0.0

    var hasEnded: Bool { phase == .ended }

    mutating func prepare(_ load: Load) {
        if load == .resume, phase == .started { return }
        phase = load == .ended ? .ended : .waiting
    }

    mutating func advance(by seconds: Double) -> (started: Bool, listened: Double?) {
        let started = phase == .waiting
        phase = .started
        pendingSeconds += seconds
        return (started, pendingSeconds >= 1 ? flush() : nil)
    }

    mutating func flush() -> Double? {
        guard pendingSeconds > 0 else { return nil }
        defer { pendingSeconds = 0 }
        return pendingSeconds
    }
}
