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
