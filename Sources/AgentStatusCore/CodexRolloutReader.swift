import Foundation

public struct CodexRolloutMetadata: Equatable, Sendable {
    public var sessionId: String
    public var cwd: String?
    public var source: String?
    public var originator: String?

    /// The working directory's last path component, or nil when unknown.
    public var project: String? {
        cwd.map { URL(fileURLWithPath: $0).lastPathComponent }.nonBlank
    }

    public var supportsHookIntegration: Bool {
        // The terminal Codex TUI uses the app-server's "vscode" source tag.
        source == "cli" || (source == "vscode" && originator == "codex-tui")
    }
}

public struct CodexTurnOutcome: Equatable, Sendable {
    public var turnId: String
    public var aborted: Bool
    public var reply: String?
    public var error: String?

    public init(turnId: String, aborted: Bool = false, reply: String? = nil, error: String? = nil) {
        self.turnId = turnId
        self.aborted = aborted
        self.reply = reply
        self.error = error
    }

    /// The finished light for this outcome, or nil when the turn was aborted. `stopReply` / `stopIsQuestion`
    /// (from the `Stop` hook) only apply when the outcome carries no reply of its own.
    public func light(stopReply: String? = nil, stopIsQuestion: Bool = false) -> (LightStatus, String)? {
        if aborted { return nil }
        if let error { return (.failed, CodexText.summary(error) ?? "Codex error") }
        let isQuestion = reply.map(AgyHookProcessor.textEndsWithQuestion) ?? stopIsQuestion
        return (isQuestion ? .question : .done, CodexText.summary(reply ?? stopReply) ?? "Turn finished")
    }
}

/// Reads only complete, bounded JSONL records. No filename identity or assistant-message completion guesses.
public enum CodexRolloutReader {
    public static let maximumReadBytes = 1_048_576

    public static func metadata(at url: URL, limit: Int = maximumReadBytes) -> CodexRolloutMetadata? {
        guard limit > 0, let handle = try? FileHandle(forReadingFrom: url) else { return nil }
        defer { try? handle.close() }
        var buffer = Data()
        while buffer.count < limit {
            guard let chunk = try? handle.read(upToCount: min(8192, limit - buffer.count)), !chunk.isEmpty else {
                break
            }
            buffer.append(chunk)
            if let newline = buffer.firstIndex(of: 0x0A) {
                return metadata(from: Data(buffer[..<newline]))
            }
        }
        return nil
    }

    public static func metadata(from data: Data) -> CodexRolloutMetadata? {
        guard let object = JSONLines.object(from: data), object["type"] as? String == "session_meta",
            let payload = object["payload"] as? [String: Any],
            let id = ((payload["id"] as? String) ?? (payload["session_id"] as? String)).nonBlank
        else { return nil }
        let source = (payload["source"] as? String) ?? (payload["source"] == nil ? nil : "subagent")
        return CodexRolloutMetadata(
            sessionId: id, cwd: (payload["cwd"] as? String).nonBlank, source: source,
            originator: (payload["originator"] as? String).nonBlank
        )
    }

    public static func outcome(from object: [String: Any]) -> CodexTurnOutcome? {
        guard object["type"] as? String == "event_msg", let payload = object["payload"] as? [String: Any],
            let turnId = (payload["turn_id"] as? String).nonBlank
        else { return nil }
        switch payload["type"] as? String {
        case "turn_aborted":
            return CodexTurnOutcome(turnId: turnId, aborted: true)
        case "task_complete":
            let error = payload["error"].flatMap { value -> String? in
                if value is NSNull { return nil }
                if let text = value as? String, text.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty {
                    return nil
                }
                if let object = value as? [String: Any], object.isEmpty { return nil }
                guard value is String || value is [String: Any] else { return nil }
                return CodexText.errorDetail(value) ?? "Codex error"
            }
            return CodexTurnOutcome(
                turnId: turnId, reply: (payload["last_agent_message"] as? String).nonBlank, error: error
            )
        default:
            return nil
        }
    }

    public static func latestOutcome(at url: URL, turnId: String) -> CodexTurnOutcome? {
        for record in JSONLines.tailRecords(at: url, limit: maximumReadBytes).reversed() {
            if let outcome = outcome(from: record) { return outcome.turnId == turnId ? outcome : nil }
            if isTaskStarted(record, requireTurnId: false) { return nil }
        }
        return nil
    }

    public static func passiveState(at url: URL, modifiedAt: Date) -> PassiveSessionState? {
        guard let metadata = metadata(at: url), metadata.source != "exec", metadata.source != "subagent" else {
            return nil
        }
        let project = metadata.project ?? "codex"
        for record in JSONLines.tailRecords(at: url, limit: maximumReadBytes).reversed() {
            if let outcome = outcome(from: record) {
                guard let (status, detail) = outcome.light() else { return .cleared(sessionId: metadata.sessionId) }
                return .finished(
                    status: status, agent: "codex", project: project, sessionId: metadata.sessionId, detail: detail,
                    updatedAt: modifiedAt)
            }
            if isTaskStarted(record, requireTurnId: true) {
                return .working(agent: "codex", project: project, sessionId: metadata.sessionId, updatedAt: modifiedAt)
            }
        }
        return nil
    }

    /// A root `task_started` boundary. `requireTurnId` additionally demands a non-blank `turn_id`.
    private static func isTaskStarted(_ record: [String: Any], requireTurnId: Bool) -> Bool {
        guard record["type"] as? String == "event_msg", let payload = record["payload"] as? [String: Any],
            payload["type"] as? String == "task_started"
        else { return false }
        return !requireTurnId || (payload["turn_id"] as? String).nonBlank != nil
    }

}
