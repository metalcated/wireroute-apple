// SPDX-License-Identifier: MIT
import XCTest
@testable import WireRouteCore

final class TunnelLinkTests: XCTestCase {
    func testDestinationMustBeUnicastAndRouted() throws {
        let allowed = try ["192.0.2.0/24", "2001:db8::/48"].map(RoutePrefix.init)
        XCTAssertEqual(PacketSizeTest.family(of: "192.0.2.4", routes: allowed), .ipv4)
        XCTAssertEqual(PacketSizeTest.family(of: "2001:db8::5", routes: allowed), .ipv6)
        for value in ["198.51.100.5", "2001:db8:1::1", "example.invalid", "192.0.2.1/32"] {
            XCTAssertNil(PacketSizeTest.family(of: value, routes: allowed))
        }
        let full = try ["0.0.0.0/0", "::/0"].map(RoutePrefix.init)
        for value in ["::", "::1", "::ffff:127.0.0.1", "ff02::1", "127.0.0.1", "0.0.0.0", "169.254.1.3", "255.255.255.255", "224.0.0.1", "fe80::1%en0"] {
            XCTAssertNil(PacketSizeTest.family(of: value, routes: full), value)
        }
    }

    func testSizesBoundedAndExplicitMTURespected() {
        XCTAssertEqual(PacketSizeTest.sizes(mtu: 1280), [64, 576, 1200, 1280, 1281])
        XCTAssertEqual(PacketSizeTest.sizes(mtu: 1380).suffix(2), [1380, 1381])
        XCTAssertEqual(PacketSizeTest.sizes(mtu: 576), [64, 576, 577])
        XCTAssertTrue(PacketSizeTest.sizes(mtu: 0).isEmpty)
        XCTAssertEqual(PacketSizeTest.overhead(.ipv6), 80)
        XCTAssertEqual(PacketSizeTest.overhead(.ipv4), 60)
        XCTAssertNil(PacketSizeTest.overhead(.both))
        XCTAssertNil(PacketSizeTest.overhead(nil))
    }

    func testReplyValidationIgnoresUnrelatedMessages() {
        for family in IPFamily.allCases {
            let request = PacketSizeTest.echo(size: 1281, family: family, token: 0x1122334455667788)
            XCTAssertEqual(request.count, 1281 - (family == .ipv4 ? 20 : 40))
            var response = request
            response[0] = family == .ipv4 ? 0 : 129
            XCTAssertTrue(PacketSizeTest.matches(response, request: request, family: family))
            if family == .ipv4 {
                var header = [UInt8](repeating: 0, count: 20)
                header[0] = 0x45
                XCTAssertTrue(PacketSizeTest.matches(header + response, request: request, family: family))
            }
            XCTAssertFalse(PacketSizeTest.matches(request, request: request, family: family))
            response[8] ^= 1
            XCTAssertFalse(PacketSizeTest.matches(response, request: request, family: family))
            XCTAssertFalse(PacketSizeTest.matches([], request: request, family: family))
        }
    }

    func testNoBindingNoProbeAndNoFallback() throws {
        let link = TunnelLink(id: UUID(), index: 0, networkMTU: nil, activeMTU: 1280)
        let routes = [try RoutePrefix("0.0.0.0/0")]
        XCTAssertEqual(PacketSizeTest.probe(address: "192.0.2.1", routes: routes, link: link, size: 64), .unavailable)
        XCTAssertNil(TunnelLink.readMTU("missing-device"))
    }
}


extension TunnelLinkTests {
    func testScopedTrial() throws {
        let profile = UUID()
        let path = UUID()
        let id = UUID()
        var value = TunnelHealthSnapshot(profileID: profile, mtu: 1280, supportsCheck: true)
        value.resolvedFamily = .ipv4
        value.status = .receiving
        XCTAssertNil(MTUTrial.candidate(value, configured: nil))
        value.link = TunnelLink(id: path, index: 2, networkMTU: 1500, activeMTU: 1280)
        XCTAssertNil(MTUTrial.candidate(value, configured: 1280))
        XCTAssertEqual(MTUTrial.candidate(value, configured: nil), 1420)
        value.status = .recovering
        XCTAssertNil(MTUTrial.candidate(value, configured: 0))
        value.status = .idle
        value.resolvedFamily = .ipv6
        value.link = TunnelLink(id: path, index: 2, networkMTU: 1350, activeMTU: 1280)
        XCTAssertNil(MTUTrial.candidate(value, configured: 0))
        value.link = TunnelLink(id: path, index: 2, networkMTU: 1480, activeMTU: 1280)
        XCTAssertEqual(MTUTrial.candidate(value, configured: 0), 1400)
        let trial = MTUTrial(id: id, pathID: path, size: 1400)
        value.mtuTrial = trial
        XCTAssertNil(MTUTrial.candidate(value, configured: 0))
        var request = TunnelHealthRequest(profileID: profile, action: .keepMTU, pathID: path, trialID: id)
        XCTAssertFalse(trial.canConfirm(request, snapshot: value))
        value.link = TunnelLink(id: path, index: 2, networkMTU: 1480, activeMTU: 1400)
        XCTAssertTrue(trial.canConfirm(request, snapshot: value))
        request.pathID = UUID()
        XCTAssertFalse(trial.canConfirm(request, snapshot: value))
        request.pathID = path
        request.trialID = UUID()
        XCTAssertFalse(trial.canConfirm(request, snapshot: value))
        XCTAssertTrue(trial.mustRestore(on: UUID(), status: .receiving))
        for status in [TunnelHealthSnapshot.Status.stalled, .offline, .recovering, .unavailable] {
            XCTAssertTrue(trial.mustRestore(on: path, status: status))
        }
        XCTAssertFalse(trial.mustRestore(on: path, status: .idle))
        let data = try JSONEncoder().encode(value)
        XCTAssertEqual(try JSONDecoder().decode(TunnelHealthSnapshot.self, from: data), value)
    }

    func testQualityAndProof() {
        let good = PacketSizeTest.Outcome.reply(milliseconds: 7)
        XCTAssertFalse(PacketSizeTest.verified([good, good]))
        XCTAssertFalse(PacketSizeTest.verified([good, .noReply, good]))
        XCTAssertTrue(PacketSizeTest.verified([good, good, good]))
        let quality = PacketSizeTest.Quality([good, .noReply, .unavailable, .reply(milliseconds: 12), .tooLarge, .reply(milliseconds: 5)])
        XCTAssertEqual(quality.errors, 2)
        XCTAssertEqual(quality.noReplies, 1)
        XCTAssertEqual(quality.jitter, 6)
        XCTAssertEqual(quality.average, 8)
        XCTAssertNil(PacketSizeTest.Quality([]).average)
        XCTAssertNil(PacketSizeTest.Quality([good]).jitter)
    }
}


extension TunnelLinkTests {
    func testBackupGuardsAndProof() throws {
        for host in ["::", "::1", "fe80::1", "ff02::1", "::ffff:127.0.0.1", "0.0.0.0", "127.0.0.1",
                     "255.255.255.255", "224.0.0.1", "example.invalid", "192.0.2.4\\nreplace_peers=true"] {
            XCTAssertFalse(BackupEndpoint(host: host, port: 100, automatic: true).valid, host)
        }
        for host in ["192.0.2.1", "2001:db8::1"] {
            XCTAssertTrue(BackupEndpoint(host: host, port: 1234, automatic: false).valid)
            XCTAssertFalse(BackupEndpoint(host: host, port: 0, automatic: false).valid)
        }
        let state = BackupState(automatic: true)
        XCTAssertFalse(state.shouldTry(automaticRecovery: true, exhausted: false, mtuBusy: false))
        XCTAssertFalse(state.shouldTry(automaticRecovery: false, exhausted: true, mtuBusy: false))
        XCTAssertFalse(state.shouldTry(automaticRecovery: true, exhausted: true, mtuBusy: true))
        XCTAssertTrue(state.shouldTry(automaticRecovery: true, exhausted: true, mtuBusy: false))
        for phase in [BackupState.Phase.active, .trying, .restoreFailed, .failed] {
            XCTAssertFalse(BackupState(phase: phase, automatic: true).shouldTry(automaticRecovery: true, exhausted: true, mtuBusy: false))
        }
        let before = WireRouteActivityPeerCounters(peerIdentifier: "same", receivedBytes: 50, sentBytes: 0,
                                                   lastHandshake: Date(timeIntervalSince1970: 100))
        let after = WireRouteActivityPeerCounters(peerIdentifier: "same", receivedBytes: 60, sentBytes: 0,
                                                  lastHandshake: Date(timeIntervalSince1970: 101))
        XCTAssertFalse(BackupState.verifies(before, previous: before, matchingEndpoint: true))
        XCTAssertFalse(BackupState.verifies(after, previous: before, matchingEndpoint: false))
        XCTAssertTrue(BackupState.verifies(after, previous: before, matchingEndpoint: true))
        var snapshot = TunnelHealthSnapshot(profileID: UUID(), mtu: 1280, supportsCheck: true)
        snapshot.backupState = state
        XCTAssertFalse(String(decoding: try JSONEncoder().encode(snapshot), as: UTF8.self).contains("host"))
    }
}


extension TunnelLinkTests {
    func testDNSResponseRequiresMatchingQuestionAndTransaction() throws {
        let query = RoutedDNSCheck.query(0xabc1)
        XCTAssertNil(RoutedDNSCheck.responseCode(query, request: query))
        var reply = query
        reply[2] = 0x80
        XCTAssertEqual(RoutedDNSCheck.responseCode(reply, request: query), 0)
        reply[3] = 5
        XCTAssertEqual(RoutedDNSCheck.responseCode(reply, request: query), 5)
        XCTAssertNil(RoutedDNSCheck.responseCode(reply, request: RoutedDNSCheck.query(0xabc2)))
        reply[14] = 1
        XCTAssertNil(RoutedDNSCheck.responseCode(reply, request: query))
        XCTAssertNil(RoutedDNSCheck.responseCode([1], request: query))
        let link = TunnelLink(id: UUID(), index: 1, networkMTU: nil, activeMTU: 1280)
        XCTAssertEqual(RoutedDNSCheck.test(address: "192.0.2.1", allowedServers: ["192.0.2.1"],
                                           routes: [], link: link), .unavailable)
        XCTAssertEqual(RoutedDNSCheck.test(address: "192.0.2.1", allowedServers: [],
                                           routes: [try RoutePrefix("192.0.2.0/24")], link: link), .unavailable)
    }
}
