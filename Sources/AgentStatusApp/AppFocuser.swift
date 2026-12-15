import AgentStatusCore
import AppKit
import Foundation

enum AppFocuser {
    @MainActor
    static func focus(_ target: FocusTarget?) {
        guard let target else { return }

        // Run tmux pane/window selection asynchronously if applicable
        if let tmuxPane = target.tmuxPane, !tmuxPane.isEmpty {
            Task.detached {
                selectTmuxPane(tmuxPane)
            }
        }

        // Exact iTerm2 window/tab/pane focus when ITERM_SESSION_ID is available
        if target.bundleId == "com.googlecode.iterm2",
            let sessionId = target.itermSessionId, !sessionId.isEmpty
        {
            let uuid = extractITermUUID(from: sessionId)
            Task.detached {
                let focused = focusITermSession(uuid: uuid)
                if !focused {
                    await MainActor.run {
                        activateApp(bundleId: "com.googlecode.iterm2")
                    }
                }
            }
            return
        }

        if let bundleId = target.bundleId, !bundleId.isEmpty {
            activateApp(bundleId: bundleId)
        }
    }

    @MainActor
    private static func activateApp(bundleId: String) {
        let apps = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId)
        if let app = apps.first {
            app.activate(options: [.activateAllWindows])
            return
        }
        if let url = NSWorkspace.shared.urlForApplication(withBundleIdentifier: bundleId) {
            let config = NSWorkspace.OpenConfiguration()
            config.activates = true
            NSWorkspace.shared.openApplication(at: url, configuration: config, completionHandler: nil)
        }
    }

    private static func extractITermUUID(from sessionId: String) -> String {
        if let colonIndex = sessionId.firstIndex(of: ":") {
            return String(sessionId[sessionId.index(after: colonIndex)...])
        }
        return sessionId
    }

    private static func focusITermSession(uuid: String) -> Bool {
        let script = """
            on run argv
                set targetId to item 1 of argv
                tell application "iTerm2"
                    activate
                    repeat with w in windows
                        repeat with t in tabs of w
                            repeat with s in sessions of t
                                if (unique ID of s) is targetId then
                                    select w
                                    select t
                                    select s
                                    return "ok"
                                end if
                            end repeat
                        end repeat
                    end repeat
                    return "not_found"
                end tell
            end run
            """
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = ["-e", script, uuid]
        let outPipe = Pipe()
        proc.standardOutput = outPipe
        proc.standardError = Pipe()
        do {
            try proc.run()
            proc.waitUntilExit()
            guard proc.terminationStatus == 0 else { return false }
            let output = String(data: outPipe.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines)
            return output == "ok"
        } catch {
            return false
        }
    }

    private static func selectTmuxPane(_ pane: String) {
        let candidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        guard let tmuxPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }
        for args in [["select-window", "-t", pane], ["select-pane", "-t", pane]] {
            let proc = Process()
            proc.executableURL = URL(fileURLWithPath: tmuxPath)
            proc.arguments = args
            proc.standardOutput = Pipe()
            proc.standardError = Pipe()
            try? proc.run()
            proc.waitUntilExit()
        }
    }
}
