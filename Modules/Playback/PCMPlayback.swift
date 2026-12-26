import AVFAudio
import Foundation

@MainActor
final class PCMPlayback: PlaybackTransport {
    typealias Source = PlaybackSource

    private final class Segment {
        let source: Source
        let startFrame: AVAudioFramePosition
        var initialPosition: Double
        var decoder: PCMStream?
        var finalFrame: AVAudioFramePosition?

        init(source: Source, startFrame: AVAudioFramePosition, position: Double) {
            self.source = source
            self.startFrame = startFrame
            self.initialPosition = position
        }
    }

    private struct SpectrumBlock {
        let start: AVAudioFramePosition
        let trackStart: AVAudioFramePosition
        let buffer: AVAudioPCMBuffer

        var end: AVAudioFramePosition { start + Int64(buffer.frameLength) }
    }

    private let engine: AVAudioEngine?
    private let player: AVAudioPlayerNode?
    private let spatialOutput: SpatialPCMOutput?
    private let mode: PlaybackMode
    private var primesSuccessor: Bool
    private var renderGeneration: UInt64 = 0
    private var outputStartFrame: AVAudioFramePosition = 0
    private var completedFrame: AVAudioFramePosition = 0
    private let spectrumMailbox = SpectrumMailbox()
    private lazy var analyzer = FrequencySpectrum(mailbox: spectrumMailbox)
    private lazy var audioInfoAnalyzer = AudioInfoSpectrum()
    private var audioInfoEnabled = false
    private var audioInfoBlocks: [SpectrumBlock] = []
    private var audioInfoTrackStart: AVAudioFramePosition?
    private var tapInstalled = false
    private var spatialSpectrumEnabled = false
    private var spatialSpectrumFrames: [(start: AVAudioFramePosition, buffer: AVAudioPCMBuffer)] = []
    private var lastSpectrumFrame: AVAudioFramePosition = 0
    private static let bufferedFrames: Int64 = 48_000
    private static let startupFrames: Int64 = 12_000
    private var segments: [Segment] = []
    private var pendingRead: Task<Void, Never>?
    private var scheduledFrame: AVAudioFramePosition = 0
    private var reportedFrame: AVAudioFramePosition = 0
    private var manualStartFrame: AVAudioFramePosition = 0
    private var requestedPlayback = false
    private var started = false
    private var streamEnded = false
    private var failed = Set<UUID>()
    private var completedPosition: Double?

    var successor: ((UUID, Set<UUID>) -> Source?)?
    var onTransition: ((UUID) -> Void)?
    var onAdvance: ((UUID, Double) -> Void)?
    var onEnd: (() -> Void)?
    var onError: ((UUID, any Error) -> Void)?

    init(mode: PlaybackMode = .realtime, spatial: Bool = false, primesSuccessor: Bool = true) throws {
        self.mode = mode
        self.primesSuccessor = primesSuccessor
        if mode == .realtime, spatial {
            spatialOutput = SpatialPCMOutput()
            engine = nil
            player = nil
            return
        }
        let engine = AVAudioEngine()
        let player = AVAudioPlayerNode()
        self.engine = engine
        self.player = player
        spatialOutput = nil
        engine.attach(player)
        try engine.connectNode(player, to: engine.mainMixerNode, format: PCMStreamFormat.format)
        if mode == .offline {
            try engine.enableManualRenderingMode(.offline, format: PCMStreamFormat.format, maximumFrameCount: 4096)
        }
    }

    var volume: Double {
        get { spatialOutput?.volume ?? Double(engine?.mainMixerNode.outputVolume ?? 1) }
        set {
            spatialOutput?.volume = newValue
            engine?.mainMixerNode.outputVolume = Float(newValue)
        }
    }

    func setSpectrumEnabled(_ enabled: Bool) {
        if spatialOutput != nil {
            guard spatialSpectrumEnabled != enabled else { return }
            spatialSpectrumEnabled = enabled
            if !enabled { spatialSpectrumFrames.removeAll(keepingCapacity: true) }
            analyzer.enable(enabled)
            return
        }
        guard let player else { return }
        guard enabled || tapInstalled else { return }
        if enabled, !tapInstalled {
            let mailbox = spectrumMailbox
            do {
                try player.installAudioTap(onBus: 0, bufferSize: 4800, format: nil) { buffer, _ in
                    mailbox.capture(buffer)
                }
                tapInstalled = true
            } catch {
                return
            }
        }
        analyzer.enable(enabled)
        if !enabled, tapInstalled {
            player.removeTap(onBus: 0)
            tapInstalled = false
        }
    }

    func spectrum() -> [Float] {
        if spatialSpectrumEnabled {
            let frame = renderedFrame
            if frame > lastSpectrumFrame, let chunk = spatialSpectrumFrames.first(where: {
                $0.start < frame && frame <= $0.start + Int64($0.buffer.frameLength)
            }), chunk.buffer.format.channelCount == 2, chunk.buffer.stride == 1,
               case let .float(left) = unsafe chunk.buffer.channelData(0),
               case let .float(right) = unsafe chunk.buffer.channelData(1) {
                let count = min(SpectrumMailbox.frameCount, Int(frame - chunk.start))
                let start = Int(frame - chunk.start) - count
                if count == SpectrumMailbox.frameCount, start + count <= min(left.count, right.count) {
                    spectrumMailbox.capture(left.extracting(start...), right: right.extracting(start...), stride: 1, frames: count)
                    lastSpectrumFrame = frame
                }
            }
        }
        return analyzer.read()
    }

    func setAudioInfoSpectrumEnabled(_ enabled: Bool) {
        guard audioInfoEnabled != enabled else { return }
        audioInfoEnabled = enabled
        if !enabled { audioInfoAnalyzer.reset() }
    }

    func audioInfoSpectrum() -> [Float] {
        guard audioInfoEnabled, requestedPlayback else { return [] }
        guard let frame = audioInfoFrame else { return audioInfoAnalyzer.read { _, _ in .retry } }
        guard let trackStart = audioInfoBlocks.first(where: { $0.start <= frame && frame < $0.end })?.trackStart else {
            return audioInfoAnalyzer.read { _, _ in .missing }
        }
        if audioInfoTrackStart != trackStart {
            audioInfoAnalyzer.reset()
            audioInfoTrackStart = trackStart
        }
        let start = frame - Int64(AudioInfoSpectrum.pcmFrameCount / 2)
        let end = start + Int64(AudioInfoSpectrum.pcmFrameCount)
        return audioInfoAnalyzer.read { left, right in
            left.update(repeating: 0)
            right.update(repeating: 0)
            for block in audioInfoBlocks where block.trackStart == trackStart && block.start < end && block.end > start {
                guard block.buffer.format.channelCount == 2, block.buffer.stride == 1,
                      case let .float(first) = unsafe block.buffer.channelData(0),
                      case let .float(second) = unsafe block.buffer.channelData(1) else { return .missing }
                let lower = max(start, block.start)
                let count = Int(min(end, block.end) - lower)
                let source = Int(lower - block.start)
                let destination = Int(lower - start)
                guard source + count <= min(first.count, second.count),
                      destination + count <= min(left.count, right.count) else { return .missing }
                for index in 0..<count {
                    left[destination + index] = first[source + index]
                    right[destination + index] = second[source + index]
                }
            }
            return .samples(frame: frame, sampleRate: PCMStreamFormat.sampleRate)
        }
    }

    private var audioInfoFrame: AVAudioFramePosition? {
        guard requestedPlayback, started else { return nil }
        if mode == .offline || spatialOutput != nil { return renderedFrame }
        guard let player, player.isPlaying, let node = player.lastRenderTime, node.isHostTimeValid,
              node.isSampleTimeValid, let time = player.playerTime(forNodeTime: node),
              time.isSampleTimeValid, time.sampleRate > 0 else { return nil }
        let now = AVAudioTime.seconds(forHostTime: mach_absolute_time())
        let rendered = AVAudioTime.seconds(forHostTime: node.hostTime)
        let latency = player.outputPresentationLatency
        let offset = latency.isFinite ? min(0.5, max(0, latency)) : 0
        let position = Double(time.sampleTime) / time.sampleRate + (now - rendered) - offset
        let frame = AVAudioFramePosition(max(0, position * PCMStreamFormat.sampleRate))
        return min(scheduledFrame, outputStartFrame + frame)
    }

    var source: PlaybackSource? { segments.first?.source }

    var isRendering: Bool {
        (spatialOutput?.isPlaying ?? player?.isPlaying ?? false) && hasPendingAudio
    }

    private var hasPendingAudio: Bool {
        let playedFrame = mode == .realtime && player != nil ? completedFrame : renderedFrame
        return playedFrame < scheduledFrame
    }

    var livePosition: Double? {
        guard let segment = segments.first else { return completedPosition }
        let frame = min(renderedFrame, segment.finalFrame ?? scheduledFrame)
        return segment.initialPosition + Double(max(0, frame - segment.startFrame)) / PCMStreamFormat.sampleRate
    }

    private var renderedFrame: AVAudioFramePosition {
        #if MUZIKA_PLAYBACK_TESTS
        let next = segments.dropFirst().first
        if let frame = ConfirmedPlaybackTrace.renderedFrame(current: segments.first?.source.id,
                                                            successor: next?.source.id, boundary: next?.startFrame) {
            return frame
        }
        #endif
        guard started else { return reportedFrame }
        if outputInterrupted { return reportedFrame }
        if let spatialOutput {
            let frame = outputStartFrame + (spatialOutput.renderedFrame ?? 0)
            return min(scheduledFrame, max(reportedFrame, frame))
        }
        if mode == .offline, let engine {
            let frame = outputStartFrame + engine.manualRenderingSampleTime - manualStartFrame
            return min(scheduledFrame, max(reportedFrame, frame))
        }
        guard let nodeTime = player?.lastRenderTime, nodeTime.isSampleTimeValid,
              let time = player?.playerTime(forNodeTime: nodeTime), time.isSampleTimeValid,
              time.sampleRate > 0 else { return max(reportedFrame, completedFrame) }
        let sample = AVAudioFramePosition(Double(time.sampleTime) * PCMStreamFormat.sampleRate / time.sampleRate)
        return min(scheduledFrame, max(reportedFrame, completedFrame, outputStartFrame + sample))
    }

    private var pendingOfflineFrames: AVAudioFrameCount {
        AVAudioFrameCount(clamping: scheduledFrame - renderedFrame)
    }

    var readyForOfflineRender: Bool {
        guard player?.isPlaying == true else { return false }
        let pending = pendingOfflineFrames
        let mustDrain = segments.last?.finalFrame != nil && (!primesSuccessor || segments.count > 1)
        return pending > 0 && (pending >= 512 || streamEnded || mustDrain)
    }

    func render(_ maximumFrames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard let engine, mode == .offline, maximumFrames <= engine.manualRenderingMaximumFrameCount else {
            throw PCMStreamError.unsupportedFormat
        }
        let frameCount = min(maximumFrames, pendingOfflineFrames)
        let buffer = try PCMStreamFormat.buffer(frames: frameCount)
        _ = try engine.renderOffline(frameCount, to: buffer)
        return buffer
    }

    func begin(_ source: Source, position: Double, play: Bool) {
        reset()
        requestedPlayback = play
        segments = [Segment(source: source, startFrame: 0, position: position)]
        if play { fill() }
    }

    func play() {
        guard !segments.isEmpty else { return }
        requestedPlayback = true
        fill()
        startIfReady()
    }

    func pause() {
        if recoverInterruptedOutput(play: false) { return }
        requestedPlayback = false
        player?.pause()
        spatialOutput?.pause()
        updateRenderedProgress()
        if mode == .realtime { engine?.pause() }
    }

    func reset() {
        requestedPlayback = false
        pendingRead?.cancel()
        pendingRead = nil
        resetOutputTimeline(startingAt: 0)
        if mode == .realtime, engine?.isRunning == true { engine?.stop() }
        if tapInstalled || spatialSpectrumEnabled { analyzer.reset() }
        if audioInfoEnabled { audioInfoAnalyzer.reset() }
        audioInfoBlocks.removeAll(keepingCapacity: true)
        audioInfoTrackStart = nil
        spatialSpectrumFrames.removeAll(keepingCapacity: true)
        lastSpectrumFrame = 0
        segments.removeAll()
        streamEnded = false
        failed.removeAll()
        scheduledFrame = 0
        reportedFrame = 0
        completedPosition = nil
    }

    func setPrimesSuccessor(_ enabled: Bool) {
        guard primesSuccessor != enabled else { return }
        if !enabled, segments.count > 1 { updateRenderedProgress() }
        primesSuccessor = enabled
        if !enabled, segments.count > 1, let current = segments.first {
            begin(current.source, position: livePosition ?? current.initialPosition, play: requestedPlayback)
            return
        }
        streamEnded = false
        fill()
    }

    func refreshSuccessor() {
        guard let current = segments.first else { return }
        if !failed.isEmpty { failed.formIntersection([current.source.id]) }
        streamEnded = false
        if segments.count > 1, segments[1].source != successor?(current.source.id, failed) {
            begin(current.source, position: livePosition ?? current.initialPosition, play: requestedPlayback)
            return
        }
        updateRenderedProgress()
        fill()
    }

    func poll() {
        if recoverInterruptedOutput(play: true) { return }
        if requestedPlayback || started { updateRenderedProgress() }
        fill()
    }

    private var outputInterrupted: Bool {
        mode == .realtime && requestedPlayback && started && engine?.isRunning == false
    }

    private func recoverInterruptedOutput(play: Bool) -> Bool {
        guard outputInterrupted, let current = segments.first else { return false }
        begin(current.source, position: livePosition ?? current.initialPosition, play: play)
        return true
    }

    private func updateRenderedProgress() {
        guard started else { return }
        let now = renderedFrame
        let history = Int64(PCMStreamFormat.sampleRate / 2) + Int64(AudioInfoSpectrum.pcmFrameCount)
        if let first = audioInfoBlocks.first, first.end < now - history {
            audioInfoBlocks.removeAll { $0.end < now - history }
        }
        if spatialSpectrumEnabled {
            spatialSpectrumFrames.removeAll { $0.start + Int64($0.buffer.frameLength) < now }
        }
        while let segment = segments.first {
            let end = segment.finalFrame ?? scheduledFrame
            let consumed = min(end, now)
            if consumed > reportedFrame {
                let interval = Double(consumed - reportedFrame) / PCMStreamFormat.sampleRate
                reportedFrame = consumed
                onAdvance?(segment.source.id, interval)
            }
            guard let final = segment.finalFrame, now >= final else { return }
            if segments.count > 1 {
                let following = segments[1]
                if following.finalFrame == nil && following.startFrame == scheduledFrame { return }
                segments.removeFirst()
                if spatialSpectrumEnabled {
                    lastSpectrumFrame = following.startFrame
                    spatialSpectrumFrames.removeAll { $0.start + Int64($0.buffer.frameLength) <= following.startFrame }
                }
                if tapInstalled || spatialSpectrumEnabled { analyzer.reset() }
                onTransition?(following.source.id)
                continue
            }
            guard streamEnded, !hasPendingAudio else { return }
            finish()
            return
        }
    }

    private func fill() {
        guard requestedPlayback, !streamEnded, pendingRead == nil,
              var segment = segments.last, scheduledFrame - renderedFrame < Self.bufferedFrames else { return }
        if segment.finalFrame != nil {
            guard segments.count < 2 else { return }
            if !primesSuccessor {
                guard !hasPendingAudio else { return }
                updateRenderedProgress()
            }
            guard let next = successor?(segment.source.id, failed) else {
                streamEnded = true
                startIfReady()
                updateRenderedProgress()
                return
            }
            if !primesSuccessor { resetOutputTimeline(startingAt: scheduledFrame) }
            segment = Segment(source: next, startFrame: scheduledFrame, position: 0)
            segments.append(segment)
        }
        pendingRead = Task { [weak self, segment] in
            let result: Result<PCMChunk?, any Error>
            do {
                let stream: PCMStream
                if let decoder = segment.decoder {
                    stream = decoder
                } else {
                    let url = segment.source.url
                    let position = segment.initialPosition
                    #if MUZIKA_PLAYBACK_TESTS
                    await ConfirmedPlaybackTrace.waitIfHeld(segment.source.id)
                    guard !Task.isCancelled else { return }
                    #endif
                    stream = try await Self.openStream(url: url, position: position)
                    guard !Task.isCancelled else { return }
                    segment.decoder = stream
                    segment.initialPosition = stream.initialPosition
                }
                result = .success(try await stream.read())
            } catch {
                result = .failure(error)
            }
            guard !Task.isCancelled, let self else { return }
            receive(result, for: segment)
        }
    }

    @concurrent
    private static func openStream(url: URL, position: Double) async throws -> PCMStream {
        try PCMStream(url: url, position: position)
    }

    private func receive(_ result: Result<PCMChunk?, any Error>, for segment: Segment) {
        pendingRead = nil
        guard segments.last === segment else { return }
        switch result {
        case .success(let chunk?):
            do {
                if let spatialOutput {
                    if try !spatialOutput.enqueue(chunk.buffer, at: scheduledFrame - outputStartFrame) {
                        updateRenderedProgress()
                        if let current = segments.first {
                            begin(current.source, position: livePosition ?? current.initialPosition, play: requestedPlayback)
                        }
                        return
                    }
                    if spatialSpectrumEnabled { spatialSpectrumFrames.append((scheduledFrame, chunk.buffer)) }
                } else {
                    schedule(chunk.buffer)
                }
                #if MUZIKA_PLAYBACK_TESTS
                ConfirmedPlaybackTrace.submit(segment.source.id, start: scheduledFrame, buffer: chunk.buffer,
                                              renderFrame: renderedFrame, outputStart: outputStartFrame)
                #endif
                audioInfoBlocks.append(SpectrumBlock(start: scheduledFrame, trackStart: segment.startFrame, buffer: chunk.buffer))
                scheduledFrame += Int64(chunk.buffer.frameLength)
            } catch {
                onError?(segment.source.id, error)
                finish()
                return
            }
        case .success(nil):
            #if MUZIKA_PLAYBACK_TESTS
            ConfirmedPlaybackTrace.final(segment.source.id, frame: scheduledFrame)
            #endif
            segment.finalFrame = scheduledFrame
            segment.decoder = nil
            if scheduledFrame == segment.startFrame, segments.count > 1 {
                failed.insert(segment.source.id)
                segments.removeLast()
            }
        case .failure(let error):
            failed.insert(segment.source.id)
            onError?(segment.source.id, error)
            segment.decoder = nil
            if scheduledFrame == segment.startFrame, segments.count > 1 {
                segments.removeLast()
            } else {
                segment.finalFrame = scheduledFrame
            }
        }
        startIfReady()
        fill()
    }

    private func resetOutputTimeline(startingAt frame: AVAudioFramePosition) {
        renderGeneration &+= 1
        outputStartFrame = frame
        completedFrame = frame
        started = false
        player?.stop()
        spatialOutput?.reset()
    }

    private func schedule(_ buffer: AVAudioPCMBuffer) {
        guard let player else { return }
        if mode == .offline {
            player.scheduleBuffer(buffer, at: nil, options: [], completionHandler: nil)
            return
        }
        let generation = renderGeneration
        let end = scheduledFrame + Int64(buffer.frameLength)
        player.scheduleBuffer(buffer, at: nil, options: [], completionCallbackType: .dataPlayedBack) { @Sendable [weak self] type in
            guard type == .dataPlayedBack else { return }
            Task { @MainActor [weak self] in self?.bufferDidPlay(through: end, generation: generation) }
        }
    }

    private func bufferDidPlay(through frame: AVAudioFramePosition, generation: UInt64) {
        guard generation == renderGeneration, started, !outputInterrupted else { return }
        completedFrame = max(completedFrame, frame)
        #if MUZIKA_PLAYBACK_TESTS
        ConfirmedPlaybackTrace.completed(frame)
        #endif
        if streamEnded, requestedPlayback, !hasPendingAudio {
            updateRenderedProgress()
        } else if !primesSuccessor {
            fill()
        }
    }

    private func startIfReady() {
        guard requestedPlayback, player?.isPlaying != true, spatialOutput?.isPlaying != true else { return }
        let hasSamples = hasPendingAudio
        let enough = started || scheduledFrame - outputStartFrame >= Self.startupFrames || streamEnded ||
            (primesSuccessor ? segments.count > 1 : segments.last?.finalFrame != nil)
        guard hasSamples, enough else {
            if streamEnded, !hasSamples {
                finish()
            }
            return
        }
        do {
            if let engine, let player {
                if !engine.isRunning {
                    engine.prepare()
                    try engine.start()
                }
                if mode == .offline, !started { manualStartFrame = engine.manualRenderingSampleTime }
                try player.playAudio()
            } else {
                spatialOutput?.play()
            }
            started = true
            #if MUZIKA_PLAYBACK_TESTS
            if let next = segments.dropFirst().first { ConfirmedPlaybackTrace.onSuccessorStart?(next.source.id) }
            #endif
        } catch {
            let id = segments.first?.source.id
            if let id { onError?(id, error) }
            finish()
        }
    }

    private func finish() {
        let position = livePosition
        reset()
        completedPosition = position
        onEnd?()
    }

    #if MUZIKA_PLAYBACK_TESTS
    func confirmedInterruptOutput() -> (before: Double, after: Double)? {
        guard let engine, engine.isRunning, let before = livePosition else { return nil }
        let through = scheduledFrame
        engine.stop()
        bufferDidPlay(through: through, generation: renderGeneration)
        return (before, livePosition ?? before)
    }
    #endif
}
