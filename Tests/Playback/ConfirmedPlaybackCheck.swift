import AVFAudio
import Foundation

private extension PlaybackController {
    var confirmedUsesPCM: Bool { testTransport is PCMPlayback }

    func confirmedInterruptOutput() -> (before: Double, after: Double)? {
        (testTransport as? PCMPlayback)?.confirmedInterruptOutput()
    }
}

@MainActor
enum ConfirmedPlaybackTrace {
    struct Submission {
        let id: UUID
        let start: Int64
        let end: Int64
        let renderFrame: Int64
        let outputStart: Int64
        let firstSample: Float
        let lastSample: Float
        let completedFrame: Int64?
    }

    private(set) static var submissions: [Submission] = []
    private(set) static var finalFrames: [UUID: Int64] = [:]
    private(set) static var completedFrame: Int64?
    static var heldSourceID: UUID?
    static private(set) var waitingForSource: UUID?
    static var successorClockID: UUID?
    static var finalClockID: UUID?
    static var onSuccessorStart: ((UUID) -> Void)?

    static func renderedFrame(current: UUID?, successor: UUID?, boundary: Int64?) -> Int64? {
        if let successor, successor == successorClockID { return boundary }
        if let current, current == finalClockID { return finalFrames[current] }
        return nil
    }

    static func waitIfHeld(_ id: UUID) async {
        guard heldSourceID == id else { return }
        waitingForSource = id
        defer { waitingForSource = nil }
        while heldSourceID == id, !Task.isCancelled {
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    static func reset() {
        submissions.removeAll()
        finalFrames.removeAll()
        completedFrame = nil
    }

    static func submit(_ id: UUID, start: Int64, buffer: AVAudioPCMBuffer, renderFrame: Int64, outputStart: Int64) {
        let frames = Int(buffer.frameLength)
        guard frames > 0, case let .float(samples) = unsafe buffer.channelData(0), samples.count >= frames else { return }
        submissions.append(Submission(
            id: id, start: start, end: start + Int64(frames), renderFrame: renderFrame, outputStart: outputStart,
            firstSample: samples[0], lastSample: samples[frames - 1], completedFrame: completedFrame))
    }

    static func final(_ id: UUID, frame: Int64) { finalFrames[id] = frame }

    static func completed(_ frame: Int64) {
        completedFrame = max(completedFrame ?? frame, frame)
    }
}

@main
@MainActor
private enum ConfirmedPlaybackCheck {
    struct Failure: LocalizedError {
        let message: String
        var errorDescription: String? { message }
    }

    struct Verified {
        let scenario: PlaybackScenario

        @MainActor
        init(_ scenario: PlaybackScenario, _ condition: Bool, _ message: String) throws {
            try require(condition, message)
            self.scenario = scenario
        }
    }

    final class Defaults: UserDefaults {
        private var values: [String: Data] = [:]

        override func object(forKey key: String) -> Any? { values[key] }
        override func data(forKey key: String) -> Data? { values[key] }
        override func set(_ value: Any?, forKey key: String) {
            guard value == nil || value is Data else { fatalError("Expected encoded playback settings") }
            values[key] = value as? Data
        }
    }

    @MainActor
    final class Fixture {
        let playback: PlaybackController
        let history: HistoryStore
        private(set) var starts: [UUID] = []

        init(directory: URL, gapless: Bool? = nil, spatial: Bool = false) throws {
            let defaults = Defaults()
            let oldSettings = """
            {"volume":0,"shuffle":false,"repeatMode":"off","locked":false,"preventDuplicates":false}
            """
            defaults.set(Data(oldSettings.utf8), forKey: "muzika.playback.settings.v1")
            let library = LibraryStore(storageURL: directory.appending(path: "library.json"))
            history = HistoryStore(file: directory.appending(path: "history.json"), defaults: defaults)
            playback = PlaybackController(library: library, defaults: defaults)
            try require(playback.gapless && !playback.spatialAudio && playback.volume == 0,
                        "Legacy v1 settings changed defaults or output volume")
            if let gapless { playback.gapless = gapless }
            playback.spatialAudio = spatial
            playback.onTrackStarted = { [weak self] track in
                guard let self, let id = playback.currentEntryID else { return }
                starts.append(id)
                history.started(track)
            }
            playback.onListen = { [weak history] track, seconds in history?.listened(track, seconds: seconds) }
        }
    }

    static func main() async {
        do {
            let args = CommandLine.arguments
            try require(args.count == 5, "Expected two playback fixtures, a report directory and a state directory")
            let completed = try await run(
                fullURL: URL(filePath: args[1]), excerptURL: URL(filePath: args[2]),
                report: URL(filePath: args[3]), state: URL(filePath: args[4])
            )
            try require(PlaybackScenario.isComplete(completed.map(\.scenario)), "Incomplete playback run")
            if let folder = ProcessInfo.processInfo.environment["MUZIKA_TEST_RUN"] {
                let run = URL(filePath: folder, directoryHint: .isDirectory)
                try Data(run.lastPathComponent.utf8).write(to: run.appending(path: "Playback"), options: .withoutOverwriting)
            }
            print("Confirmed playback checks passed")
        } catch {
            FileHandle.standardError.write(Data("FAIL: \(error.localizedDescription)\n".utf8))
            exit(1)
        }
    }

    static func run(fullURL: URL, excerptURL: URL, report: URL, state: URL) async throws -> [Verified] {
        let full = try track(fullURL)
        let excerpt = try track(excerptURL)
        try require((1...4).contains(excerpt.duration), "The boundary clip must last 1–4 seconds")
        let formats = try loadFormats(in: report)
        let corruptURL = state.appending(path: "unreadable-audio.flac")
        try Data("Not an audio file".utf8).write(to: corruptURL, options: .withoutOverwriting)
        let corrupt = makeTrack(corruptURL, duration: 2, sampleRate: 44_100, channels: 2)
        var completed = [Verified]()
        completed.append(try await gaplessPolicyUsesOnePCMTransport(full, state: state))
        let expected = PlaybackFormatCase.required(excerpt: excerpt, formats: formats.tracks)
        let rendered = try await verifyFormats(excerpt, formats: formats.tracks, state: state)
        completed.append(try Verified(.formats, rendered == expected, "Incomplete playback format combinations"))
        for gapless in [true, false] {
            completed.append(try await successorIsSubmittedAfterDrainWhenDisabled(
                excerpt, full: full, gapless: gapless, state: state
            ))
            completed.append(try await shortAndEmptyTailAdvanceOnce(excerpt, full: full, gapless: gapless, state: state))
            completed.append(try await repeatOffStopsAtFinalEOF(excerpt, gapless: gapless, state: state))
            completed.append(try await queuedSuccessorChangesHonorTheCurrentQueue(
                excerpt, full: full, corrupt: corrupt, gapless: gapless, state: state
            ))
        }
        completed.append(try await compatibilityHandoff(excerpt, highRate: formats.highRate, state: state))
        completed += try await reviewPlaybackBoundaries(
            excerpt, full: full, corrupt: corrupt, highRate: formats.highRate, state: state
        )
        return completed
    }

    static func gaplessPolicyUsesOnePCMTransport(_ full: AudioTrack, state: URL) async throws -> Verified {
        var modes = [Bool]()
        for gapless in [true, false] {
            let fixture = try makeFixture(in: state, gapless: gapless)
            let playback = fixture.playback
            defer { playback.dismiss() }
            playback.play(full, in: [full])
            try require(playback.confirmedUsesPCM, "Gapless \(gapless): realtime stereo playback did not use PCM")
            try await wait("rendering a muted real-time FLAC") { playback.isRendering && playback.livePosition > 0.08 }
            let occurrence = playback.currentEntryID
            playback.togglePlayback()
            let paused = playback.livePosition
            try await Task.sleep(for: .milliseconds(80))
            try require(!playback.isRendering && playback.livePosition == paused, "Paused playhead moved")
            playback.seek(to: 8.24)
            try require(abs(playback.livePosition - 8.24) < 0.002, "Paused seek did not take effect")
            playback.togglePlayback()
            try await wait("resuming from the seek") { playback.livePosition > 8.32 }
            try require(playback.currentEntryID == occurrence && fixture.starts.count == 1, "Seek duplicated track start")
            modes.append(playback.gapless)
        }
        return try Verified(.transport, modes == [true, false], "Missing gapless transport mode")
    }

    static func successorIsSubmittedAfterDrainWhenDisabled(_ excerpt: AudioTrack, full: AudioTrack,
                                                            gapless: Bool, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: gapless)
        let playback = fixture.playback
        defer { playback.dismiss() }
        ConfirmedPlaybackTrace.reset()
        playback.play(excerpt, in: [excerpt, full])
        let first = playback.queue[0].id
        let next = playback.queue[1].id
        try await wait("first successor submission, Gapless \(gapless)") {
            ConfirmedPlaybackTrace.submissions.contains { $0.id == next }
        }
        guard let submission = ConfirmedPlaybackTrace.submissions.first(where: { $0.id == next }),
              let final = ConfirmedPlaybackTrace.finalFrames[first],
              let last = ConfirmedPlaybackTrace.submissions.last(where: { $0.id == first }) else {
            throw Failure(message: "The boundary trace lacked first or last frames")
        }
        try require(last.end == final && last.lastSample.isFinite && submission.firstSample.isFinite,
                    "Submitted samples did not reach the reported final frame")
        if gapless {
            try require(submission.start == final && submission.renderFrame < final,
                        "Gapless successor was not submitted contiguously before the drain")
        } else {
            try require(submission.start == final && submission.outputStart == final && (submission.completedFrame ?? -1) >= final,
                        "Unprimed successor was submitted before audible completion or without a new timeline")
        }
        try await wait("first presented successor frames") { fixture.starts.last == next }
        try require(fixture.starts == [first, next], "Boundary repeated or missed an occurrence start")
        playback.flush()
        let verified = try Verified(gapless ? .primedSubmission : .drainedSubmission,
                                    fixture.history.events.filter(\.started).count == 2,
                                    "Boundary repeated or missed a history start")
        print("Gapless \(gapless): last frame \(final - 1), successor starts \(submission.start), prior completion \(submission.completedFrame ?? -1)")
        return verified
    }

    static func shortAndEmptyTailAdvanceOnce(_ excerpt: AudioTrack, full: AudioTrack,
                                               gapless: Bool, state: URL) async throws -> Verified {
        var tails = [Double]()
        for tail in [0.12, 0] {
            let fixture = try makeFixture(in: state, gapless: gapless)
            let playback = fixture.playback
            defer { playback.dismiss() }
            playback.play(excerpt, in: [excerpt, full])
            let first = playback.queue[0].id
            let next = playback.queue[1].id
            playback.seek(to: excerpt.duration - tail)
            try await wait("advancing from a \(tail) second tail, Gapless \(gapless)") { fixture.starts.last == next }
            try require(fixture.starts == (tail > 0 ? [first, next] : [next]), "Short or empty tail counted incorrectly")
            tails.append(tail)
        }
        return try Verified(gapless ? .primedTails : .drainedTails, tails == [0.12, 0], "Missing playback tail")
    }

    static func repeatOffStopsAtFinalEOF(_ excerpt: AudioTrack, gapless: Bool, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: gapless)
        let playback = fixture.playback
        defer { playback.dismiss() }
        ConfirmedPlaybackTrace.reset()
        playback.play(excerpt, in: [excerpt])
        playback.seek(to: excerpt.duration - 0.12)
        try await wait("Repeat Off at the final EOF") { !playback.playing }
        try requireFinalBufferPlayed(for: playback.queue[0].id)
        try require(!playback.isRendering && abs(playback.livePosition - excerpt.duration) < 0.03
                    && fixture.starts.count == 1 && playback.playbackError == nil,
                    "Repeat Off did not settle at the final EOF")

        var modes = [RepeatMode]()
        for repeatMode in [RepeatMode.one, .all] {
            playback.repeatMode = repeatMode
            playback.play(excerpt, in: [excerpt])
            let occurrence = playback.currentEntryID
            playback.seek(to: excerpt.duration - 0.12)
            try await wait("Repeat \(repeatMode) restarted the occurrence") {
                fixture.starts.filter { $0 == occurrence }.count == 2
            }
            try require(playback.playing && playback.currentEntryID == occurrence, "Repeat changed the occurrence ID")
            modes.append(repeatMode)
        }
        return try Verified(gapless ? .primedRepeat : .drainedRepeat, modes == [.one, .all], "Missing repeat mode")
    }

    static func queuedSuccessorChangesHonorTheCurrentQueue(_ excerpt: AudioTrack, full: AudioTrack,
                                                            corrupt: AudioTrack, gapless: Bool, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: gapless)
        let playback = fixture.playback
        defer { playback.dismiss() }
        ConfirmedPlaybackTrace.reset()
        playback.play(excerpt, in: [excerpt, full, corrupt, full])
        let first = playback.queue[0].id
        let retired = playback.queue[1].id
        let expected = playback.queue[3].id
        if gapless {
            try await wait("priming the subsequently retired successor") {
                ConfirmedPlaybackTrace.submissions.contains { $0.id == retired }
            }
            playback.gapless = false
        } else {
            try await wait("beginning the current occurrence") { fixture.starts.first == first }
        }
        playback.move(from: IndexSet(integer: 2), to: 1)
        playback.remove(playback.queue[2])
        playback.seek(to: excerpt.duration - 0.12)
        try await wait("skipping the corrupt successor and playing the current queue") { fixture.starts.last == expected }
        return try Verified(gapless ? .primedQueue : .drainedQueue,
                            fixture.starts == [first, expected] && playback.currentEntryID == expected,
                            "A stale or failed successor produced a track start")
    }

    static func reviewPlaybackBoundaries(_ excerpt: AudioTrack, full: AudioTrack, corrupt: AudioTrack,
                                         highRate: AudioTrack, state: URL) async throws -> [Verified] {
        let checks: [(PlaybackScenario, () async throws -> Verified)] = [
            (.finalBuffer, {
                try await verifyFinalBufferCompletion(excerpt, state: state, pause: false)
            }),
            (.pauseFinal, {
                try await verifyFinalBufferCompletion(excerpt, state: state, pause: true)
            }),
            (.offline, {
                try await verifyOfflineCompletion(excerpt, state: state)
            }),
            (.reconnected, {
                try await verifyAvailabilityChange(excerpt, full: full, state: state, paused: false)
            }),
            (.disconnected, {
                try await verifyAvailabilityChange(excerpt, full: full, state: state, paused: true)
            }),
            (.mixed, {
                try await verifyMixedRouteFailuresStop(corrupt, state: state)
            }),
            (.boundaryRoute, {
                try await verifyGaplessToggleAtBoundary(excerpt, highRate: highRate, state: state)
            }),
            (.interrupted, {
                try await verifyInterruptedCompletion(full, state: state)
            }),
            (.pausedHandoff, {
                try await verifyPausedHandoffResumes(excerpt, full: full, state: state)
            }),
            (.removal, {
                try await verifyRemovalAtBoundary(excerpt, full: full, state: state)
            }),
        ]
        try require(checks.map(\.0) == PlaybackScenario.boundaries, "Incomplete playback boundary plan")
        var completed = [Verified]()
        var failures: [String] = []
        for (scenario, check) in checks {
            do {
                let result = try await check()
                try require(result.scenario == scenario, "Unexpected handler: \(result.scenario.rawValue)")
                completed.append(result)
                print("PASS: \(scenario.rawValue)")
            } catch {
                failures.append("\(scenario.rawValue): \(error.localizedDescription)")
            }
        }
        if !failures.isEmpty { throw Failure(message: failures.joined(separator: "\n")) }
        return completed
    }

    static func verifyAvailabilityChange(_ excerpt: AudioTrack, full: AudioTrack,
                                         state: URL, paused: Bool) async throws -> Verified {
        let directory = state.appending(path: UUID().uuidString, directoryHint: .isDirectory)
        let folder = directory.appending(path: "external", directoryHint: .isDirectory)
        let file = folder.appending(path: "song.flac")
        let manager = FileManager.default
        try manager.createDirectory(at: directory, withIntermediateDirectories: true)
        let external = makeTrack(file, duration: full.duration, sampleRate: 44_100, channels: 2)
        let order = paused ? [external] : [excerpt, external, full]
        try LibraryIndexFile.write(.init(
            version: 1, sources: [LibrarySource(url: folder), LibrarySource(url: excerpt.url.deletingLastPathComponent())],
            files: order.map { IndexedAudioFile(track: $0, stamp: nil) }, lastCompletedScan: .now, issues: []
        ), to: directory.appending(path: "library.json"))
        let fixture = try Fixture(directory: directory, gapless: true)
        let playback = fixture.playback
        defer { playback.dismiss() }
        ConfirmedPlaybackTrace.reset()
        if paused {
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try manager.copyItem(at: full.url, to: file)
            playback.play(external, in: order)
            try await wait("starting the previously disconnected source") { playback.livePosition > 0.1 }
            playback.togglePlayback()
            let position = playback.position
            try manager.moveItem(at: folder, to: directory.appending(path: "unmounted"))
            playback.reconcileLibrary()
            return try Verified(.disconnected, playback.testTransport?.livePosition == nil && playback.position == position,
                                "A paused source kept the unavailable transport or lost its resume position")
        } else {
            playback.play(excerpt, in: order)
            let expected = playback.queue[1].id
            let primed = playback.queue[2].id
            try await wait("priming past the offline occurrence") {
                ConfirmedPlaybackTrace.submissions.contains { $0.id == primed }
            }
            try manager.createDirectory(at: folder, withIntermediateDirectories: false)
            try manager.copyItem(at: full.url, to: file)
            playback.reconcileLibrary()
            try await wait("playing the next available track") { fixture.starts.count >= 2 }
            return try Verified(.reconnected, fixture.starts[1] == expected, "The reconnected track was skipped after reconciliation")
        }
    }

    static func verifyFinalBufferCompletion(_ excerpt: AudioTrack, state: URL, pause: Bool) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: true)
        let playback = fixture.playback
        defer {
            ConfirmedPlaybackTrace.finalClockID = nil
            playback.dismiss()
        }
        ConfirmedPlaybackTrace.reset()
        playback.play(excerpt, in: [excerpt])
        let entry = playback.queue[0].id
        ConfirmedPlaybackTrace.finalClockID = entry
        try await wait("scheduling the final PCM buffer") { ConfirmedPlaybackTrace.finalFrames[entry] != nil }
        if pause {
            try require(playback.playing, "Playback stopped before pause during the final buffer")
            playback.togglePlayback()
            try require(!playback.isRendering && !playback.playing, "The final buffer did not pause")
            playback.togglePlayback()
            try require(playback.playing && playback.isRendering, "The final buffer did not resume")
        }
        try await wait("stopping after the last buffer") { !playback.playing }
        try requireFinalBufferPlayed(for: entry)
        return try Verified(pause ? .pauseFinal : .finalBuffer, fixture.starts == [entry] && playback.playbackError == nil, "The final buffer restarted playback")
    }

    static func requireFinalBufferPlayed(for entry: UUID) throws {
        guard let final = ConfirmedPlaybackTrace.finalFrames[entry], final > 0 else {
            throw Failure(message: "The final PCM buffer was never scheduled")
        }
        let completed = ConfirmedPlaybackTrace.completedFrame ?? 0
        try require(completed == final, "Stopped with \(completed) of \(final) frames acknowledged")
    }

    static func verifyOfflineCompletion(_ excerpt: AudioTrack, state: URL) async throws -> Verified {
        let library = LibraryStore(storageURL: state.appending(path: "offline-library.json"))
        let playback = PlaybackController(library: library, defaults: Defaults(), mode: .offline)
        defer { playback.dismiss() }
        playback.volume = 0
        playback.play(excerpt, in: [excerpt])
        let deadline = ContinuousClock.now + .seconds(6)
        while playback.playing {
            try require(ContinuousClock.now < deadline, "Offline playback waited for device output")
            if try !playback.renderOffline() { await Task.yield() }
        }
        return try Verified(.offline, playback.playbackError == nil && abs(playback.livePosition - excerpt.duration) < 0.001,
                            "Offline playback did not reach the final frame")
    }

    static func verifyMixedRouteFailuresStop(_ corrupt: AudioTrack, state: URL) async throws -> Verified {
        let otherURL = state.appending(path: "unreadable-high-rate.flac")
        try Data("Not a high-rate audio file".utf8).write(to: otherURL, options: .withoutOverwriting)
        let other = makeTrack(otherURL, duration: 2, sampleRate: 96_000, channels: 2)
        let fixture = try makeFixture(in: state, gapless: false)
        let playback = fixture.playback
        defer { playback.dismiss() }
        playback.repeatMode = .all
        playback.play(corrupt, in: [corrupt, other])
        try require(playback.playing && playback.confirmedUsesPCM && playback.current?.id == corrupt.id,
                    "The first corrupt file did not start on the PCM route")
        try await wait("stopping after both incompatible-route files failed") { !playback.playing }
        try require(playback.current?.id == other.id && playback.testTransport is QueuePlayback && playback.playbackError != nil,
                    "The second corrupt file did not fail on the native route")
        return try Verified(.mixed, fixture.starts.isEmpty, "A corrupt file produced a track start")
    }

    static func verifyGaplessToggleAtBoundary(_ excerpt: AudioTrack, highRate: AudioTrack, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: true)
        let playback = fixture.playback
        defer {
            ConfirmedPlaybackTrace.successorClockID = nil
            playback.dismiss()
        }
        ConfirmedPlaybackTrace.reset()
        playback.play(excerpt, in: [excerpt, highRate])
        let successor = playback.queue[1].id
        try await wait("priming a high-rate successor") {
            ConfirmedPlaybackTrace.submissions.contains { $0.id == successor }
        }
        ConfirmedPlaybackTrace.successorClockID = successor
        playback.gapless = false
        ConfirmedPlaybackTrace.successorClockID = nil
        let route = try Verified(.boundaryRoute, playback.currentEntryID == successor && !playback.confirmedUsesPCM,
                                 "The newly current high-rate track missed the native route")
        try await wait("rendering after the boundary route switch") { playback.isRendering }
        return route
    }

    static func verifyInterruptedCompletion(_ full: AudioTrack, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: false)
        let playback = fixture.playback
        defer { playback.dismiss() }
        playback.play(full, in: [full])
        try await wait("advancing before an output interruption") { playback.isRendering && playback.livePosition > 0.1 }
        guard let positions = playback.confirmedInterruptOutput() else {
            throw Failure(message: "The output engine was unavailable for interruption")
        }
        try require(positions.after <= positions.before + 0.04, "Discarded scheduled frames advanced the playhead")
        try await wait("recovering the audio engine") { playback.isRendering && playback.livePosition > positions.before + 0.05 }
        return try Verified(.interrupted, fixture.starts.count == 1, "An output restart duplicated track history")
    }

    static func verifyPausedHandoffResumes(_ excerpt: AudioTrack, full: AudioTrack, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: false)
        let playback = fixture.playback
        defer {
            ConfirmedPlaybackTrace.heldSourceID = nil
            playback.dismiss()
        }
        playback.play(excerpt, in: [excerpt, full])
        let order = playback.queue.map(\.id)
        ConfirmedPlaybackTrace.heldSourceID = order[1]
        playback.seek(to: excerpt.duration - 0.12)
        try await wait("holding the successor open after audible drain") { ConfirmedPlaybackTrace.waitingForSource == order[1] }
        playback.togglePlayback()
        try require(!playback.playing && fixture.starts == [order[0]], "Pause did not preserve the outgoing occurrence")
        playback.togglePlayback()
        ConfirmedPlaybackTrace.heldSourceID = nil
        try await wait("resuming the pending successor") { fixture.starts.last == order[1] }
        return try Verified(.pausedHandoff, fixture.starts == order, "Resuming replayed the already drained occurrence")
    }

    static func verifyRemovalAtBoundary(_ excerpt: AudioTrack, full: AudioTrack, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: false)
        let playback = fixture.playback
        defer {
            ConfirmedPlaybackTrace.onSuccessorStart = nil
            ConfirmedPlaybackTrace.successorClockID = nil
            playback.dismiss()
        }
        playback.play(excerpt, in: [excerpt, full, full])
        let first = playback.queue[0]
        let removed = playback.queue[1]
        let replacement = playback.queue[2]
        var removedAtStart = false
        ConfirmedPlaybackTrace.successorClockID = removed.id
        ConfirmedPlaybackTrace.onSuccessorStart = { [weak playback] id in
            guard id == removed.id else { return }
            playback?.remove(removed)
            removedAtStart = true
        }
        playback.seek(to: excerpt.duration - 0.12)
        try await wait("removing a successor as its output node starts") { removedAtStart }
        try await wait("playing the current queue after the removal") { fixture.starts.last == replacement.id }
        return try Verified(.removal, fixture.starts == [first.id, replacement.id] && playback.currentEntryID == replacement.id,
                            "A removed occurrence reached presentation or history")
    }

    static func compatibilityHandoff(_ excerpt: AudioTrack, highRate: AudioTrack, state: URL) async throws -> Verified {
        let fixture = try makeFixture(in: state, gapless: false)
        let playback = fixture.playback
        defer { playback.dismiss() }
        playback.play(excerpt, in: [excerpt, highRate, excerpt])
        let order = playback.queue.map(\.id)
        playback.seek(to: excerpt.duration - 0.12)
        try await wait("handing off to the native high-rate route") { fixture.starts.last == order[1] }
        try require(!playback.confirmedUsesPCM, "High-rate handoff lost native playback")
        try await wait("returning to PCM for normal-rate stereo") { fixture.starts.last == order[2] }
        return try Verified(.handoff, playback.confirmedUsesPCM && fixture.starts == order, "Mixed queue skipped or duplicated an occurrence")
    }

    static func loadFormats(in report: URL) throws -> (tracks: [AudioTrack], highRate: AudioTrack) {
        let directory = report.appending(path: "media/formats")
        let urls: [URL]
        do {
            urls = try FileManager.default.contentsOfDirectory(at: directory, includingPropertiesForKeys: nil)
        } catch {
            throw Failure(message: "formats directory could not be read. \(error.localizedDescription)")
        }
        let tracks = try urls.sorted { $0.path < $1.path }.map(track)
        guard let highRate = tracks.first(where: { $0.url.lastPathComponent == "High-rate.flac" }),
              let rate = highRate.sampleRate, rate > 48_000, highRate.channels == 2 else {
            throw Failure(message: "High-rate.flac must contain high-rate stereo audio")
        }
        guard let stereo = tracks.first(where: { $0.url.lastPathComponent == "Stereo.wav" }),
              stereo.sampleRate == 48_000, stereo.channels == 2 else {
            throw Failure(message: "Stereo.wav must contain 48 kHz stereo audio")
        }
        return (tracks, highRate)
    }

    static func verifyFormats(_ excerpt: AudioTrack, formats: [AudioTrack], state: URL) async throws -> Set<PlaybackFormatCase> {
        var completed = Set<PlaybackFormatCase>()
        for audio in [excerpt] + formats {
            let multichannel = (audio.channels ?? 0) > 2
            for spatial in (multichannel || audio.id == excerpt.id ? [false, true] : [false]) {
                for gapless in [true, false] {
                    let fixture = try makeFixture(in: state, gapless: gapless, spatial: spatial)
                    let playback = fixture.playback
                    defer { playback.dismiss() }
                    playback.play(audio, in: [audio])
                    let usesPCM = playback.confirmedUsesPCM
                    try await wait("characterizing \(audio.url.lastPathComponent), Gapless \(gapless), Spatial audio \(spatial)") {
                        playback.livePosition >= 0.085 || playback.playbackError != nil
                    }
                    let rendered = playback.livePosition >= 0.085 && playback.playbackError == nil
                    guard let current = playback.current else { throw Failure(message: "No current format fixture") }
                    let variation = PlaybackFormatCase(id: current.id, spatial: playback.spatialAudio, gapless: playback.gapless)
                    try require(variation == PlaybackFormatCase(id: audio.id, spatial: spatial, gapless: gapless),
                                "Unexpected playback format combination")
                    print("\(current.url.lastPathComponent): \(current.sampleRate ?? 0) Hz, \(current.channels ?? 0) channels, Gapless \(variation.gapless), Spatial audio \(variation.spatial), \(usesPCM ? "PCM" : "AVQueue"), rendered \(rendered)")
                    let preservesAVQueue = !gapless && (multichannel || (audio.sampleRate ?? 0) > 48_000)
                    try require(usesPCM != preservesAVQueue, "Unexpected transport for \(audio.url.lastPathComponent)")
                    try require(rendered, "Playback did not advance for \(audio.url.lastPathComponent)")
                    try require(completed.insert(variation).inserted, "Duplicate playback format combination")
                }
            }
        }
        return completed
    }

    static func track(_ url: URL) throws -> AudioTrack {
        let file: AVAudioFile
        do {
            file = try AVAudioFile(forReading: url)
        } catch {
            throw Failure(message: "\(url.lastPathComponent) could not be read. \(error.localizedDescription)")
        }
        let format = file.fileFormat
        try require(file.length > 0 && format.sampleRate.isFinite && format.sampleRate > 0 && format.channelCount > 0,
                    "\(url.lastPathComponent) has no playable frames")
        return makeTrack(url, duration: Double(file.length) / format.sampleRate,
                         sampleRate: format.sampleRate, channels: Int(format.channelCount))
    }

    static func makeTrack(_ url: URL, duration: Double, sampleRate: Double, channels: Int) -> AudioTrack {
        let name = url.deletingPathExtension().lastPathComponent
        let codec = ["AAC", "ALAC", "MP3"].contains(name) ? name : url.pathExtension.uppercased()
        return AudioTrack(
            id: url.path, url: url, title: name, artist: "", album: "", albumArtist: "", genre: "",
            discNumber: 0, trackNumber: 0, year: nil, duration: duration, codec: codec, bitDepth: 24,
            sampleRate: sampleRate, bitrate: nil, channels: channels, addedAt: .distantPast, isTemporary: false)
    }

    static func makeFixture(in state: URL, gapless: Bool, spatial: Bool = false) throws -> Fixture {
        let directory = state.appending(path: UUID().uuidString)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
        return try Fixture(directory: directory, gapless: gapless, spatial: spatial)
    }

    static func wait(_ message: String, until condition: () -> Bool) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while !condition() {
            try require(ContinuousClock.now < deadline, "Timed out \(message)")
            try await Task.sleep(for: .milliseconds(12))
        }
    }

    static func require(_ condition: @autoclosure () -> Bool, _ message: String) throws {
        guard condition() else { throw Failure(message: message) }
    }
}
