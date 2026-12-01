import ControllerCore
import Foundation
import RemoteCore
import Testing
import TestSupport

// DKS-546: what the regrouped settings panes keep and compute. What they show, what their buttons do and when the
// name saves is checked off screen in UISnapshotTests (`settingsPanesGroupTheirSettings`,
// `keyMappingTableEditsTheSavedMappings`, `controllerNameSavesOnlyWhenEditingEnds`); the cases here are the ones
// those do not reach.

// MARK: - Key mapping

/// The table saves under the same key as the rows before DKS-546, in the same format, and reads what an earlier
/// version wrote.
@Test @MainActor func mappingsAnEarlierVersionSavedStillLoadAndEditsSaveUnderTheSameKey() throws {
    let defaults = MemoryDefaults()
    let stored = """
    [{"id":"6F1D7C2A-0B7E-4C1B-9E55-1B2D3C4D5E6F","isEnabled":false,\
    "local":{"modifiers":2,"key":"ArrowLeft"},"remote":{"modifiers":8,"key":"ArrowLeft"}}]
    """
    defaults.set(Data(stored.utf8), forKey: "sessionKeyRemaps")
    #expect(ControllerPreferences.Key.keyRemaps == "sessionKeyRemaps")

    let preferences = ControllerPreferences(defaults: defaults)
    let loaded = try #require(preferences.session.keyRemaps.first)
    #expect(preferences.session.keyRemaps.count == 1)
    #expect(loaded.id == UUID(uuidString: "6F1D7C2A-0B7E-4C1B-9E55-1B2D3C4D5E6F"))
    #expect(!loaded.isEnabled)
    #expect(loaded.local == KeyChord(.option, "ArrowLeft") && loaded.remote == KeyChord(.command, "ArrowLeft"))

    var edited = preferences.session.keyRemaps
    edited[0].isEnabled = true
    edited.append(KeyRemap(local: KeyChord(.command, "KeyQ"), remote: KeyChord([.control, .shift], "KeyZ")))
    preferences.session.keyRemaps = edited

    let reloaded = ControllerPreferences(defaults: defaults)
    #expect(reloaded.session.keyRemaps == edited)
}

// MARK: - Controller name

@Test(arguments: [
    ("新名字", "旧名字", "新名字"),
    ("  新名字 \n", "旧名字", "新名字"),
    ("", "旧名字", nil),
    ("   ", "旧名字", nil),
    ("旧名字", "旧名字", nil),
    (" 旧名字 ", "旧名字", nil),
] as [(String, String, String?)])
func aCommittedNameSavesTrimmedButNeverEmptyOrUnchanged(typed: String, saved: String, expected: String?) {
    #expect(ControllerNameField.nameToSave(typed, saved: saved) == expected)
}

// MARK: - Go service address

@Test func theAddressSummaryShowsATypedAddressOrMarksTheBuiltInOne() {
    let builtIn = "https://desktop.example.com:9443"
    #expect(AccountServerSettings.addressSummary(override: "", builtIn: builtIn) == "\(builtIn)（内置地址）")
    #expect(AccountServerSettings.addressSummary(override: "  ", builtIn: builtIn) == "\(builtIn)（内置地址）")
    #expect(AccountServerSettings.addressSummary(override: " https://go.example.com ", builtIn: builtIn)
        == "https://go.example.com")
    // A build without a built-in address still says what the empty field means.
    #expect(AccountServerSettings.addressSummary(override: "", builtIn: "") == "内置地址")
}

// MARK: - Receiving folder

@Test func theReceivingFolderShowsItsNameAndKeepsTheFullPathForTheTooltip() throws {
    let parent = FileManager.default.temporaryDirectory.appending(path: "DKS-546-\(UUID().uuidString)")
    let folder = parent.appending(path: "收到的文件", directoryHint: .isDirectory)
    try FileManager.default.createDirectory(at: folder, withIntermediateDirectories: true)
    defer { try? FileManager.default.removeItem(at: parent) }

    #expect(ReceivingFolderLabel.name(of: folder) == "收到的文件")
    #expect(ReceivingFolderLabel.path(of: folder).hasPrefix(parent.path(percentEncoded: false)))
    #expect(ReceivingFolderLabel.path(of: folder).contains("收到的文件"))

    // The standard folder does not exist before the first transfer.
    let missing = parent.appending(path: "还没有", directoryHint: .isDirectory)
    #expect(ReceivingFolderLabel.name(of: missing) == "还没有")
}

// MARK: - Panes

@Test func theSettingsPanesKeepTheirStoredIdentifiers() {
    // The settings window remembers the pane under this key and these raw values; renaming one would forget it.
    #expect(ControllerSettingsPane.storageKey == "controllerSettingsPane")
    #expect(ControllerSettingsPane.allCases.map(\.rawValue)
        == ["general", "keyboardAndMouse", "picture", "filesAndClipboard", "accountAndServer"])
}
