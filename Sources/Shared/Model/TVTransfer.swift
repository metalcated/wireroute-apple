// SPDX-License-Identifier: MIT

import CryptoKit
import Darwin
import Foundation
import Network

enum TVTransferError: Error {
    case invalid, expired, duplicate, unsupported, requiresAddress
}

/// A direct route is used only for a private IPv4 address on an attached
/// broadcast network. Exclude tunnels, loopback and subnet broadcast addresses.
struct TVLocalRoute {
    let address: IPv4Address
    let port: UInt16

    static func isPrivate(_ address: IPv4Address) -> Bool {
        let b = Array(address.rawValue)
        return b[0] == 10 || (b[0] == 172 && (16...31).contains(b[1])) || (b[0] == 192 && b[1] == 168)
    }

    static func attached(_ destination: IPv4Address? = nil) -> IPv4Address? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var row = head
        while let item = row?.pointee {
            defer { row = item.ifa_next }
            let flags = Int32(bitPattern: item.ifa_flags)
            guard flags & (IFF_UP | IFF_RUNNING | IFF_BROADCAST) == (IFF_UP | IFF_RUNNING | IFF_BROADCAST),
                  flags & (IFF_LOOPBACK | IFF_POINTOPOINT) == 0,
                  let ip = item.ifa_addr, ip.pointee.sa_family == AF_INET,
                  let mask = item.ifa_netmask, mask.pointee.sa_family == AF_INET else { continue }
            let local = UnsafeRawPointer(ip).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
            let bits = UnsafeRawPointer(mask).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr.s_addr
            guard let current = withUnsafeBytes(of: local, { IPv4Address(Data($0)) }),
                  isPrivate(current), bits != 0 else { continue }
            guard let destination else { return current }
            let remote = destination.rawValue.withUnsafeBytes { $0.loadUnaligned(as: UInt32.self) }
            if isPrivate(destination), (remote & bits) == (local.s_addr & bits),
               remote & ~bits != 0, remote & ~bits != ~bits { return destination }
        }
        return nil
    }
}

/// The QR contains an ephemeral pairing secret, never a VPN private key.
/// Bonjour only advertises the random session name.
struct TVInvitation {
    let id: UUID
    let recipient: Curve25519.KeyAgreement.PublicKey
    let secret: SymmetricKey
    let tvPublicKey: String
    var route: TVLocalRoute?
    static let service = "_wireroute._tcp"
    static let maximum = 48 * 1024
    private static let prefix = "wireroute-tv:1:"
    var serviceName: String { "WR-" + id.uuidString }
    private var addressHint: String { route.map { ":\($0.address):\($0.port)" } ?? "" }
    var context: Data { Data((Self.prefix + id.uuidString + ":" + tvPublicKey + addressHint).utf8) }

    init(id: UUID, recipient: Curve25519.KeyAgreement.PublicKey, secret: SymmetricKey, tvPublicKey: String) {
        self.id = id
        self.recipient = recipient
        self.secret = secret
        self.tvPublicKey = tvPublicKey
    }

    var code: String {
        let values = [id.uuidString, recipient.rawRepresentation.base64EncodedString(),
                      secret.withUnsafeBytes { Data($0).base64EncodedString() }, tvPublicKey]
        return Self.prefix + values.joined(separator: ":") + addressHint
    }

    init(scanning code: String) throws {
        guard code.utf8.count < 256, code.hasPrefix(Self.prefix) else { throw TVTransferError.invalid }
        let parts = code.dropFirst(Self.prefix.count).split(separator: ":", omittingEmptySubsequences: false).map(String.init)
        guard parts.count == 4 || parts.count == 6, let id = UUID(uuidString: parts[0]),
              let raw = Data(base64Encoded: parts[1]), raw.count == 32,
              let key = Data(base64Encoded: parts[2]), key.count == 32,
              PublicKey(base64Key: parts[3]) != nil else { throw TVTransferError.invalid }
        self.init(id: id, recipient: try .init(rawRepresentation: raw), secret: SymmetricKey(data: key), tvPublicKey: parts[3])
        if parts.count == 6 {
            guard let address = IPv4Address(parts[4]), TVLocalRoute.isPrivate(address),
                  let port = UInt16(parts[5]), port >= 49152 else { throw TVTransferError.invalid }
            route = TVLocalRoute(address: address, port: port)
        }
        guard self.code == code else { throw TVTransferError.invalid }
    }

    func seal(_ profile: TVTransferProfile) throws -> TVEnvelope {
        var sender = try HPKE.Sender(recipientKey: recipient, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                     info: context, presharedKey: secret, presharedKeyIdentifier: context)
        let encrypted = try sender.seal(JSONEncoder().encode(profile))
        let body = sender.encapsulatedKey + encrypted
        guard body.count <= Self.maximum else { throw TVTransferError.invalid }
        let proof = try sender.exportSecret(context: TVReceipt.label, outputByteCount: 32)
        return TVEnvelope(body: body, receipt: TVReceipt(key: proof, body: body))
    }
}

struct TVReceipt {
    static let label = Data("WireRoute TV v1 reviewed payload".utf8)
    let key: SymmetricKey
    let body: Data
    var tag: Data { Data(HMAC<SHA256>.authenticationCode(for: body, using: key)) }
    var match: String {
        // The comparison code is never sent as part of the receipt.
        let message = Data("WireRoute TV v1 comparison".utf8) + body
        let digest = HMAC<SHA256>.authenticationCode(for: message, using: key)
        return digest.prefix(3).map { String(format: "%02X", $0) }.joined()
    }

    func accepts(_ data: Data) -> Bool {
        HMAC<SHA256>.isValidAuthenticationCode(data, authenticating: body, using: key)
    }
}

struct TVEnvelope {
    let body: Data
    let receipt: TVReceipt
    var framed: Data { withUnsafeBytes(of: UInt32(body.count).bigEndian) { Data($0) } + body }
}

struct TVPairing {
    private let key = Curve25519.KeyAgreement.PrivateKey()
    private let tvKey = PrivateKey()
    private let secret = SymmetricKey(size: .bits256)
    private let id = UUID()
    var route: TVLocalRoute?
    let deadline: ContinuousClock.Instant
    private(set) var consumed = false

    init(now: ContinuousClock.Instant = .now) { deadline = now.advanced(by: .seconds(120)) }

    var invitation: TVInvitation {
        var value = TVInvitation(id: id, recipient: key.publicKey, secret: secret, tvPublicKey: tvKey.publicKey.base64Key)
        value.route = route
        return value
    }

    mutating func open(_ body: Data, now: ContinuousClock.Instant = .now) throws -> (TVTransferReview, TVReceipt) {
        guard !consumed, now < deadline else { throw TVTransferError.expired }
        guard (49...TVInvitation.maximum).contains(body.count) else { throw TVTransferError.invalid }
        let context = invitation.context
        var recipient = try HPKE.Recipient(privateKey: key, ciphersuite: .Curve25519_SHA256_ChachaPoly,
                                           info: context, encapsulatedKey: Data(body.prefix(32)),
                                           presharedKey: secret, presharedKeyIdentifier: context)
        let data = try recipient.open(Data(body.dropFirst(32)))
        consumed = true
        let payload = try JSONDecoder().decode(TVTransferProfile.self, from: data)
        let review = try payload.review(tvKey: tvKey)
        let proof = try recipient.exportSecret(context: TVReceipt.label, outputByteCount: 32)
        return (review, TVReceipt(key: proof, body: body))
    }
}

struct TVTransferReview {
    let name: String
    let profile: TVProfile
    let newPeer: Bool
}

/// A template carries only network settings. The TV creates its own client identity.
/// A separately provisioned file can instead carry a dedicated TV key and PSK.
struct TVTransferProfile: Codable, Equatable {
    let name: String
    private let configuration: String
    let newPeer: Bool

    init(name: String, file: String, existing: [TunnelConfiguration]) throws {
        let profile = try TVProfile(file)
        _ = try profile.runtime(mode: profile.importedMode)
        try Self.checkUnique(profile.config.interface, existing: existing)
        self.name = try Self.title(name)
        configuration = profile.config.asWgQuickConfig()
        newPeer = false
    }

    init(name: String, template: TunnelConfiguration, addresses: String, split: [String],
         existing: [TunnelConfiguration]) throws {
        guard template.peers.count == 1, var peer = template.peers.first, peer.preSharedKey == nil,
              peer.endpoint != nil else { throw TVTransferError.unsupported }
        let routes = try RoutePrefix.parseList(addresses)
        let original = try template.interface.addresses.map { try RoutePrefix($0.stringRepresentation) }
        guard !routes.isEmpty, Set(routes.map(\.family)) == Set(original.map(\.family)),
              routes.allSatisfy({ !$0.isDefaultRoute && !$0.address.contains("%") }) else {
            throw TVTransferError.requiresAddress
        }
        var interface = InterfaceConfiguration(privateKey: PrivateKey())
        interface.addresses = try routes.map {
            guard let address = IPAddressRange(from: $0.notation) else { throw TVTransferError.requiresAddress }
            if let v4 = address.address as? IPv4Address {
                let bytes = Array(v4.rawValue)
                guard bytes[0] > 0, bytes[0] != 127, bytes[0] < 224, !v4.isLinkLocal else { throw TVTransferError.requiresAddress }
            } else if let v6 = address.address as? IPv6Address {
                guard v6 != .any, !v6.isLoopback, !v6.isLinkLocal, !v6.isMulticast, !v6.isIPv4Mapped else {
                    throw TVTransferError.requiresAddress
                }
            }
            return address
        }
        try Self.checkUnique(interface, existing: existing + [template])
        interface.dns = template.interface.dns
        interface.dnsSearch = template.interface.dnsSearch
        interface.mtu = template.interface.mtu
        if peer.allowedIPs.contains(where: { $0.networkPrefixLength == 0 }) {
            for notation in split {
                let route = try RoutePrefix(notation)
                guard !route.isDefaultRoute, let range = IPAddressRange(from: route.notation) else {
                    throw TVTransferError.unsupported
                }
                if !peer.allowedIPs.contains(range) { peer.allowedIPs.append(range) }
            }
        }
        let copy = TunnelConfiguration(name: nil, interface: interface, peers: [peer])
        let profile = try TVProfile(copy.asWgQuickConfig())
        _ = try profile.runtime(mode: profile.importedMode)
        self.name = try Self.title(name)
        configuration = copy.asWgQuickConfig(includePrivateKey: false)
        newPeer = true
    }

    private static func checkUnique(_ interface: InterfaceConfiguration, existing: [TunnelConfiguration]) throws {
        let addresses = Set(interface.addresses.map { $0.address.rawValue })
        guard addresses.count == interface.addresses.count else { throw TVTransferError.duplicate }
        for other in existing {
            guard other.interface.privateKey.publicKey != interface.privateKey.publicKey,
                  !other.interface.addresses.contains(where: { addresses.contains($0.address.rawValue) }) else {
                throw TVTransferError.duplicate
            }
        }
    }

    private static func title(_ name: String) throws -> String {
        let clean = name.trimmingCharacters(in: .whitespacesAndNewlines)
        guard !clean.isEmpty, clean.count <= 60, !clean.unicodeScalars.contains(where: {
            CharacterSet.controlCharacters.contains($0) || $0.properties.isBidiControl
        }) else { throw TVTransferError.invalid }
        return clean
    }

    func review(tvKey: PrivateKey) throws -> TVTransferReview {
        var raw = configuration
        if newPeer {
            let header = "[Interface]\n"
            guard raw.hasPrefix(header) else { throw TVTransferError.invalid }
            raw.insert(contentsOf: "PrivateKey = \(tvKey.base64Key)\n", at: raw.index(raw.startIndex, offsetBy: header.count))
        }
        let profile = try TVProfile(raw)
        _ = try profile.runtime(mode: profile.importedMode)
        guard !newPeer || (profile.config.interface.privateKey == tvKey && profile.config.peers[0].preSharedKey == nil)
        else { throw TVTransferError.invalid }
        return TVTransferReview(name: try Self.title(name), profile: profile, newPeer: newPeer)
    }
}
