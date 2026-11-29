import Foundation
import RemoteCore
import Testing

@Test func shareCodesAreTypedTheSameWayTheGoServiceReadsThem() {
    #expect(ShareCode.formatted("7k3m q9td 2xwb") == "7K3M-Q9TD-2XWB")
    #expect(ShareCode.formatted("7K3M-Q9TD-2XWB") == "7K3M-Q9TD-2XWB")
    // I, L and O read as 1, 1 and 0, like Crockford's base32 and the Go service.
    #expect(ShareCode.normalized("o1il-2345-6789") == "011123456789")
    for input in ["", "7K3M-Q9TD-2XW", "7K3M-Q9TD-2XWBB", "7K3M-Q9TD-2XWU", "7K3M_Q9TD_2XWB"] {
        #expect(ShareCode.normalized(input) == nil, "\(input)")
    }
}

@Test func sharedHostCodesBelongToOneAccountOnOneGoService() {
    let codes = SharedHostCodes(accountID: "B", serverAddress: "https://desktop.example:9443",
                                entries: [.init(code: "7K3M-Q9TD-2XWB", hostInstallationID: "host-1")])
    let credential = { (account: String, server: String) in
        StoredDeviceCredential(credential: "c", accountID: account, email: "guest@example.com", serverAddress: server)
    }
    #expect(codes.belong(to: credential("B", "https://desktop.example:9443")))
    #expect(!codes.belong(to: credential("A", "https://desktop.example:9443")))
    #expect(!codes.belong(to: credential("B", "https://other.example:9443")))
    // They keep across launches.
    let store = MemoryShareCodeStore<SharedHostCodes>()
    store.save(codes)
    #expect(store.load() == codes)
}

@Test func registrationsCarryNoShareCode() throws {
    // Every device signs in (DKS-508): a share code is only ever sent on a signed-in connection.
    let registration = SignalingMessage(.registerController(name: "MacBook", installationID: "controller-1"),
                                        sessionResume: SessionResume(), deviceCredential: "credential")
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(registration)) as? [String: Any]
    #expect(json?.keys.contains("shareCode") == false)
    let use = try JSONSerialization.jsonObject(with: JSONEncoder().encode(
        SignalingMessage(.useShareCode(code: "7K3M-Q9TD-2XWB"))
    )) as? [String: Any]
    #expect(use?["code"] as? String == "7K3M-Q9TD-2XWB")
    #expect(use?.keys.contains("protocolVersion") == false)
}

@Test func aSharedHostIsMarkedInTheDeviceList() throws {
    let json = #"{"type":"deviceList","devices":[{"role":"host","name":"Mac mini","installationId":"host-1","#
        + #""online":true,"shared":true},{"role":"host","name":"iMac","installationId":"host-2","online":true}]}"#
    let message = try JSONDecoder().decode(SignalingMessage.self, from: Data(json.utf8))
    guard case let .deviceList(devices) = message.payload else {
        Issue.record("not a device list: \(message.payload)")
        return
    }
    #expect(devices.map(\.shared) == [true, false])
}
