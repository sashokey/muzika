import Foundation

@MainActor
final class LibraryIndexWriter {
    struct Contents: Sendable {
        let sources: [LibrarySource]
        let files: [AudioTrack.ID: IndexedAudioFile]
        let completedAt: Date?
        let issues: [LibraryScanIssue]
        let sidecars: LibrarySidecars?
        var aliases: [String: AudioTrack.ID] = [:]

        func write(to url: URL) throws -> UUID {
            let revision = UUID()
            try LibraryIndexFile.write(.init(
                version: 1, sources: sources, files: Array(files.values),
                lastCompletedScan: completedAt, issues: issues, sidecars: sidecars, revision: revision,
                aliases: aliases.isEmpty ? nil : aliases
            ), to: url)
            return revision
        }
    }

    enum Change {
        case catalog
        case scanDate
        case none
    }

    let url: URL
    private var restoredRevision: UUID?
    private var lastWrite: Task<Result<UUID, any Error>, Never>?
    private let outstanding = DispatchGroup()

    init(url: URL) {
        self.url = url
    }

    func restoreRevision(_ revision: UUID) {
        restoredRevision = revision
    }

    func enqueue(_ contents: Contents, change: Change) -> Task<Result<UUID, any Error>, Never> {
        let previous = lastWrite
        outstanding.enter()
        let write = Task.detached(priority: .utility) { [outstanding, url, restoredRevision] in
            defer { outstanding.leave() }
            let prior = await previous?.value ?? restoredRevision.map { .success($0) }
            return Result {
                if change != .catalog, case let .success(revision) = prior,
                   FileManager.default.fileExists(atPath: url.path) {
                    if change == .scanDate, let date = contents.completedAt {
                        try LibraryIndexFile.saveScanDate(date, for: revision, at: url)
                    }
                    return revision
                }
                return try contents.write(to: url)
            }
        }
        lastWrite = write
        return write
    }

    func flush() {
        outstanding.wait()
    }
}
