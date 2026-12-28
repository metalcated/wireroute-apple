// SPDX-License-Identifier: MIT

import Foundation
import Combine
import Network

/// One length-prefixed, HPKE-protected message and an authenticated receipt.
/// Listener and client live only while their respective pairing sheets are open.
@MainActor
final class TVTransferLink: ObservableObject {
    enum Stage: Equatable {
        case idle, starting, listening, sending, received, delivered, expired, unavailable
    }

    @Published private(set) var stage = Stage.idle
    private(set) var review: TVTransferReview?
    private(set) var match = ""
    private var session: TVPairing?
    private var listener: NWListener?
    private var connection: NWConnection?
    private var timer: Task<Void, Never>?
    private var generation = UUID()

    var code: String? { stage == .listening ? session?.invitation.code : nil }

    func stop(_ result: Stage = .idle) {
        generation = UUID()
        timer?.cancel()
        timer = nil
        listener?.cancel()
        listener = nil
        connection?.cancel()
        connection = nil
        session = nil
        if result != .received { review = nil }
        if result != .received && result != .delivered { match = "" }
        stage = result
    }

    private func timeout(after duration: Duration, result: Stage) {
        timer?.cancel()
        let token = generation
        timer = Task { [weak self] in
            do { try await Task.sleep(for: duration) } catch { return }
            guard let self, generation == token else { return }
            stop(result)
        }
    }

    private static func parameters() -> NWParameters {
        let parameters = NWParameters.tcp
        parameters.prohibitedInterfaceTypes = [.cellular, .other]
        parameters.includePeerToPeer = false
        parameters.preferNoProxies = true
        return parameters
    }

    func listen() {
        stop(.starting)
        let pairing = TVPairing()
        session = pairing
        let token = generation
        do {
            let parameters = Self.parameters()
            let localAddress = TVLocalRoute.attached()
            #if targetEnvironment(simulator)
            // Simulator loopback is not classified as a local link. Bind only the
            // host's own address and check the source before reading any bytes.
            guard let hostAddress = localAddress else { stop(.unavailable); return }
            parameters.requiredLocalEndpoint = .hostPort(host: .ipv4(hostAddress), port: .any)
            #else
            parameters.acceptLocalOnly = true
            #endif
            let server = try NWListener(using: parameters)
            listener = server
            if localAddress == nil {
                server.service = .init(name: pairing.invitation.serviceName, type: TVInvitation.service, domain: "local.")
            }
            server.stateUpdateHandler = { [weak self] state in
                Task { @MainActor [weak self] in
                    guard let self, generation == token else { return }
                    switch state {
                    case .ready:
                        if let address = localAddress {
                            guard let port = listener?.port?.rawValue, port >= 49152 else { stop(.unavailable); return }
                            session?.route = TVLocalRoute(address: address, port: port)
                        }
                        stage = .listening
                    case .failed, .cancelled, .waiting: stop(.unavailable)
                    default: break
                    }
                }
            }
            server.newConnectionHandler = { [weak self] client in
                #if targetEnvironment(simulator)
                guard case .hostPort(.ipv4(let source), _) = client.endpoint,
                      source.rawValue == hostAddress.rawValue else { client.cancel(); return }
                #endif
                Task { @MainActor [weak self] in
                    guard let self, generation == token, stage == .listening, connection == nil else {
                        client.cancel()
                        return
                    }
                    accept(client)
                }
            }
            timeout(after: .seconds(120), result: .expired)
            server.start(queue: .main)
        } catch { stop(.unavailable) }
    }

    private func accept(_ client: NWConnection) {
        connection = client
        client.start(queue: .main)
        Task { [weak self, weak client] in
            try? await Task.sleep(for: .seconds(8))
            guard let self, let client, connection === client else { return }
            drop(client)
        }
        read(client, bytes: 4) { [weak self] header in
            guard let self, let client = connection else { return }
            let size = header.reduce(0) { ($0 << 8) | Int($1) }
            guard (49...TVInvitation.maximum).contains(size) else { drop(client); return }
            read(client, bytes: size) { [weak self] data in
                self?.receive(data)
            }
        }
    }

    private func receive(_ data: Data) {
        guard let client = connection, var pairing = session else { return }
        do {
            let (payload, receipt) = try pairing.open(data)
            session = nil
            listener?.cancel()
            listener = nil
            generation = UUID()
            review = payload
            match = receipt.match
            stage = .received
            timeout(after: .seconds(180), result: .expired)
            client.send(content: receipt.tag, completion: .contentProcessed { [weak self, weak client] _ in
                Task { @MainActor [weak self] in
                    guard let self, let client, connection === client else { return }
                    drop(client)
                }
            })
        } catch {
            if pairing.consumed { stop(.unavailable) } else { drop(client) }
        }
    }

    func send(_ profile: TVTransferProfile, to invitation: TVInvitation) {
        stop(.sending)
        do {
            let envelope = try invitation.seal(profile)
            let endpoint: NWEndpoint
            if let route = invitation.route {
                guard let address = TVLocalRoute.attached(route.address), let port = NWEndpoint.Port(rawValue: route.port)
                else { stop(.unavailable); return }
                endpoint = .hostPort(host: .ipv4(address), port: port)
            } else {
                endpoint = .service(name: invitation.serviceName, type: TVInvitation.service, domain: "local.", interface: nil)
            }
            let client = NWConnection(to: endpoint, using: Self.parameters())
            connection = client
            timeout(after: .seconds(18), result: .unavailable)
            client.start(queue: .main)
            client.send(content: envelope.framed, completion: .contentProcessed { [weak self, weak client] error in
                Task { @MainActor [weak self] in
                    guard let self, let client, connection === client else { return }
                    guard error == nil else { stop(.unavailable); return }
                    self.read(client, bytes: 32) { [weak self] tag in
                        guard let self else { return }
                        guard envelope.receipt.accepts(tag) else { stop(.unavailable); return }
                        match = envelope.receipt.match
                        stop(.delivered)
                    }
                }
            })
        } catch { stop(.unavailable) }
    }

    private func drop(_ client: NWConnection) {
        client.cancel()
        connection = nil
        if stage == .sending { stop(.unavailable) }
    }

    private func read(_ client: NWConnection, bytes: Int, completion: @escaping @MainActor @Sendable (Data) -> Void) {
        client.receive(minimumIncompleteLength: bytes, maximumLength: bytes) { [weak self, weak client] data, _, _, error in
            Task { @MainActor [weak self] in
                guard let self, let client, connection === client else { return }
                guard error == nil, let data, data.count == bytes else { drop(client); return }
                completion(data)
            }
        }
    }
}
