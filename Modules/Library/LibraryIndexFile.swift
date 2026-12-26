import Foundation

nonisolated enum LibraryIndexFile {
    struct Snapshot: Codable {
        let version: Int?
        let sources: [LibrarySource]
        let files: [IndexedAudioFile]
        var lastCompletedScan: Date?
        let issues: [LibraryScanIssue]?
        var sidecars: LibrarySidecars? = nil
        var revision: UUID? = nil
        var aliases: [String: AudioTrack.ID]? = nil
    }

    private struct ScanDate: Codable {
        let revision: UUID
        let date: Date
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
        var snapshot = try decoder.decode(Snapshot.self, from: data)
        if let revision = snapshot.revision,
           let bytes = try? Data(contentsOf: url.appendingPathExtension("scan")),
           let stamp = try? decoder.decode(ScanDate.self, from: bytes), stamp.revision == revision {
            snapshot.lastCompletedScan = stamp.date
        }
        return .snapshot(snapshot, requiresMigration: version == 0)
    }

    static func saveScanDate(_ date: Date, for revision: UUID, at url: URL) throws {
        let stamp = ScanDate(revision: revision, date: date)
        try JSONEncoder().encode(stamp).write(to: url.appendingPathExtension("scan"), options: .atomic)
    }

    static func write(_ snapshot: Snapshot, to url: URL) throws {
        try FileManager.default.createDirectory(at: url.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(snapshot).write(to: url, options: [.atomic])
    }
}
