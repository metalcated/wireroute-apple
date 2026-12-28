// SPDX-License-Identifier: MIT

import SwiftUI

@MainActor
struct PacketSizeView: View {
    let tunnel: TunnelContainer
    let profileID: UUID
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var scene
    @State private var target = ""
    @State private var snapshot: TunnelHealthSnapshot?
    @State private var results: [PacketSizeTest.Result] = []
    @State private var run: UUID?
    @State private var request: UUID?
    @State private var interrupted = false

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
                        .autocorrectionDisabled().textInputAutocapitalization(.never)
                        .keyboardType(.asciiCapable).disabled(run != nil)
                        .onChange(of: target) { results = []; interrupted = false }
                    if !address.isEmpty && PacketSizeTest.family(of: address, routes: routes) == nil {
                        Text(tr("packetInvalid")).font(.footnote).foregroundStyle(.secondary)
                    }
                    if run == nil {
                        Button { results = []; interrupted = false; run = UUID() } label: {
                            Label(tr("packetStart"), systemImage: "waveform.path")
                        }.disabled(!usable)
                    } else {
                        Button { run = nil } label: {
                            HStack { ProgressView(); Text(tr("packetStop")) }
                        }
                    }
                } header: { Text(tr("packetEcho")) } footer: { Text(tr("packetPrivacy")) }

                if interrupted { Text(tr("packetChanged")).foregroundStyle(.secondary) }
                if !results.isEmpty {
                    Section {
                        ForEach(results, id: \.size) { item in
                            LabeledContent("\(item.size) B", value: description(item.outcome))
                                .monospacedDigit()
                        }
                    } header: { Text(tr("packetResults")) } footer: { Text(tr("packetInterpret")) }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: WireRouteAppearance.background))
            .navigationTitle(tr("packetTitle")).navigationBarTitleDisplayMode(.inline)
            .toolbar { Button(tr("activityDone")) { dismiss() } }
            .task(id: scene) {
                guard scene == .active else { invalidate(); return }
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
                for size in PacketSizeTest.sizes(mtu: link.activeMTU ?? Int(snapshot.mtu)) {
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
            .onDisappear { invalidate() }
        }
    }

    private func refresh() {
        guard tunnel.activityProfileIdentifier == profileID, tunnel.status == .active else { invalidate(); return }
        let token = UUID()
        request = token
        tunnel.readTunnelHealth(.read) { value in
            guard request == token else { return }
            request = nil
            if value?.link != snapshot?.link { invalidate() }
            snapshot = value
        }
    }

    private func invalidate() {
        if run != nil || !results.isEmpty { interrupted = true }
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
