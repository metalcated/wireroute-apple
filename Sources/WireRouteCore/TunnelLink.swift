// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import Network

struct TunnelLink: Codable, Equatable, Sendable {
    let id: UUID
    let index: UInt32
    let networkMTU: Int?
    let activeMTU: Int?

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
