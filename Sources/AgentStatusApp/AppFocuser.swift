import AgentStatusCore
import AppKit
import Foundation

enum AppFocuser {
    private static let itermFocusScript = """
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

    @MainActor
    static func focus(_ target: FocusTarget?) {
        guard let target else { return }

        // Run tmux pane/window selection asynchronously if applicable
        if let tmuxPane = target.tmuxPane, let commands = tmuxCommandArguments(for: tmuxPane) {
            Task.detached {
                selectTmuxPane(commands: commands)
            }
        }

        // Exact iTerm2 window/tab/pane focus when ITERM_SESSION_ID is available
        if target.bundleId == "com.googlecode.iterm2",
            let sessionId = target.itermSessionId,
            let arguments = itermOSAScriptArguments(uuid: sessionId)
        {
            Task.detached {
                let focused = focusITermSession(arguments: arguments)
                if !focused {
                    await MainActor.run {
                        _ = activateApp(bundleId: "com.googlecode.iterm2")
                    }
                }
            }
            return
        }

        if let bundleId = target.bundleId, !bundleId.isEmpty {
            _ = activateApp(bundleId: bundleId)
        }
    }

    /// Activates an already-running application by bundle identifier; never cold-launches closed apps.
    @MainActor
    @discardableResult
    static func activateApp(bundleId: String) -> Bool {
        guard isValidBundleId(bundleId) else { return false }
        guard let app = NSRunningApplication.runningApplications(withBundleIdentifier: bundleId).first else {
            return false
        }
        app.activate(options: [.activateAllWindows])
        return true
    }

    static func validatedITermUUID(_ raw: String) -> String? {
        let extracted: String
        if let colonIndex = raw.firstIndex(of: ":") {
            extracted = String(raw[raw.index(after: colonIndex)...])
        } else {
            extracted = raw
        }
        guard !extracted.isEmpty, extracted.count <= 128, !extracted.hasPrefix("-") else { return nil }
        guard extracted.unicodeScalars.allSatisfy({ isAllowedIdentifierScalar($0) }) else { return nil }
        return extracted
    }

    static func itermOSAScriptArguments(uuid: String) -> [String]? {
        guard let validUUID = validatedITermUUID(uuid) else { return nil }
        return ["-e", itermFocusScript, "--", validUUID]
    }

    static func validatedTmuxPane(_ raw: String) -> String? {
        guard raw.first == "%" else { return nil }
        let digits = raw.dropFirst()
        guard !digits.isEmpty, digits.count <= 10 else { return nil }
        guard digits.unicodeScalars.allSatisfy({ $0.value >= 0x30 && $0.value <= 0x39 }) else { return nil }
        return raw
    }

    static func tmuxCommandArguments(for pane: String) -> [[String]]? {
        guard let validPane = validatedTmuxPane(pane) else { return nil }
        return [["select-window", "-t", validPane], ["select-pane", "-t", validPane]]
    }

    private static func isValidBundleId(_ raw: String) -> Bool {
        guard !raw.isEmpty, raw.count <= 256, !raw.hasPrefix("-") else { return false }
        return raw.unicodeScalars.allSatisfy { isAllowedIdentifierScalar($0) }
    }

    private static func isAllowedIdentifierScalar(_ scalar: UnicodeScalar) -> Bool {
        switch scalar.value {
        case 0x30...0x39, // 0-9
            0x41...0x5A, // A-Z
            0x61...0x7A, // a-z
            0x2D, 0x2E, 0x5F: // - . _
            return true
        default:
            return false
        }
    }

    private static func focusITermSession(arguments: [String]) -> Bool {
        let proc = Process()
        proc.executableURL = URL(fileURLWithPath: "/usr/bin/osascript")
        proc.arguments = arguments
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

    private static func selectTmuxPane(commands: [[String]]) {
        let candidates = ["/opt/homebrew/bin/tmux", "/usr/local/bin/tmux", "/usr/bin/tmux"]
        guard let tmuxPath = candidates.first(where: { FileManager.default.isExecutableFile(atPath: $0) }) else {
            return
        }
        for args in commands {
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
