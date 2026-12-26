import Accelerate
import AVFAudio
import Foundation
import Synchronization

nonisolated enum FloatChannels {
    static func read(_ list: UnsafeMutablePointer<AudioBufferList>, frames: Int,
                     _ consume: (Span<Float>, Span<Float>?, Int) -> Void) {
        let buffers = unsafe UnsafeMutableAudioBufferListPointer(list)
        guard frames > 0, let first = unsafe buffers.first else { return }
        let stride = unsafe Int(first.mNumberChannels)
        let size = MemoryLayout<Float>.stride
        guard stride > 0, unsafe frames <= Int(first.mDataByteSize) / size / stride,
              let data = unsafe first.mData, Int(bitPattern: data).isMultiple(of: size) else { return }
        let left = unsafe Span(_unsafeStart: data.assumingMemoryBound(to: Float.self), count: frames * stride)
        if stride > 1 {
            consume(left, left.extracting(droppingFirst: 1), stride)
        } else if buffers.count > 1 {
            let second = unsafe buffers[1]
            guard unsafe second.mNumberChannels == 1, unsafe frames <= Int(second.mDataByteSize) / size,
                  let other = unsafe second.mData, Int(bitPattern: other).isMultiple(of: size) else { return }
            let right = unsafe Span(_unsafeStart: other.assumingMemoryBound(to: Float.self), count: frames)
            consume(left, right, 1)
        } else {
            consume(left, nil, 1)
        }
    }
}

nonisolated final class SpectrumMailbox: Sendable {
    static let frameCount = 2048
    private static let freshnessNanoseconds: UInt64 = 250_000_000

    let enabled = Atomic(false)
    private let busy = Atomic(false)
    private let epoch = Atomic<UInt64>(0)
    private let samples = UniqueArray<Atomic<Float>>(capacity: frameCount) { storage in
        for _ in 0..<frameCount { storage.append(Atomic(0)) }
    }
    private let capturedEpoch = Atomic<UInt64>(0)
    private let generation = Atomic<UInt64>(0)
    private let writeIndex = Atomic(0)
    private let available = Atomic(0)
    private let latest = Atomic<UInt64>(0)

    func capture(_ buffer: AVReadOnlyAudioPCMBuffer) {
        guard buffer.format.commonFormat == .pcmFormatFloat32, buffer.format.channelCount > 0,
              buffer.frameLength > 0, buffer.frameLength <= buffer.frameCapacity else { return }
        if buffer.stride != 1 {
            unsafe buffer.withUnsafeAudioBufferList {
                unsafe capture(UnsafeMutablePointer(mutating: $0), frames: buffer.frameLength)
            }
            return
        }
        guard case let .float(left) = buffer.channelData(0) else { return }
        if buffer.format.channelCount > 1, case let .float(right) = buffer.channelData(1) {
            capture(left, right: right, stride: 1, frames: buffer.frameLength)
        } else {
            capture(left, right: nil, stride: 1, frames: buffer.frameLength)
        }
    }

    func capture(_ buffer: UnsafeMutablePointer<AudioBufferList>, frames: Int) {
        unsafe FloatChannels.read(buffer, frames: frames) { left, right, stride in
            capture(left, right: right, stride: stride, frames: frames)
        }
    }

    func capture(_ left: Span<Float>, right: Span<Float>?, stride: Int, frames: Int) {
        let count = Self.frameCount
        guard enabled.load(ordering: .relaxed), frames > 0, stride > 0,
              !left.isEmpty, frames - 1 <= (left.count - 1) / stride else { return }
        if let right, right.isEmpty || frames - 1 > (right.count - 1) / stride { return }
        guard busy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else { return }
        defer { busy.store(false, ordering: .releasing) }
        let now = clock_gettime_nsec_np(CLOCK_MONOTONIC)
        let currentEpoch = epoch.load(ordering: .acquiring)
        let fresh = capturedEpoch.load(ordering: .relaxed) == currentEpoch &&
            now &- latest.load(ordering: .relaxed) < Self.freshnessNanoseconds
        let index = fresh ? writeIndex.load(ordering: .relaxed) : 0
        let filled = fresh ? available.load(ordering: .relaxed) : 0
        let length = min(frames, count)
        let start = (frames - length) * stride
        var channel = left
        if let right {
            var leftPower: Float = 0
            var rightPower: Float = 0
            for offset in 0..<length {
                let position = start + offset * stride
                let l = left[position]
                let r = right[position]
                leftPower += l * l
                rightPower += r * r
            }
            if rightPower > leftPower { channel = right }
        }
        for offset in 0..<length {
            samples[(index + offset) & (count - 1)].store(channel[start + offset * stride], ordering: .relaxed)
        }
        writeIndex.store((index + length) & (count - 1), ordering: .relaxed)
        available.store(min(count, filled + length), ordering: .relaxed)
        latest.store(now, ordering: .relaxed)
        capturedEpoch.store(currentEpoch, ordering: .relaxed)
        generation.store(generation.load(ordering: .relaxed) &+ 1, ordering: .relaxed)
    }

    func reset() {
        _ = epoch.wrappingAdd(1, ordering: .releasing)
    }

    func snapshot(into destination: inout MutableSpan<Float>, since previous: UInt64) -> UInt64? {
        guard destination.count >= Self.frameCount else { return nil }
        guard busy.compareExchange(expected: false, desired: true, ordering: .acquiring).exchanged else {
            return previous
        }
        defer { busy.store(false, ordering: .releasing) }
        let currentEpoch = epoch.load(ordering: .acquiring)
        guard capturedEpoch.load(ordering: .relaxed) == currentEpoch,
              available.load(ordering: .relaxed) == Self.frameCount,
              clock_gettime_nsec_np(CLOCK_MONOTONIC) &- latest.load(ordering: .relaxed) < Self.freshnessNanoseconds else { return nil }
        let current = generation.load(ordering: .relaxed)
        if current != previous {
            let start = writeIndex.load(ordering: .relaxed)
            for index in 0..<Self.frameCount {
                destination[index] = samples[(start + index) & (Self.frameCount - 1)].load(ordering: .relaxed)
            }
        }
        return currentEpoch == epoch.load(ordering: .acquiring) ? current : nil
    }
}

@MainActor
@safe final class SpectrumFFT {
    private let setup: FFTSetup
    private let exponent: vDSP_Length

    init?(count: Int) {
        guard count > 1, count.nonzeroBitCount == 1 else { return nil }
        exponent = vDSP_Length(count.trailingZeroBitCount)
        guard let setup = unsafe vDSP_create_fftsetup(exponent, FFTRadix(kFFTRadix2)) else { return nil }
        unsafe self.setup = setup
    }

    isolated deinit { unsafe vDSP_destroy_fftsetup(setup) }

    func transform(_ real: inout [Float], imaginary: inout [Float]) -> Bool {
        guard real.count == 1 << exponent, imaginary.count == real.count else { return false }
        for index in imaginary.indices { imaginary[index] = 0 }
        return real.withUnsafeMutableBufferPointer { real in
            imaginary.withUnsafeMutableBufferPointer { imaginary in
                guard let realStart = real.baseAddress, let imaginaryStart = imaginary.baseAddress else { return false }
                var split = unsafe DSPSplitComplex(realp: realStart, imagp: imaginaryStart)
                unsafe vDSP_fft_zip(setup, &split, 1, exponent, FFTDirection(FFT_FORWARD))
                return true
            }
        }
    }
}

@MainActor
final class FrequencySpectrum {
    private static let bandCount = 32

    private let mailbox: SpectrumMailbox
    private let setup = SpectrumFFT(count: SpectrumMailbox.frameCount)
    private let window = (0..<SpectrumMailbox.frameCount).map {
        0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(SpectrumMailbox.frameCount - 1))
    }
    private let bins = (0...bandCount).map {
        let frequency = 65 * pow(16_000 / 65.0, Double($0) / Double(bandCount))
        return Int(frequency / PCMStreamFormat.sampleRate * Double(SpectrumMailbox.frameCount))
    }
    private var real = [Float](repeating: 0, count: SpectrumMailbox.frameCount)
    private var imaginary = [Float](repeating: 0, count: SpectrumMailbox.frameCount)
    private var levels = [Float](repeating: 0, count: bandCount)
    private var generation: UInt64 = 0

    init(mailbox: SpectrumMailbox) {
        self.mailbox = mailbox
    }

    func enable(_ enabled: Bool) {
        guard mailbox.enabled.load(ordering: .relaxed) != enabled else { return }
        mailbox.enabled.store(enabled, ordering: .relaxed)
        if !enabled { reset() }
    }

    func reset() {
        mailbox.reset()
        clearLevels()
    }

    private func clearLevels() {
        for index in levels.indices { levels[index] = 0 }
    }

    func read() -> [Float] {
        guard mailbox.enabled.load(ordering: .relaxed), let setup else { return levels }
        let previous = generation
        var output = real.mutableSpan
        guard let captured = mailbox.snapshot(into: &output, since: previous) else {
            clearLevels()
            return levels
        }
        generation = captured
        guard previous != generation else { return levels }
        for index in real.indices {
            real[index] *= window[index]
        }
        guard setup.transform(&real, imaginary: &imaginary) else {
            clearLevels()
            return levels
        }
        let normalization = 4 / Float(SpectrumMailbox.frameCount)
        for band in levels.indices {
            let start = max(1, bins[band])
            let end = max(start + 1, bins[band + 1])
            var power: Float = 0
            for index in start..<end {
                let squared = real[index] * real[index] + imaginary[index] * imaginary[index]
                power = max(power, squared)
            }
            let magnitude = sqrt(power) * normalization
            let decibels = 20 * log10(max(0.00025, magnitude))
            let intensity = min(1, max(0, (decibels + 72) / 72))
            levels[band] = max(intensity, levels[band] * 0.75)
        }
        return levels
    }
}
