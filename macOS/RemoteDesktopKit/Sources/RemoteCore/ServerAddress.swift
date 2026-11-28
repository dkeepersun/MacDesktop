import Foundation

public enum ServerAddress {
    private static let settingsKey = "serverAddress"

    public static var builtIn: String {
        Bundle.main.object(forInfoDictionaryKey: "BuiltInServerAddress") as? String ?? ""
    }

    public static func override(defaults: UserDefaults = .standard) -> String {
        // UserDefaults checks launch arguments before the app's persistent preferences.
        defaults.string(forKey: settingsKey) ?? ""
    }

    public static func saveOverride(_ address: String, replacing current: String, defaults: UserDefaults = .standard) {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        guard trimmed != current.trimmingCharacters(in: .whitespacesAndNewlines) else { return }
        defaults.set(trimmed.isEmpty ? nil : trimmed, forKey: settingsKey)
    }

    public static func resolve(
        defaults: UserDefaults = .standard,
        builtInAddress: String = builtIn
    ) -> String {
        defaults.string(forKey: settingsKey) ?? builtInAddress
    }

    public static func resolve(override address: String, builtInAddress: String = builtIn) -> String {
        let trimmed = address.trimmingCharacters(in: .whitespacesAndNewlines)
        return trimmed.isEmpty ? builtInAddress : trimmed
    }

    package static func webSocketURL(for serverAddress: String) -> URL? {
        let address = serverAddress.trimmingCharacters(in: .whitespacesAndNewlines)
        let urlString = address.contains("://") ? address : "http://" + address
        guard var components = URLComponents(string: urlString), let host = components.host, !host.isEmpty
        else { return nil }
        switch components.scheme?.lowercased() {
        case "http", "ws": components.scheme = "ws"
        case "https", "wss": components.scheme = "wss"
        default: return nil
        }
        components.path = "/ws"
        components.query = nil
        components.fragment = nil
        return components.url
    }
}
