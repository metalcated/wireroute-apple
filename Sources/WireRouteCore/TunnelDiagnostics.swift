// SPDX-License-Identifier: MIT

import Foundation
import SQLite3

/// Only suppress an exact repeat of a successfully applied route. The deadline is
/// measured from the last application, so a stream of repeats cannot extend it.
struct TunnelRouteFilter<Route: Equatable> {
    private var applied: (route: Route, at: TimeInterval)?

    func isDuplicate(_ route: Route, now: TimeInterval) -> Bool {
        guard let applied, now >= applied.at, now - applied.at < 5 else { return false }
        return route == applied.route
    }

    mutating func applied(_ route: Route, now: TimeInterval) {
        applied = (route, now)
    }

    mutating func invalidate() { applied = nil }
}

/// The pinned Go backend reports attempts on its logger threads. Extract only
/// the event kind and timestamp before returning from that callback.
final class TunnelBackendEvents: @unchecked Sendable {
    typealias Event = TunnelHealthSnapshot.Event

    private let lock = NSLock()
    private var pending = [(Event, Date)]()

    func observe(_ message: String, at date: @autoclosure () -> Date = Date()) {
        let event: Event
        if message == "UDP bind has been updated" {
            event = .bindUpdated
        } else if message.hasSuffix(" - Sending handshake initiation") {
            event = .handshakeAttempt
        } else if message.hasSuffix(" - Received handshake response") {
            event = .handshakeReply
        } else if message.contains(" - Failed to send handshake initiation:") {
            event = .handshakeSendFailed
        } else if message.hasSuffix(" attempts, giving up"), message.contains(" - Handshake did not complete after ") {
            event = .handshakeExhausted
        } else if message.hasPrefix("Unable to update bind, try ") {
            event = .bindFailed
        } else {
            return
        }

        lock.withLock {
            if pending.count == 64 { pending.removeFirst() }
            pending.append((event, date()))
        }
    }

    func drain() -> [(Event, Date)] {
        lock.withLock {
            defer { pending.removeAll(keepingCapacity: true) }
            return pending
        }
    }
}

/// Called only under the Activity store's database lock. The session foreign
/// key covers existing clear, profile-deletion and retention operations.
enum TunnelDiagnostics {
    typealias Entry = TunnelHealthSnapshot.Entry

    static let limit = 512

    struct Row: Identifiable, Sendable {
        let id: Int64
        let session: Int64
        let entry: Entry
    }

    enum StoreError: Error { case sqlite, invalidSession }

    private static func execute(_ sql: String, on db: OpaquePointer) throws {
        guard sqlite3_exec(db, sql, nil, nil, nil) == SQLITE_OK else { throw StoreError.sqlite }
    }

    private static func prepare(_ sql: String, on db: OpaquePointer, profile: UUID) throws -> OpaquePointer {
        var statement: OpaquePointer?
        guard sqlite3_prepare_v2(db, sql, -1, &statement, nil) == SQLITE_OK, let statement else {
            throw StoreError.sqlite
        }
        sqlite3_bind_text(statement, 1, profile.uuidString, -1, unsafeBitCast(-1, to: sqlite3_destructor_type.self))
        return statement
    }

    static func createSchema(on db: OpaquePointer) throws {
        try execute("""
            CREATE TABLE IF NOT EXISTS tunnel_health_events (
                id INTEGER PRIMARY KEY,
                session_id INTEGER NOT NULL REFERENCES activity_sessions(id) ON DELETE CASCADE,
                profile_id TEXT NOT NULL,
                recorded_at REAL NOT NULL,
                payload BLOB NOT NULL
            );
            CREATE INDEX IF NOT EXISTS health_profile ON tunnel_health_events(profile_id, id);
            CREATE INDEX IF NOT EXISTS health_session ON tunnel_health_events(session_id);
            """, on: db)
    }

    static func append(_ entries: [Entry], profile: UUID, session: Int64, since: Date,
                       on db: OpaquePointer) throws {
        guard !entries.isEmpty else { return }
        try execute("BEGIN IMMEDIATE", on: db)
        do {
            let insert = try prepare("""
                INSERT INTO tunnel_health_events(session_id, profile_id, recorded_at, payload)
                SELECT id, profile_id, ?3, ?4 FROM activity_sessions WHERE profile_id = ?1 AND id = ?2
                """, on: db, profile: profile)
            defer { sqlite3_finalize(insert) }
            sqlite3_bind_int64(insert, 2, session)
            let encoder = JSONEncoder()
            for entry in entries.suffix(limit) {
                sqlite3_reset(insert)
                sqlite3_bind_double(insert, 3, entry.date.timeIntervalSince1970)
                let data = try encoder.encode(entry)
                let status = data.withUnsafeBytes { bytes in
                    sqlite3_bind_blob(insert, 4, bytes.baseAddress, Int32(bytes.count),
                                      unsafeBitCast(-1, to: sqlite3_destructor_type.self))
                }
                guard status == SQLITE_OK, sqlite3_step(insert) == SQLITE_DONE else { throw StoreError.sqlite }
                guard sqlite3_changes(db) == 1 else { throw StoreError.invalidSession }
            }
            let prune = try prepare("""
                DELETE FROM tunnel_health_events WHERE profile_id = ?1 AND
                (recorded_at < ?2 OR id <= (SELECT id FROM tunnel_health_events WHERE profile_id = ?1
                ORDER BY id DESC LIMIT 1 OFFSET \(limit)))
                """, on: db, profile: profile)
            defer { sqlite3_finalize(prune) }
            sqlite3_bind_double(prune, 2, since.timeIntervalSince1970)
            guard sqlite3_step(prune) == SQLITE_DONE else { throw StoreError.sqlite }
            try execute("COMMIT", on: db)
        } catch {
            try? execute("ROLLBACK", on: db)
            throw error
        }
    }

    static func read(profile: UUID, since: Date, on db: OpaquePointer) throws -> [Row] {
        let query = try prepare("""
            SELECT id, session_id, payload FROM tunnel_health_events
            WHERE profile_id = ?1 AND recorded_at >= ?2 ORDER BY id DESC LIMIT \(limit)
            """, on: db, profile: profile)
        defer { sqlite3_finalize(query) }
        sqlite3_bind_double(query, 2, since.timeIntervalSince1970)
        let decoder = JSONDecoder()
        var rows = [Row]()
        while true {
            switch sqlite3_step(query) {
            case SQLITE_ROW:
                guard let bytes = sqlite3_column_blob(query, 2) else { continue }
                let data = Data(bytes: bytes, count: Int(sqlite3_column_bytes(query, 2)))
                guard let entry = try? decoder.decode(Entry.self, from: data) else { continue }
                rows.append(Row(id: sqlite3_column_int64(query, 0), session: sqlite3_column_int64(query, 1), entry: entry))
            case SQLITE_DONE:
                return rows.sorted { $0.entry.date == $1.entry.date ? $0.id > $1.id : $0.entry.date > $1.entry.date }
            default:
                throw StoreError.sqlite
            }
        }
    }
}
