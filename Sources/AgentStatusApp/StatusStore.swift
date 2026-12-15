import AgentStatusCore
import Combine
import Foundation

@MainActor
final class StatusStore: ObservableObject {
    private static let widgetFormatKey = "AgentStatus.WidgetFormat"
    private static let pillSizeKey = "AgentStatus.PillSize"
    private static let audioVolumeKey = "AgentStatus.AudioVolume"
    private static let audioStyleKey = "AgentStatus.AudioStyle"
    private static let audioMutedKey = "AgentStatus.AudioMuted"
    private static let quietModeEnabledKey = "AgentStatus.QuietModeEnabled"
    private static let quietModeUntilKey = "AgentStatus.QuietModeUntil"
    private static let workingBorderStyleKey = "AgentStatus.WorkingBorderStyle"
    private static let baseBorderStyleKey = "AgentStatus.BaseBorderStyle"
    private static let baseBorderIntensityKey = "AgentStatus.BaseBorderIntensity"
    private static let baseBorderColorKey = "AgentStatus.BaseBorderColor"
    private static let workingTimeoutKey = "AgentStatus.WorkingTimeout"
    private static let lightGlowStyleKey = "AgentStatus.LightGlowStyle"
    private static let widgetThemeKey = "AgentStatus.WidgetTheme"
    private static let showLEDSymbolsKey = "AgentStatus.ShowLEDSymbols"
    private static let passiveWatcherEnabledKey = "AgentStatus.PassiveWatcherEnabled"
    private static let notificationsEnabledKey = "AgentStatus.NotificationsEnabled"
    private static let notificationTypesKey = "AgentStatus.NotificationTypes"

    private let defaults: UserDefaults

    @Published var widgetFormat: WidgetFormat {
        didSet {
            defaults.set(widgetFormat.rawValue, forKey: Self.widgetFormatKey)
        }
    }

    @Published var pillSize: PillSize {
        didSet {
            defaults.set(pillSize.rawValue, forKey: Self.pillSizeKey)
        }
    }

    @Published var audioVolume: AudioVolume {
        didSet {
            defaults.set(audioVolume.rawValue, forKey: Self.audioVolumeKey)
        }
    }

    @Published var audioStyle: AudioStyle {
        didSet {
            defaults.set(audioStyle.rawValue, forKey: Self.audioStyleKey)
        }
    }

    @Published var isAudioMuted: Bool {
        didSet {
            defaults.set(isAudioMuted, forKey: Self.audioMutedKey)
        }
    }

    @Published private(set) var isQuietModeEnabled: Bool {
        didSet {
            defaults.set(isQuietModeEnabled, forKey: Self.quietModeEnabledKey)
        }
    }

    @Published private(set) var quietModeUntil: Date? {
        didSet {
            if let until = quietModeUntil {
                defaults.set(until.timeIntervalSince1970, forKey: Self.quietModeUntilKey)
            } else {
                defaults.removeObject(forKey: Self.quietModeUntilKey)
            }
        }
    }

    @Published var workingBorderStyle: WorkingBorderStyle {
        didSet {
            defaults.set(workingBorderStyle.rawValue, forKey: Self.workingBorderStyleKey)
        }
    }

    @Published var baseBorderStyle: BaseBorderStyle {
        didSet {
            defaults.set(baseBorderStyle.rawValue, forKey: Self.baseBorderStyleKey)
        }
    }

    @Published var baseBorderIntensity: BaseBorderIntensity {
        didSet {
            defaults.set(baseBorderIntensity.rawValue, forKey: Self.baseBorderIntensityKey)
        }
    }

    @Published var baseBorderColor: BaseBorderColor {
        didSet {
            defaults.set(baseBorderColor.rawValue, forKey: Self.baseBorderColorKey)
        }
    }

    @Published var workingTimeout: WorkingTimeout {
        didSet {
            defaults.set(workingTimeout.rawValue, forKey: Self.workingTimeoutKey)
            pruneStaleWorkingSessions()
        }
    }

    @Published var lightGlowStyle: LightGlowStyle {
        didSet {
            defaults.set(lightGlowStyle.rawValue, forKey: Self.lightGlowStyleKey)
        }
    }

    @Published var widgetTheme: WidgetTheme {
        didSet {
            defaults.set(widgetTheme.rawValue, forKey: Self.widgetThemeKey)
        }
    }

    @Published var showLEDSymbols: Bool {
        didSet {
            defaults.set(showLEDSymbols, forKey: Self.showLEDSymbolsKey)
        }
    }

    @Published var passiveWatcherEnabled: Bool {
        didSet {
            defaults.set(passiveWatcherEnabled, forKey: Self.passiveWatcherEnabledKey)
        }
    }

    @Published var notificationsEnabled: Bool {
        didSet {
            defaults.set(notificationsEnabled, forKey: Self.notificationsEnabledKey)
        }
    }

    @Published var enabledNotificationTypes: Set<LightStatus> {
        didSet {
            let raw = enabledNotificationTypes.map(\.rawValue).sorted()
            defaults.set(raw, forKey: Self.notificationTypesKey)
        }
    }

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
    private var hookManagedSessionIds: Set<String> = []

    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
        if let savedFormat = defaults.string(forKey: Self.widgetFormatKey),
            let parsedFormat = WidgetFormat(rawValue: savedFormat)
        {
            self.widgetFormat = parsedFormat
        } else {
            self.widgetFormat = .vertical
        }

        if let saved = defaults.string(forKey: Self.pillSizeKey),
            let parsed = PillSize(rawValue: saved)
        {
            self.pillSize = parsed
        } else {
            self.pillSize = .medium
        }

        if defaults.object(forKey: Self.audioVolumeKey) != nil,
            let parsedVol = AudioVolume(rawValue: defaults.integer(forKey: Self.audioVolumeKey))
        {
            self.audioVolume = parsedVol
        } else {
            self.audioVolume = .high
        }

        if let savedStyle = defaults.string(forKey: Self.audioStyleKey),
            let parsedStyle = AudioStyle(rawValue: savedStyle)
        {
            self.audioStyle = parsedStyle
        } else {
            self.audioStyle = .different
        }

        self.isAudioMuted = defaults.bool(forKey: Self.audioMutedKey)

        let savedQuietEnabled = defaults.bool(forKey: Self.quietModeEnabledKey)
        let savedQuietUntilTs = defaults.double(forKey: Self.quietModeUntilKey)
        let savedQuietUntil: Date? = savedQuietUntilTs > 0 ? Date(timeIntervalSince1970: savedQuietUntilTs) : nil
        if savedQuietEnabled, let until = savedQuietUntil, until <= Date() {
            // Expired while app was closed
            self.isQuietModeEnabled = false
            self.quietModeUntil = nil
            defaults.set(false, forKey: Self.quietModeEnabledKey)
            defaults.removeObject(forKey: Self.quietModeUntilKey)
        } else {
            self.isQuietModeEnabled = savedQuietEnabled
            self.quietModeUntil = savedQuietEnabled ? savedQuietUntil : nil
        }

        if let savedBorder = defaults.string(forKey: Self.workingBorderStyleKey),
            let parsedBorder = WorkingBorderStyle(rawValue: savedBorder)
        {
            self.workingBorderStyle = parsedBorder
        } else {
            self.workingBorderStyle = .pulsing
        }

        if let savedBaseBorder = defaults.string(forKey: Self.baseBorderStyleKey),
            let parsedBaseBorder = BaseBorderStyle(rawValue: savedBaseBorder)
        {
            self.baseBorderStyle = parsedBaseBorder
        } else {
            self.baseBorderStyle = .off
        }

        if let savedBaseIntensity = defaults.string(forKey: Self.baseBorderIntensityKey),
            let parsedBaseIntensity = BaseBorderIntensity(rawValue: savedBaseIntensity)
        {
            self.baseBorderIntensity = parsedBaseIntensity
        } else {
            self.baseBorderIntensity = .subtle
        }

        if let savedBaseColor = defaults.string(forKey: Self.baseBorderColorKey),
            let parsedBaseColor = BaseBorderColor(rawValue: savedBaseColor)
        {
            self.baseBorderColor = parsedBaseColor
        } else {
            self.baseBorderColor = .blue
        }

        if defaults.object(forKey: Self.workingTimeoutKey) != nil,
            let parsedTimeout = WorkingTimeout(rawValue: defaults.integer(forKey: Self.workingTimeoutKey))
        {
            self.workingTimeout = parsedTimeout
        } else {
            self.workingTimeout = .fiveMinutes
        }

        if let savedGlow = defaults.string(forKey: Self.lightGlowStyleKey),
            let parsedGlow = LightGlowStyle(rawValue: savedGlow)
        {
            self.lightGlowStyle = parsedGlow
        } else {
            self.lightGlowStyle = .pulsing
        }

        if let savedTheme = defaults.string(forKey: Self.widgetThemeKey),
            let parsedTheme = WidgetTheme(rawValue: savedTheme)
        {
            self.widgetTheme = parsedTheme
        } else {
            self.widgetTheme = .dark
        }

        if defaults.object(forKey: Self.showLEDSymbolsKey) != nil {
            self.showLEDSymbols = defaults.bool(forKey: Self.showLEDSymbolsKey)
        } else {
            self.showLEDSymbols = true
        }

        if defaults.object(forKey: Self.passiveWatcherEnabledKey) != nil {
            self.passiveWatcherEnabled = defaults.bool(forKey: Self.passiveWatcherEnabledKey)
        } else {
            self.passiveWatcherEnabled = true
        }

        if defaults.object(forKey: Self.notificationsEnabledKey) != nil {
            self.notificationsEnabled = defaults.bool(forKey: Self.notificationsEnabledKey)
        } else {
            self.notificationsEnabled = true
        }

        if let savedTypes = defaults.stringArray(forKey: Self.notificationTypesKey) {
            self.enabledNotificationTypes = Set(savedTypes.compactMap { LightStatus(rawValue: $0) })
        } else {
            self.enabledNotificationTypes = Set(LightStatus.allCases)
        }

        // Periodically expire stale working sessions (e.g. if an agent process crashed or was killed)
        pruneTimer = Timer.scheduledTimer(withTimeInterval: 30, repeats: true) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.pruneStaleWorkingSessions()
            }
        }

        scheduleQuietModeExpiryIfNeeded()
    }

    var isQuietModeActive: Bool {
        guard isQuietModeEnabled else { return false }
        if let until = quietModeUntil, until <= Date() {
            return false
        }
        return true
    }

    var isAudioEffectivelyMuted: Bool {
        isAudioMuted || isQuietModeActive || audioVolume == .off
    }

    func toggleAudioMuted() {
        isAudioMuted.toggle()
    }

    func setQuietMode(enabled: Bool, durationSeconds: TimeInterval? = nil) {
        quietModeTimer?.cancel()
        quietModeTimer = nil
        if enabled {
            isQuietModeEnabled = true
            quietModeUntil = durationSeconds.map { Date().addingTimeInterval($0) }
            scheduleQuietModeExpiryIfNeeded()
        } else {
            isQuietModeEnabled = false
            quietModeUntil = nil
        }
    }

    func toggleQuietMode() {
        setQuietMode(enabled: !isQuietModeActive, durationSeconds: nil)
    }

    var quietModeStatusSuffix: String? {
        guard isQuietModeActive else { return nil }
        guard let until = quietModeUntil else { return "On" }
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
        guard isQuietModeEnabled, let until = quietModeUntil else { return }
        let delay = until.timeIntervalSinceNow
        if delay <= 0 {
            isQuietModeEnabled = false
            quietModeUntil = nil
            return
        }
        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.isQuietModeEnabled = false
            self.quietModeUntil = nil
            self.quietModeTimer = nil
        }
        quietModeTimer = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    var isWorking: Bool {
        !workingSessions.isEmpty
    }

    var sortedWorkingSessions: [WorkingSession] {
        workingSessions.values.sorted { $0.startedAt < $1.startedAt }
    }

    var hasAnyActive: Bool {
        LightStatus.allCases.contains { !(eventsByStatus[$0]?.isEmpty ?? true) }
    }

    var activeStatuses: Set<LightStatus> {
        Set(LightStatus.allCases.filter { !(eventsByStatus[$0]?.isEmpty ?? true) })
    }

    func events(for status: LightStatus) -> [StatusEvent] {
        eventsByStatus[status] ?? []
    }

    func isLit(_ status: LightStatus) -> Bool {
        !(eventsByStatus[status]?.isEmpty ?? true)
    }

    func handle(_ request: IPCRequest) -> IPCResponse {
        switch request.action {
        case .ping:
            return IPCResponse(ok: true, message: "pong", active: snapshot(), working: sortedWorkingSessions)

        case .status:
            return IPCResponse(ok: true, active: snapshot(), working: sortedWorkingSessions)

        case .workingStart:
            let agent = request.agent ?? "agent"
            let project = request.project ?? "workspace"
            let sessionId = nonEmpty(request.conversationId) ?? "\(agent):\(project)"
            if let convId = nonEmpty(request.conversationId) {
                hookManagedSessionIds.insert(convId)
            }
            startWorking(
                id: sessionId,
                agent: agent,
                project: project,
                focus: request.focus
            )
            return IPCResponse(
                ok: true, message: "working \(sessionId)", active: snapshot(), working: sortedWorkingSessions)

        case .workingStop:
            if let convId = nonEmpty(request.conversationId) {
                hookManagedSessionIds.insert(convId)
            }
            stopWorking(id: nonEmpty(request.conversationId))
            return IPCResponse(ok: true, message: "stopped working", active: snapshot(), working: sortedWorkingSessions)

        case .set:
            guard let status = request.status else {
                return IPCResponse(ok: false, message: "Missing status")
            }
            if let convId = nonEmpty(request.conversationId) {
                hookManagedSessionIds.insert(convId)
            }
            let event = StatusEvent(
                status: status,
                agent: request.agent ?? "agent",
                project: request.project ?? "workspace",
                subtitle: request.subtitle,
                detail: request.detail,
                conversationId: request.conversationId,
                focus: request.focus,
                timestamp: Date()
            )
            if let delay = request.delaySeconds, delay > 0 {
                schedulePendingEvent(event, delay: delay)
                return IPCResponse(
                    ok: true, message: "scheduled \(status.rawValue)", active: snapshot(),
                    working: sortedWorkingSessions)
            }
            addEvent(event)
            return IPCResponse(
                ok: true, message: "set \(status.rawValue)", active: snapshot(), working: sortedWorkingSessions)

        case .clear:
            clear(status: request.status, conversationId: request.conversationId)
            return IPCResponse(ok: true, message: "cleared", active: snapshot(), working: sortedWorkingSessions)
        }
    }

    func startWorking(id: String, agent: String, project: String, focus: FocusTarget? = nil) {
        cancelPendingEvents(matchingKey: id)
        let isDefaultSessionKey = id == "\(agent):\(project)"
        // Clear any prior finished/paused light for this exact conversation when work resumes,
        // plus matching ID-less events when using the default agent:project CLI identity.
        for key in LightStatus.allCases {
            eventsByStatus[key]?.removeAll { event in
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
                eventsByStatus[key]?.removeAll { $0.conversationId == convId }
            }
        } else {
            cancelPendingEvents(matchingKey: "\(event.agent):\(event.project)")
            // Also clear default agent:project working key if present
            workingSessions.removeValue(forKey: "\(event.agent):\(event.project)")
            // Deduplicate identical (agent, project) on the same light
            eventsByStatus[event.status]?.removeAll {
                $0.conversationId == nil && $0.agent == event.agent && $0.project == event.project
            }
        }

        var list = eventsByStatus[event.status] ?? []
        list.insert(event, at: 0)
        eventsByStatus[event.status] = list

        if !silent {
            onEventAdded?(event)
        }
    }

    func clear(status: LightStatus? = nil, conversationId: String? = nil) {
        if let convId = conversationId, !convId.isEmpty {
            cancelPendingEvents(matchingKey: convId)
            if let status {
                eventsByStatus[status]?.removeAll { $0.conversationId == convId }
            } else {
                workingSessions.removeValue(forKey: convId)
                for key in LightStatus.allCases {
                    eventsByStatus[key]?.removeAll { $0.conversationId == convId }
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
        let key = nonEmpty(event.conversationId) ?? "\(event.agent):\(event.project)"
        cancelPendingEvents(matchingKey: key)

        let item = DispatchWorkItem { [weak self] in
            guard let self else { return }
            self.pendingEvents.removeValue(forKey: key)
            self.addEvent(event)
        }
        pendingEvents[key] = item
        DispatchQueue.main.asyncAfter(deadline: .now() + delay, execute: item)
    }

    private func cancelPendingEvents(matchingKey key: String) {
        if let existing = pendingEvents.removeValue(forKey: key) {
            existing.cancel()
        }
    }

    private func cancelAllPendingEvents() {
        for item in pendingEvents.values {
            item.cancel()
        }
        pendingEvents.removeAll()
    }

    @discardableResult
    func clickLight(_ status: LightStatus) -> FocusTarget? {
        guard let list = eventsByStatus[status], !list.isEmpty else {
            return nil
        }
        let target = list.first?.focus
        eventsByStatus[status] = []
        return target
    }

    func shouldNotify(for status: LightStatus) -> Bool {
        !isQuietModeActive && notificationsEnabled && enabledNotificationTypes.contains(status)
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
            if let event = eventsByStatus[status]?.first(where: { $0.id == id }) {
                return clickEvent(event)
            }
        }
        return nil
    }

    @discardableResult
    func clickEvent(_ event: StatusEvent) -> FocusTarget? {
        eventsByStatus[event.status]?.removeAll { $0.id == event.id }
        return event.focus
    }

    func snapshot() -> [String: [StatusEvent]] {
        var result: [String: [StatusEvent]] = [:]
        for status in LightStatus.allCases {
            let list = eventsByStatus[status] ?? []
            if !list.isEmpty {
                result[status.rawValue] = list
            }
        }
        return result
    }

    private func pruneStaleWorkingSessions() {
        guard workingTimeout != .never else { return }
        let cutoff = Date().addingTimeInterval(-TimeInterval(workingTimeout.rawValue))
        let filtered = workingSessions.filter { $0.value.updatedAt >= cutoff }
        if filtered.count != workingSessions.count {
            workingSessions = filtered
        }
    }

    private func nonEmpty(_ value: String?) -> String? {
        guard let v = value?.trimmingCharacters(in: .whitespacesAndNewlines), !v.isEmpty else {
            return nil
        }
        return v
    }
}
