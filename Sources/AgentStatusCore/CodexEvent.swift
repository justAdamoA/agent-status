import CryptoKit
import Foundation

/// Bounded Codex-specific metadata carried by the existing IPC actions.
public struct CodexEvent: Codable, Sendable {
    public var name: String
    public var turnId: String?
    public var transcriptPath: String?
    public var toolName: String?
    public var toolUseId: String?
    public var toolKey: String?
    public var questions: [CodexQuestion]
    public var prompt: String?
    public var agentId: String?
    public var kind: String?
    public var reply: String?
    public var replyIsQuestion: Bool
    public var timestamp: Double

    public init(json: [String: Any], timestamp: Double = Date().timeIntervalSince1970) {
        name = (json["hook_event_name"] as? String) ?? ""
        turnId = CodexText.nonEmpty(json["turn_id"] as? String)
        transcriptPath = CodexText.nonEmpty(json["transcript_path"] as? String)
        toolName = CodexText.nonEmpty(json["tool_name"] as? String)
        toolUseId = CodexText.nonEmpty(json["tool_use_id"] as? String)
        agentId = CodexText.nonEmpty(json["agent_id"] as? String)
        kind = json["kind"] as? String
        prompt = (json["prompt"] as? String).map { String($0.prefix(4096)) }
        let lastReply = CodexText.nonEmpty(json["last_assistant_message"] as? String)
        reply = CodexText.summary(lastReply)
        replyIsQuestion = lastReply.map(AgyHookProcessor.textEndsWithQuestion) ?? false
        self.timestamp = timestamp

        let input = json["tool_input"] as? [String: Any] ?? [:]
        questions = ((input["questions"] as? [[String: Any]]) ?? []).prefix(4).map {
            CodexQuestion(
                title: CodexText.summary(($0["title"] as? String) ?? ($0["question"] as? String))
                    ?? "Waiting for your answer",
                options: (($0["options"] as? [String]) ?? []).prefix(8).map { String($0.prefix(80)) }
            )
        }
        if let toolName {
            // PermissionRequest adds metadata absent from the corresponding Pre/PostToolUse input.
            var comparable = input
            comparable.removeValue(forKey: "description")
            if toolName == "Bash" { comparable.removeValue(forKey: "sandbox_permissions") }
            let bytes = (try? JSONSerialization.data(withJSONObject: comparable, options: [.sortedKeys])) ?? Data()
            let digest = SHA256.hash(data: bytes).map { String(format: "%02x", $0) }.joined()
            toolKey = "\(toolName):\(digest)"
        }
    }
}

public struct CodexQuestion: Codable, Equatable, Sendable {
    public var title: String
    public var options: [String]

    public init(title: String, options: [String]) {
        self.title = title
        self.options = options
    }
}

public enum CodexText {
    public static func nonEmpty(_ value: String?) -> String? {
        guard let value = value?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }

    public static func summary(_ value: String?) -> String? {
        value.flatMap { AgyHookProcessor.summarizeSingleLine($0, maxLength: 140) }
    }

    public static func errorDetail(_ value: Any?) -> String? {
        extractError(value, depth: 0).flatMap { summary($0) }
    }

    private static func extractError(_ value: Any?, depth: Int) -> String? {
        guard depth < 5 else { return nil }
        if let object = value as? [String: Any] {
            return extractError(object["message"], depth: depth + 1)
                ?? extractError(object["error"], depth: depth + 1)
                ?? nonEmpty(object["code"] as? String)
        }
        guard let text = nonEmpty(value as? String) else { return nil }
        if text.utf8.count <= 65_536, let data = text.data(using: .utf8),
            let object = try? JSONSerialization.jsonObject(with: data) as? [String: Any],
            let extracted = extractError(object, depth: depth + 1)
        {
            return extracted
        }
        return text
    }
}
