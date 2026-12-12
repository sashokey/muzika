import AppKit
import Observation
import SwiftUI
import UniformTypeIdentifiers

enum PlayerPanel {
    case lyrics
    case queue
}

enum AudioSelection {
    case files, playFolder, addFolders

    var choosesDirectories: Bool { self != .files }
    var allowsMultipleSelection: Bool { self != .playFolder }

    @MainActor
    func makePanel() -> NSOpenPanel {
        let panel = NSOpenPanel()
        panel.canChooseFiles = !choosesDirectories
        panel.canChooseDirectories = choosesDirectories
        panel.allowsMultipleSelection = allowsMultipleSelection
        panel.canCreateDirectories = false
        if self == .files {
            panel.allowedContentTypes = AudioFileMetadata.supportedExtensions.sorted().compactMap { UTType(filenameExtension: $0) }
        }
        if self == .addFolders { panel.title = String(localized: "Add Library Folders") }
        panel.prompt = self == .addFolders ? String(localized: "Add") : String(localized: "Open")
        return panel
    }
}

@MainActor
@Observable
final class AppState {
    let library: LibraryStore
    let history: HistoryStore
    let preferences: Preferences
    let playback: PlaybackController
    @ObservationIgnored private let system: SystemPlayback?

    private(set) var route = LibraryRoute.home
    private var backRoutes: [LibraryRoute] = []
    private var forwardRoutes: [LibraryRoute] = []
    private(set) var showingPlayer = false
    var panel: PlayerPanel?
    var settingsPage: PreferencesPage?
    var showingInfo = false
    var pendingVolume: Double?
    var message: String?
    private(set) var importing = false
    @ObservationIgnored private var imported: [URL] = []
    @ObservationIgnored private var started = false
    @ObservationIgnored private var volumeConfirmed = false

    convenience init() {
        let library = LibraryStore()
        let history = HistoryStore()
        let preferences = Preferences()
        let playback = PlaybackController(library: library)
        self.init(
            library: library, history: history, preferences: preferences, playback: playback,
            system: SystemPlayback(library: library, playback: playback)
        )
    }

    init(library: LibraryStore, history: HistoryStore, preferences: Preferences, playback: PlaybackController,
         system: SystemPlayback? = nil) {
        self.library = library
        self.history = history
        self.preferences = preferences
        self.playback = playback
        self.system = system
        library.onCatalogChange = { [weak playback] in playback?.reconcileLibrary() }
        playback.onTrackStarted = { [weak history] track in history?.started(track) }
        playback.onListen = { [weak history] track, seconds in history?.listened(track, seconds: seconds) }
        if let system {
            playback.onNowPlayingChange = { [weak system] in system?.update() }
        }
    }

    var canGoBack: Bool { !backRoutes.isEmpty || settingsPage != nil || showingPlayer }
    var canGoForward: Bool { !forwardRoutes.isEmpty }
    var scanSchedule: LibraryScanSchedule {
        LibraryScanSchedule(
            interval: preferences.autoScan.interval,
            lastCompletion: library.lastCompletedScan ?? preferences.lastScan,
            hasSources: !library.sources.isEmpty
        )
    }

    func start() {
        guard !started else { return }
        started = true
        playback.restore()
        if preferences.autoScan == .opening {
            Task { await scan() }
        }
    }

    func prepareToQuit(confirmDiscard: @escaping @MainActor (any Error) -> Bool,
                       reply: @escaping @MainActor (Bool) -> Void) {
        let resume = playback.playing
        let occurrence = playback.currentEntryID
        if resume { playback.togglePlayback() }
        playback.flush()
        history.finishForTermination { [playback] result in
            RunLoop.main.perform(inModes: [.modalPanel, .default]) {
                MainActor.assumeIsolated {
                    if case .failed(let error) = result, !confirmDiscard(error) {
                        if resume, playback.currentEntryID == occurrence, !playback.playing { playback.togglePlayback() }
                        reply(false)
                    } else {
                        reply(true)
                    }
                }
            }
            CFRunLoopWakeUp(CFRunLoopGetMain())
        }
    }

    func runScheduledScans(_ schedule: LibraryScanSchedule) async {
        guard let delay = schedule.delay(now: .now) else { return }
        do {
            try await Task.sleep(for: delay)
            while schedule == scanSchedule {
                if !library.isScanning { await scan() }
                guard schedule == scanSchedule else { return }
                try await Task.sleep(for: .seconds(900))
            }
        } catch {}
    }

    func navigate(_ destination: LibraryRoute) {
        closePlayer()
        if destination != route {
            backRoutes.append(route)
            forwardRoutes.removeAll()
            updateRoute(to: destination)
            settingsPage = nil
        }
        if destination == .search {
            NotificationCenter.default.post(name: .focusLibrarySearch, object: nil)
        }
    }

    func openLibrary() {
        navigate(preferences.defaultView.route ?? preferences.lastLibraryView.route ?? .recentlyAdded)
    }

    func back() {
        if showingPlayer {
            closePlayer()
        } else if settingsPage != nil {
            settingsPage = nil
        } else if let previous = backRoutes.popLast() {
            forwardRoutes.append(route)
            updateRoute(to: previous)
        }
    }

    func forward() {
        if let next = forwardRoutes.popLast() {
            closePlayer()
            settingsPage = nil
            backRoutes.append(route)
            updateRoute(to: next)
        }
    }

    private func updateRoute(to destination: LibraryRoute) {
        route = destination
        if let last = LibraryDefaultView(route: destination) { preferences.lastLibraryView = last }
    }

    func togglePanel(_ tab: PlayerPanel) {
        guard playback.current != nil else { return }
        if showingPlayer {
            panel = panel == tab ? nil : tab
        } else {
            panel = tab
            showingPlayer = true
        }
    }

    func showPlayer() {
        guard playback.current != nil else { return }
        showingPlayer = true
    }

    func closePlayer() {
        if showingPlayer { showingPlayer = false }
        if showingInfo { showingInfo = false }
    }

    func dismiss() {
        if showingInfo { showingInfo = false }
        else if showingPlayer { closePlayer() }
        else if settingsPage != nil { settingsPage = nil }
        else { back() }
    }

    func dismissPlayback() {
        closePlayer()
        panel = nil
        playback.dismiss()
    }

    func setVolume(_ proposed: Double) {
        let value = min(max(proposed, 0), 1)
        if value <= preferences.loudVolumeLevel { volumeConfirmed = false }
        if preferences.confirmLoudVolume, !volumeConfirmed,
           value > preferences.loudVolumeLevel, value > playback.volume {
            pendingVolume = value
        } else {
            playback.volume = value
        }
    }

    func acceptVolume() {
        if let pendingVolume {
            volumeConfirmed = true
            playback.volume = pendingVolume
        }
        pendingVolume = nil
    }

    func choose(_ selection: AudioSelection) {
        Task {
            let panel = selection.makePanel()
            guard await panel.begin() == .OK else { return }
            switch selection {
            case .addFolders: await library.addSources(panel.urls)
            case .files, .playFolder: open(panel.urls)
            }
        }
    }

    func open(_ urls: [URL]) {
        imported.append(contentsOf: urls.filter(\.isFileURL))
        guard !importing, !imported.isEmpty else { return }
        importing = true
        Task {
            defer { importing = false }
            while !imported.isEmpty {
                let urls = imported
                imported.removeAll()
                let tracks = await library.indexTemporary(urls)
                if let first = tracks.first {
                    playback.play(first, in: tracks)
                }
                if let error = library.temporaryError {
                    message = error
                } else if tracks.isEmpty {
                    message = String(localized: "No supported audio files were found.")
                }
            }
        }
    }

    func scan(force: Bool = false) async {
        guard !library.sources.isEmpty else { return }
        await library.rescan(force: force)
    }

    func refresh() {
        if route == .search {
            NotificationCenter.default.post(name: .refreshLibraryPage, object: nil)
        } else {
            Task { await scan() }
        }
    }
}
