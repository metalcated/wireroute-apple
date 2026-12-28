// SPDX-License-Identifier: MIT
import Foundation

let input = """
[Interface]
PrivateKey = \(PrivateKey().base64Key)
Address = 192.0.2.22/32
MTU = 1360
DNS = 192.0.2.1

[Peer]
PublicKey = \(PrivateKey().publicKey.base64Key)
Endpoint = vpn.example.invalid:51820
AllowedIPs = 192.0.2.0/24
PersistentKeepalive = 25
"""
let profile = try TVProfile(Data(input.utf8).base64EncodedString())
let (full, blocked) = try profile.runtime(mode: .full)

precondition(blocked == [.ipv6])
precondition(full.peers[0].allowedIPs.map(\.stringRepresentation) == ["0.0.0.0/0"])
precondition(full.interface == profile.config.interface)
precondition(full.peers[0].endpoint == profile.config.peers[0].endpoint)

let reopened = try TVProfile(profile.config.asWgQuickConfig())
let (split, unblocked) = try reopened.runtime(mode: .split)

precondition(unblocked.isEmpty && split == profile.config)

let onlyDefault = try TVProfile(input.replacingOccurrences(of: "192.0.2.0/24", with: "0.0.0.0/0"))

precondition(onlyDefault.importedMode == .full)
precondition((try? onlyDefault.runtime(mode: .split)) == nil)

let dual = try TVProfile(input.replacingOccurrences(of: "/32", with: "/32, 2001:db8::1/128"))
let (both, noBlocking) = try dual.runtime(mode: .full)

precondition(noBlocking.isEmpty && both.peers[0].allowedIPs.count == 2)
for invalid in ["", "not a profile", input.replacingOccurrences(of: "/24", with: "/75"),
                input + "\n[Peer]\nPublicKey = \(PrivateKey().publicKey.base64Key)",
                input.replacingOccurrences(of: "vpn.example.invalid:51820", with: "[::1]:0")] {
    precondition((try? TVProfile(invalid)) == nil)
}
print("Passed TV import, round trip, route switching, family blocking, and invalid profiles.")

var pairing = TVPairing()
let scan = try TVInvitation(scanning: pairing.invitation.code)
let offer = try TVTransferProfile(name: "TV", template: profile.config, addresses: "192.0.2.56/32",
                                  split: [], existing: [profile.config])

guard let payloadString = String(data: try JSONEncoder().encode(offer), encoding: .utf8) else {
    fatalError("Invalid template encoding")
}

precondition(!payloadString.contains("PrivateKey") && !payloadString.contains(profile.config.interface.privateKey.base64Key))

let envelope = try scan.seal(offer)
let packet = envelope.body
var corrupted = packet

corrupted[45] ^= 1
precondition((try? pairing.open(corrupted)) == nil && !pairing.consumed)

var unrelated = TVPairing()

precondition((try? unrelated.open(packet)) == nil)
precondition((try? pairing.open(packet, now: pairing.deadline)) == nil)

let (review, receipt) = try pairing.open(packet)

precondition(receipt.accepts(envelope.receipt.tag) && receipt.match == envelope.receipt.match)
precondition(!receipt.accepts(Data(repeating: 0, count: 32)))
precondition(review.profile.config.interface.privateKey.publicKey.base64Key == scan.tvPublicKey)
precondition(review.profile.config.interface.privateKey != profile.config.interface.privateKey)
precondition(review.profile.config.interface.addresses[0].stringRepresentation == "192.0.2.56/32")
precondition(review.profile.config.peers == profile.config.peers && review.profile.config.interface.mtu == 1360)
precondition(review.profile.config.interface.dns == profile.config.interface.dns)
precondition((try? pairing.open(packet)) == nil)
for code in ["", input, scan.code + "extra", String(scan.code.dropLast()), "wireroute-tv:2:"] {
    precondition((try? TVInvitation(scanning: code)) == nil)
}
for address in ["", "192.0.2.22/24", "192.0.2.10/89", "::1/128", "127.0.0.1/32", "224.0.0.1/32"] {
    precondition((try? TVTransferProfile(name: "TV", template: profile.config, addresses: address,
                                         split: [], existing: [])) == nil)
}
precondition((try? TVTransferProfile(name: "TV", file: input, existing: [profile.config])) == nil)

let newIdentity = input.replacingOccurrences(of: profile.config.interface.privateKey.base64Key, with: PrivateKey().base64Key)
let newAddress = input.replacingOccurrences(of: "192.0.2.22", with: "192.0.2.90")

for duplicate in [newIdentity, newAddress] {
    precondition((try? TVTransferProfile(name: "TV", file: duplicate, existing: [profile.config])) == nil)
}

let dualOffer = try TVTransferProfile(name: "TV", template: dual.config, addresses: "192.0.2.42/32, 2001:db8::9/128",
                                      split: [], existing: [profile.config])
let dualTV = try dualOffer.review(tvKey: PrivateKey()).profile

precondition(dualTV.config.interface.addresses.count == 2)
precondition((try? TVTransferProfile(name: "TV", template: dual.config, addresses: "192.0.2.42/32",
                                     split: [], existing: [])) == nil)

let key = PrivateKey().base64Key
let dedicated = input + "\nPresharedKey = " + key
let provisioned = try TVTransferProfile(name: "TV", file: dedicated, existing: [])
let provisionedPacket = try unrelated.invitation.seal(provisioned)
let (provisionedReview, _) = try unrelated.open(provisionedPacket.body)

precondition(provisionedReview.profile.config.peers[0].preSharedKey?.base64Key == key)
precondition(provisionedReview.profile.config.interface.privateKey == profile.config.interface.privateKey)
precondition((try? TVTransferProfile(name: "TV", template: provisionedReview.profile.config,
                                     addresses: "192.0.2.88/32", split: [], existing: [])) == nil)

let switched = try TVTransferProfile(name: "TV", template: onlyDefault.config, addresses: "192.0.2.80/32",
                                     split: ["192.0.2.0/24"], existing: [])
let transferred = try switched.review(tvKey: PrivateKey()).profile
let (restored, _) = try transferred.runtime(mode: .split)

precondition(transferred.importedMode == .full && restored.peers[0].allowedIPs == profile.config.peers[0].allowedIPs)
for suffix in [":8.8.8.8:50000", ":127.0.0.1:50000", ":192.168.1.2:123", ":192.168.1.2:65536"] {
    precondition((try? TVInvitation(scanning: scan.code + suffix)) == nil)
}

let routed = try TVInvitation(scanning: scan.code + ":192.168.1.2:50000")

precondition(routed.route?.port == 50000 && routed.context != scan.context)

var beforeChange = TVPairing()
let wrongAddress = try TVInvitation(scanning: beforeChange.invitation.code + ":192.168.1.2:50000")
let changedEnvelope = try wrongAddress.seal(offer)

precondition((try? beforeChange.open(changedEnvelope.body)) == nil && !beforeChange.consumed)
print("Passed template isolation, dedicated files, split/full, expiry, replay, wrong QR, malformed input and receipt checks.")

if CommandLine.arguments.contains("--local-transfer") {
    func waitForStage(_ link: TVTransferLink, _ stage: TVTransferLink.Stage) async {
        for _ in 0..<220 {
            if link.stage == stage { return }
            if link.stage == .unavailable { break }
            try? await Task.sleep(for: .milliseconds(100))
        }
        fatalError("Expected \(stage), saw \(link.stage)")
    }
    let receiver = TVTransferLink()
    let sender = TVTransferLink()
    receiver.listen()
    await waitForStage(receiver, .listening)
    let oldCode = receiver.code
    receiver.stop()
    precondition(receiver.code == nil && receiver.review == nil)
    for sample in [offer, provisioned] {
        receiver.listen()
        await waitForStage(receiver, .listening)
        precondition(receiver.code != oldCode)
        let invitation = try TVInvitation(scanning: receiver.code!)
        sender.send(sample, to: invitation)
        await waitForStage(sender, .delivered)
        precondition(receiver.stage == .received && receiver.review?.name == sample.name)
        precondition(receiver.match == sender.match && receiver.match.count == 6)
        precondition(receiver.code == nil && receiver.review?.newPeer == sample.newPeer)
        receiver.stop()
        sender.stop()
    }
    print("Passed local send, receipt, cancel, and retry.")
}
