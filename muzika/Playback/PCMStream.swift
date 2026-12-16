import AVFAudio
import AudioToolbox
import Foundation

nonisolated enum PCMStreamFormat {
    static let sampleRate = 48_000.0
    static let channels: AVAudioChannelCount = 2
    static let chunkFrames: AVAudioFrameCount = 8192

    static var format: AVAudioFormat {
        get throws {
            guard let format = AVAudioFormat(standardFormatWithSampleRate: sampleRate, channels: channels) else {
                throw PCMStreamError.unsupportedFormat
            }
            return format
        }
    }

    static func buffer(frames: AVAudioFrameCount) throws -> AVAudioPCMBuffer {
        guard frames > 0, let buffer = try AVAudioPCMBuffer(pcmFormat: format, frameCapacity: frames) else {
            throw PCMStreamError.unsupportedFormat
        }
        return buffer
    }
}

nonisolated enum PCMStreamError: LocalizedError {
    case unsupportedFormat
    case noSamples

    var errorDescription: String? {
        switch self {
        case .unsupportedFormat: String(localized: "The audio format could not be decoded.")
        case .noSamples: String(localized: "The file contains no playable audio.")
        }
    }
}

nonisolated struct PCMChunk {
    let buffer: AVAudioPCMBuffer
}

private extension AVAudioFile {
    nonisolated func readPCMUntilEnd(into buffer: AVAudioPCMBuffer, frameCount: AVAudioFrameCount) throws -> Bool {
        let position = framePosition
        buffer.frameLength = 0
        do {
            try read(into: buffer, frameCount: frameCount)
            return buffer.frameLength == 0
        } catch let error as NSError where error.domain == NSOSStatusErrorDomain
            && error.code == Int(kAudioFileEndOfFileError)
            && position > 0
            && length - position <= (unsafe Int64(fileFormat.streamDescription.pointee.mFramesPerPacket)) {
            return true
        }
    }
}

private nonisolated struct PCMConverterInput {
    let file: AVAudioFile
    private var buffer: AVAudioPCMBuffer?
    var error: (any Error)?
    var ended: Bool

    init(file: AVAudioFile, ended: Bool) {
        self.file = file
        self.ended = ended
    }

    mutating func next(_ packets: AVAudioPacketCount, status: inout AVAudioConverterInputStatus) -> AVAudioBuffer? {
        let remaining = max(0, file.length - file.framePosition)
        guard !ended, remaining > 0, error == nil, packets > 0 else {
            status = .endOfStream
            return nil
        }
        let frames = AVAudioFrameCount(min(remaining, Int64(packets)))
        if (buffer?.frameCapacity ?? 0) < frames {
            buffer = AVAudioPCMBuffer(pcmFormat: file.processingFormat, frameCapacity: frames)
        }
        guard let buffer else {
            error = PCMStreamError.unsupportedFormat
            status = .endOfStream
            return nil
        }
        do {
            ended = try file.readPCMUntilEnd(into: buffer, frameCount: frames)
            let hasAudio = buffer.frameLength > 0
            status = hasAudio ? .haveData : .endOfStream
            return hasAudio ? buffer : nil
        } catch {
            self.error = error
            status = .endOfStream
            return nil
        }
    }
}

actor PCMStream {
    private let file: AVAudioFile
    private let converter: AVAudioConverter?
    private var inputEnded = false
    private var inputError: (any Error)?
    private var remainingFrames: AVAudioFramePosition
    private var ended = false
    let initialPosition: Double

    init(url: URL, position: Double) throws {
        let file = try AVAudioFile(forReading: url)
        let inputFormat = file.processingFormat
        let output = try PCMStreamFormat.format
        guard inputFormat.sampleRate.isFinite, inputFormat.sampleRate > 0, file.length > 0 else {
            throw PCMStreamError.noSamples
        }
        let seconds = min(max(position, 0), Double(file.length) / inputFormat.sampleRate)
        let start = min(file.length, AVAudioFramePosition((seconds * inputFormat.sampleRate).rounded()))
        file.framePosition = start
        self.file = file
        let outputFrames = Double(file.length - start) * output.sampleRate / inputFormat.sampleRate
        self.remainingFrames = AVAudioFramePosition(outputFrames.rounded())
        self.initialPosition = Double(start) / inputFormat.sampleRate
        if inputFormat == output {
            self.converter = nil
        } else {
            guard let converter = AVAudioConverter(from: inputFormat, to: output) else {
                throw PCMStreamError.unsupportedFormat
            }
            converter.primeMethod = .none
            converter.sampleRateConverterQuality = AVAudioQuality.high.rawValue
            self.converter = converter
        }
    }

    func read() throws -> sending PCMChunk? {
        guard !ended, remainingFrames > 0 else { return nil }
        let frames = AVAudioFrameCount(min(remainingFrames, Int64(PCMStreamFormat.chunkFrames)))
        let buffer = try PCMStreamFormat.buffer(frames: frames)
        if let converter {
            if let inputError { throw inputError }
            var input = PCMConverterInput(file: file, ended: inputEnded)
            var conversionError: NSError?
            let result = unsafe converter.convert(to: buffer, error: &conversionError) { packets, status in
                unsafe input.next(packets, status: &status.pointee)
            }
            inputEnded = input.ended
            inputError = input.error
            if let error = input.error ?? conversionError { throw error }
            if result == .error { throw PCMStreamError.unsupportedFormat }
            ended = result == .endOfStream
        } else {
            ended = try file.readPCMUntilEnd(into: buffer, frameCount: frames)
        }
        guard buffer.frameLength > 0 else {
            ended = true
            return nil
        }
        remainingFrames -= Int64(buffer.frameLength)
        return PCMChunk(buffer: buffer)
    }
}
