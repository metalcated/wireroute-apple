// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import Network

struct TunnelLink: Codable, Equatable, Sendable {
    let id: UUID
    let index: UInt32
    let networkMTU: Int?
    let activeMTU: Int?

    // Interface addresses are used in memory to recognize iOS settings echoes.
    // They never enter the snapshot, history or diagnostics.
    static func addresses(on name: String) -> Set<Data> {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return [] }
        defer { freeifaddrs(head) }
        var addresses = Set<Data>()
        var row = head
        while let item = row?.pointee {
            defer { row = item.ifa_next }
            guard let address = item.ifa_addr, String(cString: item.ifa_name) == name else { continue }
            switch Int32(address.pointee.sa_family) {
            case AF_INET:
                var ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in.self).pointee.sin_addr
                addresses.insert(withUnsafeBytes(of: &ip) { Data($0) })
            case AF_INET6:
                var ip = UnsafeRawPointer(address).assumingMemoryBound(to: sockaddr_in6.self).pointee.sin6_addr
                addresses.insert(withUnsafeBytes(of: &ip) { Data($0) })
            default: break
            }
        }
        return addresses
    }

    static func readMTU(_ name: String) -> Int? {
        var head: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&head) == 0 else { return nil }
        defer { freeifaddrs(head) }
        var row = head
        while let item = row?.pointee {
            defer { row = item.ifa_next }
            guard item.ifa_addr?.pointee.sa_family == sa_family_t(AF_LINK),
                  String(cString: item.ifa_name) == name, let data = item.ifa_data else { continue }
            let mtu = Int(data.assumingMemoryBound(to: if_data.self).pointee.ifi_mtu)
            return mtu > 0 ? mtu : nil
        }
        return nil
    }
}


// An experiment belongs to one activation and one path. The app never supplies
// a new MTU or alters the saved configuration.
struct MTUTrial: Codable, Equatable, Sendable {
    enum Phase: String, Codable, Sendable { case verifying, active, restoring }
    let id: UUID
    let pathID: UUID
    let size: Int
    var phase: Phase = .verifying

    static func candidate(_ value: TunnelHealthSnapshot, configured: UInt16?) -> Int? {
        guard configured ?? 0 == 0, value.supportsCheck, value.mtuTrial == nil,
              value.status == .idle || value.status == .receiving,
              value.resolvedFamily == .ipv4 || value.resolvedFamily == .ipv6,
              let link = value.link, link.activeMTU == Int(value.mtu),
              let physical = link.networkMTU, physical > 1280 else { return nil }
        // Reserve the larger outer IPv6 + UDP + WireGuard header even on IPv4.
        // Restrict this first experiment to standard (non-jumbo) frames.
        let candidate = min(physical, 1500) - 80
        return candidate > Int(value.mtu) ? candidate : nil
    }

    func canConfirm(_ request: TunnelHealthRequest, snapshot: TunnelHealthSnapshot) -> Bool {
        phase == .verifying && request.action == .keepMTU && request.trialID == id &&
        request.pathID == pathID && snapshot.link?.id == pathID && snapshot.link?.activeMTU == size &&
        (snapshot.status == .idle || snapshot.status == .receiving)
    }

    func mustRestore(on path: UUID, status: TunnelHealthSnapshot.Status) -> Bool {
        pathID != path || status == .offline || status == .unavailable || status == .stalled || status == .recovering
    }
}
