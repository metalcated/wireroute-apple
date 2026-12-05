// SPDX-License-Identifier: MIT

import Foundation
import XCTest
@testable import RouterOSKit

final class RouterOSClientTests: XCTestCase {
    func testRejectsInsecureRouterURL() {
        XCTAssertThrowsError(
            try RouterOSClient(
                baseURL: URL(string: "http://router.example")!,
                credentials: RouterOSCredentials(username: "reader", password: "secret"),
                transport: StubTransport(data: Data(), statusCode: 200)
            )
        ) { error in
            XCTAssertEqual(error as? RouterOSClientError, .insecureTransport)
        }
    }

    func testRejectsCredentialsOrQueryDataInRouterURL() {
        for value in [
            "https://reader:secret@router.example",
            "https://router.example?token=secret",
            "https://router.example/rest#fragment"
        ] {
            XCTAssertThrowsError(
                try RouterOSClient(
                    baseURL: URL(string: value)!,
                    credentials: RouterOSCredentials(username: "reader", password: "secret"),
                    transport: StubTransport(data: Data(), statusCode: 200)
                )
            ) { error in
                XCTAssertEqual(error as? RouterOSClientError, .invalidBaseURL)
            }
        }
    }

    func testCredentialsDescriptionRedactsPassword() {
        let credentials = RouterOSCredentials(username: "reader", password: "secret")

        XCTAssertTrue(credentials.description.contains("reader"))
        XCTAssertTrue(credentials.description.contains("<redacted>"))
        XCTAssertFalse(credentials.description.contains("secret"))
        XCTAssertEqual(credentials.debugDescription, credentials.description)
    }

    func testDiscoversWireGuardInterfacesUsingBasicAuthentication() async throws {
        let payload = Data("""
        [
          {
            ".id": "*3",
            "name": "wg-remote",
            "mtu": "1420",
            "listen-port": "51824",
            "public-key": "router-public-key=",
            "disabled": "false",
            "running": "true"
          }
        ]
        """.utf8)
        let transport = StubTransport(data: payload, statusCode: 200)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example/rest")!,
            credentials: RouterOSCredentials(username: "reader", password: "secret"),
            transport: transport
        )

        let interfaces = try await client.wireGuardInterfaces()
        let interface = try XCTUnwrap(interfaces.first)
        XCTAssertEqual(interface.id, "*3")
        XCTAssertEqual(interface.name, "wg-remote")
        XCTAssertEqual(interface.mtu, 1420)
        XCTAssertEqual(interface.listenPort, 51824)
        XCTAssertEqual(interface.publicKey, "router-public-key=")
        XCTAssertFalse(interface.isDisabled)
        XCTAssertTrue(interface.isRunning)

        let capturedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.httpMethod, "GET")
        XCTAssertEqual(request.url?.path, "/rest/interface/wireguard")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Accept"), "application/json")
        let expectedAuthorization = Data("reader:secret".utf8).base64EncodedString()
        XCTAssertEqual(request.value(forHTTPHeaderField: "Authorization"), "Basic \(expectedAuthorization)")
    }

    func testDecodesWireGuardPeerDiscoveryValues() async throws {
        let payload = Data("""
        [
          {
            ".id": "*A",
            "interface": "wg-remote",
            "name": "iPhone 12 Dev",
            "comment": "Mobile access",
            "public-key": "client-public-key=",
            "allowed-address": "10.255.100.10/32, 192.168.80.0/24",
            "endpoint-address": "",
            "endpoint-port": "0",
            "current-endpoint-address": "198.51.100.20",
            "current-endpoint-port": "51824",
            "persistent-keepalive": "25s",
            "last-handshake": "14s",
            "rx": "1024",
            "tx": "2048",
            "disabled": "false",
            "dynamic": "false",
            "responder": "true"
          }
        ]
        """.utf8)
        let transport = StubTransport(data: payload, statusCode: 200)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "reader", password: "secret"),
            transport: transport
        )

        let peers = try await client.wireGuardPeers()
        let peer = try XCTUnwrap(peers.first)

        XCTAssertEqual(peer.id, "*A")
        XCTAssertEqual(peer.interfaceName, "wg-remote")
        XCTAssertEqual(peer.name, "iPhone 12 Dev")
        XCTAssertEqual(peer.allowedAddresses, ["10.255.100.10/32", "192.168.80.0/24"])
        XCTAssertEqual(peer.currentEndpointAddress, "198.51.100.20")
        XCTAssertEqual(peer.currentEndpointPort, 51824)
        XCTAssertEqual(peer.lastHandshake, "14s")
        XCTAssertEqual(peer.receivedBytes, 1024)
        XCTAssertEqual(peer.transmittedBytes, 2048)
        XCTAssertTrue(peer.isResponder)

        let capturedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.url?.path, "/rest/interface/wireguard/peers")
    }

    func testDiscoversRouterIPAddresses() async throws {
        let payload = Data("""
        [
          {
            ".id": "*C",
            "address": "203.0.114.18/24",
            "network": "203.0.114.0",
            "interface": "ether1",
            "actual-interface": "ether1",
            "disabled": "false",
            "dynamic": "true",
            "invalid": "false"
          }
        ]
        """.utf8)
        let transport = StubTransport(data: payload, statusCode: 200)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "reader", password: "secret"),
            transport: transport
        )

        let addresses = try await client.ipAddresses()
        let address = try XCTUnwrap(addresses.first)

        XCTAssertEqual(address.id, "*C")
        XCTAssertEqual(address.address, "203.0.114.18/24")
        XCTAssertEqual(address.network, "203.0.114.0")
        XCTAssertEqual(address.interfaceName, "ether1")
        XCTAssertEqual(address.actualInterfaceName, "ether1")
        XCTAssertFalse(address.isDisabled)
        XCTAssertTrue(address.isDynamic)
        XCTAssertFalse(address.isInvalid)

        let capturedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.url?.path, "/rest/ip/address")
    }

    func testSurfacesRouterOSErrorWithoutLeakingResponseData() async throws {
        let payload = Data("""
        {"error":401,"message":"Unauthorized","detail":"invalid credentials"}
        """.utf8)
        let transport = StubTransport(data: payload, statusCode: 401)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "reader", password: "wrong"),
            transport: transport
        )

        do {
            _ = try await client.wireGuardInterfaces()
            XCTFail("Expected an HTTP status error")
        } catch let error as RouterOSClientError {
            XCTAssertEqual(
                error,
                .httpStatus(code: 401, message: "Unauthorized", detail: "invalid credentials")
            )
        }
    }

    func testCreatesWireGuardPeerUsingRouterOSStringPayload() async throws {
        let publicKey = Data(repeating: 7, count: 32).base64EncodedString()
        let payload = Data("""
        {
          ".id": "*B",
          "interface": "wg-remote",
          "name": "iPhone 12 Dev",
          "comment": "WireRoute mobile",
          "public-key": "\(publicKey)",
          "allowed-address": "10.255.100.10/32",
          "persistent-keepalive": "25s",
          "disabled": "false",
          "dynamic": "false",
          "responder": "true"
        }
        """.utf8)
        let transport = StubTransport(data: payload, statusCode: 201)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: transport
        )
        let creation = try RouterOSPeerCreation(
            interfaceName: "wg-remote",
            name: "iPhone 12 Dev",
            comment: "WireRoute mobile",
            publicKey: publicKey,
            clientAddress: "10.255.100.10/32"
        )

        let createdPeer = try await client.createWireGuardPeer(creation)

        XCTAssertEqual(createdPeer.id, "*B")
        XCTAssertEqual(createdPeer.name, "iPhone 12 Dev")
        let capturedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.httpMethod, "PUT")
        XCTAssertEqual(request.url?.path, "/rest/interface/wireguard/peers")
        XCTAssertEqual(request.value(forHTTPHeaderField: "Content-Type"), "application/json")
        let body = try XCTUnwrap(request.httpBody)
        let bodyObject = try XCTUnwrap(JSONSerialization.jsonObject(with: body) as? [String: String])
        XCTAssertEqual(
            bodyObject,
            [
                "interface": "wg-remote",
                "name": "iPhone 12 Dev",
                "comment": "WireRoute mobile",
                "public-key": publicKey,
                "allowed-address": "10.255.100.10/32",
                "persistent-keepalive": "25s",
                "responder": "true"
            ]
        )
    }

    func testTreatsInvalidSuccessfulCreateResponseAsUncertainOutcome() async throws {
        let publicKey = Data(repeating: 8, count: 32).base64EncodedString()
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: StubTransport(data: Data("created".utf8), statusCode: 201)
        )
        let creation = try RouterOSPeerCreation(
            interfaceName: "wg-remote",
            name: "iPhone",
            publicKey: publicKey,
            clientAddress: "10.255.100.10/32"
        )

        do {
            _ = try await client.createWireGuardPeer(creation)
            XCTFail("Expected an uncertain write outcome")
        } catch let error as RouterOSClientError {
            XCTAssertEqual(error, .writeOutcomeUncertain)
        }
    }

    func testCreateWithPresharedKeyDoesNotExposeRouterErrorDetails() async throws {
        let key = RouterOSPresharedKey.generate()
        let response = try JSONSerialization.data(withJSONObject: ["detail": "Rejected \(key.base64Key)"])
        let transport = StubTransport(data: response, statusCode: 400)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: transport
        )
        let peer = try RouterOSPeerCreation(
            interfaceName: "wg-remote", name: "Mac",
            publicKey: Data(repeating: 8, count: 32).base64EncodedString(),
            clientAddress: "192.0.2.10/32", presharedKey: key
        )

        do {
            _ = try await client.createWireGuardPeer(peer)
            XCTFail("Expected RouterOS to reject the peer")
        } catch {
            XCTAssertEqual(error as? RouterOSClientError, .httpStatus(code: 400, message: nil, detail: nil))
            XCTAssertFalse(error.localizedDescription.contains(key.base64Key))
        }
    }

    func testTreatsServerFailureAfterCreateRequestAsUncertainOutcome() async throws {
        let publicKey = Data(repeating: 9, count: 32).base64EncodedString()
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: StubTransport(
                data: Data(#"{"error":500,"message":"Internal error"}"#.utf8),
                statusCode: 500
            )
        )
        let creation = try RouterOSPeerCreation(
            interfaceName: "wg-remote",
            name: "iPhone",
            publicKey: publicKey,
            clientAddress: "10.255.100.10/32"
        )

        do {
            _ = try await client.createWireGuardPeer(creation)
            XCTFail("Expected an uncertain write outcome")
        } catch let error as RouterOSClientError {
            XCTAssertEqual(error, .writeOutcomeUncertain)
        }
    }

    func testSurfacesDefinitiveClientFailureWhenCreateIsRejected() async throws {
        let publicKey = Data(repeating: 10, count: 32).base64EncodedString()
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: StubTransport(
                data: Data(#"{"error":400,"message":"Bad Request","detail":"invalid allowed-address"}"#.utf8),
                statusCode: 400
            )
        )
        let creation = try RouterOSPeerCreation(
            interfaceName: "wg-remote",
            name: "iPhone",
            publicKey: publicKey,
            clientAddress: "10.255.100.10/32"
        )

        do {
            _ = try await client.createWireGuardPeer(creation)
            XCTFail("Expected RouterOS to reject the create request")
        } catch let error as RouterOSClientError {
            XCTAssertEqual(
                error,
                .httpStatus(code: 400, message: "Bad Request", detail: "invalid allowed-address")
            )
        }
    }

    func testReplacesWireGuardPeerPublicKeyWithPatch() async throws {
        let oldPublicKey = Data(repeating: 11, count: 32).base64EncodedString()
        let newPublicKey = Data(repeating: 12, count: 32).base64EncodedString()
        let peer = try makePeer(id: "*B", publicKey: oldPublicKey)
        let responseData = Data("""
        {
          ".id": "*B",
          "interface": "wg-remote",
          "name": "iPhone",
          "public-key": "\(newPublicKey)",
          "allowed-address": "10.255.100.10/32"
        }
        """.utf8)
        let transport = StubTransport(data: responseData, statusCode: 200)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: transport
        )

        let updatedPeer = try await client.replaceWireGuardPeerPublicKey(peer, with: newPublicKey)

        XCTAssertEqual(updatedPeer.publicKey, newPublicKey)
        let capturedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.httpMethod, "PATCH")
        XCTAssertEqual(request.url?.path, "/rest/interface/wireguard/peers/*B")
        let body = try XCTUnwrap(request.httpBody)
        XCTAssertEqual(
            try JSONSerialization.jsonObject(with: body) as? [String: String],
            ["public-key": newPublicKey]
        )
    }

    func testRemovesWireGuardPeerWithDelete() async throws {
        let peer = try makePeer(
            id: "*C",
            publicKey: Data(repeating: 13, count: 32).base64EncodedString()
        )
        let transport = StubTransport(data: Data(), statusCode: 204)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: transport
        )

        try await client.removeWireGuardPeer(peer)

        let capturedRequest = await transport.lastRequest()
        let request = try XCTUnwrap(capturedRequest)
        XCTAssertEqual(request.httpMethod, "DELETE")
        XCTAssertEqual(request.url?.path, "/rest/interface/wireguard/peers/*C")
        XCTAssertNil(request.httpBody)
    }

    func testTreatsServerFailureAfterPeerMutationAsUncertain() async throws {
        let peer = try makePeer(
            id: "*D",
            publicKey: Data(repeating: 14, count: 32).base64EncodedString()
        )
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "writer", password: "secret"),
            transport: StubTransport(
                data: Data(#"{"error":500,"message":"Internal error"}"#.utf8),
                statusCode: 500
            )
        )

        do {
            try await client.removeWireGuardPeer(peer)
            XCTFail("Expected an uncertain write outcome")
        } catch let error as RouterOSClientError {
            XCTAssertEqual(error, .writeOutcomeUncertain)
        }
    }

    @MainActor
    func testSetsUpPresharedKeyAndOnlyPatchesTheKey() async throws {
        let (client, transport) = try makePresharedKeySetup()
        let peer = try makePresharedKeyTestPeer()
        var localKey: RouterOSPresharedKey?

        let result = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: nil) { expected, replacement in
            XCTAssertEqual(localKey, expected)
            localKey = replacement
        }
        let key = try XCTUnwrap(localKey)
        let requests = await transport.requests
        let patch = try XCTUnwrap(requests.first { $0.httpMethod == "PATCH" })
        let body = try XCTUnwrap(patch.httpBody)
        XCTAssertEqual(result, .configured)
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "PATCH", "GET"])
        XCTAssertEqual(patch.url?.absoluteString, "https://router.example/rest/interface/wireguard/peers/*A")
        XCTAssertEqual(try JSONDecoder().decode([String: String].self, from: body), ["preshared-key": key.base64Key])
        XCTAssertTrue(requests[0].url?.query?.contains("preshared-key") == true)
    }

    @MainActor
    func testRejectedPresharedKeyWriteRestoresLocalProfileAndRedactsError() async throws {
        let (client, _) = try makePresharedKeySetup(behavior: .reject)
        let peer = try makePresharedKeyTestPeer()
        var localKey: RouterOSPresharedKey?
        var numberOfSaves = 0

        do {
            _ = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: nil) { expected, replacement in
                XCTAssertEqual(localKey, expected)
                localKey = replacement
                numberOfSaves += 1
            }
            XCTFail("Expected the rejected write to fail")
        } catch let error as RouterOSClientError {
            XCTAssertEqual(error, .httpStatus(code: 403, message: nil, detail: nil))
        }
        XCTAssertNil(localKey)
        XCTAssertEqual(numberOfSaves, 2)
    }

    @MainActor
    func testUnconfirmedPresharedKeyWriteRetriesWithSavedKey() async throws {
        let (client, transport) = try makePresharedKeySetup(behavior: .timeoutOnce)
        let peer = try makePresharedKeyTestPeer()
        var localKey: RouterOSPresharedKey?

        do {
            _ = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: nil) { expected, replacement in
                XCTAssertNil(expected)
                localKey = replacement
            }
            XCTFail("Expected an unconfirmed write")
        } catch let error as RouterOSPresharedKeySetupError {
            XCTAssertEqual(error, .routerUpdateUnconfirmed)
        }
        let savedKey = try XCTUnwrap(localKey)
        let result = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: savedKey) { expected, replacement in
            XCTAssertEqual(expected, savedKey)
            XCTAssertEqual(replacement, savedKey)
        }
        let requests = await transport.requests
        let patches = requests.filter { $0.httpMethod == "PATCH" }
        XCTAssertEqual(result, .configured)
        XCTAssertEqual(patches.count, 2)
        XCTAssertEqual(patches.first?.httpBody, patches.last?.httpBody)
    }

    @MainActor
    func testExistingRouterPresharedKeyIsReusedAndConflictingKeyIsPreserved() async throws {
        let routerKey = RouterOSPresharedKey.generate()
        let (client, transport) = try makePresharedKeySetup(routerKey: routerKey.base64Key)
        let peer = try makePresharedKeyTestPeer()
        var localKey: RouterOSPresharedKey?

        let installed = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: nil) { expected, replacement in
            XCTAssertNil(expected)
            localKey = replacement
        }
        XCTAssertEqual(installed, .configured)
        XCTAssertEqual(localKey, routerKey)
        let repeated = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: localKey) { _, _ in
            XCTFail("Existing matching key requires no save")
        }
        XCTAssertEqual(repeated, .alreadyConfigured)
        do {
            _ = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: .generate()) { _, _ in
                XCTFail("Conflicting keys require explicit review")
            }
            XCTFail("Expected different keys to be rejected")
        } catch let error as RouterOSPresharedKeySetupError {
            XCTAssertEqual(error, .keyConflict)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET", "GET", "GET"])
    }

    @MainActor
    func testUnreadableRouterPresharedKeyPreventsAnyUpdate() async throws {
        let (client, transport) = try makePresharedKeySetup(routerKey: nil)
        let peer = try makePresharedKeyTestPeer()
        do {
            _ = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: nil) { _, _ in
                XCTFail("Unreadable router key requires no save")
            }
            XCTFail("Expected a missing sensitive field to block setup")
        } catch let error as RouterOSPresharedKeySetupError {
            XCTAssertEqual(error, .keyUnavailable)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    @MainActor
    func testPresharedKeySetupStopsBeforeWriteIfLocalSaveFails() async throws {
        let (client, transport) = try makePresharedKeySetup()
        let peer = try makePresharedKeyTestPeer()
        do {
            _ = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: nil) { _, _ in
                throw CocoaError(.fileWriteNoPermission)
            }
            XCTFail("Expected the local save failure")
        } catch let error as CocoaError {
            XCTAssertEqual(error.code, .fileWriteNoPermission)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    @MainActor
    func testPresharedKeySetupStopsIfPeerPublicKeyChanged() async throws {
        let (client, transport) = try makePresharedKeySetup()
        let peer = try makePeer(id: "*A", publicKey: "stale-public-key=")
        do {
            _ = try await client.setUpWireGuardPeerPresharedKey(peer, localKey: nil) { _, _ in
                XCTFail("A changed peer requires no save")
            }
            XCTFail("Expected the changed peer to block setup")
        } catch let error as RouterOSPresharedKeySetupError {
            XCTAssertEqual(error, .peerChanged)
        }
        let requests = await transport.requests
        XCTAssertEqual(requests.map(\.httpMethod), ["GET"])
    }

    private func makePresharedKeySetup(
        routerKey: String? = "",
        behavior: PresharedKeyTransport.PatchBehavior = .apply
    ) throws -> (RouterOSClient<PresharedKeyTransport>, PresharedKeyTransport) {
        let transport = PresharedKeyTransport(key: routerKey, behavior: behavior)
        let client = try RouterOSClient(
            baseURL: URL(string: "https://router.example")!,
            credentials: RouterOSCredentials(username: "operator", password: "secret"),
            transport: transport
        )
        return (client, transport)
    }

    private func makePresharedKeyTestPeer() throws -> RouterOSWireGuardPeer {
        try makePeer(id: "*A", publicKey: "client-public-key=")
    }

    private func makePeer(id: String, publicKey: String) throws -> RouterOSWireGuardPeer {
        let data = Data("""
        {
          ".id": "\(id)",
          "interface": "wg-remote",
          "name": "iPhone",
          "public-key": "\(publicKey)",
          "allowed-address": "10.255.100.10/32"
        }
        """.utf8)
        return try JSONDecoder().decode(RouterOSWireGuardPeer.self, from: data)
    }
}

private actor PresharedKeyTransport: RouterOSHTTPTransport {
    enum PatchBehavior {
        case apply
        case reject
        case timeoutOnce
    }

    private var key: String?
    private var behavior: PatchBehavior
    private var failNextRead = false
    private(set) var requests = [URLRequest]()

    init(key: String?, behavior: PatchBehavior) {
        self.key = key
        self.behavior = behavior
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        var status = 200
        var fields = [".id": "*A", "interface": "wg-remote", "public-key": "client-public-key="]
        if request.httpMethod == "PATCH" {
            let body = try XCTUnwrap(request.httpBody)
            let supplied = try JSONDecoder().decode([String: String].self, from: body)["preshared-key"]
            switch behavior {
            case .apply:
                key = supplied
            case .reject:
                status = 403
                fields["detail"] = supplied
            case .timeoutOnce:
                behavior = .apply
                failNextRead = true
                throw URLError(.timedOut)
            }
        } else if failNextRead {
            failNextRead = false
            throw URLError(.timedOut)
        }
        fields["preshared-key"] = key
        let response = HTTPURLResponse(url: request.url!, statusCode: status, httpVersion: nil, headerFields: nil)!
        return (try JSONEncoder().encode(fields), response)
    }
}

private actor StubTransport: RouterOSHTTPTransport {
    private let responseData: Data
    private let statusCode: Int
    private var requests = [URLRequest]()

    init(data: Data, statusCode: Int) {
        responseData = data
        self.statusCode = statusCode
    }

    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        requests.append(request)
        let response = HTTPURLResponse(
            url: request.url!,
            statusCode: statusCode,
            httpVersion: "HTTP/1.1",
            headerFields: ["Content-Type": "application/json"]
        )!
        return (responseData, response)
    }

    func lastRequest() -> URLRequest? {
        requests.last
    }
}
