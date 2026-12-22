import Foundation

public enum CodexHookProcessor {
    public static let events = [
        "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse",
        "Stop", "Interrupt", "PreModelRequest", "PostModelRequest", "PreCompact", "PostCompact",
    ]

    /// Packages real Codex events; the app coordinates state and verified root completion.
    public static func process(
        payloadData: Data,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> IPCRequest? {
        guard let json = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any],
            let sessionId = (json["session_id"] as? String).nonBlank,
            let name = json["hook_event_name"] as? String, events.contains(name),
            (json["agent_id"] as? String).nonBlank == nil,
            json["review_only"] as? Bool != true
        else { return nil }
        if name == "PreModelRequest" || name == "PostModelRequest",
            let threadId = (json["thread_id"] as? String).nonBlank, threadId != sessionId
        {
            return nil
        }
        let event = CodexEvent(json: json)
        guard name == "SessionStart" || name == "SessionEnd" || event.turnId != nil else { return nil }
        let cwd = (json["cwd"] as? String).nonBlank
        let project = CodexRolloutMetadata(sessionId: sessionId, cwd: cwd).project ?? "codex"
        var request = IPCRequest(
            action: .ping, agent: "codex", project: project, conversationId: sessionId,
            focus: FocusTarget.fromEnvironment(env), codexEvent: event
        )
        switch name {
        case "UserPromptSubmit", "PostToolUse":
            request.action = .workingStart
        case "PermissionRequest":
            request.action = .set
            request.status = .approval
            request.detail = HookText.permissionDetail(
                toolName: event.toolName, input: json["tool_input"] as? [String: Any] ?? [:],
                pathKeys: ["path", "file_path"], command: { CodexText.summary($0) ?? "Permission requested" })
        case "PreToolUse" where event.toolName == "request_user_input_async":
            request.action = .set
            request.status = .question
            request.detail = event.questions.first?.title ?? "Waiting for your answer"
        case "Interrupt", "SessionEnd":
            request.action = .clear
        default:
            break
        }
        return request
    }
}
