import Foundation

nonisolated enum LibraryIndexFile {
    struct Snapshot: Codable {
        let version: Int?
        let sources: [LibrarySource]
        let files: [IndexedAudioFile]
        let lastCompletedScan: Date?
        let issues: [LibraryScanIssue]?
        var sidecars: LibrarySidecars? = nil
    }

    enum ReadResult {
        case missing
        case snapshot(Snapshot, requiresMigration: Bool)
        case unsupported(Int)
    }

    private struct Header: Decodable {
        let version: Int?
    }

    static func read(from url: URL) throws -> ReadResult {
        let data: Data
        do {
            data = try Data(contentsOf: url)
        } catch CocoaError.fileReadNoSuchFile {
            return .missing
        }
        let decoder = JSONDecoder()
        let version = try decoder.decode(Header.self, from: data).version ?? 0
        guard (0...1).contains(version) else { return .unsupported(version) }
        let snapshot = try decoder.decode(Snapshot.self, from: data)
        return .snapshot(snapshot, requiresMigration: version == 0)
    }

    static func write(_ snapshot: Snapshot, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic])
    }
}
