// SPDX-License-Identifier: MIT

import Foundation
import Network

/// Owned by one adapter configuration. All calls run on WireGuardAdapter.workQueue.
final class TunnelHealthSession {
    private(set) var monitor: TunnelHealthMonitor
    private let peerKey: String?
    private var path: NWPath?
    private let defaults: UserDefaults?
    private(set) var revision: UUID?

    init(profileID: UUID, generator: PacketTunnelSettingsGenerator) {
        let peers = generator.tunnelConfiguration.peers
        peerKey = peers.count == 1 && peers.first?.endpoint != nil ? peers.first?.publicKey.hexKey : nil
        monitor = TunnelHealthMonitor(profileID: profileID, mtu: generator.tunnelMTU, supportsCheck: peerKey != nil)
        defaults = FileManager.appGroupId.flatMap(UserDefaults.init(suiteName:))
    }

    var recoveryEnabled: Bool {
        guard let defaults else { return false }
        return TunnelHealthPreference.enabled(in: defaults, for: monitor.snapshot.profileID)
    }

    func observe(_ next: NWPath, baseline: @autoclosure () -> [WireRouteActivityPeerCounters]) {
        guard path != next else { return }
        revision = nil
        path = next
        let transport: AutomaticProfileTransport
        if next.status != .satisfied {
            transport = .unavailable
        } else if next.usesInterfaceType(.wifi) {
            transport = .wiFi
        } else if next.usesInterfaceType(.cellular) {
            transport = .cellular
        } else if next.usesInterfaceType(.wiredEthernet) {
            transport = .ethernet
        } else {
            transport = .other
        }
        monitor.changePath(to: transport, now: ProcessInfo.processInfo.systemUptime, date: Date(),
                           baseline: transport == .unavailable ? [] : baseline())
    }

    func unavailable() {
        revision = nil
        monitor.unavailable()
    }

    func sample(_ peers: [WireRouteActivityPeerCounters], handle: Int32) -> Bool {
        if let peerKey, peers.first?.peerIdentifier != peerKey || peers.count != 1 {
            unavailable()
            return false
        }
        let action = monitor.sample(peers, now: ProcessInfo.processInfo.systemUptime, date: Date(),
                                    recoveryEnabled: recoveryEnabled)
        switch action {
        case .handshake:
            requestHandshake(handle)
        case .rebind, .refreshEndpoint:
            // This updates the UDP bind inside the current device. Routes, DNS and the
            // Network Extension stay up, including any blocked address families.
            wgBumpSockets(handle)
            if action == .refreshEndpoint { revision = UUID() }
            return action == .refreshEndpoint
        case nil:
            break
        }
        if monitor.snapshot.status != .recovering || !recoveryEnabled { revision = nil }
        return false
    }

    func check(_ handle: Int32, peers: [WireRouteActivityPeerCounters]) {
        guard let peerKey, peers.count == 1, peers.first?.peerIdentifier == peerKey,
              monitor.requestCheck(now: ProcessInfo.processInfo.systemUptime, date: Date(),
                                   currentHandshake: peers.first?.lastHandshake) == .handshake else { return }
        requestHandshake(handle)
    }

    private func requestHandshake(_ handle: Int32) {
        guard let peerKey, wgRequestHandshake(handle, peerKey) else {
            monitor.handshakeFailed(at: Date())
            return
        }
    }

    func refreshed(_ result: TunnelHealthSnapshot.Event) {
        revision = nil
        monitor.endpointResult(result, at: Date())
    }
}
