import AppKit
import os.log

enum Relaunch {
    /// Quits and opens the bundle again once this process has exited, so a new Screen
    /// Recording grant reaches the app.
    @MainActor
    static func now() {
        let pid = ProcessInfo.processInfo.processIdentifier
        let task = Process()
        task.executableURL = URL(fileURLWithPath: "/bin/sh")
        task.arguments = [
            "-c",
            "while /bin/kill -0 \(pid) 2>/dev/null; do /bin/sleep 0.2; done; exec /usr/bin/open \"$0\"",
            Bundle.main.bundlePath,
        ]
        do {
            try task.run()
        } catch {
            Logger(subsystem: "com.timgailey.flotilla", category: "relaunch")
                .error("relaunch failed: \(error.localizedDescription, privacy: .public)")
            return
        }
        NSApp.terminate(nil)
    }
}
