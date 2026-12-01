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
    #expect(controller.hostCardStatus(for: busy).map(\.label) == ["正在更新", "MacBook Air 正在使用", "已锁屏"])

    // The other labels are only hints and leave 「连接」 enabled.
    for status in HostStatus.allCases where status != .updating {
        let other = host([status], inUseBy: DeviceReference(name: "MacBook Air", installationID: "controller-2"))
        #expect(controller.hostCardStatus(for: other).allSatisfy { !$0.blocksConnecting }, "\(status)")
    }
}

/// DKS-543: the card shows one short sentence; 「详情」 has the whole hint, which says at least as much.
@Test @MainActor func everyCardStatusHasOneShortSentenceForTheCard() {
    let controller = makeController()
    for status in HostStatus.allCases {
        let card = controller.hostCardStatus(for: host([status], inUseBy: DeviceReference(
            name: "MacBook Air", installationID: "controller-2"
        )))
        for item in card {
            #expect(item.summary.filter { $0 == "。" }.count == 1 && item.summary.hasSuffix("。"), "\(status)")
            #expect(item.summary.count <= 20, "\(status): \(item.summary)")
            #expect(item.hint.count > item.summary.count, "\(status)")
        }
    }
    let locked = controller.hostCardStatus(for: host([.screenLocked]))
    #expect(locked.first?.summary == "要有人在 Mac mini 上解锁。")
    #expect(locked.first?.hint.contains("「系统设置 › 锁屏」") == true)
}

/// DKS-592: every label a card shows is a `HostCardStatus.Label` or ends in `inUseSuffix`, which is how the screenshot
/// tests find the labels whose contrast they check; and each `Label` shows for some status.
@Test @MainActor func everyCardLabelIsOneTheScreenshotsFind() {
    let controller = makeController()
    let inUse = HostCardStatus.inUseLabel(by: "MacBook Air")
    var shown = Set<String>()
    for status in HostStatus.allCases {
        let card = controller.hostCardStatus(for: host([status], inUseBy: DeviceReference(
            name: "MacBook Air", installationID: "controller-2"
        )))
        for label in card.map(\.label) {
            #expect(HostCardStatus.Label(rawValue: label) != nil || label == inUse, "\(status)：「\(label)」")
            shown.insert(label)
        }
    }
    #expect(Set(HostCardStatus.Label.allCases.map(\.rawValue)).union([inUse]) == shown)
    #expect(inUse == "MacBook Air 正在使用")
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
