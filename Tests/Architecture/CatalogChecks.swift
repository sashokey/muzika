import Foundation
import Observation

@MainActor
enum CatalogChecks {
    typealias Check = (Bool, String) -> Void

    static func run(_ root: URL, _ check: Check) async throws {
        var errors = LibraryReadErrors()
        let folder = root.appending(path: "offline-a", directoryHint: .isDirectory)
        let file = root.appending(path: "offline-b/song.flac")
        errors.skipOffline(folder)
        errors.skipOffline(file)
        errors.skipOffline(folder)
        check(errors.count == 2, "Offline items must be unique")
        check(errors.isOffline(folder.appending(path: "album/song.flac").path) &&
              errors.isOffline(file.path) && !errors.isOffline(root.appending(path: "offline-ab/song.flac").path),
              "Offline matches must respect path boundaries")
        try await failedMetadataRead(root, check)
        try await reusedLocation(root, check)
        try await openReplacement(root, check)
        try await openDuringCleanup(root, check)
        try await openMovedFileDuringCleanup(root, cancel: false, check)
        try await openMovedFileDuringCleanup(root, cancel: true, check)
        try await replaceAfterMoveBeforeCleanup(root, check)
        try await undoMoveDuringCleanup(root, check)
        try await moveAfterClearingIndex(root, check)
        try await reopenUnavailableSource(root, check)
        try await reuseBeforeScan(root, check)
        try await cleanupMovedIssue(root, check)
        try await renamedSource(root, check)
        try await nestedRename(root, parentFirst: true, check)
        try await nestedRename(root, parentFirst: false, check)
        try await unchangedIndex(root, check)
        try await cancelPausedScan(root, check)
        try await concurrentRenewal(root, check)
        try await temporaryArtwork(root, check)
        try await retryLyrics(root, check)
    }

    private struct Fixture {
        let directory: URL
        let audio: URL
        let index: URL
        let original: Data
        let library: LibraryStore
        let state: AppState
        let defaults = MemoryDefaults()
        var playback: PlaybackController { state.playback }

        @MainActor
        init(_ root: URL, name: String) throws {
            directory = root.appending(path: name, directoryHint: .isDirectory)
            audio = directory.appending(path: "song.flac")
            index = root.appending(path: "\(name).json")
            let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            original = try Data(contentsOf: tests.appending(path: "Playback/Fixtures/Excerpt.flac"))
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: false)
            try original.write(to: audio)
            library = LibraryStore(storageURL: index)
            state = AppState(
                library: library, history: HistoryStore(file: root.appending(path: "\(name)-plays.json"), defaults: defaults),
                preferences: Preferences(defaults: defaults),
                playback: PlaybackController(library: library, defaults: defaults, mode: .offline)
            )
        }
    }

    private static func failedMetadataRead(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "unreadable")
        await f.library.addSource(f.directory)
        let song = f.library.tracks[0]
        f.playback.addToQueue([song, song], next: false)
        f.playback.seek(to: 1.5)
        let order = f.playback.queue
        try Data().write(to: f.audio, options: .atomic)
        await f.library.rescan()
        check(f.library.scanIssues.count == 1 && f.library.track(id: song.id) != nil,
              "An existing track was discarded during an incomplete write")
        let issues = f.library.scanIssues
        await f.library.cleanupMissingFiles()
        check(f.library.scanIssues == issues && LibraryStore(storageURL: f.index).scanIssues == issues,
              "Cleanup erased a metadata failure without rereading the file")
        try f.original.write(to: f.audio, options: .atomic)
        await f.library.rescan()
        let restored = PlaybackController(library: LibraryStore(storageURL: f.index), defaults: f.defaults, mode: .offline)
        restored.restore()
        check(restored.queue == order && restored.position == 1.5 && f.library.scanIssues.isEmpty,
              "A temporary metadata failure lost occurrences, position or original import time")
        try FileManager.default.moveItem(at: f.audio, to: root.appending(path: "removed.flac"))
        await f.library.rescan()
        check(f.playback.queue.isEmpty, "A removed file remained queued without a window")
        try Data().write(to: f.audio)
        await f.library.rescan()
        check(f.library.scanIssues.count == 1, "Missing initial read error")
        try FileManager.default.moveItem(at: f.audio, to: root.appending(path: "absent.flac"))
        await f.library.cleanupMissingFiles()
        check(f.library.scanIssues.isEmpty, "Cleanup retained a removed file issue")
    }

    private static func reuseBeforeScan(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "open-first")
        await f.library.addSource(f.directory)
        let old = f.library.tracks[0]
        let moved = root.appending(path: "open-moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.directory, to: moved)
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: false)
        try f.original.write(to: f.audio)
        let replacement = await f.library.indexTemporary([f.audio])[0]
        f.playback.addToQueue([replacement], next: false)
        await f.library.rescan()
        check(replacement.id != old.id && replacement.isTemporary && f.playback.current?.url.path == f.audio.path,
              "Opening an old path before rescan redirected the queue to the moved source")
        check(f.library.track(id: old.id)?.url.path == moved.appending(path: "song.flac").path,
              "The original lost its ID during explicit open")
    }

    private static func cleanupMovedIssue(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "issue-before")
        await f.library.addSource(f.directory)
        try Data().write(to: f.audio, options: .atomic)
        await f.library.rescan()
        let moved = root.appending(path: "issue-after", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.directory, to: moved)
        await f.library.cleanupMissingFiles()
        let expected = moved.appending(path: "song.flac").path
        let reopened = LibraryStore(storageURL: f.index)
        check(f.library.scanIssues.map(\.url.path) == [expected] && reopened.scanIssues == f.library.scanIssues,
              "Cleanup lost a still unreadable file after its source moved")
    }

    private static func openDuringCleanup(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "open-during-cleanup")
        await f.library.addSource(f.directory)
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let full = try Data(contentsOf: tests.appending(path: "Playback/Fixtures/Full.flac"))
        let cleanup = Task.immediate { @MainActor in await f.library.cleanupMissingFiles() }
        f.library.pauseScan()
        try full.write(to: f.audio, options: .atomic)
        let opened = await f.library.indexTemporary([f.audio])
        f.library.resumeScan()
        await cleanup.value
        f.library.flush()
        check(opened.first?.duration == 12 && f.library.tracks.first?.duration == 12 &&
              LibraryStore(storageURL: f.index).tracks.first?.duration == 12,
              "Concurrent cleanup reverted an explicitly refreshed file")
    }

    private static func openMovedFileDuringCleanup(_ root: URL, cancel: Bool, _ check: Check) async throws {
        let f = try Fixture(root, name: "moving-\(cancel)")
        let sibling = f.directory.appending(path: "second.flac")
        try f.original.write(to: sibling)
        await f.library.addSource(f.directory)
        let first = try readTrack(at: f.audio, from: f.library)
        let second = try readTrack(at: sibling, from: f.library)
        f.playback.addToQueue([first, second], next: false)
        f.playback.seek(to: 1.5)
        let occurrence = f.playback.currentEntryID
        let cleanup = Task.immediate { @MainActor in await f.library.cleanupMissingFiles() }
        f.library.pauseScan()
        let moved = root.appending(path: "moved-\(cancel)", directoryHint: .isDirectory)
        let target = moved.appending(path: "song.flac")
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        try FileManager.default.moveItem(at: f.directory, to: moved)
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: false)
        try FileManager.default.copyItem(at: tests.appending(path: "Playback/Fixtures/Full.flac"), to: f.audio)
        check(f.library.access(first) == nil, "The moved bookmark fell back to an unrelated readable file")
        let opened = await f.library.indexTemporary([target, f.audio])
        check(f.library.access(first) == nil, "The old snapshot still authorized the reused path")
        check(opened.last.flatMap { f.library.access($0) } != nil, "The separately opened replacement lost access")
        check(f.library.isScanPaused && f.library.sources.first?.url.path == moved.path,
              "Explicit open must relocate the source without ending the pause")
        check(opened.count == 2 && opened.first?.id == first.id && opened.first?.url.path == target.path &&
              opened.last?.id != first.id && opened.last?.duration == 12 && opened.last?.isTemporary == true,
              "Opening the destination returned the file at the reused old path")
        check(f.playback.currentEntryID == occurrence && f.playback.position == 1.5 &&
              f.playback.current?.url.path == target.path && f.playback.queue.last?.track.url.path == moved.appending(path: "second.flac").path,
              "The paused queue kept stale source URLs or lost its position")
        if let selected = opened.first, let lease = f.library.access(selected) {
            defer { withExtendedLifetime(lease) {} }
            let actual = try await AudioFileMetadata.read(selected.url, addedAt: .now, isTemporary: false)
            check(actual.duration == 3, "The selected URL read \(actual.duration) seconds instead of 3")
        } else {
            check(false, "The moved destination could not be opened")
        }
        if cancel { f.library.cancelScan() } else { f.library.resumeScan() }
        await cleanup.value
        f.library.flush()
        let restored = LibraryStore(storageURL: f.index)
        check(restored.track(id: first.id)?.url.path == target.path &&
              restored.track(id: second.id)?.url.path == moved.appending(path: "second.flac").path &&
              restored.tracks.count == 2, "Cleanup or restart reverted the relocation, cancel = \(cancel)")
    }

    private static func replaceAfterMoveBeforeCleanup(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "already-moved")
        await f.library.addSource(f.directory)
        let track = try readTrack(at: f.audio, from: f.library)
        let moved = root.appending(path: "destination-before-cleanup", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.directory, to: moved)
        let cleanup = Task.immediate { @MainActor in await f.library.cleanupMissingFiles() }
        f.library.pauseScan()
        let target = moved.appending(path: "song.flac")
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        try Data(contentsOf: tests.appending(path: "Playback/Fixtures/Full.flac")).write(to: target, options: .atomic)
        let opened = await f.library.indexTemporary([target])
        f.library.resumeScan()
        await cleanup.value
        f.library.flush()
        let read = LibraryStore(storageURL: f.index)
        check(opened.first?.id == track.id && opened.first?.duration == 12 && read.track(id: track.id)?.duration == 12,
              "Cleanup restored the old duration when the source moved before cleanup")
    }

    private static func undoMoveDuringCleanup(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "undo-move")
        await f.library.addSource(f.directory)
        let original = try readTrack(at: f.audio, from: f.library)
        let away = root.appending(path: "undo-away", directoryHint: .isDirectory)
        let moved = away.appending(path: "song.flac")
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let full = try Data(contentsOf: tests.appending(path: "Playback/Fixtures/Full.flac"))
        let cleanup = Task.immediate { @MainActor in await f.library.cleanupMissingFiles() }
        let library = f.library
        withObservationTracking {
            _ = library.scanProgress
        } onChange: {
            MainActor.assumeIsolated { library.pauseScan() }
        }
        while library.isScanning && !library.isScanPaused { await Task.yield() }
        guard library.isScanPaused, library.scanProgress?.currentSourceName == f.directory.lastPathComponent else {
            check(false, "Cleanup did not pause after resolving the original folder")
            library.cancelScan()
            await cleanup.value
            return
        }
        try FileManager.default.moveItem(at: f.directory, to: away)
        try full.write(to: moved, options: .atomic)
        let first = await f.library.indexTemporary([moved])
        try FileManager.default.moveItem(at: away, to: f.directory)
        let returned = await f.library.indexTemporary([f.audio])
        f.library.resumeScan()
        await cleanup.value
        f.library.flush()
        let restored = LibraryStore(storageURL: f.index)
        check(first.first?.duration == 12 && returned.first?.url.path == f.audio.path &&
              restored.availableTrack(id: original.id)?.url.path == f.audio.path &&
              restored.track(id: original.id)?.duration == 12, "A pending update points to an undone folder move")
    }

    private static func moveAfterClearingIndex(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "move-twice")
        await f.library.addSource(f.directory)
        let original = try readTrack(at: f.audio, from: f.library)
        let middle = root.appending(path: "middle", directoryHint: .isDirectory)
        let last = root.appending(path: "destination-after-clear", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.directory, to: middle)
        await f.library.rescan()
        f.library.clearIndex()
        try FileManager.default.moveItem(at: middle, to: last)
        try FileManager.default.createDirectory(at: middle, withIntermediateDirectories: false)
        let reused = middle.appending(path: "song.flac")
        try f.original.write(to: reused)
        let opened = await f.library.indexTemporary([last.appending(path: "song.flac"), reused])
        await f.library.rescan()
        check(opened.count == 2 && opened.first?.id == original.id && opened.last?.id != original.id &&
              f.library.tracks.first?.id == original.id, "An alias followed the reused path after clearing the index")
    }

    private static func reopenUnavailableSource(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "unavailable-move")
        await f.library.addSource(f.directory)
        let track = try readTrack(at: f.audio, from: f.library)
        let destination = root.appending(path: "available-again", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.directory, to: destination)
        let reopened = LibraryStore(storageURL: f.index)
        let target = destination.appending(path: "song.flac")
        let opened = await reopened.indexTemporary([target])
        check(opened.first?.id == track.id && reopened.sources.first?.status == .ready &&
              reopened.availableTrack(id: track.id)?.url.path == target.path,
              "A source moved between launches stayed unavailable after explicit open")
    }

    private static func readTrack(at url: URL, from library: LibraryStore) throws -> AudioTrack {
        guard let track = library.tracks.first(where: { $0.url.path == url.path }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        return track
    }

    private static func openReplacement(_ root: URL, _ check: Check) async throws {
        let tests = URL(filePath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
        let full = try Data(contentsOf: tests.appending(path: "Playback/Fixtures/Full.flac"))
        for folder in [true, false] {
            let f = try Fixture(root, name: "explicit-\(folder)")
            await f.library.addSource(f.directory)
            let old = f.library.tracks[0]
            try full.write(to: f.audio, options: .atomic)
            let library = LibraryStore(storageURL: f.index)
            let songs = await library.indexTemporary([folder ? f.directory : f.audio])
            let player = PlaybackController(library: library, defaults: f.defaults, mode: .offline)
            player.addToQueue(songs, next: false)
            player.seek(to: 8)
            library.flush()
            let restored = LibraryStore(storageURL: f.index)
            check(player.current?.duration == 12 && player.position == 8 && player.current?.id == old.id &&
                  restored.track(id: old.id)?.duration == 12 && player.current?.addedAt == old.addedAt,
                  "Explicit open reused a replaced file, folder = \(folder)")
        }
    }

    private static func reusedLocation(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "reused")
        await f.library.addSource(f.directory)
        let old = f.library.tracks[0]
        f.state.history.listened(old, seconds: 1)
        let moved = root.appending(path: "moved", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.directory, to: moved)
        await f.library.rescan()
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: false)
        try f.original.write(to: f.audio)
        let opened = await f.library.indexTemporary([f.audio])[0]
        f.playback.addToQueue([opened], next: false)
        let entry = f.playback.currentEntryID
        f.library.removeSource(f.library.sources[0])
        f.library.flush()
        let cold = LibraryStore(storageURL: f.index)
        let coldOpened = await cold.indexTemporary([f.audio])
        check(coldOpened.first?.id == opened.id, "Removing a moved source recycled its ID after restart")
        await f.library.addSource(f.directory)
        check(f.library.sessionTracks.count == 1 && f.playback.current?.isTemporary == false,
              "The same URL was kept twice after promotion")
        check(f.state.history.recent(in: f.library.sessionTracks).isEmpty,
              "An unrelated file inherited the moved song's history")
        let restored = PlaybackController(library: LibraryStore(storageURL: f.index), defaults: f.defaults, mode: .offline)
        restored.restore()
        check(restored.queue.count == 1 && restored.currentEntryID == entry && restored.current?.id == opened.id,
              "A promoted temporary occurrence was lost on restart")
        f.state.history.flush()
    }

    private static func renamedSource(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "before")
        await f.library.addSource(f.directory)
        let song = f.library.tracks[0]
        let sourceID = f.library.sources[0].id
        f.state.history.listened(song, seconds: 1)
        f.state.history.flush()
        f.playback.addToQueue([song], next: false)
        f.playback.seek(to: 1)
        let entry = f.playback.currentEntryID
        let destination = root.appending(path: "after", directoryHint: .isDirectory)
        try FileManager.default.moveItem(at: f.directory, to: destination)
        await f.library.rescan(force: true)
        let moved = destination.appending(path: "song.flac")
        check(f.library.sources.first?.id == sourceID && f.library.track(id: song.id)?.url.path == moved.path,
              "A renamed source changed track identity")
        check(f.playback.currentEntryID == entry && f.playback.position == 1 && f.playback.current?.url.path == moved.path,
              "Queue did not follow its source")
        check(f.state.history.recent(in: f.library.sessionTracks).first?.url.path == moved.path,
              "History lost its association after a source rename")
        try FileManager.default.createDirectory(at: f.directory, withIntermediateDirectories: false)
        try f.original.write(to: f.audio)
        let temporary = await f.library.indexTemporary([f.audio])[0]
        f.playback.addToQueue([temporary], next: false)
        let queued = f.playback.queue.last?.id
        await f.library.addSource(f.directory)
        check(f.library.sessionTracks.count == 2 && f.playback.queue.last?.track.isTemporary == false,
              "Promoting the temporary file at the old location created a duplicate")
        let reopened = LibraryStore(storageURL: f.index)
        let session = PlaybackController(library: reopened, defaults: f.defaults, mode: .offline)
        session.restore()
        check(session.queue.last?.id == queued && session.queue.last?.track.url.path == f.audio.path,
              "The promoted occurrence was lost after relaunch")
        let imported = await reopened.indexTemporary([f.audio, moved])
        check(reopened.tracks.count == 2 && imported.count == 2 && imported.first?.id != song.id &&
              imported.last?.id == song.id && imported.allSatisfy { !$0.isTemporary },
              "Reusing the old path collided with the renamed track after reopening")
        reopened.removeSource(reopened.sources[1])
        check(reopened.tracks.count == 1 && reopened.tracks.first?.id == song.id,
              "Removing the new folder deleted the old identity")
    }

    private static func nestedRename(_ root: URL, parentFirst: Bool, _ check: Check) async throws {
        let f = try Fixture(root, name: "nested-\(parentFirst)")
        let original = f.directory.appending(path: "old", directoryHint: .isDirectory)
        let moved = f.directory.appending(path: "new", directoryHint: .isDirectory)
        let file = original.appending(path: "child.flac")
        let manager = FileManager.default
        try manager.createDirectory(at: original, withIntermediateDirectories: false)
        try f.original.write(to: file)
        await f.library.addSources(parentFirst ? [f.directory, original] : [original, f.directory])
        guard let child = f.library.tracks.first(where: { $0.url.path == file.path }) else {
            throw CocoaError(.fileReadNoSuchFile)
        }
        f.playback.addToQueue([child], next: false)
        try manager.moveItem(at: original, to: moved)
        try manager.createDirectory(at: original, withIntermediateDirectories: false)
        try f.original.write(to: file)
        await f.library.rescan()
        let expected = moved.appending(path: "child.flac").path
        check(f.library.sources.contains { $0.url.path == moved.path }, "The test folder bookmark did not follow its target")
        check(f.library.tracks.count == 3 && f.playback.current?.url.path == expected &&
              f.library.track(id: child.id)?.url.path == expected, "A nested folder redirected the queue, parent first = \(parentFirst)")
    }

    private static func unchangedIndex(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "unchanged")
        await f.library.addSource(f.directory)
        func inode() throws -> UInt64 {
            let attributes = try FileManager.default.attributesOfItem(atPath: f.index.path)
            guard let value = attributes[.systemFileNumber] as? NSNumber else { throw CocoaError(.fileReadUnknown) }
            return value.uint64Value
        }
        let before = try inode()
        let scan = f.library.lastCompletedScan
        await f.library.cleanupMissingFiles()
        let cleaned = try inode()
        check(cleaned == before && scan == f.library.lastCompletedScan, "Empty cleanup replaced the index")
        await f.library.rescan()
        let rescanned = try inode()
        let restored = LibraryStore(storageURL: f.index)
        check(rescanned == cleaned && scan != restored.lastCompletedScan &&
              restored.lastCompletedScan == f.library.lastCompletedScan,
              "Unchanged rescan rewrote the catalog or failed to persist its timestamp")
    }

    private static func temporaryArtwork(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "temporary")
        let image = f.directory.appending(path: "cover.png")
        let first = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAQAAAACCAIAAADwyuo0AAAAEElEQVR4nGMQCe2BIwZkDgBf4gepNINS1AAAAABJRU5ErkJggg==")!
        let second = Data(base64Encoded: "iVBORw0KGgoAAAANSUhEUgAAAAcAAAACCAIAAAAb/VE3AAAAEElEQVR4nGMQCe3BRAxYRQEgbw1naEWGzAAAAABJRU5ErkJggg==")!
        try first.write(to: image)
        let song = await f.library.indexTemporary([f.directory])[0]
        let old = await BrowseArtwork.loadThumbnail(for: song, in: f.library, pixelSize: 88)
        try second.write(to: image, options: .atomic)
        let reopened = await f.library.indexTemporary([f.directory])[0]
        let thumbnail = await BrowseArtwork.loadThumbnail(for: reopened, in: f.library, pixelSize: 88)
        check(old?.width == 4 && thumbnail?.width == 7, "A reopened temporary track kept its old artwork")
    }

    private static func cancelPausedScan(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "cancel")
        await f.library.addSource(f.directory)
        let last = f.library.lastCompletedScan
        let another = f.directory.appending(path: "new.flac")
        try f.original.write(to: another)
        let scan = Task.immediate { @MainActor in await f.library.rescan() }
        f.library.pauseScan()
        check(f.library.isScanPaused && f.library.isScanning, "Pause must apply to the active scan")
        f.library.cancelScan()
        await scan.value
        check(!f.library.isScanning && !f.library.isScanPaused && f.library.scanProgress == nil &&
              f.library.tracks.count == 1 && f.library.lastCompletedScan == last, "Cancelled scan published a partial result")
        await f.library.rescan()
        check(f.library.tracks.count == 2, "A new scan was blocked by the previous cancellation")
        f.library.clearIndex()
        f.library.removeSource(f.library.sources[0])
        f.library.flush()
        let reopened = LibraryStore(storageURL: f.index)
        check(reopened.sources.isEmpty && !reopened.hasIndexedTracks, "Pending writes restored removed tracks")
    }

    private static func concurrentRenewal(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "renewal")
        let writer = LibraryIndexWriter(url: f.index)
        let scans = LibraryScanCoordinator()
        let source = LibrarySource(url: f.directory)
        var files: [AudioTrack.ID: IndexedAudioFile] = [:]
        func save(_ catalog: [AudioTrack.ID: IndexedAudioFile]) -> Task<Result<UUID, Error>, Never> {
            writer.enqueue(.init(sources: [source], files: catalog, completedAt: nil, issues: [], sidecars: nil),
                           change: .catalog)
        }
        await scans.run([source], files: files, mode: .index) { report, _ in
            let saving = save(report.files)
            scans.afterPublication { _ = save(files) }
            if case .success = await saving.value { files = report.files }
        }
        writer.flush()
        let restored = LibraryStore(storageURL: f.index)
        check(restored.tracks.first?.url.path == f.audio.path,
              "Concurrent bookmark persistence overwrote the newly scanned files")
    }

    private static func retryLyrics(_ root: URL, _ check: Check) async throws {
        let f = try Fixture(root, name: "retry-lyrics")
        try Data("[00:00.00]First".utf8).write(to: f.directory.appending(path: "song.lrc"))
        await f.library.addSource(f.directory)
        let song = f.library.tracks[0]
        var cache = BrowseLyricsIndex(revision: f.library.lyricsRevision)
        let away = root.appending(path: "away.flac")
        try FileManager.default.moveItem(at: f.audio, to: away)
        _ = cache.add(await f.library.rawLyrics(for: song), for: song.id)
        check(cache[song.id] == nil, "A transient error was cached as missing lyrics")
        try FileManager.default.moveItem(at: away, to: f.audio)
        await f.library.rescan()
        cache.useRevision(f.library.lyricsRevision)
        if cache[song.id] == nil { _ = cache.add(await f.library.rawLyrics(for: song), for: song.id) }
        check(cache[song.id] == "first", "Search did not retry the recovered track")
    }
}
