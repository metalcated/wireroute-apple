// SPDX-License-Identifier: MIT

import Foundation
import Network

/// Owned by one adapter configuration. All calls run on WireGuardAdapter.workQueue.
final class TunnelHealthSession {
    private(set) var monitor: TunnelHealthMonitor
    private let peerKey: String?

    private struct Route: Equatable {
        let path: NWPath
        let endpoint: Endpoint
    }

    private let backend: TunnelBackendEvents
    private var history: TunnelHistoryWriter?
    private var filter = TunnelRouteFilter<Route>()
    private var awaitingBind: (Route, TimeInterval)?
    private var path: NWPath?
    private(set) var pathID = UUID()
    private let configuredMTU: UInt16?
    private let allowsProfileDNSCheck: Bool
    var trial: MTUTrial?
    var backup: BackupEndpoint?
    var backupState: BackupState?
    var backupProof: (id: UUID, previous: WireRouteActivityPeerCounters, address: Endpoint)?

    func backupEvent(_ event: TunnelHealthSnapshot.Event) {
        monitor.record(event, at: Date(), live: true)
        flush()
    }

    var usingBackup: Bool {
        guard let phase = backupState?.phase else { return false }
        return phase == .trying || phase == .active || phase == .restoreFailed
    }
    private var physicalMTU: Int?
    private var signature: PhysicalPath?
    private struct PhysicalPath: Equatable {
        let interfaces: [NWInterface]
        let gateways: [NWEndpoint]
        let addresses: [Set<Data>]
        let mtu: Int
        let ipv4: Bool
        let ipv6: Bool
        let expensive: Bool
        let constrained: Bool
    }

    func liveSnapshot(interfaceName: String?) -> TunnelHealthSnapshot {
        var value = monitor.snapshot
        if let interfaceName, let path, path.status == .satisfied {
            let index = if_nametoindex(interfaceName)
            if index > 0 {
                value.link = TunnelLink(id: pathID, index: index, networkMTU: physicalMTU,
                                        activeMTU: TunnelLink.readMTU(interfaceName))
            }
        }
        value.mtuTrial = trial
        value.backupState = backupState
        value.allowsProfileDNSCheck = allowsProfileDNSCheck
        value.suggestedMTU = signature == nil || usingBackup ? nil : MTUTrial.candidate(value, configured: configuredMTU)
        return value
    }

    private let defaults: UserDefaults?
    private(set) var revision: UUID?

    init(profileID: UUID, generator: PacketTunnelSettingsGenerator, backend: TunnelBackendEvents) {
        self.backend = backend
        configuredMTU = generator.tunnelConfiguration.interface.mtu
        allowsProfileDNSCheck = generator.dnsProtectionPolicy.mode == .profile && !generator.tunnelConfiguration.interface.dns.isEmpty
        let peers = generator.tunnelConfiguration.peers
        peerKey = peers.count == 1 && peers.first?.endpoint != nil ? peers.first?.publicKey.hexKey : nil
        monitor = TunnelHealthMonitor(profileID: profileID, mtu: generator.tunnelMTU, supportsCheck: peerKey != nil)
        defaults = FileManager.appGroupId.flatMap(UserDefaults.init(suiteName:))
        monitor.record(.sessionStarted, at: Date())
    }

    var recoveryEnabled: Bool {
        guard let defaults else { return false }
        return TunnelHealthPreference.enabled(in: defaults, for: monitor.snapshot.profileID)
    }

    func attach(_ store: WireRouteActivityStore, sessionID: Int64) {
        guard history == nil else { return }
        history = TunnelHistoryWriter(store: store, profile: monitor.snapshot.profileID, session: sessionID)
        flush()
    }

    private func collectBackendEvents() {
        for (event, date) in backend.drain() {
            if event == .bindFailed {
                invalidateRoute()
            } else if event == .bindUpdated, let (route, time) = awaitingBind {
                filter.applied(route, now: time)
                awaitingBind = nil
            }
            monitor.record(event, at: date)
        }
    }

    func flush() {
        collectBackendEvents()
        history?.append(monitor.drainHistory())
    }

    func finish(_ event: TunnelHealthSnapshot.Event, reason: Int? = nil) {
        collectBackendEvents()
        monitor.record(event, at: Date(), stopReason: reason, attempts: monitor.snapshot.attempts)
        flush()
        history?.finish()
    }

    private func invalidateRoute() {
        awaitingBind = nil
        filter.invalidate()
    }

    func observe(_ next: NWPath, baseline: @autoclosure () -> [WireRouteActivityPeerCounters]) {
        collectBackendEvents()
        guard path != next else { return }
        // A pending DNS answer belongs to the old route even if the network
        // type stays the same. Keep the monitor's timers and repair budget.
        revision = nil
        invalidateRoute()
        let first = path == nil
        path = next
        // An ambiguous multipath route has no single interface MTU.
        let selected: NWInterface.InterfaceType? = [.wifi, .cellular, .wiredEthernet].first {
            next.usesInterfaceType($0)
        }
        let interfaces = next.availableInterfaces.filter { $0.type == selected }
        let mtus = interfaces.compactMap { TunnelLink.readMTU($0.name) }
        physicalMTU = mtus.count == interfaces.count && Set(mtus).count == 1 ? mtus.first : nil
        let previous = signature
        signature = nil
        if next.status == .satisfied, let physicalMTU, let selected {
            let names = interfaces.map { TunnelLink.addresses(on: $0.name) }
            if names.contains(where: { !$0.isEmpty }), interfaces.allSatisfy({ $0.type == selected }) {
                signature = PhysicalPath(interfaces: interfaces, gateways: next.gateways, addresses: names,
                                         mtu: physicalMTU, ipv4: next.supportsIPv4, ipv6: next.supportsIPv6,
                                         expensive: next.isExpensive, constrained: next.isConstrained)
            }
        }
        // Reapplying tunnel settings produces a distinct NWPath on iOS even
        // though the physical route is unchanged. Only collapse that echo
        // during verification. Continue ordinary endpoint refresh below.
        if trial?.phase != .verifying || previous == nil || previous != signature {
            pathID = UUID()
        }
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
        guard first || transport != monitor.snapshot.transport else { return }
        monitor.changePath(to: transport, now: ProcessInfo.processInfo.systemUptime, date: Date(),
                           baseline: transport == .unavailable ? [] : baseline())
    }

    // Re-resolve on every update, including an equal NWPath. A DNS64 mapping
    // can change independently. A failed or unconfirmed bind never qualifies.
    func shouldApply(_ results: [EndpointResolutionResult?]) -> Bool {
        collectBackendEvents()
        guard let path, path.status == .satisfied, peerKey != nil, results.count == 1,
              case .success((_, let endpoint))? = results[0],
              monitor.snapshot.status == .receiving || monitor.snapshot.status == .idle,
              filter.isDuplicate(Route(path: path, endpoint: endpoint), now: ProcessInfo.processInfo.systemUptime)
        else { return true }
        monitor.record(.routeCoalesced, at: Date())
        return false
    }

    func applied(_ results: [EndpointResolutionResult?], rebinding: Bool = false, succeeded: Bool = true) {
        invalidateRoute()
        guard succeeded else {
            monitor.record(.routeFailed, at: Date())
            return
        }
        if rebinding { monitor.record(.routeUpdated, at: Date()) }
        var ipv4 = false
        var ipv6 = false
        for case let result? in results {
            guard case .success((_, let endpoint)) = result else {
                monitor.record(.resolutionFailed, at: Date())
                continue
            }
            switch endpoint.host {
            case .ipv4: ipv4 = true
            case .ipv6: ipv6 = true
            default: continue
            }
            if rebinding, let path, path.status == .satisfied, peerKey != nil, results.count == 1 {
                awaitingBind = (Route(path: path, endpoint: endpoint), ProcessInfo.processInfo.systemUptime)
            }
        }
        if ipv4 || ipv6 { monitor.resolved(ipv4 && ipv6 ? .both : ipv4 ? .ipv4 : .ipv6, at: Date()) }
    }

    func backendState(_ event: TunnelHealthSnapshot.Event) {
        invalidateRoute()
        monitor.record(event, at: Date())
    }

    func unavailable() {
        revision = nil
        monitor.unavailable()
        invalidateRoute()
        flush()
    }

    func sample(_ peers: [WireRouteActivityPeerCounters], handle: Int32) -> Bool {
        defer { flush() }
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
            invalidateRoute()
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
        flush()
    }
}

/// Keep database waits off the adapter queue. Freeze the Activity session ID
/// across disconnect, even when the sampler stops before the backend does.
private final class TunnelHistoryWriter: @unchecked Sendable {
    private let queue = DispatchQueue(label: "WireRoute.TunnelHealthHistory", qos: .utility)
    private let lock = NSLock()
    private let store: WireRouteActivityStore
    private let profile: UUID
    private let session: Int64
    private var pending = [TunnelHealthSnapshot.Entry]()
    private var writing = false

    init(store: WireRouteActivityStore, profile: UUID, session: Int64) {
        self.store = store
        self.profile = profile
        self.session = session
    }

    func append(_ entries: [TunnelHealthSnapshot.Entry]) {
        guard !entries.isEmpty else { return }
        lock.withLock {
            pending.append(contentsOf: entries)
            if pending.count > 128 { pending = Array(pending.suffix(128)) }
            guard !writing else { return }
            writing = true
            queue.async { self.write() }
        }
    }

    private func write() {
        while true {
            let batch = lock.withLock {
                if pending.isEmpty { writing = false }
                defer { pending.removeAll(keepingCapacity: true) }
                return pending
            }
            guard !batch.isEmpty else { return }
            do {
                try store.recordHealth(batch, profile: profile, session: session)
            } catch {
                wg_log(.error, staticMessage: "Could not save tunnel health history")
            }
        }
    }

    func finish() { queue.sync {} }
}
