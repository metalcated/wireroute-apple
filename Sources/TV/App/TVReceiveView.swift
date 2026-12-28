// SPDX-License-Identifier: MIT

import SwiftUI
import CoreImage.CIFilterBuiltins

struct TVReceiveView: View {
    @ObservedObject var store: TVStore
    @StateObject private var link = TVTransferLink()
    @Environment(\.dismiss) private var dismiss
    @Environment(\.scenePhase) private var phase
    @State private var name = ""
    @State private var qr: CGImage?
    @State private var message: String?
    @State private var saving = false

    var body: some View {
        VStack(alignment: .leading, spacing: 32) {
            Label("WireRoute", systemImage: "appletv").font(.headline).foregroundStyle(.cyan)
            if let review = link.review, link.stage == .received {
                Text("Review profile").font(.title.bold())
                HStack(spacing: 30) {
                    Text(link.match).font(.title2.monospaced().bold()).foregroundStyle(.cyan)
                    Text("Save only if the code matches your iPhone.")
                        .font(.callout).foregroundStyle(.secondary)
                }
                TextField("Profile name", text: $name).disabled(saving)
                let config = review.profile.config
                VStack(alignment: .leading, spacing: 12) {
                    Text(config.peers.first?.endpoint?.stringRepresentation ?? "").lineLimit(1)
                    Text(config.interface.addresses.map(\.stringRepresentation).joined(separator: ", ")).lineLimit(2)
                    Text(review.profile.importedMode == .full ? "Full tunnel" : "Split tunnel")
                    if review.newPeer {
                        Text("Register this Apple TV public key on the router before connecting.")
                        Text(config.interface.privateKey.publicKey.base64Key).font(.caption.monospaced())
                    }
                }.font(.callout).foregroundStyle(.secondary)
                if let message { Text(message).font(.caption).foregroundStyle(.orange) }
                HStack(spacing: 35) {
                    Button("Cancel") { dismiss() }.disabled(saving)
                    #if targetEnvironment(simulator)
                    Button("Validate profile") { save(review) }.disabled(saving || name.isEmpty)
                    #else
                    Button("Save profile") { save(review) }.disabled(saving || name.isEmpty)
                    #endif
                }
            } else if link.stage == .listening, let qr {
                HStack(spacing: 80) {
                    Image(decorative: qr, scale: 1).interpolation(.none).resizable()
                        .frame(width: 470, height: 470).padding(42)
                        .background(.white, in: RoundedRectangle(cornerRadius: 25))
                        .privacySensitive()
                    VStack(alignment: .leading, spacing: 28) {
                        Text("Scan with iPhone").font(.title.bold())
                        Text("Open WireRoute on the same network. In Settings, choose Send to Apple TV.")
                        Text("Choose a TV profile, then scan this code in WireRoute.")
                        Text("This single-use code expires in two minutes. Keep it private.")
                            .font(.callout).foregroundStyle(.secondary)
                        Button("Cancel") { dismiss() }
                    }
                }
            } else if link.stage == .expired || link.stage == .unavailable {
                Text(link.stage == .expired ? "Pairing expired" : "Couldn’t start transfer").font(.title.bold())
                Text("Check your local network access and generate a new code.").foregroundStyle(.secondary)
                HStack(spacing: 35) {
                    Button("New code") { begin() }
                    Button("Cancel") { dismiss() }
                }
            } else {
                ProgressView("Preparing transfer…")
                Button("Cancel") { dismiss() }
            }
        }
        .padding(58).frame(maxWidth: 1560, alignment: .leading)
        .onAppear { begin() }
        .onChange(of: link.stage) { _, stage in
            qr = nil
            if stage == .listening, let code = link.code {
                let generator = CIFilter.qrCodeGenerator()
                generator.message = Data(code.utf8)
                generator.correctionLevel = "M"
                if let image = generator.outputImage {
                    qr = CIContext().createCGImage(image, from: image.extent)
                }
                if qr == nil { link.stop(.unavailable) }
            }
            if stage == .received { name = link.review?.name ?? "" }
        }
        .onChange(of: phase) { _, value in
            if value == .background { qr = nil; name = ""; link.stop(.expired) }
        }
        .interactiveDismissDisabled(saving)
        .onDisappear { qr = nil; link.stop(); store.message = nil }
    }

    private func begin() {
        message = nil
        name = ""
        qr = nil
        link.listen()
    }

    private func save(_ review: TVTransferReview) {
        guard !saving, !store.busy, store.idle else { return }
        saving = true
        Task {
            defer { saving = false }
            if await store.add(name: name, text: review.profile.config.asWgQuickConfig()) {
                link.stop()
                dismiss()
            } else {
                message = store.message
                store.message = nil
            }
        }
    }
}
