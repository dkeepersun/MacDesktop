import Darwin
import SystemConfiguration

extension VideoNetworkInterface {
    // libwebrtc may report an unknown adapter for macOS en* interfaces.
    static func matching(address: String) -> Self? {
        let address = address.split(separator: "%").first
        var interfaces: UnsafeMutablePointer<ifaddrs>?
        guard getifaddrs(&interfaces) == 0, let interfaces else { return nil }
        defer { freeifaddrs(interfaces) }

        var names = Set<String>()
        for entry in sequence(first: interfaces, next: { $0.pointee.ifa_next }) {
            let interface = entry.pointee
            guard let ip = interface.ifa_addr, ip.pointee.sa_family == AF_INET || ip.pointee.sa_family == AF_INET6
            else { continue }
            var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
            guard getnameinfo(ip, socklen_t(ip.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
            else { continue }
            let numeric = String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
            if numeric.split(separator: "%").first == address {
                names.insert(String(cString: interface.ifa_name))
            }
        }

        guard names.count == 1, let name = names.first,
              let networkInterfaces = SCNetworkInterfaceCopyAll() as? [SCNetworkInterface],
              let interface = networkInterfaces.first(where: { SCNetworkInterfaceGetBSDName($0) as String? == name })
        else { return nil }
        let type = SCNetworkInterfaceGetInterfaceType(interface) as String?
        if type == kSCNetworkInterfaceTypeIEEE80211 as String { return .wifi }
        if type == kSCNetworkInterfaceTypeEthernet as String { return .ethernet }
        return nil
    }
}
