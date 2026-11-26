import Foundation

public enum HostRelaunch {
    public static func openAfterExit() throws {
        let relaunch = Process()
        relaunch.executableURL = URL(fileURLWithPath: "/bin/sh")
        relaunch.arguments = [
            "-c", #"while kill -0 "$1" 2>/dev/null; do sleep 0.2; done; exec /usr/bin/open "$2""#,
            "relaunch-host", String(ProcessInfo.processInfo.processIdentifier), Bundle.main.bundlePath,
        ]
        try relaunch.run()
    }
}
