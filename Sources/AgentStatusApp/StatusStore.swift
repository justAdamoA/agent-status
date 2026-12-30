import AgentStatusCore
import Combine
import Foundation

@MainActor
final class StatusStore: ObservableObject {
    static let maxEventsPerStatus = 100
    static let maxWorkingSessions = 256
    static let maxPendingEvents = 256
    static let maxHookManagedSessionIds = 1024
    static let maxDelaySeconds: Double = 3600
    static let maxIdentifierLength = 128
    static let maxSubtitleLength = 256
    static let maxDetailLength = 1024

    /// UserDefaults keys. Names and stored value formats are persisted, so never rename them.
    private enum Key: String {
        case widgetFormat = "AgentStatus.WidgetFormat"
        case pillSize = "AgentStatus.PillSize"
        case audioVolume = "AgentStatus.AudioVolume"
        case audioStyle = "AgentStatus.AudioStyle"
        case audioMuted = "AgentStatus.AudioMuted"
        /// Obsolete: replaced by `quietModeUntil` (`.distantFuture` = until turned off). Migrated on load.
        case quietModeEnabled = "AgentStatus.QuietModeEnabled"
        case quietModeUntil = "AgentStatus.QuietModeUntil"
        case workingBorderStyle = "AgentStatus.WorkingBorderStyle"
        case baseBorderStyle = "AgentStatus.BaseBorderStyle"
        case baseBorderIntensity = "AgentStatus.BaseBorderIntensity"
        case baseBorderColor = "AgentStatus.BaseBorderColor"
        case workingTimeout = "AgentStatus.WorkingTimeout"
        case lightGlowStyle = "AgentStatus.LightGlowStyle"
        case widgetTheme = "AgentStatus.WidgetTheme"
        case showLEDSymbols = "AgentStatus.ShowLEDSymbols"
        case passiveWatcherEnabled = "AgentStatus.PassiveWatcherEnabled"
        case notificationsEnabled = "AgentStatus.NotificationsEnabled"
        case skipNotificationsWhenFocused = "AgentStatus.SkipNotificationsWhenFocused"
        case notificationTypes = "AgentStatus.NotificationTypes"
        case hotkeysEnabled = "AgentStatus.HotkeysEnabled"
        case hotkeyOrder = "AgentStatus.HotkeyOrder"
        case menuBarStyle = "AgentStatus.MenuBarStyle"
        case hoverStyle = "AgentStatus.HoverStyle"
        case floatingWidgetVisible = "AgentStatus.FloatingWidgetVisible"
    }

    private let defaults: UserDefaults

    @Published var widgetFormat: WidgetFormat { didSet { save(widgetFormat.rawValue, .widgetFormat) } }
    @Published var pillSize: PillSize { didSet { save(pillSize.rawValue, .pillSize) } }
    @Published var audioVolume: AudioVolume { didSet { save(audioVolume.rawValue, .audioVolume) } }
    @Published var audioStyle: AudioStyle { didSet { save(audioStyle.rawValue, .audioStyle) } }
    @Published var isAudioMuted: Bool { didSet { save(isAudioMuted, .audioMuted) } }
    /// When Quiet Mode ends: `nil` = off, `.distantFuture` = until turned off.
    @Published private(set) var quietModeUntil: Date? {
        didSet { save(quietModeUntil?.timeIntervalSince1970, .quietModeUntil) }
    }
    @Published var workingBorderStyle: BorderStyle {
        didSet { save(workingBorderStyle.rawValue, .workingBorderStyle) }
    }
    @Published var baseBorderStyle: BorderStyle { didSet { save(baseBorderStyle.rawValue, .baseBorderStyle) } }
    @Published var baseBorderIntensity: BaseBorderIntensity {
        didSet { save(baseBorderIntensity.rawValue, .baseBorderIntensity) }
    }
    @Published var baseBorderColor: BaseBorderColor { didSet { save(baseBorderColor.rawValue, .baseBorderColor) } }
    @Published var workingTimeout: WorkingTimeout {
        didSet {
            save(workingTimeout.rawValue, .workingTimeout)
            pruneStaleWorkingSessions()
        }
    }
    @Published var lightGlowStyle: LightGlowStyle { didSet { save(lightGlowStyle.rawValue, .lightGlowStyle) } }
    @Published var widgetTheme: WidgetTheme { didSet { save(widgetTheme.rawValue, .widgetTheme) } }
    @Published var showLEDSymbols: Bool { didSet { save(showLEDSymbols, .showLEDSymbols) } }
    @Published var passiveWatcherEnabled: Bool { didSet { save(passiveWatcherEnabled, .passiveWatcherEnabled) } }
    @Published var notificationsEnabled: Bool { didSet { save(notificationsEnabled, .notificationsEnabled) } }
    @Published var skipNotificationsWhenFocused: Bool {
        didSet { save(skipNotificationsWhenFocused, .skipNotificationsWhenFocused) }
    }
    @Published var enabledNotificationTypes: Set<LightStatus> {
        didSet { save(enabledNotificationTypes.map(\.rawValue).sorted(), .notificationTypes) }
    }
    @Published var hotkeysEnabled: Bool { didSet { save(hotkeysEnabled, .hotkeysEnabled) } }
    @Published var hotkeyOrder: HotkeyOrder { didSet { save(hotkeyOrder.rawValue, .hotkeyOrder) } }
    @Published var menuBarStyle: MenuBarStyle { didSet { save(menuBarStyle.rawValue, .menuBarStyle) } }
    @Published var hoverStyle: HoverStyle { didSet { save(hoverStyle.rawValue, .hoverStyle) } }
    @Published var isFloatingWidgetVisible: Bool { didSet { save(isFloatingWidgetVisible, .floatingWidgetVisible) } }

    @Published private(set) var eventsByStatus: [LightStatus: [StatusEvent]] = [
        .done: [],
        .failed: [],
        .question: [],
        .approval: [],
    ]

    @Published private(set) var workingSessions: [String: WorkingSession] = [:]

    var onEventAdded: ((StatusEvent) -> Void)?
    private var pruneTimer: Timer?
    private var quietModeTimer: DispatchWorkItem?
    private var pendingEvents: [String: DispatchWorkItem] = [:]
    private var pendingEventOrder: [String] = []
    private var hookManagedSessionIds: Set<String> = []
    private var hookManagedOrder: [String] = []

    var pendingEventCount: Int { pendingEvents.count }

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        widgetFormat = Self.load(defaults, .widgetFormat, .vertical)
        pillSize = Self.load(defaults, .pillSize, .medium)
        audioVolume = Self.load(defaults, .audioVolume, .high)
        audioStyle = Self.load(defaults, .audioStyle, .different)
        isAudioMuted = Self.load(defaults, .audioMuted, false)
        quietModeUntil = Self.loadQuietModeUntil(defaults)
        workingBorderStyle = Self.load(defaults, .workingBorderStyle, .pulsing)
        baseBorderStyle = Self.load(defaults, .baseBorderStyle, .off)
        baseBorderIntensity = Self.load(defaults, .baseBorderIntensity, .subtle)
        baseBorderColor = Self.load(defaults, .baseBorderColor, .blue)
        workingTimeout = Self.load(defaults, .workingTimeout, .fiveMinutes)
        lightGlowStyle = Self.load(defaults, .lightGlowStyle, .pulsing)
        widgetTheme = Self.load(defaults, .widgetTheme, .dark)
        showLEDSymbols = Self.load(defaults, .showLEDSymbols, true)
        passiveWatcherEnabled = Self.load(defaults, .passiveWatcherEnabled, true)
        notificationsEnabled = Self.load(defaults, .notificationsEnabled, true)
        skipNotificationsWhenFocused = Self.load(defaults, .skipNotificationsWhenFocused, true)
        enabledNotificationTypes =
            defaults.stringArray(forKey: Key.notificationTypes.rawValue)
            .map { Set($0.compactMap(LightStatus.init(rawValue:))) } ?? Set(LightStatus.allCases)
        hotkeysEnabled = Self.load(defaults, .hotkeysEnabled, true)
        hotkeyOrder = Self.load(defaults, .hotkeyOrder, .latestFirst)
        menuBarStyle = Self.load(defaults, .menuBarStyle, .compact)
        hoverStyle = Self.load(defaults, .hoverStyle, .unified)
        isFloatingWidgetVisible = Self.load(defaults, .floatingWidgetVisible, true)

        // Periodically expire stale working sessions (e.g. if an agent process crashed or was killed)
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneStaleWorkingSessions()
            }
        }

        scheduleQuietModeExpiryIfNeeded()
    }

    // MARK: - Preference persistence

    private func save(_ value: Any?, _ key: Key) {
        if let value {
            defaults.set(value, forKey: key.rawValue)
        } else {
            defaults.removeObject(forKey: key.rawValue)
        }
    }

    private static func load<E: RawRepresentable>(_ defaults: UserDefaults, _ key: Key, _ fallback: E) -> E
    where E.RawValue == String {
        defaults.string(forKey: key.rawValue).flatMap(E.init(rawValue:)) ?? fallback
    }

    private static func load<E: RawRepresentable>(_ defaults: UserDefaults, _ key: Key, _ fallback: E) -> E
    where E.RawValue == Int {
        guard defaults.object(forKey: key.rawValue) != nil else { return fallback }
        return E(rawValue: defaults.integer(forKey: key.rawValue)) ?? fallback
    }

    private static func load(_ defaults: UserDefaults, _ key: Key, _ fallback: Bool) -> Bool {
        defaults.object(forKey: key.rawValue) != nil ? defaults.bool(forKey: key.rawValue) : fallback
    }

    /// Loads (and re-persists) the Quiet Mode end date, migrating the obsolete enabled flag and dropping expired dates.
    private static func loadQuietModeUntil(_ defaults: UserDefaults) -> Date? {
        let ts = defaults.double(forKey: Key.quietModeUntil.rawValue)
        var until: Date? = ts > 0 ? Date(timeIntervalSince1970: ts) : nil
        let legacyKey = Key.quietModeEnabled.rawValue
        if defaults.object(forKey: legacyKey) != nil {
            // Old schema: the date only counted while enabled; enabled with no date meant "until turned off".
            until = defaults.bool(forKey: legacyKey) ? (until ?? .distantFuture) : nil
            defaults.removeObject(forKey: legacyKey)
        }
        if let date = until, date <= Date() {
            until = nil
        }
        if let until {
            defaults.set(until.timeIntervalSince1970, forKey: Key.quietModeUntil.rawValue)
        } else {
            defaults.removeObject(forKey: Key.quietModeUntil.rawValue)
        }
        return until
    }

    // MARK: - Audio & Quiet Mode

    var isQuietModeActive: Bool {
        quietModeUntil.map { $0 > Date() } ?? false
    }

    var isAudioEffectivelyMuted: Bool {
        isAudioMuted || isQuietModeActive || audioVolume == .off
    }

    func toggleAudioMuted() {
        isAudioMuted.toggle()
    }

    /// Turns Quiet Mode on (for `durationSeconds`, or until turned off when nil) or off.
    func setQuietMode(enabled: Bool, durationSeconds: TimeInterval? = nil) {
        quietModeUntil = enabled ? durationSeconds.map { Date().addingTimeInterval($0) } ?? .distantFuture : nil
        scheduleQuietModeExpiryIfNeeded()
    }

    func toggleQuietMode() {
        setQuietMode(enabled: !isQuietModeActive)
    }

    var quietModeStatusSuffix: String? {
        guard isQuietModeActive, let until = quietModeUntil else { return nil }
        guard until != .distantFuture else { return "On" }
        let remaining = max(1, Int(ceil(until.timeIntervalSinceNow / 60.0)))
        if remaining >= 60 {
            let hours = remaining / 60
            let mins = remaining % 60
            return mins > 0 ? "On · \(hours)h \(mins)m left" : "On · \(hours)h left"
        }
        return "On · \(remaining)m left"
    }

    private func scheduleQuietModeExpiryIfNeeded() {
        quietModeTimer?.cancel()
        quietModeTimer = nil
        guard let until = quietModeUntil, until != .distantFuture else { return }
        let delay = until.timeIntervalSinceNow
        if delay <= 0 {
            quietModeUntil = nil
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.quietModeUntil = nil
            self.quietModeTimer = nil
        }
        quietModeTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    // MARK: - Lights & working sessions

    var isWorking: Bool {
        !workingSessions.isEmpty
    }

    var sortedWorkingSessions: [WorkingSession] {
        workingSessions.values.sorted { $0.startedAt < $1.startedAt }
    }

    var activeStatuses: Set<LightStatus> {
        Set(LightStatus.allCases.filter(isLit))
    }

    func events(for status: LightStatus) -> [StatusEvent] {
        eventsByStatus[status, default: []]
    }

    func isLit(_ status: LightStatus) -> Bool {
        !events(for: status).isEmpty
    }

    func handle(_ request: IPCRequest) -> IPCResponse {
        func reply(_ message: String? = nil) -> IPCResponse {
            IPCResponse(ok: true, message: message, active: snapshot(), working: sortedWorkingSessions)
        }

        // Session-changing requests mark their conversation as hook-managed so the passive watcher yields.
        let convId = Self.truncated(request.conversationId.nonBlank, limit: Self.maxIdentifierLength)
        let marksHookManaged =
            switch request.action {
            case .workingStart, .workingStop: true
            case .set: request.status != nil
            case .ping, .status, .clear: false
            }
        if let convId, marksHookManaged {
            recordHookManagedSession(convId)
        }

        switch request.action {
        case .ping:
            return reply("pong")

        case .status:
            return reply()

        case .workingStart:
            let agent = Self.truncated(request.agent, limit: Self.maxIdentifierLength) ?? "agent"
            let project = Self.truncated(request.project, limit: Self.maxIdentifierLength) ?? "workspace"
            let sessionId = convId ?? "\(agent):\(project)"
            startWorking(id: sessionId, agent: agent, project: project, focus: request.focus)
            return reply("working \(sessionId)")

        case .workingStop:
            stopWorking(id: convId)
            return reply("stopped working")

        case .set:
            guard let status = request.status else { return IPCResponse(ok: false, message: "Missing status") }
            let event = StatusEvent(
                status: status,
                agent: Self.truncated(request.agent, limit: Self.maxIdentifierLength) ?? "agent",
                project: Self.truncated(request.project, limit: Self.maxIdentifierLength) ?? "workspace",
                subtitle: Self.truncated(request.subtitle, limit: Self.maxSubtitleLength),
                detail: Self.truncated(request.detail, limit: Self.maxDetailLength),
                conversationId: convId,
                focus: request.focus,
                timestamp: Date()
            )
            if let delay = request.delaySeconds, delay.isFinite, delay > 0 {
                schedulePendingEvent(event, delay: min(delay, Self.maxDelaySeconds))
                return reply("scheduled \(status.rawValue)")
            }
            addEvent(event)
            return reply("set \(status.rawValue)")

        case .clear:
            clear(status: request.status, conversationId: convId)
            return reply("cleared")
        }
    }

    func startWorking(id: String, agent: String, project: String, focus: FocusTarget? = nil) {
        cancelPendingEvents(matchingKey: id)
        let isDefaultSessionKey = id == "\(agent):\(project)"
        // Clear any prior finished/paused light for this exact conversation when work resumes,
        // plus matching ID-less events when using the default agent:project CLI identity.
        for key in LightStatus.allCases {
            eventsByStatus[key, default: []].removeAll { event in
                if event.conversationId == id {
                    return true
                }
                return isDefaultSessionKey
                    && (event.conversationId?.isEmpty ?? true)
                    && event.agent == agent
                    && event.project == project
            }
        }
        let now = Date()
        let existing = workingSessions[id]
        if existing == nil && workingSessions.count >= Self.maxWorkingSessions,
            let stalest = workingSessions.min(by: { $0.value.updatedAt < $1.value.updatedAt })?.key
        {
            workingSessions.removeValue(forKey: stalest)
        }
        workingSessions[id] = WorkingSession(
            id: id,
            agent: agent,
            project: project,
            focus: focus ?? existing?.focus,
            startedAt: existing?.startedAt ?? now,
            updatedAt: now
        )
    }

    func applyPassiveState(_ state: PassiveSessionState) {
        guard passiveWatcherEnabled else { return }
        // Yield immediately if real hooks have reported for this session
        guard !hookManagedSessionIds.contains(state.sessionId) else { return }

        switch state {
        case .working(let agent, let project, let sessionId, _):
            startWorking(id: sessionId, agent: agent, project: project, focus: nil)

        case .finished(let status, let agent, let project, let sessionId, let detail, let updatedAt):
            let event = StatusEvent(
                status: status,
                agent: agent,
                project: project,
                detail: detail,
                conversationId: sessionId,
                focus: nil,
                timestamp: updatedAt
            )
            addEvent(event)

        case .cleared(let sessionId):
            clear(status: nil, conversationId: sessionId)
        }
    }

    func stopWorking(id: String? = nil) {
        if let id, !id.isEmpty {
            workingSessions.removeValue(forKey: id)
        } else {
            workingSessions.removeAll()
        }
    }

    func addEvent(_ event: StatusEvent, silent: Bool = false) {
        // If tied to a conversationId, remove older events, pending timers & working status for that conversation
        if let convId = event.conversationId, !convId.isEmpty {
            cancelPendingEvents(matchingKey: convId)
            workingSessions.removeValue(forKey: convId)
            for key in LightStatus.allCases {
                eventsByStatus[key, default: []].removeAll { $0.conversationId == convId }
            }
        } else {
            cancelPendingEvents(matchingKey: "\(event.agent):\(event.project)")
            // Also clear default agent:project working key if present
            workingSessions.removeValue(forKey: "\(event.agent):\(event.project)")
            // Deduplicate identical (agent, project) on the same light
            eventsByStatus[event.status, default: []].removeAll {
                $0.conversationId == nil && $0.agent == event.agent && $0.project == event.project
            }
        }

        eventsByStatus[event.status, default: []].insert(event, at: 0)
        if let count = eventsByStatus[event.status]?.count, count > Self.maxEventsPerStatus {
            eventsByStatus[event.status]?.removeLast(count - Self.maxEventsPerStatus)
        }

        if !silent {
            onEventAdded?(event)
        }
    }

    func clear(status: LightStatus? = nil, conversationId: String? = nil) {
        if let convId = conversationId, !convId.isEmpty {
            cancelPendingEvents(matchingKey: convId)
            if let status {
                eventsByStatus[status, default: []].removeAll { $0.conversationId == convId }
            } else {
                workingSessions.removeValue(forKey: convId)
                for key in LightStatus.allCases {
                    eventsByStatus[key, default: []].removeAll { $0.conversationId == convId }
                }
            }
            return
        }

        if let status {
            eventsByStatus[status] = []
        } else {
            cancelAllPendingEvents()
            workingSessions.removeAll()
            for key in LightStatus.allCases {
                eventsByStatus[key] = []
            }
        }
    }

    private func schedulePendingEvent(_ event: StatusEvent, delay: Double) {
        let key = event.conversationId.nonBlank ?? "\(event.agent):\(event.project)"
        cancelPendingEvents(matchingKey: key)

        while pendingEvents.count >= Self.maxPendingEvents, !pendingEventOrder.isEmpty {
            let oldestKey = pendingEventOrder.removeFirst()
            pendingEvents.removeValue(forKey: oldestKey)?.cancel()
        }

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingEvents.removeValue(forKey: key)
            self.pendingEventOrder.removeAll { $0 == key }
            self.addEvent(event)
        }
        pendingEvents[key] = item
        pendingEventOrder.append(key)
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelPendingEvents(matchingKey key: String) {
        if let existing = pendingEvents.removeValue(forKey: key) {
            existing.cancel()
            pendingEventOrder.removeAll { $0 == key }
        }
    }

    private func cancelAllPendingEvents() {
        for item in pendingEvents.values {
            item.cancel()
        }
        pendingEvents.removeAll()
        pendingEventOrder.removeAll()
    }

    private func recordHookManagedSession(_ id: String) {
        guard !hookManagedSessionIds.contains(id) else { return }
        if hookManagedSessionIds.count >= Self.maxHookManagedSessionIds, !hookManagedOrder.isEmpty {
            hookManagedSessionIds.remove(hookManagedOrder.removeFirst())
        }
        hookManagedSessionIds.insert(id)
        hookManagedOrder.append(id)
    }

    private static func truncated(_ value: String?, limit: Int) -> String? {
        guard let value else { return nil }
        return value.count > limit ? String(value.prefix(limit)) : value
    }

    @discardableResult
    func clickLight(_ status: LightStatus) -> FocusTarget? {
        guard let target = events(for: status).first else { return nil }
        eventsByStatus[status] = []
        return target.focus
    }

    func shouldNotify(for status: LightStatus) -> Bool {
        !isQuietModeActive && notificationsEnabled && enabledNotificationTypes.contains(status)
    }

    func shouldNotify(for event: StatusEvent, frontmostBundleId: String? = nil) -> Bool {
        guard shouldNotify(for: event.status) else { return false }
        if skipNotificationsWhenFocused,
            let eventBundleId = event.focus?.bundleId, !eventBundleId.isEmpty,
            let frontmostBundleId, !frontmostBundleId.isEmpty,
            eventBundleId.caseInsensitiveCompare(frontmostBundleId) == .orderedSame
        {
            return false
        }
        return true
    }

    func toggleNotificationType(_ status: LightStatus) {
        if enabledNotificationTypes.contains(status) {
            enabledNotificationTypes.remove(status)
        } else {
            enabledNotificationTypes.insert(status)
        }
    }

    @discardableResult
    func clickEvent(id: String) -> FocusTarget? {
        for status in LightStatus.allCases {
            if let event = events(for: status).first(where: { $0.id == id }) {
                return clickEvent(event)
            }
        }
        return nil
    }

    @discardableResult
    func clickEvent(_ event: StatusEvent) -> FocusTarget? {
        eventsByStatus[event.status, default: []].removeAll { $0.id == event.id }
        return event.focus
    }

    @discardableResult
    func popNextEvent(for status: LightStatus) -> StatusEvent? {
        let list = events(for: status)
        let next: StatusEvent? =
            switch hotkeyOrder {
            case .latestFirst: list.first
            case .earliestFirst: list.last
            }
        guard let next else { return nil }
        _ = clickEvent(next)
        return next
    }

    func snapshot() -> [String: [StatusEvent]] {
        Dictionary(uniqueKeysWithValues: activeStatuses.map { ($0.rawValue, events(for: $0)) })
    }

    private func pruneStaleWorkingSessions() {
        guard workingTimeout != .never else { return }
        let cutoff = Date().addingTimeInterval(-TimeInterval(workingTimeout.rawValue))
        let filtered = workingSessions.filter { $0.value.updatedAt >= cutoff }
        if filtered.count != workingSessions.count {
            workingSessions = filtered
        }
    }
}
