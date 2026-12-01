import Foundation
import Testing
import TestSupport

/// DKS-562: the sweep deletes only the regular files the tests left behind, nothing else in the directory.
@Test func testPreferencesSweepDeletesOnlyTheTestsLeftoverPlists() throws {
    let files = FileManager.default
    let root = files.temporaryDirectory.appending(path: "TestPreferencesTests-\(UUID())", directoryHint: .isDirectory)
    let preferences = root.appending(path: "Preferences", directoryHint: .isDirectory)
    let outside = root.appending(path: "outside.plist")
    try files.createDirectory(at: preferences, withIntermediateDirectories: true)
    defer { try? files.removeItem(at: root) }
    try Data("outside".utf8).write(to: outside)

    let uuid = UUID().uuidString
    let leftovers = [
        "ControllerSettingsTests-", "HostLoginItemSettingsTests.", "HostOnboardingTests.", "HostThumbnailTests-",
        "RemoteDesktopKitTests.", "SessionToolbarTests.", "SessionWindowAppKitTest.", "SessionWindowTests.",
        "UISnapshotTests.",
    ].map { "\($0)\(uuid).plist" }
    // Another UUID: APFS ignores case, so the lowercase name would otherwise be the first leftover's file.
    let other = UUID().uuidString
    let kept = [
        "com.dkeepersun.macdesktop.controller.plist",
        "\(other).plist",
        "controllersettingstests-\(other).plist",
        "XControllerSettingsTests-\(other).plist",
        "ControllerSettingsTests-\(other).plist.bak",
    ]
    for name in leftovers + kept {
        try Data("<dict/>".utf8).write(to: preferences.appending(path: name))
    }
    let directory = preferences.appending(path: "HostOnboardingTests.directory.plist", directoryHint: .isDirectory)
    try files.createDirectory(at: directory, withIntermediateDirectories: false)
    try Data("inside".utf8).write(to: directory.appending(path: "inside.plist"))
    let link = preferences.appending(path: "SessionToolbarTests.link.plist")
    try files.createSymbolicLink(at: link, withDestinationURL: outside)

    TestPreferences.deleteLeftovers(in: preferences)

    let remaining = Set(try files.contentsOfDirectory(atPath: preferences.path))
    #expect(remaining == Set(kept + ["HostOnboardingTests.directory.plist", "SessionToolbarTests.link.plist"]))
    #expect(files.fileExists(atPath: directory.appending(path: "inside.plist").path))
    #expect(try files.destinationOfSymbolicLink(atPath: link.path) == outside.path)
    #expect(try Data(contentsOf: outside) == Data("outside".utf8))
}
