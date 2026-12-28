// SPDX-License-Identifier: MIT

import AVFoundation
import NetworkExtension
import SwiftUI
import UniformTypeIdentifiers

@MainActor
struct SendToTVView: View {
    let manager: TunnelsManager
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @StateObject private var link = TVTransferLink()
    @State private var source: TunnelContainer?
    @State private var name = ""
    @State private var addresses = ""
    @State private var fromFile = false
    @State private var importing = false
    @State private var scanning = false
    @State private var file: String?
    @State private var invitation: TVInvitation?
    @State private var tvKey: String?
    @State private var problem: String?
    @State private var prepared: TVTransferProfile?
    @State private var confirming = false

    var body: some View {
        NavigationStack {
            List {
                if link.stage == .delivered {
                    Section {
                        Label("Received by Apple TV", systemImage: "checkmark.circle.fill").foregroundStyle(.green)
                        Text(link.match).font(.largeTitle.monospaced().bold())
                        Text("Match this code on your TV, then choose Save profile there.")
                    }
                    if let tvKey {
                        Section("Apple TV public key") {
                            Text(tvKey).font(.body.monospaced()).textSelection(.enabled)
                            Text("Use this public key and \(addresses) for a separate peer on your router. WireRoute hasn’t changed the router.")
                        }
                    }
                } else if link.stage == .sending {
                    Section {
                        HStack { ProgressView(); Text("Sending to Apple TV…") }
                        Button("Cancel transfer", role: .cancel) { resetPairing() }
                    }
                } else {
                    Section {
                        Label("On Apple TV, open WireRoute and select From iPhone.", systemImage: "appletv")
                        Text("Connect both devices to the same local network. Scan the code only on your own TV.")
                            .foregroundStyle(.secondary)
                    }
                    Section {
                        Picker("Profile source", selection: $fromFile) {
                            Text("Saved profile").tag(false)
                            Text("TV file").tag(true)
                        }.pickerStyle(.segmented)
                        if fromFile {
                            Button { importing = true } label: {
                                Label(file == nil ? "Choose TV configuration" : "Choose another file", systemImage: "doc")
                            }
                            Text("Use a single-peer .conf created for this TV. It includes the TV’s private key and any preshared key.")
                                .foregroundStyle(.secondary)
                        } else {
                            Picker("Use settings from", selection: $source) {
                                Text("Choose profile").tag(nil as TunnelContainer?)
                                ForEach(manager.mapTunnels { $0 }, id: \.self) { item in
                                    Text(item.name).tag(Optional(item))
                                }
                            }
                            TextField("TV tunnel address with prefix", text: $addresses)
                                .keyboardType(.asciiCapable).textInputAutocapitalization(.never).autocorrectionDisabled()
                            Text("Enter the address assigned to the TV by your router. Include the prefix for each address. The TV creates its own key. Register its public key as a new peer before connecting.")
                                .foregroundStyle(.secondary)
                        }
                        TextField("TV profile name", text: $name).autocorrectionDisabled()
                    } header: { Text("Profile") }
                    Section {
                        Button { prepare() } label: { Label("Scan TV code", systemImage: "qrcode.viewfinder") }
                            .disabled(name.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ||
                                      (fromFile ? file == nil : source == nil || addresses.isEmpty))
                        if link.stage == .unavailable {
                            Text("No receipt from Apple TV. Check the TV before retrying. Allow local network access and scan a fresh code.")
                                .foregroundStyle(.orange)
                        }
                        if let problem { Text(problem).foregroundStyle(.orange) }
                    } footer: {
                        Text("Only the chosen profile is sent. Automatic connection rules and activity history stay on this phone.")
                    }
                }
            }
            .scrollContentBackground(.hidden)
            .background(Color(uiColor: WireRouteAppearance.background))
            .navigationTitle("Send to Apple TV")
            .navigationBarTitleDisplayMode(.inline)
            .toolbar { Button("Done") { dismiss() } }
            .onChange(of: fromFile) { _, _ in
                source = nil
                file = nil
                name = ""
                addresses = ""
                resetPairing()
            }
            .onChange(of: source) { _, item in
                if let item { name = String(item.name.prefix(60)) }
                addresses = ""
                problem = nil
            }
            .fileImporter(isPresented: $importing,
                          allowedContentTypes: [UTType(importedAs: "com.wireguard.config.quick"), .plainText]) {
                do { try load($0.get()) } catch {
                    if (error as? CocoaError)?.code != .userCancelled {
                        problem = "Couldn’t read this TV configuration. Choose a single WireGuard file up to 32 KB."
                    }
                }
            }
            .fullScreenCover(isPresented: $scanning, onDismiss: {
                if invitation != nil { confirming = true } else { prepared = nil }
            }, content: {
                TVCodeScanner { value in
                    guard scanning else { return }
                    defer { scanning = false }
                    guard let value else { return }
                    invitation = try? TVInvitation(scanning: value)
                    if invitation == nil { problem = "Scan a current pairing code from WireRoute on your TV." }
                }.ignoresSafeArea()
            })
            .alert("Send to this Apple TV?", isPresented: $confirming) {
                Button("Cancel", role: .cancel) { resetPairing() }
                Button("Send") {
                    guard let id = invitation?.id else { return }
                    PrivateDataConfirmation.confirmAccess(to: "Send a VPN profile to Apple TV") {
                        guard invitation?.id == id else { return }
                        send()
                    }
                }
            } message: {
                Text(fromFile ? "Send \(name) and its dedicated client key to the TV you scanned?" :
                        "Send \(name) with the TV address \(addresses)? Your phone’s private key stays here.")
            }
            .onChange(of: phase) { _, value in
                if value == .background {
                    scanning = false
                    confirming = false
                    file = nil
                    if link.stage != .delivered { resetPairing() }
                }
            }
        }
        .onDisappear { if !scanning { file = nil; resetPairing() } }
    }

    private func resetPairing() {
        invitation = nil
        prepared = nil
        problem = nil
        tvKey = nil
        link.stop()
    }

    private func load(_ url: URL) throws {
        file = nil
        problem = nil
        let scoped = url.startAccessingSecurityScopedResource()
        defer { if scoped { url.stopAccessingSecurityScopedResource() } }
        let handle = try FileHandle(forReadingFrom: url)
        defer { try? handle.close() }
        guard let bytes = try handle.read(upToCount: 32_769), bytes.count <= 32_768,
              let text = String(data: bytes, encoding: .utf8) else { throw TVTransferError.invalid }
        _ = try TVProfile(text)
        name = String(url.deletingPathExtension().lastPathComponent.prefix(60))
        file = text
    }

    private func payload() throws -> TVTransferProfile {
        let existing = try manager.mapTunnels { item in
            guard let config = item.tunnelConfiguration else { throw TVTransferError.unsupported }
            return config
        }
        if fromFile, let file {
            return try TVTransferProfile(name: name, file: file, existing: existing)
        }
        guard let source, manager.index(of: source) != nil, let config = source.tunnelConfiguration,
              let proto = source.tunnelProvider.protocolConfiguration as? NETunnelProviderProtocol,
              (try? proto.wireRouteDNSProtectionPolicy())?.mode == .profile,
              let peer = config.peers.first else { throw TVTransferError.unsupported }
        let split = proto.wireRouteSplitAllowedIPs?[peer.publicKey.base64Key] ?? []
        return try TVTransferProfile(name: name, template: config, addresses: addresses, split: split, existing: existing)
    }

    private func prepare() {
        resetPairing()
        do {
            prepared = try payload()
            switch AVCaptureDevice.authorizationStatus(for: .video) {
            case .denied, .restricted:
                prepared = nil
                problem = "Allow camera access in Settings to scan your TV."
            default: scanning = true
            }
        } catch TVTransferError.duplicate {
            problem = "Use a different client key and tunnel address from the profiles on this phone."
        } catch TVTransferError.unsupported {
            problem = "Use a single peer with standard DNS. For a preshared key, choose a dedicated TV file."
        } catch {
            problem = "Check the profile name and TV addresses. Include a valid prefix and match the profile’s IP families."
        }
    }

    private func send() {
        guard let prepared, let invitation, phase != .background else { resetPairing(); return }
        do {
            let current = try payload()
            guard current == prepared else { throw TVTransferError.invalid }
            tvKey = prepared.newPeer ? invitation.tvPublicKey : nil
            link.send(prepared, to: invitation)
            self.invitation = nil
            self.prepared = nil
            file = nil
        } catch {
            resetPairing()
            problem = "The profile changed. Check its settings and scan again."
        }
    }
}

private struct TVCodeScanner: UIViewControllerRepresentable {
    let received: (String?) -> Void

    func makeUIViewController(context: Context) -> UINavigationController {
        let scanner = QRScanViewController()
        scanner.tvCodeHandler = received
        return UINavigationController(rootViewController: scanner)
    }

    func updateUIViewController(_ controller: UINavigationController, context: Context) {}
}
