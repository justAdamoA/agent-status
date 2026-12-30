import AgentStatusCore
import AppKit
import Combine
import Foundation

/// Menu item that runs a closure instead of dispatching a selector on a target.
private final class ClosureMenuItem: NSMenuItem {
    private let handler: () -> Void

    init(_ title: String, key: String = "", handler: @escaping () -> Void) {
        self.handler = handler
        super.init(title: title, action: #selector(fire), keyEquivalent: key)
        target = self
    }

    @available(*, unavailable)
    required init(coder: NSCoder) {
        fatalError("init(coder:) is not supported")
    }

    @objc private func fire() {
        handler()
    }
}

/// A settings enum shown as a checkmarked submenu.
private protocol MenuChoice: CaseIterable, Equatable {
    var label: String { get }
}

extension WidgetFormat: MenuChoice {}
extension MenuBarStyle: MenuChoice {}
extension HoverStyle: MenuChoice {}
extension PillSize: MenuChoice {}
extension WidgetTheme: MenuChoice {}
extension BorderStyle: MenuChoice {}
extension WorkingTimeout: MenuChoice {}
extension BaseBorderIntensity: MenuChoice {}
extension BaseBorderColor: MenuChoice {}
extension LightGlowStyle: MenuChoice {}
extension AudioVolume: MenuChoice {}
extension AudioStyle: MenuChoice {}
extension HotkeyOrder: MenuChoice {}

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = StatusStore()
    private lazy var codexCoordinator = CodexStatusCoordinator(store: store)
    private let soundPlayer = SoundPlayer()
    private var notificationManager: NotificationManager!
    private var pillController: FloatingPillWindowController!
    private var hoverController: HoverPopoverController!
    private var hoverCoordinator: HoverPopoverCoordinator!
    private var statusItem: NSStatusItem!
    private var statusMenu: NSMenu!
    private var menuBarHoverMonitor: MenuBarHoverMonitor?
    private var menuBarAnimationTimer: Timer?
    private var hotKeyManager: HotKeyManager!
    private var socketServer: SocketServer?
    private var sessionWatcher: SessionFileWatcher?
    private var wakeObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()

    private static let launchAgentLabel = "com.justadamoa.agent-status"
    private static var launchAgentURL: URL {
        FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/LaunchAgents/\(launchAgentLabel).plist")
    }

    func applicationDidFinishLaunching(_ notification: Notification) {
        NSApp.setActivationPolicy(.accessory)

        // Prevent duplicate instances if already running and responsive
        if let pong = try? IPCClient().send(IPCRequest(action: .ping)), pong.ok {
            fputs("AgentStatus is already running.\n", stderr)
            NSApp.terminate(nil)
            return
        }

        notificationManager = NotificationManager { [weak self] eventId, fallbackTarget in
            guard let self else { return }
            let liveTarget = eventId.flatMap { self.store.clickEvent(id: $0) }
            AppFocuser.focus(liveTarget ?? fallbackTarget)
        }
        if store.notificationsEnabled {
            notificationManager.requestAuthorizationIfNeeded()
        }

        store.onEventAdded = { [weak self] event in
            guard let self else { return }
            if !self.store.isAudioEffectivelyMuted {
                self.soundPlayer.play(
                    for: event.status,
                    volume: self.store.audioVolume,
                    style: self.store.audioStyle
                )
            }
            let frontmostBundleId = NSWorkspace.shared.frontmostApplication?.bundleIdentifier
            if self.store.shouldNotify(for: event, frontmostBundleId: frontmostBundleId) {
                self.notificationManager.post(for: event)
            }
        }

        hoverController = HoverPopoverController(
            onSelectEvent: { [weak self] event in
                guard let self else { return }
                self.hoverCoordinator.dismissImmediately()
                let target = self.store.clickEvent(event)
                AppFocuser.focus(target)
            },
            onSelectWorkingSession: { [weak self] session in
                self?.hoverCoordinator.dismissImmediately()
                AppFocuser.focus(session.focus)
            },
            onDismissWorkingSession: { [weak self] session in
                self?.hoverCoordinator.dismissImmediately()
                self?.store.stopWorking(id: session.id)
            },
            onClearAll: { [weak self] in
                self?.hoverCoordinator.dismissImmediately()
                self?.store.clear()
            },
            onHoverCardChanged: { [weak self] hovering in
                self?.hoverCoordinator.hoverCard(hovering)
            }
        )

        hoverCoordinator = HoverPopoverCoordinator(
            hasWorkingSessions: { [weak self] in
                guard let self else { return false }
                return !self.store.sortedWorkingSessions.isEmpty
            },
            isUnifiedHover: { [weak self] in
                self?.store.hoverStyle == .unified
            },
            onShowLight: { [weak self] status, index in
                guard let self else { return }
                self.hoverController.show(
                    for: status,
                    events: self.store.events(for: status),
                    relativeTo: self.pillController.panel.frame,
                    format: self.store.widgetFormat,
                    lightIndex: index,
                    theme: self.store.widgetTheme
                )
            },
            onShowWorking: { [weak self] in
                guard let self else { return }
                self.hoverController.showWorking(
                    sessions: self.store.sortedWorkingSessions,
                    relativeTo: self.pillController.panel.frame,
                    format: self.store.widgetFormat,
                    theme: self.store.widgetTheme
                )
            },
            onShowOverview: { [weak self] anchor in
                guard let self else { return }
                switch anchor {
                case .menuBar:
                    guard
                        let anchorFrame = self.menuBarHoverMonitor?.lastAnchorFrame
                            ?? self.statusItem?.button?.window?.frame
                    else { return }
                    self.hoverController.showOverview(
                        working: self.store.sortedWorkingSessions,
                        eventsByStatus: self.store.eventsByStatus,
                        relativeTo: anchorFrame,
                        theme: self.store.widgetTheme
                    )
                case .pill:
                    self.hoverController.showOverview(
                        working: self.store.sortedWorkingSessions,
                        eventsByStatus: self.store.eventsByStatus,
                        relativeTo: self.pillController.panel.frame,
                        format: self.store.widgetFormat,
                        theme: self.store.widgetTheme
                    )
                }
            },
            onHide: { [weak self] in
                self?.hoverController.hide()
            }
        )

        let pillView = PillView(
            store: store,
            onClickLight: { [weak self] status in
                guard let self else { return }
                self.hoverCoordinator.dismissImmediately()
                if let target = self.store.clickLight(status) {
                    AppFocuser.focus(target)
                }
            },
            onHoverLight: { [weak self] status, index, hovering in
                self?.hoverCoordinator.hoverLight(status, index: index, hovering: hovering)
            },
            onHoverWorking: { [weak self] hovering in
                self?.hoverCoordinator.hoverHousing(hovering)
            }
        )

        pillController = FloatingPillWindowController(rootView: pillView)
        pillController.onDragBegan = { [weak self] in
            self?.hoverCoordinator.dismissImmediately()
        }
        if store.isFloatingWidgetVisible {
            pillController.show()
        }

        setupMenuBar()
        setupHotKeys()
        startSocketServer()
        setupSessionWatcher()
        setupWakeObserver()

        store.$eventsByStatus
            .combineLatest(store.$workingSessions)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.updateMenuBarIcon()
                self.syncMenuBarAnimationTimer()
                self.hoverCoordinator.workingSessionsDidChange()
                self.hoverCoordinator.overviewDidChange()
            }
            .store(in: &cancellables)
        store.$isAudioMuted
            .combineLatest(store.$quietModeUntil, store.$workingBorderStyle)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.updateMenuBarIcon()
                self?.syncMenuBarAnimationTimer()
            }
            .store(in: &cancellables)
        store.$baseBorderStyle
            .combineLatest(store.$baseBorderIntensity, store.$baseBorderColor)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.updateMenuBarIcon()
                self?.syncMenuBarAnimationTimer()
            }
            .store(in: &cancellables)
        store.$menuBarStyle
            .dropFirst()
            .receive(on: RunLoop.main)
            .sink { [weak self] _ in
                self?.applyMenuBarStyle()
            }
            .store(in: &cancellables)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        menuBarHoverMonitor?.stop()
        menuBarHoverMonitor = nil
        menuBarAnimationTimer?.invalidate()
        menuBarAnimationTimer = nil
        sessionWatcher?.stop()
        hotKeyManager?.stop()
        codexCoordinator.stop()
        socketServer?.stop()
    }

    private func setupWakeObserver() {
        wakeObserver = NSWorkspace.shared.notificationCenter.addObserver(
            forName: NSWorkspace.didWakeNotification,
            object: nil,
            queue: .main
        ) { [weak self] _ in
            Task { @MainActor [weak self] in
                self?.handleSystemWake()
            }
        }
    }

    private func handleSystemWake() {
        if let socketServer {
            do {
                _ = try socketServer.ensureListening()
            } catch {
                fputs("Failed to recover IPC socket server after wake: \(error)\n", stderr)
            }
        } else {
            startSocketServer()
        }
    }

    private func setupHotKeys() {
        let manager = HotKeyManager { [weak self] status in
            guard let self else { return }
            self.hoverCoordinator.dismissImmediately()
            guard let event = self.store.popNextEvent(for: status) else { return }
            AppFocuser.focus(event.focus)
        }
        self.hotKeyManager = manager
        if store.hotkeysEnabled {
            manager.start()
        }
    }

    private func setupSessionWatcher() {
        let storeRef = self.store
        let watcher = SessionFileWatcher { state in
            Task { @MainActor in
                storeRef.applyPassiveState(state)
            }
        }
        self.sessionWatcher = watcher
        if store.passiveWatcherEnabled {
            watcher.start()
        }
    }

    private func startSocketServer() {
        let storeRef = self.store
        let codexRef = self.codexCoordinator
        let server = SocketServer { request in
            await MainActor.run {
                if request.agent == "codex", request.codexEvent != nil {
                    return codexRef.handle(request)
                }
                return storeRef.handle(request)
            }
        }
        do {
            try server.start()
            self.socketServer = server
        } catch {
            fputs("Failed to start IPC socket server: \(error)\n", stderr)
        }
    }

    private func setupMenuBar() {
        statusItem = NSStatusBar.system.statusItem(withLength: NSStatusItem.squareLength)

        // One menu for the status item and the widget's right-click; rebuilt in `menuNeedsUpdate`.
        let menu = NSMenu()
        menu.delegate = self
        statusMenu = menu
        pillController.contextMenu = menu
        applyMenuBarStyle()
    }

    private func applyMenuBarStyle() {
        guard let button = statusItem?.button else { return }
        hoverCoordinator.dismissImmediately()
        menuBarHoverMonitor?.stop()
        menuBarHoverMonitor = nil

        switch store.menuBarStyle {
        case .compact:
            statusItem.length = NSStatusItem.squareLength
            button.target = nil
            button.action = nil
            statusItem.menu = statusMenu

        case .expanded:
            statusItem.menu = nil
            statusItem.length = MenuBarWidgetLayout.imageSize.width
            button.target = self
            button.action = #selector(handleExpandedStatusItemClick(_:))
            button.sendAction(on: [.leftMouseUp, .rightMouseUp])
            let monitor = MenuBarHoverMonitor(
                buttonFrameProvider: { [weak self] in
                    self?.statusItem?.button?.window?.frame
                },
                onHoverChanged: { [weak self] hovering, _ in
                    self?.hoverCoordinator.hoverMenuBar(hovering)
                }
            )
            monitor.start()
            menuBarHoverMonitor = monitor
        }

        updateMenuBarIcon()
        syncMenuBarAnimationTimer()
    }

    @objc private func handleExpandedStatusItemClick(_ sender: NSStatusBarButton) {
        let event = NSApp.currentEvent
        let isRightClick =
            event?.type == .rightMouseUp
            || event?.type == .rightMouseDown
            || (event?.modifierFlags.contains(.control) ?? false)
        if isRightClick {
            openStatusMenu()
            return
        }
        if let event {
            let x = sender.convert(event.locationInWindow, from: nil).x
            if let status = MenuBarWidgetLayout.status(atX: x, width: sender.bounds.width), store.isLit(status) {
                hoverCoordinator.dismissImmediately()
                if let target = store.clickLight(status) {
                    AppFocuser.focus(target)
                }
                return
            }
        }
        openStatusMenu()
    }

    private func openStatusMenu() {
        hoverCoordinator.dismissImmediately()
        statusItem.menu = statusMenu
        statusItem.button?.performClick(nil)
    }

    private func syncMenuBarAnimationTimer() {
        let shouldAnimate =
            store.menuBarStyle == .expanded
            && MenuBarWidgetRenderer.needsAnimation(
                isWorking: store.isWorking,
                workingBorderStyle: store.workingBorderStyle,
                baseBorderStyle: store.baseBorderStyle
            )
        if shouldAnimate {
            guard menuBarAnimationTimer == nil else { return }
            menuBarAnimationTimer = Timer.scheduledTimer(withTimeInterval: 1.0 / 24.0, repeats: true) { [weak self] _ in
                Task { @MainActor [weak self] in
                    self?.updateMenuBarIcon()
                }
            }
        } else {
            menuBarAnimationTimer?.invalidate()
            menuBarAnimationTimer = nil
        }
    }

    private func updateMenuBarIcon() {
        guard let button = statusItem?.button else { return }
        if store.menuBarStyle == .expanded {
            let t = Date().timeIntervalSinceReferenceDate
            let showWorking = store.isWorking && store.workingBorderStyle != .off
            let phase = showWorking ? (0.5 + 0.5 * sin(t * 3.2)) : (0.5 + 0.5 * sin(t * 2.0))
            let rainbowPhase = (t * 0.2).truncatingRemainder(dividingBy: 1.0)
            let counts = Dictionary(
                uniqueKeysWithValues: LightStatus.allCases.map { ($0, store.events(for: $0).count) })
            button.image = MenuBarWidgetRenderer.makeImage(
                counts: counts,
                isWorking: store.isWorking,
                workingBorderStyle: store.workingBorderStyle,
                baseBorderStyle: store.baseBorderStyle,
                baseBorderIntensity: store.baseBorderIntensity,
                baseBorderColor: store.baseBorderColor,
                phase: phase,
                rainbowPhase: rainbowPhase
            )
            button.toolTip = nil
            return
        }
        let active = store.activeStatuses
        let working = store.isWorking && store.workingBorderStyle != .off
        button.image = makeMenuBarIcon(activeStatuses: active, isWorking: working)
        var parts: [String] = []
        if working {
            parts.append("Working (\(store.workingSessions.count))")
        }
        if !active.isEmpty {
            parts.append(active.map(\.label).sorted().joined(separator: ", "))
        }
        if let quietSuffix = store.quietModeStatusSuffix {
            parts.append("Quiet Mode: \(quietSuffix)")
        } else if store.isAudioMuted {
            parts.append("Audio Muted")
        }
        button.toolTip =
            parts.isEmpty
            ? "AgentStatus — All clear"
            : "AgentStatus — \(parts.joined(separator: " · "))"
    }

    /// Draws a crisp 2×2 rounded-square indicator for the menu bar.
    /// Monochrome template when idle; lights up matching colors when active or orange border while working.
    private func makeMenuBarIcon(activeStatuses: Set<LightStatus>, isWorking: Bool) -> NSImage {
        let size = NSSize(width: 18, height: 18)
        let hasColor = !activeStatuses.isEmpty || isWorking
        let workingOrange = NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.14, alpha: 1.0) // = Color.workingOrange
        let image = NSImage(size: size, flipped: false) { _ in
            // Outer 2×2 rounded-square housing
            let boxRect = NSRect(x: 1.5, y: 1.5, width: 15.0, height: 15.0)
            let boxPath = NSBezierPath(roundedRect: boxRect, xRadius: 4.0, yRadius: 4.0)
            if hasColor {
                NSColor.labelColor.withAlphaComponent(0.28).setFill()
                boxPath.fill()
                if isWorking {
                    workingOrange.setStroke()
                    boxPath.lineWidth = 1.4
                } else {
                    NSColor.labelColor.withAlphaComponent(0.55).setStroke()
                    boxPath.lineWidth = 0.9
                }
                boxPath.stroke()
            } else {
                NSColor.black.withAlphaComponent(0.85).setStroke()
                boxPath.lineWidth = 1.1
                boxPath.stroke()
            }

            // 2×2 dots (top-left: done, top-right: failed, bottom-left: question, bottom-right: approval)
            // Note: flipped: false means larger y is higher.
            let centers: [(CGFloat, CGFloat)] = [
                (6.2, 11.8),
                (11.8, 11.8),
                (6.2, 6.2),
                (11.8, 6.2),
            ]
            let dotSize: CGFloat = 4.2
            for (idx, status) in LightStatus.allCases.enumerated() {
                let (cx, cy) = centers[idx]
                let dotRect = NSRect(
                    x: cx - dotSize / 2.0,
                    y: cy - dotSize / 2.0,
                    width: dotSize,
                    height: dotSize
                )
                let dotPath = NSBezierPath(ovalIn: dotRect)
                if activeStatuses.contains(status) {
                    status.nsColor.setFill()
                    dotPath.fill()
                } else if hasColor {
                    NSColor.labelColor.withAlphaComponent(0.25).setFill()
                    dotPath.fill()
                } else {
                    NSColor.black.withAlphaComponent(0.45).setFill()
                    dotPath.fill()
                }
            }
            return true
        }
        image.isTemplate = !hasColor
        return image
    }

    // MARK: - NSMenuDelegate

    func menuWillOpen(_ menu: NSMenu) {
        hoverCoordinator.dismissImmediately()
    }

    func menuDidClose(_ menu: NSMenu) {
        if store.menuBarStyle == .expanded {
            statusItem?.menu = nil
        }
    }

    func menuNeedsUpdate(_ menu: NSMenu) {
        menu.removeAllItems()

        // Active working sessions + active light events section
        let working = store.sortedWorkingSessions
        let allActive: [StatusEvent] = LightStatus.allCases.flatMap { store.events(for: $0) }
        if working.isEmpty && allActive.isEmpty {
            let emptyItem = NSMenuItem(title: "All lights clear", action: nil, keyEquivalent: "")
            emptyItem.isEnabled = false
            menu.addItem(emptyItem)
        } else {
            for session in working {
                let title = "🟠 Working — \(session.agent) · \(session.project) (\(session.formattedDuration()))"
                menu.addItem(ClosureMenuItem(title) { AppFocuser.focus(session.focus) })
            }
            for event in allActive {
                let title = "\(event.status.emoji) \(event.status.label) — \(event.agent) · \(event.project)"
                menu.addItem(
                    ClosureMenuItem(title) { [weak self] in
                        guard let self else { return }
                        AppFocuser.focus(self.store.clickEvent(event))
                    })
            }
            menu.addItem(.separator())
            menu.addItem(ClosureMenuItem("Clear All", key: "k") { [weak self] in self?.store.clear() })
        }

        menu.addItem(.separator())

        menu.addItem(
            ClosureMenuItem(pillController.isVisible ? "Hide Widget" : "Show Widget") { [weak self] in
                guard let self else { return }
                let show = !self.pillController.isVisible
                self.store.isFloatingWidgetVisible = show
                show ? self.pillController.show() : self.pillController.hide()
            })
        menu.addItem(
            ClosureMenuItem("Reset Position") { [weak self] in
                self?.store.isFloatingWidgetVisible = true
                self?.pillController.resetPosition()
                self?.pillController.show()
            })

        addChoiceSubmenu(to: menu, "Menu Bar", current: store.menuBarStyle) { [weak self] in
            self?.store.menuBarStyle = $0
        }
        addChoiceSubmenu(to: menu, "Hover", current: store.hoverStyle) { [weak self] in
            self?.store.hoverStyle = $0
        }
        addChoiceSubmenu(to: menu, "Format", current: store.widgetFormat) { [weak self] in
            self?.setWidgetFormat($0)
        }
        addChoiceSubmenu(to: menu, "Size", current: store.pillSize) { [weak self] in self?.setPillSize($0) }
        addChoiceSubmenu(to: menu, "Theme", current: store.widgetTheme) { [weak self] in self?.store.widgetTheme = $0 }
        addToggle(to: menu, "LED Symbols", isOn: store.showLEDSymbols) { [weak self] in
            self?.store.showLEDSymbols.toggle()
        }

        let borderMenu = addChoiceSubmenu(to: menu, "Working Border", current: store.workingBorderStyle) {
            [weak self] in self?.store.workingBorderStyle = $0
        }
        borderMenu.addItem(.separator())
        addChoiceSubmenu(to: borderMenu, "Auto-Expire", current: store.workingTimeout) { [weak self] in
            self?.store.workingTimeout = $0
        }

        let baseBorderMenu = addChoiceSubmenu(to: menu, "Base Border", current: store.baseBorderStyle) {
            [weak self] in self?.store.baseBorderStyle = $0
        }
        baseBorderMenu.addItem(.separator())
        addChoiceSubmenu(to: baseBorderMenu, "Intensity", current: store.baseBorderIntensity) { [weak self] in
            self?.store.baseBorderIntensity = $0
        }
        addChoiceSubmenu(to: baseBorderMenu, "Color", current: store.baseBorderColor) { [weak self] in
            self?.store.baseBorderColor = $0
        }

        addChoiceSubmenu(to: menu, "Light Glow", current: store.lightGlowStyle) { [weak self] in
            self?.store.lightGlowStyle = $0
        }

        menu.addItem(.separator())

        // Top-level Mute Audio toggle (preserves saved volume)
        addToggle(to: menu, "Mute Audio", isOn: store.isAudioMuted) { [weak self] in self?.store.toggleAudioMuted() }

        // Top-level Quiet Mode (silences audio + notification banners, optional duration)
        let quietMenu = addSubmenu(
            to: menu, store.quietModeStatusSuffix.map { "Quiet Mode (\($0))" } ?? "Quiet Mode")
        addToggle(
            to: quietMenu,
            store.isQuietModeActive ? "Turn Off Quiet Mode" : "Turn On (Until Turned Off)",
            isOn: store.isQuietModeActive
        ) { [weak self] in self?.store.toggleQuietMode() }
        quietMenu.addItem(.separator())
        for duration in QuietModeDuration.allCases {
            quietMenu.addItem(
                ClosureMenuItem(duration.label) { [weak self] in
                    self?.store.setQuietMode(enabled: true, durationSeconds: TimeInterval(duration.rawValue))
                })
        }

        menu.addItem(.separator())

        // Audio submenu (right under Mute/Quiet)
        let audioMenu = addSubmenu(to: menu, "Audio")
        audioMenu.autoenablesItems = false
        addChoiceSubmenu(to: audioMenu, "Volume", current: store.audioVolume) { [weak self] in
            self?.setAudioVolume($0)
        }
        addChoiceSubmenu(to: audioMenu, "Style", current: store.audioStyle) { [weak self] in
            self?.setAudioStyle($0)
        }
        audioMenu.addItem(.separator())
        for status in LightStatus.allCases {
            let soundName = SoundPlayer.soundName(for: status, style: store.audioStyle)
            let item = ClosureMenuItem("Preview \(status.emoji) \(status.label) (\(soundName))") { [weak self] in
                guard let self else { return }
                self.soundPlayer.play(for: status, volume: self.store.audioVolume, style: self.store.audioStyle)
            }
            item.isEnabled = (store.audioVolume != .off)
            audioMenu.addItem(item)
        }

        // Notifications submenu (right under Audio)
        let notifMenu = addSubmenu(to: menu, "Notifications")
        notifMenu.autoenablesItems = false
        addToggle(to: notifMenu, "Enabled", isOn: store.notificationsEnabled) { [weak self] in
            self?.toggleNotificationsEnabled()
        }
        let skipFocusedItem = addToggle(
            to: notifMenu, "Skip When App Focused", isOn: store.skipNotificationsWhenFocused
        ) { [weak self] in self?.store.skipNotificationsWhenFocused.toggle() }
        skipFocusedItem.isEnabled = store.notificationsEnabled
        notifMenu.addItem(.separator())
        for status in LightStatus.allCases {
            let item = addToggle(
                to: notifMenu, "\(status.emoji) \(status.label)", isOn: store.enabledNotificationTypes.contains(status)
            ) { [weak self] in self?.store.toggleNotificationType(status) }
            item.isEnabled = store.notificationsEnabled
        }
        notifMenu.addItem(.separator())
        notificationManager.refreshAuthorizationStatus()
        let permStatusItem = NSMenuItem(title: notificationManager.authStatusLabel, action: nil, keyEquivalent: "")
        permStatusItem.isEnabled = false
        notifMenu.addItem(permStatusItem)
        notifMenu.addItem(
            ClosureMenuItem("macOS Notification Settings...") { [weak self] in
                self?.notificationManager.openSystemNotificationSettings()
            })

        // Hotkeys submenu
        let hotkeysMenu = addSubmenu(to: menu, "Hotkeys")
        hotkeysMenu.autoenablesItems = false
        addToggle(to: hotkeysMenu, "Enabled", isOn: store.hotkeysEnabled) { [weak self] in
            self?.toggleHotkeysEnabled()
        }
        hotkeysMenu.addItem(.separator())
        addChoiceSubmenu(to: hotkeysMenu, "Order", current: store.hotkeyOrder) { [weak self] in
            self?.store.hotkeyOrder = $0
        }
        hotkeysMenu.addItem(.separator())
        for binding in HotKeyManager.bindings {
            let item = NSMenuItem(
                title: "\(binding.status.emoji) \(binding.status.label) — \(binding.displayShortcut)",
                action: nil,
                keyEquivalent: ""
            )
            item.isEnabled = false
            hotkeysMenu.addItem(item)
        }

        // Passive session-file watcher toggle (Claude Code / Codex fallback without hooks)
        addToggle(to: menu, "Watch Session Files (Claude / Codex)", isOn: store.passiveWatcherEnabled) {
            [weak self] in self?.togglePassiveWatcher()
        }

        // Test Lights submenu
        let testMenu = addSubmenu(to: menu, "Test Lights")
        for status in LightStatus.allCases {
            testMenu.addItem(
                ClosureMenuItem("\(status.emoji) Trigger \(status.label)") { [weak self] in
                    self?.store.addEvent(
                        StatusEvent(
                            status: status,
                            agent: "test",
                            project: "demo",
                            detail: "Manual test trigger",
                            focus: FocusTarget.fromEnvironment()
                        ))
                })
        }
        testMenu.addItem(.separator())
        testMenu.addItem(ClosureMenuItem("Trigger All 4") { [weak self] in self?.triggerTestAll() })
        testMenu.addItem(
            ClosureMenuItem(store.isWorking ? "🟠 Stop Working Border" : "🟠 Test Working Border") { [weak self] in
                self?.toggleTestWorking()
            })

        menu.addItem(.separator())

        addToggle(to: menu, "Launch at Login", isOn: isLaunchAtLoginEnabled()) { [weak self] in
            self?.toggleLaunchAtLogin()
        }

        menu.addItem(.separator())

        let quitItem = NSMenuItem(
            title: "Quit AgentStatus", action: #selector(NSApplication.terminate(_:)), keyEquivalent: "q")
        quitItem.target = NSApp
        menu.addItem(quitItem)
    }

    // MARK: - Menu builders

    @discardableResult
    private func addSubmenu(to menu: NSMenu, _ title: String) -> NSMenu {
        let submenu = NSMenu()
        let root = NSMenuItem(title: title, action: nil, keyEquivalent: "")
        root.submenu = submenu
        menu.addItem(root)
        return submenu
    }

    /// Adds a submenu with one checkmarked item per case of `T`; returns it for extra items.
    @discardableResult
    private func addChoiceSubmenu<T: MenuChoice>(
        to menu: NSMenu,
        _ title: String,
        current: T,
        set: @escaping (T) -> Void
    ) -> NSMenu {
        let submenu = addSubmenu(to: menu, title)
        for option in T.allCases {
            let item = ClosureMenuItem(option.label) { set(option) }
            item.state = option == current ? .on : .off
            submenu.addItem(item)
        }
        return submenu
    }

    @discardableResult
    private func addToggle(
        to menu: NSMenu, _ title: String, isOn: Bool, action: @escaping () -> Void
    ) -> NSMenuItem {
        let item = ClosureMenuItem(title, handler: action)
        item.state = isOn ? .on : .off
        menu.addItem(item)
        return item
    }

    // MARK: - Actions

    private func setWidgetFormat(_ format: WidgetFormat) {
        store.widgetFormat = format
        DispatchQueue.main.async { [weak self] in
            self?.pillController.resizeToFitContent()
        }
    }

    private func setPillSize(_ size: PillSize) {
        store.pillSize = size
        DispatchQueue.main.async { [weak self] in
            self?.pillController.resizeToFitContent()
        }
    }

    private func togglePassiveWatcher() {
        store.passiveWatcherEnabled.toggle()
        if store.passiveWatcherEnabled {
            sessionWatcher?.start()
        } else {
            sessionWatcher?.stop()
        }
    }

    private func setAudioVolume(_ vol: AudioVolume) {
        store.audioVolume = vol
        if vol != .off && store.isAudioMuted {
            store.isAudioMuted = false
        }
        if vol != .off && !store.isQuietModeActive {
            soundPlayer.play(for: .done, volume: vol, style: store.audioStyle)
        }
    }

    private func setAudioStyle(_ style: AudioStyle) {
        store.audioStyle = style
        if store.audioVolume != .off {
            soundPlayer.play(for: .done, volume: store.audioVolume, style: style)
        }
    }

    private func toggleHotkeysEnabled() {
        store.hotkeysEnabled.toggle()
        if store.hotkeysEnabled {
            hotKeyManager?.start()
        } else {
            hotKeyManager?.stop()
        }
    }

    private func toggleNotificationsEnabled() {
        store.notificationsEnabled.toggle()
        if store.notificationsEnabled {
            notificationManager.requestAuthorizationIfNeeded()
        }
    }

    private func toggleTestWorking() {
        if store.isWorking {
            store.stopWorking()
        } else {
            store.startWorking(id: "test-working", agent: "agy", project: "demo", focus: FocusTarget.fromEnvironment())
        }
    }

    private func triggerTestAll() {
        for (idx, status) in LightStatus.allCases.enumerated() {
            store.addEvent(
                StatusEvent(
                    status: status,
                    agent: "agy",
                    project: "agent-status",
                    detail: "Test \(status.label.lowercased()) notification"
                ), silent: true)

            if store.audioVolume != .off {
                let delay = Double(idx) * 0.24
                let vol = store.audioVolume
                let style = store.audioStyle
                DispatchQueue.main.asyncAfter(deadline: .now() + delay) { [weak self] in
                    self?.soundPlayer.play(for: status, volume: vol, style: style)
                }
            }
        }
    }

    // MARK: - Launch at Login

    private func isLaunchAtLoginEnabled() -> Bool {
        FileManager.default.fileExists(atPath: Self.launchAgentURL.path)
    }

    private func toggleLaunchAtLogin() {
        if isLaunchAtLoginEnabled() {
            try? FileManager.default.removeItem(at: Self.launchAgentURL)
        } else {
            writeLaunchAgentPlist()
        }
    }

    private func writeLaunchAgentPlist() {
        let execPath = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments[0]
        let plist: [String: Any] = [
            "Label": Self.launchAgentLabel,
            "ProgramArguments": [execPath],
            "RunAtLoad": true,
            "KeepAlive": false,
        ]
        let dir = Self.launchAgentURL.deletingLastPathComponent()
        try? FileManager.default.createDirectory(at: dir, withIntermediateDirectories: true)
        if let data = try? PropertyListSerialization.data(fromPropertyList: plist, format: .xml, options: 0) {
            try? data.write(to: Self.launchAgentURL)
        }
    }
}
