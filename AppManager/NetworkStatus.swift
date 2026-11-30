import Foundation
import Darwin

enum NetworkStatus {
    struct TunnelStatus: Equatable, Sendable {
        let isConnected: Bool
        let displayIP: String?

        static let disconnected = TunnelStatus(isConnected: false, displayIP: nil)
    }

    private struct TunnelPair {
        let local: String
        let peer: String?
        let interfaceName: String
    }

    static func currentTunnelStatus() -> TunnelStatus {
        let pairs = tunnelPairs()
        guard !pairs.isEmpty else { return .disconnected }
        let displayIP = pairs.first(where: { $0.peer != nil })?.peer ?? pairs.first?.local
        return TunnelStatus(isConnected: true, displayIP: displayIP)
    }

    static func loopbackVPNUp() -> Bool {
        currentTunnelStatus().isConnected
    }

    private static func tunnelPairs() -> [TunnelPair] {
        var result: [TunnelPair] = []
        var interfaceList: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaceList) == 0, let first = interfaceList else { return [] }
        defer { freeifaddrs(interfaceList) }

        var current: UnsafeMutablePointer<ifaddrs>? = first
        while let interface = current {
            defer { current = interface.pointee.ifa_next }
            let name = String(cString: interface.pointee.ifa_name)
            guard isTunnelInterface(name),
                  let address = interface.pointee.ifa_addr,
                  address.pointee.sa_family == sa_family_t(AF_INET),
                  let local = numericHost(address),
                  isLoopbackRange(local) else { continue }

            var peer: String?
            if let destination = interface.pointee.ifa_dstaddr,
               destination.pointee.sa_family == sa_family_t(AF_INET),
               let candidate = numericHost(destination),
               isLoopbackRange(candidate), candidate != local {
                peer = candidate
            }
            result.append(TunnelPair(local: local, peer: peer, interfaceName: name))
        }
        return result
    }

    private static func numericHost(_ address: UnsafeMutablePointer<sockaddr>) -> String? {
        var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
        let length = socklen_t(MemoryLayout<sockaddr_in>.size)
        guard getnameinfo(address, length, &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0 else {
            return nil
        }
        let bytes = host.prefix { $0 != 0 }.map { UInt8(bitPattern: $0) }
        return String(decoding: bytes, as: UTF8.self)
    }

    private static func isTunnelInterface(_ name: String) -> Bool {
        name.hasPrefix("utun") || name.hasPrefix("ipsec") || name.hasPrefix("tap") || name.hasPrefix("ppp")
    }

    private static func isLoopbackRange(_ ip: String) -> Bool {
        ip.hasPrefix("10.7.")
    }
}
