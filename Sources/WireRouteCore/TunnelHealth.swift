// SPDX-License-Identifier: MIT

import Foundation

/// The live request identifies a profile. Diagnostics never include peer identifiers or UAPI text.
struct TunnelHealthRequest: Codable, Sendable {
    enum Action: String, Codable, Sendable {
        case read, check, tryMTU, keepMTU, restoreMTU
        case configureBackup, tryBackup, clearBackup
    }

    let profileID: UUID
    let action: Action
    var pathID: UUID?
    var trialID: UUID?
    var backup: BackupEndpoint?
}

struct TunnelHealthSnapshot: Codable, Equatable, Sendable {
    enum Status: String, Codable, Sendable {
        case waiting, offline, idle, receiving, checking, stalled, recovering, unavailable
    }
    enum Event: String, Codable, Sendable {
        case backupTrying, backupConfirmed, backupRestored, backupFailed
        case sessionStarted, sessionStopped, profileReplaced, manualPause
        case pathChanged, pathLost, pathRestored, routeUpdated, routeCoalesced
        case backendPaused, backendResumed, backendFailed, endpointFamily, routeFailed, bindFailed, bindUpdated
        case handshakeAttempt, handshakeReply, handshakeCompleted, handshakeExhausted, handshakeSendFailed
        case response, checkStarted, checkPassed, checkFailed, checkTimeout
        case rebind, refreshed, resolutionFailed, refreshFailed, recoveryConfirmed, recoveryTimeout
    }
    struct Entry: Codable, Equatable, Sendable {
        let date: Date
        let event: Event
        let transport: AutomaticProfileTransport
        var previous: AutomaticProfileTransport?
        var seconds: TimeInterval?
        var family: Family?
        var stopReason: Int?
        var automatic: Bool?
        var attempts: Int?
    }
    enum Family: String, Codable, Sendable {
        case ipv4 = "IPv4", ipv6 = "IPv6", both = "IPv4 + IPv6"
    }

    let profileID: UUID
    let mtu: UInt16
    let supportsCheck: Bool
    // Live only. The history writer persists Entry values, never device interfaces.
    var link: TunnelLink?
    var mtuTrial: MTUTrial?
    var backupState: BackupState?
    var allowsProfileDNSCheck: Bool?
    var suggestedMTU: Int?
    var resolvedFamily: Family?
    var status: Status = .waiting
    var transport: AutomaticProfileTransport = .unavailable
    var sampledAt: Date?
    var lastHandshake: Date?
    var lastReceived: Date?
    var received: UInt64 = 0
    var sent: UInt64 = 0
    var interval: TimeInterval = 0
    var attempts = 0
    var responseDelay: TimeInterval?
    var lastCheckAt: Date?
    var events = [Entry]()

    var lastCheckResult: Entry? {
        for entry in events {
            switch entry.event {
            case .checkPassed, .checkTimeout, .checkFailed: return entry
            case .checkStarted, .pathChanged, .pathLost, .pathRestored: return nil
            default: continue
            }
        }
        return nil
    }

    mutating func add(_ entry: Entry) {
        events.insert(entry, at: 0)
        events = Array(events.prefix(12))
    }
}

/// One instance per successful profile activation. Durations use monotonic time, never peer timestamps.
struct TunnelHealthMonitor: Sendable {
    enum Action: Equatable { case handshake, rebind, refreshEndpoint }
    private enum Check { case manual, automatic }

    static let checkTimeout: TimeInterval = 15
    private static let retryDelay: TimeInterval = 60
    static let maximumSampleGap: TimeInterval = 15
    // WireGuard initiation retry lifetime with scheduling margin, and the initiation packet size.
    private static let retryWindow: TimeInterval = 110
    private static let handshakeSize: UInt64 = 148
    private static let minimumDemand: UInt64 = 64 // Exclude an isolated 32-byte keepalive.
    var exhaustedPrimaryRecovery: Bool {
        outageAttempts >= 2 && snapshot.status == .stalled && recoveryStart == nil && firstSend != nil
    }
    private var previous = [String: WireRouteActivityPeerCounters]()
    private var previousTime: TimeInterval?
    private var pathStart: TimeInterval?
    private var lastNetwork: AutomaticProfileTransport?
    private var offlineStart: TimeInterval?
    private var endpointFamily: TunnelHealthSnapshot.Family?
    private var pending = [TunnelHealthSnapshot.Entry]()
    private var firstSend: TimeInterval?
    private var unansweredSamples = 0
    private var check: Check?
    private var checkStart: TimeInterval?
    private var lastCheck: TimeInterval?
    private var manualRetryUntil: TimeInterval?
    private var handshakeFloor: Date?
    private var recoveryStart: TimeInterval?
    private var lastAttempt: TimeInterval?
    private var outageAttempts = 0
    private(set) var snapshot: TunnelHealthSnapshot

    init(profileID: UUID, mtu: UInt16, supportsCheck: Bool) {
        snapshot = TunnelHealthSnapshot(profileID: profileID, mtu: mtu, supportsCheck: supportsCheck)
    }

    // Only the allowlisted Entry fields can reach disk. Routine route and backend
    // details belong in history, so they cannot evict a peer check from the live UI.
    mutating func record(_ event: TunnelHealthSnapshot.Event, at date: Date, live: Bool = false,
                         previous: AutomaticProfileTransport? = nil, seconds: TimeInterval? = nil,
                         family: TunnelHealthSnapshot.Family? = nil, stopReason: Int? = nil,
                         automatic: Bool? = nil, attempts: Int? = nil) {
        let entry = TunnelHealthSnapshot.Entry(date: date, event: event, transport: snapshot.transport,
                                               previous: previous, seconds: seconds, family: family,
                                               stopReason: stopReason, automatic: automatic, attempts: attempts)
        if live { snapshot.add(entry) }
        if pending.count == 128 { pending.removeFirst() }
        pending.append(entry)
    }

    mutating func drainHistory() -> [TunnelHealthSnapshot.Entry] {
        defer { pending.removeAll(keepingCapacity: true) }
        return pending
    }

    mutating func resolved(_ family: TunnelHealthSnapshot.Family, at date: Date) {
        snapshot.resolvedFamily = family
        guard endpointFamily != family else { return }
        endpointFamily = family
        record(.endpointFamily, at: date, family: family)
    }

    mutating func changePath(to transport: AutomaticProfileTransport, now: TimeInterval, date: Date,
                             baseline: [WireRouteActivityPeerCounters] = []) {
        guard transport != snapshot.transport || (lastNetwork == nil && offlineStart == nil) else { return }
        resetEvidence()
        outageAttempts = 0
        if transport != .unavailable, !baseline.isEmpty {
            previous = Dictionary(baseline.map { ($0.peerIdentifier, $0) }) { first, _ in first }
            previousTime = now
            snapshot.lastHandshake = baseline.compactMap(\.lastHandshake).max()
        }
        pathStart = transport == .unavailable ? nil : now
        snapshot.transport = transport
        if transport == .unavailable { snapshot.resolvedFamily = nil }
        snapshot.status = transport == .unavailable ? .offline : .waiting
        snapshot.lastReceived = nil
        snapshot.responseDelay = nil
        if transport == .unavailable {
            offlineStart = now
            record(.pathLost, at: date, live: true, previous: lastNetwork)
        } else {
            let gap = offlineStart.map { max(0, now - $0) }
            record(gap == nil ? .pathChanged : .pathRestored, at: date, live: true,
                   previous: lastNetwork, seconds: gap)
            lastNetwork = transport
            offlineStart = nil
        }
    }

    mutating func unavailable() {
        resetEvidence()
        snapshot.status = snapshot.transport == .unavailable ? .offline : .unavailable
    }

    private mutating func resetEvidence() {
        previous.removeAll()
        previousTime = nil
        firstSend = nil
        unansweredSamples = 0
        check = nil
        checkStart = nil
        recoveryStart = nil
        snapshot.received = 0
        snapshot.sent = 0
        snapshot.interval = 0
        snapshot.sampledAt = nil
        snapshot.lastHandshake = nil
        snapshot.lastReceived = nil
    }

    mutating func requestCheck(now: TimeInterval, date: Date, currentHandshake: Date?) -> Action? {
        guard snapshot.supportsCheck, snapshot.transport != .unavailable,
              previous.count == 1, let previousTime, now - previousTime <= Self.maximumSampleGap,
              check == nil, recoveryStart == nil,
              lastCheck.map({ now - $0 >= Self.checkTimeout }) ?? true else { return nil }
        // A diagnostic can cause the backend to retry its own handshake. Do not count
        // those initiation packets alone as demand for automatic repair.
        manualRetryUntil = now + Self.retryWindow
        handshakeFloor = currentHandshake
        return startCheck(.manual, now: now, date: date)
    }

    private mutating func startCheck(_ kind: Check, now: TimeInterval, date: Date) -> Action {
        if kind == .automatic { handshakeFloor = snapshot.lastHandshake }
        check = kind
        lastCheck = now
        snapshot.lastCheckAt = date
        checkStart = now
        snapshot.status = .checking
        record(.checkStarted, at: date, live: true, automatic: kind == .automatic)
        return .handshake
    }

    mutating func handshakeFailed(at date: Date) {
        guard check != nil else { return }
        record(.checkFailed, at: date, live: true, automatic: check == .automatic)
        // A send error is still subject to the grace period before any automatic repair.
    }

    func stillAwaitingBackup(from peer: WireRouteActivityPeerCounters) -> Bool {
        guard exhaustedPrimaryRecovery, let baseline = previous[peer.peerIdentifier] else { return false }
        return baseline.receivedBytes == peer.receivedBytes && baseline.lastHandshake == peer.lastHandshake
    }

    func stillAwaitingResponse(from peer: WireRouteActivityPeerCounters) -> Bool {
        guard snapshot.status == .recovering, let baseline = previous[peer.peerIdentifier] else { return false }
        return baseline.receivedBytes == peer.receivedBytes && baseline.lastHandshake == peer.lastHandshake
            && baseline.sentBytes <= peer.sentBytes
    }

    mutating func endpointResult(_ event: TunnelHealthSnapshot.Event, at date: Date) {
        record(event, at: date, live: true)
    }

    mutating func sample(_ peers: [WireRouteActivityPeerCounters], now: TimeInterval,
                         date: Date, recoveryEnabled: Bool) -> Action? {
        guard snapshot.transport != .unavailable else { return nil }
        let current = Dictionary(peers.map { ($0.peerIdentifier, $0) }) { first, _ in first }
        guard !current.isEmpty, current.count == peers.count, !snapshot.supportsCheck || peers.count == 1 else {
            unavailable()
            return nil
        }
        let elapsed = now - (previousTime ?? now)
        guard previousTime == nil || elapsed > 0 else { return nil }
        defer {
            previous = current
            previousTime = now
            snapshot.sampledAt = date
            snapshot.lastHandshake = peers.compactMap(\.lastHandshake).max()
        }

        // A changing peer set, counter rollback or sleep gap starts a fresh observation window.
        guard previousTime != nil, elapsed <= Self.maximumSampleGap, previous.count == current.count,
              peers.allSatisfy({ peer in
                  guard let old = previous[peer.peerIdentifier] else { return false }
                  return old.receivedBytes <= peer.receivedBytes && old.sentBytes <= peer.sentBytes
              }) else {
            resetEvidence()
            snapshot.status = .waiting
            return nil
        }
        var received: UInt64 = 0
        var sent: UInt64 = 0
        var newHandshake = false
        for peer in peers {
            guard let old = previous[peer.peerIdentifier] else { continue }
            received = Self.sum(received, peer.receivedBytes - old.receivedBytes)
            sent = Self.sum(sent, peer.sentBytes - old.sentBytes)
            if let handshake = peer.lastHandshake, handshake > (old.lastHandshake ?? .distantPast) {
                newHandshake = true
                record(.handshakeCompleted, at: handshake)
            }
        }
        snapshot.received = received
        snapshot.sent = sent
        snapshot.interval = elapsed

        if received > 0 || newHandshake {
            if newHandshake { manualRetryUntil = nil }
            if let pathStart {
                snapshot.responseDelay = max(0, now - pathStart)
                record(.response, at: date, live: true, seconds: snapshot.responseDelay)
                self.pathStart = nil
            }
            snapshot.lastReceived = date
            if recoveryStart != nil || outageAttempts > 0 {
                record(.recoveryConfirmed, at: date, live: true, attempts: snapshot.attempts)
            }
            firstSend = nil
            unansweredSamples = 0
            recoveryStart = nil
            outageAttempts = 0
            if newHandshake, check != nil,
               let latest = peers.compactMap(\.lastHandshake).max(), latest > (handshakeFloor ?? .distantPast) {
                record(.checkPassed, at: date, live: true, seconds: checkStart.map { max(0, now - $0) },
                       automatic: check == .automatic)
                check = nil
                checkStart = nil
            } else if check == .automatic {
                // Incoming traffic rules out a stall even if the handshake has not advanced.
                check = nil
                checkStart = nil
            }
        }

        if check == .automatic && !recoveryEnabled {
            self.check = nil
            checkStart = nil
            firstSend = nil
            unansweredSamples = 0
        }
        if let checkStart, let check {
            guard now - checkStart >= Self.checkTimeout else {
                snapshot.status = .checking
                return nil
            }
            self.check = nil
            self.checkStart = nil
            record(.checkTimeout, at: date, live: true, seconds: now - checkStart, automatic: check == .automatic)
            if check == .automatic, recoveryEnabled, firstSend != nil {
                return recover(now: now, date: date)
            }
            // A user-initiated diagnostic must never initiate recovery by itself.
            firstSend = nil
            unansweredSamples = 0
            snapshot.status = received > 0 ? .receiving : .idle
            return nil
        }
        if let recoveryStart {
            guard now - recoveryStart >= Self.checkTimeout else { return nil }
            self.recoveryStart = nil
            record(.recoveryTimeout, at: date, live: true, attempts: snapshot.attempts)
        }
        if received > 0 || newHandshake {
            snapshot.status = .receiving
            return nil
        }
        if let manualRetryUntil, now < manualRetryUntil, sent <= 2 * Self.handshakeSize {
            // Up to two 148-byte WireGuard initiations can land in one sample.
            firstSend = nil
            unansweredSamples = 0
            snapshot.status = .idle
            return nil
        }
        if sent > Self.minimumDemand {
            firstSend = firstSend ?? now
            unansweredSamples += 1
        } else {
            firstSend = nil
            unansweredSamples = 0
        }
        guard let firstSend, unansweredSamples >= 3, now - firstSend >= 15 else {
            snapshot.status = outageAttempts > 0 ? .stalled : .idle
            return nil
        }
        snapshot.status = .stalled
        guard snapshot.supportsCheck, recoveryEnabled, outageAttempts < 2,
              lastAttempt.map({ now - $0 >= Self.retryDelay }) ?? true,
              lastCheck.map({ now - $0 >= Self.checkTimeout }) ?? true else { return nil }
        return startCheck(.automatic, now: now, date: date)
    }

    private mutating func recover(now: TimeInterval, date: Date) -> Action {
        recoveryStart = now
        lastAttempt = now
        outageAttempts += 1
        snapshot.attempts += 1
        snapshot.status = .recovering
        record(.rebind, at: date, live: true, attempts: snapshot.attempts)
        return outageAttempts == 1 ? .rebind : .refreshEndpoint
    }

    private static func sum(_ lhs: UInt64, _ rhs: UInt64) -> UInt64 {
        let (value, overflow) = lhs.addingReportingOverflow(rhs)
        return overflow ? .max : value
    }
}

enum TunnelHealthPreference {
    static func enabled(in defaults: UserDefaults, for profileID: UUID) -> Bool {
        defaults.object(forKey: key(profileID)) as? Bool ?? true
    }

    static func set(_ enabled: Bool, in defaults: UserDefaults, for profileID: UUID) {
        defaults.set(enabled, forKey: key(profileID))
    }

    private static func key(_ profileID: UUID) -> String {
        "WireRoute.TunnelHealth.Recovery.\(profileID.uuidString)"
    }
}
