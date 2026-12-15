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

/// Pure local JSONL session-file parser for Claude Code (`~/.claude/projects/.../*.jsonl`)
/// and OpenAI Codex CLI (`~/.codex/sessions/.../rollout-*.jsonl`).
/// Reads only the metadata header and tail of recently modified local files.
public enum SessionFileParser {
    private static let tailReadBytes = 32_768
    private static let headReadBytes = 4_096

    // MARK: - Claude Code

    /// Parses a Claude Code JSONL transcript file into a passive session state.
    public static func parseClaudeSession(fileURL: URL, modifiedAt: Date = Date()) -> PassiveSessionState? {
        let lines = readTailLines(fileURL: fileURL)
        guard !lines.isEmpty else { return nil }

        let fallbackId = fileURL.deletingPathExtension().lastPathComponent
        var sessionId = fallbackId
        var project = fallbackProjectFromClaudePath(fileURL)
        var detected: PassiveSessionState?

        // Walk backwards to find the most recent meaningful turn event + metadata
        for line in lines.reversed() {
            guard let data = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                continue
            }

            if sessionId == fallbackId, let sid = nonEmpty(obj["sessionId"] as? String) {
                sessionId = sid
            }
            if let cwd = nonEmpty(obj["cwd"] as? String) {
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

            let entryType = (obj["type"] as? String)?.lowercased() ?? ""

            switch entryType {
            case "progress":
                detected = .working(agent: "claude", project: project, sessionId: sessionId, updatedAt: modifiedAt)

            case "user":
                // User prompt or tool_result means Claude is actively processing
                detected = .working(agent: "claude", project: project, sessionId: sessionId, updatedAt: modifiedAt)

            case "assistant":
                let message = obj["message"] as? [String: Any]
                let stopReason = (message?["stop_reason"] as? String)?.lowercased()
                let text = extractClaudeAssistantText(from: message)

                if stopReason == "tool_use" || stopReason == nil || stopReason?.isEmpty == true {
                    detected = .working(agent: "claude", project: project, sessionId: sessionId, updatedAt: modifiedAt)
                } else if stopReason == "max_tokens" {
                    detected = .finished(
                        status: .failed,
                        agent: "claude",
                        project: project,
                        sessionId: sessionId,
                        detail: "Max tokens reached",
                        updatedAt: modifiedAt
                    )
                } else {
                    let status: LightStatus = looksLikeQuestion(text) ? .question : .done
                    let detail =
                        firstSummaryLine(text) ?? (status == .question ? "Waiting for your answer" : "Turn finished")
                    detected = .finished(
                        status: status,
                        agent: "claude",
                        project: project,
                        sessionId: sessionId,
                        detail: detail,
                        updatedAt: modifiedAt
                    )
                }

            default:
                continue
            }
        }

        // Re-apply resolved sessionId/project if found on an earlier line
        guard let result = detected else { return nil }
        switch result {
        case .working(let agent, _, _, let updatedAt):
            return .working(agent: agent, project: project, sessionId: sessionId, updatedAt: updatedAt)
        case .finished(let status, let agent, _, _, let detail, let updatedAt):
            return .finished(
                status: status, agent: agent, project: project, sessionId: sessionId, detail: detail,
                updatedAt: updatedAt)
        case .cleared:
            return .cleared(sessionId: sessionId)
        }
    }

    // MARK: - OpenAI Codex CLI

    /// Parses a Codex rollout JSONL file into a passive session state.
    public static func parseCodexSession(fileURL: URL, modifiedAt: Date = Date()) -> PassiveSessionState? {
        let headLines = readHeadLines(fileURL: fileURL)
        let tailLines = readTailLines(fileURL: fileURL)
        guard !tailLines.isEmpty else { return nil }

        var sessionId = fileURL.deletingPathExtension().lastPathComponent
        var project = "codex"

        // Extract session_meta / turn_context (usually near the top)
        for line in headLines {
            guard let data = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                continue
            }
            let entryType = obj["type"] as? String
            if entryType == "session_meta" || entryType == "turn_context",
                let payload = obj["payload"] as? [String: Any]
            {
                if let sid = nonEmpty(payload["id"] as? String) {
                    sessionId = sid
                }
                if project == "codex", let cwd = nonEmpty(payload["cwd"] as? String) {
                    let name = URL(fileURLWithPath: cwd).lastPathComponent
                    if !name.isEmpty { project = name }
                }
                if entryType == "session_meta" && project != "codex" {
                    break
                }
            }
        }

        // Walk tail backwards for most recent meaningful state
        for line in tailLines.reversed() {
            guard let data = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
            else {
                continue
            }

            let entryType = (obj["type"] as? String)?.lowercased() ?? ""
            let payload = obj["payload"] as? [String: Any]

            if entryType == "turn_context", let cwd = nonEmpty(payload?["cwd"] as? String), project == "codex" {
                let name = URL(fileURLWithPath: cwd).lastPathComponent
                if !name.isEmpty { project = name }
                continue
            }

            if entryType == "event_msg" {
                let eventType = (payload?["type"] as? String)?.lowercased() ?? ""
                switch eventType {
                case "task_complete", "agent_message":
                    let msg =
                        nonEmpty(payload?["last_agent_message"] as? String)
                        ?? nonEmpty(payload?["message"] as? String)
                    let status: LightStatus = looksLikeQuestion(msg) ? .question : .done
                    let detail =
                        firstSummaryLine(msg) ?? (status == .question ? "Waiting for your answer" : "Turn finished")
                    return .finished(
                        status: status, agent: "codex", project: project, sessionId: sessionId, detail: detail,
                        updatedAt: modifiedAt)

                case "turn_aborted":
                    return .cleared(sessionId: sessionId)

                case "error":
                    let errMsg = nonEmpty(payload?["message"] as? String) ?? "Codex error"
                    return .finished(
                        status: .failed, agent: "codex", project: project, sessionId: sessionId, detail: errMsg,
                        updatedAt: modifiedAt)

                case "user_message", "task_started", "agent_reasoning", "exec_command_begin", "exec_command_end":
                    return .working(agent: "codex", project: project, sessionId: sessionId, updatedAt: modifiedAt)

                default:
                    continue
                }
            }

            if entryType == "response_item" {
                let itemType = (payload?["type"] as? String)?.lowercased() ?? ""
                switch itemType {
                case "function_call", "function_call_output", "custom_tool_call", "custom_tool_call_output",
                    "reasoning":
                    return .working(agent: "codex", project: project, sessionId: sessionId, updatedAt: modifiedAt)

                case "message":
                    let role = (payload?["role"] as? String)?.lowercased() ?? ""
                    if role == "user" {
                        return .working(agent: "codex", project: project, sessionId: sessionId, updatedAt: modifiedAt)
                    } else if role == "assistant" {
                        let text = extractCodexMessageText(from: payload)
                        let status: LightStatus = looksLikeQuestion(text) ? .question : .done
                        let detail =
                            firstSummaryLine(text)
                            ?? (status == .question ? "Waiting for your answer" : "Turn finished")
                        return .finished(
                            status: status, agent: "codex", project: project, sessionId: sessionId, detail: detail,
                            updatedAt: modifiedAt)
                    }

                default:
                    continue
                }
            }
        }

        return nil
    }

    // MARK: - Helpers

    private static func readHeadLines(fileURL: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return [] }
        defer { try? handle.close() }
        let data = (try? handle.read(upToCount: headReadBytes)) ?? Data()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        return text.components(separatedBy: .newlines).filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

    private static func readTailLines(fileURL: URL) -> [String] {
        guard let handle = try? FileHandle(forReadingFrom: fileURL) else { return [] }
        defer { try? handle.close() }
        let fileSize = (try? handle.seekToEnd()) ?? 0
        guard fileSize > 0 else { return [] }
        let offset = fileSize > UInt64(tailReadBytes) ? (fileSize - UInt64(tailReadBytes)) : 0
        try? handle.seek(toOffset: offset)
        let data = (try? handle.readToEnd()) ?? Data()
        guard let text = String(data: data, encoding: .utf8) else { return [] }
        var lines = text.components(separatedBy: .newlines)
        // If we started mid-file, drop the first potentially truncated line
        if offset > 0 && !lines.isEmpty {
            lines.removeFirst()
        }
        return lines.filter { !$0.trimmingCharacters(in: .whitespaces).isEmpty }
    }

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
            return nonEmpty(str)
        }
        if let blocks = content as? [[String: Any]] {
            let texts = blocks.compactMap { block -> String? in
                guard (block["type"] as? String) == "text" else { return nil }
                return nonEmpty(block["text"] as? String)
            }
            return texts.isEmpty ? nil : texts.joined(separator: "\n")
        }
        return nil
    }

    private static func extractCodexMessageText(from payload: [String: Any]?) -> String? {
        guard let content = payload?["content"] as? [[String: Any]] else { return nil }
        let texts = content.compactMap { block -> String? in
            nonEmpty(block["text"] as? String)
        }
        return texts.isEmpty ? nil : texts.joined(separator: "\n")
    }

    private static func looksLikeQuestion(_ text: String?) -> Bool {
        guard let text else { return false }
        let lastLine =
            text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last(where: { !$0.isEmpty })
        guard let lastLine else { return false }
        let trimmed = lastLine.trimmingCharacters(in: CharacterSet(charactersIn: "\"'”’*_`)]"))
        return trimmed.hasSuffix("?")
    }

    private static func firstSummaryLine(_ text: String?) -> String? {
        guard let text else { return nil }
        let line =
            text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .first(where: { !$0.isEmpty })
        guard let line, !line.isEmpty else { return nil }
        if line.count > 120 {
            return String(line.prefix(119)) + "…"
        }
        return line
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
            return nil
        }
        return v
    }
}
