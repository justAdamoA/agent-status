import Foundation

public enum PassiveSessionState: Equatable, Sendable {
    case working(agent: String, project: String, sessionId: String, updatedAt: Date)
    case finished(
        status: LightStatus, agent: String, project: String, sessionId: String, detail: String?, updatedAt: Date)
    case cleared(sessionId: String)

    public var sessionId: String {
        switch self {
        case .working(_, _, let id, _),
            .finished(_, _, _, let id, _, _),
            .cleared(let id):
            return id
        }
    }
}

/// Pure local JSONL session-file parser for Claude Code (`~/.claude/projects/.../*.jsonl`).
/// Reads only the tail of recently modified local files. Codex rollouts use `CodexRolloutReader.passiveState`.
public enum SessionFileParser {
    private static let tailReadBytes = 32_768

    /// Parses a Claude Code JSONL transcript file into a passive session state.
    public static func parseClaudeSession(fileURL: URL, modifiedAt: Date = Date()) -> PassiveSessionState? {
        let records = JSONLines.tailRecords(at: fileURL, limit: tailReadBytes, includeUnterminated: true)
        let fallbackId = fileURL.deletingPathExtension().lastPathComponent
        var sessionId = fallbackId
        var project = fallbackProjectFromClaudePath(fileURL)
        // The most recent meaningful turn event: nil status means Working.
        var detected: (status: LightStatus?, detail: String?)?

        // Walk backwards to find the most recent meaningful turn event + metadata
        for obj in records.reversed() {
            if sessionId == fallbackId, let sid = (obj["sessionId"] as? String).nonBlank {
                sessionId = sid
            }
            if let cwd = (obj["cwd"] as? String).nonBlank {
                let candidate = URL(fileURLWithPath: cwd).lastPathComponent
                if !candidate.isEmpty {
                    project = candidate
                }
            }

            if detected != nil {
                // Keep scanning briefly only if we still need project/sessionId
                if sessionId != fallbackId && project != "claude" {
                    break
                }
                continue
            }

            switch (obj["type"] as? String)?.lowercased() ?? "" {
            case "progress", "user":
                // Progress, a user prompt or a tool_result means Claude is actively processing
                detected = (nil, nil)

            case "assistant":
                let message = obj["message"] as? [String: Any]
                let stopReason = (message?["stop_reason"] as? String)?.lowercased()
                if stopReason == "tool_use" || stopReason == nil || stopReason?.isEmpty == true {
                    detected = (nil, nil)
                } else if stopReason == "max_tokens" {
                    detected = (.failed, "Max tokens reached")
                } else {
                    let text = extractClaudeAssistantText(from: message)
                    let isQuestion = text.map(AgyHookProcessor.textEndsWithQuestion) ?? false
                    let detail =
                        text.flatMap { AgyHookProcessor.summarizeSingleLine($0, maxLength: 120) }
                        ?? (isQuestion ? "Waiting for your answer" : "Turn finished")
                    detected = (isQuestion ? .question : .done, detail)
                }

            default:
                continue
            }
        }

        guard let detected else { return nil }
        guard let status = detected.status else {
            return .working(agent: "claude", project: project, sessionId: sessionId, updatedAt: modifiedAt)
        }
        return .finished(
            status: status, agent: "claude", project: project, sessionId: sessionId, detail: detected.detail,
            updatedAt: modifiedAt)
    }

    // MARK: - Helpers

    private static func fallbackProjectFromClaudePath(_ fileURL: URL) -> String {
        let dirName = fileURL.deletingLastPathComponent().lastPathComponent
        let parts = dirName.split(separator: "-").filter { !$0.isEmpty }
        if let last = parts.last {
            return String(last)
        }
        return "claude"
    }

    private static func extractClaudeAssistantText(from message: [String: Any]?) -> String? {
        guard let content = message?["content"] else { return nil }
        if let str = content as? String {
            return Optional(str).nonBlank
        }
        if let blocks = content as? [[String: Any]] {
            let texts = blocks.compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return (block["text"] as? String).nonBlank
            }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        }
        return nil
    }
}
