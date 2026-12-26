import AppKit
import AVFAudio
import Foundation
import Observation
import SwiftUI
import Synchronization

@MainActor
enum PlaybackChecks {
    private static let fixtures = URL(filePath: #filePath).deletingLastPathComponent()
        .deletingLastPathComponent().appending(path: "Playback/Fixtures")
    private typealias Check = (Bool, String) -> Void

    static func run(_ root: URL) async throws {
        let directory = root.appending(path: "playback", directoryHint: .isDirectory).resolvingSymlinksInPath()
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        var failures: [String] = []
        func check(_ condition: Bool, _ message: String) {
            if !condition { failures.append(message) }
        }
        try await AudioConcurrencyChecks.run(fixtures.appending(path: "Excerpt.flac"))
        try await checkShortGaplessPlayback(directory, check)
        try await checkRestoredQueueOrder(directory, check)
        try await checkManualNext(directory, check)
        try await checkSourceRemoval(directory, check)
        try await checkReplay(directory, check)
        try await checkReplacement(directory, paused: true, check)
        try await checkReplacement(directory, paused: false, check)
        try await checkUnchangedMetadata(directory, preservingTime: false, check)
        try await checkUnchangedMetadata(directory, preservingTime: true, check)
        try await checkPrimedReplacement(directory, check)
        try await checkDismissalAndSettings(directory, check)
        try await checkWindowVisibility(directory, check)
        if !failures.isEmpty {
            FileHandle.standardError.write(Data((failures.joined(separator: "\n") + "\n").utf8))
            exit(1)
        }
    }

    private static func makeLibrary(_ root: URL, _ name: String, count: Int = 1) async throws -> LibraryStore {
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        for number in 0..<count {
            try FileManager.default.copyItem(at: fixtures.appending(path: "Excerpt.flac"),
                                             to: folder.appending(path: "song-\(number).flac"))
        }
        let library = LibraryStore(storageURL: root.appending(path: name + ".json"))
        await library.addSource(folder)
        ArchitectureCheck.require(library.tracks.count == count, "Missing playback fixtures in \(name)")
        return library
    }

    private static func checkRestoredQueueOrder(_ root: URL, _ check: Check) async throws {
        let library = try await makeLibrary(root, "queue-order", count: 2)
        let first = PlaybackQueue.SavedEntry(id: UUID(), trackID: library.tracks[0].id)
        let second = PlaybackQueue.SavedEntry(id: UUID(), trackID: library.tracks[1].id)
        let repeated = PlaybackQueue.SavedEntry(id: UUID(), trackID: first.trackID)
        let missing = PlaybackQueue.SavedEntry(id: UUID(), trackID: "missing")
        let collision = PlaybackQueue.SavedEntry(id: first.id, trackID: second.trackID)

        func restore(_ entries: [PlaybackQueue.SavedEntry], _ order: [UUID]) throws -> PlaybackController {
            let defaults = MemoryDefaults()
            let session = PlaybackQueue.Session(entries: entries, originalOrder: order, current: first.id, position: 1)
            defaults.set(try JSONEncoder().encode(session), forKey: "muzika.playback.session.v1")
            let playback = PlaybackController(library: library, defaults: defaults, mode: .offline)
            playback.shuffle = true
            playback.restore()
            return playback
        }

        for order in [[first.id], [first.id, first.id]] {
            let duplicate = try restore([first, collision], order)
            check(duplicate.queue.isEmpty && duplicate.current == nil, "Restored two occurrences with the same UUID")
        }
        let invalidOrders = [
            [first.id, first.id], [first.id], [first.id, missing.id],
            [first.id, second.id, first.id], [first.id, second.id, missing.id]
        ]
        for order in invalidOrders {
            let invalid = try restore([first, second], order)
            check(invalid.queue.isEmpty && invalid.current == nil, "Restored an invalid original order: \(order)")
        }

        let playback = try restore([first, repeated, missing, second], [missing.id, first.id, second.id, repeated.id])
        check(playback.queue.map(\.id) == [first.id, repeated.id, second.id], "Restoration lost a repeated track")
        playback.shuffle = false
        check(playback.queue.map(\.id) == [first.id, second.id, repeated.id] && playback.currentEntryID == first.id &&
              playback.position == 1, "Disabling shuffle changed the selection or lost the original order")
    }

    private static func render(_ playback: PlaybackController, until seconds: Double = .infinity) async throws {
        let deadline = ContinuousClock.now + .seconds(6)
        while playback.playing, playback.livePosition < seconds {
            ArchitectureCheck.require(.now < deadline, "Offline playback did not reach \(seconds)")
            if try !playback.renderOffline() { await Task.yield() }
        }
    }

    private final class PlaybackWindow: NSWindow {
        override var occlusionState: OcclusionState { exposed ? .visible : [] }
        var exposed = false {
            didSet { NotificationCenter.default.post(name: NSWindow.didChangeOcclusionStateNotification, object: self) }
        }
    }

    private static func checkWindowVisibility(_ root: URL, _ check: Check) async throws {
        _ = NSApplication.shared.setActivationPolicy(.prohibited)
        let library = try await makeLibrary(root, "visibility", count: 2)
        let defaults = MemoryDefaults()
        let playback = PlaybackController(library: library, defaults: defaults, mode: .offline)
        let history = HistoryStore(file: root.appending(path: "visibility-history.json"), defaults: defaults)
        let state = AppState(library: library, history: history, preferences: Preferences(defaults: defaults), playback: playback)
        let window = PlaybackWindow(contentRect: CGRect(x: 0, y: 0, width: 1100, height: 800),
                                    styleMask: [.titled, .fullSizeContentView], backing: .buffered, defer: true)
        let host = NSHostingView(rootView: MainWindow(state: state)
            .defaultAppStorage(defaults)
            .environment(\.scenePhase, .inactive))
        window.contentView = host
        defer {
            window.contentView = nil
            playback.dismiss()
        }
        func settle() async throws {
            host.layoutSubtreeIfNeeded()
            try await Task.sleep(for: .milliseconds(150))
            host.layoutSubtreeIfNeeded()
        }
        func seekSlider(in view: NSView) -> NativeSeekSlider? {
            if let slider = view as? NativeSeekSlider { return slider }
            for child in view.subviews {
                if let slider = seekSlider(in: child) { return slider }
            }
            return nil
        }

        try await settle()
        playback.addToQueue(library.tracks, next: false)
        playback.seek(to: 1.25)
        try await settle()
        check(playback.displayedPosition == 0 && playback.timeLabels.elapsedSecond == 0,
              "An initially occluded library updated its display clock")
        window.exposed = true
        try await settle()
        check(playback.displayedPosition == 1.25 && playback.timeLabels.elapsedSecond == 1,
              "An inactive visible library did not resync")
        state.showPlayer()
        try await settle()
        guard let slider = seekSlider(in: host), slider.doubleValue == 1.25 else {
            check(false, "Now Playing did not show the current position")
            return
        }
        window.exposed = false
        try await settle()
        playback.togglePlayback()
        try await render(playback, until: 2.1)
        try await settle()
        check(playback.playing && playback.position >= 2.1, "Occlusion stopped audio progress")
        check(slider.doubleValue == 1.25 && playback.timeLabels.elapsedSecond == 1,
              "Hidden playback updated the slider or time labels")
        playback.next()
        playback.togglePlayback()
        playback.seek(to: 0.75)
        try await settle()
        check(playback.currentEntryID == playback.queue[1].id && playback.position == 0.75 && !playback.playing,
              "Hidden track change, pause or seek failed")
        check(slider.doubleValue == 1.25, "Changing tracks restarted the hidden slider")
        window.exposed = true
        try await settle()
        check(slider.doubleValue == 0.75 && playback.timeLabels.elapsedSecond == 0,
              "Showing a paused player did not restore the new track position")
        check(!window.isVisible && !window.isKeyWindow, "Playback checks displayed a window")
    }

    private static func checkManualNext(_ root: URL, _ check: Check) async throws {
        let detached = root.appending(path: "detached", directoryHint: .isDirectory)
        let missing = ArchitectureCheck.track("missing", in: detached)
        try LibraryIndexFile.write(.init(
            version: 1, sources: [LibrarySource(url: detached)], files: [IndexedAudioFile(track: missing, stamp: nil)],
            lastCompletedScan: .distantPast, issues: []
        ), to: root.appending(path: "next.json"))
        let library = try await makeLibrary(root, "next")
        let song = library.tracks[0]
        check(library.track(id: missing.id) != nil && library.availableTrack(id: missing.id) == nil,
              "The absent drive must retain an unavailable song")
        let playback = PlaybackController(library: library, defaults: MemoryDefaults(), mode: .offline)
        defer { playback.dismiss() }
        playback.addToQueue([missing, song, missing, song], next: false)
        let order = playback.queue
        playback.select(order[1])
        try await render(playback, until: 0.1)
        playback.next()
        check(playback.playing && playback.currentEntryID == order[3].id && playback.playbackError == nil,
              "Next must skip the inaccessible entry")
        playback.previous()
        check(playback.playing && playback.currentEntryID == order[1].id && playback.playbackError == nil,
              "Previous selected an inaccessible entry")
        playback.select(order[3])
        playback.repeatMode = .all
        playback.next()
        check(playback.currentEntryID == order[1].id && playback.queue == order,
              "Next must wrap past a detached drive without dropping occurrences")
        playback.repeatMode = .one
        playback.next()
        check(playback.currentEntryID == order[3].id, "Next must advance even with Repeat One")
        playback.select(order[2])
        check(playback.currentEntryID == order[2].id && !playback.playing && playback.playbackError != nil,
              "Direct selection of an unavailable entry should still report the failure")
        var queue = PlaybackQueue()
        let repeated = PlaybackQueue.makeEntries([missing, song, missing, missing], preventDuplicates: false)
        queue.append(repeated)
        var probes = 0
        let next: QueueEntry? = queue.successor(after: repeated[1].id, repeatMode: .all) { entry in
            if entry.track == missing { probes += 1; return nil }
            return entry
        }
        check(next == repeated[1] && probes == 1, "A single traversal probed the same missing track \(probes) times")
        let reconnected = queue.successor(after: repeated[1].id, repeatMode: .off) { $0 }
        check(reconnected == repeated[2], "A second traversal retained a stale failure")
    }

    private static func checkSourceRemoval(_ root: URL, _ check: Check) async throws {
        let missingFolder = root.appending(path: "offline-between", directoryHint: .isDirectory)
        let missing = ArchitectureCheck.track("missing", in: missingFolder)
        try LibraryIndexFile.write(.init(
            version: 1, sources: [LibrarySource(url: missingFolder)], files: [IndexedAudioFile(track: missing, stamp: nil)],
            lastCompletedScan: .distantPast, issues: []
        ), to: root.appending(path: "removal.json"))
        let library = try await makeLibrary(root, "removal")
        let first = library.tracks[0]
        let source = library.sources[1]
        let folder = root.appending(path: "remaining", directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: first.url, to: folder.appending(path: "last.flac"))
        await library.addSource(folder)
        guard let last = library.tracks.first(where: { $0.id != first.id }) else {
            throw CocoaError(.fileNoSuchFile)
        }
        let playback = PlaybackController(library: library, defaults: MemoryDefaults(), mode: .offline)
        defer { playback.dismiss() }
        library.onCatalogChange = { [weak playback] in playback?.reconcileLibrary() }
        playback.play([first, missing, last], shuffled: false)
        let order = playback.queue
        library.removeSource(source)
        check(playback.queue == Array(order.dropFirst()) && playback.currentEntryID == order.last?.id &&
              playback.playing && playback.playbackError == nil, "Removing a source stopped at a disconnected drive")
        library.flush()
    }

    private static func checkReplay(_ root: URL, _ check: Check) async throws {
        let library = try await makeLibrary(root, "replay")
        let defaults = MemoryDefaults()
        let playback = PlaybackController(library: library, defaults: defaults, mode: .offline)
        let history = HistoryStore(file: root.appending(path: "listening.json"), defaults: defaults)
        playback.onTrackStarted = history.started
        playback.onListen = history.listened
        playback.play(library.tracks, shuffled: false)
        try await render(playback, until: 0.4)
        playback.togglePlayback()
        playback.seek(to: 0.4)
        playback.togglePlayback()
        try await render(playback)
        check(history.events.count == 1 && abs(history.summarize().seconds - 3) < 0.001,
              "Pause and a seek within a play must preserve a single history event")
        playback.seek(to: 0)
        check(!playback.playing && history.events.count == 1, "Seeking after EOF should wait for actual audio")
        playback.togglePlayback()
        try await render(playback)
        playback.flush()
        history.flush()
        let summary = history.summarize()
        check(summary.count == 2 && abs(summary.seconds - 6) < 0.001,
              "Replay after a seek from EOF produced \(summary.count) plays and \(summary.seconds) seconds")
    }

    private static func checkReplacement(_ root: URL, paused: Bool, _ check: Check) async throws {
        let library = try await makeLibrary(root, paused ? "paused" : "active")
        let song = library.tracks[0]
        let playback = PlaybackController(library: library, defaults: MemoryDefaults(), mode: .offline)
        var starts = 0
        playback.onTrackStarted = { _ in starts += 1 }
        playback.addToQueue([song, song], next: false)
        let selected = playback.queue[1]
        playback.select(selected)
        try await render(playback, until: 0.25)
        if paused { playback.togglePlayback() }
        let position = playback.livePosition
        try Data(contentsOf: fixtures.appending(path: "Full.flac")).write(to: song.url, options: .atomic)
        await library.rescan()
        playback.reconcileLibrary()
        check(playback.currentEntryID == selected.id && playback.current?.duration == 12 &&
              playback.playing != paused && abs(playback.livePosition - position) < 0.001,
              "Replacing the current file changed the selected occurrence, playback state or progress")
        if paused { playback.togglePlayback() }
        try await render(playback)
        check(abs(playback.position - 12) < 0.001 && starts == 1 && playback.playbackError == nil,
              "Replacement during \(paused ? "pause" : "playback") stopped at \(playback.position) with \(starts) starts")
    }

    private static func checkPrimedReplacement(_ root: URL, _ check: Check) async throws {
        let library = try await makeLibrary(root, "primed", count: 2)
        let playback = PlaybackController(library: library, defaults: MemoryDefaults(), mode: .offline)
        var starts: [String] = []
        playback.onTrackStarted = { starts.append($0.id) }
        playback.play(library.tracks, shuffled: false)
        let order = playback.queue
        let lastFiveMilliseconds = order[0].track.duration - 0.005
        try await render(playback, until: lastFiveMilliseconds)
        check(playback.currentEntryID == order[0].id, "The outgoing song must still be playing before replacement")
        try Data(contentsOf: fixtures.appending(path: "Full.flac")).write(to: order[1].track.url, options: .atomic)
        await library.rescan()
        playback.reconcileLibrary()
        try await render(playback)
        check(playback.currentEntryID == order[1].id && starts == order.map(\.track.id) &&
              abs(playback.position - 12) < 0.001 && playback.playbackError == nil,
              "The already primed successor stopped at \(playback.position) after replacing it with 12 seconds")
    }

    private static func checkUnchangedMetadata(_ root: URL, preservingTime: Bool, _ check: Check) async throws {
        let name = preservingTime ? "same-time" : "unchanged"
        let folder = root.appending(path: name, directoryHint: .isDirectory)
        try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
        let file = folder.appending(path: "clip.wav")
        let replacement = root.appending(path: name + "-tone.wav")
        try writeWave(file, amplitude: 0)
        let modified = Date(timeIntervalSinceReferenceDate: 123)
        if preservingTime {
            try FileManager.default.setAttributes([.modificationDate: modified], ofItemAtPath: file.path)
        }
        try writeWave(replacement, amplitude: 0.5)
        let library = LibraryStore(storageURL: root.appending(path: name + ".json"))
        await library.addSource(folder)
        guard let song = library.tracks.first else { fatalError("Missing PCM fixture") }
        let playback = PlaybackController(library: library, defaults: MemoryDefaults(), mode: .offline)
        defer { playback.dismiss() }
        playback.setAudioInfoSpectrumEnabled(true, from: UUID())
        playback.play([song], shuffled: false)
        try await render(playback, until: 0.2)
        check(playback.audioInfoSpectrum().max() == 0, "Original PCM should be silent")
        try Data(contentsOf: replacement).write(to: file, options: .atomic)
        try FileManager.default.setAttributes([.modificationDate: modified],
                                              ofItemAtPath: file.path)
        await library.rescan()
        check(library.tracks == [song], "The replacement must have identical track metadata")
        playback.reconcileLibrary()
        try await render(playback, until: 0.4)
        check(playback.audioInfoSpectrum().contains { $0 > 0 }, "Buffered silence survived file replacement, preserving date = \(preservingTime)")
    }

    private static func checkShortGaplessPlayback(_ root: URL, _ check: Check) async throws {
        let cases: [[AVAudioFrameCount]] = [
            [96], [96, 96], [96, 96, 96], [32, 32, 32],
            [255, 256], [256, 256], [257, 256], [511, 96], [512, 96], [513, 96]
        ]
        for lengths in cases {
            let segments = lengths.enumerated().map { index, length in
                (1...Int(length)).map { Float(index * 1024 + $0) / 4096 }
            }
            let sources = try segments.enumerated().map { index, samples in
                let url = root.appending(path: "short-\(index)-\(samples.count).wav")
                try writeStereoWave(url, samples: samples)
                return PlaybackSource(id: UUID(), url: url, stamp: nil, lease: nil)
            }
            let playback = try PCMPlayback(mode: .offline, primesSuccessor: true)
            var played: [UUID: AVAudioFrameCount] = [:]
            var transitions: [UUID] = []
            var boundaries: [AVAudioFrameCount] = []
            var ends = 0
            var left: [Float] = []
            var right: [Float] = []
            playback.successor = { id, _ in
                guard let index = sources.firstIndex(where: { $0.id == id }), index + 1 < sources.count else { return nil }
                return sources[index + 1]
            }
            playback.onAdvance = { id, seconds in
                played[id, default: 0] += AVAudioFrameCount((seconds * 48_000).rounded())
            }
            playback.onTransition = { id in
                transitions.append(id)
                boundaries.append(played.values.reduce(0, +))
            }
            playback.onEnd = { ends += 1 }
            playback.begin(sources[0], position: 0, play: true)
            let deadline = ContinuousClock.now + .seconds(2)
            while ends == 0 && .now < deadline {
                playback.poll()
                if playback.readyForOfflineRender {
                    let buffer = try playback.render(128)
                    guard buffer.stride == 1, buffer.format.channelCount == 2,
                          case let .float(first) = unsafe buffer.channelData(0),
                          case let .float(second) = unsafe buffer.channelData(1) else {
                        throw PCMStreamError.unsupportedFormat
                    }
                    for frame in 0..<Int(buffer.frameLength) {
                        left.append(first[frame])
                        right.append(second[frame])
                    }
                } else {
                    await Task.yield()
                }
            }
            playback.poll()
            let expected = segments.flatMap { $0 }
            let expectedBoundaries = lengths.indices.dropFirst().map { lengths.prefix($0).reduce(0, +) }
            check(left == expected && right == expected.map(-), "Gapless \(lengths) changed the PCM sequence")
            check(sources.map { played[$0.id] ?? 0 } == lengths, "Gapless \(lengths) reported incorrect progress")
            check(boundaries == expectedBoundaries, "Gapless \(lengths) transitioned at frames \(boundaries)")
            check(transitions == sources.dropFirst().map(\.id) && ends == 1 && !playback.isRendering,
                  "Gapless \(lengths) reported \(transitions.count) transitions and \(ends) ends")
        }
    }

    private static func writeStereoWave(_ url: URL, samples: [Float]) throws {
        let buffer = try PCMStreamFormat.buffer(frames: AVAudioFrameCount(samples.count))
        buffer.frameLength = buffer.frameCapacity
        guard let format = AVAudioFormat(commonFormat: .pcmFormatFloat32, sampleRate: 48_000, channels: 2, interleaved: true),
              buffer.stride == 1, buffer.format.channelCount == 2, let channels = unsafe buffer.floatChannelData else {
            throw PCMStreamError.unsupportedFormat
        }
        var left = unsafe MutableSpan(_unsafeStart: channels[0], count: samples.count)
        var right = unsafe MutableSpan(_unsafeStart: channels[1], count: samples.count)
        for frame in samples.indices {
            left[frame] = samples[frame]
            right[frame] = -samples[frame]
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        try file.write(from: buffer)
    }

    private static func writeWave(_ url: URL, amplitude: Float) throws {
        guard let format = AVAudioFormat(standardFormatWithSampleRate: 48_000, channels: 1),
              let buffer = AVAudioPCMBuffer(pcmFormat: format, frameCapacity: 48_000) else {
            throw PCMStreamError.unsupportedFormat
        }
        let file = try AVAudioFile(forWriting: url, settings: format.settings)
        buffer.frameLength = buffer.frameCapacity
        guard buffer.stride == 1, let channels = unsafe buffer.floatChannelData else { throw PCMStreamError.unsupportedFormat }
        var samples = unsafe MutableSpan(_unsafeStart: channels[0], count: Int(buffer.frameLength))
        for frame in 0..<Int(buffer.frameLength) {
            samples[frame] = amplitude * sin(Float(frame) * .pi / 24)
        }
        try file.write(from: buffer)
    }

    private static func checkDismissalAndSettings(_ root: URL, _ check: Check) async throws {
        let library = try await makeLibrary(root, "dismiss")
        let defaults = MemoryDefaults()
        let legacy = #"{"volume":0.25,"shuffle":true,"repeatMode":"all","locked":true,"preventDuplicates":true}"#
        defaults.set(Data(legacy.utf8), forKey: "muzika.playback.settings.v1")
        let writes = defaults.writes
        let playback = PlaybackController(library: library, defaults: defaults, mode: .offline)
        check(defaults.writes == writes, "Reading playback settings unexpectedly rewrote the saved preferences")
        check(playback.volume == 0.25 && playback.shuffle && playback.repeatMode == .all && playback.queueLocked &&
              playback.preventDuplicates && playback.gapless && !playback.spatialAudio, "Lost legacy playback settings")
        let changed = Mutex(false)
        withObservationTracking {
            _ = playback.repeatMode
        } onChange: {
            changed.withLock { $0 = true }
        }
        playback.volume = 2
        playback.volume = .nan
        check(!changed.withLock { $0 }, "A volume change invalidated Repeat Mode")
        playback.repeatMode = .one
        check(changed.withLock { $0 }, "Changing Repeat Mode did not notify observers")
        playback.gapless = false
        playback.spatialAudio = true
        playback.addToQueue(library.tracks, next: false)
        playback.seek(to: 1.5)
        let selected = playback.currentEntryID
        playback.dismiss()
        playback.togglePlayback()
        check(playback.current == nil && !playback.playing, "Play unexpectedly reopened the dismissed queue")
        let restored = PlaybackController(library: library, defaults: defaults, mode: .offline)
        restored.restore()
        check(restored.currentEntryID == selected && restored.position == 1.5 && restored.volume == 1 &&
              restored.repeatMode == .one && !restored.gapless && restored.spatialAudio,
              "Explicit restore lost progress or playback settings")
    }
}
