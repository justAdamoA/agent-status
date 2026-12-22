import Foundation

extension Optional where Wrapped == String {
    /// The value trimmed of whitespace and newlines, or nil when it is nil or blank.
    public var nonBlank: String? {
        guard let value = self?.trimmingCharacters(in: .whitespacesAndNewlines), !value.isEmpty else { return nil }
        return value
    }
}

/// Detail strings shared by the hook processors.
enum HookText {
    /// Approval detail for a tool call: its command, else `Tool: file`, else `Approve Tool`.
    /// `pathKeys` are tried in order (the first string-typed key wins, even if blank).
    static func permissionDetail(
        toolName: String?, input: [String: Any], pathKeys: [String], command: (String) -> String
    ) -> String {
        if let cmd = (input["command"] as? String).nonBlank {
            return command(cmd)
        }
        if let path = pathKeys.lazy.compactMap({ input[$0] as? String }).first.nonBlank {
            return "\(toolName ?? "Tool"): \(URL(fileURLWithPath: path).lastPathComponent)"
        }
        if let toolName = toolName.nonBlank {
            return "Approve \(toolName)"
        }
        return "Permission requested"
    }

    /// The first `questions[].question` of an ask-user tool call, trimmed and capped at 80 characters.
    static func firstQuestion(in input: [String: Any]) -> String? {
        guard let questions = input["questions"] as? [[String: Any]],
            let first = (questions.first?["question"] as? String).nonBlank
        else {
            return nil
        }
        return String(first.prefix(80))
    }
}
