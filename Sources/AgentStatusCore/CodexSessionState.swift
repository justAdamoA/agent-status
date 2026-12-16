import Foundation

public enum CodexStateChange: Equatable, Sendable {
    case working
    case light(LightStatus, String)
    case clear
}

/// Per-session reducer. Only verified root outcomes can finish a turn.
public struct CodexSessionState: Sendable {
    public private(set) var turnId: String?
    public private(set) var isTerminal = false
    public private(set) var isClosed = false
    public private(set) var display: CodexStateChange?

    private struct Approval: Sendable {
        var ids: Set<String>
        var unmatched: Bool
        var detail: String
        var order: Int
    }
    private struct Question: Sendable {
        var items: [CodexQuestion]
        var order: Int
    }

    private var tools: [String: String] = [:]
    private var completedCalls: [String] = []
    private var approvals: [String: Approval] = [:]
    private var questions: [String: Question] = [:]
    private var retired: [String] = []
    private var lastPromptTime = -Double.greatestFiniteMagnitude
    private var closedTime = -Double.greatestFiniteMagnitude
    private var notBefore = -Double.greatestFiniteMagnitude
    private var lastActivityTime = -Double.greatestFiniteMagnitude
    private var sequence = 0
    private var stopReply: String?
    private var stopIsQuestion = false

    public init(retiredTurnId: String? = nil) {
        if let id = CodexText.nonEmpty(retiredTurnId) { retired = [id] }
    }

    public mutating func apply(_ event: CodexEvent, detail: String? = nil) -> CodexStateChange? {
        guard event.timestamp.isFinite, event.agentId == nil, CodexHookProcessor.events.contains(event.name) else {
            return nil
        }
        if event.name == "SessionStart" {
            if isClosed && event.timestamp > closedTime { self = CodexSessionState() }
            if turnId == nil { notBefore = max(notBefore, event.timestamp) }
            return nil
        }
        guard event.timestamp >= notBefore else { return nil }
        if event.name == "SessionEnd" {
            guard event.timestamp >= max(lastPromptTime, lastActivityTime) else { return nil }
            isClosed = true
            closedTime = event.timestamp
            isTerminal = true
            clearPauses()
            return emit(.clear)
        }
        guard !isClosed else { return nil }
        if event.name == "PreCompact" || event.name == "PostCompact"
            || ((event.name == "PreModelRequest" || event.name == "PostModelRequest")
                && event.kind != nil && event.kind != "sampling")
        {
            return nil
        }
        guard let id = CodexText.nonEmpty(event.turnId), !retired.contains(id) else { return nil }

        if event.name == "UserPromptSubmit" {
            guard event.timestamp >= lastPromptTime else { return nil }
            if turnId != id {
                begin(id)
                lastActivityTime = event.timestamp
            } else if isTerminal {
                return nil
            }
            lastPromptTime = event.timestamp
            lastActivityTime = max(lastActivityTime, event.timestamp)
            // Exact option matching is the approved conservative typed-answer heuristic.
            let answer = event.prompt?.trimmingCharacters(in: .whitespacesAndNewlines).lowercased()
            if let answer {
                let matching = questions.filter { _, question in
                    question.items.contains { $0.options.contains { $0.lowercased() == answer } }
                }
                if matching.count == 1, let match = matching.first, match.value.items.count == 1 {
                    questions.removeValue(forKey: match.key)
                }
            }
            return renderWorkingOrPause()
        }
        if turnId == nil { begin(id) }
        guard turnId == id, !isTerminal else { return nil }
        lastActivityTime = max(lastActivityTime, event.timestamp)
        sequence += 1

        switch event.name {
        case "Interrupt":
            isTerminal = true
            clearPauses()
            return emit(.clear)
        case "PreToolUse":
            if let call = event.toolUseId, !completedCalls.contains(call) {
                if let key = event.toolKey, tools[call] != nil || tools.count < 512 { tools[call] = key }
                if event.toolName == "request_user_input_async", questions.count < 32 {
                    questions[call] = Question(
                        items: event.questions.isEmpty
                            ? [CodexQuestion(title: "Waiting for your answer", options: [])]
                            : event.questions,
                        order: sequence
                    )
                }
            }
            return renderWorkingOrPause()
        case "PermissionRequest":
            let key = event.toolKey ?? "unmatched"
            if approvals[key] == nil, approvals.count < 32 {
                let ids = Set(tools.filter { $0.value == key }.keys)
                approvals[key] = Approval(
                    ids: ids, unmatched: ids.isEmpty, detail: detail ?? "Permission requested", order: sequence
                )
            }
            return renderWorkingOrPause()
        case "PostToolUse":
            if let call = event.toolUseId {
                tools.removeValue(forKey: call)
                if !completedCalls.contains(call) {
                    completedCalls.append(call)
                    if completedCalls.count > 128 { completedCalls.removeFirst() }
                }
                for key in Array(approvals.keys) {
                    guard var approval = approvals[key] else { continue }
                    approval.ids.remove(call)
                    if (approval.unmatched && event.toolKey == key)
                        || (!approval.unmatched && approval.ids.isEmpty)
                    {
                        approvals.removeValue(forKey: key)
                    } else {
                        approvals[key] = approval
                    }
                }
            }
            // The asynchronous question's result only acknowledges acceptance; it never resolves a question.
            return renderWorkingOrPause()
        case "PreModelRequest", "PostModelRequest":
            // Attempts can fail and retry, or be cancelled; a root outcome is the only terminal authority.
            return renderWorkingOrPause()
        case "Stop":
            stopReply = event.reply
            stopIsQuestion = event.replyIsQuestion
            return nil
        default:
            return nil
        }
    }

    public mutating func apply(_ outcome: CodexTurnOutcome) -> CodexStateChange? {
        guard !isClosed, !isTerminal, turnId == outcome.turnId else { return nil }
        isTerminal = true
        if outcome.aborted {
            clearPauses()
            return emit(.clear)
        }
        if let error = outcome.error {
            clearPauses()
            return emit(.light(.failed, CodexText.summary(error) ?? "Codex error"))
        }
        if let question = questions.values.min(by: { $0.order < $1.order }) {
            return emit(.light(.question, question.items.first?.title ?? "Waiting for your answer"))
        }
        let reply = outcome.reply ?? stopReply
        let isQuestion = outcome.reply.map(AgyHookProcessor.textEndsWithQuestion) ?? stopIsQuestion
        return emit(.light(isQuestion ? .question : .done, CodexText.summary(reply) ?? "Turn finished"))
    }

    private mutating func begin(_ id: String) {
        if let previous = turnId {
            retired.append(previous)
            if retired.count > 128 { retired.removeFirst(retired.count - 128) }
        }
        turnId = id
        isTerminal = false
        stopReply = nil
        stopIsQuestion = false
        clearPauses()
    }

    private mutating func clearPauses() {
        tools.removeAll()
        completedCalls.removeAll()
        approvals.removeAll()
        questions.removeAll()
    }

    private mutating func renderWorkingOrPause() -> CodexStateChange? {
        if let approval = approvals.values.min(by: { $0.order < $1.order }) {
            return emit(.light(.approval, approval.detail))
        }
        if let question = questions.values.min(by: { $0.order < $1.order }) {
            return emit(.light(.question, question.items.first?.title ?? "Waiting for your answer"))
        }
        return emit(.working)
    }

    private mutating func emit(_ change: CodexStateChange) -> CodexStateChange? {
        if change == display && change != .working { return nil }
        display = change
        return change
    }
}
