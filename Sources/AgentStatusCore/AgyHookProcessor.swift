import Foundation

public struct AgyHookInput {
    public var hookEventName: String
    public var conversationId: String?
    public var rootConversationId: String?
    public var cwd: String?
    public var workspacePaths: [String]
    public var transcriptPath: String?
    public var artifactDirectoryPath: String?
    public var lastUserInput: String?
    public var terminationReason: String?
    public var error: String?
    public var fullyIdle: Bool?
    public var invocationNum: Int?
    public var toolName: String?
    public var toolArgs: [String: Any]

    public init(json: [String: Any]) {
        self.hookEventName = (json["hookEventName"] as? String) ?? ""
        self.conversationId = json["conversationId"] as? String
        self.rootConversationId = json["rootConversationId"] as? String
        self.cwd = json["cwd"] as? String
        self.workspacePaths = (json["workspacePaths"] as? [String]) ?? []
        self.transcriptPath = json["transcriptPath"] as? String
        self.artifactDirectoryPath = json["artifactDirectoryPath"] as? String
        self.lastUserInput = json["lastUserInput"] as? String
        self.terminationReason = json["terminationReason"] as? String
        self.error = json["error"] as? String
        self.fullyIdle = json["fullyIdle"] as? Bool
        self.invocationNum = json["invocationNum"] as? Int

        if let toolCall = json["toolCall"] as? [String: Any] {
            self.toolName = toolCall["name"] as? String
            self.toolArgs = (toolCall["args"] as? [String: Any]) ?? [:]
        } else {
            self.toolName = nil
            self.toolArgs = [:]
        }
    }

    public var isSubagent: Bool {
        guard let conv = conversationId, !conv.isEmpty,
            let root = rootConversationId, !root.isEmpty
        else {
            return false
        }
        return conv != root
    }

    public var projectName: String {
        let candidate = workspacePaths.first ?? cwd
        if let path = candidate, !path.isEmpty {
            return URL(fileURLWithPath: path).lastPathComponent
        }
        return "agy"
    }
}

public enum AgyHookProcessor {
    /// Translates an Antigravity (`agy`) hook payload into an IPCRequest (or nil if no status change).
    public static func process(
        payloadData: Data,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> IPCRequest? {
        guard let obj = try? JSONSerialization.jsonObject(with: payloadData) as? [String: Any] else {
            return nil
        }
        let input = AgyHookInput(json: obj)
        return process(input: input, env: env)
    }

    public static func process(
        input: AgyHookInput,
        env: [String: String] = ProcessInfo.processInfo.environment
    ) -> IPCRequest? {
        if input.isSubagent {
            return nil
        }

        let focus = FocusTarget.fromEnvironment(env, cwd: input.cwd ?? input.workspacePaths.first)
        let project = input.projectName
        let convId = input.conversationId

        switch input.hookEventName {
        case "Stop":
            return handleStop(input: input, project: project, convId: convId, focus: focus)

        case "PreToolUse":
            return handlePreToolUse(input: input, project: project, convId: convId, focus: focus)

        case "PostToolUse":
            return handlePostToolUse(input: input, convId: convId)

        case "PreInvocation":
            // Mark this conversation as actively working (and clear any stale finished light for it).
            return IPCRequest(
                action: .workingStart,
                agent: "agy",
                project: project,
                conversationId: convId,
                focus: focus
            )

        default:
            return nil
        }
    }

    private static func handleStop(
        input: AgyHookInput,
        project: String,
        convId: String?,
        focus: FocusTarget
    ) -> IPCRequest? {
        let rawReason = (input.terminationReason ?? "").uppercased()
        let reason =
            rawReason.hasPrefix("EXECUTOR_TERMINATION_REASON_")
            ? String(rawReason.dropFirst("EXECUTOR_TERMINATION_REASON_".count))
            : rawReason
        let hasError = !(input.error?.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty ?? true)

        let cancelReasons: Set<String> = [
            "USER_CANCELED",
            "USER_CANCELLED",
            "CANCELED",
            "CANCELLED",
            "INTERRUPTED",
            "ABORTED",
        ]
        if cancelReasons.contains(reason) {
            let targetId = (convId?.isEmpty == false ? convId : nil) ?? "agy:\(project)"
            return IPCRequest(action: .clear, conversationId: targetId)
        }

        let failureReasons: Set<String> = [
            "ERROR",
            "MAX_INVOCATIONS",
            "MAX_FORCED_INVOCATIONS",
            "MAX_TOKEN_BUDGET_EXCEEDED",
            "TERMINAL_CUSTOM_HOOK",
        ]

        let subtitle = input.lastUserInput.flatMap { summarizeSingleLine($0, maxLength: 72) }

        if hasError || failureReasons.contains(reason) {
            let detail: String
            if let err = input.error, !err.isEmpty {
                detail = String(err.prefix(120))
            } else {
                detail = reason.replacingOccurrences(of: "_", with: " ").lowercased()
            }
            return IPCRequest(
                action: .set,
                status: .failed,
                agent: "agy",
                project: project,
                subtitle: subtitle,
                detail: detail,
                conversationId: convId,
                focus: focus
            )
        }

        // When background commands or subagents are still running, agy emits Stop with fullyIdle: false
        // and emits a final Stop with fullyIdle: true once everything completes.
        if input.fullyIdle == false {
            return nil
        }

        // Normal completion: inspect latest assistant response for question detection & rich preview.
        let lastReply = input.transcriptPath.flatMap { lastAssistantMessage(atPath: $0) }
        if let lastReply, textEndsWithQuestion(lastReply) {
            let questionSnippet = extractQuestionPreview(lastReply) ?? "Waiting for your answer"
            return IPCRequest(
                action: .set,
                status: .question,
                agent: "agy",
                project: project,
                subtitle: subtitle,
                detail: questionSnippet,
                conversationId: convId,
                focus: focus
            )
        }

        let summary = lastReply.flatMap { summarizeSingleLine($0, maxLength: 140) } ?? "Turn finished"
        return IPCRequest(
            action: .set,
            status: .done,
            agent: "agy",
            project: project,
            subtitle: subtitle,
            detail: summary,
            conversationId: convId,
            focus: focus
        )
    }

    private static func handlePreToolUse(
        input: AgyHookInput,
        project: String,
        convId: String?,
        focus: FocusTarget
    ) -> IPCRequest? {
        guard let tool = input.toolName?.lowercased() else { return nil }
        let subtitle = input.lastUserInput.flatMap { summarizeSingleLine($0, maxLength: 72) }

        // Interactive multiple-choice question tool
        if tool == "ask_question" {
            let firstQuestion = extractFirstQuestion(from: input.toolArgs)
            return IPCRequest(
                action: .set,
                status: .question,
                agent: "agy",
                project: project,
                subtitle: subtitle,
                detail: firstQuestion ?? "Waiting for your answer",
                conversationId: convId,
                focus: focus
            )
        }

        // Commands bypassing sandbox require user approval
        if tool == "run_command" {
            if let bypass = input.toolArgs["BypassSandbox"] as? Bool, bypass {
                let summary =
                    (input.toolArgs["toolSummary"] as? String)
                    ?? (input.toolArgs["CommandLine"] as? String).map { String($0.prefix(60)) }
                    ?? "Command needs approval"
                return IPCRequest(
                    action: .set,
                    status: .approval,
                    agent: "agy",
                    project: project,
                    subtitle: subtitle,
                    detail: summary,
                    conversationId: convId,
                    focus: focus,
                    delaySeconds: 10.0
                )
            }
        }

        // File writes/edits requesting artifact feedback or targeting outside workspace
        if tool == "write_file" || tool == "edit_file" {
            if let meta = input.toolArgs["ArtifactMetadata"] as? [String: Any],
                let reqFeedback = meta["RequestFeedback"] as? Bool, reqFeedback
            {
                return IPCRequest(
                    action: .set,
                    status: .approval,
                    agent: "agy",
                    project: project,
                    subtitle: subtitle,
                    detail: "Plan / artifact needs review",
                    conversationId: convId,
                    focus: focus
                )
            }

            if let path = input.toolArgs["Path"] as? String,
                isOutsideAllowedPaths(
                    path: path, workspaces: input.workspacePaths, artifactDir: input.artifactDirectoryPath)
            {
                return IPCRequest(
                    action: .set,
                    status: .approval,
                    agent: "agy",
                    project: project,
                    subtitle: subtitle,
                    detail: "Edit outside workspace: \(URL(fileURLWithPath: path).lastPathComponent)",
                    conversationId: convId,
                    focus: focus,
                    delaySeconds: 2.0
                )
            }
        }

        return nil
    }

    private static func handlePostToolUse(input: AgyHookInput, convId: String?) -> IPCRequest? {
        guard let tool = input.toolName?.lowercased(), let convId, !convId.isEmpty else {
            return nil
        }

        if tool == "ask_question" {
            return IPCRequest(action: .clear, status: .question, conversationId: convId)
        }

        if tool == "run_command", let bypass = input.toolArgs["BypassSandbox"] as? Bool, bypass {
            return IPCRequest(action: .clear, status: .approval, conversationId: convId)
        }

        if tool == "write_file" || tool == "edit_file" {
            if let meta = input.toolArgs["ArtifactMetadata"] as? [String: Any],
                let reqFeedback = meta["RequestFeedback"] as? Bool, reqFeedback
            {
                return IPCRequest(action: .clear, status: .approval, conversationId: convId)
            }
            if let path = input.toolArgs["Path"] as? String,
                isOutsideAllowedPaths(
                    path: path, workspaces: input.workspacePaths, artifactDir: input.artifactDirectoryPath)
            {
                return IPCRequest(action: .clear, status: .approval, conversationId: convId)
            }
        }

        return nil
    }

    private static func extractFirstQuestion(from args: [String: Any]) -> String? {
        guard let questions = args["questions"] as? [[String: Any]],
            let first = questions.first?["question"] as? String,
            !first.isEmpty
        else {
            return nil
        }
        return String(first.prefix(80))
    }

    private static func isOutsideAllowedPaths(path: String, workspaces: [String], artifactDir: String?) -> Bool {
        let normalized = URL(fileURLWithPath: path).standardized.path
        if normalized.hasPrefix("/tmp/") || normalized.hasPrefix("/private/tmp/") {
            return false
        }
        if let artifactDir, !artifactDir.isEmpty {
            let normArt = URL(fileURLWithPath: artifactDir).standardized.path
            if normalized == normArt || normalized.hasPrefix(normArt + "/") {
                return false
            }
        }
        guard !workspaces.isEmpty else { return false }
        for ws in workspaces {
            let normWs = URL(fileURLWithPath: ws).standardized.path
            if normalized == normWs || normalized.hasPrefix(normWs + "/") {
                return false
            }
        }
        return true
    }

    /// Reads the tail of a transcript JSONL file and returns the latest PLANNER_RESPONSE content.
    public static func lastAssistantMessage(atPath path: String) -> String? {
        guard let handle = FileHandle(forReadingAtPath: path) else { return nil }
        defer { try? handle.close() }

        // Read up to the last 64KB for speed
        let fileSize = (try? handle.seekToEnd()) ?? 0
        let readSize: UInt64 = min(fileSize, 65_536)
        let offset = fileSize - readSize
        try? handle.seek(toOffset: offset)
        guard let data = try? handle.readToEnd(),
            let text = String(data: data, encoding: .utf8)
        else {
            return nil
        }

        let lines = text.split(separator: "\n", omittingEmptySubsequences: true)
        for line in lines.reversed() {
            guard let lineData = line.data(using: .utf8),
                let obj = try? JSONSerialization.jsonObject(with: lineData) as? [String: Any]
            else {
                continue
            }
            if (obj["type"] as? String) == "PLANNER_RESPONSE",
                let content = obj["content"] as? String,
                !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return content
            }
        }
        return nil
    }

    public static func lastAssistantMessageLooksLikeQuestion(atPath path: String) -> Bool {
        guard let content = lastAssistantMessage(atPath: path) else { return false }
        return textEndsWithQuestion(content)
    }

    public static func summarizeSingleLine(_ text: String, maxLength: Int) -> String? {
        // Strip markdown links [label](url) -> label, inline code ticks, bold/italic markers, heading hashes
        var cleaned = text.replacingOccurrences(
            of: #"\[([^\]]+)\]\([^)]+\)"#,
            with: "$1",
            options: .regularExpression
        )
        cleaned =
            cleaned
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") && !$0.hasPrefix("|") && !$0.hasPrefix("---") }
            .first ?? ""
        cleaned =
            cleaned
            .replacingOccurrences(of: "**", with: "")
            .replacingOccurrences(of: "__", with: "")
            .replacingOccurrences(of: "`", with: "")
            .replacingOccurrences(of: #"^#+\s*"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: #"^[-*•]\s+"#, with: "", options: .regularExpression)
            .trimmingCharacters(in: .whitespacesAndNewlines)

        guard !cleaned.isEmpty else { return nil }
        if cleaned.count <= maxLength {
            return cleaned
        }
        let endIdx = cleaned.index(cleaned.startIndex, offsetBy: max(1, maxLength - 1))
        return String(cleaned[..<endIdx]).trimmingCharacters(in: .whitespaces) + "…"
    }

    private static func extractQuestionPreview(_ text: String) -> String? {
        let lines =
            text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty && !$0.hasPrefix("```") }
        guard let last = lines.last else { return nil }
        return summarizeSingleLine(last, maxLength: 140)
    }

    public static func textEndsWithQuestion(_ text: String) -> Bool {
        let lines =
            text
            .components(separatedBy: .newlines)
            .map { $0.trimmingCharacters(in: .whitespacesAndNewlines) }
            .filter { !$0.isEmpty }

        guard let last = lines.last else { return false }
        // Ignore code fences or markdown link-only lines
        if last.hasPrefix("```") { return false }
        // Strip trailing markdown emphasis/quotes/parentheses
        let trimmed = last.trimmingCharacters(in: CharacterSet(charactersIn: "*_\"'`)]"))
        return trimmed.hasSuffix("?")
    }
}
