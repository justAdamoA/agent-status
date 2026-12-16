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
            let sessionId = CodexText.nonEmpty(json["session_id"] as? String),
            let name = json["hook_event_name"] as? String, events.contains(name),
            CodexText.nonEmpty(json["agent_id"] as? String) == nil,
            json["review_only"] as? Bool != true
        else { return nil }
        if name == "PreModelRequest" || name == "PostModelRequest",
            let threadId = CodexText.nonEmpty(json["thread_id"] as? String), threadId != sessionId
        {
            return nil
        }
        let event = CodexEvent(json: json)
        guard name == "SessionStart" || name == "SessionEnd" || event.turnId != nil else { return nil }
        let cwd = CodexText.nonEmpty(json["cwd"] as? String)
        let project = cwd.map { URL(fileURLWithPath: $0).lastPathComponent }.flatMap(CodexText.nonEmpty) ?? "codex"
        var request = IPCRequest(
            action: .ping, agent: "codex", project: project, conversationId: sessionId,
            focus: FocusTarget.fromEnvironment(env, cwd: cwd), codexEvent: event
        )
        switch name {
        case "UserPromptSubmit", "PostToolUse":
            request.action = .workingStart
        case "PermissionRequest":
            request.action = .set
            request.status = .approval
            request.detail = permissionDetail(
                toolName: event.toolName, input: json["tool_input"] as? [String: Any] ?? [:])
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

    private static func permissionDetail(toolName: String?, input: [String: Any]) -> String {
        if let command = CodexText.nonEmpty(input["command"] as? String) {
            return CodexText.summary(command) ?? "Permission requested"
        }
        if let path = CodexText.nonEmpty((input["path"] as? String) ?? (input["file_path"] as? String)) {
            return "\(toolName ?? "Tool"): \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        return toolName.map { "Approve \($0)" } ?? "Permission requested"
    }
}
