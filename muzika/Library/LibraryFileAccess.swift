import Foundation

nonisolated struct LibraryFolderSelection {
    private var leases: [SecurityScopeLease] = []
    private(set) var sources: [LibrarySource] = []
    private(set) var error: String?

    init(_ urls: [URL], excluding registered: [LibrarySource]) {
        var paths = Set(registered.map(\.url.path))
        for url in urls {
            guard url.isFileURL, let lease = SecurityScopeLease(url: url),
                  (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true else {
                error = String(localized: "Select a readable local folder.")
                continue
            }
            guard paths.insert(lease.canonicalURL.path).inserted else { continue }
            leases.append(lease)
            sources.append(LibrarySource(url: url, lease: lease))
        }
    }
}

nonisolated struct LibraryFileAccess {
    typealias SourceUpdate = (previous: LibrarySource, current: LibrarySource)

    let track: AudioTrack
    let sources: [LibrarySource]
    let temporaryLease: SecurityScopeLease?

    func resolve() -> (lease: SecurityScopeLease?, updates: [SourceUpdate]) {
        guard MusicLibraryAccess.currentUser.permittedURL(track.url) != nil else { return (nil, []) }
        let path = track.url.path
        var updates: [SourceUpdate] = []
        let candidates = sources.count > 1
            ? sources.filter { $0.url.containsFile(atPath: path) }.sorted { $0.url.path.count > $1.url.path.count }
            : sources
        for previous in candidates where previous.url.containsFile(atPath: path) {
            var source = previous
            let lease = source.open()
            guard source.url.path == previous.url.path else {
                if temporaryLease == nil { return (nil, updates) }
                continue
            }
            if source != previous { updates.append((previous, source)) }
            if let lease, FileManager.default.isReadableFile(atPath: path), !track.url.needsDownload {
                return (lease, updates)
            }
        }
        if let temporaryLease, FileManager.default.isReadableFile(atPath: path), !track.url.needsDownload {
            return (temporaryLease, updates)
        }
        guard let lease = SecurityScopeLease(url: track.url),
              FileManager.default.isReadableFile(atPath: path), !track.url.needsDownload else { return (nil, updates) }
        return (lease, updates)
    }

    @concurrent
    func readArtwork() async -> (AudioFileMetadata.Artwork?, [SourceUpdate]) {
        guard !Task.isCancelled else { return (nil, []) }
        let result = resolve()
        guard let lease = result.lease, !Task.isCancelled else { return (nil, result.updates) }
        defer { withExtendedLifetime(lease) {} }
        return (await AudioFileMetadata.artwork(at: track.url), result.updates)
    }

    static func checkingAvailability(_ registered: [LibrarySource]) -> [LibrarySource] {
        var checked = registered
        for index in checked.indices {
            var source = checked[index]
            if let lease = source.open(), source.url.path == checked[index].url.path,
               FileManager.default.isReadableFile(atPath: source.url.path),
               (try? source.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                source.report(.ready, count: source.trackCount)
                checked[index] = source
                withExtendedLifetime(lease) {}
            } else {
                checked[index].report(.unavailable, count: checked[index].trackCount)
            }
        }
        return checked
    }
}
