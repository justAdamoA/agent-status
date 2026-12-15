import Foundation

public struct CodexHookInput {
    public var hookEventName: String
    public var sessionId: String?
    public var cwd: String?
    public var transcriptPath: String?
    public var toolName: String?
    public var toolInput: [String: Any]
    public var error: String?
    public var stopReason: String?
    public var lastAssistantMessage: String?

    public init(json: [String: Any]) {
        self.hookEventName =
            (json["hook_event_name"] as? String)
            ?? (json["hookEventName"] as? String)
            ?? ""
        self.sessionId =
            (json["session_id"] as? String)
            ?? (json["sessionId"] as? String)
        self.cwd = json["cwd"] as? String
        self.transcriptPath =
            (json["transcript_path"] as? String)
            ?? (json["transcriptPath"] as? String)
        self.toolName =
            (json["tool_name"] as? String)
            ?? (json["toolName"] as? String)
        self.toolInput =
            (json["tool_input"] as? [String: Any])
            ?? (json["toolInput"] as? [String: Any])
            ?? [:]
        self.error = json["error"] as? String
        self.stopReason =
            (json["stop_reason"] as? String)
            ?? (json["stopReason"] as? String)
        self.lastAssistantMessage =
            (json["last_assistant_message"] as? String)
            ?? (json["lastAssistantMessage"] as? String)
    }

    public var projectName: String {
        if let cwd, !cwd.isEmpty {
            return URL(fileURLWithPath: cwd).lastPathComponent
        }
        return "codex"
    }
}

public enum CodexHookProcessor {
    /// Translates a modern OpenAI Codex CLI (`~/.codex/hooks.json`) payload into an IPCRequest.
    public static func process(
        payloadData: Data,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> IPCRequest? {
        guard let obj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            return nil
        }
        return process(input: CodexHookInput(json: obj), env: env)
    }

    public static func process(
        input: CodexHookInput,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> IPCRequest? {
        let focus = FocusTarget.fromEnvironment(env, cwd: input.cwd)
        let project = input.projectName
        let convId = input.sessionId

        switch input.hookEventName {
        case "UserPromptSubmit", "PostToolUse":
            // Starts/refreshes working border and clears any prior paused/finished light for this session.
            return IPCRequest(
                action: .workingStart,
                agent: "codex",
                project: project,
                conversationId: convId,
                focus: focus
            )

        case "PermissionRequest":
            let detail = permissionDetail(toolName: input.toolName, toolInput: input.toolInput)
            return IPCRequest(
                action: .set,
                status: .approval,
                agent: "codex",
                project: project,
                detail: detail,
                conversationId: convId,
                focus: focus
            )

        case "Stop":
            return handleStop(input: input, project: project, convId: convId, focus: focus)

        default:
            return nil
        }
    }

    private static func handleStop(
        input: CodexHookInput,
        project: String,
        convId: String?,
        focus: FocusTarget
    ) -> IPCRequest? {
        let reason = (input.stopReason ?? "").lowercased()
        let hasError = !(input.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        if reason == "aborted" || reason == "interrupted" || reason == "user_canceled" || reason == "cancelled" {
            if let convId, !convId.isEmpty {
                return IPCRequest(action: .clear, conversationId: convId)
            }
            return nil
        }

        let failureReasons: Set<String> = ["error", "failed", "max_tokens", "max_turns", "max_invocations"]
        if hasError || failureReasons.contains(reason) {
            let detail: String
            if let err = input.error, !err.isEmpty {
                detail = String(err.prefix(120))
            } else {
                detail = reason.replacingOccurrences(of: "_", with: " ")
            }
            return IPCRequest(
                action: .set,
                status: .failed,
                agent: "codex",
                project: project,
                detail: detail,
                conversationId: convId,
                focus: focus
            )
        }

        let lastReply =
            (input.lastAssistantMessage?.isEmpty == false ? input.lastAssistantMessage : nil)
            ?? input.transcriptPath.flatMap { lastCodexAssistantMessage(atPath: $0) }

        if let lastReply, AgyHookProcessor.textEndsWithQuestion(lastReply) {
            let snippet = AgyHookProcessor.summarizeSingleLine(lastReply, maxLength: 140) ?? "Waiting for your answer"
            return IPCRequest(
                action: .set,
                status: .question,
                agent: "codex",
                project: project,
                detail: snippet,
                conversationId: convId,
                focus: focus
            )
        }

        let summary = lastReply.flatMap { AgyHookProcessor.summarizeSingleLine($0, maxLength: 140) } ?? "Turn finished"
        return IPCRequest(
            action: .set,
            status: .done,
            agent: "codex",
            project: project,
            detail: summary,
            conversationId: convId,
            focus: focus
        )
    }

    private static func permissionDetail(toolName: String?, toolInput: [String: Any]) -> String {
        if let cmd = toolInput["command"] as? String, !cmd.isEmpty {
            return String(cmd.prefix(80))
        }
        if let path = (toolInput["path"] as? String) ?? (toolInput["file_path"] as? String), !path.isEmpty {
            return "\(toolName ?? "Tool"): \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        if let toolName, !toolName.isEmpty {
            return "Approve \(toolName)"
        }
        return "Permission requested"
    }

    private static func lastCodexAssistantMessage(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        let fileSize = (try? handle.seekToEnd()) ?? 0
        let readSize: UInt64 = min(fileSize, 65_536)
        try? handle.seek(toOffset: fileSize - readSize)
        guard let data = try? handle.readToEnd(),
            let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }

        for line in text.split(separator: "\n", omittingEmptySubsequences: true).reversed() {
            guard let lineData = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else {
                continue
            }
            if let extracted = extractAssistantText(from: obj), !extracted.isEmpty {
                return extracted
            }
        }
        return nil
    }

    private static func extractAssistantText(from obj: [String: Any]) -> String? {
        let role =
            (obj["role"] as? String)?.lowercased()
            ?? ((obj["message"] as? [String: Any])?["role"] as? String)?.lowercased()
        guard role == "assistant" else { return nil }

        if let str = obj["content"] as? String {
            return str
        }
        let contentBlocks =
            (obj["content"] as? [[String: Any]])
            ?? ((obj["message"] as? [String: Any])?["content"] as? [[String: Any]])
        if let blocks = contentBlocks {
            let texts = blocks.compactMap { $0["text"] as? String }
            if !texts.isEmpty {
                return texts.joined(separator: "\n")
            }
        }
        return nil
    }
}
