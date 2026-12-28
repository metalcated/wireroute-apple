// SPDX-License-Identifier: MIT

import Foundation
import Security

struct TVStatistics: Codable, Sendable {
    let received: UInt64
    let sent: UInt64
    let handshake: Date?
}

enum TVError: Error { case invalidProfile, keychain, invalidRoute, noProfile, busy }

struct TVProfile {
    let config: TunnelConfiguration
    let capabilities: ProfileNetworkCapabilities
    let split: [RoutePrefix]
    let importedMode: TunnelRouteMode

    init(_ input: String) throws {
        guard input.utf8.count <= 32_768 else { throw TVError.invalidProfile }
        let text = input.trimmingCharacters(in: .whitespacesAndNewlines)
        let raw = Data(base64Encoded: text).flatMap { String(data: $0, encoding: .utf8) } ?? text
        guard raw.trimmingCharacters(in: .whitespacesAndNewlines).lowercased().hasPrefix("[interface]") ||
            raw.trimmingCharacters(in: .whitespacesAndNewlines).hasPrefix("#") else { throw TVError.invalidProfile }
        for line in raw.split(whereSeparator: \.isNewline) {
            let parts = line.prefix(while: { $0 != "#" }).split(separator: "=", maxSplits: 1)
            guard parts.count == 2, ["address", "allowedips"].contains(parts[0].trimmingCharacters(in: .whitespaces).lowercased()) else { continue }
            for item in parts[1].split(separator: ",") where item.contains("/") {
                _ = try RoutePrefix(String(item))
            }
        }
        let parsed = try TunnelConfiguration(fromWgQuickConfig: raw)
        guard parsed.peers.count == 1, let peer = parsed.peers.first, let endpoint = peer.endpoint, endpoint.port.rawValue > 0,
              !parsed.interface.addresses.isEmpty, !peer.allowedIPs.isEmpty else { throw TVError.invalidProfile }
        let routes = try peer.allowedIPs.map { try RoutePrefix($0.stringRepresentation) }
        split = TunnelRoutingPolicy.suggestedSplitAllowedIPs(from: routes)
        let defaults = Set(routes.filter(\.isDefaultRoute).map(\.family))
        let caps = try ProfileNetworkCapabilities(interfaceAddresses: parsed.interface.addresses.map {
            try RoutePrefix($0.stringRepresentation)
        })
        guard defaults.isSubset(of: caps.supportedFamilies) else { throw TVError.invalidRoute }
        // Never expand an imported single-family default to a dual-stack full tunnel silently.
        guard defaults.isEmpty || defaults == caps.supportedFamilies else { throw TVError.invalidRoute }
        importedMode = defaults.isEmpty ? .split : .full
        config = parsed
        capabilities = caps
    }

    func runtime(mode: TunnelRouteMode) throws -> (TunnelConfiguration, BlockedAddressFamilies) {
        let plan = try RoutingPlanBuilder.makePlan(policy: .init(mode: mode, splitAllowedIPs: split),
                                                  capabilities: capabilities)
        var peer = config.peers[0]
        peer.allowedIPs = try plan.allowedIPs.map {
            guard let ip = IPAddressRange(from: $0.notation) else { throw TVError.invalidRoute }
            return ip
        }
        var blocked: BlockedAddressFamilies = []
        if plan.blockedFamilies.contains(.ipv4) { blocked.insert(.ipv4) }
        if plan.blockedFamilies.contains(.ipv6) { blocked.insert(.ipv6) }
        return (.init(name: nil, interface: config.interface, peers: [peer]), blocked)
    }
}

#if !os(iOS)
enum TVVault {
    private static func query(_ id: String) throws -> [String: Any] {
        guard UUID(uuidString: id) != nil,
              let group = Bundle.main.object(forInfoDictionaryKey: "WireRouteTVGroup") as? String,
              group.hasPrefix("group.") else { throw TVError.keychain }
        return [kSecClass as String: kSecClassGenericPassword, kSecAttrService as String: group + ".tv.profiles",
                kSecAttrAccount as String: id, kSecAttrAccessGroup as String: group]
    }

    static func load(_ id: String) throws -> TVProfile {
        var request = try query(id)
        request[kSecReturnData as String] = true
        var value: CFTypeRef?
        guard SecItemCopyMatching(request as CFDictionary, &value) == errSecSuccess,
              let bytes = value as? Data, let text = String(data: bytes, encoding: .utf8) else { throw TVError.keychain }
        return try TVProfile(text)
    }

    static func save(_ profile: TVProfile, id: String) throws {
        var request = try query(id)
        request[kSecAttrAccessible as String] = kSecAttrAccessibleAfterFirstUnlockThisDeviceOnly
        request[kSecValueData as String] = Data(profile.config.asWgQuickConfig().utf8)
        guard SecItemAdd(request as CFDictionary, nil) == errSecSuccess else { throw TVError.keychain }
    }

    static func discard(_ id: String) throws {
        let status = SecItemDelete(try query(id) as CFDictionary)
        guard status == errSecSuccess || status == errSecItemNotFound else { throw TVError.keychain }
    }
}
#endif
