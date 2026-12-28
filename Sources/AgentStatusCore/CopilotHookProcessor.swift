import Foundation

/// GitHub Copilot CLI hooks (`~/.copilot/hooks/*.json`, camelCase event names). The event name is passed as an
/// argument (`agent-status hook copilot <event>`) because most payloads do not carry it.
public enum CopilotHookProcessor {
    /// Events the installer wires up; everything else is ignored.
    public static let events = [
        "userPromptSubmitted", "preToolUse", "postToolUse", "notification", "agentStop", "sessionEnd",
    ]

    /// Final assistant text is only written to `events.jsonl` shortly after `agentStop` fires, so the processor
    /// polls for it briefly and falls back to a generic Done.
    public static let transcriptPollSeconds = 1.5
    private static let transcriptTailBytes = 262_144
    private static let transcriptTimestampSlack = 1.0

    /// Translates a Copilot hook payload into an IPCRequest, or nil when the event must not change any light.
    public static func process(
        event: String,
        payloadData: Data,
        env: [String: String] = ProcessInfo.processInfo.environment,
        pollSeconds: Double = transcriptPollSeconds
    ) -> IPCRequest? {
        guard events.contains(event),
            let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
            let convId = (json["sessionId"] as? String).nonBlank
        else { return nil }
        // `copilot -p` runs have no loader process; users only care about sessions they can see.
        if env["COPILOT_CLI"] == "1", (env["COPILOT_LOADER_PID"]).nonBlank == nil { return nil }
        // Subagents share the parent's session id; their own events must never light up the parent.
        if (json["agentId"] as? String).nonBlank != nil { return nil }

        let focus = FocusTarget.fromEnvironment(env)
        let project = projectName(cwd: json["cwd"] as? String, env: env)

        switch event {
        case "userPromptSubmitted", "postToolUse":
            return IPCRequest(
                action: .workingStart, agent: "copilot", project: project, conversationId: convId, focus: focus)

        case "notification":
            // permission_prompt fires only when the approval dialog is really shown; `permissionRequest`
            // also fires for tools that are auto-approved, so it is not hooked.
            guard (json["notification_type"] as? String) == "permission_prompt" else { return nil }
            return attention(
                .approval, detail: approvalDetail(json["message"] as? String),
                project: project, convId: convId, focus: focus)

        case "preToolUse":
            // The installer matches only `ask_user`; the elicitation notification that follows is ignored
            // so one prompt produces exactly one light.
            guard (json["toolName"] as? String) == "ask_user" else { return nil }
            return attention(
                .question, detail: askUserQuestion(json["toolArgs"]) ?? "Waiting for your answer",
                project: project, convId: convId, focus: focus)

        case "agentStop":
            return handleStop(json: json, project: project, convId: convId, focus: focus, pollSeconds: pollSeconds)

        case "sessionEnd":
            return IPCRequest(action: .clear, conversationId: convId)

        default:
            return nil
        }
    }

    /// Stable project label: `COPILOT_PROJECT_DIR` (session directory) wins over the per-event `cwd`.
    static func projectName(cwd: String?, env: [String: String]) -> String {
        for candidate in [env["COPILOT_PROJECT_DIR"], cwd] {
            if let path = candidate, !path.isEmpty {
                let name = URL(fileURLWithPath: path).lastPathComponent
                if !name.isEmpty { return name }
            }
        }
        return "copilot"
    }

    private static func attention(
        _ status: LightStatus, detail: String, project: String, convId: String, focus: FocusTarget
    ) -> IPCRequest {
        IPCRequest(
            action: .set, status: status, agent: "copilot", project: project, detail: detail,
            conversationId: convId, focus: focus)
    }

    /// `Run command: <cmd>` -> the command, `Edit file: <path>` -> `Edit: <file>`, anything else as is.
    static func approvalDetail(_ message: String?) -> String {
        guard let message = message.nonBlank else { return "Permission requested" }
        if message.hasPrefix("Run command: ") {
            return String(message.dropFirst("Run command: ".count).prefix(80))
        }
        if message.hasPrefix("Edit file: ") {
            let path = String(message.dropFirst("Edit file: ".count))
            return "Edit: \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        return String(message.prefix(80))
    }

    /// `toolArgs` is a JSON string: `{"message": "...", "requestedSchema": {...}}`.
    private static func askUserQuestion(_ toolArgs: Any?) -> String? {
        let args: [String: Any]?
        if let text = toolArgs as? String, let data = text.data(using: .utf8) {
            args = try? JSONSerialization.jsonObject(with: data) as? [String: Any]
        } else {
            args = toolArgs as? [String: Any]
        }
        return (args?["message"] as? String).nonBlank.map { String($0.prefix(80)) }
    }

    private static func handleStop(
        json: [String: Any], project: String, convId: String, focus: FocusTarget, pollSeconds: Double
    ) -> IPCRequest {
        let stopTime = (json["timestamp"] as? Double).map { Date(timeIntervalSince1970: $0 / 1000) }
        let reply = (json["transcriptPath"] as? String).nonBlank.flatMap {
            finalAssistantText(atPath: $0, near: stopTime, pollSeconds: pollSeconds)
        }
        if let reply, AgyHookProcessor.textEndsWithQuestion(reply) {
            let detail = AgyHookProcessor.summarizeSingleLine(lastLine(of: reply), maxLength: 140)
            return attention(
                .question, detail: detail ?? "Waiting for your answer", project: project, convId: convId, focus: focus)
        }
        let detail = reply.flatMap { AgyHookProcessor.summarizeSingleLine($0, maxLength: 140) } ?? "Turn finished"
        return attention(.done, detail: detail, project: project, convId: convId, focus: focus)
    }

    private static func lastLine(of text: String) -> String {
        text.components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .last { !$0.isEmpty && !$0.hasPrefix("```") } ?? text
    }

    /// The newest non-empty `assistant.message` written within a second of the stop event (Copilot writes it within
    /// ~0.1 s), waiting briefly for Copilot to flush it (older messages from earlier turns must not be mistaken
    /// for this one).
    static func finalAssistantText(atPath path: String, near stopTime: Date?, pollSeconds: Double) -> String? {
        let url = URL(fileURLWithPath: path)
        let deadline = Date().addingTimeInterval(pollSeconds)
        repeat {
            let records = JSONLines.tailRecords(at: url, limit: transcriptTailBytes, includeUnterminated: true)
            for record in records.reversed() where (record["type"] as? String) == "assistant.message" {
                guard let text = ((record["data"] as? [String: Any])?["content"] as? String).nonBlank else { continue }
                let written = parseTimestamp(record["timestamp"])
                if let stopTime, let written, abs(written.timeIntervalSince(stopTime)) > transcriptTimestampSlack {
                    break // newest message predates this stop: the current turn is not flushed yet
                }
                return text
            }
            if pollSeconds <= 0 { break }
            Thread.sleep(forTimeInterval: 0.05)
        } while Date() < deadline
        return nil
    }

    private static func parseTimestamp(_ value: Any?) -> Date? {
        guard let text = value as? String else { return nil }
        let formatter = ISO8601DateFormatter()
        formatter.formatOptions = [.withInternetDateTime, .withFractionalSeconds]
        return formatter.date(from: text) ?? ISO8601DateFormatter().date(from: text)
    }
}
