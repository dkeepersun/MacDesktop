import Foundation
import RemoteCore
import Testing

@Test func localInterfaceDiagnosticsUseEvidenceForTheSelectedCandidate() {
    let interfaces: [String: VideoNetworkInterface] = ["192.168.1.20": .ethernet, "198.51.100.20": .wifi]
    let match: (String) -> VideoNetworkInterface? = { interfaces[$0] }
    let direct: [String: NSObject] = [
        "candidateType": "host" as NSString, "address": "192.168.1.20" as NSString,
    ]
    var relay: [String: NSObject] = [
        "candidateType": "relay" as NSString, "foundation": "351" as NSString,
        "protocol": "udp" as NSString, "address": "203.0.113.10" as NSString,
        "port": 49162 as NSNumber, "relatedAddress": "198.51.100.20" as NSString,
    ]
    let allocation = "candidate:351 1 udp 41754367 203.0.113.10 49162 typ relay raddr 198.51.100.20 rport 55201 generation 0 network-id 2"
    var candidates = LocalICECandidates()
    candidates.add("candidate:12 1 udp 2122194687 192.168.1.20 51201 typ host generation 0 network-id 2")
    candidates.add(allocation)
    candidates.add(allocation)

    #expect(candidates.networkInterface(for: direct, matchingAddress: match) == .ethernet)
    #expect(candidates.networkInterface(for: relay, matchingAddress: match) == .ethernet)
    candidates.remove(allocation)
    #expect(candidates.networkInterface(for: relay, matchingAddress: match) == nil)
    relay["networkAdapterType"] = "wifi" as NSString
    #expect(candidates.networkInterface(for: relay, matchingAddress: match) == .wifi)
}
