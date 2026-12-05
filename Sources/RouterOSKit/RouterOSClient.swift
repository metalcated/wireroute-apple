// SPDX-License-Identifier: MIT

import Foundation

public enum RouterOSClientError: Error, Equatable, LocalizedError, Sendable {
    case invalidBaseURL
    case insecureTransport
    case invalidUsername
    case invalidResponse
    case httpStatus(code: Int, message: String?, detail: String?)
    case invalidPayload
    case writeOutcomeUncertain

    public var errorDescription: String? {
        switch self {
        case .invalidBaseURL:
            return "Enter a RouterOS URL containing only the HTTPS router address or its /rest path."
        case .insecureTransport:
            return "RouterOS connections must use HTTPS."
        case .invalidUsername:
            return "The RouterOS username is empty or contains an unsupported colon."
        case .invalidResponse:
            return "RouterOS returned a response that could not be verified."
        case .httpStatus(let code, let message, let detail):
            return ["RouterOS request failed (HTTP \(code)).", message, detail]
                .compactMap { $0 }
                .joined(separator: " ")
        case .invalidPayload:
            return "RouterOS returned data in an unexpected format."
        case .writeOutcomeUncertain:
            return "WireRoute could not confirm whether RouterOS completed the peer change. Reconnect and inspect the peer list before trying again."
        }
    }
}

public enum RouterOSPresharedKeySetupError: Error, Equatable, LocalizedError, Sendable {
    case peerChanged
    case keyUnavailable
    case keyConflict
    case localRollbackFailed
    case routerUpdateUnconfirmed

    public var errorDescription: String? {
        switch self {
        case .peerChanged:
            return "The RouterOS peer changed or is disabled. Refresh the peer list and try again."
        case .keyUnavailable:
            return "WireRoute couldn’t read this peer’s pre-shared key status. Check that the RouterOS account has the sensitive policy."
        case .keyConflict:
            return "The router and the Mac profile have different pre-shared keys. Review both configurations before retrying."
        case .localRollbackFailed:
            return "The router update failed and WireRoute couldn’t restore the Mac profile. Keep the profile inactive and retry setup."
        case .routerUpdateUnconfirmed:
            return "WireRoute saved the key on this Mac but couldn’t confirm the router update. Keep the profile inactive and retry setup to reuse the saved key."
        }
    }
}

public enum RouterOSPresharedKeySetupResult: Equatable, Sendable {
    case configured
    case alreadyConfigured
}

public protocol RouterOSHTTPTransport: Sendable {
    func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse)
}

public struct URLSessionRouterOSHTTPTransport: RouterOSHTTPTransport {
    private let session: URLSession
    private let trustDelegate: RouterOSTrustDelegate?

    public init(trustedCertificate: RouterOSServerCertificate? = nil) {
        let configuration = URLSessionConfiguration.ephemeral
        configuration.httpShouldSetCookies = false
        configuration.urlCache = nil
        configuration.requestCachePolicy = .reloadIgnoringLocalCacheData
        let trustDelegate = RouterOSTrustDelegate(trustedCertificate: trustedCertificate)
        self.trustDelegate = trustDelegate
        session = URLSession(
            configuration: configuration,
            delegate: trustDelegate,
            delegateQueue: nil
        )
    }

    public init(session: URLSession) {
        self.session = session
        trustDelegate = nil
    }

    public func data(for request: URLRequest) async throws -> (Data, HTTPURLResponse) {
        do {
            let (data, response) = try await session.data(for: request)
            guard let response = response as? HTTPURLResponse else {
                throw RouterOSClientError.invalidResponse
            }
            return (data, response)
        } catch {
            if let certificateFailure = trustDelegate?.certificateFailure() {
                throw certificateFailure
            }
            if let connectionFailure = Self.tlsConnectionError(for: error) {
                throw connectionFailure
            }
            throw error
        }
    }

    static func tlsConnectionError(for error: Error) -> RouterOSTLSConnectionError? {
        let error = error as NSError
        guard error.domain == NSURLErrorDomain,
              error.code == URLError.Code.secureConnectionFailed.rawValue else {
            return nil
        }
        return .handshakeFailed
    }
}

public struct RouterOSClient<Transport: RouterOSHTTPTransport>: Sendable {
    private let restBaseURL: URL
    private let authorizationHeader: String
    private let transport: Transport

    public init(
        baseURL: URL,
        credentials: RouterOSCredentials,
        transport: Transport
    ) throws {
        guard let components = URLComponents(url: baseURL, resolvingAgainstBaseURL: false),
              let scheme = components.scheme?.lowercased(),
              components.host != nil,
              components.user == nil,
              components.password == nil,
              components.query == nil,
              components.fragment == nil else {
            throw RouterOSClientError.invalidBaseURL
        }
        guard scheme == "https" else {
            throw RouterOSClientError.insecureTransport
        }
        guard !credentials.username.isEmpty, !credentials.username.contains(":") else {
            throw RouterOSClientError.invalidUsername
        }

        let normalizedPath = baseURL.path
            .split(separator: "/")
            .map(String.init)
        switch normalizedPath {
        case []:
            restBaseURL = baseURL.appendingPathComponent("rest")
        case ["rest"]:
            restBaseURL = baseURL
        default:
            throw RouterOSClientError.invalidBaseURL
        }

        let credentialData = Data("\(credentials.username):\(credentials.password)".utf8)
        authorizationHeader = "Basic \(credentialData.base64EncodedString())"
        self.transport = transport
    }

    public func wireGuardInterfaces() async throws -> [RouterOSWireGuardInterface] {
        try await get(pathComponents: ["interface", "wireguard"])
    }

    public func wireGuardPeers() async throws -> [RouterOSWireGuardPeer] {
        try await get(pathComponents: ["interface", "wireguard", "peers"])
    }

    public func ipAddresses() async throws -> [RouterOSIPAddress] {
        try await get(pathComponents: ["ip", "address"])
    }

    public func createWireGuardPeer(_ peer: RouterOSPeerCreation) async throws -> RouterOSWireGuardPeer {
        let url = ["interface", "wireguard", "peers"].reduce(restBaseURL) { url, component in
            url.appendingPathComponent(component)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "PUT"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue("application/json", forHTTPHeaderField: "Content-Type")
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        request.httpBody = try JSONEncoder().encode(peer.requestPayload)
        do {
            return try await decodeResponse(for: request, includeErrorDetails: peer.presharedKey == nil)
        } catch let error as RouterOSClientError {
            if case .httpStatus(let code, _, _) = error,
               (400 ..< 500).contains(code), code != 408 {
                throw error
            }
            throw RouterOSClientError.writeOutcomeUncertain
        } catch {
            throw RouterOSClientError.writeOutcomeUncertain
        }
    }

    public func replaceWireGuardPeerPublicKey(
        _ peer: RouterOSWireGuardPeer,
        with publicKey: String
    ) async throws -> RouterOSWireGuardPeer {
        guard RouterOSPeerCreation.isWireGuardKey(publicKey) else {
            throw RouterOSProvisioningError.invalidKey
        }
        let request = try peerMutationRequest(
            peerID: peer.id,
            method: "PATCH",
            body: RouterOSPeerPublicKeyUpdateRequest(publicKey: publicKey)
        )
        do {
            return try await decodeResponse(for: request)
        } catch let error as RouterOSClientError {
            if case .httpStatus(let code, _, _) = error,
               (400 ..< 500).contains(code), code != 408 {
                throw error
            }
            throw RouterOSClientError.writeOutcomeUncertain
        } catch {
            throw RouterOSClientError.writeOutcomeUncertain
        }
    }

    public func setUpWireGuardPeerPresharedKey(
        _ peer: RouterOSWireGuardPeer,
        localKey: RouterOSPresharedKey?,
        saveLocalKey: @MainActor @Sendable (RouterOSPresharedKey?, RouterOSPresharedKey?) async throws -> Void
    ) async throws -> RouterOSPresharedKeySetupResult {
        if let routerKey = try await readWireGuardPeerPresharedKey(peer) {
            if let localKey {
                guard routerKey == localKey else { throw RouterOSPresharedKeySetupError.keyConflict }
                return .alreadyConfigured
            }
            try Task.checkCancellation()
            try await saveLocalKey(nil, routerKey)
            return .configured
        }

        // Save the key first so a retry can reuse it even if the app or the network goes away during PATCH.
        let key = localKey ?? .generate()
        try Task.checkCancellation()
        try await saveLocalKey(localKey, key)
        do {
            try await installWireGuardPeerPresharedKey(key, on: peer)
        } catch RouterOSPresharedKeySetupError.routerUpdateUnconfirmed {
            throw RouterOSPresharedKeySetupError.routerUpdateUnconfirmed
        } catch {
            if localKey == nil {
                do {
                    try await saveLocalKey(key, nil)
                } catch {
                    throw RouterOSPresharedKeySetupError.localRollbackFailed
                }
            }
            throw error
        }
        return .configured
    }

    private func installWireGuardPeerPresharedKey(
        _ key: RouterOSPresharedKey,
        on peer: RouterOSWireGuardPeer
    ) async throws {
        // Recheck after the local save so a change made while it was saving is detected.
        if let routerKey = try await readWireGuardPeerPresharedKey(peer) {
            guard routerKey == key else { throw RouterOSPresharedKeySetupError.keyConflict }
            return
        }
        let request = try peerMutationRequest(
            peerID: peer.id,
            method: "PATCH",
            body: RouterOSPeerPresharedKeyUpdateRequest(presharedKey: key.base64Key)
        )
        try Task.checkCancellation()
        let response = try? await transport.data(for: request)
        if let status = response?.1.statusCode, (400 ..< 500).contains(status), status != 408 {
            throw RouterOSClientError.httpStatus(code: status, message: nil, detail: nil)
        }
        // A request may have been applied even if its response never arrived.
        guard (try? await readWireGuardPeerPresharedKey(peer)) == key else {
            throw RouterOSPresharedKeySetupError.routerUpdateUnconfirmed
        }
    }

    private func readWireGuardPeerPresharedKey(_ peer: RouterOSWireGuardPeer) async throws -> RouterOSPresharedKey? {
        var request = try peerMutationRequest(
            peerID: peer.id,
            method: "GET",
            body: Optional<RouterOSPeerPresharedKeyUpdateRequest>.none
        )
        guard let url = request.url,
              var components = URLComponents(url: url, resolvingAgainstBaseURL: false) else {
            throw RouterOSClientError.invalidBaseURL
        }
        components.queryItems = [
            URLQueryItem(name: ".proplist", value: ".id,interface,public-key,disabled,dynamic,preshared-key")
        ]
        request.url = components.url
        let response: RouterOSPeerPresharedKeyResponse = try await decodeResponse(
            for: request, includeErrorDetails: false
        )
        guard response.peer.id == peer.id,
              response.peer.publicKey == peer.publicKey,
              response.peer.interfaceName == peer.interfaceName,
              !response.peer.isDisabled, !response.peer.isDynamic else {
            throw RouterOSPresharedKeySetupError.peerChanged
        }
        guard let value = response.presharedKey else {
            throw RouterOSPresharedKeySetupError.keyUnavailable
        }
        if RouterOSPresharedKey.isUnset(value) { return nil }
        guard let key = RouterOSPresharedKey(base64Key: value) else {
            throw RouterOSPresharedKeySetupError.keyUnavailable
        }
        return key
    }

    public func removeWireGuardPeer(_ peer: RouterOSWireGuardPeer) async throws {
        let request = try peerMutationRequest(
            peerID: peer.id,
            method: "DELETE",
            body: Optional<RouterOSPeerPublicKeyUpdateRequest>.none
        )
        do {
            let (data, response) = try await transport.data(for: request)
            guard (200 ..< 300).contains(response.statusCode) else {
                throw routerError(from: data, response: response)
            }
        } catch let error as RouterOSClientError {
            if case .httpStatus(let code, _, _) = error,
               (400 ..< 500).contains(code), code != 408 {
                throw error
            }
            throw RouterOSClientError.writeOutcomeUncertain
        } catch {
            throw RouterOSClientError.writeOutcomeUncertain
        }
    }

    private func get<Response: Decodable>(pathComponents: [String]) async throws -> Response {
        let url = pathComponents.reduce(restBaseURL) { url, component in
            url.appendingPathComponent(component)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = "GET"
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")

        return try await decodeResponse(for: request)
    }

    private func peerMutationRequest<Body: Encodable>(
        peerID: String,
        method: String,
        body: Body?
    ) throws -> URLRequest {
        guard !peerID.isEmpty, !peerID.contains("/") else {
            throw RouterOSClientError.invalidPayload
        }
        let url = ["interface", "wireguard", "peers", peerID].reduce(restBaseURL) { url, component in
            url.appendingPathComponent(component)
        }
        var request = URLRequest(url: url, cachePolicy: .reloadIgnoringLocalCacheData, timeoutInterval: 15)
        request.httpMethod = method
        request.setValue("application/json", forHTTPHeaderField: "Accept")
        request.setValue(authorizationHeader, forHTTPHeaderField: "Authorization")
        if let body {
            request.setValue("application/json", forHTTPHeaderField: "Content-Type")
            request.httpBody = try JSONEncoder().encode(body)
        }
        return request
    }

    private func decodeResponse<Response: Decodable>(
        for request: URLRequest,
        includeErrorDetails: Bool = true
    ) async throws -> Response {
        let (data, response) = try await transport.data(for: request)
        guard (200 ..< 300).contains(response.statusCode) else {
            // RouterOS error details can echo submitted fields, including a pre-shared key.
            guard includeErrorDetails else {
                throw RouterOSClientError.httpStatus(code: response.statusCode, message: nil, detail: nil)
            }
            throw routerError(from: data, response: response)
        }

        do {
            return try JSONDecoder().decode(Response.self, from: data)
        } catch {
            throw RouterOSClientError.invalidPayload
        }
    }

    private func routerError(from data: Data, response: HTTPURLResponse) -> RouterOSClientError {
        let routerError = try? JSONDecoder().decode(RouterOSErrorResponse.self, from: data)
        return RouterOSClientError.httpStatus(
            code: response.statusCode,
            message: routerError?.message,
            detail: routerError?.detail
        )
    }
}

public extension RouterOSClient where Transport == URLSessionRouterOSHTTPTransport {
    init(
        baseURL: URL,
        credentials: RouterOSCredentials,
        trustedCertificate: RouterOSServerCertificate? = nil
    ) throws {
        try self.init(
            baseURL: baseURL,
            credentials: credentials,
            transport: URLSessionRouterOSHTTPTransport(trustedCertificate: trustedCertificate)
        )
    }
}

private struct RouterOSErrorResponse: Decodable {
    let message: String?
    let detail: String?
}

private struct RouterOSPeerPublicKeyUpdateRequest: Encodable {
    let publicKey: String

    private enum CodingKeys: String, CodingKey {
        case publicKey = "public-key"
    }
}

private struct RouterOSPeerPresharedKeyUpdateRequest: Encodable {
    let presharedKey: String

    private enum CodingKeys: String, CodingKey {
        case presharedKey = "preshared-key"
    }
}

private struct RouterOSPeerPresharedKeyResponse: Decodable {
    let peer: RouterOSWireGuardPeer
    let presharedKey: String?

    private enum CodingKeys: String, CodingKey {
        case presharedKey = "preshared-key"
    }

    init(from decoder: Decoder) throws {
        peer = try RouterOSWireGuardPeer(from: decoder)
        let container = try decoder.container(keyedBy: CodingKeys.self)
        presharedKey = try? container.decode(String.self, forKey: .presharedKey)
    }
}
