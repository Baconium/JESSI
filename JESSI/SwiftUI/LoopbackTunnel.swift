import Darwin
import Foundation

nonisolated struct LoopbackTunnel: Equatable {
    let interface: String
    let peerAddress: String
    var usesWireGuard = false
}

nonisolated enum LoopbackTunnelDetector {
    static let deviceIPKey = "jessi.jit.deviceIP"
    private static let legacyPeerAddress = "10.7.0.1"
    private static let wireGuardAddress: UInt32 = 0x0A07000A

    struct Tunnel {
        let name: String
        let address: UInt32
        let netmask: UInt32
        let destination: UInt32?

        var usesWireGuard: Bool { address == wireGuardAddress }
    }

    static var configuredPeerAddress: String? {
        let value = UserDefaults.standard.string(forKey: deviceIPKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return parse(value).map(format)
    }

    static var configurationError: String? {
        let value = UserDefaults.standard.string(forKey: deviceIPKey)?.trimmingCharacters(in: .whitespacesAndNewlines) ?? ""
        return value.isEmpty || configuredPeerAddress != nil ? nil : "device ip must be a valid IPv4 address"
    }

    static func find(probeTimeout: TimeInterval = 0.75) -> LoopbackTunnel? {
        let tunnels = activeTunnels().sorted { $0.usesWireGuard && !$1.usesWireGuard }
        let configured = configuredPeerAddress.flatMap(parse)
        if let tunnel = tunnels.first(where: \.usesWireGuard) {
            return LoopbackTunnel(interface: tunnel.name, peerAddress: configured.map(format) ?? legacyPeerAddress, usesWireGuard: true)
        }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, probeTimeout) * 4
        discovery: for tunnel in tunnels {
            for peer in candidatePeers(of: tunnel, configured: configured) {
                let remaining = deadline - ProcessInfo.processInfo.systemUptime
                if remaining <= 0 { break discovery }
                if loopsBack(to: peer, timeout: min(probeTimeout, remaining)) {
                    return LoopbackTunnel(interface: tunnel.name, peerAddress: format(peer), usesWireGuard: tunnel.usesWireGuard)
                }
            }
        }

        if let configured, let tunnel = tunnels.first {
            return LoopbackTunnel(interface: tunnel.name, peerAddress: format(configured), usesWireGuard: tunnel.usesWireGuard)
        }
        if let tunnel = tunnels.first(where: { $0.address >> 16 == 0x0A07 }) {
            return LoopbackTunnel(interface: tunnel.name, peerAddress: legacyPeerAddress, usesWireGuard: tunnel.usesWireGuard)
        }
        return nil
    }

    private static func activeTunnels() -> [Tunnel] {
        var list: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&list) == 0, let first = list else { return [] }
        defer { freeifaddrs(list) }
        var tunnels: [Tunnel] = []
        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let entry = cursor {
            defer { cursor = entry.pointee.ifa_next }
            let name = String(cString: entry.pointee.ifa_name)
            guard let address = ipv4(entry.pointee.ifa_addr),
                  (entry.pointee.ifa_flags & UInt32(IFF_UP)) != 0,
                  (entry.pointee.ifa_flags & UInt32(IFF_POINTOPOINT)) != 0 || name.hasPrefix("utun") || name.hasPrefix("ipsec") else { continue }
            tunnels.append(Tunnel(name: name, address: address,
                                  netmask: ipv4(entry.pointee.ifa_netmask) ?? UInt32.max,
                                  destination: ipv4(entry.pointee.ifa_dstaddr)))
        }
        return tunnels
    }

    static func candidatePeers(of tunnel: Tunnel, configured: UInt32? = nil) -> [UInt32] {
        var peers: [UInt32] = []
        func append(_ peer: UInt32?) {
            guard let peer, peer != 0, peer != UInt32.max, peer != tunnel.address, !peers.contains(peer) else { return }
            peers.append(peer)
        }
        append(configured)
        append(tunnel.destination)
        if tunnel.address >> 16 == 0x0A07 { 
            append(parse(legacyPeerAddress))
            }
        if tunnel.netmask == UInt32.max - 1 {
            append(tunnel.address ^ 1)
        } else if tunnel.netmask != UInt32.max {
            let network = tunnel.address & tunnel.netmask
            append(network | 1)
            if tunnel.address == (network | 1) { append(network | 2) }
        }
        if tunnel.address & 0xFF < 0xFE { append(tunnel.address + 1) }
        if tunnel.address & 0xFF > 1 { append(tunnel.address - 1) }
        return peers
    }

    static func loopsBack(to address: UInt32, timeout: TimeInterval) -> Bool {
        let receiver = socket(AF_INET, SOCK_DGRAM, 0)
        guard receiver >= 0 else { return false }
        defer { Darwin.close(receiver) }
        var local = sockaddr_in()
        local.sin_len = UInt8(MemoryLayout<sockaddr_in>.size)
        local.sin_family = sa_family_t(AF_INET)
        let bound = withUnsafePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { bind(receiver, $0, socklen_t(MemoryLayout<sockaddr_in>.size)) }
        }
        guard bound == 0 else { return false }
        var length = socklen_t(MemoryLayout<sockaddr_in>.size)
        let named = withUnsafeMutablePointer(to: &local) {
            $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { getsockname(receiver, $0, &length) }
        }
        guard named == 0 else { return false }

        let sender = socket(AF_INET, SOCK_DGRAM, 0)
        guard sender >= 0 else { return false }
        defer { Darwin.close(sender) }
        var target = local
        target.sin_addr.s_addr = address.bigEndian
        let nonce = Array(UUID().uuidString.utf8)
        let sent = nonce.withUnsafeBytes { bytes in
            withUnsafePointer(to: &target) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    sendto(sender, bytes.baseAddress, bytes.count, 0, $0, socklen_t(MemoryLayout<sockaddr_in>.size))
                }
            }
        }
        guard sent == nonce.count else { return false }
        let deadline = ProcessInfo.processInfo.systemUptime + max(0, timeout)
        repeat {
            var pending = pollfd(fd: receiver, events: Int16(POLLIN), revents: 0)
            let milliseconds = Int32(min(max(0, deadline - ProcessInfo.processInfo.systemUptime) * 1000, Double(Int32.max)))
            guard poll(&pending, 1, milliseconds) > 0 else { return false }
            var source = sockaddr_in()
            var sourceLength = socklen_t(MemoryLayout<sockaddr_in>.size)
            var buffer = [UInt8](repeating: 0, count: nonce.count + 1)
            let received = withUnsafeMutablePointer(to: &source) {
                $0.withMemoryRebound(to: sockaddr.self, capacity: 1) { recvfrom(receiver, &buffer, buffer.count, MSG_DONTWAIT, $0, &sourceLength) }
            }
            if received == nonce.count, source.sin_addr.s_addr == target.sin_addr.s_addr,
               Array(buffer.prefix(received)) == nonce { return true }
        } while ProcessInfo.processInfo.systemUptime < deadline
        return false
    }

    private static func ipv4(_ address: UnsafeMutablePointer<sockaddr>?) -> UInt32? {
        guard let address, address.pointee.sa_family == UInt8(AF_INET) else { return nil }
        return address.withMemoryRebound(to: sockaddr_in.self, capacity: 1) { UInt32(bigEndian: $0.pointee.sin_addr.s_addr) }
    }

    static func parse(_ value: String) -> UInt32? {
        var address = in_addr()
        guard inet_pton(AF_INET, value, &address) == 1 else { return nil }
        return UInt32(bigEndian: address.s_addr)
    }

    static func format(_ address: UInt32) -> String {
        "\(address >> 24 & 0xFF).\(address >> 16 & 0xFF).\(address >> 8 & 0xFF).\(address & 0xFF)"
    }
}
