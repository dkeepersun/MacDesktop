import Foundation
import RemoteCore
import Testing

private let fixtureRoot = URL(filePath: #filePath)
    .deletingLastPathComponent().deletingLastPathComponent().deletingLastPathComponent()
    .deletingLastPathComponent().deletingLastPathComponent().appending(path: "protocol")

private func canonical(_ data: Data) throws -> Data {
    try JSONSerialization.data(withJSONObject: JSONSerialization.jsonObject(with: data), options: .sortedKeys)
}

@Test(arguments: [
    ("hostCaptureStatus", HostCaptureStatus(interruption: .screenLocked)),
    ("hostCaptureStatus-recovered", HostCaptureStatus(interruption: nil)),
    ("hostCaptureStatus-displayChange", HostCaptureStatus(interruption: nil, displayChange: .display)),
])
func hostCaptureStatusFixturesRoundTripThroughTheInputChannel(name: String, expected: HostCaptureStatus) throws {
    let data = try Data(contentsOf: fixtureRoot.appending(path: "input/\(name).json"))
    var receiver = InputChannelReceiver()
    guard case .hostCaptureStatus(let status)? = receiver.receive(data) else {
        Issue.record("Expected a capture status on the input channel")
        return
    }
    #expect(status == expected)
    #expect(try canonical(JSONEncoder().encode(status)) == canonical(data))
}

@Test func hostCaptureStatusFromANewerHostShowsAnUnknownReason() {
    var receiver = InputChannelReceiver()
    let data = Data(#"{"type":"hostCaptureStatus","interruption":"solarFlare"}"#.utf8)
    guard case .hostCaptureStatus(let status)? = receiver.receive(data) else {
        Issue.record("Dropped a capture status with an unknown reason")
        return
    }
    #expect(status.interruption == .other)
}

@Test func displayChangeFromANewerHostStillShowsThatTheDisplayChanged() {
    var receiver = InputChannelReceiver()
    let data = Data(#"{"type":"hostCaptureStatus","displayChange":"rotation"}"#.utf8)
    guard case .hostCaptureStatus(let status)? = receiver.receive(data) else {
        Issue.record("Dropped a capture status with an unknown display change")
        return
    }
    #expect(status == HostCaptureStatus(interruption: nil, displayChange: .other))
    #expect(HostDisplayChange.other.title == "Mac mini 的显示器有变化")
    #expect(HostDisplayChange.display.title == "Mac mini 的显示器已切换")
}

@Test(arguments: [
    #"{"type":"hostVideoDiagnostics","interruption":"screenLocked"}"#,
    #"{"type":"sessionVideo","interruption":"screenLocked"}"#,
    #"{"interruption":"screenLocked"}"#,
    #"{"type":"hostCaptureStatus","interruption":7}"#,
])
func inputChannelIgnoresMalformedHostCaptureStatus(json: String) {
    var receiver = InputChannelReceiver()
    if case .hostCaptureStatus? = receiver.receive(Data(json.utf8)) {
        Issue.record("Accepted \(json)")
    }
}

@Test func everyCaptureInterruptionExplainsWhatToDoOnTheMacMini() {
    for interruption in HostCaptureInterruption.allCases {
        #expect(!interruption.title.isEmpty)
        #expect(!interruption.guidance.isEmpty)
    }
    #expect(HostCaptureInterruption.screenLocked.title == "Mac mini 已锁屏")
    #expect(HostCaptureInterruption.screenRecordingRevoked.guidance.contains("点「允许」"))
    #expect(HostCaptureInterruption.screenRecordingNeedsRestart.guidance.contains("重启主机"))
}

/// DKS-506: the privacy list shows the app's installed name, not the glossary term.
@Test func revokedScreenRecordingNamesTheHostAsThePrivacyListShowsIt() {
    #expect(HostCaptureInterruption.screenRecordingRevoked.guidance
        == "请在 Mac mini 上点「允许」，或在「系统设置 > 隐私与安全性 > 录屏与系统录音」里打开「MacDesktop Host」。授权恢复后画面自动恢复。")
}

/// DKS-543: the session window says what happened in two sentences; how to keep the Mac mini from locking sits
/// behind 「如何避免自动锁屏」.
@Test func lockedMacMiniExplainsHowToKeepItFromLocking() throws {
    let guidance = HostCaptureInterruption.screenLocked.guidance
    #expect(guidance.filter { $0 == "。" }.count == 2 && guidance.hasSuffix("。"))
    #expect(guidance.contains("解锁后，画面自动恢复"))
    #expect(!guidance.hasPrefix("请在 Mac mini 上解锁"))
    let prevention = try #require(HostCaptureInterruption.screenLocked.prevention)
    #expect(prevention.contains("「系统设置 › 锁屏」"))
    #expect(prevention.contains("「屏幕保护程序启动或显示器关闭后需要密码」设为「永不」"))
    #expect(prevention.contains("关掉自动锁屏"))
    #expect(prevention.contains("「不自动锁屏」"))
}

@Test func onlyALockedMacMiniHasSomethingToSetUpAgainstIt() {
    for interruption in HostCaptureInterruption.allCases {
        #expect((interruption.prevention != nil) == (interruption == .screenLocked), "\(interruption)")
    }
}
