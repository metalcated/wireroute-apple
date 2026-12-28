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
