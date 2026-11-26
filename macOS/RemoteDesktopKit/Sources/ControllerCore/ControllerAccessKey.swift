import RemoteCore

public enum ControllerAccessKey {
    private static let store = AccessKeyStore(for: .controller)

    public static func load() -> String { store.load() }

    public static func save(_ key: String) -> Bool { store.save(key) }
}
