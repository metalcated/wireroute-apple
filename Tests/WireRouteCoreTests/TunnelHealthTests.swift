// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import WireRouteCore

final class TunnelHealthTests: XCTestCase {
    private let start = Date(timeIntervalSince1970: 1_800_000_000)
    private let id = UUID()

    private func monitor(active: Bool = true) -> TunnelHealthMonitor {
        var monitor = TunnelHealthMonitor(profileID: id, mtu: 1380, supportsCheck: active)
        monitor.changePath(to: .wiFi, now: 0, date: start)
        return monitor
    }

    private func peer(_ sent: UInt64, rx: UInt64 = 0, key: String = "test-peer",
                      handshake: Date? = nil) -> WireRouteActivityPeerCounters {
        WireRouteActivityPeerCounters(peerIdentifier: key, receivedBytes: rx, sentBytes: sent, lastHandshake: handshake)
    }

    @discardableResult
    private func tick(_ monitor: inout TunnelHealthMonitor, at time: Int, received: UInt64 = 0,
                      enabled: Bool = true) -> TunnelHealthMonitor.Action? {
        monitor.sample([peer(UInt64(time * 200), rx: received)], now: Double(time),
                       date: start.addingTimeInterval(Double(time)), recoveryEnabled: enabled)
    }

    func testIdleOldHandshakeAndKeepalivesNeverRecover() {
        var monitor = monitor()
        for index in 0 ... 80 {
            let sample = peer(UInt64(index * 32), handshake: start.addingTimeInterval(-600))
            XCTAssertNil(monitor.sample([sample], now: Double(index * 5), date: start, recoveryEnabled: true))
        }
        XCTAssertEqual(monitor.snapshot.status, .idle)
        XCTAssertEqual(monitor.snapshot.attempts, 0)
        XCTAssertNil(monitor.snapshot.lastReceived)
    }

    func testInterruptedUploadDoesNotRebindOnOneWayTrafficAlone() {
        var monitor = monitor()
        for time in stride(from: 0, through: 15, by: 5) {
            XCTAssertNil(tick(&monitor, at: time))
        }
        XCTAssertEqual(tick(&monitor, at: 20), .handshake)
        XCTAssertEqual(monitor.snapshot.status, .checking)
        XCTAssertNil(tick(&monitor, at: 25, received: 32))
        XCTAssertEqual(monitor.snapshot.status, .receiving)
        XCTAssertEqual(monitor.snapshot.attempts, 0)
    }

    func testSustainedFailureEscalatesOnceThenStopsAndRearmsOnReply() {
        var monitor = monitor()
        var actions: [TunnelHealthMonitor.Action] = []
        for time in stride(from: 0, through: 250, by: 5) {
            if let action = tick(&monitor, at: time) { actions.append(action) }
        }
        XCTAssertEqual(actions, [.handshake, .rebind, .handshake, .refreshEndpoint])
        XCTAssertEqual(monitor.snapshot.attempts, 2)
        XCTAssertEqual(monitor.snapshot.status, .stalled)
        XCTAssertTrue(monitor.stillAwaitingBackup(from: peer(50000)))
        XCTAssertFalse(monitor.stillAwaitingBackup(from: peer(50000, rx: 1)))
        XCTAssertNil(tick(&monitor, at: 255, received: 1024))
        XCTAssertFalse(monitor.exhaustedPrimaryRecovery)
        XCTAssertEqual(monitor.snapshot.events.first?.event, .recoveryConfirmed)
        let history = monitor.drainHistory()
        XCTAssertEqual(history.filter { $0.event == .checkStarted }.compactMap(\.automatic), [true, true])
        XCTAssertEqual(history.filter { $0.event == .rebind }.compactMap(\.attempts), [1, 2])
        XCTAssertEqual(history.last?.attempts, 2)
        for time in stride(from: 260, through: 290, by: 5) {
            tick(&monitor, at: time, received: 1024)
        }
        XCTAssertEqual(monitor.snapshot.attempts, 3)
        XCTAssertEqual(monitor.snapshot.status, .recovering)
    }

    func testFailedCheckAllowsGracePeriodAndRecoveryHasCooldown() {
        var monitor = monitor()
        for time in stride(from: 0, through: 20, by: 5) { tick(&monitor, at: time) }
        monitor.handshakeFailed(at: start)
        XCTAssertEqual(monitor.snapshot.events.first?.event, .checkFailed)
        XCTAssertNil(tick(&monitor, at: 30))
        XCTAssertEqual(tick(&monitor, at: 35), .rebind)
        for time in stride(from: 40, through: 65, by: 5) {
            XCTAssertNil(tick(&monitor, at: time))
        }
        XCTAssertEqual(monitor.snapshot.attempts, 1)
        XCTAssertEqual(monitor.snapshot.status, .stalled)
    }

    func testStopRecoveryMidCheckAndReenable() {
        var monitor = monitor()
        for time in stride(from: 0, through: 20, by: 5) { tick(&monitor, at: time) }
        XCTAssertEqual(monitor.snapshot.status, .checking)
        for time in stride(from: 25, through: 80, by: 5) {
            XCTAssertNil(tick(&monitor, at: time, enabled: false))
        }
        XCTAssertEqual(monitor.snapshot.status, .stalled)
        XCTAssertEqual(tick(&monitor, at: 85), .handshake)
        XCTAssertEqual(monitor.snapshot.attempts, 0)
    }

    func testHandoffRequiresNewIncomingTrafficAndResetsCheck() {
        var monitor = monitor()
        for time in stride(from: 0, through: 20, by: 5) { tick(&monitor, at: time) }
        let baseline = peer(4200, rx: 100, handshake: start)
        monitor.changePath(to: .cellular, now: 21, date: start, baseline: [baseline])
        XCTAssertNil(monitor.sample([baseline], now: 25, date: start, recoveryEnabled: true))
        XCTAssertNil(monitor.snapshot.responseDelay)
        XCTAssertEqual(monitor.snapshot.status, .idle)
        let reply = peer(4250, rx: 130, handshake: start)
        XCTAssertNil(monitor.sample([reply], now: 30, date: start, recoveryEnabled: true))
        XCTAssertEqual(monitor.snapshot.received, 30)
        XCTAssertEqual(monitor.snapshot.sent, 50)
        XCTAssertEqual(monitor.snapshot.responseDelay, 9)
        XCTAssertEqual(monitor.snapshot.transport, .cellular)
        XCTAssertEqual(monitor.snapshot.attempts, 0)
        monitor.changePath(to: .wiFi, now: 31, date: start, baseline: [reply])
        XCTAssertNil(monitor.snapshot.responseDelay)
        XCTAssertNil(monitor.snapshot.lastReceived)
        XCTAssertEqual(monitor.snapshot.events.first?.transport, .wiFi)
    }

    func testOfflineCancelsRecoveryAndRejectsChecks() {
        var monitor = monitor()
        for time in stride(from: 0, through: 20, by: 5) { tick(&monitor, at: time) }
        monitor.changePath(to: .unavailable, now: 21, date: start)
        XCTAssertNil(tick(&monitor, at: 40))
        XCTAssertNil(monitor.requestCheck(now: 41, date: start, currentHandshake: nil))
        XCTAssertEqual(monitor.snapshot.status, .offline)
        monitor.changePath(to: .cellular, now: 45, date: start)
        XCTAssertNil(tick(&monitor, at: 50))
        XCTAssertEqual(monitor.snapshot.status, .waiting)
        XCTAssertEqual(monitor.snapshot.attempts, 0)
    }

    func testCounterRollbackMissingSampleSleepAndPeerChangeResetEvidence() {
        for scenario in 0 ... 3 {
            var monitor = monitor()
            for time in stride(from: 0, through: 20, by: 5) { tick(&monitor, at: time) }
            switch scenario {
            case 0: XCTAssertNil(monitor.sample([peer(0)], now: 25, date: start, recoveryEnabled: true))
            case 1: XCTAssertNil(monitor.sample([], now: 25, date: start, recoveryEnabled: true))
            case 2: XCTAssertNil(tick(&monitor, at: 40))
            default:
                XCTAssertNil(monitor.sample([peer(5000, key: "other")], now: 25, date: start, recoveryEnabled: true))
            }
            XCTAssertNil(tick(&monitor, at: 45))
            XCTAssertEqual(monitor.snapshot.attempts, 0)
        }
    }

    func testManualCheckRequiresNewHandshakeAndIsRateLimited() {
        var monitor = monitor()
        tick(&monitor, at: 0)
        XCTAssertEqual(monitor.requestCheck(now: 1, date: start, currentHandshake: start), .handshake)
        XCTAssertNil(monitor.requestCheck(now: 2, date: start, currentHandshake: nil))
        let previous = peer(0, rx: 12, handshake: start)
        XCTAssertNil(monitor.sample([previous], now: 5, date: start, recoveryEnabled: false))
        XCTAssertEqual(monitor.snapshot.status, .checking)
        let fresh = peer(0, rx: 18, handshake: start.addingTimeInterval(7))
        XCTAssertNil(monitor.sample([fresh], now: 10, date: start, recoveryEnabled: false))
        XCTAssertEqual(monitor.snapshot.lastCheckResult?.event, .checkPassed)
        XCTAssertNil(monitor.requestCheck(now: 12, date: start, currentHandshake: fresh.lastHandshake))
        XCTAssertEqual(monitor.requestCheck(now: 17, date: start, currentHandshake: fresh.lastHandshake), .handshake)
        XCTAssertNil(monitor.snapshot.lastCheckResult)
        monitor.handshakeFailed(at: start)
        XCTAssertEqual(monitor.snapshot.lastCheckResult?.event, .checkFailed)
        monitor.changePath(to: .cellular, now: 18, date: start)
        XCTAssertNil(monitor.snapshot.lastCheckResult)
    }

    func testManualCheckTimeoutAndItsOwnWireGuardRetriesNeverCauseRepair() {
        var monitor = monitor()
        tick(&monitor, at: 0)
        XCTAssertEqual(monitor.requestCheck(now: 1, date: start, currentHandshake: nil), .handshake)
        for index in 1 ... 20 {
            XCTAssertNil(monitor.sample([peer(UInt64(index * 148))], now: Double(index * 5),
                                        date: start, recoveryEnabled: true))
        }
        XCTAssertTrue(monitor.snapshot.events.contains { $0.event == .checkTimeout })
        XCTAssertEqual(monitor.snapshot.attempts, 0)
    }

    func testMultiplePeersAreObservationOnlyAndIndependentOfOrder() {
        var monitor = monitor(active: false)
        for time in 0 ... 50 {
            let peers = [peer(UInt64(time * 500)), peer(200, rx: 100, key: "peer-two")]
            let ordered = time.isMultiple(of: 2) ? peers : Array(peers.reversed())
            XCTAssertNil(monitor.sample(ordered, now: Double(time * 5), date: start, recoveryEnabled: true))
        }
        XCTAssertEqual(monitor.snapshot.sent, 500)
        XCTAssertEqual(monitor.snapshot.received, 0)
        XCTAssertNil(monitor.requestCheck(now: 251, date: start, currentHandshake: nil))
        XCTAssertEqual(monitor.snapshot.attempts, 0)
    }

    func testSnapshotRedactionBoundedHistoryAndCommandSeparation() throws {
        var monitor = monitor()
        for index in 0 ... 14 {
            monitor.changePath(to: index.isMultiple(of: 2) ? .cellular : .wiFi, now: Double(index), date: start)
        }
        let raw = "private_key=not-for-ui\npublic_key=sensitive-identity\nendpoint=example.test:123\ntx_bytes=120\nrx_bytes=5"
        let counters = WireRouteActivityRuntimeParser.peerCounters(from: raw)
        _ = monitor.sample(counters, now: 15, date: start, recoveryEnabled: true)
        let data = try JSONEncoder().encode(monitor.snapshot)
        let text = try XCTUnwrap(String(data: data, encoding: .utf8))
        for secret in ["not-for-ui", "sensitive-identity", "example.test", "private_key", "endpoint="] {
            XCTAssertFalse(text.contains(secret))
        }
        XCTAssertEqual(monitor.snapshot.events.count, 12)
        XCTAssertEqual(try JSONDecoder().decode(TunnelHealthSnapshot.self, from: data), monitor.snapshot)
        let request = try JSONEncoder().encode(TunnelHealthRequest(profileID: id, action: .check))
        XCTAssertThrowsError(try JSONDecoder().decode(AutomaticProfileProviderCommand.self, from: request))
        for code: UInt8 in [0, 1, 2] {
            XCTAssertThrowsError(try JSONDecoder().decode(TunnelHealthRequest.self, from: Data([code])))
        }
    }

    func testLateEndpointResolutionRejectedAfterProgressOrCounterReset() {
        var monitor = monitor()
        for time in stride(from: 0, through: 110, by: 5) { tick(&monitor, at: time) }
        XCTAssertEqual(monitor.snapshot.attempts, 2)
        XCTAssertTrue(monitor.stillAwaitingResponse(from: peer(22_000)))
        XCTAssertFalse(monitor.stillAwaitingResponse(from: peer(22_001, rx: 50)))
        XCTAssertFalse(monitor.stillAwaitingResponse(from: peer(22_001, handshake: start)))
        XCTAssertFalse(monitor.stillAwaitingResponse(from: peer(0)))
        XCTAssertFalse(monitor.stillAwaitingResponse(from: peer(22_000, key: "another")))
        monitor.changePath(to: .cellular, now: 111, date: start)
        XCTAssertFalse(monitor.stillAwaitingResponse(from: peer(22_000)))
    }

    func testSamplingGapDoesNotReplenishRepairBudgetDuringAnOutage() {
        var monitor = monitor()
        for time in stride(from: 0, through: 130, by: 5) { tick(&monitor, at: time) }
        monitor.unavailable()
        for time in stride(from: 250, through: 410, by: 5) {
            XCTAssertNil(tick(&monitor, at: time))
        }
        XCTAssertEqual(monitor.snapshot.attempts, 2)
    }

    func testRecoveryPreferenceSurvivesReopenAndIsScopedToProfile() throws {
        let suite = "WireRoute.test.\(UUID())"
        let defaults = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertTrue(TunnelHealthPreference.enabled(in: defaults, for: id))
        TunnelHealthPreference.set(false, in: defaults, for: id)
        let reopened = try XCTUnwrap(UserDefaults(suiteName: suite))
        XCTAssertFalse(TunnelHealthPreference.enabled(in: reopened, for: id))
        XCTAssertTrue(TunnelHealthPreference.enabled(in: reopened, for: UUID()))
        TunnelHealthPreference.set(true, in: defaults, for: id)
        XCTAssertTrue(TunnelHealthPreference.enabled(in: reopened, for: id))
        defaults.removePersistentDomain(forName: suite)
    }
}
