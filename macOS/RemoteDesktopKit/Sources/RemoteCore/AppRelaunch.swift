import AppKit

@MainActor public enum AppRelaunch {
    public static func restart(arguments: [String] = []) {
        do {
            try openAfterExit(arguments: arguments)
            NSApp.terminate(nil)
        } catch {
            NSApp.presentError(error)
        }
    }

    private static func openAfterExit(arguments: [String]) throws {
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; shift; exec /usr/bin/open "$@""#,
            "relaunch-app", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ] + (arguments.isEmpty ? [] : ["--args"] + arguments)
        try relaunch.run()
    }
}
