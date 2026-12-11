import Foundation
import SQLite3
import Synchronization

nonisolated final class HistoryJournal: Sendable {
    private let legacy: URL
    private let database: URL
    private let queue = DispatchQueue(label: "muzika.history", qos: .utility)
    private let pending = Mutex<[ListeningEvent]>([])

    init(file: URL) {
        legacy = file
        database = file.appendingPathExtension("sqlite")
    }

    func restore() -> (events: [ListeningEvent], canSave: Bool) {
        var older: [ListeningEvent] = []
        do {
            older = try JSONDecoder().decode([ListeningEvent].self, from: Data(contentsOf: legacy))
        } catch CocoaError.fileReadNoSuchFile {
        } catch {
            return ((try? readJournal()) ?? [], false)
        }
        do {
            return (older + (try readJournal()), true)
        } catch {
            return (older, false)
        }
    }

    private func readJournal() throws -> [ListeningEvent] {
        guard FileManager.default.fileExists(atPath: database.path) else { return [] }
        var result: [ListeningEvent] = []
        try withDatabase(flags: SQLITE_OPEN_READWRITE) { db in
            var empty = false
            try withStatement(db, "SELECT 1 FROM sqlite_schema LIMIT 1") { statement in
                switch sqlite3_step(statement) {
                case SQLITE_DONE: empty = true
                case SQLITE_ROW: break
                default: throw CocoaError(.fileReadCorruptFile)
                }
            }
            if empty { return }
            try withStatement(db, "SELECT payload FROM plays ORDER BY sequence") { statement in
                let decoder = JSONDecoder()
                while true {
                    let step = sqlite3_step(statement)
                    if step == SQLITE_DONE { return }
                    guard step == SQLITE_ROW, let bytes = sqlite3_column_blob(statement, 0) else {
                        throw CocoaError(.fileReadCorruptFile)
                    }
                    let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(statement, 0)))
                    result.append(try decoder.decode(ListeningEvent.self, from: data))
                }
            }
        }
        return result
    }

    func enqueue(_ updates: [ListeningEvent]) {
        queue.async { [self] in
            pending.withLock { events in
                for event in updates {
                    if events.last?.id == event.id { events.removeLast() }
                    events.append(event)
                }
                guard !events.isEmpty else { return }
                if (try? write(events)) != nil { events.removeAll() }
            }
        }
    }

    func waitForWrites() {
        queue.sync {}
    }

    private func write(_ events: [ListeningEvent]) throws {
        try FileManager.default.createDirectory(at: database.deletingLastPathComponent(), withIntermediateDirectories: true)
        try withDatabase(flags: SQLITE_OPEN_READWRITE | SQLITE_OPEN_CREATE) { db in
            try execute(db, """
                CREATE TABLE IF NOT EXISTS plays (
                    sequence INTEGER PRIMARY KEY, id TEXT UNIQUE NOT NULL, payload BLOB NOT NULL
                )
                """)
            try execute(db, "BEGIN IMMEDIATE")
            do {
                try withStatement(db, """
                    INSERT INTO plays (id, payload) VALUES (?, ?)
                    ON CONFLICT(id) DO UPDATE SET payload=excluded.payload
                    """) { statement in
                    let encoder = JSONEncoder()
                    for event in events {
                        try save(event.id.uuidString, data: encoder.encode(event), using: statement)
                    }
                }
                try execute(db, "COMMIT")
            } catch {
                try? execute(db, "ROLLBACK")
                throw error
            }
        }
    }

    private func save(_ id: String, data: Data, using statement: OpaquePointer) throws {
        try id.withCString { key in
            try data.withUnsafeBytes { bytes in
                defer {
                    sqlite3_reset(statement)
                    sqlite3_clear_bindings(statement)
                }
                guard sqlite3_bind_text(statement, 1, key, -1, nil) == SQLITE_OK,
                      sqlite3_bind_blob64(statement, 2, bytes.baseAddress, UInt64(bytes.count), nil) == SQLITE_OK,
                      sqlite3_step(statement) == SQLITE_DONE else { throw CocoaError(.fileWriteUnknown) }
            }
        }
    }

    private func withDatabase(flags: Int32, perform: (OpaquePointer) throws -> Void) throws {
        var handle: OpaquePointer?
        let status = sqlite3_open_v2(database.path, &handle, flags, nil)
        defer { sqlite3_close(handle) }
        guard status == SQLITE_OK, let handle else { throw CocoaError(.fileReadUnknown) }
        sqlite3_busy_timeout(handle, 1000)
        try perform(handle)
    }

    private func withStatement(_ db: OpaquePointer, _ sql: String, perform: (OpaquePointer) throws -> Void) throws {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK,
              let statement else { throw CocoaError(.fileReadCorruptFile) }
        defer { sqlite3_finalize(statement) }
        try perform(statement)
    }

    private func execute(_ db: OpaquePointer, _ sql: String) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw CocoaError(.fileWriteUnknown) }
    }
}
