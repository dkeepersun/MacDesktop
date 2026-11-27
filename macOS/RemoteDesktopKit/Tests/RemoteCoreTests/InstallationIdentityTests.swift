import Foundation
import RemoteCore
import Testing

@Test private func computerNameTakesPriorityOverLocalHostName() throws {
    let name = try installationName(computerName: "办公室的 Mac", hostName: "local")
    #expect(name == "办公室的 Mac")
}

@Test(arguments: [
    ("office-mac.local", "office-mac"),
    ("Office-Mac.LOCAL.", "Office-Mac"),
    ("office.local.example", "office.local.example"),
    ("office-mac", "office-mac"),
])
private func localHostNameSuppliesDefault(hostName: String, expectedName: String) throws {
    let name = try installationName(computerName: nil, hostName: hostName)
    #expect(name == expectedName)
}

@Test(arguments: [
    ("LOCAL", "office-mac.local", "office-mac"),
    ("", "", "未命名的 Mac"),
    (" \n", "\t", "未命名的 Mac"),
    ("localhost", "LOCALHOST.local.", "未命名的 Mac"),
    (nil, " lOcAl ", "未命名的 Mac"),
    (nil, "local.local", "未命名的 Mac"),
    (nil, ".local", "未命名的 Mac"),
    (nil, nil, "未命名的 Mac"),
] as [(String?, String?, String)])
private func unusableSystemNamesFallBack(computerName: String?, hostName: String?, expectedName: String) throws {
    let name = try installationName(computerName: computerName, hostName: hostName)
    #expect(name == expectedName)
}

@Test(arguments: ["local", " 自定义名称 "])
private func configuredNameTakesPriorityOverSystemNames(configuredName: String) throws {
    let name = try installationName(
        configuredName: configuredName, computerName: "办公室的 Mac", hostName: "office-mac.local"
    )
    #expect(name == configuredName)
}

@Test(arguments: ["", " \n"])
private func blankConfiguredNameFallsBackToComputerName(configuredName: String) throws {
    let name = try installationName(
        configuredName: configuredName, computerName: "办公室的 Mac", hostName: "office-mac"
    )
    #expect(name == "办公室的 Mac")
}

private func installationName(configuredName: String? = nil, computerName: String?, hostName: String?) throws -> String {
    let suiteName = UUID().uuidString
    let defaults = try #require(UserDefaults(suiteName: suiteName))
    defer { defaults.removePersistentDomain(forName: suiteName) }

    return InstallationIdentity(
        name: configuredName, defaults: defaults,
        computerName: { computerName }, localHostName: { hostName }
    ).name
}
