import AgentStatusCore
import Foundation

/// Passively watches local Claude Code (`~/.claude/projects`) and Codex CLI (`~/.codex/sessions`)
/// JSONL session files so users get basic Working/Done/Question/Failed status even without hooks.
/// Yields automatically to real hooks whenever hook events arrive for the same session ID.
final class SessionFileWatcher {
    private enum Provider {
        case claude
        case codex
    }

    private let queue = DispatchQueue(label: "com.justadamoa.agent-status.session-watcher", qos: .utility)
    private var timer: DispatchSourceTimer?
    private let onStateUpdate: @Sendable (PassiveSessionState) -> Void

    private var fileMtimes: [String: Date] = [:]
    private var lastFinishedSignature: [String: String] = [:]
    private var hasCompletedBaseline = false

    private let claudeRoot: URL
    private let codexRoot: URL

    init(
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser,
        onStateUpdate: @escaping @Sendable (PassiveSessionState) -> Void
    ) {
        self.claudeRoot = homeDirectory.appendingPathComponent(".claude/projects", isDirectory: true)
        self.codexRoot = homeDirectory.appendingPathComponent(".codex/sessions", isDirectory: true)
        self.onStateUpdate = onStateUpdate
    }

    func start() {
        queue.async { [weak self] in
            guard let self, self.timer == nil else { return }
            self.scan(isBaseline: !self.hasCompletedBaseline)
            self.hasCompletedBaseline = true

            let t = DispatchSource.makeTimerSource(queue: self.queue)
            t.schedule(deadline: .now() + 2.0, repeating: 2.0, leeway: .milliseconds(500))
            t.setEventHandler { [weak self] in
                self?.scan(isBaseline: false)
            }
            t.resume()
            self.timer = t
        }
    }

    func stop() {
        queue.async { [weak self] in
            self?.timer?.cancel()
            self?.timer = nil
        }
    }

    private func scan(isBaseline: Bool) {
        let now = Date()
        let recentCutoff = now.addingTimeInterval(-600) // Ignore files untouched for >10m
        let activeBaselineCutoff = now.addingTimeInterval(-15)

        let candidates: [(URL, Date, Provider)] =
            findRecentJSONLFiles(under: claudeRoot, since: recentCutoff).map { ($0.0, $0.1, .claude) }
            + findRecentJSONLFiles(under: codexRoot, since: recentCutoff).map { ($0.0, $0.1, .codex) }

        fileMtimes = fileMtimes.filter { $0.value >= recentCutoff }

        for (url, mtime, provider) in candidates {
            let path = url.path
            if let prevMtime = fileMtimes[path], prevMtime >= mtime {
                continue
            }
            fileMtimes[path] = mtime

            // On startup baseline, ignore historical finished sessions so we never spam lights on launch.
            // Only pick up sessions actively writing within the last 15s.
            if isBaseline && mtime < activeBaselineCutoff {
                continue
            }

            let parsed: PassiveSessionState?
            switch provider {
            case .claude:
                parsed = SessionFileParser.parseClaudeSession(fileURL: url, modifiedAt: mtime)
            case .codex:
                parsed = SessionFileParser.parseCodexSession(fileURL: url, modifiedAt: mtime)
            }

            guard let state = parsed else { continue }

            if isBaseline {
                if case .working = state {
                    onStateUpdate(state)
                }
                continue
            }

            switch state {
            case .working(_, _, let sessionId, _):
                lastFinishedSignature.removeValue(forKey: sessionId)
                onStateUpdate(state)

            case .finished(let status, _, _, let sessionId, let detail, _):
                let sig = "\(status.rawValue)|\(detail ?? "")"
                if lastFinishedSignature[sessionId] != sig {
                    lastFinishedSignature[sessionId] = sig
                    onStateUpdate(state)
                }

            case .cleared(let sessionId):
                lastFinishedSignature.removeValue(forKey: sessionId)
                onStateUpdate(state)
            }
        }
    }

    private func findRecentJSONLFiles(under root: URL, since cutoff: Date) -> [(URL, Date)] {
        let fm = FileManager.default
        guard fm.fileExists(atPath: root.path) else { return [] }

        guard
            let enumerator = fm.enumerator(
                at: root,
                includingPropertiesForKeys: [.isRegularFileKey, .contentModificationDateKey],
                options: [.skipsHiddenFiles, .skipsPackageDescendants]
            )
        else {
            return []
        }

        var results: [(URL, Date)] = []
        for case let url as URL in enumerator {
            guard url.pathExtension.lowercased() == "jsonl" else { continue }
            guard let values = try? url.resourceValues(forKeys: [.isRegularFileKey, .contentModificationDateKey]),
                values.isRegularFile == true,
                let mtime = values.contentModificationDate,
                mtime >= cutoff
            else {
                continue
            }
            results.append((url, mtime))
        }
        return results
    }
}
