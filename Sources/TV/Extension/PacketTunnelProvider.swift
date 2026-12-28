// SPDX-License-Identifier: MIT

import Foundation
@preconcurrency import NetworkExtension

private struct Completion<T>: @unchecked Sendable {
    let call: (T) -> Void
}

final class PacketTunnelProvider: NEPacketTunnelProvider {
    private lazy var adapter = WireGuardAdapter(with: self) { _, _ in }

    override func startTunnel(options: [String: NSObject]?, completionHandler: @escaping (Error?) -> Void) {
        do {
            guard let settings = (protocolConfiguration as? NETunnelProviderProtocol)?.providerConfiguration,
                  let id = settings["profile"] as? String,
                  let mode = (settings["mode"] as? String).flatMap(TunnelRouteMode.init(rawValue:)) else {
                throw TVError.noProfile
            }
            let (config, blocked) = try TVVault.load(id).runtime(mode: mode)
            let completion = Completion(call: completionHandler)
            adapter.start(tunnelConfiguration: config, blockedAddressFamilies: blocked) { error in
                completion.call(error == nil ? nil : TVError.invalidProfile)
            }
        } catch {
            completionHandler(TVError.invalidProfile)
        }
    }

    override func handleAppMessage(_ messageData: Data, completionHandler: ((Data?) -> Void)? = nil) {
        guard let completionHandler else { return }
        guard messageData == Data([3]) else { completionHandler(nil); return }
        let completion = Completion(call: completionHandler)
        adapter.getRuntimeConfiguration { text in
            guard let text, let first = WireRouteActivityRuntimeParser.peerCounters(from: text).first else {
                completion.call(nil)
                return
            }
            let stats = TVStatistics(received: first.receivedBytes, sent: first.sentBytes, handshake: first.lastHandshake)
            completion.call(try? JSONEncoder().encode(stats))
        }
    }

    override func stopTunnel(with reason: NEProviderStopReason, completionHandler: @escaping () -> Void) {
        let completion = Completion<Void> { _ in completionHandler() }
        adapter.stop { _ in completion.call(()) }
    }
}
