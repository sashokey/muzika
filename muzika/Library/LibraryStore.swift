import Darwin
import Foundation
import Observation

@MainActor
@Observable
final class LibraryStore {
    private(set) var tracks: [AudioTrack] = []
    private(set) var sources: [LibrarySource] = []
    private(set) var isScanning = false
    private(set) var isScanPaused = false
    private(set) var scanProgress: LibraryScanProgress?
    private(set) var scanError: String?
    private(set) var scanIssues: [LibraryScanIssue] = []
    private(set) var lastCompletedScan: Date?
    private(set) var revision = 0
    private(set) var catalogRevision = 0
    private(set) var lyricsRevision = 0
    private(set) var temporaryError: String?
    let artworkCache = LibraryArtworkCache()

    var artworkCacheBytes: Int { artworkCache.byteCount }
    var artworkCacheCount: Int { artworkCache.count }
    var artworkRevision: Int { artworkCache.revision }

    @ObservationIgnored private let storageURL: URL
    private var files: [String: IndexedAudioFile] = [:]
    private var temporaryFiles: [String: TemporaryAudioFile] = [:]
    @ObservationIgnored private var scanGeneration = 0
    @ObservationIgnored private var scanTask: Task<LibraryScanReport, Never>?
    @ObservationIgnored private var scanControl: LibraryScanControl?
    @ObservationIgnored private var sourceWatcher: LibrarySourceWatcher?
    @ObservationIgnored private var volumesGeneration = 0
    @ObservationIgnored private var automaticScanTask: Task<Void, Never>?
    @ObservationIgnored private var automaticScanPending = false
    @ObservationIgnored private var canWriteIndex = false
    @ObservationIgnored private var sidecars: LibrarySidecars?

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
        self.storageURL = storageURL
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
        publish(files.filter { containsRegisteredTrack($0.key) })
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

    func pauseScan() {
        guard let scanControl, isScanning else { return }
        scanControl.pause()
        isScanPaused = true
    }

    func resumeScan() {
        scanControl?.resume()
        isScanPaused = false
    }

    func cancelScan() {
        automaticScanTask?.cancel()
        automaticScanTask = nil
        automaticScanPending = false
        stopScan()
    }

    private func stopScan() {
        scanGeneration += 1
        scanTask?.cancel()
        scanTask = nil
        resumeScan()
        scanControl = nil
        isScanning = false
        scanProgress = nil
    }

    private func runScan(mode: LibraryScanMode, initialError: String? = nil) async {
        guard canWriteIndex else { return }
        stopScan()
        scanError = initialError
        guard !sources.isEmpty else { return }
        isScanning = true
        let generation = scanGeneration
        let startingVolumesGeneration = volumesGeneration
        let registeredSources = sources
        let previous = files
        let control = LibraryScanControl()
        scanControl = control
        scanProgress = LibraryScanProgress(totalSources: registeredSources.count)
        let onProgress: @Sendable (LibraryScanProgress) async -> Void = { [weak self] progress in
            await self?.updateProgress(progress, generation: generation)
        }
        let task = Task.detached(priority: .utility) {
            await LibraryScanner.scan(registeredSources, reusing: previous, mode: mode, control: control, onProgress: onProgress)
        }
        scanTask = task
        let report = await withTaskCancellationHandler {
            await task.value
        } onCancel: {
            task.cancel()
            control.resume()
        }
        guard generation == scanGeneration else { return }
        let canPublish = await control.checkpoint()
        guard generation == scanGeneration else { return }
        guard canPublish else {
            stopScan()
            return
        }
        finishScan(report, mode: mode, startingVolumesGeneration: startingVolumesGeneration)
    }

    private func finishScan(_ report: LibraryScanReport, mode: LibraryScanMode, startingVolumesGeneration: Int) {
        defer { if automaticScanPending { scheduleAutomaticScan() } }
        guard startingVolumesGeneration == volumesGeneration else {
            stopScan()
            return
        }
        let currentIDs = Set(sources.map(\.id))
        let scannedSources = report.sources.filter { currentIDs.contains($0.id) }
        let indexedFiles = report.files.filter { path, _ in
            scannedSources.contains { $0.url.containsFile(atPath: path) }
        }
        var scannedSidecars = report.sidecars
        if scannedSources.count != report.sources.count { scannedSidecars.retain(where: containsRegisteredTrack) }
        let issues = report.errors.issues.filter { $0.sourceID.map(currentIDs.contains) ?? true }
        let completedAt = mode == .cleanup ? lastCompletedScan : Date()
        let snapshot = LibraryIndexFile.Snapshot(
            version: 1, sources: scannedSources, files: Array(indexedFiles.values),
            lastCompletedScan: completedAt, issues: issues, sidecars: scannedSidecars
        )
        if let summary = report.errors.summary { appendScanError(summary) }
        guard persist(snapshot) else {
            stopScan()
            return
        }
        if sources != scannedSources || files != indexedFiles {
            sources = scannedSources
            publish(indexedFiles)
        } else {
            if mode == .force || !scannedSidecars.artwork.matches(sidecars?.artwork) { clearArtworkCache() }
            if mode == .force || !scannedSidecars.lyrics.matches(sidecars?.lyrics) { lyricsRevision &+= 1 }
        }
        sidecars = scannedSidecars
        scanIssues = issues
        lastCompletedScan = completedAt
        isScanning = false
        scanProgress = nil
        scanTask = nil
        scanControl = nil
        sourceWatcher?.watch(sources)
    }

    private func updateProgress(_ progress: LibraryScanProgress, generation: Int) {
        guard generation == scanGeneration else { return }
        scanProgress = progress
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
        let (records, errors) = await LibraryScanner.scanTemporary(urls, permanent: files)
        guard !Task.isCancelled else { return [] }
        temporaryError = errors.summary
        return records.map { record in
            let id = record.file.track.id
            if let current = files[id] { return current.track }
            var track = record.file.track
            track.isTemporary = true
            let sessionFile = IndexedAudioFile(
                track: track, stamp: record.file.stamp, metadataVersion: record.file.metadataVersion
            )
            temporaryFiles[id] = TemporaryAudioFile(file: sessionFile, lease: record.lease)
            return track
        }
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
        let result = fileAccess(for: track).resolve()
        applySourceUpdates(result.updates)
        return result.lease
    }

    func artwork(for track: AudioTrack) async -> Data? {
        if let cached = artworkCache.value(for: track.id) { return cached }
        let revision = artworkRevision
        let (artwork, updates) = await fileAccess(for: track).readArtwork()
        guard !Task.isCancelled, revision == artworkRevision else { return nil }
        applySourceUpdates(updates)
        if let artwork { artworkCache.insert(artwork, for: track.id) }
        return artwork
    }

    private func fileAccess(for track: AudioTrack) -> LibraryFileAccess {
        LibraryFileAccess(track: track, sources: sources, temporaryLease: temporaryFiles[track.id]?.lease)
    }

    private func applySourceUpdates(_ updates: [LibraryFileAccess.SourceUpdate]) {
        var changed = false
        for update in updates {
            guard let index = sources.firstIndex(of: update.previous) else { continue }
            sources[index] = update.current
            changed = true
        }
        if changed { persist() }
    }

    func clearArtworkCache() {
        artworkCache.clear()
    }

    func lyrics(for track: AudioTrack) async throws -> LyricsDocument? {
        try Task.checkCancellation()
        guard let lease = access(track) else { throw CocoaError(.fileReadNoPermission) }
        defer { withExtendedLifetime(lease) {} }
        return try await LyricsLoader.load(audioURL: track.url, relatedFileAccess: track.isTemporary)
    }

    func rawLyrics(for track: AudioTrack) async -> [String] {
        guard let lease = access(track) else { return [] }
        defer { withExtendedLifetime(lease) {} }
        return (try? await LyricsLoader.indexedText(audioURL: track.url, relatedFileAccess: track.isTemporary)) ?? []
    }

    private func containsRegisteredTrack(_ path: String) -> Bool {
        sources.contains { $0.url.containsFile(atPath: path) }
    }

    private func publish(_ files: [String: IndexedAudioFile]) {
        catalogRevision &+= 1
        lyricsRevision &+= 1
        clearArtworkCache()
        self.files = files
        let deepestFirst = sources.sorted { $0.url.path.count > $1.url.path.count }
        let visible = Self.newestFirst(files.compactMap { id, file in
            guard !MusicLibraryAccess.currentUser.contains(file.track.url) else { return nil }
            let source = deepestFirst.first { $0.url.containsFile(atPath: id) }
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
            switch try LibraryIndexFile.read(from: storageURL) {
            case .missing:
                canWriteIndex = true
            case .unsupported(let version):
                scanError = String(localized: "Unsupported library index version \(version).")
            case .snapshot(let snapshot, let requiresMigration):
                canWriteIndex = true
                sources = snapshot.sources
                sidecars = snapshot.sidecars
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

    private func persist() {
        let snapshot = LibraryIndexFile.Snapshot(
            version: 1, sources: sources, files: Array(files.values),
            lastCompletedScan: lastCompletedScan, issues: scanIssues, sidecars: sidecars
        )
        _ = persist(snapshot)
    }

    private func persist(_ snapshot: LibraryIndexFile.Snapshot) -> Bool {
        guard canWriteIndex else { return false }
        do {
            try LibraryIndexFile.write(snapshot, to: storageURL)
            return true
        } catch {
            appendScanError(String(localized: "Could not save the library index. \(error.localizedDescription)"))
            return false
        }
    }

    private func appendScanError(_ message: String) {
        scanError = [scanError, message].compactMap { $0 }.joined(separator: "\n")
    }

    private func startWatchingSources() {
        let watcher = LibrarySourceWatcher { [weak self] in
            self?.scheduleAutomaticScan()
        } onVolumesChanged: { [weak self] in
            guard let self else { return }
            self.volumesGeneration &+= 1
            if self.checkUnavailableSources() { self.publish(self.files) }
            self.sourceWatcher?.watch(self.sources)
            self.scheduleAutomaticScan()
        }
        sourceWatcher = watcher
        watcher.watch(sources)
    }

    private func scheduleAutomaticScan() {
        guard sourceWatcher != nil, !sources.isEmpty else { return }
        automaticScanPending = true
        automaticScanTask?.cancel()
        automaticScanTask = Task { [weak self] in
            do {
                try await Task.sleep(for: .milliseconds(500))
            } catch {
                return
            }
            guard let self else { return }
            self.automaticScanTask = nil
            guard !self.isScanning, self.automaticScanPending else { return }
            self.automaticScanPending = false
            await self.runScan(mode: .index)
        }
    }

    private func checkUnavailableSources() -> Bool {
        let checked = LibraryFileAccess.checkingAvailability(sources)
        guard checked != sources else { return false }
        sources = checked
        return true
    }
}
