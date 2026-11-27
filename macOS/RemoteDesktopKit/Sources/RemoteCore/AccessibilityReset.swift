import AppKit

public enum AccessibilityResetResult: Equatable {
    case reset, commandCopied, failed

    public var message: String? {
        switch self {
        case .reset: nil
        case .commandCopied: "已复制重置命令"
        case .failed: "无法重置辅助功能"
        }
    }
}

package enum AccessibilityRecovery: Equatable {
    case initial, requested, resetting, finished(AccessibilityResetResult)

    package var result: AccessibilityResetResult? {
        if case .finished(let result) = self { return result }
        return nil
    }

    package func actions(granted: Bool, captureFailed: Bool = false) -> [PermissionAction] {
        var actions: [PermissionAction] = granted ? [] : [.authorize]
        if self == .resetting || (granted ? captureFailed : self != .initial) {
            actions.append(.resetAccessibility)
        }
        return actions
    }
}

@MainActor package enum AccessibilityReset {
    package static func run() async -> AccessibilityResetResult {
        guard let bundleID = Bundle.main.bundleIdentifier, !bundleID.isEmpty,
              bundleID.range(of: "[^A-Za-z0-9.-]", options: .regularExpression) == nil else { return .failed }

        let succeeded = await withCheckedContinuation { (completion: CheckedContinuation<Bool, Never>) in
            let process = Process()
            process.executableURL = URL(fileURLWithPath: "/usr/bin/tccutil")
            process.arguments = ["reset", "Accessibility", bundleID]
            process.standardOutput = FileHandle.nullDevice
            process.standardError = FileHandle.nullDevice
            process.terminationHandler = { process in
                completion.resume(returning: process.terminationReason == .exit && process.terminationStatus == 0)
            }
            do {
                try process.run()
            } catch {
                completion.resume(returning: false)
            }
        }
        if succeeded { return .reset }

        let pasteboard = NSPasteboard.general
        pasteboard.clearContents()
        let copied = pasteboard.setString("/usr/bin/tccutil reset Accessibility \(bundleID)", forType: .string)
        return copied ? .commandCopied : .failed
    }
}
