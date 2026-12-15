import AVFoundation
import Foundation

nonisolated enum LyricsLoader {
    private static let maximumSize = 8 * 1_024 * 1_024

    @concurrent
    static func load(audioURL: URL, relatedFileAccess: Bool = false) async throws -> LyricsDocument? {
        try Task.checkCancellation()
        guard audioURL.isFileURL, try audioURL.checkResourceIsReachable(), !audioURL.needsDownload else {
            throw CocoaError(.fileReadNoSuchFile)
        }

        var lookup = Lookup(audioURL: audioURL, relatedFileAccess: relatedFileAccess)
        var base = try await lookup.document { try await AudioFileMetadata.embeddedLyrics(at: audioURL) }
        if base == nil, audioURL.pathExtension.lowercased() != "flac" {
            base = try await lookup.document { try await AVURLAsset(url: audioURL).load(.lyrics) }
        }
        if base == nil {
            base = try await lookup.sidecar(extension: "lrc")
        }

        let saved = try await lookup.sidecar(extension: "mlrc")
        try Task.checkCancellation()
        let result = saved.map { LyricsParser.merge(base: base, saved: $0) } ?? base
        try Task.checkCancellation()
        if result == nil, let failure = lookup.failure { throw failure }
        return result
    }

    @concurrent
    static func indexedText(audioURL: URL, relatedFileAccess: Bool = false) async throws -> [String] {
        let document = try await load(audioURL: audioURL, relatedFileAccess: relatedFileAccess)
        return document?.lines.flatMap { [$0.text, $0.translation, $0.pronunciation].compactMap { $0 } } ?? []
    }

    private struct Lookup {
        let audioURL: URL
        let relatedFileAccess: Bool
        private(set) var failure: (any Error)?

        mutating func document(from read: () async throws -> String?) async throws -> LyricsDocument? {
            try Task.checkCancellation()
            do {
                guard let text = try await read() else { return nil }
                try Task.checkCancellation()
                guard text.utf8.count <= maximumSize, !text.utf8.contains(0),
                      let document = try LyricsParser.parse(text) else { throw CocoaError(.fileReadCorruptFile) }
                return document
            } catch is CancellationError {
                throw CancellationError()
            } catch {
                try Task.checkCancellation()
                if failure == nil { failure = error }
                return nil
            }
        }

        mutating func sidecar(extension suffix: String) async throws -> LyricsDocument? {
            let stem = audioURL.deletingPathExtension()
            let relatedURL = relatedFileAccess ? audioURL : nil
            for name in [suffix, suffix.uppercased()] {
                let file = stem.appendingPathExtension(name)
                let candidate = try await document { try readSidecar(at: file, relatedTo: relatedURL) }
                if let candidate { return candidate }
            }
            return nil
        }
    }

    private static func readSidecar(at file: URL, relatedTo audioURL: URL?) throws -> String? {
        let data: Data
        do {
            if let audioURL {
                data = try coordinatedData(at: file, relatedTo: audioURL)
            } else {
                data = try readData(at: file)
            }
        } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, POSIXError.ENOENT {
            return nil
        }
        if data.starts(with: [0xFF, 0xFE]) || data.starts(with: [0xFE, 0xFF]) {
            if let text = String(data: data, encoding: .utf16) { return text }
        } else {
            if let text = String(data: data, encoding: .utf8) { return text }
            if file.pathExtension.lowercased() == "lrc", let text = String(data: data, encoding: .windowsCP1252) { return text }
        }
        throw CocoaError(.fileReadInapplicableStringEncoding)
    }

    private static func coordinatedData(at file: URL, relatedTo audioURL: URL) throws -> Data {
        let presenter = RelatedLyricsPresenter(sidecarURL: file, audioURL: audioURL)
        NSFileCoordinator.addFilePresenter(presenter)
        defer { NSFileCoordinator.removeFilePresenter(presenter) }

        var result: Result<Data, any Error>?
        var error: NSError?
        let coordinator = NSFileCoordinator(filePresenter: presenter)
        unsafe coordinator.coordinate(readingItemAt: file, options: .withoutChanges, error: &error) { coordinatedURL in
            result = Result { try readData(at: coordinatedURL) }
        }
        if let error { throw error }
        guard let result else { throw CocoaError(.fileReadUnknown) }
        return try result.get()
    }

    private static func readData(at file: URL) throws -> Data {
        try Task.checkCancellation()
        let info = try file.resourceValues(forKeys: [.isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey])
        guard info.isRegularFile == true, info.isSymbolicLink != true,
              let size = info.fileSize, size > 0, size <= maximumSize else { throw CocoaError(.fileReadCorruptFile) }
        let handle = try FileHandle(forReadingFrom: file)
        defer { try? handle.close() }
        guard let data = try handle.read(upToCount: maximumSize + 1), data.count <= maximumSize else {
            throw CocoaError(.fileReadCorruptFile)
        }
        return data
    }
}

private nonisolated final class RelatedLyricsPresenter: NSObject, NSFilePresenter {
    let primaryPresentedItemURL: URL?
    let presentedItemURL: URL?
    let presentedItemOperationQueue: OperationQueue

    init(sidecarURL: URL, audioURL: URL) {
        primaryPresentedItemURL = audioURL
        presentedItemURL = sidecarURL
        let queue = OperationQueue()
        queue.maxConcurrentOperationCount = 1
        presentedItemOperationQueue = queue
    }
}
