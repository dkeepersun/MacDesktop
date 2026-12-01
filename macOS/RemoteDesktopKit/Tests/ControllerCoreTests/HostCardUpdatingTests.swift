import ControllerCore
import Foundation
import RemoteCore
import Testing

// MARK: - A host that installs an update (DKS-504)

@MainActor private func makeController() -> ControllerSessionEngine {
    ControllerSessionEngine(
        name: "MacBook", installationID: "install-1",
        makePeer: { _, _ in throw CancellationError() }, makeConnection: { _ in nil }
    )
}

private func host(_ status: [HostStatus], inUseBy: DeviceReference? = nil) -> Device {
    Device(role: .host, name: "Mac mini", installationID: "mini-1", online: true, status: status, inUseBy: inUseBy)
}

@Test @MainActor func updatingHostShowsItOnTheCardAndCannotBeConnected() {
    let controller = makeController()

    let card = controller.hostCardStatus(for: host([.updating]))
    #expect(card.map(\.label) == ["正在更新"])
    #expect(card.first?.hint.contains("重新上线") == true)
    #expect(card.first?.blocksConnecting == true)

    // It comes first, and the other labels still show.
    let busy = host([.screenLocked, .inSession, .updating],
                    inUseBy: DeviceReference(name: "MacBook Air", installationID: "controller-2"))
    #expect(controller.hostCardStatus(for: busy).map(\.label) == ["正在更新", "正被 MacBook Air 使用", "已锁屏"])

    // The other labels are only hints and leave 「连接」 enabled.
    for status in HostStatus.allCases where status != .updating {
        let other = host([status], inUseBy: DeviceReference(name: "MacBook Air", installationID: "controller-2"))
        #expect(controller.hostCardStatus(for: other).allSatisfy { !$0.blocksConnecting }, "\(status)")
    }
}

@Test func controllerIgnoresHostStatusCodesItDoesNotKnow() throws {
    let json = #"""
    {"type":"deviceList","devices":[
      {"role":"host","name":"Mac mini","installationId":"host-1","online":true,"status":["updating","somethingNewer"]}
    ]}
    """#
    let message = try JSONDecoder().decode(SignalingMessage.self, from: Data(json.utf8))
    guard case let .deviceList(devices) = message.payload else { Issue.record("not a device list"); return }
    #expect(devices.map(\.status) == [[.updating]])
}
