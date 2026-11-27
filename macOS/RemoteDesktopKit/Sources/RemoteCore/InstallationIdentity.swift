import Foundation
import SystemConfiguration

public struct InstallationIdentity {
    public let id: String
    public let name: String

    public init(name: String? = nil, defaults: UserDefaults = .standard) {
        self.init(
            name: name, defaults: defaults,
            computerName: { SCDynamicStoreCopyComputerName(nil, nil) as String? },
            localHostName: { SCDynamicStoreCopyLocalHostName(nil) as String? }
        )
    }

    package init(
        name: String?, defaults: UserDefaults,
        computerName: () -> String?, localHostName: () -> String?
    ) {
        let hasConfiguredName = name?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty == false
        self.name = (hasConfiguredName ? name : nil)
            ?? Self.usableSystemName(computerName())
            ?? Self.usableSystemName(Self.localHostDisplayName(localHostName()))
            ?? "未命名的 Mac"
        id = defaults.string(forKey: "installationID") ?? UUID().uuidString
        defaults.set(id, forKey: "installationID")
    }

    private static func localHostDisplayName(_ hostName: String?) -> String? {
        guard var name = hostName?.trimmingCharacters(in: .whitespacesAndNewlines) else { return nil }
        if name.hasSuffix(".") { name.removeLast() }
        if name.lowercased().hasSuffix(".local") { name.removeLast(".local".count) }
        return name
    }

    private static func usableSystemName(_ name: String?) -> String? {
        guard let name else { return nil }
        switch name.trimmingCharacters(in: .whitespacesAndNewlines).lowercased() {
        case "", "local", "localhost": return nil
        default: return name
        }
    }
}
