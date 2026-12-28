// SPDX-License-Identifier: MIT

import Darwin
import Foundation
import Network

enum PacketSizeTest {
    enum Outcome: Equatable, Sendable {
        case reply(milliseconds: Double), tooLarge, noReply, unavailable
    }
    struct Result: Equatable, Sendable {
        let size: Int
        let outcome: Outcome
    }

    // The outer address family is independent of the traffic inside the tunnel.
    static func overhead(_ family: TunnelHealthSnapshot.Family?) -> Int? {
        switch family {
        case .ipv4: 60
        case .ipv6: 80
        default: nil
        }
    }

    static func sizes(mtu: Int) -> [Int] {
        guard (64...65535).contains(mtu) else { return [] }
        return Set([64, 576, 1200, 1280, mtu, mtu + 1].filter { $0 <= min(mtu + 1, 9000) }).sorted()
    }

    static func family(of address: String, routes: [RoutePrefix]) -> IPFamily? {
        guard !address.contains("%"), routes.contains(where: { $0.contains(address: address) }) else { return nil }
        if let ip = IPv4Address(address) {
            let b = Array(ip.rawValue)
            guard b[0] != 0, b[0] != 127, b[0] < 224, !(b[0] == 169 && b[1] == 254) else { return nil }
            return .ipv4
        }
        if let ip = IPv6Address(address), !ip.isLinkLocal, !ip.isMulticast, !ip.isLoopback,
           ip != .any, !ip.isIPv4Mapped { return .ipv6 }
        return nil
    }

    static func echo(size: Int, family: IPFamily, token: UInt64) -> [UInt8] {
        let header = family == .ipv4 ? 20 : 40
        guard (64...9000).contains(size) else { return [] }
        var bytes = [UInt8](repeating: 0, count: size - header)
        bytes[0] = family == .ipv4 ? 8 : 128
        bytes[6] = UInt8(size >> 8)
        bytes[7] = UInt8(truncatingIfNeeded: size)
        withUnsafeBytes(of: token.bigEndian) { bytes.replaceSubrange(8..<16, with: $0) }
        if family == .ipv4 {
            var sum: UInt32 = 0
            for i in stride(from: 0, to: bytes.count, by: 2) {
                sum += UInt32(bytes[i]) << 8
                if i + 1 < bytes.count { sum += UInt32(bytes[i + 1]) }
            }
            while sum >> 16 != 0 { sum = (sum & 0xffff) + (sum >> 16) }
            bytes[2] = UInt8(truncatingIfNeeded: ~sum >> 8)
            bytes[3] = UInt8(truncatingIfNeeded: ~sum)
        }
        return bytes
    }

    static func matches(_ bytes: [UInt8], request: [UInt8], family: IPFamily) -> Bool {
        guard request.count >= 16, let first = bytes.first else { return false }
        let start = family == .ipv4 && first >> 4 == 4 ? Int(first & 15) * 4 : 0
        guard start == 0 || start >= 20, bytes.count == start + request.count,
              bytes[start] == (family == .ipv4 ? 0 : 129), bytes[start + 1] == 0 else { return false }
        // Datagram sockets can rewrite the identifier. Check the sequence and full random payload.
        return bytes.dropFirst(start + 6).elementsEqual(request.dropFirst(6))
    }

    // No DNS lookup, no default-route fallback and no system configuration changes.
    static func probe(address: String, routes: [RoutePrefix], link: TunnelLink, size: Int) -> Outcome {
        guard link.index > 0, (64...9000).contains(size),
              let family = family(of: address, routes: routes) else { return .unavailable }
        let v4 = family == .ipv4
        let fd = socket(v4 ? AF_INET : AF_INET6, SOCK_DGRAM, v4 ? IPPROTO_ICMP : IPPROTO_ICMPV6)
        guard fd >= 0 else { return .unavailable }
        defer { close(fd) }
        var index = link.index
        var enabled: Int32 = 1
        // Darwin exposes IPV6_DONTFRAG only with the RFC 3542 C headers.
        let ipv6DontFragment: Int32 = 62
        let level = v4 ? IPPROTO_IP : IPPROTO_IPV6
        guard setsockopt(fd, level, v4 ? IP_BOUND_IF : IPV6_BOUND_IF, &index, 4) == 0,
              setsockopt(fd, level, v4 ? IP_DONTFRAG : ipv6DontFragment, &enabled, 4) == 0 else { return .unavailable }
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST
        hints.ai_family = v4 ? AF_INET : AF_INET6
        hints.ai_socktype = SOCK_DGRAM
        var destination: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, nil, &hints, &destination) == 0, let target = destination else { return .unavailable }
        defer { freeaddrinfo(target) }
        guard connect(fd, target.pointee.ai_addr, target.pointee.ai_addrlen) == 0 else { return .unavailable }
        let request = echo(size: size, family: family, token: .random(in: .min ... .max))
        let start = ProcessInfo.processInfo.systemUptime
        let sent = request.withUnsafeBytes { send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        guard sent == request.count else { return errno == EMSGSIZE ? .tooLarge : .unavailable }
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var buffer = [UInt8](repeating: 0, count: size + 1)
        while !Task.isCancelled {
            let ms = Int32(max(0, (start + 0.8 - ProcessInfo.processInfo.systemUptime) * 1000))
            guard ms > 0 else { break }
            let ready = poll(&event, 1, ms)
            if ready == 0 { break }
            if ready < 0 && errno == EINTR { continue }
            guard ready > 0 else { return .unavailable }
            let count = buffer.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
            if count < 0 && errno == EINTR { continue }
            guard count > 0 else { return .noReply }
            if matches(Array(buffer.prefix(count)), request: request, family: family) {
                return .reply(milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000)
            }
        }
        return .noReply
    }
}


extension PacketSizeTest {
    struct Quality: Equatable, Sendable {
        let replies: [Double]
        let noReplies: Int
        let errors: Int
        let jitter: Double?
        var average: Double? {
            replies.isEmpty ? nil : replies.reduce(0, +) / Double(replies.count)
        }

        init(_ outcomes: [Outcome]) {
            replies = outcomes.compactMap { if case .reply(let ms) = $0 { return ms }; return nil }
            noReplies = outcomes.filter { $0 == .noReply }.count
            errors = outcomes.count - replies.count - noReplies
            let differences = zip(replies, replies.dropFirst()).map { abs($0 - $1) }
            jitter = differences.isEmpty ? nil : differences.reduce(0, +) / Double(differences.count)
        }
    }

    static func verified(_ responses: [Outcome]) -> Bool {
        responses.count == 3 && responses.allSatisfy { if case .reply = $0 { return true }; return false }
    }
}


// A nonrecursive SOA question for the root has no user-provided host name.
// This tests the selected resolver's responsiveness, not recursive resolution.
enum RoutedDNSCheck {
    enum Result: Equatable, Sendable {
        case reply(code: Int, milliseconds: Double)
        case timeout, unavailable
    }

    static func query(_ id: UInt16) -> [UInt8] {
        [UInt8(id >> 8), UInt8(truncatingIfNeeded: id), 0, 0, 0, 1, 0, 0, 0, 0, 0, 0, 0, 0, 6, 0, 1]
    }

    static func responseCode(_ data: [UInt8], request: [UInt8]) -> Int? {
        guard request.count == 17, data.count >= request.count,
              data.prefix(2) == request.prefix(2), data[2] & 0xf8 == 0x80,
              data[4] == 0, data[5] == 1, data[12..<17] == request[12..<17] else { return nil }
        return Int(data[3] & 0x0f)
    }

    static func test(address: String, allowedServers: [String], routes: [RoutePrefix], link: TunnelLink) -> Result {
        guard link.index > 0, allowedServers.contains(address),
              let family = PacketSizeTest.family(of: address, routes: routes) else { return .unavailable }
        let v4 = family == .ipv4
        var hints = addrinfo()
        hints.ai_flags = AI_NUMERICHOST | AI_NUMERICSERV
        hints.ai_family = v4 ? AF_INET : AF_INET6
        hints.ai_socktype = SOCK_DGRAM
        var endpoint: UnsafeMutablePointer<addrinfo>?
        guard getaddrinfo(address, "53", &hints, &endpoint) == 0, let target = endpoint else { return .unavailable }
        defer { freeaddrinfo(target) }
        let fd = socket(hints.ai_family, SOCK_DGRAM, IPPROTO_UDP)
        guard fd >= 0 else { return .unavailable }
        defer { close(fd) }
        var index = link.index
        guard setsockopt(fd, v4 ? IPPROTO_IP : IPPROTO_IPV6, v4 ? IP_BOUND_IF : IPV6_BOUND_IF, &index, 4) == 0,
              connect(fd, target.pointee.ai_addr, target.pointee.ai_addrlen) == 0 else { return .unavailable }
        let message = query(.random(in: .min ... .max))
        let start = ProcessInfo.processInfo.systemUptime
        guard message.withUnsafeBytes({ send(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }) == message.count else {
            return .unavailable
        }
        var event = pollfd(fd: fd, events: Int16(POLLIN), revents: 0)
        var bytes = [UInt8](repeating: 0, count: 512)
        let result = poll(&event, 1, 1500)
        guard result > 0 else { return result == 0 ? .timeout : .unavailable }
        let count = bytes.withUnsafeMutableBytes { recv(fd, $0.baseAddress, $0.count, MSG_DONTWAIT) }
        guard count > 0, let code = responseCode(Array(bytes.prefix(count)), request: message) else { return .unavailable }
        return .reply(code: code, milliseconds: (ProcessInfo.processInfo.systemUptime - start) * 1000)
    }
}
