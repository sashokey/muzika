import AVFoundation
import Synchronization

@MainActor
enum AudioConcurrencyChecks {
    static func run(_ fixture: URL) async throws {
        let stream = try PCMStream(url: fixture, position: 0)
        guard let first = try await stream.read(), let second = try await stream.read() else {
            fatalError("Expected two converted chunks")
        }
        ArchitectureCheck.require(first.buffer !== second.buffer, "The decoder reused an exported buffer")
        let format = try PCMStreamFormat.format
        ArchitectureCheck.require(first.buffer.format == format, "Incorrect converted format")
        var frames = Int(first.buffer.frameLength + second.buffer.frameLength)
        while let chunk = try await stream.read() {
            frames += Int(chunk.buffer.frameLength)
        }
        ArchitectureCheck.require(frames == 144_000, "Lost converted PCM frames")
        let tail = try await stream.read()
        ArchitectureCheck.require(tail == nil, "PCM stream resumed after EOF")
        try checkInvalidBuffers()
        checkMailbox()
        try checkShortBuffers()
        await checkConcurrentCapture()
        checkHistory()
    }

    private static func checkInvalidBuffers() throws {
        let playback = try PCMPlayback(mode: .offline)
        for frames: AVAudioFrameCount in [0, 4097] {
            do {
                _ = try playback.render(frames)
                ArchitectureCheck.require(false, "Accepted an invalid offline frame count")
            } catch PCMStreamError.unsupportedFormat {}
        }
        guard let fft = SpectrumFFT(count: 4) else { throw PCMStreamError.unsupportedFormat }
        var real: [Float] = [1, 0, 0, 0]
        var imaginary: [Float] = []
        ArchitectureCheck.require(!fft.transform(&real, imaginary: &imaginary), "Accepted a short FFT buffer")
        imaginary = [1, 2, 3, 4]
        ArchitectureCheck.require(fft.transform(&real, imaginary: &imaginary)
            && real == [1, 1, 1, 1] && imaginary == [0, 0, 0, 0], "Incorrect impulse transform")
    }

    private static func checkMailbox() {
        let mailbox = SpectrumMailbox()
        let count = SpectrumMailbox.frameCount
        let half = [Float](repeating: 1, count: count / 2)
        var samples = [Float](repeating: 0, count: count)
        func capture() {
            mailbox.capture(half.span, right: nil, stride: 1, frames: half.count)
        }
        func snapshot() -> UInt64? {
            var destination = samples.mutableSpan
            return mailbox.snapshot(into: &destination, since: 0)
        }
        mailbox.enabled.store(true, ordering: .relaxed)
        capture()
        mailbox.reset()
        capture()
        ArchitectureCheck.require(snapshot() == nil, "Spectrum crossed a reset")
        capture()
        ArchitectureCheck.require(snapshot() != nil && samples.allSatisfy { $0 == 1 }, "Missing complete spectrum")
        mailbox.reset()
        ArchitectureCheck.require(snapshot() == nil, "Stale spectrum after reset")
    }

    private static func checkShortBuffers() throws {
        let mailbox = SpectrumMailbox()
        mailbox.enabled.store(true, ordering: .relaxed)
        let count = SpectrumMailbox.frameCount
        var stereo = (0..<(count * 2)).map { Float($0.isMultiple(of: 2) ? 1 : -2) }
        var output = [Float](repeating: 9, count: count)
        func capture(_ frames: Int) {
            stereo.withUnsafeMutableBytes { bytes in
                let buffer = unsafe AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(frames * 8), mData: bytes.baseAddress)
                var list = unsafe AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
                unsafe mailbox.capture(&list, frames: count)
            }
        }
        func snapshot(_ length: Int) -> UInt64? {
            var destination = output[..<length].mutableSpan
            return mailbox.snapshot(into: &destination, since: 0)
        }
        capture(count - 1)
        let readPastEnd = snapshot(count) != nil
        mailbox.reset()
        capture(count)
        output = [Float](repeating: 9, count: count)
        let wrotePastEnd = snapshot(count - 1) != nil || output.last != 9
        guard !readPastEnd, !wrotePastEnd else {
            throw BufferFailure(readPastEnd: readPastEnd, wrotePastEnd: wrotePastEnd)
        }
        ArchitectureCheck.require(snapshot(count) != nil && output.allSatisfy { $0 == -2 }, "Lost dominant channel")
    }

    private static func checkConcurrentCapture() async {
        let mailbox = SpectrumMailbox()
        mailbox.enabled.store(true, ordering: .relaxed)
        let count = SpectrumMailbox.frameCount
        let first = [Float](repeating: 1, count: count)
        let second = [Float](repeating: 2, count: count)
        var output = [Float](repeating: 0, count: count)
        func snapshot() -> UInt64? {
            var destination = output.mutableSpan
            return mailbox.snapshot(into: &destination, since: 0)
        }
        mailbox.capture(first.span, right: second.span.extracting(..<(count - 1)), stride: 1, frames: count)
        ArchitectureCheck.require(snapshot() == nil, "Accepted a short planar channel")
        await withTaskGroup(of: Void.self) { group in
            for channel in [first, second] {
                group.addTask { mailbox.capture(channel.span, right: nil, stride: 1, frames: count) }
            }
        }
        ArchitectureCheck.require(snapshot() != nil && (output == first || output == second), "Torn spectrum")
        mailbox.capture(first.span, right: nil, stride: 1, frames: count)
        mailbox.capture(second.span, right: nil, stride: 1, frames: 1)
        ArchitectureCheck.require(snapshot() != nil && output.first == 1 && output.last == 2, "Incorrect ring order")
        mailbox.reset()
        ArchitectureCheck.require(snapshot() == nil, "Reset did not invalidate a wrapped window")
    }

    private struct BufferFailure: Error {
        let readPastEnd: Bool
        let wrotePastEnd: Bool
    }

    private static func checkHistory() {
        let history = QueueAudioInfoHistory()
        history.enabled.store(true, ordering: .relaxed)
        let rate: Int32 = 48_000
        func capture(_ frame: Int64, _ stereo: [Float], startsStream: Bool) {
            var data = stereo
            data.withUnsafeMutableBytes { bytes in
                let buffer = unsafe AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
                var list = unsafe AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
                unsafe history.capture(&list, frames: stereo.count / 2, at: CMTime(value: frame, timescale: rate),
                                sampleRate: Double(rate), startsStream: startsStream)
            }
        }
        var left = [Float](repeating: 0, count: 4)
        var right = left
        func read(_ frame: Int64) -> AudioInfoSpectrum.Input {
            var l = left.mutableSpan
            var r = right.mutableSpan
            return history.read(at: CMTime(value: frame, timescale: rate), sampleRate: Double(rate), left: &l, right: &r)
        }
        capture(131_070, [1, -1, 2, -2], startsStream: true)
        capture(131_072, [3, -3, 4, -4], startsStream: false)
        guard case .samples(131_072, 48_000) = read(131_072) else { fatalError("Missing wrapped samples") }
        ArchitectureCheck.require(left == [1, 2, 3, 4] && right == [-1, -2, -3, -4], "Torn stereo window")
        capture(131_074, [5, -5], startsStream: true)
        guard case .missing = read(131_072) else { fatalError("History crossed a stream boundary") }
    }
}
