// SPDX-License-Identifier: MIT

import Foundation
import SQLite3
import XCTest
@testable import WireRouteCore

final class TunnelDiagnosticsTests: XCTestCase {
    private let profile = UUID()
    private let other = UUID()
    private let start = Date(timeIntervalSince1970: 1_800_000_000)

    func testDuplicateFilterRequiresConfirmedSameRouteAndDoesNotSlide() {
        struct Route: Equatable {
            let path: Int
            let endpoint: Int
        }
        var filter = TunnelRouteFilter<Route>()
        let first = Route(path: 1, endpoint: 1)
        XCTAssertFalse(filter.isDuplicate(first, now: 0))
        filter.applied(first, now: 1)
        XCTAssertFalse(filter.isDuplicate(first, now: 0))
        XCTAssertTrue(filter.isDuplicate(first, now: 2))
        XCTAssertTrue(filter.isDuplicate(first, now: 5.999))
        XCTAssertFalse(filter.isDuplicate(first, now: 6))
        XCTAssertFalse(filter.isDuplicate(Route(path: 2, endpoint: 1), now: 2))
        XCTAssertFalse(filter.isDuplicate(Route(path: 1, endpoint: 2), now: 2))
        filter.invalidate()
        XCTAssertFalse(filter.isDuplicate(first, now: 3))
    }

    func testCellularBurstPreservesOfflineGapFirstReplyAndEndpointChanges() throws {
        var monitor = TunnelHealthMonitor(profileID: profile, mtu: 1280, supportsCheck: true)
        let zero = WireRouteActivityPeerCounters(peerIdentifier: "private", receivedBytes: 0, sentBytes: 0, lastHandshake: nil)
        monitor.changePath(to: .wiFi, now: 0, date: start)
        monitor.resolved(.ipv4, at: start)
        monitor.changePath(to: .unavailable, now: 1, date: start)
        monitor.changePath(to: .unavailable, now: 1.1, date: start)
        for offset in [0.183, 0.584, 0.585, 2.116, 4.606, 7.605, 10.608, 13.619, 16.614, 20.722, 26.804, 34.333, 35.717] {
            monitor.changePath(to: .cellular, now: 1 + offset, date: start, baseline: [zero])
            monitor.resolved(.ipv6, at: start)
            if offset == 7.605 {
                let reply = WireRouteActivityPeerCounters(peerIdentifier: "private", receivedBytes: 92,
                                                          sentBytes: 296, lastHandshake: start.addingTimeInterval(7.391))
                XCTAssertNil(monitor.sample([reply], now: 10, date: start.addingTimeInterval(10), recoveryEnabled: true))
            }
        }
        XCTAssertEqual(try XCTUnwrap(monitor.snapshot.responseDelay), 8.817, accuracy: 0.001)
        monitor.changePath(to: .wiFi, now: 38.381, date: start, baseline: [zero])
        monitor.resolved(.ipv4, at: start)
        let events = monitor.drainHistory()
        let restored = try XCTUnwrap(events.first { $0.event == .pathRestored })
        XCTAssertEqual(try XCTUnwrap(restored.seconds), 0.183, accuracy: 0.0001)
        XCTAssertEqual(restored.previous, .wiFi)
        XCTAssertEqual(restored.transport, .cellular)
        XCTAssertEqual(events.compactMap(\.family), [.ipv4, .ipv6, .ipv4])
        XCTAssertEqual(events.filter { $0.event == .response }.count, 1)
        XCTAssertEqual(events.filter { $0.event == .handshakeCompleted }.count, 1)
        XCTAssertEqual(events.filter { $0.event == .pathChanged }.map(\.previous), [nil, .cellular])
        XCTAssertEqual(events.filter { $0.event == .pathRestored }.count, 1)
        XCTAssertTrue(monitor.drainHistory().isEmpty)
        XCTAssertEqual(monitor.snapshot.attempts, 0)
    }

    func testRouteNoiseDoesNotResetCheckOrHideResult() {
        var monitor = TunnelHealthMonitor(profileID: profile, mtu: 1280, supportsCheck: true)
        let zero = WireRouteActivityPeerCounters(peerIdentifier: "private", receivedBytes: 0, sentBytes: 0, lastHandshake: nil)
        monitor.changePath(to: .wiFi, now: 0, date: start, baseline: [zero])
        XCTAssertEqual(monitor.requestCheck(now: 1, date: start, currentHandshake: nil), .handshake)
        monitor.changePath(to: .wiFi, now: 2, date: start)
        let reply = WireRouteActivityPeerCounters(peerIdentifier: "private", receivedBytes: 92, sentBytes: 148, lastHandshake: start)
        XCTAssertNil(monitor.sample([reply], now: 5, date: start, recoveryEnabled: true))
        for _ in 0..<200 { monitor.record(.routeUpdated, at: start) }
        XCTAssertEqual(monitor.snapshot.lastCheckResult?.event, .checkPassed)
        XCTAssertEqual(monitor.snapshot.lastCheckResult?.seconds, 4)
        XCTAssertEqual(monitor.snapshot.lastCheckResult?.automatic, false)
        XCTAssertEqual(monitor.drainHistory().count, 128)
        monitor.changePath(to: .unavailable, now: 6, date: start)
        XCTAssertNil(monitor.snapshot.lastCheckResult)
    }

    func testTwoPeersRecordOnlyTheirOwnNewCompletions() {
        var monitor = TunnelHealthMonitor(profileID: profile, mtu: 1280, supportsCheck: false)
        func peer(_ name: String, _ offset: TimeInterval) -> WireRouteActivityPeerCounters {
            WireRouteActivityPeerCounters(peerIdentifier: name, receivedBytes: 0, sentBytes: 0,
                                          lastHandshake: start.addingTimeInterval(offset))
        }
        monitor.changePath(to: .wiFi, now: 0, date: start, baseline: [peer("a", -3), peer("b", -5)])
        XCTAssertNil(monitor.sample([peer("b", 1), peer("a", 2)], now: 3, date: start, recoveryEnabled: true))
        XCTAssertNil(monitor.sample([peer("a", 2), peer("b", 1)], now: 4, date: start, recoveryEnabled: true))
        let completed = monitor.drainHistory().filter { $0.event == .handshakeCompleted }
        XCTAssertEqual(completed.map(\.date), [start.addingTimeInterval(1), start.addingTimeInterval(2)])
    }

    func testBackendAllowlistDoesNotKeepRawMessages() throws {
        let buffer = TunnelBackendEvents()
        buffer.observe("secret - Sending handshake initiation")
        buffer.observe("secret - Received handshake response")
        buffer.observe("secret - Received invalid response message from secret")
        buffer.observe("secret - Failed to send handshake initiation: secret")
        buffer.observe("secret - Handshake did not complete after 20 attempts, giving up")
        buffer.observe("Unable to update bind, try 1: secret")
        buffer.observe("UDP bind has been updated")
        var monitor = TunnelHealthMonitor(profileID: profile, mtu: 1280, supportsCheck: true)
        for (event, time) in buffer.drain() { monitor.record(event, at: time) }
        let events = monitor.drainHistory()
        XCTAssertEqual(events.map(\.event), [.handshakeAttempt, .handshakeReply, .handshakeSendFailed,
                                            .handshakeExhausted, .bindFailed, .bindUpdated])
        XCTAssertTrue(buffer.drain().isEmpty)
        let json = try XCTUnwrap(String(data: JSONEncoder().encode(events), encoding: .utf8))
        XCTAssertFalse(json.contains("secret"))
        XCTAssertFalse(json.contains(profile.uuidString))
        for _ in 0..<100 { buffer.observe("secret - Sending handshake initiation") }
        XCTAssertEqual(buffer.drain().count, 64)
    }

    private func withStore(_ test: (OpaquePointer) throws -> Void) throws {
        var db: OpaquePointer?
        XCTAssertEqual(sqlite3_open(":memory:", &db), SQLITE_OK)
        let database = try XCTUnwrap(db)
        defer { sqlite3_close(database) }
        XCTAssertEqual(sqlite3_exec(database, """
            PRAGMA foreign_keys=ON;
            CREATE TABLE activity_sessions(id INTEGER PRIMARY KEY, profile_id TEXT, ended_at REAL);
            INSERT INTO activity_sessions VALUES (1, '\(profile)', 1), (2, '\(other)', 2), (3, '\(profile)', NULL);
            """, nil, nil, nil), SQLITE_OK)
        try TunnelDiagnostics.createSchema(on: database)
        try test(database)
    }

    func testHistoryReopenRetentionClearAndProfileIsolation() throws {
        try withStore { db in
            let first = TunnelHealthSnapshot.Entry(date: start, event: .sessionStopped, transport: .wiFi,
                                                   stopReason: 1, attempts: 2)
            let second = TunnelHealthSnapshot.Entry(date: start.addingTimeInterval(1), event: .pathRestored,
                                                    transport: .cellular, previous: .wiFi, seconds: 0.183)
            try TunnelDiagnostics.append([first], profile: profile, session: 1, since: start, on: db)
            try TunnelDiagnostics.append([first], profile: other, session: 2, since: start, on: db)
            try TunnelDiagnostics.append([second], profile: profile, session: 3, since: start, on: db)
            try TunnelDiagnostics.createSchema(on: db)
            XCTAssertEqual(try TunnelDiagnostics.read(profile: profile, since: start, on: db).map(\.entry), [second, first])
            XCTAssertEqual(try TunnelDiagnostics.read(profile: profile, since: second.date, on: db).map(\.entry), [second])
            XCTAssertThrowsError(try TunnelDiagnostics.append([first], profile: other, session: 1, since: start, on: db))
            XCTAssertEqual(sqlite3_exec(db, "DELETE FROM activity_sessions WHERE ended_at IS NOT NULL AND id=1", nil, nil, nil), SQLITE_OK)
            XCTAssertEqual(try TunnelDiagnostics.read(profile: profile, since: start, on: db).map(\.session), [3])
            XCTAssertEqual(try TunnelDiagnostics.read(profile: other, since: start, on: db).map(\.session), [2])
            XCTAssertThrowsError(try TunnelDiagnostics.append([first], profile: profile, session: 1, since: start, on: db))
        }
    }

    func testBoundedHistoryAndFailedBatchRollback() throws {
        try withStore { db in
            let entry = TunnelHealthSnapshot.Entry(date: start, event: .handshakeAttempt, transport: .cellular)
            let batch = Array(repeating: entry, count: 100)
            for _ in 0..<6 { try TunnelDiagnostics.append(batch, profile: profile, session: 3, since: start, on: db) }
            let rows = try TunnelDiagnostics.read(profile: profile, since: start, on: db)
            XCTAssertEqual(rows.count, TunnelDiagnostics.limit)
            var broken = entry
            broken.seconds = .nan
            XCTAssertThrowsError(try TunnelDiagnostics.append([entry, broken], profile: profile, session: 3, since: start, on: db))
            XCTAssertEqual(try TunnelDiagnostics.read(profile: profile, since: start, on: db).map(\.id), rows.map(\.id))
            let latest = TunnelHealthSnapshot.Entry(date: start.addingTimeInterval(10), event: .handshakeReply,
                                                    transport: .cellular)
            try TunnelDiagnostics.append([latest], profile: profile, session: 3, since: latest.date, on: db)
            XCTAssertEqual(try TunnelDiagnostics.read(profile: profile, since: start, on: db).map(\.entry), [latest])
        }
    }
}
