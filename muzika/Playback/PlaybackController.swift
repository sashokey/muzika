import Foundation
import Observation

@MainActor
protocol PlaybackTransport: AnyObject {
    var volume: Double { get set }
    var livePosition: Double? { get }
    var isRendering: Bool { get }
    var successor: ((UUID, Set<UUID>) -> PCMPlayback.Source?)? { get set }
    var onTransition: ((UUID) -> Void)? { get set }
    var onAdvance: ((UUID, Double) -> Void)? { get set }
    var onEnd: (() -> Void)? { get set }
    var onError: ((UUID, Error) -> Void)? { get set }

    func begin(_ source: PCMPlayback.Source, position: Double, play: Bool)
    func play()
    func pause()
    func reset()
    func poll()
    func refreshSuccessor()
    func setSpectrumEnabled(_ enabled: Bool)
    func spectrum() -> [Float]
    func setAudioInfoSpectrumEnabled(_ enabled: Bool)
    func audioInfoSpectrum() -> [Float]
}

@MainActor
@Observable
final class PlaybackController {
    private(set) var current: AudioTrack?
    var queue: [QueueEntry] { queueState.entries }
    private var queueState = PlaybackQueue() {
        didSet { savedSession = nil }
    }
    private(set) var currentEntryID: UUID?
    private(set) var position = 0.0
    private(set) var seekRevision: UInt64 = 0
    let timeLabels = PlaybackTimeLabels()
    private(set) var playing = false
    private(set) var playbackError: String?

    @ObservationIgnored var onTrackStarted: ((AudioTrack) -> Void)?
    @ObservationIgnored var onListen: ((AudioTrack, Double) -> Void)?
    @ObservationIgnored var onNowPlayingChange: (() -> Void)?

    private var outputVolume = 1.0
    private var shuffleEnabled = false
    private var currentRepeatMode = RepeatMode.off
    private var lockEnabled = false
    private var deduplicationEnabled = false
    private var gaplessEnabled = true
    private var spatialEnabled = false

    @ObservationIgnored private let library: LibraryStore
    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let mode: PCMPlayback.Mode
    @ObservationIgnored private var transport: (any PlaybackTransport)?
    @ObservationIgnored private var transportTransition: (entry: QueueEntry, failures: Set<UUID>)?
    @ObservationIgnored private var inheritedTransportFailures: Set<UUID> = []
    @ObservationIgnored private var ticker: Task<Void, Never>?
    @ObservationIgnored private var playingOccurrenceStarted = false
    @ObservationIgnored private var endedOccurrence = false
    @ObservationIgnored private var pendingListen = 0.0
    @ObservationIgnored private var lastAutosave = ContinuousClock.now
    @ObservationIgnored private var savedSession: (revision: UUID, entry: UUID, focus: UUID?)?
    @ObservationIgnored private var spectrumClients: Set<UUID> = []
    @ObservationIgnored private var audioInfoSpectrumClients: Set<UUID> = []
    @ObservationIgnored private var didDismiss = false
    @ObservationIgnored private var reportedRendering = false

    private static let sharedPCMCodecs: Set<String> = [
        "AAC", "AIF", "AIFC", "AIFF", "ALAC", "CAF", "FLAC", "MP3", "PCM", "WAV", "WAVE",
    ]
    private static let settingsKey = "muzika.playback.settings.v1"
    private static let sessionKey = "muzika.playback.session.v1"
    private static let checkpointKey = "muzika.playback.checkpoint.v1"

    private struct Checkpoint: Codable {
        let revision: UUID
        let current: UUID
        let position: Double
        let ended: Bool
    }

    private struct Settings: Codable {
        let volume: Double
        let shuffle: Bool
        let repeatMode: RepeatMode
        let locked: Bool
        let preventDuplicates: Bool
        let gapless: Bool?
        let spatialAudio: Bool?
    }

    init(library: LibraryStore, defaults: UserDefaults = .standard, mode: PCMPlayback.Mode = .realtime) {
        self.library = library
        self.defaults = defaults
        self.mode = mode
        if let data = defaults.data(forKey: Self.settingsKey),
           let settings = try? JSONDecoder().decode(Settings.self, from: data) {
            outputVolume = min(1, max(0, settings.volume))
            shuffleEnabled = settings.shuffle
            currentRepeatMode = settings.repeatMode
            lockEnabled = settings.locked
            deduplicationEnabled = settings.preventDuplicates
            gaplessEnabled = settings.gapless ?? true
            spatialEnabled = settings.spatialAudio ?? false
        }
    }

    var volume: Double {
        get { outputVolume }
        set {
            guard newValue.isFinite else { return }
            outputVolume = min(1, max(0, newValue))
            transport?.volume = outputVolume
            saveSettings()
            notifyNowPlaying()
        }
    }

    var shuffle: Bool {
        get { shuffleEnabled }
        set {
            guard shuffleEnabled != newValue else { return }
            shuffleEnabled = newValue
            queueState.reorderUpcoming(after: currentEntryID, shuffled: newValue)
            saveSettings()
            queueChanged()
        }
    }

    var repeatMode: RepeatMode {
        get { currentRepeatMode }
        set {
            guard currentRepeatMode != newValue else { return }
            currentRepeatMode = newValue
            saveSettings()
            queueChanged()
        }
    }

    var queueLocked: Bool {
        get { lockEnabled }
        set {
            lockEnabled = newValue
            saveSettings()
        }
    }

    var preventDuplicates: Bool {
        get { deduplicationEnabled }
        set {
            deduplicationEnabled = newValue
            saveSettings()
        }
    }

    var gapless: Bool {
        get { gaplessEnabled }
        set {
            guard gaplessEnabled != newValue else { return }
            gaplessEnabled = newValue
            saveSettings()
            (transport as? PCMPlayback)?.setPrimesSuccessor(newValue)
            guard let current, let transport else { return }
            if usesPCM(for: current) != (transport is PCMPlayback) {
                reloadTransport()
            } else {
                notifyNowPlaying()
            }
        }
    }

    var spatialAudio: Bool {
        get { spatialEnabled }
        set {
            guard spatialEnabled != newValue else { return }
            spatialEnabled = newValue
            saveSettings()
            reloadTransport()
        }
    }

    var livePosition: Double {
        boundedPosition(transport?.livePosition ?? position)
    }

    var isRendering: Bool { playing && transport?.isRendering == true }

    private var currentIndex: Int? { queueState.index(of: currentEntryID) }

    func play(_ track: AudioTrack, in tracks: [AudioTrack]) {
        let supplied = tracks.contains { $0.id == track.id } ? tracks : [track] + tracks
        replaceQueue(supplied, startingAt: track.id, shuffle: shuffleEnabled)
    }

    func play(_ tracks: [AudioTrack], shuffled: Bool) {
        guard !tracks.isEmpty else { return }
        shuffleEnabled = shuffled
        saveSettings()
        replaceQueue(tracks, startingAt: shuffled ? nil : tracks.first?.id, shuffle: shuffled)
    }

    func togglePlayback() {
        if playing {
            pause()
        } else {
            if current == nil, didDismiss { restore() }
            guard let index = currentIndex else { return }
            if endedOccurrence {
                load(queue[index], at: 0, start: true)
            } else if transport?.livePosition == nil {
                let duration = current?.duration ?? 0
                let atEnd = duration.isFinite && duration > 0 && position >= duration
                load(queue[index], at: atEnd ? 0 : position, start: true, newOccurrence: atEnd)
            } else {
                playbackError = nil
                playing = true
                updateSpectrumRequests()
                transport?.play()
                startTicker()
                notifyNowPlaying()
            }
        }
    }

    func next() {
        transport?.poll()
        guard let index = currentIndex else { return }
        let next = index + 1
        if next < queue.count {
            load(queue[next], at: 0, start: true)
        } else if repeatMode == .all, let first = queue.first {
            load(first, at: 0, start: true)
        }
    }

    func previous() {
        transport?.poll()
        guard let index = currentIndex else { return }
        if livePosition > 3 {
            seek(to: 0)
        } else if index > 0 {
            load(queue[index - 1], at: 0, start: true)
        } else {
            seek(to: 0)
        }
    }

    func seek(to newPosition: Double) {
        guard newPosition.isFinite else { return }
        transport?.poll()
        guard let index = currentIndex else { return }
        let target = boundedPosition(newPosition)
        load(queue[index], at: target, start: playing, newOccurrence: false)
    }

    func dismiss() {
        pause()
        saveSession()
        transport?.reset()
        current = nil
        currentEntryID = nil
        updatePosition(0)
        queueState = PlaybackQueue()
        didDismiss = true
        playbackError = nil
        notifyNowPlaying()
    }

    func addToQueue(_ tracks: [AudioTrack], next: Bool) {
        let additions = queueState.makeAdditions(tracks, preventDuplicates: deduplicationEnabled)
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
        guard !lockEnabled, let index = queue.firstIndex(where: { $0.id == entry.id }) else { return }
        let removesCurrent = entry.id == currentEntryID
        if removesCurrent {
            transport?.pause()
            flushHistory()
            transport?.reset()
        }
        queueState.remove(at: index)
        if !removesCurrent {
            queueChanged()
        } else if !queue.isEmpty {
            load(queue[min(index, queue.count - 1)], at: 0, start: playing)
        } else {
            clear()
        }
    }

    func move(from indexes: IndexSet, to destination: Int) {
        guard !lockEnabled, !indexes.isEmpty, destination >= 0, destination <= queue.count,
              indexes.allSatisfy({ queue.indices.contains($0) }) else { return }
        queueState.move(from: indexes, to: destination)
        queueChanged()
    }

    func restore() {
        guard queue.isEmpty, let data = defaults.data(forKey: Self.sessionKey),
              var session = try? JSONDecoder().decode(PlaybackQueue.Session.self, from: data) else { return }
        if let revision = session.revision, let data = defaults.data(forKey: Self.checkpointKey),
           let checkpoint = try? JSONDecoder().decode(Checkpoint.self, from: data),
           checkpoint.revision == revision, session.entries.contains(where: { $0.id == checkpoint.current }) {
            session.current = checkpoint.current
            session.position = checkpoint.position
            session.ended = checkpoint.ended
        }
        let tracks = accessibleTracks(for: Set(session.entries.map(\.trackID)))
        guard let restored = PlaybackQueue.restore(session, using: tracks) else { return }
        queueState = restored.queue
        load(restored.entry, at: restored.position, start: false, ended: restored.ended)
    }

    func reconcileLibrary() {
        guard !queue.isEmpty else { return }
        let oldQueue = queue
        let tracks = accessibleTracks(
            for: Set(oldQueue.map(\.track.id)),
            including: oldQueue.map(\.track).filter(\.isTemporary)
        )
        let available = oldQueue.compactMap { entry in
            tracks[entry.track.id].map { QueueEntry(id: entry.id, track: $0) }
        }
        guard available != oldQueue else { return }

        let byID = Dictionary(available.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let pausedForRemoval = currentEntryID.map { byID[$0] == nil } ?? false
        if pausedForRemoval { transport?.pause() }
        let index = currentIndex ?? 0
        let resumed = playing
        queueState.retain(available, byID: byID)

        if let id = currentEntryID, let retained = byID[id] {
            current = retained.track
            updatePosition(livePosition)
            if pausedForRemoval, resumed { transport?.play() }
            queueChanged()
            return
        }
        let next = oldQueue.dropFirst(index + 1).lazy.compactMap { byID[$0.id] }.first
        let wraps = repeatMode == .all
        if let selected = next ?? (wraps ? available.first : available.last) {
            load(selected, at: 0, start: resumed && (next != nil || wraps))
        } else {
            flushHistory()
            clear()
        }
    }

    private func accessibleTracks(for ids: Set<String>, including temporary: [AudioTrack] = []) -> [String: AudioTrack] {
        var candidates = Dictionary(temporary.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        for track in library.tracks where ids.contains(track.id) && !track.isTemporary {
            candidates[track.id] = track
        }
        return candidates.filter { _, track in
            guard let lease = library.access(track) else { return false }
            return withExtendedLifetime(lease) { FileManager.default.isReadableFile(atPath: track.url.path) }
        }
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
        guard mode == .offline, let transport = transport as? PCMPlayback else { return false }
        transport.poll()
        guard transport.readyForOfflineRender else { return false }
        _ = try transport.render(128)
        tick()
        return true
    }

    private func replaceQueue(_ tracks: [AudioTrack], startingAt startID: String?, shuffle: Bool) {
        let entries = PlaybackQueue.makeEntries(tracks, preventDuplicates: deduplicationEnabled)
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
        transport.reset()
        self.transport = nil
        guard let index = currentIndex, !endedOccurrence else { return }
        load(queue[index], at: time, start: resume, newOccurrence: false)
    }

    private func clear() {
        transport?.reset()
        current = nil
        currentEntryID = nil
        updatePosition(0)
        playing = false
        playbackError = nil
        didDismiss = false
        clearSavedSession()
        notifyNowPlaying()
    }

    private func load(
        _ entry: QueueEntry, at seconds: Double, start: Bool,
        newOccurrence: Bool = true, ended: Bool = false, carryingFailures: Set<UUID> = []
    ) {
        transport?.pause()
        flushHistory()
        transport?.reset()
        transportTransition = nil
        inheritedTransportFailures = carryingFailures
        current = library.track(id: entry.track.id) ?? entry.track
        currentEntryID = entry.id
        updatePosition(boundedPosition(seconds))
        seekRevision &+= 1
        playing = false
        playbackError = nil
        didDismiss = false
        endedOccurrence = ended
        if newOccurrence { playingOccurrenceStarted = false }

        if start {
            do {
                let engine = try prepareEngine()
                guard let source = resolve(entry) else {
                    throw CocoaError(.fileReadNoPermission)
                }
                playing = true
                engine.begin(source, position: position, play: true)
                updateSpectrumRequests()
                startTicker()
            } catch {
                report(error, id: entry.id)
            }
        }
        saveSession()
        notifyNowPlaying()
    }

    private func prepareEngine() throws -> any PlaybackTransport {
        let usePCM = current.map(usesPCM(for:)) ?? true
        if let transport, usePCM == (transport is PCMPlayback) {
            (transport as? PCMPlayback)?.setPrimesSuccessor(gaplessEnabled)
            return transport
        }
        let engine: any PlaybackTransport = if usePCM {
            try PCMPlayback(mode: mode, spatial: spatialEnabled, primesSuccessor: gaplessEnabled)
        } else {
            QueuePlayback(spatial: spatialEnabled)
        }
        engine.volume = outputVolume
        engine.successor = { [weak self] id, failures in
            self?.successor(after: id, excluding: failures, usingPCM: usePCM)
        }
        engine.onAdvance = { [weak self] id, time in self?.advance(entryID: id, seconds: time) }
        engine.onTransition = { [weak self] id in self?.transition(to: id) }
        engine.onEnd = { [weak self] in self?.ended() }
        engine.onError = { [weak self] id, error in self?.report(error, id: id) }
        transport = engine
        return engine
    }

    private func resolve(_ entry: QueueEntry) -> PCMPlayback.Source? {
        let track = library.track(id: entry.track.id) ?? entry.track
        guard let lease = library.access(track) else { return nil }
        return PCMPlayback.Source(id: entry.id, url: track.url, lease: lease)
    }

    private func usesPCM(for track: AudioTrack) -> Bool {
        if gaplessEnabled || mode == .offline { return true }
        guard let channels = track.channels, (1...Int(PCMStreamFormat.channels)).contains(channels),
              let sampleRate = track.sampleRate, sampleRate > 0, sampleRate <= PCMStreamFormat.sampleRate else { return false }
        return Self.sharedPCMCodecs.contains(track.codec)
    }

    private func successor(after id: UUID, excluding failures: Set<UUID>, usingPCM: Bool) -> PCMPlayback.Source? {
        let excluded = failures.union(inheritedTransportFailures)
        transportTransition = nil
        let source: PCMPlayback.Source? = queueState.successor(after: id, repeatMode: repeatMode, excluding: excluded) { entry in
            guard let source = resolve(entry) else { return nil }
            let track = library.track(id: entry.track.id) ?? entry.track
            if usesPCM(for: track) != usingPCM {
                transportTransition = (entry, excluded)
            }
            return source
        }
        return transportTransition == nil ? source : nil
    }

    private func transition(to id: UUID) {
        guard let entry = queue.first(where: { $0.id == id }) else { return }
        flushHistory()
        current = library.track(id: entry.track.id) ?? entry.track
        currentEntryID = id
        updatePosition(livePosition)
        seekRevision &+= 1
        playbackError = nil
        playingOccurrenceStarted = false
        endedOccurrence = false
        saveSession()
        notifyNowPlaying()
    }

    private func advance(entryID: UUID, seconds: Double) {
        guard currentEntryID == entryID, let current, seconds > 0 else { return }
        if !playingOccurrenceStarted {
            inheritedTransportFailures.removeAll()
            playingOccurrenceStarted = true
            onTrackStarted?(current)
        }
        pendingListen += seconds
        if pendingListen >= 1 { flushHistory() }
    }

    private func flushHistory() {
        guard pendingListen > 0, let current else { return }
        let seconds = pendingListen
        pendingListen = 0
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
        endedOccurrence = true
        saveSession()
        notifyNowPlaying()
    }

    private func report(_ error: Error, id: UUID) {
        guard let entry = queue.first(where: { $0.id == id }) else { return }
        playbackError = String(localized: "Couldn't play \(entry.track.title). \(error.localizedDescription)")
    }

    private func startTicker() {
        guard mode == .realtime, ticker == nil else { return }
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
        timeLabels.update(position: seconds, duration: current?.duration ?? 0)
    }

    private func boundedPosition(_ seconds: Double) -> Double {
        guard seconds.isFinite else { return 0 }
        let duration = current?.duration ?? 0
        return duration.isFinite && duration > 0
            ? min(duration, max(0, seconds))
            : max(0, seconds)
    }

    private func saveSession() {
        guard let currentEntryID else { return }
        if var savedSession {
            if savedSession.entry != currentEntryID {
                savedSession.entry = currentEntryID
                savedSession.focus = queueState.savedFocus(for: currentEntryID)
                self.savedSession = savedSession
            }
            guard let focus = savedSession.focus else { return }
            let checkpoint = Checkpoint(
                revision: savedSession.revision, current: focus,
                position: focus == currentEntryID ? livePosition : 0,
                ended: focus == currentEntryID && endedOccurrence
            )
            if let data = try? JSONEncoder().encode(checkpoint) {
                defaults.set(data, forKey: Self.checkpointKey)
            }
            return
        }

        let revision = UUID()
        guard var session = queueState.session(current: currentEntryID, position: { livePosition }, ended: endedOccurrence) else {
            clearSavedSession()
            savedSession = (revision, currentEntryID, nil)
            return
        }
        session.revision = revision
        guard let data = try? JSONEncoder().encode(session) else { return }
        defaults.set(data, forKey: Self.sessionKey)
        defaults.set(nil, forKey: Self.checkpointKey)
        savedSession = (revision, currentEntryID, session.current)
    }

    private func clearSavedSession() {
        defaults.set(nil, forKey: Self.sessionKey)
        defaults.set(nil, forKey: Self.checkpointKey)
        savedSession = nil
    }

    private func saveSettings() {
        let settings = Settings(
            volume: outputVolume,
            shuffle: shuffleEnabled,
            repeatMode: currentRepeatMode,
            locked: lockEnabled,
            preventDuplicates: deduplicationEnabled,
            gapless: gaplessEnabled,
            spatialAudio: spatialEnabled
        )
        defaults.set(try? JSONEncoder().encode(settings), forKey: Self.settingsKey)
    }
}
