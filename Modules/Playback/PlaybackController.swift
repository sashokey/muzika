import Foundation
import Observation

@MainActor
@Observable
final class PlaybackController {
    private(set) var current: AudioTrack?
    var queue: [QueueEntry] { queueState.entries }
    private var queueState = PlaybackQueue() {
        didSet { sessions.invalidate() }
    }
    private(set) var currentEntryID: UUID?
    @ObservationIgnored private(set) var position = 0.0
    private(set) var displayedPosition = 0.0
    @ObservationIgnored private var progressUpdatesEnabled = true
    private(set) var seekRevision: UInt64 = 0
    let timeLabels = PlaybackTimeLabels()
    private(set) var playing = false
    private(set) var playbackError: String?

    @ObservationIgnored var onTrackStarted: ((AudioTrack) -> Void)?
    @ObservationIgnored var onListen: ((AudioTrack, Double) -> Void)?
    @ObservationIgnored var onNowPlayingChange: (() -> Void)?

    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let settings: PlaybackSettings
    @ObservationIgnored private let router: PlaybackRouter
    @ObservationIgnored private var transportTransition: (entry: QueueEntry, failures: Set<UUID>)?
    @ObservationIgnored private var inheritedTransportFailures: Set<UUID> = []
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var occurrence = PlaybackOccurrence()
    @ObservationIgnored private var lastAutosave = ContinuousClock.now
    @ObservationIgnored private let sessions: PlaybackSessionStore
    @ObservationIgnored private var spectrumClients: Set<UUID> = []
    @ObservationIgnored private var audioInfoSpectrumClients: Set<UUID> = []
    @ObservationIgnored private var reportedRendering = false

    init(library: LibraryStore, defaults: UserDefaults = .standard, mode: PlaybackMode = .realtime) {
        self.library = library
        settings = PlaybackSettings(defaults: defaults)
        sessions = PlaybackSessionStore(defaults: defaults)
        router = PlaybackRouter(mode: mode)
    }

    var volume: Double {
        get { settings.volume }
        set {
            guard newValue.isFinite else { return }
            settings.volume = min(1, max(0, newValue))
            transport?.volume = settings.volume
            notifyNowPlaying()
        }
    }

    var shuffle: Bool {
        get { settings.shuffle }
        set {
            guard settings.shuffle != newValue else { return }
            settings.shuffle = newValue
            queueState.reorderUpcoming(after: currentEntryID, shuffled: newValue)
            queueChanged()
        }
    }

    var repeatMode: RepeatMode {
        get { settings.repeatMode }
        set {
            guard settings.repeatMode != newValue else { return }
            settings.repeatMode = newValue
            queueChanged()
        }
    }

    var queueLocked: Bool {
        get { settings.queueLocked }
        set { settings.queueLocked = newValue }
    }

    var preventDuplicates: Bool {
        get { settings.preventDuplicates }
        set { settings.preventDuplicates = newValue }
    }

    var gapless: Bool {
        get { settings.gapless }
        set {
            guard settings.gapless != newValue else { return }
            settings.gapless = newValue
            router.setGapless(newValue)
            guard let current, transport != nil else { return }
            if !router.accepts(current, gapless: newValue) {
                reloadTransport()
            } else {
                notifyNowPlaying()
            }
        }
    }

    var spatialAudio: Bool {
        get { settings.spatialAudio }
        set {
            guard settings.spatialAudio != newValue else { return }
            settings.spatialAudio = newValue
            reloadTransport()
        }
    }

    var livePosition: Double {
        boundedPosition(transport?.livePosition ?? position)
    }

    var isRendering: Bool { playing && transport?.isRendering == true }

    func setProgressUpdatesEnabled(_ enabled: Bool) {
        guard progressUpdatesEnabled != enabled else { return }
        progressUpdatesEnabled = enabled
        if enabled { updateDisplayedProgress() }
    }

    private var transport: (any PlaybackTransport)? { router.transport }

    #if MUZIKA_PLAYBACK_TESTS
    var testTransport: (any PlaybackTransport)? { transport }
    #endif

    private var currentIndex: Int? { queueState.index(of: currentEntryID) }

    func play(_ track: AudioTrack, in tracks: [AudioTrack]) {
        let supplied = tracks.contains { $0.id == track.id } ? tracks : [track] + tracks
        replaceQueue(supplied, startingAt: track.id, shuffle: shuffle)
    }

    func play(_ tracks: [AudioTrack], shuffled: Bool) {
        guard !tracks.isEmpty else { return }
        settings.shuffle = shuffled
        replaceQueue(tracks, startingAt: shuffled ? nil : tracks.first?.id, shuffle: shuffled)
    }

    func togglePlayback() {
        if playing {
            pause()
            return
        }
        guard let index = currentIndex else { return }
        guard let transport, transport.livePosition != nil, !occurrence.hasEnded else {
            let duration = current?.duration ?? 0
            let atEnd = occurrence.hasEnded || (duration.isFinite && duration > 0 && position >= duration)
            load(queue[index], at: atEnd ? 0 : position, start: true, occurrence: atEnd ? .new : .resume)
            return
        }
        playbackError = nil
        playing = true
        updateSpectrumRequests()
        transport.play()
        startTicker()
        notifyNowPlaying()
    }

    func next() {
        transport?.poll()
        let mode: RepeatMode = repeatMode == .all ? .all : .off
        guard let currentEntryID,
              let next = queueState.successor(after: currentEntryID, repeatMode: mode, resolve: resolve) else { return }
        load(next.entry, at: 0, start: true, preparedSource: next.source)
    }

    func previous() {
        transport?.poll()
        guard let index = currentIndex else { return }
        if livePosition <= 3,
           let previous = queueState.playable(from: index - 1, direction: .backward, resolve: resolve) {
            load(previous.entry, at: 0, start: true, preparedSource: previous.source)
        } else {
            seek(to: 0)
        }
    }

    func seek(to newPosition: Double) {
        guard newPosition.isFinite else { return }
        transport?.poll()
        guard let index = currentIndex else { return }
        let target = boundedPosition(newPosition)
        load(queue[index], at: target, start: playing, occurrence: .resume)
    }

    func dismiss() {
        pause()
        saveSession()
        queueState = PlaybackQueue()
        clearSelection()
    }

    func addToQueue(_ tracks: [AudioTrack], next: Bool) {
        let additions = queueState.makeAdditions(tracks, preventDuplicates: preventDuplicates)
        guard !additions.isEmpty else { return }
        if next {
            queueState.insert(additions, nextTo: currentEntryID)
        } else {
            queueState.append(additions)
        }
        if currentEntryID == nil, let first = queue.first {
            load(first, at: 0, start: false)
        } else {
            queueChanged()
        }
    }

    func select(_ entry: QueueEntry) {
        guard let matching = queue.first(where: { $0.id == entry.id }) else { return }
        load(matching, at: 0, start: true)
    }

    func remove(_ entry: QueueEntry) {
        guard !queueLocked, let index = queue.firstIndex(where: { $0.id == entry.id }) else { return }
        let removesCurrent = entry.id == currentEntryID
        if removesCurrent {
            transport?.pause()
            flushHistory()
            transport?.reset()
        }
        queueState.remove(at: index)
        if !removesCurrent {
            queueChanged()
        } else {
            selectAfterRemoval(at: min(index, queue.count - 1), resume: playing)
        }
    }

    func move(from indexes: IndexSet, to destination: Int) {
        guard !queueLocked, !indexes.isEmpty, destination >= 0, destination <= queue.count,
              indexes.allSatisfy({ queue.indices.contains($0) }) else { return }
        queueState.move(from: indexes, to: destination)
        queueChanged()
    }

    func restore() {
        guard queue.isEmpty, let restored = sessions.restore(using: library) else { return }
        queueState = restored.queue
        load(restored.entry, at: restored.position, start: false, occurrence: restored.ended ? .ended : .new)
    }

    func reconcileLibrary() {
        guard !queue.isEmpty else { return }
        let oldQueue = queue
        let available = oldQueue.compactMap { entry -> QueueEntry? in
            if let track = library.track(id: entry.track.id) {
                return QueueEntry(id: entry.id, track: track)
            }
            return entry.track.isTemporary ? entry : nil
        }
        if let current, !current.isTemporary, library.track(id: current.id) != nil,
           library.availableTrack(id: current.id) == nil {
            pause()
            transport?.reset()
        }
        let queueUpdated = available != oldQueue
        let reopenCurrent = currentSourceChanged
        guard queueUpdated || reopenCurrent else {
            transport?.refreshSuccessor()
            return
        }

        let byID = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pausedForRemoval = currentEntryID.map { byID[$0] == nil } ?? false
        if pausedForRemoval { transport?.pause() }
        let index = currentIndex ?? 0
        let resumed = playing
        if queueUpdated { queueState.retain(available, byID: byID) }

        if let id = currentEntryID, let retained = byID[id] {
            current = retained.track
            updatePosition(livePosition)
            if reopenCurrent {
                reloadTransport()
                return
            }
            if pausedForRemoval, resumed { transport?.play() }
            queueChanged()
            return
        }
        let insertion = oldQueue.prefix(index).count { byID[$0.id] != nil }
        selectAfterRemoval(at: insertion, resume: resumed)
    }

    private func selectAfterRemoval(at index: Int, resume: Bool) {
        guard !queue.isEmpty else {
            flushHistory()
            clear()
            return
        }
        let direction: PlaybackQueue.Direction = repeatMode == .all ? .wrappingForward : .forward
        if let next = queueState.playable(from: index, direction: direction, resolve: resolve) {
            load(next.entry, at: 0, start: resume, preparedSource: next.source)
        } else {
            load(queue[min(index, queue.count - 1)], at: 0, start: false)
        }
    }

    private var currentSourceChanged: Bool {
        guard let source = transport?.source, let current, let track = library.track(id: current.id) else { return false }
        return !source.matches(url: track.url, stamp: library.fileStamp(for: track.id))
            || !router.accepts(track, gapless: gapless)
    }

    func setSpectrumEnabled(_ enabled: Bool, from client: UUID) {
        if enabled { spectrumClients.insert(client) }
        else { spectrumClients.remove(client) }
        updateSpectrumRequests()
    }

    func spectrum() -> [Float] {
        guard playing, let transport else { return [] }
        return transport.spectrum()
    }

    func setAudioInfoSpectrumEnabled(_ enabled: Bool, from client: UUID) {
        if enabled { audioInfoSpectrumClients.insert(client) }
        else { audioInfoSpectrumClients.remove(client) }
        updateSpectrumRequests()
    }

    func audioInfoSpectrum() -> [Float] {
        guard playing, let transport else { return [] }
        return transport.audioInfoSpectrum()
    }

    private func updateSpectrumRequests() {
        transport?.setSpectrumEnabled(playing && !spectrumClients.isEmpty)
        transport?.setAudioInfoSpectrumEnabled(playing && !audioInfoSpectrumClients.isEmpty)
    }

    func renderOffline() throws -> Bool {
        guard try router.renderOffline() else { return false }
        tick()
        return true
    }

    private func replaceQueue(_ tracks: [AudioTrack], startingAt startID: String?, shuffle: Bool) {
        let entries = PlaybackQueue.makeEntries(tracks, preventDuplicates: preventDuplicates)
        guard !entries.isEmpty else { return }
        transport?.pause()
        flushHistory()
        transport?.reset()
        if let entry = queueState.replace(with: entries, startingAt: startID, shuffled: shuffle) {
            load(entry, at: 0, start: true)
        }
    }

    private func queueChanged() {
        transport?.refreshSuccessor()
        saveSession()
        notifyNowPlaying()
    }

    private func pause() {
        guard playing else { return }
        transport?.pause()
        updatePosition(livePosition)
        playing = false
        updateSpectrumRequests()
        flushHistory()
        saveSession()
        notifyNowPlaying()
    }

    func flush() {
        transport?.poll()
        updatePosition(livePosition)
        flushHistory()
        saveSession()
    }

    private func reloadTransport() {
        guard let transport else { return }
        transport.pause()
        let time = livePosition
        let resume = playing
        router.discardTransport()
        guard let index = currentIndex, !occurrence.hasEnded else { return }
        load(queue[index], at: time, start: resume, occurrence: .resume)
    }

    private func clear() {
        sessions.clear()
        clearSelection()
    }

    private func clearSelection() {
        transport?.reset()
        current = nil
        currentEntryID = nil
        updatePosition(0)
        playing = false
        playbackError = nil
        notifyNowPlaying()
    }

    private func load(
        _ entry: QueueEntry, at seconds: Double, start: Bool,
        occurrence intent: PlaybackOccurrence.Load = .new, carryingFailures: Set<UUID> = [],
        preparedSource: PlaybackSource? = nil
    ) {
        transport?.pause()
        flushHistory()
        transport?.reset()
        transportTransition = nil
        inheritedTransportFailures = carryingFailures
        playing = false
        updateSelection(entry, at: seconds, occurrence: intent)
        if start { beginPlayback(entry, source: preparedSource ?? resolve(entry)?.source) }
        saveSession()
        notifyNowPlaying()
    }

    private func updateSelection(_ entry: QueueEntry, at seconds: Double, occurrence intent: PlaybackOccurrence.Load) {
        current = library.track(id: entry.track.id) ?? entry.track
        currentEntryID = entry.id
        updatePosition(boundedPosition(seconds))
        seekRevision &+= 1
        playbackError = nil
        occurrence.prepare(intent)
    }

    private func beginPlayback(_ entry: QueueEntry, source: PlaybackSource?) {
        do {
            guard let source else { throw CocoaError(.fileReadNoPermission) }
            let engine = try router.prepare(
                for: current ?? entry.track, gapless: gapless, spatial: spatialAudio, configure: configure
            )
            playing = true
            engine.begin(source, position: position, play: true)
            updateSpectrumRequests()
            startTicker()
        } catch {
            report(error, id: entry.id)
        }
    }

    private func configure(_ engine: any PlaybackTransport) {
        engine.volume = volume
        engine.successor = { [weak self] id, failures in
            self?.successor(after: id, excluding: failures)
        }
        engine.onAdvance = { [weak self] id, time in self?.advance(entryID: id, seconds: time) }
        engine.onTransition = { [weak self] id in self?.transition(to: id) }
        engine.onEnd = { [weak self] in self?.ended() }
        engine.onError = { [weak self] id, error in self?.report(error, id: id) }
    }

    private func resolve(_ entry: QueueEntry) -> (entry: QueueEntry, source: PlaybackSource)? {
        let track = library.track(id: entry.track.id) ?? entry.track
        guard let lease = library.access(track) else { return nil }
        let source = PlaybackSource(id: entry.id, url: track.url, stamp: library.fileStamp(for: track.id), lease: lease)
        return (QueueEntry(id: entry.id, track: track), source)
    }

    private func successor(after id: UUID, excluding failures: Set<UUID>) -> PlaybackSource? {
        let excluded = failures.union(inheritedTransportFailures)
        transportTransition = nil
        guard let next = queueState.successor(
            after: id, repeatMode: repeatMode, excluding: excluded, resolve: resolve
        ) else { return nil }
        guard router.accepts(next.entry.track, gapless: gapless) else {
            transportTransition = (next.entry, excluded)
            return nil
        }
        return next.source
    }

    private func transition(to id: UUID) {
        guard let entry = queue.first(where: { $0.id == id }) else { return }
        flushHistory()
        updateSelection(entry, at: transport?.livePosition ?? position, occurrence: .new)
        saveSession()
        notifyNowPlaying()
    }

    private func advance(entryID: UUID, seconds: Double) {
        guard currentEntryID == entryID, let current, seconds.isFinite, seconds > 0 else { return }
        let progress = occurrence.advance(by: seconds)
        if progress.started {
            inheritedTransportFailures.removeAll()
            onTrackStarted?(current)
        }
        if let listened = progress.listened { onListen?(current, listened) }
    }

    private func flushHistory() {
        guard let current, let seconds = occurrence.flush() else { return }
        onListen?(current, seconds)
    }

    private func ended() {
        if let handoff = transportTransition, queueState.index(of: handoff.entry.id) != nil {
            load(handoff.entry, at: 0, start: playing, carryingFailures: handoff.failures)
            return
        }
        transportTransition = nil
        inheritedTransportFailures.removeAll()
        flushHistory()
        updatePosition(boundedPosition(transport?.livePosition ?? current?.duration ?? position))
        playing = false
        updateSpectrumRequests()
        occurrence.prepare(.ended)
        saveSession()
        notifyNowPlaying()
    }

    private func report(_ error: any Error, id: UUID) {
        guard let entry = queue.first(where: { $0.id == id }) else { return }
        playbackError = String(localized: "Couldn't play \(entry.track.title). \(error.localizedDescription)")
    }

    private func startTicker() {
        guard router.mode == .realtime, ticker == nil else { return }
        ticker = Task { [weak self] in
            while !Task.isCancelled {
                try? await Task.sleep(for: .milliseconds(33))
                guard let self, playing else { break }
                tick()
            }
            self?.ticker = nil
            if self?.playing == true { self?.startTicker() }
        }
    }

    private func tick() {
        transport?.poll()
        if playing { updatePosition(livePosition) }
        if reportedRendering != isRendering { notifyNowPlaying() }
        let now = ContinuousClock.now
        if playing, now - lastAutosave >= .seconds(3) {
            lastAutosave = now
            saveSession()
        }
    }

    private func notifyNowPlaying() {
        reportedRendering = isRendering
        onNowPlayingChange?()
    }

    private func updatePosition(_ seconds: Double) {
        position = seconds
        if progressUpdatesEnabled { updateDisplayedProgress() }
    }

    private func updateDisplayedProgress() {
        displayedPosition = position
        timeLabels.update(position: position, duration: current?.duration ?? 0)
    }

    private func boundedPosition(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        let duration = current?.duration ?? 0
        return duration.isFinite && duration > 0
            ? min(duration, max(0, seconds))
            : max(0, seconds)
    }

    private func saveSession() {
        sessions.save(queueState, currentEntryID: currentEntryID, ended: occurrence.hasEnded) { livePosition }
    }
}
