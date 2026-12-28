// SPDX-License-Identifier: MIT

import SwiftUI

@MainActor
struct PacketSizeView: View {
    let tunnel: TunnelContainer
    let profileID: UUID
    var onClose: (() -> Void)?
    @Environment(\.dismiss) private var dismiss
    @State private var foreground = false
    @State private var target = ""
    @State private var snapshot: TunnelHealthSnapshot?
    @State private var results: [PacketSizeTest.Result] = []
    @State private var run: UUID?
    @State private var request: UUID?
    @State private var interrupted = false
    @State private var latency = false
    @State private var transaction: UUID?
    @State private var trialFailed = false
    @State private var dnsRun: UUID?
    @State private var dnsResult: String?

    private var dnsServers: [String] {
        guard snapshot?.allowsProfileDNSCheck == true, tunnel.dnsProtectionPolicy.mode == .profile else { return [] }
        return tunnel.tunnelConfiguration?.interface.dns.map(\.stringRepresentation).filter {
            PacketSizeTest.family(of: $0, routes: routes) != nil
        } ?? []
    }

    private var baselinePassed: Bool {
        guard let current = snapshot?.link?.activeMTU, !latency, run == nil else { return false }
        return results.contains { if case .reply = $0.outcome { return $0.size == current }; return false }
    }

    private var routes: [RoutePrefix] {
        (tunnel.tunnelConfiguration?.peers ?? []).flatMap(\.allowedIPs)
            .compactMap { try? RoutePrefix($0.stringRepresentation) }
    }

    private var address: String { target.trimmingCharacters(in: .whitespacesAndNewlines) }

    private var usable: Bool {
        guard let snapshot, snapshot.link != nil, snapshot.transport != .unavailable else { return false }
        return tunnel.status == .active && tunnel.activityProfileIdentifier == profileID
            && PacketSizeTest.family(of: address, routes: routes) != nil
    }

    var body: some View {
        NavigationStack {
            List {
                Section {
                    let configured = tunnel.tunnelConfiguration?.interface.mtu ?? 0
                    LabeledContent(tr("packetProfile"), value: configured > 0 ? String(configured) : tr("tunnelEditPlaceholderTextAutomatic"))
                    if let snapshot {
                        LabeledContent(tr("packetApplied"), value: String(snapshot.link?.activeMTU ?? Int(snapshot.mtu)))
                        if let mtu = snapshot.link?.networkMTU {
                            LabeledContent(tr("packetNetworkMTU"), value: String(mtu))
                        }
                        if let family = snapshot.resolvedFamily {
                            LabeledContent(tr("packetFamily"), value: family.rawValue)
                        }
                        if let overhead = PacketSizeTest.overhead(snapshot.resolvedFamily) {
                            LabeledContent(tr("packetOverhead"), value: "\(overhead) B")
                        }
                    } else {
                        Label(tr(tunnel.status == .active ? "healthStatus.unavailable" : "healthStatus.inactive"),
                              systemImage: "network.slash").foregroundStyle(.secondary)
                    }
                } footer: { Text(tr("packetLimits")) }

                Section {
                    TextField(tr("packetDestination"), text: $target)
                        .autocorrectionDisabled()
                        #if os(iOS)
                        .textInputAutocapitalization(.never).keyboardType(.asciiCapable)
                        #endif
                        .disabled(run != nil || transaction != nil)
                        .onChange(of: target) { results = []; interrupted = false }
                    if !address.isEmpty && PacketSizeTest.family(of: address, routes: routes) == nil {
                        Text(tr("packetInvalid")).font(.footnote).foregroundStyle(.secondary)
                    }
                    if run == nil {
                        Button { start(latency: false) } label: {
                            Label(tr("packetStart"), systemImage: "waveform.path")
                        }.disabled(!usable || transaction != nil || dnsRun != nil)
                        Button { start(latency: true) } label: {
                            Label(tr("packetLatency"), systemImage: "timer")
                        }.disabled(!usable || transaction != nil || dnsRun != nil)
                    } else {
                        Button { run = nil } label: {
                            HStack { ProgressView(); Text(tr("packetStop")) }
                        }
                    }
                } header: { Text(tr("packetEcho")) } footer: { Text(tr("packetPrivacy") + " " + tr("packetLatencyInfo")) }

                Section {
                    if let server = dnsServers.first {
                        LabeledContent(tr("packetDNSServer"), value: server)
                        Button { dnsResult = nil; dnsRun = UUID() } label: {
                            Label(tr("packetDNSCheck"), systemImage: "network")
                        }.disabled(dnsRun != nil || run != nil || transaction != nil)
                        if let dnsResult { Text(dnsResult).monospacedDigit() }
                    } else {
                        Text(tr("packetDNSNone")).foregroundStyle(.secondary)
                    }
                } footer: { Text(tr("packetDNSInfo")) }

                if interrupted { Text(tr("packetChanged")).foregroundStyle(.secondary) }
                if !results.isEmpty {
                    Section {
                        ForEach(rows.indices, id: \.self) { i in
                            LabeledContent(rows[i].0, value: rows[i].1).monospacedDigit()
                        }
                        if run == nil {
                            ShareLink(item: report) { Label(tr("packetReport"), systemImage: "square.and.arrow.up") }
                        }
                    } header: { Text(tr(latency ? "packetLatency" : "packetResults")) }
                      footer: { Text(tr(latency ? "packetLatencyInfo" : "packetInterpret")) }
                }
                if transaction != nil || snapshot?.suggestedMTU != nil || snapshot?.mtuTrial != nil || trialFailed {
                    Section {
                        if transaction != nil {
                            HStack { ProgressView(); Text(tr("packetTrialBusy")) }
                        } else if let trial = snapshot?.mtuTrial {
                            Text(tr(trial.phase == .active ? "packetTrialActive" : "packetTrialRetry"))
                            Button(tr("packetTrialRestore")) { requestChange(.restoreMTU, id: trial.id, path: trial.pathID) }
                                .disabled(run != nil || dnsRun != nil)
                        } else if let size = snapshot?.suggestedMTU, let path = snapshot?.link?.id {
                            Button(String(format: tr("packetTrialStart"), size)) {
                                requestChange(.tryMTU, id: UUID(), path: path)
                            }.disabled(!usable || !baselinePassed || dnsRun != nil)
                        }
                        if trialFailed { Text(tr("packetTrialFailed")).foregroundStyle(.secondary) }
                    } footer: { Text(tr("packetTrialHelp")) }
                }
            }
            .scrollContentBackground(.hidden)
            #if os(iOS)
            .background(Color(uiColor: WireRouteAppearance.background))
            .navigationTitle(tr("packetTitle")).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(tr("activityDone")) { dismiss() } }
            .onAppear { foreground = UIApplication.shared.applicationState == .active }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.didActivateNotification)) { _ in
                foreground = true
            }
            .onReceive(NotificationCenter.default.publisher(for: UIScene.willDeactivateNotification)) { _ in
                foreground = false
                invalidate()
            }
            #else
            .listStyle(.inset)
            .navigationTitle(tr("packetTitle"))
            .safeAreaInset(edge: .bottom) {
                HStack {
                    Spacer()
                    Button(tr("activityDone")) { onClose?() }.keyboardShortcut(.defaultAction)
                }.padding()
            }
            .onAppear { foreground = true }
            #endif
            .task(id: foreground) {
                guard foreground else { invalidate(); return }
                while !Task.isCancelled {
                    refresh()
                    try? await Task.sleep(for: .seconds(2))
                }
            }
            .task(id: run) {
                guard let id = run, let snapshot, let link = snapshot.link, usable else { return }
                defer { if run == id { run = nil } }
                let destination = address
                let allowed = routes
                let sizes = latency ? Array(repeating: 64, count: 10) : PacketSizeTest.sizes(mtu: link.activeMTU ?? Int(snapshot.mtu))
                for size in sizes {
                    guard run == id, !Task.isCancelled, self.snapshot?.link == link, usable else { return }
                    let outcome = await Task.detached(priority: .utility) {
                        PacketSizeTest.probe(address: destination, routes: allowed, link: link, size: size)
                    }.value
                    guard run == id, !Task.isCancelled, self.snapshot?.link == link, usable else { return }
                    results.append(.init(size: size, outcome: outcome))
                    try? await Task.sleep(for: .milliseconds(100))
                }
                refresh()
            }
            .task(id: dnsRun) {
                guard let id = dnsRun else { return }
                defer { if dnsRun == id { dnsRun = nil } }
                let servers = dnsServers
                guard let first = servers.first, let link = snapshot?.link, tunnel.status == .active,
                      tunnel.activityProfileIdentifier == profileID, foreground else { return }
                let allowed = routes
                let response = await Task.detached(priority: .utility) {
                    RoutedDNSCheck.test(address: first, allowedServers: servers, routes: allowed, link: link)
                }.value
                guard dnsRun == id, !Task.isCancelled, link == snapshot?.link, first == dnsServers.first,
                      tunnel.status == .active, tunnel.activityProfileIdentifier == profileID else { return }
                switch response {
                case .unavailable: dnsResult = tr("packetUnavailable")
                case .timeout: dnsResult = tr("packetNoReply")
                case .reply(let code, let ms):
                    dnsResult = "RCODE \(code) · " + description(.reply(milliseconds: ms))
                }
            }
            .task(id: transaction) {
                guard let token = transaction else { return }
                do { try await Task.sleep(for: .seconds(18)) } catch { return }
                if transaction == token { invalidate(); trialFailed = true }
            }
            .onDisappear { foreground = false; invalidate() }
        }
    }

    private var rows: [(String, String)] {
        if !latency { return results.map { ("\($0.size) B", description($0.outcome)) } }
        let summary = PacketSizeTest.Quality(results.map(\.outcome))
        var values = [(tr("packetReplyCount"), "\(summary.replies.count)/\(results.count)"),
                      (tr("packetMissed"), String(summary.noReplies)),
                      (tr("packetErrors"), String(summary.errors))]
        if let average = summary.average { values.append((tr("packetAverage"), description(.reply(milliseconds: average)))) }
        if let jitter = summary.jitter { values.append((tr("packetJitter"), description(.reply(milliseconds: jitter)))) }
        return values
    }

    private var report: String {
        let title = tr(latency ? "packetLatency" : "packetResults")
        return (["WireRoute · \(title)"] + rows.map { "\($0.0)  \($0.1)" }).joined(separator: "\n")
    }

    private func start(latency: Bool) {
        self.latency = latency
        results = []
        interrupted = false
        trialFailed = false
        run = UUID()
    }

    private func requestChange(_ action: TunnelHealthRequest.Action, id: UUID, path: UUID) {
        guard tunnel.activityProfileIdentifier == profileID, tunnel.status == .active else { invalidate(); return }
        transaction = id
        trialFailed = false
        results = []
        dnsResult = nil
        request = nil
        tunnel.readTunnelHealth(action, pathID: path, trialID: id) { value in
            guard transaction == id else { return }
            snapshot = value
            guard action == .tryMTU, let trial = value?.mtuTrial, trial.id == id,
                  trial.phase == .verifying, let link = value?.link, link.id == path,
                  link.activeMTU == trial.size, usable else {
                transaction = nil
                switch action {
                case .keepMTU: trialFailed = value?.mtuTrial?.id != id || value?.mtuTrial?.phase != .active
                case .restoreMTU: trialFailed = trialFailed || value == nil || value?.mtuTrial != nil
                default: trialFailed = true
                }
                return
            }
            let destination = address
            let allowed = routes
            Task {
                // Give iOS time to finish rebinding the sockets after applying settings.
                try? await Task.sleep(for: .milliseconds(700))
                var responses: [PacketSizeTest.Outcome] = []
                for _ in 0..<3 {
                    guard transaction == id, usable else { return }
                    let outcome = await Task.detached(priority: .utility) {
                        PacketSizeTest.probe(address: destination, routes: allowed, link: link, size: trial.size)
                    }.value
                    responses.append(outcome)
                    if case .reply = outcome { try? await Task.sleep(for: .milliseconds(200)) } else { break }
                }
                guard transaction == id else { return }
                let verified = PacketSizeTest.verified(responses)
                requestChange(verified ? .keepMTU : .restoreMTU, id: id, path: path)
                if !verified { trialFailed = true }
            }
        }
    }

    private func refresh() {
        guard transaction == nil else { return }
        guard tunnel.activityProfileIdentifier == profileID, tunnel.status == .active else { invalidate(); return }
        let token = UUID()
        request = token
        tunnel.readTunnelHealth(.read) { value in
            guard request == token else { return }
            request = nil
            if value?.link != snapshot?.link || value?.backupState != snapshot?.backupState { invalidate() }
            snapshot = value
        }
    }

    private func invalidate() {
        if run != nil || !results.isEmpty { interrupted = true }
        dnsResult = nil
        dnsRun = nil
        transaction = nil
        run = nil
        results = []
        snapshot = nil
        request = nil
    }

    private func description(_ outcome: PacketSizeTest.Outcome) -> String {
        switch outcome {
        case .reply(let ms): ms.formatted(.number.precision(.fractionLength(1))) + " ms"
        case .tooLarge: tr("packetTooLarge")
        case .noReply: tr("packetNoReply")
        case .unavailable: tr("packetUnavailable")
        }
    }
}
