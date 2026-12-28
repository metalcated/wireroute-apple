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
    @State private var showingHistory = false
    @State private var showingBackup = false
    @State private var showingPacketSize = false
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
                    LabeledContent(tr("healthNetwork"), value: HealthEventText.transport(snapshot.transport))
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

            Section {
                Button { showingPacketSize = true } label: {
                    Label(tr("packetTitle"), systemImage: "ruler")
                }
                if supportsCheck {
                    Button { showingBackup = true } label: {
                        Label(tr("backupTitle"), systemImage: "arrow.triangle.swap")
                    }
                    .disabled(snapshot?.link == nil)
                }
                Button { showingHistory = true } label: {
                    Label(tr("healthHistory"), systemImage: "clock.arrow.circlepath")
                }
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
                            Text(HealthEventText.title(entry))
                            Text("\(entry.date.formatted(date: .omitted, time: .standard)) · \(HealthEventText.details(entry))")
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
        .sheet(isPresented: $showingPacketSize) {
            PacketSizeView(tunnel: tunnel, profileID: profileID)
        }
        .sheet(isPresented: $showingBackup) {
            BackupEndpointView(tunnel: tunnel, profileID: profileID, snapshot: snapshot)
        }
        .sheet(isPresented: $showingHistory) {
            TunnelHistoryView(profile: profileID)
        }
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
        return snapshot.map { "\(automatic) (\($0.link?.activeMTU ?? Int($0.mtu)))" } ?? automatic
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

private enum HealthEventText {
    static func transport(_ value: AutomaticProfileTransport) -> String {
        switch value {
        case .wiFi: tr("tunnelOnDemandWiFi")
        case .cellular: tr("tunnelOnDemandCellular")
        case .ethernet: tr("tunnelOnDemandEthernet")
        case .other: tr("healthOther")
        case .unavailable: tr("healthStatus.offline")
        }
    }

    static func title(_ entry: TunnelHealthSnapshot.Entry) -> String {
        if entry.event == .pathChanged && entry.previous == nil { return tr("healthFirstNetwork") }
        if entry.event == .checkStarted && entry.automatic == true { return tr("healthAutoCheck") }
        return tr("healthEvent.\(entry.event.rawValue)")
    }

    static func details(_ entry: TunnelHealthSnapshot.Entry) -> String {
        var fields = [String]()
        if let previous = entry.previous {
            fields.append("\(transport(previous)) → \(transport(entry.transport))")
        } else if entry.event != .sessionStarted {
            fields.append(transport(entry.transport))
        }
        if let family = entry.family { fields.append(family.rawValue) }
        if let seconds = entry.seconds {
            let elapsed = seconds.formatted(.number.precision(.fractionLength(0...3))) + " s"
            fields.append(entry.event == .pathRestored ? tr(format: "healthOfflineFor", elapsed) : elapsed)
        }
        if let count = entry.attempts { fields.append("\(tr("healthAttempts")) \(count)") }
        if let reason = entry.stopReason {
            let key = "healthStop.\(reason)"
            fields.append(tr(key) == key ? "iOS \(reason)" : tr(key))
        }
        return fields.joined(separator: " · ")
    }
}

@MainActor
private struct TunnelHistoryView: View {
    let profile: UUID
    @Environment(\.dismiss) private var dismiss
    @State private var rows = [TunnelDiagnostics.Row]()
    @State private var selected: Int64?
    @State private var loaded = false
    @State private var failed = false

    private var sessions: [TunnelDiagnostics.Row] {
        var seen = Set<Int64>()
        return rows.filter { seen.insert($0.session).inserted }
    }

    private var current: [TunnelDiagnostics.Row] {
        rows.filter { $0.session == selected }
    }

    private func sessionLabel(_ row: TunnelDiagnostics.Row) -> String {
        row.entry.date.formatted(date: .abbreviated, time: .standard)
    }

    private var report: String {
        let version = Bundle.main.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String ?? ""
        let build = Bundle.main.object(forInfoDictionaryKey: "CFBundleVersion") as? String ?? ""
        var lines = ["WireRoute \(version) (\(build)) · \(tr("healthTitle"))", tr("healthSampleNote")]
        for row in current.reversed() {
            let timestamp = row.entry.date.ISO8601Format(.iso8601(timeZone: .gmt, includingFractionalSeconds: true))
            let fields = [timestamp, HealthEventText.title(row.entry), HealthEventText.details(row.entry)]
            lines.append(fields.filter { !$0.isEmpty }.joined(separator: " · "))
        }
        return lines.joined(separator: "\n")
    }

    var body: some View {
        NavigationStack {
            List {
                if !loaded {
                    ProgressView()
                } else if failed {
                    Text(tr("healthHistoryFailed"))
                    Button(tr("healthRetry")) { Task { await reload() } }
                } else if rows.isEmpty {
                    Text(tr("healthNoHistory"))
                        .listRowBackground(Color(uiColor: WireRouteAppearance.card))
                } else {
                    Section {
                        Picker(tr("healthSession"), selection: $selected) {
                            ForEach(sessions) { row in
                                Text(sessionLabel(row)).tag(Optional(row.session))
                            }
                        }
                        ShareLink(item: report) {
                            Label(tr("healthShare"), systemImage: "square.and.arrow.up")
                        }
                    } footer: {
                        Text(tr("healthPrivacy") + " " + tr("healthSampleNote"))
                    }
                    .listRowBackground(Color(uiColor: WireRouteAppearance.card))

                    Section(tr("healthTimeline")) {
                        ForEach(current) { row in
                            let entry = row.entry
                            VStack(alignment: .leading, spacing: 4) {
                                Text(HealthEventText.title(entry))
                                let details = HealthEventText.details(entry)
                                if !details.isEmpty { Text(details).font(.subheadline) }
                                Text(entry.date.formatted(.dateTime.month().day().hour().minute().second()
                                    .secondFraction(.fractional(3))))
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
            .navigationTitle(tr("healthHistory"))
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .confirmationAction) {
                    Button(tr("activityDone")) { dismiss() }
                }
            }
            .refreshable { await reload() }
            .task { await reload() }
        }
        .tint(Color(uiColor: WireRouteAppearance.signalBlue))
    }

    private func reload() async {
        let profile = profile
        let result = await Task.detached(priority: .userInitiated) {
            try? WireRouteActivityStore().healthHistory(profile: profile)
        }.value
        guard !Task.isCancelled else { return }
        rows = result ?? []
        if !rows.contains(where: { $0.session == selected }) { selected = rows.first?.session }
        failed = result == nil
        loaded = true
    }
}


@MainActor
private struct BackupEndpointView: View {
    let tunnel: TunnelContainer
    let profileID: UUID
    @State var snapshot: TunnelHealthSnapshot?
    @State private var host = ""
    @State private var port = ""
    @State private var automatic = false
    @State private var pending: UUID?
    @State private var failed = false
    @Environment(\.dismiss) private var dismiss

    private var backup: BackupEndpoint? {
        guard let port = UInt16(port) else { return nil }
        let address = BackupEndpoint(host: host.trimmingCharacters(in: .whitespacesAndNewlines),
                                     port: port, automatic: automatic)
        return address.valid ? address : nil
    }

    var body: some View {
        NavigationStack {
            Form {
                Section {
                    if snapshot?.link == nil {
                        Label(tr("healthStatus.unavailable"), systemImage: "network.slash")
                    } else if let state = snapshot?.backupState {
                        LabeledContent(tr("backupTitle"), value: tr("backup.\(state.phase.rawValue)"))
                        LabeledContent(tr("backupAuto"), value: tr(state.automatic ? "backupOn" : "backupOff"))
                        if state.phase == .ready || state.phase == .failed {
                            Button(tr("backupTry")) { send(.tryBackup) }
                                .disabled(snapshot?.mtuTrial != nil || snapshot?.status == .recovering || snapshot?.status == .checking)
                        }
                        Button(tr("backupClear")) { send(.clearBackup) }
                    } else {
                        TextField(tr("packetDestination"), text: $host)
                            .textInputAutocapitalization(.never).autocorrectionDisabled().keyboardType(.asciiCapable)
                        TextField(tr("backupPort"), text: $port).keyboardType(.numberPad)
                        Toggle(tr("backupAuto"), isOn: $automatic)
                        Button(tr("backupUse")) { send(.configureBackup) }.disabled(backup == nil)
                    }
                    if failed { Text(tr("backupError")).foregroundStyle(.secondary) }
                } footer: { Text(tr("backupInfo")) }
                .disabled(pending != nil)
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: WireRouteAppearance.background))
            .navigationTitle(tr("backupTitle")).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(tr("activityDone")) { dismiss() } }
            .task {
                while !Task.isCancelled {
                    try? await Task.sleep(for: .seconds(2))
                    if !Task.isCancelled, pending == nil { send(.read) }
                }
            }
            .task(id: pending) {
                guard let token = pending else { return }
                do { try await Task.sleep(for: .seconds(6)) } catch { return }
                if pending == token { snapshot = nil; pending = nil; failed = true }
            }
        }
    }

    private func send(_ action: TunnelHealthRequest.Action) {
        guard profileID == tunnel.activityProfileIdentifier else { snapshot = nil; return }
        let token = UUID()
        pending = token
        tunnel.readTunnelHealth(action, pathID: snapshot?.link?.id,
                                backup: action == .configureBackup ? backup : nil) { value in
            guard pending == token else { return }
            pending = nil
            if action != .read {
                failed = value == nil || (action == .configureBackup && value?.backupState == nil)
                    || (action == .tryBackup && value?.backupState?.phase != .trying)
                    || (action == .clearBackup && value?.backupState != nil)
            }
            snapshot = value
        }
    }
}
