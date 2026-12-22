import Foundation

public enum LightStatus: String, Codable, CaseIterable, Sendable, Identifiable {
    case done
    case failed
    case question
    case approval

    public var id: String { rawValue }

    public var label: String {
        switch self {
        case .done: return "Done"
        case .failed: return "Failed"
        case .question: return "Question"
        case .approval: return "Approval"
        }
    }

    public var emoji: String {
        switch self {
        case .done: return "🟢"
        case .failed: return "🔴"
        case .question: return "🔵"
        case .approval: return "🟡"
        }
    }
}

public struct FocusTarget: Codable, Sendable, Equatable {
    public var bundleId: String?
    public var itermSessionId: String?
    public var tmuxPane: String?

    public init(bundleId: String? = nil, itermSessionId: String? = nil, tmuxPane: String? = nil) {
        self.bundleId = bundleId
        self.itermSessionId = itermSessionId
        self.tmuxPane = tmuxPane
    }

    public static func fromEnvironment(_ env: [String: String] = ProcessInfo.processInfo.environment) -> FocusTarget {
        FocusTarget(
            bundleId: env["__CFBundleIdentifier"].nonBlank ?? bundleId(forTermProgram: env["TERM_PROGRAM"].nonBlank),
            itermSessionId: env["ITERM_SESSION_ID"].nonBlank,
            tmuxPane: env["TMUX_PANE"].nonBlank
        )
    }

    public static func bundleId(forTermProgram termProgram: String?) -> String? {
        guard let tp = termProgram?.lowercased() else { return nil }
        switch tp {
        case "iterm.app", "iterm2": return "com.googlecode.iterm2"
        case "apple_terminal": return "com.apple.Terminal"
        case "ghostty": return "com.mitchellh.ghostty"
        case "warpterminal": return "dev.warp.Warp-Stable"
        case "wezterm": return "com.github.wez.wezterm"
        case "vscode": return "com.microsoft.VSCode"
        case "cursor": return "com.todesktop.230313mzl4w4u92"
        case "kitty": return "net.kovidgoyal.kitty"
        case "alacritty": return "org.alacritty"
        case "zed": return "dev.zed.Zed"
        default: return nil
        }
    }
}

public struct StatusEvent: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var status: LightStatus
    public var agent: String
    public var project: String
    public var subtitle: String?
    public var detail: String?
    public var conversationId: String?
    public var focus: FocusTarget?
    public var timestamp: Date

    public init(
        id: String = UUID().uuidString,
        status: LightStatus,
        agent: String,
        project: String,
        subtitle: String? = nil,
        detail: String? = nil,
        conversationId: String? = nil,
        focus: FocusTarget? = nil,
        timestamp: Date = Date()
    ) {
        self.id = id
        self.status = status
        self.agent = agent
        self.project = project
        self.subtitle = subtitle
        self.detail = detail
        self.conversationId = conversationId
        self.focus = focus
        self.timestamp = timestamp
    }
}

public struct WorkingSession: Codable, Sendable, Equatable, Identifiable {
    public var id: String
    public var agent: String
    public var project: String
    public var focus: FocusTarget?
    public var startedAt: Date
    public var updatedAt: Date

    public init(
        id: String,
        agent: String,
        project: String,
        focus: FocusTarget? = nil,
        startedAt: Date? = nil,
        updatedAt: Date = Date()
    ) {
        self.id = id
        self.agent = agent
        self.project = project
        self.focus = focus
        self.startedAt = startedAt ?? updatedAt
        self.updatedAt = updatedAt
    }

    private enum CodingKeys: String, CodingKey {
        case id, agent, project, focus, startedAt, updatedAt
    }

    public init(from decoder: Decoder) throws {
        let container = try decoder.container(keyedBy: CodingKeys.self)
        self.id = try container.decode(String.self, forKey: .id)
        self.agent = try container.decode(String.self, forKey: .agent)
        self.project = try container.decode(String.self, forKey: .project)
        self.focus = try container.decodeIfPresent(FocusTarget.self, forKey: .focus)
        self.updatedAt = try container.decode(Date.self, forKey: .updatedAt)
        self.startedAt = try container.decodeIfPresent(Date.self, forKey: .startedAt) ?? self.updatedAt
    }

    public func formattedDuration(now: Date = Date()) -> String {
        Self.formatDuration(from: startedAt, to: now)
    }

    public static func formatDuration(from start: Date, to end: Date = Date()) -> String {
        let totalSeconds = max(0, Int(end.timeIntervalSince(start)))
        let hours = totalSeconds / 3600
        let minutes = (totalSeconds % 3600) / 60
        let seconds = totalSeconds % 60
        if hours > 0 {
            return String(format: "%d:%02d:%02d", hours, minutes, seconds)
        }
        return String(format: "%d:%02d", minutes, seconds)
    }
}

public enum IPCAction: String, Codable, Sendable {
    case set
    case clear
    case status
    case ping
    case workingStart = "working_start"
    case workingStop = "working_stop"
}

public struct IPCRequest: Codable, Sendable {
    public var action: IPCAction
    public var status: LightStatus?
    public var agent: String?
    public var project: String?
    public var subtitle: String?
    public var detail: String?
    public var conversationId: String?
    public var focus: FocusTarget?
    public var delaySeconds: Double?
    public var codexEvent: CodexEvent?

    public init(
        action: IPCAction,
        status: LightStatus? = nil,
        agent: String? = nil,
        project: String? = nil,
        subtitle: String? = nil,
        detail: String? = nil,
        conversationId: String? = nil,
        focus: FocusTarget? = nil,
        delaySeconds: Double? = nil,
        codexEvent: CodexEvent? = nil
    ) {
        self.action = action
        self.status = status
        self.agent = agent
        self.project = project
        self.subtitle = subtitle
        self.detail = detail
        self.conversationId = conversationId
        self.focus = focus
        self.delaySeconds = delaySeconds
        self.codexEvent = codexEvent
    }
}

public struct IPCResponse: Codable, Sendable {
    public var ok: Bool
    public var message: String?
    public var active: [String: [StatusEvent]]?
    public var working: [WorkingSession]?

    public init(
        ok: Bool,
        message: String? = nil,
        active: [String: [StatusEvent]]? = nil,
        working: [WorkingSession]? = nil
    ) {
        self.ok = ok
        self.message = message
        self.active = active
        self.working = working
    }
}
