import Foundation
import Observation

@MainActor
@Observable
final class LibraryScanCoordinator {
    private(set) var progress: LibraryScanProgress?
    private(set) var isPaused = false
    var isScanning: Bool { progress != nil }
    @ObservationIgnored private(set) var isSaving = false
    @ObservationIgnored private var current: LibraryScanControl?
    @ObservationIgnored private var worker: Task<LibraryScanReport, Never>?
    @ObservationIgnored private var delay: Task<Void, Never>?
    @ObservationIgnored private var pending: (@MainActor () async -> Void)?
    @ObservationIgnored private var deferredChanges: [@MainActor () -> Void] = []
    @ObservationIgnored private var replacements: [AudioTrack.ID: IndexedAudioFile] = [:]
    @ObservationIgnored private(set) var sidecarUpdates: [LibrarySidecars.Update] = []
    @ObservationIgnored private(set) var movedSources: Set<UUID> = []

    func pause() {
        guard let current, !isSaving else { return }
        current.pause()
        isPaused = true
    }

    func resume() {
        current?.resume()
        isPaused = false
    }

    func cancel() {
        delay?.cancel()
        delay = nil
        pending = nil
        stop()
    }

    func isCurrent(_ control: LibraryScanControl) -> Bool { current === control }

    func afterPublication(_ change: @escaping @MainActor () -> Void) {
        if isSaving { deferredChanges.append(change) }
        else { change() }
    }

    func recordReplacement(_ file: IndexedAudioFile) {
        if isScanning { replacements[file.track.id] = file }
    }

    func recordSidecars(_ update: LibrarySidecars.Update) {
        if isScanning { sidecarUpdates.append(update) }
    }

    func recordRelocation(_ ids: Set<UUID>) {
        if isScanning { movedSources.formUnion(ids) }
    }

    func run(_ sources: [LibrarySource], files: [AudioTrack.ID: IndexedAudioFile],
             aliases: [String: AudioTrack.ID] = [:], priorIssues: [LibraryScanIssue] = [], mode: LibraryScanMode,
             publish: (LibraryScanReport, LibraryScanControl) async -> Void) async {
        stop()
        let control = LibraryScanControl()
        current = control
        progress = LibraryScanProgress(totalSources: sources.count)
        let task = Task.detached(priority: .utility) { [weak self] in
            await LibraryScanner.scan(sources, reusing: files, aliases: aliases, priorIssues: priorIssues,
                                      mode: mode, control: control) { [weak self] value in
                await self?.updateProgress(value, for: control)
            }
        }
        worker = task
        let report = await withTaskCancellationHandler {
            let result = await task.value
            return await control.checkpoint() ? result : nil
        } onCancel: {
            task.cancel()
            control.resume()
        }
        guard isCurrent(control) else { return }
        if var report, !Task.isCancelled {
            for (id, file) in replacements {
                guard let original = files[id], let scanned = report.files[id] else { continue }
                let location = scanned.track.url
                if scanned == original || scanned == original.relocated(to: location) {
                    report.files[id] = file.relocated(to: location)
                }
            }
            isSaving = true
            await publish(report, control)
        }
        guard isCurrent(control) else { return }
        stop()
        if let pending { schedule(pending) }
    }

    func schedule(_ scan: @escaping @MainActor () async -> Void) {
        pending = scan
        delay?.cancel()
        delay = Task { [weak self] in
            do { try await Task.sleep(for: .milliseconds(500)) }
            catch { return }
            guard let self, !isScanning, let pending else { return }
            self.pending = nil
            delay = nil
            await pending()
        }
    }

    private func updateProgress(_ value: LibraryScanProgress, for control: LibraryScanControl) {
        if isCurrent(control) { progress = value }
    }

    private func stop() {
        worker?.cancel()
        worker = nil
        resume()
        current = nil
        isSaving = false
        replacements.removeAll()
        sidecarUpdates.removeAll()
        movedSources.removeAll()
        progress = nil
        let changes = deferredChanges
        deferredChanges.removeAll()
        for change in changes { change() }
    }
}
