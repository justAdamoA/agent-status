import Foundation

public struct CodexRolloutMetadata: Equatable, Sendable {
    public var sessionId: String
    public var cwd: String?
    public var source: String?
    public var originator: String?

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
        guard let object = object(from: data), object["type"] as? String == "session_meta",
            let payload = object["payload"] as? [String: Any],
            let id = CodexText.nonEmpty((payload["id"] as? String) ?? (payload["session_id"] as? String))
        else { return nil }
        let source = (payload["source"] as? String) ?? (payload["source"] == nil ? nil : "subagent")
        return CodexRolloutMetadata(
            sessionId: id, cwd: CodexText.nonEmpty(payload["cwd"] as? String), source: source,
            originator: CodexText.nonEmpty(payload["originator"] as? String)
        )
    }

    public static func tailRecords(at url: URL, limit: Int = maximumReadBytes) -> [[String: Any]] {
        guard limit > 0, let handle = try? FileHandle(forReadingFrom: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return [] }
        let offset = size > UInt64(limit) ? size - UInt64(limit) : 0
        do {
            var startsAtBoundary = offset == 0
            if offset > 0 {
                try handle.seek(toOffset: offset - 1)
                startsAtBoundary = (try handle.read(upToCount: 1))?.first == 0x0A
            }
            try handle.seek(toOffset: offset)
            guard var bytes = try handle.read(upToCount: limit), !bytes.isEmpty else { return [] }
            if !startsAtBoundary {
                guard let firstNewline = bytes.firstIndex(of: 0x0A) else { return [] }
                bytes = Data(bytes[bytes.index(after: firstNewline)...])
            }
            // A partial final line (including a partial UTF-8 code point) cannot affect earlier records.
            guard let lastNewline = bytes.lastIndex(of: 0x0A) else { return [] }
            return bytes[..<lastNewline].split(separator: 0x0A).compactMap { object(from: Data($0)) }
        } catch {
            return []
        }
    }

    public static func outcome(from object: [String: Any]) -> CodexTurnOutcome? {
        guard object["type"] as? String == "event_msg", let payload = object["payload"] as? [String: Any],
            let turnId = CodexText.nonEmpty(payload["turn_id"] as? String)
        else { return nil }
        switch payload["type"] as? String {
        case "turn_aborted":
            return CodexTurnOutcome(turnId: turnId, aborted: true)
        case "task_complete":
            let error = payload["error"].flatMap { value -> String? in
                if value is NSNull { return nil }
                if let text = value as? String, CodexText.nonEmpty(text) == nil { return nil }
                if let object = value as? [String: Any], object.isEmpty { return nil }
                guard value is String || value is [String: Any] else { return nil }
                return CodexText.errorDetail(value) ?? "Codex error"
            }
            return CodexTurnOutcome(
                turnId: turnId, reply: CodexText.nonEmpty(payload["last_agent_message"] as? String), error: error
            )
        default:
            return nil
        }
    }

    public static func latestOutcome(at url: URL, turnId: String) -> CodexTurnOutcome? {
        for record in tailRecords(at: url).reversed() {
            if let outcome = outcome(from: record) { return outcome.turnId == turnId ? outcome : nil }
            if record["type"] as? String == "event_msg",
                let payload = record["payload"] as? [String: Any], payload["type"] as? String == "task_started"
            {
                return nil
            }
        }
        return nil
    }

    public static func passiveState(at url: URL, modifiedAt: Date) -> PassiveSessionState? {
        guard let metadata = metadata(at: url), metadata.source != "exec", metadata.source != "subagent" else {
            return nil
        }
        let project =
            metadata.cwd.map { URL(fileURLWithPath: $0).lastPathComponent }
            .flatMap(CodexText.nonEmpty) ?? "codex"
        for record in tailRecords(at: url).reversed() {
            if let outcome = outcome(from: record) {
                if outcome.aborted { return .cleared(sessionId: metadata.sessionId) }
                let status: LightStatus =
                    outcome.error != nil
                    ? .failed
                    : ((outcome.reply.map(AgyHookProcessor.textEndsWithQuestion) ?? false) ? .question : .done)
                return .finished(
                    status: status, agent: "codex", project: project, sessionId: metadata.sessionId,
                    detail: outcome.error ?? CodexText.summary(outcome.reply) ?? "Turn finished", updatedAt: modifiedAt
                )
            }
            if record["type"] as? String == "event_msg",
                let payload = record["payload"] as? [String: Any], payload["type"] as? String == "task_started",
                CodexText.nonEmpty(payload["turn_id"] as? String) != nil
            {
                return .working(agent: "codex", project: project, sessionId: metadata.sessionId, updatedAt: modifiedAt)
            }
        }
        return nil
    }

    private static func object(from data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
