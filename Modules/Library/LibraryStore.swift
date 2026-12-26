import Darwin
import Foundation
import Observation

@MainActor
@Observable
final class LibraryStore {
    private(set) var tracks: [AudioTrack] = []
    private(set) var sources: [LibrarySource] = []
    private let scans = LibraryScanCoordinator()
    var isScanning: Bool { scans.isScanning }
    var isScanPaused: Bool { scans.isPaused }
    var scanProgress: LibraryScanProgress? { scans.progress }
    private(set) var scanError: String?
    private(set) var scanIssues: [LibraryScanIssue] = []
    private(set) var lastCompletedScan: Date?
    private(set) var revision = 0
    @ObservationIgnored var onCatalogChange: (() -> Void)?
    private(set) var lyricsRevision = 0 {
        didSet { loadedLyrics = LibrarySidecars.Reads() }
    }
    private(set) var temporaryError: String?
    let artworkCache = LibraryArtworkCache()

    var artworkCacheBytes: Int { artworkCache.byteCount }
    var artworkCacheCount: Int { artworkCache.count }
    var artworkRevision: Int { artworkCache.revision }

    @ObservationIgnored private let writer: LibraryIndexWriter
    private var files: [String: IndexedAudioFile] = [:]
    private var temporaryFiles: [String: TemporaryAudioFile] = [:]
    @ObservationIgnored private var sourceWatcher: LibrarySourceWatcher?
    @ObservationIgnored private var canWriteIndex = false
    @ObservationIgnored private var sidecars: LibrarySidecars?
    @ObservationIgnored private var loadedLyrics = LibrarySidecars.Reads()
    @ObservationIgnored private var loadedArtwork = LibrarySidecars.Reads()
    @ObservationIgnored private var aliases: [String: AudioTrack.ID] = [:]
    @ObservationIgnored private var catalogGeneration = 0

    var hasIndexedTracks: Bool { !files.isEmpty }

    var sessionTracks: [AudioTrack] {
        guard !temporaryFiles.isEmpty else { return tracks }
        let opened = temporaryFiles.compactMap { id, record in
            files[id] == nil ? record.file.track : nil
        }
        return tracks + Self.newestFirst(opened)
    }

    convenience init() {
        _ = setiopolicy_np(IOPOL_TYPE_VFS_MATERIALIZE_DATALESS_FILES, IOPOL_SCOPE_PROCESS, IOPOL_MATERIALIZE_DATALESS_FILES_OFF)
        let store = URL.applicationSupportDirectory
            .appending(path: "muzika", directoryHint: .isDirectory)
            .appending(path: "library.json")
        self.init(storageURL: store, watchSources: true)
    }

    init(storageURL: URL, watchSources: Bool = false) {
        writer = LibraryIndexWriter(url: storageURL)
        restore()
        if watchSources { startWatchingSources() }
    }

    func addSource(_ url: URL) async {
        await addSources([url])
    }

    func addSources(_ urls: [URL]) async {
        guard canWriteIndex else { return }
        let selection = LibraryFolderSelection(urls, excluding: sources)
        guard !selection.sources.isEmpty else {
            if let error = selection.error { scanError = error }
            return
        }
        defer { withExtendedLifetime(selection) {} }
        sources.append(contentsOf: selection.sources)
        sourceWatcher?.watch(sources)
        persist()
        await runScan(mode: .index, initialError: selection.error)
    }

    func removeSource(_ source: LibrarySource) {
        guard sources.contains(where: { $0.id == source.id }) else { return }
        sources.removeAll { $0.id == source.id }
        scanIssues.removeAll { $0.sourceID == source.id }
        sourceWatcher?.watch(sources)
        sidecars?.retain(where: containsRegisteredTrack)
        publish(files.filter { containsRegisteredTrack($0.value.track.url.path) })
        if sources.isEmpty {
            cancelScan()
            scanError = nil
        }
        persist()
    }

    func rescan(force: Bool = false) async {
        await runScan(mode: force ? .force : .index)
    }

    func cleanupMissingFiles() async {
        await runScan(mode: .cleanup)
    }

    func pauseScan() { scans.pause() }

    func resumeScan() { scans.resume() }

    func cancelScan() {
        if scans.isSaving { persist() }
        scans.cancel()
    }

    private func runScan(mode: LibraryScanMode, initialError: String? = nil) async {
        guard canWriteIndex, !sources.isEmpty else { return }
        if scans.isSaving { persist() }
        scanError = initialError
        let priorIssues = mode == .cleanup ? scanIssues : []
        await scans.run(sources, files: files, aliases: aliases, priorIssues: priorIssues, mode: mode) { report, control in
            var report = report
            report.preserveRelocations(scans.movedSources, sources: sources, files: files, aliases: aliases, issues: scanIssues)
            if !scans.sidecarUpdates.isEmpty {
                report.sidecars = await report.sidecars.rechecking(scans.sidecarUpdates, in: report.sources)
                guard scans.isCurrent(control), !Task.isCancelled else { return }
            }
            await finishScan(report, mode: mode, control: control)
        }
    }

    private func finishScan(_ report: LibraryScanReport, mode: LibraryScanMode, control: LibraryScanControl) async {
        let currentIDs = Set(sources.map(\.id))
        let scannedSources = report.sources.filter { currentIDs.contains($0.id) }
        let indexedFiles = scannedSources.count == report.sources.count ? report.files : report.files.filter { _, file in
            scannedSources.contains { $0.url.containsFile(atPath: file.track.url.path) }
        }
        var scannedSidecars = report.sidecars
        if scannedSources.count != report.sources.count { scannedSidecars.retain(where: containsRegisteredTrack) }
        let issues = report.errors.issues.filter { $0.sourceID.map(currentIDs.contains) ?? true }
        let completedAt = mode == .cleanup ? lastCompletedScan : Date()
        let catalogChanged = sources != scannedSources || files != indexedFiles
        let artworkChanged = !scannedSidecars.artwork.matches(sidecars?.artwork)
        let lyricsChanged = !scannedSidecars.lyrics.matches(sidecars?.lyrics)
        let needsSnapshot = catalogChanged || artworkChanged || lyricsChanged || issues != scanIssues || aliases != report.aliases
        let change: LibraryIndexWriter.Change = needsSnapshot ? .catalog : (mode == .cleanup ? .none : .scanDate)
        if let summary = report.errors.summary { appendScanError(summary) }
        let contents = LibraryIndexWriter.Contents(sources: scannedSources, files: indexedFiles,
                                                   completedAt: completedAt, issues: issues, sidecars: scannedSidecars,
                                                   aliases: report.aliases)
        let saved = await writer.enqueue(contents, change: change).value
        guard scans.isCurrent(control), currentIDs == Set(sources.map(\.id)), acceptWrite(saved) else { return }
        aliases = report.aliases
        if catalogChanged {
            sources = scannedSources
            publish(indexedFiles)
        } else {
            if artworkChanged || lyricsChanged { catalogGeneration &+= 1 }
            if mode == .force || artworkChanged { clearArtworkCache() }
            if mode == .force || lyricsChanged { lyricsRevision &+= 1 }
        }
        sidecars = scannedSidecars
        scanIssues = issues
        lastCompletedScan = completedAt
        sourceWatcher?.watch(sources)
    }

    func clearIndex() {
        guard canWriteIndex else { return }
        cancelScan()
        for index in sources.indices {
            sources[index].report(sources[index].status, count: 0)
        }
        sidecars = nil
        publish([:])
        scanError = nil
        scanIssues = []
        persist()
    }

    func indexTemporary(_ urls: [URL]) async -> [AudioTrack] {
        temporaryError = nil
        while !Task.isCancelled {
            let generation = catalogGeneration
            let registered = sources
            let result = await LibraryScanner.scanTemporary(
                urls, permanent: files, sources: registered, sidecars: sidecars, aliases: aliases, issues: scanIssues
            )
            while scans.isSaving {
                await withCheckedContinuation { continuation in
                    scans.afterPublication { continuation.resume() }
                }
            }
            guard !Task.isCancelled else { return [] }
            guard generation == catalogGeneration, registered == sources else { continue }
            temporaryError = result.errors.summary
            return applyOpen(result.files, relocation: result.relocation, refreshed: result.sidecars)
        }
        return []
    }

    private func applyOpen(
        _ records: [TemporaryAudioFile], relocation: CatalogRelocation?, refreshed: LibrarySidecars.Update
    ) -> [AudioTrack] {
        if let relocation {
            sources = relocation.sources
            scanIssues = relocation.issues
            aliases = relocation.aliases
            scans.recordRelocation(relocation.moved)
            sourceWatcher?.watch(sources)
        }
        let catalog = relocation?.files ?? files
        var updates: [AudioTrack.ID: IndexedAudioFile] = [:]
        for record in records where !record.file.track.isTemporary {
            let id = record.file.track.id
            if let old = catalog[id], old.track.url == record.file.track.url, old != record.file {
                updates[id] = record.file
                scans.recordReplacement(record.file)
            }
        }
        if let baseline = refreshed.baseline { sidecars = baseline }
        if sidecars == nil { sidecars = LibrarySidecars() }
        let changes = sidecars?.apply(refreshed, loadedArtwork: loadedArtwork, loadedLyrics: loadedLyrics)
        let artworkChanged = changes?.artwork.isEmpty == false
        let lyricsChanged = changes?.lyrics.isEmpty == false
        if let changes, artworkChanged || lyricsChanged { scans.recordSidecars(changes) }
        if relocation != nil || !updates.isEmpty {
            publish(updates.isEmpty ? catalog : catalog.merging(updates) { _, replacement in replacement })
            persist()
        } else {
            let reopened = records.contains { temporaryFiles[$0.file.track.id] != nil }
            if reopened || artworkChanged { clearArtworkCache() }
            if reopened || lyricsChanged { lyricsRevision &+= 1 }
            if artworkChanged || lyricsChanged {
                catalogGeneration &+= 1
                persist()
            }
        }
        return records.compactMap { record in
            let id = record.file.track.id
            if let current = files[id] {
                guard current.track.url.path == record.file.track.url.path else {
                    temporaryError = String(localized: "The item is unavailable.")
                    return nil
                }
                return current.track
            }
            var track = record.file.track
            track.isTemporary = true
            let sessionFile = IndexedAudioFile(
                track: track, stamp: record.file.stamp, metadataVersion: record.file.metadataVersion
            )
            temporaryFiles[id] = TemporaryAudioFile(file: sessionFile, lease: record.lease)
            return track
        }
    }

    func fileStamp(for id: String) -> LibraryFileStamp? {
        files[id]?.stamp ?? temporaryFiles[id]?.file.stamp
    }

    func track(id: String) -> AudioTrack? {
        files[id]?.track ?? temporaryFiles[id]?.file.track
    }

    func availableTrack(id: AudioTrack.ID) -> AudioTrack? {
        guard files[id] != nil else { return temporaryFiles[id]?.file.track }
        return tracks.first { $0.id == id }
    }

    func matchingTracks(_ query: String) -> [AudioTrack] {
        let tokens = AudioTrack.artistKey(query).split(whereSeparator: \.isWhitespace).map(String.init)
        return tracks.filter { $0.matches(tokens: tokens) }
    }

    func access(_ track: AudioTrack) -> SecurityScopeLease? {
        guard let result = fileAccess(for: track)?.resolve() else { return nil }
        applySourceUpdates(result.updates)
        return result.lease
    }

    func artwork(for track: AudioTrack) async -> Data? {
        guard let access = fileAccess(for: track) else { return nil }
        if let cached = artworkCache.value(for: track.id) { return cached }
        let revision = artworkRevision
        let (artwork, updates) = await access.readArtwork()
        guard !Task.isCancelled, revision == artworkRevision else { return nil }
        applySourceUpdates(updates)
        if let artwork, !track.isTemporary {
            loadedArtwork.record(artwork.sidecars, against: sidecars?.artwork)
        }
        if let data = artwork?.data { artworkCache.insert(data, for: track.id) }
        return artwork?.data
    }

    private func fileAccess(for track: AudioTrack) -> LibraryFileAccess? {
        if let indexed = files[track.id], indexed.track.url != track.url { return nil }
        return LibraryFileAccess(track: track, sources: sources, temporaryLease: temporaryFiles[track.id]?.lease)
    }

    private func applySourceUpdates(_ updates: [LibraryFileAccess.SourceUpdate]) {
        guard !updates.isEmpty else { return }
        scans.afterPublication { [weak self] in self?.applyBookmarks(updates) }
    }

    private func applyBookmarks(_ updates: [LibraryFileAccess.SourceUpdate]) {
        var changed = false
        for update in updates {
            guard let index = sources.firstIndex(of: update.previous) else { continue }
            sources[index] = update.current
            changed = true
        }
        if changed { persist() }
    }

    func clearArtworkCache() {
        loadedArtwork = LibrarySidecars.Reads()
        artworkCache.clear()
    }

    func lyrics(for track: AudioTrack) async throws -> LyricsDocument? {
        try Task.checkCancellation()
        guard let lease = access(track) else { throw CocoaError(.fileReadNoPermission) }
        defer { withExtendedLifetime(lease) {} }
        let revision = lyricsRevision
        let result = try await LyricsLoader.resources(audioURL: track.url, relatedFileAccess: track.isTemporary)
        guard revision == lyricsRevision else { throw CancellationError() }
        loadedLyrics.record(result.sidecars, against: sidecars?.lyrics)
        return result.document
    }

    func rawLyrics(for track: AudioTrack) async -> [String]? {
        guard let lease = access(track) else { return nil }
        defer { withExtendedLifetime(lease) {} }
        let revision = lyricsRevision
        guard let result = try? await LyricsLoader.indexedText(audioURL: track.url, relatedFileAccess: track.isTemporary),
              revision == lyricsRevision else { return nil }
        loadedLyrics.record(result.sidecars, against: sidecars?.lyrics)
        return result.text
    }

    private func containsRegisteredTrack(_ path: String) -> Bool {
        sources.contains { $0.url.containsFile(atPath: path) }
    }

    private func publish(_ files: [String: IndexedAudioFile]) {
        catalogGeneration &+= 1
        defer { onCatalogChange?() }
        lyricsRevision &+= 1
        clearArtworkCache()
        self.files = files
        if !temporaryFiles.isEmpty { temporaryFiles = temporaryFiles.filter { files[$0.key] == nil } }
        let deepestFirst = sources.sorted { $0.url.path.count > $1.url.path.count }
        let visible = Self.newestFirst(files.values.compactMap { file in
            guard !MusicLibraryAccess.currentUser.contains(file.track.url) else { return nil }
            let source = deepestFirst.first { $0.url.containsFile(atPath: file.track.url.path) }
            return source?.status == .ready ? file.track : nil
        })
        guard tracks != visible else { return }
        tracks = visible
        revision &+= 1
    }

    private static func newestFirst(_ tracks: [AudioTrack]) -> [AudioTrack] {
        tracks.sorted {
            if $0.addedAt != $1.addedAt { return $0.addedAt > $1.addedAt }
            return $0.id.localizedStandardCompare($1.id) == .orderedAscending
        }
    }

    private func restore() {
        do {
            switch try LibraryIndexFile.read(from: writer.url) {
            case .missing:
                canWriteIndex = true
            case .unsupported(let version):
                scanError = String(localized: "Unsupported library index version \(version).")
            case .snapshot(let snapshot, let requiresMigration):
                canWriteIndex = true
                if let revision = snapshot.revision { writer.restoreRevision(revision) }
                sources = snapshot.sources
                sidecars = snapshot.sidecars
                aliases = snapshot.aliases ?? [:]
                for file in snapshot.files where file.track.id != file.track.url.path {
                    aliases[file.track.url.path] = file.track.id
                }
                lastCompletedScan = snapshot.lastCompletedScan
                scanIssues = snapshot.issues ?? []
                _ = checkUnavailableSources()
                publish(Dictionary(snapshot.files.map { ($0.track.id, $0) }, uniquingKeysWith: { first, _ in first }))
                if requiresMigration { persist() }
            }
        } catch {
            scanError = String(localized: "Could not read the library index. \(error.localizedDescription)")
        }
    }

    func flush() {
        writer.flush()
    }

    private func persist() {
        guard canWriteIndex else { return }
        let contents = LibraryIndexWriter.Contents(sources: sources, files: files, completedAt: lastCompletedScan,
                                                   issues: scanIssues, sidecars: sidecars, aliases: aliases)
        let saving = writer.enqueue(contents, change: .catalog)
        Task { [weak self] in
            let result = await saving.value
            _ = self?.acceptWrite(result)
        }
    }

    private func acceptWrite(_ result: Result<UUID, any Error>) -> Bool {
        guard case .failure(let error) = result else { return true }
        appendScanError(String(localized: "Could not save the library index. \(error.localizedDescription)"))
        return false
    }

    private func appendScanError(_ message: String) {
        scanError = [scanError, message].compactMap { $0 }.joined(separator: "\n")
    }

    private func startWatchingSources() {
        let watcher = LibrarySourceWatcher { [weak self] in
            self?.scheduleAutomaticScan()
        } onVolumesChanged: { [weak self] in
            guard let self else { return }
            self.cancelScan()
            if self.checkUnavailableSources() { self.publish(self.files) }
            self.sourceWatcher?.watch(self.sources)
            self.scheduleAutomaticScan()
        }
        sourceWatcher = watcher
        watcher.watch(sources)
    }

    private func scheduleAutomaticScan() {
        guard sourceWatcher != nil, !sources.isEmpty else { return }
        scans.schedule { [weak self] in await self?.rescan() }
    }

    private func checkUnavailableSources() -> Bool {
        let checked = LibraryFileAccess.checkingAvailability(sources)
        guard checked != sources else { return false }
        sources = checked
        return true
    }
}
