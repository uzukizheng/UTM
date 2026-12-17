// SPDX-License-Identifier: GPL-3.0-or-later

import Darwin
import Foundation

/// A private /30, scoped to one virtual Ethernet link for its entire lifetime.
/// IPv4 arithmetic and the C bridge both use host byte order.
struct UTMFlClashSubnet: Equatable, Sendable {
    typealias Block = ClosedRange<UInt32>
    private static let pools: [Block] = [
        0xc0a87f00...0xc0a8ffff, // 192.168.127.0 first for existing guests
        0xc0a80000...0xc0a87eff,
        0xac100000...0xac1fffff, // 172.16.0.0/12
        0x0a000000...0x0affffff  // 10.0.0.0/8
    ]

    let network: UInt32
    var cidr: String { Self.address(network) + "/30" }
    var gateway: String { Self.address(network + 1) }
    var guest: String { Self.address(network + 2) }

    private static func address(_ ip: UInt32) -> String {
        [24, 16, 8, 0].map { String((ip >> $0) & 255) }.joined(separator: ".")
    }

    static func parse(_ text: String) throws -> Self {
        let parts = text.trimmingCharacters(in: .whitespacesAndNewlines).split(separator: "/", omittingEmptySubsequences: false)
        var ip = in_addr()
        guard parts.count == 2, parts[1] == "30", !parts[0].contains("\0"),
              String(parts[0]).withCString({ inet_pton(AF_INET, $0, &ip) }) == 1 else {
            throw UTMFlClashError.invalidSubnet
        }
        let network = UInt32(bigEndian: ip.s_addr)
        guard network & 3 == 0, pools.contains(where: { $0.contains(network) }) else {
            throw UTMFlClashError.invalidSubnet
        }
        return Self(network: network)
    }

    static func select(_ manual: String?, avoiding occupied: [Block]) throws -> Self {
        if let manual {
            let subnet = try parse(manual)
            let range = subnet.network...(subnet.network + 3)
            guard !occupied.contains(where: { range.overlaps($0) }) else {
                throw UTMFlClashError.subnetConflict
            }
            return subnet
        }

        // Skip a whole occupied prefix at once, even if a VPN owns an entire private range.
        let sorted = occupied.sorted { $0.lowerBound < $1.lowerBound }
        for pool in pools {
            var base = pool.lowerBound
            for block in sorted where block.upperBound >= base {
                if block.lowerBound > base + 3 { break }
                base = (min(block.upperBound, pool.upperBound) + 4) & ~3
                if base > pool.upperBound { break }
            }
            if base <= pool.upperBound { return Self(network: base) }
        }
        throw UTMFlClashError.noFreeSubnet
    }

    static func select(_ manual: String?, interfaces: [Block], routes: [Block]) throws -> Self {
        do {
            return try select(manual, avoiding: interfaces + routes)
        } catch {
            // If broad enterprise VPN summary routes (/8../16) cover every RFC 1918 pool,
            // fall back to avoiding active local interfaces and narrower (/17../32) routes;
            // the /30 link lives solely on an in-process UnixDatagram pair.
            let specificRoutes = routes.filter { $0.upperBound - $0.lowerBound < 0xffff }
            guard specificRoutes.count < routes.count else { throw error }
            return try select(manual, avoiding: interfaces + specificRoutes)
        }
    }

    static func resolve(_ manual: String?) throws -> Self {
        try select(manual, interfaces: interfaceBlocks(), routes: routeBlocks())
    }

    private static func interfaceBlocks() throws -> [Block] {
        var first: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&first) == 0, let first else { throw UTMFlClashError.hostNetworks }
        defer { freeifaddrs(first) }
        func ipv4(_ ptr: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
            guard let ptr, ptr.pointee.sa_family == AF_INET else { return nil }
            return ptr.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
        }
        var result: [Block] = []
        for entry in sequence(first: first, next: { $0.pointee.ifa_next }) {
            let item = entry.pointee
            guard item.ifa_flags & UInt32(IFF_UP) != 0, let ip = ipv4(item.ifa_addr) else { continue }
            let reported = ipv4(item.ifa_netmask) ?? UInt32.max
            let mask = reported > 0x80000000 ? reported : UInt32.max
            result.append((ip & mask)...(ip | ~mask))
            if item.ifa_flags & UInt32(IFF_POINTOPOINT) != 0, let peer = ipv4(item.ifa_dstaddr) {
                result.append(peer...peer)
            }
        }
        return result
    }

    private static func routeBlocks() throws -> [Block] {
        var mib: [Int32] = [CTL_NET, PF_ROUTE, 0, AF_INET, NET_RT_DUMP, 0]
        for _ in 0..<3 {
            var count = 0
            guard sysctl(&mib, 6, nil, &count, nil, 0) == 0 else { break }
            count += 4096
            var data = Data(count: count)
            let status = data.withUnsafeMutableBytes { bytes in
                sysctl(&mib, 6, bytes.baseAddress, &count, nil, 0)
            }
            if status == 0 {
                data.count = count
                return try parseRoutes(data)
            }
            if errno != ENOMEM { break }
        }
        throw UTMFlClashError.hostNetworks
    }

    // Darwin packs variable-length sockaddrs in bit order on four-byte boundaries.
    // Netmasks may omit their family and trailing zero octets.
    static func parseRoutes(_ data: Data) throws -> [Block] {
        var result: [Block] = []
        let header = MemoryLayout<rt_msghdr>.size
        var offset = data.startIndex
        while offset < data.endIndex {
            guard offset + header <= data.endIndex else { throw UTMFlClashError.hostNetworks }
            var message = rt_msghdr()
            _ = withUnsafeMutableBytes(of: &message) { data.copyBytes(to: $0, from: offset..<(offset + header)) }
            let end = offset + Int(message.rtm_msglen)
            guard end >= offset + header, end <= data.endIndex else { throw UTMFlClashError.hostNetworks }
            var cursor = offset + header
            offset = end
            guard message.rtm_flags & RTF_UP != 0 else { continue }
            var destination: UInt32?
            var mask: UInt32 = message.rtm_flags & RTF_HOST != 0 ? .max : 0
            for slot in 0...Int(RTAX_NETMASK) where message.rtm_addrs & (1 << slot) != 0 {
                guard cursor < end else { throw UTMFlClashError.hostNetworks }
                let length = Int(data[cursor])
                guard cursor + length <= end else { throw UTMFlClashError.hostNetworks }
                let bytes = data[cursor..<(cursor + length)]
                cursor += max(4, (length + 3) & ~3)
                var address: UInt32 = 0
                for (index, octet) in bytes.dropFirst(4).prefix(4).enumerated() {
                    address |= UInt32(octet) << (24 - index * 8)
                }
                if slot == RTAX_DST, length >= 8, bytes[bytes.startIndex + 1] == AF_INET {
                    destination = address
                } else if slot == RTAX_NETMASK, message.rtm_flags & RTF_HOST == 0 {
                    mask = address
                }
            }
            // A default route or split-default VPN catch-all routes (/1../7) describe egress, not a local subnet.
            guard let ip = destination, mask >= 0xff000000 else { continue }
            result.append((ip & mask)...(ip | ~mask))
        }
        return result
    }
}
