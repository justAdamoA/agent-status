import Foundation

public struct ClaudeHookInput {
    public var hookEventName: String
    public var sessionId: String?
    public var cwd: String?
    public var toolName: String?
    public var toolInput: [String: Any]
    public var isInterrupt: Bool
    public var notificationType: String?
    public var message: String?
    public var error: String?
    public var errorDetails: String?
    public var lastAssistantMessage: String?
    /// `Stop` only: in-flight background tasks (`type` is `shell`, `subagent`, `monitor`, `workflow`, ...).
    public var backgroundTasks: [[String: Any]]
    /// `Stop` only: session-scoped scheduled wakeups (`CronCreate`, `ScheduleWakeup`, `/loop`).
    public var sessionCrons: [[String: Any]]

    public init(json: [String: Any]) {
        self.hookEventName = (json["hook_event_name"] as? String) ?? ""
        self.sessionId = json["session_id"] as? String
        self.cwd = json["cwd"] as? String
        self.toolName = json["tool_name"] as? String
        self.toolInput = (json["tool_input"] as? [String: Any]) ?? [:]
        self.isInterrupt = (json["is_interrupt"] as? Bool) ?? false
        self.notificationType = json["notification_type"] as? String
        self.message = json["message"] as? String
        self.error = json["error"] as? String
        self.errorDetails = json["error_details"] as? String
        self.lastAssistantMessage = json["last_assistant_message"] as? String
        self.backgroundTasks = (json["background_tasks"] as? [[String: Any]]) ?? []
        self.sessionCrons = (json["session_crons"] as? [[String: Any]]) ?? []
    }

    /// True when the session has finite work that will wake Claude up again on its own: a subagent, workflow or
    /// teammate, or a one-shot scheduled wakeup. Plain `shell` / `monitor` tasks and recurring crons are ignored
    /// because a dev server, `tail -f` or `/loop` may never finish and would hide Done forever.
    public var hasPendingFiniteWork: Bool {
        let finiteTypes: Set<String> = ["subagent", "workflow", "teammate"]
        if backgroundTasks.contains(where: { finiteTypes.contains(($0["type"] as? String) ?? "") }) { return true }
        return sessionCrons.contains { ($0["recurring"] as? Bool) == false }
    }

    /// Stable project label: `CLAUDE_PROJECT_DIR` (session start directory) wins over the per-event `cwd`,
    /// which changes when Claude moves into a subdirectory.
    public func projectName(env: [String: String]) -> String {
        for candidate in [env["CLAUDE_PROJECT_DIR"], cwd] {
            if let path = candidate, !path.isEmpty {
                let name = URL(fileURLWithPath: path).lastPathComponent
                if !name.isEmpty { return name }
            }
        }
        return "claude"
    }
}

public enum ClaudeHookProcessor {
    /// Notification types that mean Claude (or an MCP server) is waiting for the user's input.
    private static let questionNotificationTypes: Set<String> = ["elicitation_dialog", "agent_needs_input"]

    /// `claude -p` / SDK runs report this entrypoint; interactive sessions report `cli`.
    private static let nonInteractiveEntrypoints: Set<String> = ["sdk-cli"]

    /// Translates a Claude Code hook payload (`~/.claude/settings.json` hooks) into an IPCRequest.
    /// Returns nil for events that should not change any light, for non-interactive runs, and for
    /// payloads without a `session_id`.
    public static func process(
        payloadData: Data,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> IPCRequest? {
        guard let obj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            return nil
        }
        return process(input: ClaudeHookInput(json: obj), env: env)
    }

    public static func process(
        input: ClaudeHookInput,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> IPCRequest? {
        // Users only care about sessions they can see, not scripts that call `claude -p`.
        if let entrypoint = env["CLAUDE_CODE_ENTRYPOINT"], nonInteractiveEntrypoints.contains(entrypoint) {
            return nil
        }
        // Every command carries the explicit session id so lights and working state stay per session.
        // It must stay the raw `session_id` (no prefix): it equals the transcript's session id, which is
        // how the passive session watcher knows to yield to hooks.
        guard let convId = nonEmpty(input.sessionId) else {
            return nil
        }
        let focus = FocusTarget.fromEnvironment(env, cwd: input.cwd)
        let project = input.projectName(env: env)

        switch input.hookEventName {
        case "UserPromptSubmit", "PostToolUse":
            return workingStart(project: project, convId: convId, focus: focus)

        case "PostToolUseFailure":
            // A tool interrupted by the user is followed by an Interrupt event that clears the session.
            if input.isInterrupt { return nil }
            return workingStart(project: project, convId: convId, focus: focus)

        case "PermissionRequest":
            // AskUserQuestion also fires PermissionRequest (and PreToolUse) with the same payload; it is a
            // question for the user, not a permission to grant.
            if input.toolName == "AskUserQuestion" {
                return attention(
                    .question, detail: firstQuestion(from: input.toolInput) ?? "Waiting for your answer",
                    project: project, convId: convId, focus: focus)
            }
            return attention(
                .approval, detail: permissionDetail(toolName: input.toolName, toolInput: input.toolInput),
                project: project, convId: convId, focus: focus)

        case "Notification":
            guard let type = input.notificationType, questionNotificationTypes.contains(type) else { return nil }
            let detail = nonEmpty(input.message).map { String($0.prefix(120)) } ?? "Waiting for your answer"
            return attention(.question, detail: detail, project: project, convId: convId, focus: focus)

        case "Stop":
            return handleStop(input: input, project: project, convId: convId, focus: focus)

        case "StopFailure":
            return attention(.failed, detail: failureDetail(input), project: project, convId: convId, focus: focus)

        case "Interrupt", "SessionEnd":
            // Clears the working state and every light owned by this session only.
            return IPCRequest(action: .clear, conversationId: convId)

        default:
            return nil
        }
    }

    private static func workingStart(project: String, convId: String, focus: FocusTarget) -> IPCRequest {
        IPCRequest(action: .workingStart, agent: "claude", project: project, conversationId: convId, focus: focus)
    }

    private static func attention(
        _ status: LightStatus, detail: String, project: String, convId: String, focus: FocusTarget
    ) -> IPCRequest {
        IPCRequest(
            action: .set, status: status, agent: "claude", project: project, detail: detail,
            conversationId: convId, focus: focus)
    }

    private static func handleStop(
        input: ClaudeHookInput, project: String, convId: String, focus: FocusTarget
    ) -> IPCRequest {
        let lastReply = nonEmpty(input.lastAssistantMessage)
        let isQuestion = lastReply.map { AgyHookProcessor.textEndsWithQuestion($0) } ?? false
        // The turn ended but Claude will resume by itself (subagent/workflow/teammate or one-shot wakeup pending):
        // stay Working instead of flashing Done. A question still needs the user, so it is never held back.
        if !isQuestion, input.hasPendingFiniteWork {
            return workingStart(project: project, convId: convId, focus: focus)
        }
        let status: LightStatus = isQuestion ? .question : .done
        let fallback = isQuestion ? "Waiting for your answer" : "Turn finished"
        let detail = lastReply.flatMap { AgyHookProcessor.summarizeSingleLine($0, maxLength: 140) } ?? fallback
        return attention(status, detail: detail, project: project, convId: convId, focus: focus)
    }

    private static func failureDetail(_ input: ClaudeHookInput) -> String {
        let kind = nonEmpty(input.error)?.replacingOccurrences(of: "_", with: " ")
        let extra = nonEmpty(input.errorDetails) ?? nonEmpty(input.lastAssistantMessage)
        let text: String
        switch (kind, extra) {
        case (let kind?, let extra?): text = "\(kind): \(extra)"
        case (let kind?, nil): text = kind
        case (nil, let extra?): text = extra
        default: text = "API error"
        }
        return String(text.prefix(120))
    }

    private static func permissionDetail(toolName: String?, toolInput: [String: Any]) -> String {
        if let cmd = nonEmpty(toolInput["command"] as? String) {
            return String(cmd.prefix(80))
        }
        if let path = nonEmpty((toolInput["file_path"] as? String) ?? (toolInput["path"] as? String)) {
            return "\(toolName ?? "Tool"): \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        if let toolName = nonEmpty(toolName) {
            return "Approve \(toolName)"
        }
        return "Permission requested"
    }

    private static func firstQuestion(from toolInput: [String: Any]) -> String? {
        guard let questions = toolInput["questions"] as? [[String: Any]],
            let first = nonEmpty(questions.first?["question"] as? String)
        else {
            return nil
        }
        return String(first.prefix(80))
    }

    private static func nonEmpty(_ value: String?) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
            return nil
        }
        return v
    }
}
