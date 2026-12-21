import Foundation
import Network

struct LANAddress {
    let interface: String
    let ip: String
    let priority: Int
}

enum LocalNetwork {
    /// 取本机所有可用的局域网 IPv4，排除回环和蜂窝网络（10.x CGNAT）。
    static func addresses() -> [LANAddress] {
        var result: [LANAddress] = []
        var addrs: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&addrs) == 0, let first = addrs else { return result }
        defer { freeifaddrs(addrs) }

        var cursor: UnsafeMutablePointer<ifaddrs>? = first
        while let current = cursor {
            let ifa = current.pointee
            let flags = Int32(ifa.ifa_flags)
            let name = String(cString: ifa.ifa_name)
            let isUp = (flags & IFF_UP) == IFF_UP
            let isLoop = (flags & IFF_LOOPBACK) == IFF_LOOPBACK

            if isUp && !isLoop, let sa = ifa.ifa_addr, sa.pointee.sa_family == UInt8(AF_INET) {
                var sin = sockaddr_in()
                memcpy(&sin, sa, MemoryLayout<sockaddr_in>.size)
                let ip = String(cString: inet_ntoa(sin.sin_addr))
                // 蜂窝网络常给 10.x 私网地址，Kindle 无法路由到，直接跳过。
                let isCellular = name.hasPrefix("pdp_ip") || name.hasPrefix("utun") || name.hasPrefix("ipsec")
                let isCGNAT = ip.hasPrefix("10.")
                if !isCellular && !isCGNAT {
                    let priority: Int
                    if name.hasPrefix("en") { priority = 0 }
                    else if name.hasPrefix("bridge") { priority = 1 }   // 个人热点
                    else if name.hasPrefix("ap") { priority = 2 }
                    else { priority = 3 }
                    result.append(LANAddress(interface: name, ip: ip, priority: priority))
                }
            }
            cursor = ifa.ifa_next
        }
        return result.sorted { $0.priority == $1.priority ? $0.interface < $1.interface : $0.priority < $1.priority }
    }

    /// 给 Kindle 用的完整地址列表，例如 http://192.168.1.8:8080
    static func lanURLs(port: Int) -> [String] {
        let suffix = port == 80 ? "" : ":\(port)"
        var seen = Set<String>()
        return addresses().compactMap {
            let url = "http://\($0.ip)\(suffix)"
            guard seen.insert(url).inserted else { return nil }
            return url
        }
    }

    static func preferredIP() -> String? { addresses().first?.ip }
}
