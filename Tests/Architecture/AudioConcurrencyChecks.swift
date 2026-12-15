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
        ArchitectureCheck.require(first.buffer.format == PCMStreamFormat.format, "Incorrect converted format")
        var frames = Int(first.buffer.frameLength + second.buffer.frameLength)
        while let chunk = try await stream.read() {
            frames += Int(chunk.buffer.frameLength)
        }
        ArchitectureCheck.require(frames == 144_000, "Lost converted PCM frames")
        let tail = try await stream.read()
        ArchitectureCheck.require(tail == nil, "PCM stream resumed after EOF")
        checkMailbox()
        checkHistory()
    }

    private static func checkMailbox() {
        let mailbox = SpectrumMailbox()
        let count = SpectrumMailbox.frameCount
        let half = [Float](repeating: 1, count: count / 2)
        var samples = [Float](repeating: 0, count: count)
        func capture() {
            half.withUnsafeBufferPointer {
                mailbox.capture($0.baseAddress!, right: nil, stride: 1, frames: $0.count)
            }
        }
        func snapshot() -> UInt64? {
            samples.withUnsafeMutableBufferPointer { mailbox.snapshot(into: $0, since: 0) }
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

    private static func checkHistory() {
        let history = QueueAudioInfoHistory()
        history.enabled.store(true, ordering: .relaxed)
        let rate: Int32 = 48_000
        func capture(_ frame: Int64, _ stereo: [Float], startsStream: Bool) {
            var data = stereo
            data.withUnsafeMutableBytes { bytes in
                let buffer = AudioBuffer(mNumberChannels: 2, mDataByteSize: UInt32(bytes.count), mData: bytes.baseAddress)
                var list = AudioBufferList(mNumberBuffers: 1, mBuffers: buffer)
                history.capture(&list, frames: stereo.count / 2, at: CMTime(value: frame, timescale: rate),
                                sampleRate: Double(rate), startsStream: startsStream)
            }
        }
        var left = [Float](repeating: 0, count: 4)
        var right = left
        func read(_ frame: Int64) -> AudioInfoSpectrum.Input {
            left.withUnsafeMutableBufferPointer { l in
                right.withUnsafeMutableBufferPointer { r in
                    history.read(at: CMTime(value: frame, timescale: rate), sampleRate: Double(rate), left: l, right: r)
                }
            }
        }
        capture(131_070, [1, -1, 2, -2], startsStream: true)
        capture(131_072, [3, -3, 4, -4], startsStream: false)
        guard case .samples(131_072, 48_000) = read(131_072) else { fatalError("Missing wrapped samples") }
        ArchitectureCheck.require(left == [1, 2, 3, 4] && right == [-1, -2, -3, -4], "Torn stereo window")
        capture(131_074, [5, -5], startsStream: true)
        guard case .missing = read(131_072) else { fatalError("History crossed a stream boundary") }
    }
}
