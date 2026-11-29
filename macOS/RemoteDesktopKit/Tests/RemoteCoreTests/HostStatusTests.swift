import Foundation
import RemoteCore
import Testing

@Test func deviceListCarriesWhatTheHostReported() throws {
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "signaling/device-list-host-status.json"))
    let message = try JSONDecoder().decode(SignalingMessage.self, from: data)
    guard case let .deviceList(devices) = message.payload else { Issue.record("not a device list"); return }
    let host = try #require(devices.last)
    #expect(host.status == [.screenLocked, .accessibilityMissing, .inSession])
    #expect(host.inUseBy == DeviceReference(name: "MacBook Air", installationID: "controller-2"))
    #expect(devices.first?.status == [])
    #expect(devices.first?.inUseBy == nil)
}

@Test func unknownOrMalformedHostStatusIsIgnored() throws {
    let json = #"""
    {"type":"deviceList","devices":[
      {"role":"host","name":"Mac mini","installationId":"host-1","online":true,
       "status":["somethingNewer","screenLocked"],"inUseBy":{"name":"MacBook"}},
      {"role":"host","name":"Mac Studio","installationId":"host-2","online":true,"status":"screenLocked","inUseBy":7}
    ]}
    """#
    let message = try JSONDecoder().decode(SignalingMessage.self, from: Data(json.utf8))
    guard case let .deviceList(devices) = message.payload else { Issue.record("not a device list"); return }
    #expect(devices.map(\.status) == [[.screenLocked], []])
    #expect(devices.map(\.inUseBy) == [nil, nil])
    #expect(devices.map(\.online) == [true, true])
}

/// The device as controllers that predate DKS-276 decode it.
private struct DeviceBeforeHostStatus: Decodable, Equatable {
    let role: String
    let name: String
    let installationId: String
    let online: Bool
}

@Test func controllersThatPredateHostStatusStillReadTheDeviceList() throws {
    struct List: Decodable { let devices: [DeviceBeforeHostStatus] }
    let data = try Data(contentsOf: protocolFixtureRoot.appending(path: "signaling/device-list-host-status.json"))
    let list = try JSONDecoder().decode(List.self, from: data)
    #expect(list.devices.last == DeviceBeforeHostStatus(
        role: "host", name: "Mac mini", installationId: "host-1", online: true
    ))
}

@Test func hostStateCarriesTheStatusCodes() throws {
    let message = SignalingMessage(.hostState(status: [.localUserActive, .screenRecordingMissing]))
    let json = try JSONSerialization.jsonObject(with: JSONEncoder().encode(message)) as? [String: Any]
    #expect(json?["type"] as? String == "hostState")
    #expect(json?["status"] as? [String] == ["localUserActive", "screenRecordingMissing"])
    #expect(json?.keys.contains("protocolVersion") == false)
}
