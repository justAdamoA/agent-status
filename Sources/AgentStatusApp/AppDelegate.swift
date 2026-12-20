import AgentStatusCore
import AppKit
import Combine
import Foundation

@MainActor
final class AppDelegate: NSObject, NSApplicationDelegate, NSMenuDelegate {
    private let store = StatusStore()
    private lazy var codexCoordinator = CodexStatusCoordinator(store: store)
    private let soundPlayer = SoundPlayer()
    private var notificationManager: NotificationManager!
    private var pillController: FloatingPillWindowController!
    private var hoverController: HoverPopoverController!
    private var statusItem: NSStatusItem!
    private var socketServer: SocketServer?
    private var sessionWatcher: SessionFileWatcher?
    private var wakeObserver: NSObjectProtocol?
    private var cancellables = Set<AnyCancellable>()
    private var hoveredLight: LightStatus?
    private var isHoveringHousing = false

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
            if self.store.shouldNotify(for: event.status) {
                self.notificationManager.post(for: event)
            }
        }

        hoverController = HoverPopoverController(
            onSelectEvent: { [weak self] event in
                guard let self else { return }
                let target = self.store.clickEvent(event)
                AppFocuser.focus(target)
            },
            onSelectWorkingSession: { session in
                AppFocuser.focus(session.focus)
            },
            onDismissWorkingSession: { [weak self] session in
                self?.store.stopWorking(id: session.id)
            }
        )

        let pillView = PillView(
            store: store,
            onClickLight: { [weak self] status in
                guard let self else { return }
                self.hoverController.hideImmediately()
                if let target = self.store.clickLight(status) {
                    AppFocuser.focus(target)
                }
            },
            onHoverLight: { [weak self] status, index, hovering in
                guard let self else { return }
                if hovering {
                    self.hoveredLight = status
                    self.hoverController.show(
                        for: status,
                        events: self.store.events(for: status),
                        relativeTo: self.pillController.panel.frame,
                        format: self.store.widgetFormat,
                        lightIndex: index,
                        theme: self.store.widgetTheme
                    )
                } else {
                    if self.hoveredLight == status {
                        self.hoveredLight = nil
                    }
                    if self.hoveredLight == nil {
                        if self.isHoveringHousing, !self.store.sortedWorkingSessions.isEmpty {
                            self.hoverController.showWorking(
                                sessions: self.store.sortedWorkingSessions,
                                relativeTo: self.pillController.panel.frame,
                                format: self.store.widgetFormat,
                                theme: self.store.widgetTheme
                            )
                        } else {
                            self.hoverController.scheduleHide()
                        }
                    }
                }
            },
            onHoverWorking: { [weak self] hovering in
                guard let self else { return }
                self.isHoveringHousing = hovering
                if hovering {
                    if self.hoveredLight == nil {
                        let sessions = self.store.sortedWorkingSessions
                        if !sessions.isEmpty {
                            self.hoverController.showWorking(
                                sessions: sessions,
                                relativeTo: self.pillController.panel.frame,
                                format: self.store.widgetFormat,
                                theme: self.store.widgetTheme
                            )
                        }
                    }
                } else if self.hoveredLight == nil {
                    self.hoverController.scheduleHide()
                }
            },
            onSelectFormat: { [weak self] newFormat in
                self?.setWidgetFormat(newFormat)
            },
            onSelectSize: { [weak self] newSize in
                self?.setPillSize(newSize)
            },
            onSelectTheme: { [weak self] theme in
                self?.store.widgetTheme = theme
            },
            onToggleLEDSymbols: { [weak self] in
                self?.store.showLEDSymbols.toggle()
            },
            onSelectVolume: { [weak self] vol in
                self?.setAudioVolume(vol)
            },
            onSelectAudioStyle: { [weak self] style in
                self?.setAudioStyle(style)
            },
            onToggleMuteAudio: { [weak self] in
                self?.toggleMuteAudio()
            },
            onToggleQuietMode: { [weak self] in
                self?.toggleQuietMode()
            },
            onSelectQuietDuration: { [weak self] duration in
                self?.enableQuietMode(for: duration)
            },
            onSelectWorkingBorder: { [weak self] style in
                self?.store.workingBorderStyle = style
                self?.updateMenuBarIcon()
            },
            onSelectWorkingTimeout: { [weak self] timeout in
                self?.store.workingTimeout = timeout
            },
            onSelectBaseBorderStyle: { [weak self] style in
                self?.store.baseBorderStyle = style
            },
            onSelectBaseBorderIntensity: { [weak self] intensity in
                self?.store.baseBorderIntensity = intensity
            },
            onSelectBaseBorderColor: { [weak self] color in
                self?.store.baseBorderColor = color
            },
            onSelectLightGlow: { [weak self] style in
                self?.store.lightGlowStyle = style
            },
            onToggleNotificationsEnabled: { [weak self] in
                self?.toggleNotificationsEnabled()
            },
            onToggleNotificationType: { [weak self] status in
                self?.store.toggleNotificationType(status)
            },
            onClearAll: { [weak self] in self?.store.clear() },
            onTestAll: { [weak self] in self?.triggerTestAll() },
            onToggleTestWorking: { [weak self] in self?.toggleTestWorking() },
            onHide: { [weak self] in self?.pillController.hide() },
            onQuit: { NSApp.terminate(nil) }
        )

        pillController = FloatingPillWindowController(rootView: pillView)
        pillController.onDragBegan = { [weak self] in
            self?.hoverController.hideImmediately()
        }
        pillController.show()

        setupMenuBar()
        startSocketServer()
        setupSessionWatcher()
        setupWakeObserver()

        store.$eventsByStatus
            .combineLatest(store.$workingSessions)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _ in
                guard let self else { return }
                self.updateMenuBarIcon()
                if self.hoverController.isShowingWorking {
                    let sessions = self.store.sortedWorkingSessions
                    if sessions.isEmpty {
                        self.hoverController.hideImmediately()
                    } else {
                        self.hoverController.showWorking(
                            sessions: sessions,
                            relativeTo: self.pillController.panel.frame,
                            format: self.store.widgetFormat,
                            theme: self.store.widgetTheme
                        )
                    }
                }
            }
            .store(in: &cancellables)
        store.$isAudioMuted
            .combineLatest(store.$isQuietModeEnabled, store.$quietModeUntil)
            .receive(on: RunLoop.main)
            .sink { [weak self] _, _, _ in
                self?.updateMenuBarIcon()
            }
            .store(in: &cancellables)
    }

    func applicationWillTerminate(_ notification: Notification) {
        if let wakeObserver {
            NSWorkspace.shared.notificationCenter.removeObserver(wakeObserver)
            self.wakeObserver = nil
        }
        sessionWatcher?.stop()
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
        updateMenuBarIcon()

        let menu = NSMenu()
        menu.delegate = self
        statusItem.menu = menu
    }

    private func updateMenuBarIcon() {
        guard let button = statusItem?.button else { return }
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
        let workingOrange = NSColor(calibratedRed: 1.0, green: 0.56, blue: 0.14, alpha: 1.0)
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
                let item = NSMenuItem(title: title, action: #selector(menuClickWorking(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = session
                menu.addItem(item)
            }
            for event in allActive {
                let title = "\(event.status.emoji) \(event.status.label) — \(event.agent) · \(event.project)"
                let item = NSMenuItem(title: title, action: #selector(menuClickEvent(_:)), keyEquivalent: "")
                item.target = self
                item.representedObject = event
                menu.addItem(item)
            }
            menu.addItem(.separator())
            let clearItem = NSMenuItem(title: "Clear All", action: #selector(menuClearAll), keyEquivalent: "k")
            clearItem.target = self
            menu.addItem(clearItem)
        }

        menu.addItem(.separator())

        let toggleTitle = pillController.isVisible ? "Hide Widget" : "Show Widget"
        let toggleItem = NSMenuItem(title: toggleTitle, action: #selector(menuTogglePill), keyEquivalent: "")
        toggleItem.target = self
        menu.addItem(toggleItem)

        let resetPosItem = NSMenuItem(title: "Reset Position", action: #selector(menuResetPosition), keyEquivalent: "")
        resetPosItem.target = self
        menu.addItem(resetPosItem)

        // Format submenu (above Size)
        let formatMenu = NSMenu()
        for option in WidgetFormat.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectWidgetFormat(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.widgetFormat == option) ? .on : .off
            formatMenu.addItem(item)
        }
        let formatRoot = NSMenuItem(title: "Format", action: nil, keyEquivalent: "")
        formatRoot.submenu = formatMenu
        menu.addItem(formatRoot)

        // Size submenu
        let sizeMenu = NSMenu()
        for option in PillSize.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectPillSize(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.pillSize == option) ? .on : .off
            sizeMenu.addItem(item)
        }
        let sizeRoot = NSMenuItem(title: "Size", action: nil, keyEquivalent: "")
        sizeRoot.submenu = sizeMenu
        menu.addItem(sizeRoot)

        // Theme submenu
        let themeMenu = NSMenu()
        for option in WidgetTheme.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectTheme(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.widgetTheme == option) ? .on : .off
            themeMenu.addItem(item)
        }
        let themeRoot = NSMenuItem(title: "Theme", action: nil, keyEquivalent: "")
        themeRoot.submenu = themeMenu
        menu.addItem(themeRoot)

        // LED Symbols toggle
        let symbolsItem = NSMenuItem(
            title: "LED Symbols",
            action: #selector(menuToggleLEDSymbols),
            keyEquivalent: ""
        )
        symbolsItem.target = self
        symbolsItem.state = store.showLEDSymbols ? .on : .off
        menu.addItem(symbolsItem)

        // Working Border submenu
        let borderMenu = NSMenu()
        for option in WorkingBorderStyle.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectWorkingBorder(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.workingBorderStyle == option) ? .on : .off
            borderMenu.addItem(item)
        }
        borderMenu.addItem(.separator())
        let timeoutMenu = NSMenu()
        for option in WorkingTimeout.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectWorkingTimeout(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.workingTimeout == option) ? .on : .off
            timeoutMenu.addItem(item)
        }
        let timeoutRoot = NSMenuItem(title: "Auto-Expire", action: nil, keyEquivalent: "")
        timeoutRoot.submenu = timeoutMenu
        borderMenu.addItem(timeoutRoot)

        let borderRoot = NSMenuItem(title: "Working Border", action: nil, keyEquivalent: "")
        borderRoot.submenu = borderMenu
        menu.addItem(borderRoot)

        // Base Border submenu
        let baseBorderMenu = NSMenu()
        for option in BaseBorderStyle.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectBaseBorderStyle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.baseBorderStyle == option) ? .on : .off
            baseBorderMenu.addItem(item)
        }
        baseBorderMenu.addItem(.separator())
        let baseIntensityMenu = NSMenu()
        for option in BaseBorderIntensity.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectBaseBorderIntensity(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.baseBorderIntensity == option) ? .on : .off
            baseIntensityMenu.addItem(item)
        }
        let baseIntensityRoot = NSMenuItem(title: "Intensity", action: nil, keyEquivalent: "")
        baseIntensityRoot.submenu = baseIntensityMenu
        baseBorderMenu.addItem(baseIntensityRoot)

        let baseColorMenu = NSMenu()
        for option in BaseBorderColor.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectBaseBorderColor(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.baseBorderColor == option) ? .on : .off
            baseColorMenu.addItem(item)
        }
        let baseColorRoot = NSMenuItem(title: "Color", action: nil, keyEquivalent: "")
        baseColorRoot.submenu = baseColorMenu
        baseBorderMenu.addItem(baseColorRoot)

        let baseBorderRoot = NSMenuItem(title: "Base Border", action: nil, keyEquivalent: "")
        baseBorderRoot.submenu = baseBorderMenu
        menu.addItem(baseBorderRoot)

        // Light Glow submenu
        let glowMenu = NSMenu()
        for option in LightGlowStyle.allCases {
            let item = NSMenuItem(
                title: option.label,
                action: #selector(menuSelectLightGlow(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = option.rawValue
            item.state = (store.lightGlowStyle == option) ? .on : .off
            glowMenu.addItem(item)
        }
        let glowRoot = NSMenuItem(title: "Light Glow", action: nil, keyEquivalent: "")
        glowRoot.submenu = glowMenu
        menu.addItem(glowRoot)

        menu.addItem(.separator())

        // Top-level Mute Audio toggle (preserves saved volume)
        let muteAudioItem = NSMenuItem(
            title: "Mute Audio",
            action: #selector(menuToggleMuteAudio),
            keyEquivalent: ""
        )
        muteAudioItem.target = self
        muteAudioItem.state = store.isAudioMuted ? .on : .off
        menu.addItem(muteAudioItem)

        // Top-level Quiet Mode (silences audio + notification banners, optional duration)
        let quietMenu = NSMenu()
        let quietToggleItem = NSMenuItem(
            title: store.isQuietModeActive ? "Turn Off Quiet Mode" : "Turn On (Until Turned Off)",
            action: #selector(menuToggleQuietMode),
            keyEquivalent: ""
        )
        quietToggleItem.target = self
        quietToggleItem.state = store.isQuietModeActive ? .on : .off
        quietMenu.addItem(quietToggleItem)
        quietMenu.addItem(.separator())
        for duration in QuietModeDuration.allCases {
            let item = NSMenuItem(
                title: duration.label,
                action: #selector(menuSelectQuietDuration(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = duration.rawValue
            quietMenu.addItem(item)
        }
        let quietTitle = store.quietModeStatusSuffix.map { "Quiet Mode (\($0))" } ?? "Quiet Mode"
        let quietRoot = NSMenuItem(title: quietTitle, action: nil, keyEquivalent: "")
        quietRoot.submenu = quietMenu
        menu.addItem(quietRoot)

        menu.addItem(.separator())

        // Audio submenu (right under Mute/Quiet)
        let audioMenu = NSMenu()

        let volumeMenu = NSMenu()
        for vol in AudioVolume.allCases {
            let item = NSMenuItem(
                title: vol.label,
                action: #selector(menuSelectAudioVolume(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = vol.rawValue
            item.state = (store.audioVolume == vol) ? .on : .off
            volumeMenu.addItem(item)
        }
        let volumeRoot = NSMenuItem(title: "Volume", action: nil, keyEquivalent: "")
        volumeRoot.submenu = volumeMenu
        audioMenu.addItem(volumeRoot)

        let styleMenu = NSMenu()
        for style in AudioStyle.allCases {
            let item = NSMenuItem(
                title: style.label,
                action: #selector(menuSelectAudioStyle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = style.rawValue
            item.state = (store.audioStyle == style) ? .on : .off
            styleMenu.addItem(item)
        }
        let styleRoot = NSMenuItem(title: "Style", action: nil, keyEquivalent: "")
        styleRoot.submenu = styleMenu
        audioMenu.addItem(styleRoot)

        audioMenu.addItem(.separator())
        for status in LightStatus.allCases {
            let soundName = SoundPlayer.soundName(for: status, style: store.audioStyle)
            let item = NSMenuItem(
                title: "Preview \(status.emoji) \(status.label) (\(soundName))",
                action: #selector(menuPreviewSound(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = status.rawValue
            item.isEnabled = (store.audioVolume != .off)
            audioMenu.addItem(item)
        }

        let audioRoot = NSMenuItem(title: "Audio", action: nil, keyEquivalent: "")
        audioRoot.submenu = audioMenu
        menu.addItem(audioRoot)

        // Notifications submenu (right under Audio)
        let notifMenu = NSMenu()
        notifMenu.autoenablesItems = false

        let enabledItem = NSMenuItem(
            title: "Enabled",
            action: #selector(menuToggleNotificationsEnabled),
            keyEquivalent: ""
        )
        enabledItem.target = self
        enabledItem.state = store.notificationsEnabled ? .on : .off
        notifMenu.addItem(enabledItem)

        notifMenu.addItem(.separator())
        for status in LightStatus.allCases {
            let item = NSMenuItem(
                title: "\(status.emoji) \(status.label)",
                action: #selector(menuToggleNotificationType(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = status.rawValue
            item.state = store.enabledNotificationTypes.contains(status) ? .on : .off
            item.isEnabled = store.notificationsEnabled
            notifMenu.addItem(item)
        }

        notifMenu.addItem(.separator())
        notificationManager.refreshAuthorizationStatus()
        let permStatusItem = NSMenuItem(title: notificationManager.authStatusLabel, action: nil, keyEquivalent: "")
        permStatusItem.isEnabled = false
        notifMenu.addItem(permStatusItem)

        let openSettingsItem = NSMenuItem(
            title: "macOS Notification Settings...",
            action: #selector(menuOpenNotificationSettings),
            keyEquivalent: ""
        )
        openSettingsItem.target = self
        notifMenu.addItem(openSettingsItem)

        let notifRoot = NSMenuItem(title: "Notifications", action: nil, keyEquivalent: "")
        notifRoot.submenu = notifMenu
        menu.addItem(notifRoot)

        // Passive session-file watcher toggle (Claude Code / Codex fallback without hooks)
        let watcherItem = NSMenuItem(
            title: "Watch Session Files (Claude / Codex)",
            action: #selector(menuTogglePassiveWatcher),
            keyEquivalent: ""
        )
        watcherItem.target = self
        watcherItem.state = store.passiveWatcherEnabled ? .on : .off
        menu.addItem(watcherItem)

        // Test Lights submenu
        let testMenu = NSMenu()
        for status in LightStatus.allCases {
            let item = NSMenuItem(
                title: "\(status.emoji) Trigger \(status.label)",
                action: #selector(menuTestSingle(_:)),
                keyEquivalent: ""
            )
            item.target = self
            item.representedObject = status.rawValue
            testMenu.addItem(item)
        }
        testMenu.addItem(.separator())
        let testAllItem = NSMenuItem(title: "Trigger All 4", action: #selector(menuTestAll), keyEquivalent: "")
        testAllItem.target = self
        testMenu.addItem(testAllItem)
        let testWorkingItem = NSMenuItem(
            title: store.isWorking ? "🟠 Stop Working Border" : "🟠 Test Working Border",
            action: #selector(menuToggleTestWorking),
            keyEquivalent: ""
        )
        testWorkingItem.target = self
        testMenu.addItem(testWorkingItem)

        let testRoot = NSMenuItem(title: "Test Lights", action: nil, keyEquivalent: "")
        testRoot.submenu = testMenu
        menu.addItem(testRoot)

        menu.addItem(.separator())

        let loginItem = NSMenuItem(
            title: "Launch at Login", action: #selector(menuToggleLaunchAtLogin), keyEquivalent: "")
        loginItem.target = self
        loginItem.state = isLaunchAtLoginEnabled() ? .on : .off
        menu.addItem(loginItem)

        menu.addItem(.separator())

        let quitItem = NSMenuItem(title: "Quit AgentStatus", action: #selector(menuQuit), keyEquivalent: "q")
        quitItem.target = self
        menu.addItem(quitItem)
    }

    @objc private func menuClickWorking(_ sender: NSMenuItem) {
        guard let session = sender.representedObject as? WorkingSession else { return }
        AppFocuser.focus(session.focus)
    }

    @objc private func menuClickEvent(_ sender: NSMenuItem) {
        guard let event = sender.representedObject as? StatusEvent else { return }
        let target = store.clickEvent(event)
        AppFocuser.focus(target)
    }

    @objc private func menuClearAll() {
        store.clear()
    }

    @objc private func menuTogglePill() {
        if pillController.isVisible {
            pillController.hide()
        } else {
            pillController.show()
        }
    }

    @objc private func menuResetPosition() {
        pillController.resetPosition()
        pillController.show()
    }

    @objc private func menuSelectWidgetFormat(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let format = WidgetFormat(rawValue: raw)
        else { return }
        setWidgetFormat(format)
    }

    @objc private func menuSelectPillSize(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let size = PillSize(rawValue: raw)
        else { return }
        setPillSize(size)
    }

    private func setWidgetFormat(_ format: WidgetFormat) {
        store.widgetFormat = format
        DispatchQueue.main.async { [weak self] in
            self?.pillController.resizeToFitContent()
        }
    }

    @objc private func menuSelectWorkingBorder(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let style = WorkingBorderStyle(rawValue: raw)
        else { return }
        store.workingBorderStyle = style
        updateMenuBarIcon()
    }

    @objc private func menuSelectWorkingTimeout(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
            let timeout = WorkingTimeout(rawValue: raw)
        else { return }
        store.workingTimeout = timeout
    }

    @objc private func menuSelectBaseBorderStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let style = BaseBorderStyle(rawValue: raw)
        else { return }
        store.baseBorderStyle = style
    }

    @objc private func menuSelectBaseBorderIntensity(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let intensity = BaseBorderIntensity(rawValue: raw)
        else { return }
        store.baseBorderIntensity = intensity
    }

    @objc private func menuSelectBaseBorderColor(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let color = BaseBorderColor(rawValue: raw)
        else { return }
        store.baseBorderColor = color
    }

    @objc private func menuSelectLightGlow(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let style = LightGlowStyle(rawValue: raw)
        else { return }
        store.lightGlowStyle = style
    }

    @objc private func menuSelectTheme(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let theme = WidgetTheme(rawValue: raw)
        else { return }
        store.widgetTheme = theme
    }

    @objc private func menuToggleLEDSymbols() {
        store.showLEDSymbols.toggle()
    }

    @objc private func menuTogglePassiveWatcher() {
        store.passiveWatcherEnabled.toggle()
        if store.passiveWatcherEnabled {
            sessionWatcher?.start()
        } else {
            sessionWatcher?.stop()
        }
    }

    private func setPillSize(_ size: PillSize) {
        store.pillSize = size
        DispatchQueue.main.async { [weak self] in
            self?.pillController.resizeToFitContent()
        }
    }

    @objc private func menuSelectAudioVolume(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
            let vol = AudioVolume(rawValue: raw)
        else { return }
        setAudioVolume(vol)
    }

    @objc private func menuSelectAudioStyle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let style = AudioStyle(rawValue: raw)
        else { return }
        setAudioStyle(style)
    }

    @objc private func menuPreviewSound(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let status = LightStatus(rawValue: raw)
        else { return }
        soundPlayer.play(for: status, volume: store.audioVolume, style: store.audioStyle)
    }

    @objc private func menuToggleMuteAudio() {
        toggleMuteAudio()
    }

    @objc private func menuToggleQuietMode() {
        toggleQuietMode()
    }

    @objc private func menuSelectQuietDuration(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? Int,
            let duration = QuietModeDuration(rawValue: raw)
        else { return }
        enableQuietMode(for: duration)
    }

    private func toggleMuteAudio() {
        store.toggleAudioMuted()
        updateMenuBarIcon()
    }

    private func toggleQuietMode() {
        store.toggleQuietMode()
        updateMenuBarIcon()
    }

    private func enableQuietMode(for duration: QuietModeDuration) {
        store.setQuietMode(enabled: true, durationSeconds: TimeInterval(duration.rawValue))
        updateMenuBarIcon()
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

    @objc private func menuToggleNotificationsEnabled() {
        toggleNotificationsEnabled()
    }

    @objc private func menuToggleNotificationType(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let status = LightStatus(rawValue: raw)
        else { return }
        store.toggleNotificationType(status)
    }

    @objc private func menuOpenNotificationSettings() {
        notificationManager.openSystemNotificationSettings()
    }

    private func toggleNotificationsEnabled() {
        store.notificationsEnabled.toggle()
        if store.notificationsEnabled {
            notificationManager.requestAuthorizationIfNeeded()
        }
    }

    @objc private func menuTestSingle(_ sender: NSMenuItem) {
        guard let raw = sender.representedObject as? String,
            let status = LightStatus(rawValue: raw)
        else { return }
        store.addEvent(
            StatusEvent(
                status: status,
                agent: "test",
                project: "demo",
                detail: "Manual test trigger",
                focus: FocusTarget.fromEnvironment()
            ))
    }

    @objc private func menuTestAll() {
        triggerTestAll()
    }

    @objc private func menuToggleTestWorking() {
        toggleTestWorking()
    }

    private func toggleTestWorking() {
        if store.isWorking {
            store.stopWorking()
        } else {
            store.startWorking(id: "test-working", agent: "agy", project: "demo", focus: FocusTarget.fromEnvironment())
        }
    }

    @objc private func menuToggleLaunchAtLogin() {
        if isLaunchAtLoginEnabled() {
            try? FileManager.default.removeItem(at: Self.launchAgentURL)
        } else {
            writeLaunchAgentPlist()
        }
    }

    @objc private func menuQuit() {
        NSApp.terminate(nil)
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

    private func isLaunchAtLoginEnabled() -> Bool {
        FileManager.default.fileExists(atPath: Self.launchAgentURL.path)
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
