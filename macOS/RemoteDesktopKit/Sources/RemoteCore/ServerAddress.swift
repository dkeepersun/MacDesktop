import Foundation

public enum ServerAddress {
    public static func resolve(
        defaults: UserDefaults = .standard,
        builtInAddress: String = Bundle.main.object(forInfoDictionaryKey: "BuiltInServerAddress") as? String ?? ""
    ) -> String {
        // UserDefaults checks launch arguments before the app's persistent preferences.
        defaults.string(forKey: "serverAddress") ?? builtInAddress
    }
}
