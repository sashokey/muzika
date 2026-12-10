import Foundation
import Observation

@MainActor
@Observable
final class PlaybackTimeLabels {
    private(set) var elapsedSecond = 0
    private(set) var remainingSecond = 0

    func update(position: Double, duration: Double) {
        let elapsed = Self.displayedSecond(position)
        let remaining = Self.displayedSecond(duration - position)
        if elapsedSecond != elapsed { elapsedSecond = elapsed }
        if remainingSecond != remaining { remainingSecond = remaining }
    }

    nonisolated static func displayedSecond(_ seconds: Double) -> Int {
        seconds.isFinite ? Int(min(max(seconds, 0), 360_000)) : 0
    }
}
