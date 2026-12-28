// SPDX-License-Identifier: MIT

import SwiftUI
import NetworkExtension

@main
struct WireRouteTV: App {
    var body: some Scene { WindowGroup { TVDashboard() } }
}

private struct TVDashboard: View {
    @StateObject private var store = TVStore()
    @State private var receiving = false
    @State private var adding = false
    @State private var removing = false
    @Environment(\.scenePhase) private var phase

    private var statusLabel: String {
        switch store.status {
        case .connecting: "Connecting"
        case .connected: "Connected"
        case .reasserting: "Reconnecting"
        case .disconnecting: "Disconnecting"
        default: "Disconnected"
        }
    }

    var body: some View {
        ZStack {
            LinearGradient(colors: [Color(red: 0.05, green: 0.10, blue: 0.17),
                                    Color(red: 0.08, green: 0.16, blue: 0.26)],
                           startPoint: .topLeading, endPoint: .bottomTrailing).ignoresSafeArea()
            VStack(alignment: .leading, spacing: 50) {
                HStack(spacing: 18) {
                    if let brand = UIImage(named: "WireRouteBrand.pdf") {
                        Image(uiImage: brand).resizable().scaledToFit().frame(width: 68, height: 68)
                    } else {
                        Image(systemName: "point.3.connected.trianglepath.dotted").foregroundStyle(.cyan)
                    }
                    Text("WireRoute").font(.title2.bold())
                    Spacer()
                    Label(statusLabel, systemImage: store.status == .connected ? "lock.fill" : "lock.open")
                        .font(.headline).foregroundStyle(store.status == .connected ? .mint : .secondary)
                }
                if let current = store.current {
                    HStack(alignment: .top, spacing: 80) {
                        VStack(alignment: .leading, spacing: 24) {
                            Text("Profiles").font(.headline).foregroundStyle(.secondary)
                            ScrollView {
                                VStack(spacing: 22) {
                                    ForEach(store.managers, id: \.self) { manager in
                                        Button {
                                            store.selected = store.id(manager)
                                            store.update()
                                        } label: {
                                            HStack {
                                                Text(manager.localizedDescription ?? "VPN").lineLimit(1)
                                                Spacer()
                                                if manager == current { Image(systemName: "checkmark") }
                                            }.frame(width: 430)
                                        }.disabled(!store.idle || store.busy)
                                    }
                                    receiveButton
                                    Button { adding = true } label: { Label("Add profile", systemImage: "plus") }
                                        .disabled(!store.idle || store.busy)
                                }.padding(35)
                            }
                        }.frame(width: 590)
                        VStack(alignment: .leading, spacing: 36) {
                            Text(current.localizedDescription ?? "VPN").font(.title.bold()).lineLimit(1)
                            HStack(spacing: 40) {
                                Button(store.idle ? "Connect" : "Disconnect") { Task { await store.toggle() } }
                                    .disabled(store.busy || store.status == .disconnecting)
                                Button(store.mode == .full ? "Full tunnel" : "Split tunnel") {
                                    Task { await store.switchMode() }
                                }.disabled(!store.canSwitch)
                            }
                            if let stats = store.statistics {
                                HStack(spacing: 48) {
                                    Label(bytes(stats.received), systemImage: "arrow.down.circle")
                                    Label(bytes(stats.sent), systemImage: "arrow.up.circle")
                                }.font(.title3.monospacedDigit())
                                if let date = stats.handshake {
                                    Text("Last handshake \(date, style: .relative) ago")
                                } else { Text("Waiting for a handshake") }
                            } else if store.idle {
                                Text(store.canSwitch ? "Select the routing button to switch between full and split tunneling." :
                                        "This profile has no saved split routes.")
                                    .foregroundStyle(.secondary).font(.callout)
                                if let key = store.clientPublicKey {
                                    VStack(alignment: .leading, spacing: 6) {
                                        Text("Apple TV public key").foregroundStyle(.secondary)
                                        Text(key).font(.caption.monospaced()).lineLimit(1).minimumScaleFactor(0.72)
                                    }.font(.caption)
                                }
                                Button("Remove profile", role: .destructive) { removing = true }.disabled(store.busy)
                            }
                        }.frame(maxWidth: .infinity, alignment: .leading).padding(56)
                            .background(.white.opacity(0.06), in: RoundedRectangle(cornerRadius: 36))
                    }
                } else {
                    Spacer()
                    VStack(spacing: 35) {
                        Image(systemName: "network.badge.shield.half.filled")
                            .font(.system(size: 108)).foregroundStyle(.cyan)
                        Text("Connect your Apple TV").font(.title.bold())
                        Text("Add a WireGuard profile to reach your private network.")
                            .foregroundStyle(.secondary)
                        HStack(spacing: 38) {
                            receiveButton
                            Button { adding = true } label: { Label("Add profile", systemImage: "plus") }
                        }.padding(.top, 16)
                        #if targetEnvironment(simulator)
                        Text("Simulator · Profile validation only").font(.caption).foregroundStyle(.secondary)
                        #endif
                    }.frame(maxWidth: .infinity)
                    Spacer()
                }
                if let message = store.message {
                    HStack {
                        Text(message).font(.callout)
                        Spacer()
                        Button("Retry") { Task { store.message = nil; await store.reload() } }
                    }
                }
            }.padding(50)
        }
        .preferredColorScheme(.dark)
        .sheet(isPresented: $receiving) { TVReceiveView(store: store) }
        .sheet(isPresented: $adding) { TVImport(store: store) }
        .confirmationDialog("Remove this profile and its keys from Apple TV?", isPresented: $removing) {
            Button("Remove", role: .destructive) { Task { await store.remove() } }
            Button("Cancel", role: .cancel) {}
        }
        .task(id: phase) {
            guard phase == .active else { return }
            await store.reload()
            while !Task.isCancelled {
                store.refreshStatistics()
                try? await Task.sleep(for: .seconds(3))
            }
        }
        .onReceive(NotificationCenter.default.publisher(for: .NEVPNStatusDidChange)) { _ in store.update() }
    }

    private var receiveButton: some View {
        Button { receiving = true } label: { Label("From iPhone", systemImage: "iphone.and.arrow.forward") }
            .disabled(!store.idle || store.busy)
    }

    private func bytes(_ value: UInt64) -> String {
        Int64(clamping: value).formatted(.byteCount(style: .binary, spellsOutZero: false))
    }
}

private struct TVImport: View {
    @ObservedObject var store: TVStore
    @Environment(\.dismiss) private var dismiss
    @State private var name = ""
    @State private var text = ""
    private var saveTitle: String {
        #if targetEnvironment(simulator)
        "Validate profile"
        #else
        "Save profile"
        #endif
    }

    var body: some View {
        VStack(alignment: .leading, spacing: 35) {
            Text("Add profile").font(.title.bold())
            Text("Use the Apple TV keyboard on your iPhone to enter a single-peer WireGuard configuration. For one line, use a Base64 encoding of the complete file.")
                .font(.callout).foregroundStyle(.secondary)
            TextField("Profile name", text: $name)
            SecureField("WireGuard configuration", text: $text)
                .privacySensitive().autocorrectionDisabled()
            if let message = store.message { Text(message).font(.callout).foregroundStyle(.orange) }
            HStack(spacing: 32) {
                Button(saveTitle) {
                    Task {
                        if await store.add(name: name, text: text) { text = ""; dismiss() }
                    }
                }.disabled(name.isEmpty || text.isEmpty || store.busy)
                Button("Cancel") { text = ""; dismiss() }.disabled(store.busy)
            }
        }.padding(70).frame(maxWidth: 1250)
            .onDisappear { text = ""; store.message = nil }
    }
}
