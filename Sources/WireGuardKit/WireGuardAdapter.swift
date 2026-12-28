// SPDX-License-Identifier: MIT
// Copyright © 2018-2023 WireGuard LLC. All Rights Reserved.

import Foundation
import NetworkExtension

#if SWIFT_PACKAGE
import WireGuardKitGo
import WireGuardKitC
#endif

public enum WireGuardAdapterError: Error {
    /// Failure to locate tunnel file descriptor.
    case cannotLocateTunnelFileDescriptor

    /// Failure to perform an operation in such state.
    case invalidState

    /// Failure to resolve endpoints.
    case dnsResolution([DNSResolutionError])

    /// Failure to set network settings.
    case setNetworkSettings(Error)

    /// Failure to start WireGuard backend.
    case startWireGuardBackend(Int32)
}

/// Enum representing internal state of the `WireGuardAdapter`
private enum State {
    /// The tunnel is stopped
    case stopped

    /// The tunnel is up and running
    case started(_ handle: Int32, _ settingsGenerator: PacketTunnelSettingsGenerator)

    /// The tunnel is temporarily shutdown due to device going offline
    case temporaryShutdown(_ settingsGenerator: PacketTunnelSettingsGenerator)
}

private final class NetworkSettingsOperation: @unchecked Sendable {
    enum WaitResult {
        case completed(Error?)
        case timedOut
    }

    private let condition = NSCondition()
    private var isComplete = false
    private var error: Error?

    func complete(with error: Error?) {
        condition.lock()
        self.error = error
        isComplete = true
        condition.broadcast()
        condition.unlock()
    }

    func wait(timeout: TimeInterval) -> WaitResult {
        let deadline = Date().addingTimeInterval(timeout)
        condition.lock()
        defer { condition.unlock() }

        while !isComplete {
            guard condition.wait(until: deadline) else {
                return .timedOut
            }
        }
        return .completed(error)
    }
}

/// All mutable adapter state is confined to `workQueue`.
public final class WireGuardAdapter: @unchecked Sendable {
    public typealias LogHandler = @Sendable (WireGuardLogLevel, String) -> Void

    /// Network routes monitor.
    private var networkMonitor: NWPathMonitor?

    /// Packet tunnel provider.
    private weak var packetTunnelProvider: NEPacketTunnelProvider?

    /// Log handler closure.
    private let logHandler: LogHandler

    /// Private queue used to synchronize access to `WireGuardAdapter` members.
    private let workQueue = DispatchQueue(label: "WireGuardAdapterWorkQueue")

    /// Adapter state.
    private var state: State = .stopped

    #if os(iOS) && !SWIFT_PACKAGE
    private let backendEvents = TunnelBackendEvents()
    private var health: TunnelHealthSession?
    #elseif os(macOS) && !SWIFT_PACKAGE
    private var liveProfile: UUID?
    private var livePath = UUID()

    func readHealth(_ request: TunnelHealthRequest, completion: @escaping @Sendable (Data?) -> Void) {
        workQueue.async { [weak self] in
            guard let self, request.action == .read, request.profileID == liveProfile,
                  case .started(_, let generator) = state, let path = networkMonitor?.currentPath, path.status == .satisfied,
                  let name = interfaceName, let mtu = TunnelLink.readMTU(name), let size = UInt16(exactly: mtu),
                  if_nametoindex(name) > 0 else { completion(nil); return }
            var value = TunnelHealthSnapshot(profileID: request.profileID, mtu: size, supportsCheck: false)
            value.allowsProfileDNSCheck = generator.dnsProtectionPolicy.mode == .profile && !generator.tunnelConfiguration.interface.dns.isEmpty
            value.transport = path.usesInterfaceType(.wifi) ? .wiFi : path.usesInterfaceType(.wiredEthernet) ? .ethernet : .other
            value.link = TunnelLink(id: livePath, index: if_nametoindex(name), networkMTU: nil, activeMTU: mtu)
            completion(try? JSONEncoder().encode(value))
        }
    }
    #endif

    /// Tunnel device file descriptor.
    private var tunnelFileDescriptor: Int32? {
        var ctlInfo = ctl_info()
        withUnsafeMutablePointer(to: &ctlInfo.ctl_name) {
            $0.withMemoryRebound(to: CChar.self, capacity: MemoryLayout.size(ofValue: $0.pointee)) {
                _ = strcpy($0, "com.apple.net.utun_control")
            }
        }
        for fd: Int32 in 0...1024 {
            var addr = sockaddr_ctl()
            var ret: Int32 = -1
            var len = socklen_t(MemoryLayout.size(ofValue: addr))
            withUnsafeMutablePointer(to: &addr) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    ret = getpeername(fd, $0, &len)
                }
            }
            if ret != 0 || addr.sc_family != AF_SYSTEM {
                continue
            }
            if ctlInfo.ctl_id == 0 {
                ret = ioctl(fd, CTLIOCGINFO, &ctlInfo)
                if ret != 0 {
                    continue
                }
            }
            if addr.sc_id == ctlInfo.ctl_id {
                return fd
            }
        }
        return nil
    }

    /// Returns a WireGuard version.
    class var backendVersion: String {
        guard let ver = wgVersion() else { return "unknown" }
        let str = String(cString: ver)
        free(UnsafeMutableRawPointer(mutating: ver))
        return str
    }

    /// Returns the tunnel device interface name, or nil on error.
    /// - Returns: String.
    public var interfaceName: String? {
        guard let tunnelFileDescriptor = self.tunnelFileDescriptor else { return nil }

        var buffer = [UInt8](repeating: 0, count: Int(IFNAMSIZ))

        return buffer.withUnsafeMutableBufferPointer { mutableBufferPointer in
            guard let baseAddress = mutableBufferPointer.baseAddress else { return nil }

            var ifnameSize = socklen_t(IFNAMSIZ)
            let result = getsockopt(
                tunnelFileDescriptor,
                2 /* SYSPROTO_CONTROL */,
                2 /* UTUN_OPT_IFNAME */,
                baseAddress,
                &ifnameSize)

            if result == 0 {
                return String(cString: baseAddress)
            } else {
                return nil
            }
        }
    }

    // MARK: - Initialization

    /// Designated initializer.
    /// - Parameter packetTunnelProvider: an instance of `NEPacketTunnelProvider`. Internally stored
    ///   as a weak reference.
    /// - Parameter logHandler: a log handler closure.
    public init(with packetTunnelProvider: NEPacketTunnelProvider, logHandler: @escaping LogHandler) {
        self.packetTunnelProvider = packetTunnelProvider
        self.logHandler = logHandler

        setupLogHandler()
    }

    deinit {
        // Force remove logger to make sure that no further calls to the instance of this class
        // can happen after deallocation.
        wgSetLogger(nil, nil)

        // Cancel network monitor
        networkMonitor?.cancel()

        // Shutdown the tunnel
        if case .started(let handle, _) = self.state {
            wgTurnOff(handle)
        }
    }

    // MARK: - Public methods

    /// Returns a runtime configuration from WireGuard.
    /// - Parameter completionHandler: completion handler.
    public func getRuntimeConfiguration(completionHandler: @escaping @Sendable (String?) -> Void) {
        workQueue.async {
            guard case .started(let handle, _) = self.state else {
                completionHandler(nil)
                return
            }

            if let settings = wgGetConfig(handle) {
                completionHandler(String(cString: settings))
                free(settings)
            } else {
                completionHandler(nil)
            }
        }
    }

    /// Start the tunnel tunnel.
    /// - Parameters:
    ///   - tunnelConfiguration: tunnel configuration.
    ///   - completionHandler: completion handler.
    public func start(
        tunnelConfiguration: TunnelConfiguration,
        blockedAddressFamilies: BlockedAddressFamilies = [],
        dnsProtectionPolicy: DNSProtectionPolicy = .profile,
        activityProfileID: UUID? = nil,
        completionHandler: @escaping @Sendable (WireGuardAdapterError?) -> Void
    ) {
        workQueue.async {
            guard case .stopped = self.state else {
                completionHandler(.invalidState)
                return
            }

            let networkMonitor = NWPathMonitor()
            networkMonitor.pathUpdateHandler = { [weak self] path in
                self?.didReceivePathUpdate(path: path)
            }
            networkMonitor.start(queue: self.workQueue)

            do {
                let settingsGenerator = try self.makeSettingsGenerator(
                    with: tunnelConfiguration,
                    blockedAddressFamilies: blockedAddressFamilies,
                    dnsProtectionPolicy: dnsProtectionPolicy
                )
                try self.setNetworkSettings(settingsGenerator.generateNetworkSettings())

                let (wgConfig, resolutionResults) = settingsGenerator.uapiConfiguration()
                self.logEndpointResolutionResults(resolutionResults)

                #if os(iOS) && !SWIFT_PACKAGE
                _ = self.backendEvents.drain()
                let session = activityProfileID.map {
                    TunnelHealthSession(profileID: $0, generator: settingsGenerator, backend: self.backendEvents)
                }
                session?.observe(networkMonitor.currentPath, baseline: self.initialCounters(settingsGenerator))
                #endif
                self.state = .started(
                    try self.startWireGuardBackend(wgConfig: wgConfig),
                    settingsGenerator
                )
                self.networkMonitor = networkMonitor
                #if os(iOS) && !SWIFT_PACKAGE
                self.health = session
                session?.applied(resolutionResults)
                #elseif os(macOS) && !SWIFT_PACKAGE
                self.liveProfile = activityProfileID
                self.livePath = UUID()
                #endif
                completionHandler(nil)
            } catch let error as WireGuardAdapterError {
                networkMonitor.cancel()
                completionHandler(error)
            } catch {
                fatalError()
            }
        }
    }

    /// Stop the tunnel.
    /// - Parameter completionHandler: completion handler.
    public func stop(completionHandler: @escaping @Sendable (WireGuardAdapterError?) -> Void) {
        stop(reason: nil, completionHandler: completionHandler)
    }

    func stop(reason: NEProviderStopReason?, completionHandler: @escaping @Sendable (WireGuardAdapterError?) -> Void) {
        workQueue.async {
            switch self.state {
            case .started(let handle, _):
                wgTurnOff(handle)

            case .temporaryShutdown:
                break

            case .stopped:
                completionHandler(.invalidState)
                return
            }

            self.networkMonitor?.cancel()
            self.networkMonitor = nil

            #if os(iOS) && !SWIFT_PACKAGE
            self.health?.finish(reason == nil ? .manualPause : .sessionStopped, reason: reason?.rawValue)
            self.health = nil
            #elseif os(macOS) && !SWIFT_PACKAGE
            self.liveProfile = nil
            #endif
            self.state = .stopped

            completionHandler(nil)
        }
    }

    /// Update runtime configuration.
    /// - Parameters:
    ///   - tunnelConfiguration: tunnel configuration.
    ///   - completionHandler: completion handler.
    public func update(
        tunnelConfiguration: TunnelConfiguration,
        blockedAddressFamilies: BlockedAddressFamilies = [],
        dnsProtectionPolicy: DNSProtectionPolicy = .profile,
        activityProfileID: UUID? = nil,
        completionHandler: @escaping @Sendable (WireGuardAdapterError?) -> Void
    ) {
        workQueue.async {
            if case .stopped = self.state {
                completionHandler(.invalidState)
                return
            }

            // Tell the system that the tunnel is going to reconnect using new WireGuard
            // configuration.
            // This will broadcast the `NEVPNStatusDidChange` notification to the GUI process.
            self.packetTunnelProvider?.reasserting = true
            defer {
                self.packetTunnelProvider?.reasserting = false
            }

            do {
                let settingsGenerator = try self.makeSettingsGenerator(
                    with: tunnelConfiguration,
                    blockedAddressFamilies: blockedAddressFamilies,
                    dnsProtectionPolicy: dnsProtectionPolicy
                )
                try self.setNetworkSettings(settingsGenerator.generateNetworkSettings())

                #if os(iOS) && !SWIFT_PACKAGE
                self.health?.finish(.profileReplaced)
                _ = self.backendEvents.drain()
                self.health = activityProfileID.map {
                    TunnelHealthSession(profileID: $0, generator: settingsGenerator, backend: self.backendEvents)
                }
                if let path = self.networkMonitor?.currentPath {
                    self.health?.observe(path, baseline: self.initialCounters(settingsGenerator))
                }
                #endif
                switch self.state {
                case .started(let handle, _):
                    let (wgConfig, resolutionResults) = settingsGenerator.uapiConfiguration()
                    self.logEndpointResolutionResults(resolutionResults)

                    let result = wgSetConfig(handle, wgConfig)
                    #if os(iOS) && !SWIFT_PACKAGE
                    self.health?.applied(resolutionResults, succeeded: result == 0)
                    #elseif os(macOS) && !SWIFT_PACKAGE
                    self.liveProfile = result == 0 ? activityProfileID : nil
                    self.livePath = UUID()
                    #endif
                    #if os(iOS) || os(tvOS)
                    wgDisableSomeRoamingForBrokenMobileSemantics(handle)
                    #endif

                    self.state = .started(handle, settingsGenerator)

                case .temporaryShutdown:
                    self.state = .temporaryShutdown(settingsGenerator)

                case .stopped:
                    fatalError()
                }

                completionHandler(nil)
            } catch let error as WireGuardAdapterError {
                completionHandler(error)
            } catch {
                fatalError()
            }
        }
    }

    // MARK: - Private methods

    /// Setup WireGuard log handler.
    private func setupLogHandler() {
        let context = Unmanaged.passUnretained(self).toOpaque()
        wgSetLogger(context) { context, logLevel, message in
            guard let context = context, let message = message else { return }

            let unretainedSelf = Unmanaged<WireGuardAdapter>.fromOpaque(context)
                .takeUnretainedValue()

            let swiftString = String(cString: message).trimmingCharacters(in: .newlines)
            let tunnelLogLevel = WireGuardLogLevel(rawValue: logLevel) ?? .verbose

            #if os(iOS) && !SWIFT_PACKAGE
            unretainedSelf.backendEvents.observe(swiftString)
            #endif
            unretainedSelf.logHandler(tunnelLogLevel, swiftString)
        }
    }

    /// Set network tunnel configuration.
    /// This method ensures that the call to `setTunnelNetworkSettings` does not time out, as in
    /// certain scenarios the completion handler given to it may not be invoked by the system.
    ///
    /// - Parameters:
    ///   - networkSettings: an instance of type `NEPacketTunnelNetworkSettings`.
    /// - Throws: an error of type `WireGuardAdapterError`.
    /// - Returns: `PacketTunnelSettingsGenerator`.
    private func setNetworkSettings(_ networkSettings: NEPacketTunnelNetworkSettings, requireConfirmation: Bool = false) throws {
        let operation = NetworkSettingsOperation()

        self.packetTunnelProvider?.setTunnelNetworkSettings(networkSettings) { error in
            operation.complete(with: error)
        }

        // Packet tunnel's `setTunnelNetworkSettings` times out in certain
        // scenarios & never calls the given callback.
        let setTunnelNetworkSettingsTimeout: TimeInterval = 5 // seconds

        switch operation.wait(timeout: setTunnelNetworkSettingsTimeout) {
        case .completed(let systemError):
            if let systemError {
                throw WireGuardAdapterError.setNetworkSettings(systemError)
            }
        case .timedOut:
            if requireConfirmation { throw WireGuardAdapterError.setNetworkSettings(URLError(.timedOut)) }
            self.logHandler(.error, "setTunnelNetworkSettings timed out after 5 seconds; proceeding anyway")
        }
    }

    /// Resolve peers of the given tunnel configuration.
    /// - Parameter tunnelConfiguration: tunnel configuration.
    /// - Throws: an error of type `WireGuardAdapterError`.
    /// - Returns: The list of resolved endpoints.
    private func resolvePeers(for tunnelConfiguration: TunnelConfiguration) throws -> [Endpoint?] {
        let endpoints = tunnelConfiguration.peers.map { $0.endpoint }
        let resolutionResults = DNSResolver.resolveSync(endpoints: endpoints)
        let resolutionErrors = resolutionResults.compactMap { result -> DNSResolutionError? in
            if case .failure(let error) = result {
                return error
            } else {
                return nil
            }
        }
        assert(endpoints.count == resolutionResults.count)
        guard resolutionErrors.isEmpty else {
            throw WireGuardAdapterError.dnsResolution(resolutionErrors)
        }

        let resolvedEndpoints = resolutionResults.map { result -> Endpoint? in
            // swiftlint:disable:next force_try
            return try! result?.get()
        }

        return resolvedEndpoints
    }

    /// Start WireGuard backend.
    /// - Parameter wgConfig: WireGuard configuration
    /// - Throws: an error of type `WireGuardAdapterError`
    /// - Returns: tunnel handle
    private func startWireGuardBackend(wgConfig: String) throws -> Int32 {
        guard let tunnelFileDescriptor = self.tunnelFileDescriptor else {
            throw WireGuardAdapterError.cannotLocateTunnelFileDescriptor
        }

        let handle = wgTurnOn(wgConfig, tunnelFileDescriptor)
        if handle < 0 {
            throw WireGuardAdapterError.startWireGuardBackend(handle)
        }
        #if os(iOS) || os(tvOS)
        wgDisableSomeRoamingForBrokenMobileSemantics(handle)
        #endif
        return handle
    }

    /// Resolves the hostnames in the given tunnel configuration and return settings generator.
    /// - Parameter tunnelConfiguration: an instance of type `TunnelConfiguration`.
    /// - Throws: an error of type `WireGuardAdapterError`.
    /// - Returns: an instance of type `PacketTunnelSettingsGenerator`.
    private func makeSettingsGenerator(
        with tunnelConfiguration: TunnelConfiguration,
        blockedAddressFamilies: BlockedAddressFamilies,
        dnsProtectionPolicy: DNSProtectionPolicy
    ) throws -> PacketTunnelSettingsGenerator {
        return PacketTunnelSettingsGenerator(
            tunnelConfiguration: tunnelConfiguration,
            resolvedEndpoints: try self.resolvePeers(for: tunnelConfiguration),
            blockedAddressFamilies: blockedAddressFamilies,
            dnsProtectionPolicy: dnsProtectionPolicy
        )
    }

    /// Log DNS resolution results.
    /// - Parameter resolutionErrors: an array of type `[DNSResolutionError]`.
    private func logEndpointResolutionResults(_ resolutionResults: [EndpointResolutionResult?]) {
        for case .some(let result) in resolutionResults {
            switch result {
            case .success((let sourceEndpoint, let resolvedEndpoint)):
                if sourceEndpoint.host == resolvedEndpoint.host {
                    self.logHandler(.verbose, "DNS64: mapped \(sourceEndpoint.host) to itself.")
                } else {
                    self.logHandler(.verbose, "DNS64: mapped \(sourceEndpoint.host) to \(resolvedEndpoint.host)")
                }
            case .failure(let resolutionError):
                self.logHandler(.error, "Failed to resolve endpoint \(resolutionError.address): \(resolutionError.errorDescription ?? "(nil)")")
            }
        }
    }

    /// Helper method used by network path monitor.
    /// - Parameter path: new network path
    private func didReceivePathUpdate(path: Network.NWPath) {
        self.logHandler(.verbose, "Network change detected with \(path.status) route and interface order \(path.availableInterfaces)")

        #if os(macOS)
        #if !SWIFT_PACKAGE
        livePath = UUID()
        #endif
        if case .started(let handle, _) = self.state {
            wgBumpSockets(handle)
        }
        #elseif os(iOS) || os(tvOS)
        #if os(iOS) && !SWIFT_PACKAGE
        defer { health?.flush() }
        if case .temporaryShutdown(let generator) = state {
            health?.observe(path, baseline: initialCounters(generator))
        } else {
            let previousPath = health?.pathID
            health?.observe(path, baseline: currentCounters())
            if let health, health.usingBackup {
                // Equal path callbacks must not silently put the primary address back.
                if previousPath == health.pathID && path.status == .satisfied { return }
                restorePrimary(health, failed: false)
            }
            if let health, let trial = health.trial, trial.pathID != health.pathID { restoreMTU() }
        }
        #endif
        switch self.state {
        case .started(let handle, let settingsGenerator):
            if path.status.isSatisfiable {
                let (wgConfig, resolutionResults) = settingsGenerator.endpointUapiConfiguration()
                #if os(iOS) && !SWIFT_PACKAGE
                guard health?.shouldApply(resolutionResults) != false else { return }
                #endif
                self.logEndpointResolutionResults(resolutionResults)

                let result = wgSetConfig(handle, wgConfig)
                #if os(iOS) && !SWIFT_PACKAGE
                health?.applied(resolutionResults, rebinding: true, succeeded: result == 0)
                #endif
                wgDisableSomeRoamingForBrokenMobileSemantics(handle)
                wgBumpSockets(handle)
            } else {
                self.logHandler(.verbose, "Connectivity offline, pausing backend.")

                self.state = .temporaryShutdown(settingsGenerator)
                wgTurnOff(handle)
                #if os(iOS) && !SWIFT_PACKAGE
                health?.backendState(.backendPaused)
                #endif
            }

        case .temporaryShutdown(let settingsGenerator):
            guard path.status.isSatisfiable else { return }

            self.logHandler(.verbose, "Connectivity online, resuming backend.")

            do {
                try self.setNetworkSettings(settingsGenerator.generateNetworkSettings())

                let (wgConfig, resolutionResults) = settingsGenerator.uapiConfiguration()
                self.logEndpointResolutionResults(resolutionResults)

                self.state = .started(
                    try self.startWireGuardBackend(wgConfig: wgConfig),
                    settingsGenerator
                )
                #if os(iOS) && !SWIFT_PACKAGE
                health?.applied(resolutionResults)
                health?.backendState(.backendResumed)
                #endif
            } catch {
                #if os(iOS) && !SWIFT_PACKAGE
                health?.backendState(.backendFailed)
                #endif
                self.logHandler(.error, "Failed to restart backend: \(error.localizedDescription)")
            }

        case .stopped:
            // no-op
            break
        }
        #else
        #error("Unsupported")
        #endif
    }
}

/// A enum describing WireGuard log levels defined in `api-apple.go`.
public enum WireGuardLogLevel: Int32 {
    case verbose = 0
    case error = 1
}

private extension Network.NWPath.Status {
    /// Returns `true` if the path is potentially satisfiable.
    var isSatisfiable: Bool {
        switch self {
        case .requiresConnection, .satisfied:
            return true
        case .unsatisfied:
            return false
        @unknown default:
            return true
        }
    }
}

#if os(iOS) && !SWIFT_PACKAGE
extension WireGuardAdapter {
    func attachHealthHistory(store: WireRouteActivityStore, profileID: UUID, sessionID: Int64) {
        workQueue.async { [weak self] in
            guard let health = self?.health, health.monitor.snapshot.profileID == profileID else { return }
            health.attach(store, sessionID: sessionID)
        }
    }

    // The new backend starts at zero. Traffic can arrive before the first timer tick.
    private func initialCounters(_ generator: PacketTunnelSettingsGenerator) -> [WireRouteActivityPeerCounters] {
        generator.tunnelConfiguration.peers.map {
            WireRouteActivityPeerCounters(peerIdentifier: $0.publicKey.hexKey, receivedBytes: 0,
                                          sentBytes: 0, lastHandshake: nil)
        }
    }

    private func currentCounters() -> [WireRouteActivityPeerCounters] {
        guard case .started(let handle, _) = state, let settings = wgGetConfig(handle) else { return [] }
        defer { free(settings) }
        return WireRouteActivityRuntimeParser.peerCounters(from: String(cString: settings))
    }

    /// Reuse the activity sample and the existing serial adapter queue. Ignore late ticks
    /// from a previous profile, even when both profiles share WireGuard keys.
    func sampleActivity(profileID: UUID, completion: @escaping @Sendable ([WireRouteActivityPeerCounters]) -> Void) {
        getRuntimeConfiguration { [weak self] settings in
            guard let self, let health, health.monitor.snapshot.profileID == profileID else { return }
            guard let settings, case .started(let handle, let generator) = state else {
                health.unavailable()
                restoreMTU()
                return
            }
            let peers = WireRouteActivityRuntimeParser.peerCounters(from: settings)
            let wasExhausted = health.monitor.exhaustedPrimaryRecovery
            if health.sample(peers, handle: handle), let revision = health.revision {
                if health.usingBackup { restorePrimary(health, failed: true) }
                else { refreshEndpoint(generator: generator, revision: revision) }
            }
            if health.trial?.mustRestore(on: health.pathID, status: health.monitor.snapshot.status) == true {
                restoreMTU()
            }
            if health.backupState?.phase == .active && health.monitor.exhaustedPrimaryRecovery {
                restorePrimary(health, failed: true)
            } else if health.backupProof != nil {
                verifyBackup(health, runtime: settings, peers: peers)
            } else if !wasExhausted, let backup = health.backupState,
                      backup.shouldTry(automaticRecovery: health.recoveryEnabled,
                                       exhausted: health.monitor.exhaustedPrimaryRecovery,
                                       mtuBusy: health.trial != nil) {
                tryBackup(health)
            }
            completion(peers)
        }
    }

    func readHealth(_ request: TunnelHealthRequest, completion: @escaping @Sendable (Data?) -> Void) {
        workQueue.async { [weak self] in
            guard let self, let health, health.monitor.snapshot.profileID == request.profileID else {
                completion(nil)
                return
            }
            if request.action == .check, health.backupProof == nil, case .started(let handle, _) = state {
                health.check(handle, peers: currentCounters())
                health.flush()
            }
            handleBackupRequest(request, health: health)
            handleMTURequest(request, health: health)
            completion(try? JSONEncoder().encode(health.liveSnapshot(interfaceName: self.interfaceName)))
        }
    }

    private func handleBackupRequest(_ request: TunnelHealthRequest, health: TunnelHealthSession) {
        guard request.pathID == health.pathID, health.monitor.snapshot.supportsCheck,
              case .started(_, let generator) = state else { return }
        switch request.action {
        case .configureBackup:
            guard !health.usingBackup, let backup = request.backup, backup.valid,
                  let address = backupAddress(backup), address != (generator.resolvedEndpoints.first ?? nil),
                  address != generator.tunnelConfiguration.peers.first?.endpoint else { return }
            health.backup = backup
            health.backupState = BackupState(automatic: backup.automatic)
        case .tryBackup:
            guard !health.usingBackup, health.monitor.snapshot.status == .idle ||
                    health.monitor.snapshot.status == .receiving || health.monitor.snapshot.status == .stalled else { return }
            tryBackup(health)
        case .clearBackup:
            if health.usingBackup { restorePrimary(health, failed: false) }
            if !health.usingBackup {
                health.backup = nil
                health.backupState = nil
            }
        default: break
        }
    }

    private func backupAddress(_ backup: BackupEndpoint) -> Endpoint? {
        guard backup.valid, let port = NWEndpoint.Port(rawValue: backup.port) else { return nil }
        let address = Endpoint(host: NWEndpoint.Host(backup.host), port: port)
        return address.hasHostAsIPAddress() ? address : nil
    }

    private func tryBackup(_ health: TunnelHealthSession) {
        guard case .started(let handle, let generator) = state, health.trial == nil,
              !health.usingBackup, let backup = health.backup, let address = backupAddress(backup),
              let primary = generator.resolvedEndpoints.first ?? nil, primary != address,
              let peer = generator.tunnelConfiguration.peers.first, generator.tunnelConfiguration.peers.count == 1,
              let baseline = currentCounters().first, baseline.peerIdentifier == peer.publicKey.hexKey else { return }
        if health.monitor.exhaustedPrimaryRecovery,
           !health.monitor.stillAwaitingBackup(from: baseline) { return }
        let alternate = PacketTunnelSettingsGenerator(tunnelConfiguration: generator.tunnelConfiguration,
            resolvedEndpoints: [address], blockedAddressFamilies: generator.blockedAddressFamilies,
            dnsProtectionPolicy: generator.dnsProtectionPolicy)
        let (_, results) = alternate.endpointUapiConfiguration()
        guard case .success((_, let mapped))? = results.first ?? nil, mapped != primary,
              setPeerAddress(mapped, handle: handle, peer: peer) else {
            health.backupState?.phase = .failed
            health.backupEvent(.backupFailed)
            return
        }
        let id = UUID()
        health.backupProof = (id, baseline, mapped)
        health.backupState?.phase = .trying
        health.applied(results)
        health.backupEvent(.backupTrying)
        guard wgRequestHandshake(handle, peer.publicKey.hexKey) else {
            restorePrimary(health, failed: true)
            return
        }
        workQueue.asyncAfter(deadline: .now() + TunnelHealthMonitor.checkTimeout) { [weak self] in
            guard let self, let health = self.health, health.backupProof?.id == id else { return }
            restorePrimary(health, failed: true)
        }
    }

    private func setPeerAddress(_ address: Endpoint, handle: Int32, peer: PeerConfiguration) -> Bool {
        guard address.hasHostAsIPAddress() else { return false }
        let settings = "public_key=\(peer.publicKey.hexKey)\nupdate_only=true\nendpoint=\(address.stringRepresentation)\n"
        guard wgSetConfig(handle, settings) == 0 else { return false }
        wgDisableSomeRoamingForBrokenMobileSemantics(handle)
        return true
    }

    private func verifyBackup(_ health: TunnelHealthSession, runtime: String, peers: [WireRouteActivityPeerCounters]) {
        guard let proof = health.backupProof, peers.count == 1, let sample = peers.first else { return }
        let address = runtime.split(whereSeparator: \.isNewline).first { $0.hasPrefix("endpoint=") }
            .flatMap { Endpoint(from: String($0.dropFirst("endpoint=".count))) }
        guard BackupState.verifies(sample, previous: proof.previous, matchingEndpoint: address == proof.address) else { return }
        health.backupProof = nil
        health.backupState?.phase = .active
        health.backupEvent(.backupConfirmed)
    }

    private func restorePrimary(_ health: TunnelHealthSession, failed: Bool) {
        guard health.usingBackup, case .started(let handle, let primary) = state,
              let peer = primary.tunnelConfiguration.peers.first else { return }
        health.backupProof = nil
        let (_, results) = primary.endpointUapiConfiguration()
        guard case .success((_, let address))? = results.first ?? nil,
              setPeerAddress(address, handle: handle, peer: peer) else {
            health.backupState?.phase = .restoreFailed
            health.backupEvent(.backupFailed)
            return
        }
        health.applied(results)
        health.backupState?.phase = failed ? .failed : .ready
        health.backupEvent(failed ? .backupFailed : .backupRestored)
    }

    private func handleMTURequest(_ request: TunnelHealthRequest, health: TunnelHealthSession) {
        guard case .started(_, let generator) = state, let id = request.trialID,
              request.pathID == health.pathID || (request.action == .restoreMTU && request.pathID == health.trial?.pathID)
        else { return }
        let live = health.liveSnapshot(interfaceName: interfaceName)
        switch request.action {
        case .tryMTU:
            guard let size = live.suggestedMTU, let link = live.link else { return }
            health.trial = MTUTrial(id: id, pathID: link.id, size: size)
            // The extension owns the deadline, including when the app is suspended.
            workQueue.asyncAfter(deadline: .now() + 15) { [weak self] in
                guard let self, let trial = self.health?.trial, trial.id == id, trial.phase == .verifying else { return }
                restoreMTU()
            }
            let settings = generator.generateNetworkSettings()
            settings.mtu = NSNumber(value: size)
            do {
                try setNetworkSettings(settings, requireConfirmation: true)
                if health.liveSnapshot(interfaceName: interfaceName).link?.activeMTU != size { restoreMTU() }
            } catch { restoreMTU() }
        case .keepMTU:
            if health.trial?.canConfirm(request, snapshot: live) == true { health.trial?.phase = .active }
        case .restoreMTU:
            if health.trial?.id == id { restoreMTU() }
        default: break
        }
    }

    private func restoreMTU(retry: Int = 0) {
        guard let health, let trial = health.trial, case .started(_, let generator) = state else { return }
        health.trial?.phase = .restoring
        do {
            try setNetworkSettings(generator.generateNetworkSettings(), requireConfirmation: true)
            if let interfaceName, TunnelLink.readMTU(interfaceName) == Int(generator.tunnelMTU) {
                health.trial = nil
                return
            }
        } catch { /* Keep the restore action visible until confirmed. */ }
        logHandler(.error, "Could not confirm tunnel MTU restoration")
        guard retry < 2 else { return }
        workQueue.asyncAfter(deadline: .now() + 2) { [weak self] in
            guard let self, self.health?.trial?.id == trial.id else { return }
            restoreMTU(retry: retry + 1)
        }
    }

    /// Resolve the original configured hostname off the adapter queue. Stopping, changing
    /// profile/path or receiving traffic invalidates the result before any endpoint edit.
    private func refreshEndpoint(generator: PacketTunnelSettingsGenerator, revision: UUID) {
        let configuration = generator.tunnelConfiguration
        guard let endpoint = configuration.peers.first?.endpoint else { return }
        DispatchQueue.global(qos: .utility).async { [weak self] in
            let resolved = DNSResolver.resolveSync(endpoints: [endpoint])
            self?.workQueue.async { [weak self] in
                guard let self, let health, !health.usingBackup, health.revision == revision, health.recoveryEnabled,
                      case .started(let handle, let current) = state,
                      current.tunnelConfiguration === configuration else { return }
                // Traffic may already have resumed between the last sample and DNS completion.
                guard let peer = currentCounters().first,
                      health.monitor.stillAwaitingResponse(from: peer) else { return }
                guard case .success(let address)? = resolved[0] else {
                    health.refreshed(.resolutionFailed)
                    return
                }
                let refreshed = PacketTunnelSettingsGenerator(
                    tunnelConfiguration: configuration, resolvedEndpoints: [address],
                    blockedAddressFamilies: current.blockedAddressFamilies,
                    dnsProtectionPolicy: current.dnsProtectionPolicy
                )
                let (settings, results) = refreshed.endpointUapiConfiguration()
                guard case .success? = results[0] else {
                    health.refreshed(.resolutionFailed)
                    return
                }
                guard wgSetConfig(handle, settings) == 0 else {
                    health.refreshed(.refreshFailed)
                    return
                }
                wgDisableSomeRoamingForBrokenMobileSemantics(handle)
                state = .started(handle, refreshed)
                health.applied(results)
                health.refreshed(.refreshed)
            }
        }
    }
}
#endif
