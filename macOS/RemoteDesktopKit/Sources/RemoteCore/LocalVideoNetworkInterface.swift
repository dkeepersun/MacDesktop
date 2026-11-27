import Darwin
import Foundation
import SystemConfiguration

package struct LocalICECandidates: Sendable {
    private struct Endpoint: Hashable, Sendable {
        let foundation: String
        let address: String
        let port: UInt16
        let transport: String
        let type: ICECandidateType

        init(foundation: String, address: String, port: UInt16, transport: String, type: ICECandidateType) {
            self.foundation = foundation
            self.address = address
            self.port = port
            self.transport = transport
            self.type = type
        }

        init?(statistics: [String: NSObject]) {
            guard let foundation = statistics["foundation"] as? String,
                  let address = statistics["address"] as? String,
                  let portNumber = statistics["port"] as? NSNumber,
                  let port = UInt16(exactly: portNumber.intValue),
                  let transport = statistics["protocol"] as? String,
                  let name = statistics["candidateType"] as? String,
                  let type = ICECandidateType(rawValue: name)
            else { return nil }
            self.init(foundation: foundation, address: address, port: port, transport: transport, type: type)
        }
    }

    private struct Candidate: Hashable, Sendable {
        let endpoint: Endpoint
        let networkID: UInt16

        init?(sdp: String) {
            let fields = sdp.split(separator: " ")
            guard fields.count >= 8, fields[0].hasPrefix("candidate:"),
                  let port = UInt16(fields[5]), let type = ICECandidateType(sdp: sdp),
                  let index = stride(from: 8, to: fields.count - 1, by: 2).first(where: { fields[$0] == "network-id" }),
                  let networkID = UInt16(fields[index + 1]), networkID != 0
            else { return nil }
            endpoint = Endpoint(
                foundation: String(fields[0].dropFirst("candidate:".count)), address: String(fields[4]),
                port: port, transport: fields[2].lowercased(), type: type
            )
            self.networkID = networkID
        }
    }

    private var candidates: Set<Candidate> = []

    package init() {}

    package mutating func add(_ sdp: String) {
        if let candidate = Candidate(sdp: sdp) { candidates.insert(candidate) }
    }

    package mutating func remove(_ sdp: String) {
        if let candidate = Candidate(sdp: sdp) { candidates.remove(candidate) }
    }

    package func networkInterface(
        for candidate: [String: NSObject], matchingAddress: (String) -> VideoNetworkInterface?
    ) -> VideoNetworkInterface? {
        for key in ["networkAdapterType", "networkType"] {
            if let value = candidate[key] as? String, let type = VideoNetworkInterface(rawValue: value) { return type }
        }
        if candidate["candidateType"] as? String == ICECandidateType.relay.rawValue {
            return relayInterface(for: candidate, matchingAddress: matchingAddress)
        }
        for key in ["relatedAddress", "address"] {
            if let address = candidate[key] as? String, let type = matchingAddress(address) { return type }
        }
        return nil
    }

    private func relayInterface(
        for statistics: [String: NSObject], matchingAddress: (String) -> VideoNetworkInterface?
    ) -> VideoNetworkInterface? {
        // TURN's related address can be a NAT mapping. libwebrtc assigns candidates
        // on the same local network the same SDP network-id.
        guard let endpoint = Endpoint(statistics: statistics) else { return nil }
        let networks = Set(candidates.lazy.filter { $0.endpoint == endpoint }.map(\.networkID))
        guard networks.count == 1, let network = networks.first else { return nil }
        let addresses = Set(candidates.lazy.filter {
            $0.networkID == network && $0.endpoint.type == .host
        }.map(\.endpoint.address))
        let interfaces = Set(addresses.compactMap(matchingAddress))
        return interfaces.count == 1 ? interfaces.first : nil
    }
}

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
            if let ip = interface.ifa_addr, let numeric = numericIP(ip), numeric.split(separator: "%").first == address {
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

private func numericIP(_ address: UnsafePointer<sockaddr>) -> String? {
    guard address.pointee.sa_family == AF_INET || address.pointee.sa_family == AF_INET6 else { return nil }
    var host = [CChar](repeating: 0, count: Int(NI_MAXHOST))
    guard getnameinfo(address, socklen_t(address.pointee.sa_len), &host, socklen_t(host.count), nil, 0, NI_NUMERICHOST) == 0
    else { return nil }
    return String(decoding: host.prefix { $0 != 0 }.map(UInt8.init(bitPattern:)), as: UTF8.self)
}
