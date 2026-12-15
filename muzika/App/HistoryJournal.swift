import Foundation
import SQLite3
import Synchronization

nonisolated final class HistoryJournal: Sendable {
    private let legacy: URL
    private let database: URL
    private let recoveryFile: URL
    private let queue = DispatchQueue(label: "muzika.history", qos: .utility)
    private struct PendingBatch {
        var events: [ListeningEvent] = []
        var staged: [ListeningEvent]?
    }

    private let pending = Mutex(PendingBatch())

    init(file: URL) {
        legacy = file
        database = file.appendingPathExtension("sqlite")
        recoveryFile = file.appendingPathExtension("pending")
    }

    enum Snapshot: Sendable {
        case ready([ListeningEvent])
        case readOnly([ListeningEvent])
        case busy
    }

    enum SaveResult: Sendable {
        case committed
        case staged(databaseError: (any Error)?)
        case failed(any Error)
    }

    private enum ReadFailure: Error {
        case busy
    }

    func restore() -> Snapshot {
        queue.sync { loadSnapshot() }
    }

    private func loadSnapshot() -> Snapshot {
        let older = (try? JSONDecoder().decode([ListeningEvent].self, from: Data(contentsOf: legacy))) ?? []
        let saved: [ListeningEvent]
        do {
            saved = try readJournal()
        } catch ReadFailure.busy {
            return .busy
        } catch {
            return .readOnly(older + ((try? readRecovery()) ?? []))
        }
        guard let recovery = try? readRecovery(), !recovery.isEmpty else { return .ready(older + saved) }
        pending.withLock { batch in
            batch.events = Self.merging(recovery, with: batch.events)
            batch.staged = recovery
        }
        _ = persist([], canWrite: true)
        return .ready(older + Self.merging(saved, with: recovery))
    }

    @concurrent
    func loadWhenAvailable() async -> Snapshot? {
        var delay = Duration.milliseconds(100)
        while !Task.isCancelled {
            let snapshot = restore()
            guard case .busy = snapshot else { return snapshot }
            do { try await Task.sleep(for: delay) } catch { return nil }
            delay = min(delay * 2, .seconds(2))
        }
        return nil
    }

    private func readJournal() throws -> [ListeningEvent] {
        guard FileManager.default.fileExists(atPath: database.path) else { return [] }
        var result: [ListeningEvent] = []
        try unsafe withDatabase(flags: SQLITE_OPEN_READWRITE) { db in
            var empty = false
            try unsafe withStatement(db, "SELECT 1 FROM sqlite_schema LIMIT 1") { statement in
                switch unsafe sqlite3_step(statement) {
                case SQLITE_DONE: empty = true
                case SQLITE_ROW: break
                default: throw CocoaError(.fileReadCorruptFile)
                }
            }
            if empty { return }
            try unsafe withStatement(db, "SELECT payload FROM plays ORDER BY sequence") { statement in
                let decoder = JSONDecoder()
                while true {
                    let step = unsafe sqlite3_step(statement)
                    if step == SQLITE_DONE { return }
                    guard step == SQLITE_ROW, let bytes = unsafe sqlite3_column_blob(statement, 0) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let count = unsafe Int(sqlite3_column_bytes(statement, 0))
                    guard count > 0 else { throw CocoaError(.fileReadCorruptFile) }
                    let data = unsafe Data(bytes: bytes, count: count)
                    result.append(try decoder.decode(ListeningEvent.self, from: data))
                }
            }
        }
        return result
    }

    private func readRecovery() throws -> [ListeningEvent] {
        do {
            let data = try Data(contentsOf: recoveryFile)
            return try JSONDecoder().decode([ListeningEvent].self, from: data)
        } catch CocoaError.fileReadNoSuchFile {
            return []
        }
    }

    private static func merging(_ earlier: [ListeningEvent], with later: [ListeningEvent]) -> [ListeningEvent] {
        guard !earlier.isEmpty else { return later }
        var merged = earlier
        var positions = Dictionary(earlier.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
        for event in later {
            if let index = positions[event.id] {
                if event.seconds > merged[index].seconds { merged[index] = event }
            } else {
                positions[event.id] = merged.count
                merged.append(event)
            }
        }
        return merged
    }

    func enqueue(_ updates: [ListeningEvent]) {
        queue.async { [self] in _ = persist(updates, canWrite: true) }
    }

    func flush(_ updates: [ListeningEvent], canWrite: Bool) -> SaveResult {
        queue.sync { persist(updates, canWrite: canWrite) }
    }

    func finish(_ updates: [ListeningEvent], canWrite: Bool, completion: @escaping @Sendable (SaveResult) -> Void) {
        queue.async { [self] in completion(persist(updates, canWrite: canWrite)) }
    }

    private func persist(_ updates: [ListeningEvent], canWrite: Bool) -> SaveResult {
        pending.withLock { batch in
            if !updates.isEmpty { batch.events = Self.merging(batch.events, with: updates) }
            guard !batch.events.isEmpty else { return .committed }
            var databaseError: (any Error)?
            if canWrite {
                do {
                    try write(batch.events)
                    if let staged = batch.staged, (try? readRecovery()) == staged {
                        try? FileManager.default.removeItem(at: recoveryFile)
                    }
                    batch = PendingBatch()
                    return .committed
                } catch {
                    databaseError = error
                }
            }
            do {
                let recovery = try readRecovery()
                if recovery != batch.staged {
                    batch.events = Self.merging(recovery, with: batch.events)
                }
                if recovery != batch.events { try stage(batch.events) }
                batch.staged = batch.events
                return .staged(databaseError: databaseError)
            } catch {
                return .failed(error)
            }
        }
    }

    private func stage(_ events: [ListeningEvent]) throws {
        try FileManager.default.createDirectory(at: recoveryFile.deletingLastPathComponent(), withIntermediateDirectories: true)
        try JSONEncoder().encode(events).write(to: recoveryFile, options: .atomic)
    }

    private func write(_ events: [ListeningEvent]) throws {
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try unsafe withDatabase(flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) { db in
            try unsafe execute(db, """
                CREATE TABLE IF NOT EXISTS plays (
                    sequence INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, payload BLOB NOT NULL
                )
                """)
            try unsafe execute(db, "BEGIN IMMEDIATE")
            do {
                try unsafe withStatement(db, """
                    INSERT INTO plays (id, payload) VALUES (?, ?)
                    ON CONFLICT(id) DO UPDATE SET payload=excluded.payload
                    WHERE json_extract(CAST(excluded.payload AS TEXT), '$.seconds')
                        > json_extract(CAST(plays.payload AS TEXT), '$.seconds')
                    """) { statement in
                    let encoder = JSONEncoder()
                    for event in events {
                        try unsafe save(event.id.uuidString, data: encoder.encode(event), using: statement)
                    }
                }
                try unsafe execute(db, "COMMIT")
            } catch {
                try? unsafe execute(db, "ROLLBACK")
                throw error
            }
        }
    }

    private func save(_ id: String, data: Data, using statement: OpaquePointer) throws {
        guard !data.isEmpty else { throw CocoaError(.fileWriteUnknown) }
        try id.withCString { key in
            try unsafe data.withUnsafeBytes { bytes in
                defer {
                    unsafe sqlite3_reset(statement)
                    unsafe sqlite3_clear_bindings(statement)
                }
                guard unsafe sqlite3_bind_text(statement, 1, key, -1, nil) == SQLITE_OK,
                      unsafe sqlite3_bind_blob64(statement, 2, bytes.baseAddress, UInt64(bytes.count), nil) == SQLITE_OK,
                      unsafe sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    private func withDatabase(flags: Int32, perform: (OpaquePointer) throws -> Void) throws {
        var handle: OpaquePointer?
        let status = unsafe sqlite3_open_v2(database.path, &handle, flags, nil)
        defer { unsafe sqlite3_close(handle) }
        if status == SQLITE_BUSY || status == SQLITE_LOCKED { throw ReadFailure.busy }
        guard status == SQLITE_OK, let handle = unsafe handle else { throw CocoaError(.fileReadUnknown) }
        if flags & SQLITE_OPEN_CREATE != 0 { unsafe sqlite3_busy_timeout(handle, 250) }
        do {
            try unsafe perform(handle)
        } catch {
            let result = unsafe sqlite3_errcode(handle)
            if result == SQLITE_BUSY || result == SQLITE_LOCKED { throw ReadFailure.busy }
            throw error
        }
    }

    private func withStatement(_ db: OpaquePointer, _ sql: String, perform: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard unsafe sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement = unsafe statement else { throw CocoaError(.fileReadCorruptFile) }
        defer { unsafe sqlite3_finalize(statement) }
        try unsafe perform(statement)
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard unsafe sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
}
