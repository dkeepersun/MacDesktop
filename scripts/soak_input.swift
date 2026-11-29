// 长时间稳定性测试（DKS-273）的输入辅助程序，由 scripts/soak.py 调用。
//
//   xcrun swift scripts/soak_input.swift drive --seconds N
//       在控制端会话窗口中心区域循环发送模拟输入：小范围鼠标移动、单击、滚动、
//       打几个字母再按同样次数的 Delete 删掉（主机上的文档不会越来越长）。
//       只在控制端窗口位于最前时发送；N 秒后、或收到 SIGTERM/SIGINT 时做完当前动作退出。
//       需要给运行它的终端授予“辅助功能”权限；这里只检查，不会弹出授权。
//   xcrun swift scripts/soak_input.swift held
//       每行打印一个本机当前按着的键（key <键码>）或鼠标按钮（button <编号>），没有就不输出。
//
// 找窗口只读 CGWindowListCopyWindowInfo 的 owner、layer 和 bounds，不读窗口标题，
// 因此不需要“屏幕录制”权限。

import CoreGraphics
import Foundation

let usage = """
用法：
  xcrun swift scripts/soak_input.swift drive --seconds N [--owner "MacDesktop Controller"]
  xcrun swift scripts/soak_input.swift held
"""

// 信号处理函数只写这个标志，主循环在两个动作之间检查它。
nonisolated(unsafe) var stopRequested: sig_atomic_t = 0

func fail(_ message: String, code: Int32) -> Never {
    FileHandle.standardError.write(Data((message + "\n").utf8))
    exit(code)
}

func log(_ message: String) {
    print("[\(Date().formatted(date: .omitted, time: .standard))] \(message)")
    fflush(stdout)
}

// MARK: - held

func printHeldInputs() {
    for key in 0...127 where CGEventSource.keyState(.combinedSessionState, key: CGKeyCode(key)) {
        print("key \(key)")
    }
    for button in 0...31 {
        guard let mouseButton = CGMouseButton(rawValue: UInt32(button)) else { continue }
        if CGEventSource.buttonState(.combinedSessionState, button: mouseButton) {
            print("button \(button)")
        }
    }
}

// MARK: - drive

struct WindowInfo {
    let owner: String
    let bounds: CGRect
}

/// 屏幕上普通层（layer 0）的窗口，按从前到后的顺序。
func onScreenWindows() -> [WindowInfo] {
    let options: CGWindowListOption = [.optionOnScreenOnly, .excludeDesktopElements]
    guard let list = CGWindowListCopyWindowInfo(options, kCGNullWindowID) as? [[String: Any]] else { return [] }
    return list.compactMap { window in
        guard (window[kCGWindowLayer as String] as? Int) == 0,
              let owner = window[kCGWindowOwnerName as String] as? String,
              let boundsInfo = window[kCGWindowBounds as String] as? NSDictionary,
              let bounds = CGRect(dictionaryRepresentation: boundsInfo as CFDictionary),
              bounds.width > 0, bounds.height > 0 else { return nil }
        return WindowInfo(owner: owner, bounds: bounds)
    }
}

/// 控制端最大的窗口（会话窗口）的中心区域；控制端不在最前、或中心区域被别的窗口挡住时返回 nil。
func targetArea(owner: String) -> (area: CGRect?, problem: String?) {
    let windows = onScreenWindows()
    guard let session = windows.filter({ $0.owner == owner })
        .max(by: { $0.bounds.width * $0.bounds.height < $1.bounds.width * $1.bounds.height }) else {
        return (nil, "没有找到 \(owner) 的窗口，等待会话窗口出现")
    }
    guard windows.first?.owner == owner else {
        return (nil, "\(owner) 不在最前，暂停发送；请把会话窗口切到最前")
    }
    let area = session.bounds.insetBy(dx: session.bounds.width * 0.3, dy: session.bounds.height * 0.3)
    let center = CGPoint(x: area.midX, y: area.midY)
    guard windows.first(where: { $0.bounds.contains(center) })?.owner == owner else {
        return (nil, "\(owner) 会话窗口的中心被别的窗口挡住，暂停发送")
    }
    return (area, nil)
}

struct Driver {
    let source = CGEventSource(stateID: .hidSystemState)
    // a、s、d、f 和 Delete 的虚拟键码。
    let letters: [CGKeyCode] = [0, 1, 2, 3]
    let deleteKey: CGKeyCode = 51
    var point = CGPoint.zero

    func pause(milliseconds: UInt32) {
        usleep(milliseconds * 1000)
    }

    func post(_ event: CGEvent?) {
        event?.post(tap: .cghidEventTap)
    }

    func mouse(_ type: CGEventType, at point: CGPoint) {
        let event = CGEvent(mouseEventSource: source, mouseType: type, mouseCursorPosition: point, mouseButton: .left)
        event?.setIntegerValueField(.mouseEventClickState, value: 1)
        post(event)
    }

    func press(_ key: CGKeyCode) {
        post(CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: true))
        pause(milliseconds: 15)
        post(CGEvent(keyboardEventSource: source, virtualKey: key, keyDown: false))
        pause(milliseconds: 25)
    }

    mutating func cycle(in area: CGRect) {
        if !area.contains(point) {
            point = CGPoint(x: area.midX, y: area.midY)
        }
        for _ in 0..<10 {
            point.x = min(max(point.x + CGFloat.random(in: -15...15), area.minX), area.maxX)
            point.y = min(max(point.y + CGFloat.random(in: -15...15), area.minY), area.maxY)
            mouse(.mouseMoved, at: point)
            pause(milliseconds: 20)
        }
        mouse(.leftMouseDown, at: point)
        pause(milliseconds: 40)
        mouse(.leftMouseUp, at: point)
        pause(milliseconds: 150)

        let scroll = CGEvent(scrollWheelEvent2Source: source, units: .line, wheelCount: 1,
                             wheel1: Bool.random() ? 3 : -3, wheel2: 0, wheel3: 0)
        scroll?.location = point
        post(scroll)
        pause(milliseconds: 150)

        let count = Int.random(in: 1...4)
        for _ in 0..<count {
            press(letters.randomElement()!)
        }
        for _ in 0..<count {
            press(deleteKey)
        }
        pause(milliseconds: 300)
    }
}

func drive(seconds: Double, owner: String) {
    guard CGPreflightPostEventAccess() else {
        fail("没有发送模拟输入的权限：请在“系统设置 > 隐私与安全性 > 辅助功能”里给运行脚本的终端打开权限。", code: 3)
    }
    signal(SIGTERM) { _ in stopRequested = 1 }
    signal(SIGINT) { _ in stopRequested = 1 }
    let deadline = Date().addingTimeInterval(seconds)
    var driver = Driver()
    var cycles = 0
    var lastProblem: String?
    log("开始发送模拟输入，持续 \(Int(seconds)) 秒")
    while stopRequested == 0, Date() < deadline {
        let (area, problem) = targetArea(owner: owner)
        guard let area else {
            if problem != lastProblem, let problem { log(problem) }
            lastProblem = problem
            sleep(2)
            continue
        }
        if lastProblem != nil { log("\(owner) 已在最前，继续发送") }
        lastProblem = nil
        driver.cycle(in: area)
        cycles += 1
        if cycles % 100 == 0 { log("已发送 \(cycles) 轮") }
    }
    log("结束，共发送 \(cycles) 轮")
}

// MARK: - main

let arguments = Array(CommandLine.arguments.dropFirst())
switch arguments.first {
case "held" where arguments.count == 1:
    printHeldInputs()
case "drive":
    var seconds: Double?
    var owner = "MacDesktop Controller"
    var index = 1
    while index < arguments.count {
        let value = index + 1 < arguments.count ? arguments[index + 1] : nil
        switch (arguments[index], value) {
        case ("--seconds", let value?): seconds = Double(value)
        case ("--owner", let value?): owner = value
        default: fail(usage, code: 2)
        }
        index += 2
    }
    guard let seconds, seconds > 0 else { fail(usage, code: 2) }
    drive(seconds: seconds, owner: owner)
default:
    fail(usage, code: 2)
}
