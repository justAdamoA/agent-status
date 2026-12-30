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

    private static func process(input: AgyHookInput, env: [String: String]) -> IPCRequest? {
        if input.isSubagent {
            return nil
        }

        let focus = FocusTarget.fromEnvironment(env)

        switch input.hookEventName {
        case "Stop":
            return handleStop(input: input, focus: focus)

        case "PreToolUse":
            guard let tool = input.toolName?.lowercased() else { return nil }
            // Interactive multiple-choice question tool
            if tool == "ask_question" {
                let question = HookText.firstQuestion(in: input.toolArgs) ?? "Waiting for your answer"
                return attention(.question, detail: question, input: input, focus: focus)
            }
            guard let approval = approvalReason(tool: tool, input: input) else { return nil }
            return attention(.approval, detail: approval.detail, delay: approval.delay, input: input, focus: focus)

        case "PostToolUse":
            guard let tool = input.toolName?.lowercased(), let convId = input.conversationId, !convId.isEmpty else {
                return nil
            }
            if tool == "ask_question" {
                return IPCRequest(action: .clear, status: .question, conversationId: convId)
            }
            if approvalReason(tool: tool, input: input) != nil {
                return IPCRequest(action: .clear, status: .approval, conversationId: convId)
            }
            return nil

        case "PreInvocation":
            // Mark this conversation as actively working (and clear any stale finished light for it).
            return IPCRequest(
                action: .workingStart,
                agent: "agy",
                project: input.projectName,
                conversationId: input.conversationId,
                focus: focus
            )

        default:
            return nil
        }
    }

    /// A `set` request for this conversation, subtitled with the user's last prompt.
    private static func attention(
        _ status: LightStatus, detail: String, delay: Double? = nil, input: AgyHookInput, focus: FocusTarget
    ) -> IPCRequest {
        IPCRequest(
            action: .set,
            status: status,
            agent: "agy",
            project: input.projectName,
            subtitle: input.lastUserInput.flatMap { summarizeSingleLine($0, maxLength: 72) },
            detail: detail,
            conversationId: input.conversationId,
            focus: focus,
            delaySeconds: delay
        )
    }

    private static func handleStop(input: AgyHookInput, focus: FocusTarget) -> IPCRequest? {
        let rawReason = (input.terminationReason ?? "").uppercased()
        let reason =
            rawReason.hasPrefix("EXECUTOR_TERMINATION_REASON_")
            ? String(rawReason.dropFirst("EXECUTOR_TERMINATION_REASON_".count))
            : rawReason

        let cancelReasons: Set<String> = [
            "USER_CANCELED",
            "USER_CANCELLED",
            "CANCELED",
            "CANCELLED",
            "INTERRUPTED",
            "ABORTED",
        ]
        if cancelReasons.contains(reason) {
            let convId = input.conversationId
            let targetId = (convId?.isEmpty == false ? convId : nil) ?? "agy:\(input.projectName)"
            return IPCRequest(action: .clear, conversationId: targetId)
        }

        let failureReasons: Set<String> = [
            "ERROR",
            "MAX_INVOCATIONS",
            "MAX_FORCED_INVOCATIONS",
            "MAX_TOKEN_BUDGET_EXCEEDED",
            "TERMINAL_CUSTOM_HOOK",
        ]

        if input.error.nonBlank != nil || failureReasons.contains(reason) {
            let detail: String
            if let err = input.error, !err.isEmpty {
                detail = String(err.prefix(120))
            } else {
                detail = reason.replacingOccurrences(of: "_", with: " ").lowercased()
            }
            return attention(.failed, detail: detail, input: input, focus: focus)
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
            return attention(.question, detail: questionSnippet, input: input, focus: focus)
        }

        let summary = lastReply.flatMap { summarizeSingleLine($0, maxLength: 140) } ?? "Turn finished"
        return attention(.done, detail: summary, input: input, focus: focus)
    }

    /// Why a tool call likely waits for user approval, with the debounce delay for guessed approvals
    /// (nil when the call explicitly asks for review). Nil when the call needs no approval.
    private static func approvalReason(tool: String, input: AgyHookInput) -> (detail: String, delay: Double?)? {
        let args = input.toolArgs
        // Commands bypassing sandbox require user approval
        if tool == "run_command" {
            guard args["BypassSandbox"] as? Bool == true else { return nil }
            let summary =
                (args["toolSummary"] as? String)
                ?? (args["CommandLine"] as? String).map { String($0.prefix(60)) }
                ?? "Command needs approval"
            return (summary, 25.0)
        }

        // File reads/writes/edits requesting artifact feedback, targeting outside workspace, or accessing protected paths
        guard tool == "read_file" || tool == "write_file" || tool == "edit_file" else { return nil }
        if tool == "write_file" || tool == "edit_file",
            let meta = args["ArtifactMetadata"] as? [String: Any],
            meta["RequestFeedback"] as? Bool == true
        {
            return ("Plan / artifact needs review", nil)
        }
        guard let path = args["Path"] as? String else { return nil }
        if isOutsideAllowedPaths(
            path: path, workspaces: input.workspacePaths, artifactDir: input.artifactDirectoryPath)
        {
            let name = URL(fileURLWithPath: path).lastPathComponent
            let prefix = tool == "read_file" ? "Read outside workspace" : "Edit outside workspace"
            return ("\(prefix): \(name)", 2.0)
        }
        if let protectedName = protectedPathDisplayName(path: path) {
            let prefix = tool == "read_file" ? "File access" : "Edit protected file"
            return ("\(prefix): \(protectedName)", 2.0)
        }
        return nil
    }

    private static func protectedPathDisplayName(path: String) -> String? {
        let components = URL(fileURLWithPath: path).standardized.pathComponents
        if let gitIndex = components.firstIndex(of: ".git") {
            return components[gitIndex...].joined(separator: "/")
        }
        guard let last = components.last else { return nil }
        let lower = last.lowercased()
        if lower == ".env" || (lower.hasPrefix(".env.") && !isSafeEnvTemplate(lower)) {
            return last
        }
        return nil
    }

    private static func isSafeEnvTemplate(_ lowerFilename: String) -> Bool {
        lowerFilename.hasSuffix(".example")
            || lowerFilename.hasSuffix(".sample")
            || lowerFilename.hasSuffix(".template")
    }

    private static func isOutsideAllowedPaths(path: String, workspaces: [String], artifactDir: String?) -> Bool {
        let normalized = canonicalPath(path)
        if normalized.hasPrefix("/tmp/") || normalized.hasPrefix("/private/tmp/") {
            return false
        }
        if let artifactDir, !artifactDir.isEmpty {
            let normArt = canonicalPath(artifactDir)
            if normalized == normArt || normalized.hasPrefix(normArt + "/") {
                return false
            }
        }
        guard !workspaces.isEmpty else { return false }
        for ws in workspaces {
            let normWs = canonicalPath(ws)
            if normalized == normWs || normalized.hasPrefix(normWs + "/") {
                return false
            }
        }
        return true
    }

    /// Standardizes a path and resolves symlinks through the deepest existing ancestor so both
    /// existing files and not-yet-created files inside symlinked workspaces compare consistently.
    private static func canonicalPath(_ path: String) -> String {
        var current = URL(fileURLWithPath: path).standardized
        var missing: [String] = []
        let fm = FileManager.default
        while !fm.fileExists(atPath: current.path) {
            let parent = current.deletingLastPathComponent()
            if parent.path == current.path { break }
            missing.append(current.lastPathComponent)
            current = parent
        }
        var resolved = current.resolvingSymlinksInPath().standardized
        for component in missing.reversed() {
            resolved.appendPathComponent(component)
        }
        return resolved.path
    }

    /// Reads the tail of a transcript JSONL file and returns the latest PLANNER_RESPONSE content.
    public static func lastAssistantMessage(atPath path: String) -> String? {
        // Read up to the last 64KB for speed
        let records = JSONLines.tailRecords(
            at: URL(fileURLWithPath: path), limit: 65_536, includeUnterminated: true)
        for obj in records.reversed() {
            if (obj["type"] as? String) == "PLANNER_RESPONSE", let content = obj["content"] as? String,
                !content.trimmingCharacters(in: .whitespacesAndNewlines).isEmpty
            {
                return content
            }
        }
        return nil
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
        let trimmed = last.trimmingCharacters(in: CharacterSet(charactersIn: "*_\"'”’`)]"))
        return trimmed.hasSuffix("?")
    }
}
