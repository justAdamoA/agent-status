import AppKit
import Darwin

// Ignore SIGPIPE so writing to a disconnected IPC client never terminates the app.
signal(SIGPIPE, SIG_IGN)

MainActor.assumeIsolated {
    let app = NSApplication.shared
    let delegate = AppDelegate()
    app.delegate = delegate
    app.run()
}
