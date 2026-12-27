// SPDX-License-Identifier: MIT

import SwiftUI

@MainActor
struct TunnelHealthView: View {
    let tunnel: TunnelContainer
    private let defaults: UserDefaults?
    private let profileID: UUID
    private let supportsCheck: Bool
    private let routingMode: TunnelRouteMode
    private let configuredMTU: UInt16?
    @State private var foreground = false
    @State private var snapshot: TunnelHealthSnapshot?
    @State private var enabled: Bool
    @State private var connection: TunnelStatus
    @State private var requestID: UUID?
    @State private var requestedAt: Date?
    @State private var lastCheck: Date?
    @State private var requestFailed = false
    @State private var now = Date()

    init(tunnel: TunnelContainer) {
        self.tunnel = tunnel
        let profileID = tunnel.activityProfileIdentifier
        self.profileID = profileID
        _connection = State(initialValue: tunnel.status)
        let configuration = tunnel.tunnelConfiguration
        let peers = configuration?.peers ?? []
        configuredMTU = configuration?.interface.mtu
        routingMode = tunnel.routingMode
        supportsCheck = peers.count == 1 && peers.first?.endpoint != nil
        let defaults = FileManager.appGroupId.flatMap(UserDefaults.init(suiteName:))
        self.defaults = defaults
        _enabled = State(initialValue: defaults.map { TunnelHealthPreference.enabled(in: $0, for: profileID) } ?? false)
    }

    private var status: TunnelHealthSnapshot.Status? {
        guard connection != .inactive else { return nil }
        guard connection == .active else { return .waiting }
        guard let snapshot else { return requestFailed ? .unavailable : .waiting }
        if let date = snapshot.sampledAt, now.timeIntervalSince(date) > TunnelHealthMonitor.maximumSampleGap { return .unavailable }
        return snapshot.status
    }

    private var accent: Color {
        switch status {
        case .receiving: Color(uiColor: WireRouteAppearance.liveTeal)
        case .stalled, .recovering, .offline, .unavailable: Color(uiColor: WireRouteAppearance.warningAmber)
        default: Color(uiColor: WireRouteAppearance.signalBlue)
        }
    }

    private var canCheck: Bool {
        guard let snapshot, snapshot.supportsCheck, snapshot.sampledAt != nil,
              foreground, connection == .active, requestID == nil, status != .checking, status != .recovering,
              status != .unavailable, status != .offline else { return false }
        return (snapshot.lastCheckAt ?? lastCheck).map { now.timeIntervalSince($0) >= TunnelHealthMonitor.checkTimeout } ?? true
    }

    var body: some View {
        List {
            Section {
                VStack(alignment: .leading, spacing: 8) {
                    Text(tunnel.name).font(.subheadline).foregroundStyle(.secondary)
                    Label(tr("healthStatus.\(status?.rawValue ?? "inactive")"), systemImage: "waveform.path.ecg")
                        .font(.title3.bold()).foregroundStyle(accent)
                    Text(tr("healthHelp.\(status?.rawValue ?? "inactive")"))
                        .font(.subheadline).foregroundStyle(.secondary)
                }
                .padding(.vertical, 4)
                if let snapshot {
                    LabeledContent(tr("healthNetwork"), value: transport(snapshot.transport))
                    if let delay = snapshot.responseDelay {
                        LabeledContent(tr("healthFirstReply"), value: duration(delay))
                    }
                }
            }
            .listRowBackground(Color(uiColor: WireRouteAppearance.card))

            Section {
                Toggle(tr("healthRecovery"), isOn: $enabled)
                    .disabled(defaults == nil || !supportsCheck)
                    .onChange(of: enabled) { _, value in
                        if let defaults {
                            TunnelHealthPreference.set(value, in: defaults, for: profileID)
                        }
                    }
                Button {
                    refresh(.check)
                } label: {
                    Label(tr("healthCheck"), systemImage: "arrow.triangle.2.circlepath")
                }
                .disabled(!canCheck)
                .foregroundStyle(canCheck ? Color(uiColor: WireRouteAppearance.signalBlue) : Color.secondary)
                if let result = snapshot?.lastCheckResult {
                    Label(tr("healthEvent.\(result.event.rawValue)"),
                          systemImage: result.event == .checkPassed ? "checkmark.circle" : "exclamationmark.circle")
                        .font(.subheadline)
                        .foregroundStyle(result.event == .checkPassed ? Color(uiColor: WireRouteAppearance.liveTeal) : Color(uiColor: WireRouteAppearance.warningAmber))
                }
            } footer: {
                Text(tr(!supportsCheck ? "healthObserveOnly" : defaults == nil ? "healthNoPreferences" : "healthRecoveryHelp"))
            }
            .listRowBackground(Color(uiColor: WireRouteAppearance.card))

            Section(tr("healthDetails")) {
                LabeledContent(tr("tunnelSectionTitleRouting"),
                               value: tr(routingMode == .full ? "iosProfilesRoutingFull" : "iosProfilesRoutingSplit"))
                LabeledContent(tr("tunnelInterfaceMTU"), value: mtu)
                if let snapshot {
                    LabeledContent(tr("activityLastHandshake"), value: age(snapshot.lastHandshake))
                    LabeledContent(tr("healthReceived"), value: age(snapshot.lastReceived))
                    if snapshot.interval > 0 {
                        LabeledContent(tr("healthSample"), value: duration(snapshot.interval))
                        LabeledContent(tr("healthDownloadInterval"), value: bytes(snapshot.received))
                        LabeledContent(tr("healthUploadInterval"), value: bytes(snapshot.sent))
                    }
                    LabeledContent(tr("healthAttempts"), value: String(snapshot.attempts))
                    LabeledContent(tr("healthUpdated"), value: age(snapshot.sampledAt))
                }
            }
            .listRowBackground(Color(uiColor: WireRouteAppearance.card))

            if let snapshot, !snapshot.events.isEmpty {
                Section(tr("healthEvents")) {
                    ForEach(snapshot.events.indices, id: \.self) { index in
                        let entry = snapshot.events[index]
                        VStack(alignment: .leading, spacing: 4) {
                            Text(tr("healthEvent.\(entry.event.rawValue)"))
                            Text("\(entry.date.formatted(date: .omitted, time: .standard)) · \(transport(entry.transport))")
                                .font(.caption.monospacedDigit()).foregroundStyle(.secondary)
                        }
                        .accessibilityElement(children: .combine)
                    }
                }
                .listRowBackground(Color(uiColor: WireRouteAppearance.card))
            }
        }
        .scrollContentBackground(.hidden)
        .background(Color(uiColor: WireRouteAppearance.background))
        .tint(Color(uiColor: WireRouteAppearance.signalBlue))
        // This screen is pushed by UIKit. Its SwiftUI scenePhase can remain
        // background even while the app's single UIWindowScene is active.
        .onAppear {
            foreground = UIApplication.shared.applicationState == .active
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
            foreground = true
        }
        .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in
            pausePolling()
        }
        .task(id: foreground) {
            guard foreground else { return }
            while !Task.isCancelled {
                refresh(.read)
                do { try await Task.sleep(for: .seconds(2)) } catch { return }
            }
        }
        .onDisappear { pausePolling() }
    }

    private func pausePolling() {
        foreground = false
        requestID = nil
        snapshot = nil
        requestFailed = false
    }

    private var mtu: String {
        if let mtu = configuredMTU, mtu != 0 { return String(mtu) }
        let automatic = tr("tunnelEditPlaceholderTextAutomatic")
        return snapshot.map { "\(automatic) (\($0.mtu))" } ?? automatic
    }

    private func refresh(_ action: TunnelHealthRequest.Action) {
        now = Date()
        guard foreground else { return }
        connection = tunnel.activityProfileIdentifier == profileID ? tunnel.status : .inactive
        guard connection == .active else {
            snapshot = nil
            requestID = nil
            lastCheck = nil
            requestFailed = false
            return
        }
        if requestID != nil, let requestedAt, now.timeIntervalSince(requestedAt) < 6 { return }
        if requestID != nil {
            snapshot = nil
            requestFailed = true
        }
        if action == .check { lastCheck = now }
        let token = UUID()
        requestID = token
        requestedAt = now
        tunnel.readTunnelHealth(action) { value in
            guard requestID == token else { return }
            requestID = nil
            requestFailed = value == nil
            snapshot = value
        }
    }

    private func transport(_ value: AutomaticProfileTransport) -> String {
        switch value {
        case .wiFi: tr("tunnelOnDemandWiFi")
        case .cellular: tr("tunnelOnDemandCellular")
        case .ethernet: tr("tunnelOnDemandEthernet")
        case .other: tr("healthOther")
        case .unavailable: tr("healthStatus.offline")
        }
    }

    private func duration(_ seconds: TimeInterval) -> String {
        seconds.formatted(.number.precision(.fractionLength(1))) + " s"
    }

    private func age(_ date: Date?) -> String {
        guard let date else { return "—" }
        guard now.timeIntervalSince(date) >= 1 else { return tr("healthJustNow") }
        return RelativeDateTimeFormatter().localizedString(for: date, relativeTo: now)
    }

    private func bytes(_ value: UInt64) -> String {
        Int64(clamping: value).formatted(.byteCount(style: .binary, spellsOutZero: false))
    }
}
