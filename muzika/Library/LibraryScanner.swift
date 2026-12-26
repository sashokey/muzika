import Foundation
import Synchronization

nonisolated struct LibraryFileStamp: Codable, Equatable, Sendable {
    let modifiedAt: Date
    let size: Int
    var fileIdentifier: UInt64? = nil
}

nonisolated extension LibraryFileStamp {
    init?(_ values: URLResourceValues) {
        guard let modifiedAt = values.contentModificationDate, let size = values.fileSize else { return nil }
        self.init(modifiedAt: modifiedAt, size: size, fileIdentifier: values.fileIdentifier)
    }
}

nonisolated struct IndexedAudioFile: Codable, Equatable, Sendable {
    let track: AudioTrack
    let stamp: LibraryFileStamp?
    var metadataVersion: Int? = nil

    func relocated(to url: URL) -> Self {
        Self(track: track.identified(as: track.id, at: url), stamp: stamp, metadataVersion: metadataVersion)
    }
}

nonisolated struct LibrarySidecars: Codable, Sendable {
    private static func ignoresCase(_ url: URL) -> Bool {
        (try? url.resourceValues(forKeys: [.volumeSupportsCaseSensitiveNamesKey]).volumeSupportsCaseSensitiveNames) == false
    }

    struct Item: Sendable {
        let key: String
        let path: String
        let stamp: LibraryFileStamp?
        private(set) var ignoresCase = false

        init(_ url: URL, values: URLResourceValues?) {
            key = url.path
            path = values?.name.map {
                url.deletingLastPathComponent().appending(path: $0, directoryHint: .notDirectory).path
            } ?? key
            stamp = values.flatMap { LibraryFileStamp($0) }
        }

        init?(checking candidate: URL, ignoresCase: Bool) {
            self.ignoresCase = ignoresCase
            key = candidate.path
            let keys: Set<URLResourceKey> = [
                .nameKey, .isRegularFileKey, .isSymbolicLinkKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey
            ]
            let values: URLResourceValues?
            do {
                values = try candidate.resourceValues(forKeys: keys)
            } catch CocoaError.fileReadNoSuchFile, CocoaError.fileNoSuchFile, POSIXError.ENOENT {
                values = nil
            } catch {
                return nil
            }
            if let values, values.isRegularFile == true, values.isSymbolicLink != true {
                let folder = candidate.deletingLastPathComponent()
                path = values.name.map { folder.appending(path: $0, directoryHint: .notDirectory).path } ?? key
                stamp = LibraryFileStamp(values)
            } else {
                path = key
                stamp = nil
            }
        }
    }

    struct Update: Sendable {
        private(set) var artwork: [Item] = []
        private(set) var lyrics: [Item] = []
        var baseline: LibrarySidecars?

        init(artwork: [Item], lyrics: [Item]) {
            self.artwork = artwork
            self.lyrics = lyrics
        }

        init(for records: [TemporaryAudioFile]) {
            var albums: [URL: Bool] = [:]
            for record in records where !record.file.track.isTemporary {
                guard !Task.isCancelled else { return }
                let url = record.file.track.url
                let album = url.deletingLastPathComponent()
                let ignoresCase = albums[album] ?? LibrarySidecars.ignoresCase(album)
                if albums.updateValue(ignoresCase, forKey: album) == nil {
                    for name in AudioFileMetadata.artworkFilenames where !ignoresCase || name == name.lowercased() {
                        let file = album.appending(path: name, directoryHint: .notDirectory)
                        if let item = Item(checking: file, ignoresCase: ignoresCase) { artwork.append(item) }
                    }
                }
                let file = url.deletingPathExtension()
                let stem = ignoresCase ? album.appending(path: file.lastPathComponent.lowercased(), directoryHint: .notDirectory) : file
                for suffix in ignoresCase ? ["lrc", "mlrc"] : ["lrc", "LRC", "mlrc", "MLRC"] {
                    if let item = Item(checking: stem.appendingPathExtension(suffix), ignoresCase: ignoresCase) { lyrics.append(item) }
                }
            }
        }
    }

    private static func foldedName(in path: String) -> String {
        guard let slash = path.lastIndex(of: "/") else { return path }
        let name = path[path.index(after: slash)...]
        let folded = name.lowercased()
        return folded == name ? path : path[...slash] + folded
    }

    struct Reads {
        private var exact: Set<String> = []
        private var folded: Set<String> = []
        private var missingBeforeMigration: Set<String> = []
        private(set) var originalNames: [String: String] = [:]

        mutating func record(_ items: [Item], against files: Files?) {
            for item in items {
                if item.stamp == nil && files?.hasEntries != true { continue }
                let key = LibrarySidecars.foldedName(in: item.key)
                let direct = files?.previous(for: item, ignoringCase: false, observed: originalNames)
                let insensitive = files?.previous(for: item, ignoringCase: true, observed: originalNames)
                if let insensitive, insensitive.path != key { originalNames[key] = insensitive.path }
                if direct?.stamp != item.stamp { exact.insert(item.key) }
                if insensitive?.stamp != item.stamp { folded.insert(key) }
                if item.stamp == nil && files?.spellings == nil { missingBeforeMigration.insert(key) }
            }
        }

        func differs(from item: Item) -> Bool {
            guard item.ignoresCase else { return exact.contains(item.key) }
            return folded.contains(item.key) || (item.stamp != nil && missingBeforeMigration.contains(item.key))
        }
    }

    struct Files: Codable, Sendable {
        private var stamps: [String: LibraryFileStamp]? = [:]
        private(set) var spellings: [String: String]? = [:]

        var hasEntries: Bool { stamps?.isEmpty == false }

        func previous(
            for item: Item, ignoringCase: Bool, observed: [String: String]
        ) -> (path: String, stamp: LibraryFileStamp)? {
            let key = ignoringCase ? LibrarySidecars.foldedName(in: item.key) : item.key
            if let stamp = stamps?[key] { return (key, stamp) }
            guard ignoringCase else { return nil }
            let original = spellings?[key] ?? observed[key] ?? item.path
            guard let stamp = stamps?[original] else { return nil }
            return (original, stamp)
        }

        mutating func indexOriginalSpellings() {
            guard spellings == nil else { return }
            spellings = [:]
            guard let stamps else { return }
            for path in stamps.keys {
                let key = LibrarySidecars.foldedName(in: path)
                if key != path { spellings?[key] = path }
            }
        }

        mutating func add(_ url: URL, values: URLResourceValues) {
            guard let stamp = LibraryFileStamp(values) else {
                stamps = nil
                return
            }
            let path = url.path
            let key = LibrarySidecars.foldedName(in: path)
            stamps?[key != path && LibrarySidecars.ignoresCase(url) ? key : path] = stamp
        }

        func matches(_ previous: Self?) -> Bool {
            stamps != nil && stamps == previous?.stamps
        }

        mutating func retain(where matches: (String) -> Bool) {
            stamps = stamps?.filter { matches($0.key) }
            spellings = spellings?.filter { matches($0.value) }
        }

        mutating func apply(_ items: [Item], loaded: Reads) -> [Item] {
            var changes: [Item] = []
            if stamps == nil && !items.isEmpty { stamps = [:] }
            for item in items {
                let prior = previous(for: item, ignoringCase: item.ignoresCase, observed: loaded.originalNames)
                if let prior, prior.path != item.key {
                    spellings?[item.key] = nil
                    stamps?[prior.path] = nil
                    stamps?[item.key] = prior.stamp
                }
                if prior?.stamp == item.stamp && !loaded.differs(from: item) { continue }
                stamps?[item.key] = item.stamp
                changes.append(item)
            }
            return changes
        }
    }

    private(set) var artwork = Files()
    private(set) var lyrics = Files()

    fileprivate func prepared(for moves: SourceMoves) -> Self? {
        guard !moves.isEmpty || artwork.spellings == nil || lyrics.spellings == nil else { return nil }
        var result = self
        if !moves.isEmpty { result.retain { !moves.affects($0) } }
        result.artwork.indexOriginalSpellings()
        result.lyrics.indexOriginalSpellings()
        return result
    }

    mutating func apply(_ update: Update, loadedArtwork: Reads, loadedLyrics: Reads) -> Update {
        Update(artwork: artwork.apply(update.artwork, loaded: loadedArtwork),
               lyrics: lyrics.apply(update.lyrics, loaded: loadedLyrics))
    }

    @concurrent
    func rechecking(_ updates: [Update], in sources: [LibrarySource]) async -> Self {
        let opened = sources.map { OpenedSource($0, access: .currentUser) }
        defer { withExtendedLifetime(opened) {} }
        func latest(_ item: Item) -> Item {
            Item(checking: URL(filePath: item.key, directoryHint: .notDirectory), ignoresCase: item.ignoresCase) ?? item
        }
        var result = self
        for update in updates {
            if Task.isCancelled { break }
            _ = result.artwork.apply(update.artwork.map(latest), loaded: Reads())
            _ = result.lyrics.apply(update.lyrics.map(latest), loaded: Reads())
        }
        return result
    }

    mutating func retain(where matches: (String) -> Bool) {
        artwork.retain(where: matches)
        lyrics.retain(where: matches)
    }

    mutating func record(_ url: URL, suffix: String, values: URLResourceValues) {
        switch suffix {
        case "jpg", "jpeg", "png":
            let name = url.deletingPathExtension().lastPathComponent.lowercased()
            if ["cover", "folder", "front"].contains(name) { artwork.add(url, values: values) }
        case "lrc", "mlrc":
            lyrics.add(url, values: values)
        default:
            break
        }
    }
}

nonisolated struct LibraryScanReport: Sendable {
    var aliases: [String: AudioTrack.ID] = [:]
    var sources: [LibrarySource] = []
    var files: [String: IndexedAudioFile] = [:]
    var sidecars = LibrarySidecars()
    var errors = LibraryReadErrors()

    mutating func preserveRelocations(_ moved: Set<UUID>, sources current: [LibrarySource],
                                      files existing: [String: IndexedAudioFile], aliases known: [String: String],
                                      issues: [LibraryScanIssue]) {
        guard !moved.isEmpty else { return }
        var roots: [URL] = []
        for index in sources.indices where moved.contains(sources[index].id) {
            guard let source = current.first(where: { $0.id == sources[index].id }),
                  source.url.path != sources[index].url.path else { continue }
            roots.append(contentsOf: [sources[index].url, source.url])
            sources[index] = source
        }
        guard !roots.isEmpty else { return }
        func affected(_ path: String) -> Bool { roots.contains { $0.path == path || $0.containsFile(atPath: path) } }
        files = files.filter { !affected($0.value.track.url.path) }
        for (id, file) in existing where affected(file.track.url.path) { files[id] = file }
        aliases = aliases.filter { !affected($0.key) }
        for (path, id) in known where affected(path) { aliases[path] = id }
        sidecars.retain { !affected($0) }
        errors.restoreIssues(issues, matching: affected)
        updateCounts()
    }

    mutating func updateCounts() {
        for index in sources.indices {
            let source = sources[index]
            let count = files.values.count { source.url.containsFile(atPath: $0.track.url.path) }
            sources[index].report(source.status, count: count)
        }
    }
}

nonisolated struct LibraryScanProgress: Equatable, Sendable {
    var completedSources = 0
    let totalSources: Int
    var checkedFiles = 0
    var currentSourceName: String?
}

nonisolated enum LibraryScanMode: Equatable, Sendable {
    case index, force, cleanup
}

nonisolated final class LibraryScanControl: Sendable {
    private struct State {
        var isPaused = false
        var waiter: CheckedContinuation<Void, Never>?
    }

    private let state = Mutex(State())

    func pause() {
        state.withLock { $0.isPaused = true }
    }

    func resume() {
        let waiter = state.withLock { state in
            state.isPaused = false
            defer { state.waiter = nil }
            return state.waiter
        }
        waiter?.resume()
    }

    func checkpoint() async -> Bool {
        while state.withLock({ $0.isPaused }) && !Task.isCancelled {
            await withCheckedContinuation { continuation in
                let willWait = state.withLock { state in
                    guard state.isPaused else { return false }
                    state.waiter = continuation
                    return true
                }
                if !willWait { continuation.resume() }
            }
        }
        return !Task.isCancelled
    }
}

nonisolated struct TemporaryAudioFile: Sendable {
    let file: IndexedAudioFile
    let lease: SecurityScopeLease
}

nonisolated struct LibraryScanIssue: Identifiable, Codable, Equatable, Sendable {
    let sourceID: UUID?
    let url: URL
    let message: String

    var id: String { [sourceID?.uuidString ?? "", url.path, message].joined(separator: "\u{0}") }

    var localizedMessage: String { Self.localize(message) }

    static func localize(_ message: String) -> String {
        switch message {
        case "The item is not available offline.":
            String(localized: "The item is not available offline.")
        case "The folder is unavailable.":
            String(localized: "The folder is unavailable.")
        case "The item is unavailable.":
            String(localized: "The item is unavailable.")
        case "Unsupported audio file type.":
            String(localized: "Unsupported audio file type.")
        case "Select a local audio file or folder.":
            String(localized: "Select a local audio file or folder.")
        case "The folder could not be read.":
            String(localized: "The folder could not be read.")
        case "The file does not contain a playable audio stream.":
            String(localized: "The file does not contain a playable audio stream.")
        default:
            if let status = audioStatus(in: message) {
                String(localized: "The audio file could not be opened (\(status)).")
            } else {
                message
            }
        }
    }

    private static func audioStatus(in message: String) -> Int? {
        let prefix = "The audio file could not be opened ("
        let suffix = ")."
        guard message.hasPrefix(prefix), message.hasSuffix(suffix) else { return nil }
        return Int(message.dropFirst(prefix.count).dropLast(suffix.count))
    }
}

nonisolated struct LibraryReadErrors: Sendable {
    var source: LibrarySource?
    private(set) var issues: [LibraryScanIssue] = []
    private(set) var offlineItems: Set<String> = []
    var count: Int { issues.count }

    mutating func add(_ url: URL, _ message: String) {
        issues.append(LibraryScanIssue(sourceID: source?.id, url: url, message: message))
    }

    mutating func restoreIssues(_ previous: [LibraryScanIssue], matching affected: (String) -> Bool) {
        issues.removeAll { affected($0.url.path) }
        issues.append(contentsOf: previous.filter { affected($0.url.path) })
    }

    mutating func add(_ url: URL, _ error: any Error) {
        add(url, (error as? AudioFileMetadata.ReadError)?.message ?? error.localizedDescription)
    }

    mutating func skipOffline(_ url: URL) {
        if offlineItems.insert(url.canonicalized.path).inserted {
            add(url, "The item is not available offline.")
        }
    }

    func isOffline(_ path: String) -> Bool {
        var current = path
        while !current.isEmpty {
            if offlineItems.contains(current) { return true }
            guard let slash = current.lastIndex(of: "/") else { return false }
            current.removeSubrange(slash...)
        }
        return offlineItems.contains("/")
    }

    var summary: String? {
        guard count > 0 else { return nil }
        let header = count == 1 ? String(localized: "Could not read 1 item.")
            : String(localized: "Could not read \(count) items.")
        let examples = issues.prefix(3).map { String(localized: "\($0.url.lastPathComponent): \($0.localizedMessage)") }
        return ([header] + examples).joined(separator: "\n")
    }
}

private nonisolated struct OpenedSource {
    let original: URL
    let source: LibrarySource
    let lease: SecurityScopeLease?

    init(_ registered: LibrarySource, access: MusicLibraryAccess) {
        original = registered.url
        var resolved = registered
        if !access.contains(original), let opened = resolved.open(), !access.contains(opened.canonicalURL) {
            source = resolved
            lease = opened
        } else {
            source = registered
            lease = nil
        }
    }
}

nonisolated struct CatalogRelocation: Sendable {
    let sources: [LibrarySource]
    let files: [AudioTrack.ID: IndexedAudioFile]
    let aliases: [String: AudioTrack.ID]
    let issues: [LibraryScanIssue]
    let moved: Set<UUID>
}

private nonisolated struct SourceMoves {
    private let moves: [OpenedSource]

    init(_ sources: [OpenedSource]) {
        moves = sources.filter { $0.original.path != $0.source.url.path }
            .sorted { $0.original.path.count > $1.original.path.count }
    }

    var isEmpty: Bool { moves.isEmpty }

    func affects(_ path: String) -> Bool {
        moves.contains { $0.original.containsFile(atPath: path) || $0.source.url.containsFile(atPath: path) }
    }

    func relocating(_ aliases: [String: AudioTrack.ID]) -> [String: AudioTrack.ID] {
        guard !isEmpty else { return aliases }
        var result: [String: AudioTrack.ID] = [:]
        for (path, id) in aliases {
            let url = URL(filePath: path, directoryHint: .notDirectory)
            if let target = destination(of: url) {
                if target.path != id { result[target.path] = id }
            } else if result[path] == nil {
                result[path] = id
            }
        }
        return result
    }

    func relocation(of sources: [LibrarySource], catalog: ScannedFiles,
                    issues: [LibraryScanIssue]) -> CatalogRelocation? {
        guard !isEmpty else { return nil }
        var changed: [UUID: LibrarySource] = [:]
        var recoveredRoots = Set<String>()
        for move in moves {
            var source = move.source
            let url = source.url
            let ready = FileManager.default.isReadableFile(atPath: url.path) &&
                (try? url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true
            let count = catalog.byPath.keys.count { url.containsFile(atPath: $0) }
            source.report(ready ? .ready : .unavailable, count: count)
            if ready { recoveredRoots.insert(move.original.path) }
            changed[source.id] = source
        }
        let relocated = issues.compactMap { issue -> LibraryScanIssue? in
            guard !recoveredRoots.contains(issue.url.path) else { return nil }
            return LibraryScanIssue(sourceID: issue.sourceID, url: destination(of: issue.url) ?? issue.url,
                                    message: issue.message)
        }
        return CatalogRelocation(
            sources: sources.map { changed[$0.id] ?? $0 },
            files: Dictionary(uniqueKeysWithValues: catalog.byPath.values.lazy.map { ($0.track.id, $0) }),
            aliases: catalog.identity.aliases, issues: relocated, moved: Set(changed.keys)
        )
    }

    func destination(of url: URL) -> URL? {
        guard !moves.isEmpty else { return nil }
        let path = url.path
        guard let move = moves.first(where: { $0.original.containsFile(atPath: path) }) else { return nil }
        let relative = path.dropFirst(move.original.path.count).drop(while: { $0 == "/" })
        return move.source.url.appending(path: String(relative), directoryHint: .notDirectory)
    }
}

private nonisolated struct ScannedFiles {
    let identity: TrackIdentity
    let byPath: [String: IndexedAudioFile]

    init(_ files: [AudioTrack.ID: IndexedAudioFile], aliases: [String: AudioTrack.ID], moves: SourceMoves) {
        var located: [String: IndexedAudioFile] = [:]
        located.reserveCapacity(files.count)
        for file in files.values {
            let path = file.track.url.path
            guard let url = moves.destination(of: file.track.url) else {
                if located[path] == nil { located[path] = file }
                continue
            }
            located[url.path] = file.relocated(to: url)
        }
        byPath = located
        identity = TrackIdentity(remembering: moves.relocating(aliases), locations: located)
    }
}

nonisolated enum LibraryScanner {
    private static let metadataVersion = 4

    private static func canReuseMetadata(_ file: IndexedAudioFile) -> Bool {
        if file.metadataVersion == metadataVersion { return true }
        return file.metadataVersion == 3 && file.track.audioCodec != .flac
    }

    static func scan(
        _ sources: [LibrarySource],
        reusing previous: [String: IndexedAudioFile],
        aliases: [String: AudioTrack.ID] = [:],
        priorIssues: [LibraryScanIssue] = [],
        mode: LibraryScanMode = .index,
        musicAccess: MusicLibraryAccess = .currentUser,
        control: LibraryScanControl = LibraryScanControl(),
        onProgress: @Sendable (LibraryScanProgress) async -> Void = { _ in }
    ) async -> LibraryScanReport {
        var report = LibraryScanReport()
        let opened = sources.map { OpenedSource($0, access: musicAccess) }
        let moves = SourceMoves(opened)
        let catalog = ScannedFiles(previous, aliases: aliases, moves: moves)
        report.aliases = catalog.identity.aliases
        let unresolved = Dictionary(grouping: priorIssues) { (moves.destination(of: $0.url) ?? $0.url).path }
        var seenPaths: Set<String> = []
        var readableRoots: [URL] = []
        var protectedRoots: [URL] = []
        var progress = LibraryScanProgress(totalSources: sources.count)
        let clock = ContinuousClock()
        var lastUpdate = clock.now
        let scannedAt = Date()
        for location in opened {
            guard await control.checkpoint() else { return report }
            var source = location.source
            report.errors.source = source
            progress.currentSourceName = source.name
            await onProgress(progress)
            if let lease = location.lease,
               FileManager.default.isReadableFile(atPath: source.url.path),
               (try? source.url.resourceValues(forKeys: [.isDirectoryKey]).isDirectory) == true {
                let previousReadErrorCount = report.errors.count - report.errors.offlineItems.count
                let children = await audioFiles(
                    in: lease.canonicalURL, errors: &report.errors, musicAccess: musicAccess, control: control
                ) { url, suffix, values in
                    report.sidecars.record(url, suffix: suffix, values: values)
                }
                if previousReadErrorCount == report.errors.count - report.errors.offlineItems.count {
                    readableRoots.append(source.url)
                } else {
                    protectedRoots.append(source.url)
                }
                for candidate in children {
                    guard await control.checkpoint() else { return report }
                    let path = candidate.url.path
                    guard source.url.containsFile(atPath: path), seenPaths.insert(path).inserted else { continue }
                    let prior = catalog.byPath[path]
                    let id = prior?.track.id ?? catalog.identity.id(for: path)
                    if id != path { report.aliases[path] = id }
                    if mode == .cleanup {
                        report.files[id] = prior
                        for issue in unresolved[path] ?? [] {
                            report.errors.add(candidate.url, issue.message)
                        }
                    } else {
                        do {
                            report.files[id] = try await indexed(
                                candidate, id: id,
                                previous: prior,
                                addedAt: scannedAt,
                                isTemporary: false,
                                force: mode == .force
                            )
                        } catch is CancellationError {
                            return report
                        } catch {
                            report.files[id] = prior
                            report.errors.add(candidate.url, error)
                        }
                    }
                    progress.checkedFiles += 1
                    let now = clock.now
                    if lastUpdate.duration(to: now) >= .milliseconds(200) {
                        lastUpdate = now
                        await onProgress(progress)
                    }
                }
                source.report(.ready, count: 0)
                withExtendedLifetime(lease) {}
            } else {
                protectedRoots.append(source.url)
                source.report(.unavailable, count: 0)
                report.errors.add(source.url, "The folder is unavailable.")
            }
            report.sources.append(source)
            progress.completedSources += 1
        }
        guard await control.checkpoint() else { return report }
        let checked = LibraryFileAccess.checkingAvailability(report.sources)
        for index in checked.indices where report.sources[index].status == .ready && checked[index].status == .unavailable {
            let source = checked[index]
            protectedRoots.append(source.url)
            report.sources[index] = source
            report.errors.source = source
            report.errors.add(source.url, "The folder is unavailable.")
        }
        func fullyReadable(_ id: String) -> Bool {
            let readableDepth = readableRoots.lazy.filter { $0.containsFile(atPath: id) }.map { $0.path.count }.max() ?? -1
            let protectedDepth = protectedRoots.lazy.filter { $0.containsFile(atPath: id) }.map { $0.path.count }.max() ?? -1
            return readableDepth > protectedDepth
        }
        if !protectedRoots.isEmpty {
            for (path, file) in catalog.byPath where report.files[file.track.id] == nil {
                if protectedRoots.contains(where: { $0.containsFile(atPath: path) }), !fullyReadable(path) {
                    report.files[file.track.id] = file
                }
            }
        }
        if !report.errors.offlineItems.isEmpty {
            report.files = report.files.filter { !report.errors.isOffline($0.value.track.url.path) }
        }
        report.updateCounts()
        progress.currentSourceName = nil
        await onProgress(progress)
        return report
    }

    @concurrent
    static func scanTemporary(
        _ urls: [URL],
        permanent: [String: IndexedAudioFile],
        sources: [LibrarySource],
        sidecars: LibrarySidecars?,
        aliases: [String: AudioTrack.ID] = [:],
        issues: [LibraryScanIssue] = [],
        musicAccess: MusicLibraryAccess = .currentUser
    ) async -> (files: [TemporaryAudioFile], errors: LibraryReadErrors, relocation: CatalogRelocation?, sidecars: LibrarySidecars.Update) {
        let opened = sources.map { OpenedSource($0, access: musicAccess) }
        defer { withExtendedLifetime(opened) {} }
        let moves = SourceMoves(opened)
        let catalog = ScannedFiles(permanent, aliases: aliases, moves: moves)
        var files: [TemporaryAudioFile] = []
        var errors = LibraryReadErrors()
        var seen: Set<String> = []
        let openedAt = Date()
        for url in urls {
            if Task.isCancelled { break }
            guard url.isFileURL, !musicAccess.contains(url), let lease = SecurityScopeLease(url: url),
                  !musicAccess.contains(lease.canonicalURL) else {
                errors.add(url, "The item is unavailable.")
                continue
            }
            guard !url.needsDownload else {
                errors.skipOffline(url)
                continue
            }
            let children = await audioFiles(in: lease.canonicalURL, errors: &errors, musicAccess: musicAccess)
            for candidate in children {
                if Task.isCancelled { break }
                let path = candidate.url.path
                guard seen.insert(path).inserted else { continue }
                do {
                    let prior = catalog.byPath[path]
                    let file = try await indexed(
                        candidate, id: prior?.track.id ?? catalog.identity.id(for: path),
                        previous: prior, addedAt: openedAt, isTemporary: prior == nil
                    )
                    files.append(TemporaryAudioFile(file: file, lease: lease))
                } catch is CancellationError {
                    break
                } catch {
                    errors.add(candidate.url, error)
                }
            }
        }
        var refreshed = LibrarySidecars.Update(for: files)
        if !moves.isEmpty || files.contains(where: { !$0.file.track.isTemporary }) {
            refreshed.baseline = sidecars?.prepared(for: moves)
        }
        return (files, errors, moves.relocation(of: sources, catalog: catalog, issues: issues), refreshed)
    }

    private struct Candidate {
        let url: URL
        let stamp: LibraryFileStamp?
    }

    private static func audioFiles(
        in root: URL,
        errors: inout LibraryReadErrors,
        musicAccess: MusicLibraryAccess,
        control: LibraryScanControl? = nil,
        onSidecar: (URL, String, URLResourceValues) -> Void = { _, _, _ in }
    ) async -> [Candidate] {
        let keys: Set<URLResourceKey> = [
            .isDirectoryKey, .isRegularFileKey, .fileSizeKey, .contentModificationDateKey, .fileIdentifierKey,
            .ubiquitousItemDownloadingStatusKey, .isPackageKey, .isSymbolicLinkKey
        ]
        do {
            let values = try root.resourceValues(forKeys: keys)
            guard !root.needsDownload(status: values.ubiquitousItemDownloadingStatus) else {
                errors.skipOffline(root)
                return []
            }
            if values.isRegularFile == true {
                guard AudioFileMetadata.supportedExtensions.contains(root.pathExtension.lowercased()) else {
                    errors.add(root, "Unsupported audio file type.")
                    return []
                }
                return [candidate(at: root, values: values)]
            }
            guard values.isDirectory == true else {
                errors.add(root, "Select a local audio file or folder.")
                return []
            }
        } catch {
            errors.add(root, error)
            return []
        }

        var candidates: [Candidate] = []
        var seen: Set<String> = []
        var visited = 0
        var pending = [root]
        while let directory = pending.popLast() {
            if Task.isCancelled { break }
            let children: [URL]
            do {
                children = try FileManager.default.contentsOfDirectory(
                    at: directory, includingPropertiesForKeys: [], options: [.skipsHiddenFiles]
                )
            } catch {
                errors.add(directory, error)
                continue
            }
            for child in children {
                if Task.isCancelled { break }
                visited += 1
                if visited.isMultiple(of: 128), let control, !(await control.checkpoint()) { break }
                guard !musicAccess.contains(child) else { continue }
                do {
                    let values = try child.resourceValues(forKeys: keys)
                    guard values.isSymbolicLink != true else { continue }
                    if values.isRegularFile == true {
                        let suffix = child.pathExtension.lowercased()
                        guard AudioFileMetadata.supportedExtensions.contains(suffix) else {
                            onSidecar(child, suffix, values)
                            continue
                        }
                    } else if values.isDirectory != true {
                        continue
                    }
                    if child.needsDownload(status: values.ubiquitousItemDownloadingStatus) {
                        errors.skipOffline(child)
                    } else if values.isDirectory == true {
                        if values.isPackage != true { pending.append(child) }
                    } else {
                        let candidate = candidate(at: child, values: values)
                        if seen.insert(candidate.url.path).inserted { candidates.append(candidate) }
                    }
                } catch {
                    errors.add(child, error)
                }
            }
        }
        return candidates.sorted { $0.url.path.localizedStandardCompare($1.url.path) == .orderedAscending }
    }

    private static func candidate(at url: URL, values: URLResourceValues) -> Candidate {
        Candidate(url: url.canonicalized, stamp: LibraryFileStamp(values))
    }

    private static func indexed(
        _ candidate: Candidate,
        id: AudioTrack.ID,
        previous: IndexedAudioFile?,
        addedAt: Date,
        isTemporary: Bool,
        force: Bool = false
    ) async throws -> IndexedAudioFile {
        if !force, let previous, canReuseMetadata(previous),
           let stamp = candidate.stamp, stamp == previous.stamp {
            return previous
        }
        let track = try await AudioFileMetadata.read(
            candidate.url,
            addedAt: previous?.track.addedAt ?? addedAt,
            isTemporary: isTemporary
        )
        return IndexedAudioFile(track: track.identified(as: id, at: candidate.url),
                                stamp: candidate.stamp, metadataVersion: metadataVersion)
    }
}
