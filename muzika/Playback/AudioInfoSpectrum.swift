import Accelerate
import Foundation

@MainActor
final class AudioInfoSpectrum {
    nonisolated enum Input {
        case samples(frame: Int64, sampleRate: Double)
        case missing
        case retry
    }

    nonisolated static let pcmFrameCount = 2048
    private static let bandCount = 16
    private static let holdTime: TimeInterval = 0.120
    private static let attackTime: TimeInterval = 0.045
    private static let releaseTime: TimeInterval = 0.080
    private static let edges = (0...bandCount).map { 65 * pow(16_000 / 65.0, Double($0) / Double(bandCount)) }

    let sampleRate: Double
    private let setup: SpectrumFFT?
    private let window: [Float]
    private let powerScale: Float
    private var left: [Float]
    private var right: [Float]
    private var imaginary: [Float]
    private var binPower: [Float]
    private var currentLevels = [Float](repeating: 0, count: bandCount)
    private var previousFrame: Int64?
    private var previousRate = 0.0
    private var lastSampleTime: TimeInterval?

    init(sampleRate: Double = PCMStreamFormat.sampleRate) {
        self.sampleRate = sampleRate
        let additional = max(0, Int(ceil(log2(sampleRate / PCMStreamFormat.sampleRate))))
        let count = Self.pcmFrameCount << additional
        setup = SpectrumFFT(count: count)
        window = (0..<count).map { 0.5 - 0.5 * cos(2 * Float.pi * Float($0) / Float(count - 1)) }
        powerScale = 2 / (Float(count) * window.reduce(0) { $0 + $1 * $1 })
        left = Array(repeating: 0, count: count)
        right = Array(repeating: 0, count: count)
        imaginary = Array(repeating: 0, count: count)
        binPower = Array(repeating: 0, count: count / 2)
    }

    func reset() {
        previousFrame = nil
        lastSampleTime = nil
        for index in currentLevels.indices { currentLevels[index] = 0 }
    }

    func read(at time: TimeInterval = ProcessInfo.processInfo.systemUptime, _ load: (
        inout MutableSpan<Float>, inout MutableSpan<Float>
    ) -> Input) -> [Float] {
        guard let setup else { return [] }
        if let lastSampleTime, time - lastSampleTime > Self.holdTime { reset() }
        var l = left.mutableSpan
        var r = right.mutableSpan
        let input = load(&l, &r)
        guard case let .samples(frame, rate) = input else { return lastSampleTime == nil ? [] : currentLevels }
        if rate != previousRate { reset() }
        lastSampleTime = time
        if frame == previousFrame { return currentLevels }

        let elapsed = previousFrame.map { (Double(frame) - Double($0)) / rate } ?? 0
        let hasRecentFrame = elapsed > 0 && elapsed < 0.25
        let rise = Float(1 - exp(-(hasRecentFrame ? elapsed : 1.0 / 60) / Self.attackTime))
        let decay = hasRecentFrame ? Float(exp(-elapsed / Self.releaseTime)) : 0
        previousFrame = frame
        previousRate = rate

        let window = window
        for index in window.indices {
            left[index] *= window[index]
            right[index] *= window[index]
        }
        for index in binPower.indices { binPower[index] = 0 }
        guard Self.addPower(left: &left, imaginary: &imaginary, power: &binPower, setup: setup),
              Self.addPower(left: &right, imaginary: &imaginary, power: &binPower, setup: setup) else {
            reset()
            return []
        }

        let binsPerHertz = Double(window.count) / rate
        for band in currentLevels.indices {
            let start = min(binPower.count, Int(ceil(Self.edges[band] * binsPerHertz)))
            let end = min(binPower.count, Int(ceil(Self.edges[band + 1] * binsPerHertz)))
            let power = binPower[start..<end].reduce(0, +) * powerScale
            let decibels = 10 * log10(max(0.000001, power))
            let level = min(1, max(0, (decibels + 60) / 60))
            let previous = currentLevels[band]
            currentLevels[band] = level > previous ? previous + (level - previous) * rise : max(level, previous * decay)
        }
        return currentLevels
    }

    private static func addPower(left: inout [Float], imaginary: inout [Float], power: inout [Float],
                                 setup: SpectrumFFT) -> Bool {
        guard setup.transform(&left, imaginary: &imaginary) else { return false }
        for bin in power.indices {
            power[bin] += left[bin] * left[bin] + imaginary[bin] * imaginary[bin]
        }
        return true
    }
}
