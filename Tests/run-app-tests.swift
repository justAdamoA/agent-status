import AgentStatusCore
import AppKit
import Darwin
import Foundation

@MainActor
final class TestRunner {
    var passed = 0
    var failed = 0

    func assertEqual<T: Equatable>(
        _ actual: T,
        _ expected: T,
        _ label: String,
        file: String = #file,
        line: Int = #line
    ) {
        if actual == expected {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL [\(label)] (\(file):\(line)): expected \(expected), got \(actual)\n", stderr)
        }
    }

    func assertNil<T>(_ actual: T?, _ label: String, file: String = #file, line: Int = #line) {
        if actual == nil {
            passed += 1
        } else {
            failed += 1
            fputs("FAIL [\(label)] (\(file):\(line)): expected nil, got \(actual!)\n", stderr)
        }
    }

    func makeIsolatedStore() -> (StatusStore, UserDefaults, String) {
        let suite = "com.justadamoa.agent-status.test.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
        return (StatusStore(defaults: defaults), defaults, suite)
    }

    func runAll() async {
        testStatusStoreDefaultsAndPersistence()
        testStatusStoreIPCAndDeduplication()
        await testStatusStoreDebouncedApproval()
        testStatusStorePassiveYield()
        testStatusStoreQuietModeAndNotifications()
        testStatusStoreClickActions()
        testStatusStoreHotkeyPopOrder()
        testHotKeyManagerBindingsAndDispatch()
        testSoundPlayerMapping()
        testWidgetSettingsTables()
        testMenuBarWidgetHelpers()
        await testHoverPopoverCoordinatorTransitions()
        testCodexCoordinatorIsolation()
        testCodexTerminalClientFocus()
        testCodexCoordinatorCapacityCleanup()
        await testCodexTranscriptWatcherDelivery()
        await testSocketServerAndIPCClientRoundTrip()
        await testSocketServerEarlyClientDisconnectDoesNotCrash()
        testAppFocuserSecurityValidationAndNoLaunch()
        testCodexTranscriptPathSecurity()
        await testStatusStoreBoundsAndSanitization()
        await testSocketServerConcurrencyCapAndSymlinkDirRejection()
        await testCLIHomebrewUpdateAndUninstallBehavior()

        print("App tests complete: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
    }

    private func testCodexCoordinatorIsolation() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let first = URL(fileURLWithPath: "/tmp/codex-app-\(UUID().uuidString).jsonl")
        let second = URL(fileURLWithPath: "/tmp/codex-app-\(UUID().uuidString).jsonl")
        let exec = URL(fileURLWithPath: "/tmp/codex-app-\(UUID().uuidString).jsonl")
        defer { for url in [first, second, exec] { try? FileManager.default.removeItem(at: url) } }
        let urls = ["cx-a": first, "cx-b": second, "cx-exec": exec]
        for (id, url) in urls {
            let meta: [String: Any] = [
                "type": "session_meta",
                "payload": [
                    "id": id, "cwd": "/tmp/project-one", "source": id == "cx-exec" ? "exec" : "cli",
                ],
            ]
            var bytes = try! JSONSerialization.data(withJSONObject: meta)
            bytes.append(0x0A)
            try! bytes.write(to: url)
        }
        let coordinator = CodexStatusCoordinator(
            store: store, watchesTranscripts: false, allowedTranscriptRoots: [URL(fileURLWithPath: "/tmp")])
        defer { coordinator.stop() }
        _ = store.handle(IPCRequest(action: .set, status: .done, agent: "agy", conversationId: "protected-agy"))
        _ = store.handle(IPCRequest(action: .workingStart, agent: "claude", conversationId: "protected-claude"))
        var added: [StatusEvent] = []
        store.onEventAdded = { added.append($0) }
        var time = 1.0
        func send(
            _ name: String, id: String = "cx-a", turn: String = "t1", tool: String? = nil,
            call: String? = nil, input: [String: Any] = [:], prompt: String? = nil, extra: [String: Any] = [:]
        ) {
            var json: [String: Any] = [
                "hook_event_name": name, "session_id": id, "turn_id": turn,
                "cwd": "/tmp/changed-directory", "transcript_path": urls[id]!.path, "tool_input": input,
            ]
            if let tool { json["tool_name"] = tool }
            if let call { json["tool_use_id"] = call }
            if let prompt { json["prompt"] = prompt }
            for (key, value) in extra { json[key] = value }
            var request = CodexHookProcessor.process(
                payloadData: try! JSONSerialization.data(withJSONObject: json),
                env: ["TERM_PROGRAM": "iTerm.app", "ITERM_SESSION_ID": id])!
            request.codexEvent?.timestamp = time
            time += 1
            _ = coordinator.handle(request)
        }
        send("SessionStart")
        assertNil(store.workingSessions["cx-a"], "Codex SessionStart does not light idle Working")
        store.applyPassiveState(
            .finished(
                status: .done, agent: "codex", project: "wrong", sessionId: "cx-a", detail: "wrong", updatedAt: Date()))
        assertEqual(added.count, 0, "Codex hook ownership suppresses passive duplicate")
        send("UserPromptSubmit")
        assertEqual(store.workingSessions["cx-a"]?.project, "project-one", "Codex pins metadata project cwd")
        assertEqual(store.workingSessions["cx-a"]?.focus?.itermSessionId, "cx-a", "Codex focus retained")
        let q: [String: Any] = ["questions": [["title": "Choose?", "options": ["Alpha", "Beta"]]]]
        send("PreToolUse", tool: "request_user_input_async", call: "q", input: q)
        assertEqual(store.events(for: .question).first?.detail, "Choose?", "Codex explicit Question")
        send(
            "PostToolUse", tool: "request_user_input_async", call: "q", input: q,
            extra: ["tool_response": "{\"accepted\":true}"])
        send("PostToolUse", tool: "clocksleep", call: "other")
        send("PostModelRequest", extra: ["kind": "sampling", "status": "completed"])
        send("UserPromptSubmit", prompt: "How do I select?")
        assertEqual(added.count, 1, "Codex accepted/unrelated results do not repeat or clear Question")
        assertNil(store.workingSessions["cx-a"], "Codex pause remains paused")
        send("UserPromptSubmit", prompt: "Alpha")
        assertEqual(store.workingSessions["cx-a"] != nil, true, "Codex typed option resumes")
        coordinator.receive(CodexTurnOutcome(turnId: "t1", reply: "Answered."), sessionId: "cx-a")
        send("Stop", extra: ["last_assistant_message": "Answered."])
        coordinator.receive(CodexTurnOutcome(turnId: "t1", reply: "Answered."), sessionId: "cx-a")
        send("PostToolUse", tool: "Bash", call: "late")
        assertEqual(added.count, 2, "Codex completion alerts once across hook/rollout/duplicate")
        assertNil(store.workingSessions["cx-a"], "late Codex result does not restart Working")
        assertEqual(
            store.events(for: .done).contains { $0.conversationId == "protected-agy" }, true, "Agy light preserved")
        assertEqual(store.workingSessions["protected-claude"] != nil, true, "Claude Working preserved")

        store.applyPassiveState(.working(agent: "codex", project: "project-one", sessionId: "cx-b", updatedAt: Date()))
        send("SessionStart", id: "cx-b")
        assertEqual(store.workingSessions["cx-b"] != nil, true, "hook ownership preserves already-observed Working")
        store.applyPassiveState(
            .finished(
                status: .done, agent: "codex", project: "project-one", sessionId: "cx-b", detail: "duplicate",
                updatedAt: Date()))
        assertEqual(store.workingSessions["cx-b"] != nil, true, "owner bridge suppresses passive duplicate completion")
        send("UserPromptSubmit", id: "cx-b")
        send("UserPromptSubmit", turn: "t2")
        coordinator.receive(CodexTurnOutcome(turnId: "t1", error: "stale"), sessionId: "cx-a")
        send("PostModelRequest", turn: "t2", extra: ["kind": "sampling", "status": "failed", "error": "candidate"])
        assertEqual(store.events(for: .failed).isEmpty, true, "failed model attempt does not alert")
        coordinator.receive(CodexTurnOutcome(turnId: "t2", error: "Terminal error"), sessionId: "cx-a")
        assertEqual(store.events(for: .failed).first?.detail, "Terminal error", "verified root failure alerts")
        assertEqual(store.workingSessions["cx-b"] != nil, true, "other Codex tab remains Working")
        send("Interrupt", id: "cx-b")
        coordinator.receive(CodexTurnOutcome(turnId: "t1", reply: "late"), sessionId: "cx-b")
        assertNil(store.workingSessions["cx-b"], "interrupted tab stays cleared")
        send("SessionEnd", turn: "t2")
        assertEqual(store.events(for: .failed).isEmpty, true, "SessionEnd clears its failure only")
        send("UserPromptSubmit", id: "cx-exec")
        assertNil(store.workingSessions["cx-exec"], "noninteractive Codex metadata excluded")
        _ = coordinator.handle(
            IPCRequest(action: .set, status: .failed, agent: "opencode", conversationId: "protected-opencode"))
        assertEqual(store.events(for: .failed).first?.agent, "opencode", "other providers use existing store route")
        assertEqual(
            store.events(for: .done).first?.conversationId, "protected-agy", "other providers survive Codex clear")
        var invalid = IPCRequest(
            action: .clear, agent: "codex", codexEvent: CodexEvent(json: ["hook_event_name": "SessionEnd"]))
        _ = coordinator.handle(invalid)
        assertEqual(store.isLit(.done), true, "sessionless Codex clear cannot clear all")
        invalid.conversationId = "unknown"
        _ = coordinator.handle(invalid)
        assertEqual(store.isLit(.failed), true, "unknown Codex source cannot clear other events")
        let resumed = URL(fileURLWithPath: "/tmp/codex-resume-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: resumed) }
        try! Data(
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"cx-a\",\"cwd\":\"/tmp/resumed-project\",\"source\":\"cli\"}}\n"
                .utf8
        ).write(to: resumed)
        for (name, timestamp) in [("SessionStart", 100.0), ("UserPromptSubmit", 101.0)] {
            let json: [String: Any] = [
                "hook_event_name": name, "session_id": "cx-a", "turn_id": "resumed-turn",
                "transcript_path": resumed.path,
            ]
            var request = CodexHookProcessor.process(
                payloadData: try! JSONSerialization.data(withJSONObject: json),
                env: ["TERM_PROGRAM": "iTerm.app", "ITERM_SESSION_ID": "resumed-terminal"])!
            request.codexEvent?.timestamp = timestamp
            _ = coordinator.handle(request)
        }
        assertEqual(
            store.workingSessions["cx-a"]?.project, "resumed-project", "resume registers new transcript metadata")
        assertEqual(store.workingSessions["cx-a"]?.focus?.itermSessionId, "resumed-terminal", "resume updates focus")
        var stale = CodexHookProcessor.process(
            payloadData: try! JSONSerialization.data(withJSONObject: [
                "hook_event_name": "Stop", "session_id": "cx-a", "turn_id": "old", "transcript_path": first.path,
            ]))!
        stale.codexEvent?.timestamp = 20
        _ = coordinator.handle(stale)
        assertEqual(
            store.workingSessions["cx-a"]?.project, "resumed-project", "old source cannot replace resumed path/focus")

    }

    private func testCodexTerminalClientFocus() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let coordinator = CodexStatusCoordinator(
            store: store, watchesTranscripts: false, allowedTranscriptRoots: [URL(fileURLWithPath: "/tmp")])
        defer { coordinator.stop() }
        let clients: [(String, String, Bool)] = [
            ("vscode", "codex-tui", true),
            ("vscode", "codex_vscode", false),
            ("exec", "codex-tui", false),
            ("cli", "codex-tui", true),
        ]
        for (index, client) in clients.enumerated() {
            let (source, originator, supported) = client
            let id = "terminal-client-\(index)"
            let url = URL(fileURLWithPath: "/tmp/codex-client-\(UUID().uuidString).jsonl")
            defer { try? FileManager.default.removeItem(at: url) }
            let metadata: [String: Any] = [
                "type": "session_meta", "payload": ["id": id, "source": source, "originator": originator],
            ]
            var bytes = try! JSONSerialization.data(withJSONObject: metadata)
            bytes.append(0x0A)
            try! bytes.write(to: url)
            let request = CodexHookProcessor.process(
                payloadData: try! JSONSerialization.data(withJSONObject: [
                    "hook_event_name": "UserPromptSubmit", "session_id": id, "turn_id": "t",
                    "transcript_path": url.path,
                ]), env: ["TERM_PROGRAM": "iTerm.app", "ITERM_SESSION_ID": "w0t1p0:terminal-\(index)"])!
            _ = coordinator.handle(request)
            assertEqual(store.workingSessions[id] != nil, supported, "client \(source)/\(originator) hook support")
            if supported {
                assertEqual(
                    store.workingSessions[id]?.focus?.itermSessionId, "w0t1p0:terminal-\(index)",
                    "terminal client retains exact focus")
                coordinator.receive(CodexTurnOutcome(turnId: "t", reply: "Client done."), sessionId: id)
                let clicked = store.clickLight(.done)
                assertEqual(clicked?.bundleId, "com.googlecode.iterm2", "terminal client click resolves terminal app")
                assertEqual(
                    clicked?.itermSessionId, "w0t1p0:terminal-\(index)", "terminal client click resolves exact tab")
            }
        }
    }

    private func testCodexCoordinatorCapacityCleanup() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let root = URL(fileURLWithPath: "/tmp/codex-capacity-\(UUID().uuidString)")
        try! FileManager.default.createDirectory(at: root, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: root) }
        var clock = Date()
        let coordinator = CodexStatusCoordinator(
            store: store, watchesTranscripts: false, allowedTranscriptRoots: [URL(fileURLWithPath: "/tmp")],
            now: { clock })
        defer { coordinator.stop() }
        _ = store.handle(IPCRequest(action: .set, status: .done, agent: "agy", conversationId: "protected-agy"))
        func send(_ name: String, id: Int, turn: String = "old", tool: String? = nil) {
            let sessionId = "capacity-\(id)"
            let url = root.appendingPathComponent("\(id).jsonl")
            if !FileManager.default.fileExists(atPath: url.path) {
                let metadata: [String: Any] = ["type": "session_meta", "payload": ["id": sessionId, "source": "cli"]]
                var bytes = try! JSONSerialization.data(withJSONObject: metadata)
                bytes.append(0x0A)
                try! bytes.write(to: url)
            }
            var json: [String: Any] = [
                "hook_event_name": name, "session_id": sessionId, "turn_id": turn, "transcript_path": url.path,
            ]
            if let tool {
                json["tool_name"] = tool
                json["tool_use_id"] = "q"
            }
            var request = CodexHookProcessor.process(payloadData: try! JSONSerialization.data(withJSONObject: json))!
            request.codexEvent?.timestamp = clock.timeIntervalSince1970
            _ = coordinator.handle(request)
        }
        for id in 0..<256 { send(id == 0 ? "SessionStart" : "UserPromptSubmit", id: id) }
        clock = clock.addingTimeInterval(7200)
        try! FileManager.default.setAttributes(
            [.modificationDate: clock], ofItemAtPath: root.appendingPathComponent("1.jsonl").path)
        send("PostModelRequest", id: 2)
        send("PreToolUse", id: 3, tool: "request_user_input_async")
        send("UserPromptSubmit", id: 256, turn: "new")
        assertEqual(store.workingSessions["capacity-256"] != nil, true, "stale nonterminal sessions release capacity")
        assertEqual(store.workingSessions["capacity-1"] != nil, true, "recent transcript protects long active turn")
        assertEqual(store.workingSessions["capacity-2"] != nil, true, "recent hook protects active turn")
        assertEqual(
            store.events(for: .question).contains { $0.conversationId == "capacity-3" }, true,
            "recent wait survives cleanup")
        assertNil(store.workingSessions["capacity-4"], "abandoned Working cleared during eviction")
        send("PostToolUse", id: 4)
        coordinator.receive(CodexTurnOutcome(turnId: "old", reply: "Late."), sessionId: "capacity-4")
        assertNil(store.workingSessions["capacity-4"], "late result cannot register evicted session")
        assertEqual(
            store.events(for: .done).contains { $0.conversationId == "capacity-4" }, false,
            "evicted outcome cannot publish Done")
        send("SessionStart", id: 4)
        send("PostToolUse", id: 4)
        assertNil(store.workingSessions["capacity-4"], "reopened session still rejects retired turn")
        send("UserPromptSubmit", id: 4, turn: "resumed")
        assertEqual(store.workingSessions["capacity-4"] != nil, true, "evicted session can start a fresh turn")
        coordinator.receive(CodexTurnOutcome(turnId: "old", error: "Late failure"), sessionId: "capacity-4")
        assertEqual(store.workingSessions["capacity-4"] != nil, true, "old outcome cannot overwrite resumed work")
        assertEqual(store.events(for: .done).first?.conversationId, "protected-agy", "cleanup preserves other provider")
    }

    private func testCodexTranscriptWatcherDelivery() async {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }
        let url = URL(fileURLWithPath: "/tmp/codex-watcher-\(UUID().uuidString).jsonl")
        defer { try? FileManager.default.removeItem(at: url) }
        let meta: [String: Any] = [
            "type": "session_meta", "payload": ["id": "cx-watch", "cwd": "/tmp/watched", "source": "cli"],
        ]
        let start: [String: Any] = ["type": "event_msg", "payload": ["type": "task_started", "turn_id": "t1"]]
        let commentary: [String: Any] = [
            "type": "response_item",
            "payload": [
                "type": "message", "role": "assistant",
                "phase": "commentary", "content": [["type": "output_text", "text": "Still working."]],
            ],
        ]
        var bytes = Data()
        for record in [meta, start, commentary] {
            bytes.append(try! JSONSerialization.data(withJSONObject: record))
            bytes.append(0x0A)
        }
        try! bytes.write(to: url)
        let coordinator = CodexStatusCoordinator(store: store, allowedTranscriptRoots: [URL(fileURLWithPath: "/tmp")])
        defer { coordinator.stop() }
        var added = 0
        store.onEventAdded = { _ in added += 1 }
        func send(_ name: String, turn: String) {
            let json: [String: Any] = [
                "hook_event_name": name, "session_id": "cx-watch", "turn_id": turn,
                "cwd": "/tmp/watched", "transcript_path": url.path,
            ]
            _ = coordinator.handle(
                CodexHookProcessor.process(payloadData: try! JSONSerialization.data(withJSONObject: json))!)
        }
        send("UserPromptSubmit", turn: "t1")
        try? await Task.sleep(nanoseconds: 300_000_000)
        assertEqual(store.isLit(.done), false, "watcher does not finish on commentary")
        assertEqual(store.workingSessions["cx-watch"] != nil, true, "watcher keeps active root Working")
        let complete: [String: Any] = [
            "type": "event_msg",
            "payload": ["type": "task_complete", "turn_id": "t1", "last_agent_message": "Watch done."],
        ]
        let line = try! JSONSerialization.data(withJSONObject: complete)
        let split = line.count / 2
        bytes.append(line.prefix(split))
        try! bytes.write(to: url)
        try? await Task.sleep(nanoseconds: 300_000_000)
        assertEqual(store.isLit(.done), false, "watcher ignores incomplete final record")
        bytes.append(line.suffix(line.count - split))
        bytes.append(0x0A)
        try! bytes.write(to: url)
        for _ in 0..<100 {
            if store.isLit(.done) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        assertEqual(store.events(for: .done).first?.detail, "Watch done.", "watcher delivers verified completion")
        assertEqual(added, 1, "watcher completion alerts exactly once")
        send("Stop", turn: "t1")
        _ = store.clickLight(.done)
        bytes.append(
            Data("{\"type\":\"event_msg\",\"payload\":{\"type\":\"item_completed\",\"turn_id\":\"t1\"}}\n".utf8))
        try! bytes.write(to: url)
        try? await Task.sleep(nanoseconds: 250_000_000)
        assertEqual(store.isLit(.done), false, "acknowledged completion does not reappear from late data")
        send("UserPromptSubmit", turn: "t2")
        assertEqual(store.workingSessions["cx-watch"] != nil, true, "watcher restarts for new root")
        // Replace the rollout file, then append to the replacement: the watcher must follow the path.
        try? await Task.sleep(nanoseconds: 100_000_000)
        try! bytes.write(to: url, options: .atomic)
        try? await Task.sleep(nanoseconds: 250_000_000)
        bytes.append(
            Data(
                "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"t2\",\"error\":{\"message\":\"Watch failed\"}}}\n"
                    .utf8))
        try! bytes.write(to: url)
        for _ in 0..<100 {
            if store.isLit(.failed) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        assertEqual(
            store.events(for: .failed).first?.detail, "Watch failed", "watcher confirms terminal failure without Stop")
        assertEqual(added, 2, "one alert per verified root outcome")

        // In-place writes can keep inode and size while changing only subsecond mtime.
        let fixedSize = Data(
            "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"t2\",\"last_agent_message\":\"Fixed size.\"}}\n"
                .utf8)
        var fixedBytes = try! JSONSerialization.data(withJSONObject: meta)
        fixedBytes.append(0x0A)
        fixedBytes.append(fixedSize)
        try! fixedBytes.write(to: url)
        try! FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.1)], ofItemAtPath: url.path)
        send("UserPromptSubmit", turn: "t3")
        try? await Task.sleep(nanoseconds: 300_000_000)
        let changedBytes = Data(
            String(decoding: fixedBytes, as: UTF8.self).replacingOccurrences(of: "t2", with: "t3").utf8)
        assertEqual(changedBytes.count, fixedBytes.count, "watcher regression keeps file size")
        let handle = try! FileHandle(forWritingTo: url)
        try! handle.write(contentsOf: changedBytes)
        try! handle.close()
        try! FileManager.default.setAttributes(
            [.modificationDate: Date(timeIntervalSince1970: 1_700_000_000.2)], ofItemAtPath: url.path)
        for _ in 0..<100 {
            if store.isLit(.done) { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        assertEqual(store.events(for: .done).first?.detail, "Fixed size.", "watcher detects subsecond in-place change")
        assertEqual(added, 3, "subsecond completion alerts once")
    }

    private func testStatusStoreDefaultsAndPersistence() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        assertEqual(store.widgetFormat, .vertical, "default widgetFormat")
        assertEqual(store.pillSize, .medium, "default pillSize")
        assertEqual(store.audioVolume, .high, "default audioVolume")
        assertEqual(store.audioStyle, .different, "default audioStyle")
        assertEqual(store.isAudioMuted, false, "default isAudioMuted")
        assertEqual(store.workingBorderStyle, .pulsing, "default workingBorderStyle")
        assertEqual(store.baseBorderStyle, .off, "default baseBorderStyle")
        assertEqual(store.baseBorderIntensity, .subtle, "default baseBorderIntensity")
        assertEqual(store.baseBorderColor, .blue, "default baseBorderColor")
        assertEqual(store.workingTimeout, .fiveMinutes, "default workingTimeout")
        assertEqual(store.lightGlowStyle, .pulsing, "default lightGlowStyle")
        assertEqual(store.widgetTheme, .dark, "default widgetTheme")
        assertEqual(store.showLEDSymbols, true, "default showLEDSymbols")
        assertEqual(store.passiveWatcherEnabled, true, "default passiveWatcherEnabled")
        assertEqual(store.notificationsEnabled, true, "default notificationsEnabled")
        assertEqual(store.skipNotificationsWhenFocused, true, "default skipNotificationsWhenFocused")
        assertEqual(store.enabledNotificationTypes, Set(LightStatus.allCases), "default notification types")
        assertEqual(store.hotkeysEnabled, true, "default hotkeysEnabled")
        assertEqual(store.hotkeyOrder, .latestFirst, "default hotkeyOrder")
        assertEqual(store.menuBarStyle, .compact, "default menuBarStyle")
        assertEqual(store.hoverStyle, .unified, "default hoverStyle")
        assertEqual(store.isFloatingWidgetVisible, true, "default isFloatingWidgetVisible")

        // Mutate and verify reload from same UserDefaults suite
        store.widgetFormat = .grid
        store.pillSize = .compact
        store.audioVolume = .low
        store.audioStyle = .same
        store.isAudioMuted = true
        store.workingBorderStyle = .static
        store.baseBorderStyle = .pulsing
        store.baseBorderIntensity = .strong
        store.baseBorderColor = .rainbow
        store.workingTimeout = .fifteenMinutes
        store.lightGlowStyle = .static
        store.widgetTheme = .light
        store.showLEDSymbols = false
        store.passiveWatcherEnabled = false
        store.notificationsEnabled = false
        store.skipNotificationsWhenFocused = false
        store.toggleNotificationType(.done)
        store.hotkeysEnabled = false
        store.hotkeyOrder = .earliestFirst
        store.menuBarStyle = .expanded
        store.hoverStyle = .perLight
        store.isFloatingWidgetVisible = false

        let reloaded = StatusStore(defaults: defaults)
        assertEqual(reloaded.widgetFormat, .grid, "persisted widgetFormat")
        assertEqual(reloaded.pillSize, .compact, "persisted pillSize")
        assertEqual(reloaded.audioVolume, .low, "persisted audioVolume")
        assertEqual(reloaded.audioStyle, .same, "persisted audioStyle")
        assertEqual(reloaded.isAudioMuted, true, "persisted isAudioMuted")
        assertEqual(reloaded.workingBorderStyle, .static, "persisted workingBorderStyle")
        assertEqual(reloaded.baseBorderStyle, .pulsing, "persisted baseBorderStyle")
        assertEqual(reloaded.baseBorderIntensity, .strong, "persisted baseBorderIntensity")
        assertEqual(reloaded.baseBorderColor, .rainbow, "persisted baseBorderColor")
        assertEqual(reloaded.workingTimeout, .fifteenMinutes, "persisted workingTimeout")
        assertEqual(reloaded.lightGlowStyle, .static, "persisted lightGlowStyle")
        assertEqual(reloaded.widgetTheme, .light, "persisted widgetTheme")
        assertEqual(reloaded.showLEDSymbols, false, "persisted showLEDSymbols")
        assertEqual(reloaded.passiveWatcherEnabled, false, "persisted passiveWatcherEnabled")
        assertEqual(reloaded.notificationsEnabled, false, "persisted notificationsEnabled")
        assertEqual(reloaded.skipNotificationsWhenFocused, false, "persisted skipNotificationsWhenFocused")
        assertEqual(reloaded.enabledNotificationTypes.contains(.done), false, "persisted notification types")
        assertEqual(reloaded.hotkeysEnabled, false, "persisted hotkeysEnabled")
        assertEqual(reloaded.hotkeyOrder, .earliestFirst, "persisted hotkeyOrder")
        assertEqual(reloaded.menuBarStyle, .expanded, "persisted menuBarStyle")
        assertEqual(reloaded.hoverStyle, .perLight, "persisted hoverStyle")
        assertEqual(reloaded.isFloatingWidgetVisible, false, "persisted isFloatingWidgetVisible")

        // Expired quiet mode resets on init
        defaults.set(true, forKey: "AgentStatus.QuietModeEnabled")
        defaults.set(Date().addingTimeInterval(-60).timeIntervalSince1970, forKey: "AgentStatus.QuietModeUntil")
        let afterExpiry = StatusStore(defaults: defaults)
        assertEqual(afterExpiry.isQuietModeActive, false, "expired quiet mode resets on init")
        assertNil(afterExpiry.quietModeUntil, "expired quietModeUntil cleared")
        assertNil(defaults.object(forKey: "AgentStatus.QuietModeEnabled"), "obsolete quiet enabled key removed")
        assertNil(defaults.object(forKey: "AgentStatus.QuietModeUntil"), "expired quiet until key removed")

        // Migration: old enabled flag without a date means "until turned off"
        defaults.set(true, forKey: "AgentStatus.QuietModeEnabled")
        let migratedForever = StatusStore(defaults: defaults)
        assertEqual(migratedForever.quietModeUntil, .distantFuture, "legacy indefinite quiet mode migrates")
        assertEqual(migratedForever.isQuietModeActive, true, "legacy indefinite quiet mode stays active")
        assertNil(defaults.object(forKey: "AgentStatus.QuietModeEnabled"), "legacy key removed after migration")
        assertEqual(
            StatusStore(defaults: defaults).quietModeUntil, .distantFuture, "migrated indefinite quiet mode persists")

        // Migration: old enabled flag with a future date keeps that date
        let future = Date(timeIntervalSince1970: Date().addingTimeInterval(3600).timeIntervalSince1970.rounded())
        defaults.set(true, forKey: "AgentStatus.QuietModeEnabled")
        defaults.set(future.timeIntervalSince1970, forKey: "AgentStatus.QuietModeUntil")
        assertEqual(StatusStore(defaults: defaults).quietModeUntil, future, "legacy timed quiet mode migrates")

        // Migration: old disabled flag ignores a leftover date
        defaults.set(false, forKey: "AgentStatus.QuietModeEnabled")
        defaults.set(future.timeIntervalSince1970, forKey: "AgentStatus.QuietModeUntil")
        assertNil(StatusStore(defaults: defaults).quietModeUntil, "legacy disabled quiet mode stays off")
        assertNil(defaults.object(forKey: "AgentStatus.QuietModeUntil"), "legacy disabled leftover date removed")

        // New schema round-trips through setQuietMode
        let quietStore = StatusStore(defaults: defaults)
        quietStore.setQuietMode(enabled: true)
        assertEqual(StatusStore(defaults: defaults).isQuietModeActive, true, "indefinite quiet mode persists")
        quietStore.setQuietMode(enabled: false)
        assertEqual(StatusStore(defaults: defaults).isQuietModeActive, false, "quiet mode off persists")
    }

    private func testStatusStoreIPCAndDeduplication() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        var addedEvents: [StatusEvent] = []
        store.onEventAdded = { addedEvents.append($0) }

        let pingRes = store.handle(IPCRequest(action: .ping))
        assertEqual(pingRes.ok, true, "ping ok")
        assertEqual(pingRes.message, "pong", "ping message")

        let missingStatus = store.handle(IPCRequest(action: .set))
        assertEqual(missingStatus.ok, false, "set without status fails")

        // working_start creates session and clears prior finished light for same conversationId
        _ = store.handle(IPCRequest(action: .set, status: .done, agent: "agy", project: "app", conversationId: "c1"))
        assertEqual(store.isLit(.done), true, "done lit after set")
        assertEqual(!store.activeStatuses.isEmpty, true, "activeStatuses non-empty")
        assertEqual(addedEvents.count, 1, "onEventAdded fired once")

        _ = store.handle(IPCRequest(action: .workingStart, agent: "agy", project: "app", conversationId: "c1"))
        assertEqual(store.isLit(.done), false, "workingStart clears prior light for same convId")
        assertEqual(store.isWorking, true, "workingStart marks isWorking")
        assertEqual(store.sortedWorkingSessions.count, 1, "one working session")

        // set for same convId removes working session and lights new status
        _ = store.handle(
            IPCRequest(
                action: .set, status: .failed, agent: "agy", project: "app", detail: "Boom", conversationId: "c1"))
        assertEqual(store.isWorking, false, "set removes working session for convId")
        assertEqual(store.isLit(.failed), true, "failed lit")
        assertEqual(store.activeStatuses, [.failed], "activeStatuses has failed")

        // Non-conversationId deduplication by (agent, project)
        _ = store.handle(IPCRequest(action: .set, status: .done, agent: "pi", project: "web", detail: "first"))
        _ = store.handle(IPCRequest(action: .set, status: .done, agent: "pi", project: "web", detail: "second"))
        assertEqual(store.events(for: .done).count, 1, "dedupes (agent, project) without convId")
        assertEqual(store.events(for: .done).first?.detail, "second", "keeps latest detail")

        // Default CLI flow: workingStart with agent:project fallback clears ID-less lights
        // without disturbing explicitly identified sessions for the same (agent, project)
        _ = store.handle(
            IPCRequest(
                action: .set, status: .done, agent: "pi", project: "web", detail: "explicit",
                conversationId: "explicit-1"))
        _ = store.handle(IPCRequest(action: .workingStart, agent: "pi", project: "web", conversationId: "pi:web"))
        assertEqual(store.isWorking, true, "default CLI workingStart marks working")
        assertEqual(store.events(for: .done).count, 1, "default CLI workingStart clears ID-less done light only")
        assertEqual(store.events(for: .done).first?.conversationId, "explicit-1", "explicit session stays isolated")

        // Explicit workingStart does not clear unrelated ID-less events
        _ = store.handle(IPCRequest(action: .set, status: .done, agent: "pi", project: "web", detail: "idless-again"))
        _ = store.handle(
            IPCRequest(action: .workingStart, agent: "pi", project: "web", conversationId: "explicit-2"))
        assertEqual(
            store.events(for: .done).contains { $0.conversationId == nil }, true,
            "explicit workingStart preserves ID-less event")

        // Clear by status, then clear all
        _ = store.handle(IPCRequest(action: .clear, status: .failed))
        assertEqual(store.isLit(.failed), false, "clear by status clears failed")
        assertEqual(store.isLit(.done), true, "clear by status keeps done")

        _ = store.handle(IPCRequest(action: .clear))
        assertEqual(store.activeStatuses.isEmpty, true, "clear all empties lights")
    }

    private func testStatusStoreDebouncedApproval() async {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Debounced approval that gets cancelled by workingStart before firing
        let sched1 = store.handle(
            IPCRequest(
                action: .set,
                status: .approval,
                agent: "agy",
                project: "app",
                conversationId: "deb-1",
                delaySeconds: 0.08
            ))
        assertEqual(sched1.message, "scheduled approval", "debounced returns scheduled message")
        assertEqual(store.isLit(.approval), false, "debounced approval not lit immediately")

        _ = store.handle(IPCRequest(action: .workingStart, agent: "agy", project: "app", conversationId: "deb-1"))
        try? await Task.sleep(nanoseconds: 140_000_000)
        assertEqual(store.isLit(.approval), false, "cancelled debounced approval never fires")

        // Debounced approval that is allowed to fire
        _ = store.handle(
            IPCRequest(
                action: .set,
                status: .approval,
                agent: "agy",
                project: "app",
                conversationId: "deb-2",
                delaySeconds: 0.05
            ))
        try? await Task.sleep(nanoseconds: 120_000_000)
        assertEqual(store.isLit(.approval), true, "debounced approval fires after delay")
    }

    private func testStatusStorePassiveYield() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let now = Date()
        store.applyPassiveState(.working(agent: "claude", project: "demo", sessionId: "p-1", updatedAt: now))
        assertEqual(store.isWorking, true, "passive working starts session")

        store.applyPassiveState(
            .finished(status: .done, agent: "claude", project: "demo", sessionId: "p-1", detail: "ok", updatedAt: now))
        assertEqual(store.isLit(.done), true, "passive finished lights done")
        assertEqual(store.isWorking, false, "passive finished clears working")

        store.applyPassiveState(.cleared(sessionId: "p-1"))
        assertEqual(store.isLit(.done), false, "passive cleared clears light")

        // Real hook takes ownership -> passive watcher must yield for that sessionId
        _ = store.handle(IPCRequest(action: .workingStart, agent: "codex", project: "api", conversationId: "hook-1"))
        store.applyPassiveState(
            .finished(
                status: .failed, agent: "codex", project: "api", sessionId: "hook-1", detail: "stale", updatedAt: now))
        assertEqual(store.isLit(.failed), false, "passive watcher yields to hook-managed session")
        assertEqual(store.isWorking, true, "hook-managed session remains working")

        // Disabled passive watcher ignores all passive states
        store.passiveWatcherEnabled = false
        store.applyPassiveState(
            .finished(
                status: .question, agent: "claude", project: "demo", sessionId: "p-2", detail: "?", updatedAt: now))
        assertEqual(store.isLit(.question), false, "disabled passive watcher ignores events")
    }

    private func testStatusStoreQuietModeAndNotifications() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        assertEqual(store.isAudioEffectivelyMuted, false, "unmuted by default")
        assertEqual(store.shouldNotify(for: .done), true, "notifies by default")
        assertNil(store.quietModeStatusSuffix, "no suffix when quiet mode off")

        store.toggleAudioMuted()
        assertEqual(store.isAudioEffectivelyMuted, true, "toggleAudioMuted mutes")
        store.toggleAudioMuted()

        store.setQuietMode(enabled: true, durationSeconds: nil)
        assertEqual(store.isQuietModeActive, true, "quiet mode active")
        assertEqual(store.isAudioEffectivelyMuted, true, "quiet mode mutes audio")
        assertEqual(store.shouldNotify(for: .done), false, "quiet mode suppresses notifications")
        assertEqual(store.quietModeStatusSuffix, "On", "indefinite quiet mode suffix")

        store.setQuietMode(enabled: true, durationSeconds: 90 * 60)
        assertEqual(store.quietModeStatusSuffix, "On · 1h 30m left", "90m quiet mode suffix")

        store.setQuietMode(enabled: true, durationSeconds: 120 * 60)
        assertEqual(store.quietModeStatusSuffix, "On · 2h left", "2h quiet mode suffix")

        store.toggleQuietMode()
        assertEqual(store.isQuietModeActive, false, "toggleQuietMode turns off")

        store.toggleNotificationType(.approval)
        assertEqual(store.shouldNotify(for: .approval), false, "toggled off approval notifications")
        store.toggleNotificationType(.approval)
        assertEqual(store.shouldNotify(for: .approval), true, "toggled on approval notifications")

        // Skip macOS notification banners when the event's app is already frontmost
        let itermEvent = StatusEvent(
            status: .done,
            agent: "agy",
            project: "demo",
            focus: FocusTarget(bundleId: "com.googlecode.iterm2")
        )
        let noFocusEvent = StatusEvent(status: .done, agent: "agy", project: "demo")
        assertEqual(
            store.shouldNotify(for: itermEvent, frontmostBundleId: "com.googlecode.iterm2"),
            false,
            "skips banner when event app is frontmost"
        )
        assertEqual(
            store.shouldNotify(for: itermEvent, frontmostBundleId: "COM.GOOGLECODE.ITERM2"),
            false,
            "frontmost bundleId check is case-insensitive"
        )
        assertEqual(
            store.shouldNotify(for: itermEvent, frontmostBundleId: "com.apple.Safari"),
            true,
            "posts banner when a different app is frontmost"
        )
        assertEqual(
            store.shouldNotify(for: itermEvent, frontmostBundleId: nil),
            true,
            "posts banner when frontmost app is unknown"
        )
        assertEqual(
            store.shouldNotify(for: noFocusEvent, frontmostBundleId: "com.googlecode.iterm2"),
            true,
            "posts banner when event has no focus target"
        )
        store.skipNotificationsWhenFocused = false
        assertEqual(
            store.shouldNotify(for: itermEvent, frontmostBundleId: "com.googlecode.iterm2"),
            true,
            "posts banner when skipNotificationsWhenFocused is disabled"
        )
    }

    private func testStatusStoreClickActions() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let focus1 = FocusTarget(bundleId: "com.googlecode.iterm2", itermSessionId: "s1")
        let focus2 = FocusTarget(bundleId: "com.mitchellh.ghostty")
        let e1 = StatusEvent(id: "e1", status: .done, agent: "agy", project: "a", conversationId: "c1", focus: focus1)
        let e2 = StatusEvent(id: "e2", status: .done, agent: "codex", project: "b", conversationId: "c2", focus: focus2)
        store.addEvent(e1, silent: true)
        store.addEvent(e2, silent: true)

        assertEqual(store.clickEvent(id: "e1"), focus1, "clickEvent(id:) returns focus and removes single event")
        assertEqual(store.events(for: .done).count, 1, "one event remains after clickEvent")
        assertNil(store.clickEvent(id: "missing"), "clickEvent(id:) returns nil for unknown id")

        assertEqual(store.clickLight(.done), focus2, "clickLight returns top event focus and clears status")
        assertEqual(store.isLit(.done), false, "clickLight clears light")
        assertNil(store.clickLight(.done), "clickLight on empty status returns nil")
    }

    private func testStatusStoreHotkeyPopOrder() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let f1 = FocusTarget(bundleId: "com.googlecode.iterm2", itermSessionId: "s1")
        let f3 = FocusTarget(bundleId: "com.mitchellh.ghostty")
        let e1 = StatusEvent(id: "e1", status: .question, agent: "agy", project: "p1", conversationId: "c1", focus: f1)
        let e2 = StatusEvent(
            id: "e2", status: .question, agent: "claude", project: "p2", conversationId: "c2", focus: nil)
        let e3 = StatusEvent(
            id: "e3", status: .question, agent: "codex", project: "p3", conversationId: "c3", focus: f3)
        let other = StatusEvent(id: "d1", status: .done, agent: "pi", project: "p4", conversationId: "c4", focus: f1)

        // Default: latestFirst (newest popped first, one by one)
        store.addEvent(e1, silent: true)
        store.addEvent(e2, silent: true)
        store.addEvent(e3, silent: true)
        store.addEvent(other, silent: true)

        assertEqual(store.popNextEvent(for: .question)?.id, "e3", "latestFirst pops newest first")
        assertEqual(store.events(for: .question).count, 2, "two question events remain")
        assertEqual(store.isLit(.question), true, "question stays lit while events remain")

        let poppedFocusless = store.popNextEvent(for: .question)
        assertEqual(poppedFocusless?.id, "e2", "latestFirst pops middle focusless event")
        assertNil(poppedFocusless?.focus, "focusless event has nil focus")
        assertEqual(store.events(for: .question).count, 1, "one question event remains")

        assertEqual(store.popNextEvent(for: .question)?.id, "e1", "latestFirst pops oldest last")
        assertEqual(store.isLit(.question), false, "question turns off after last event popped")
        assertNil(store.popNextEvent(for: .question), "pop on empty status returns nil")
        assertEqual(store.isLit(.done), true, "popping question does not affect done")

        // earliestFirst (oldest popped first, one by one)
        store.hotkeyOrder = .earliestFirst
        store.addEvent(e1, silent: true)
        store.addEvent(e2, silent: true)
        store.addEvent(e3, silent: true)

        assertEqual(store.popNextEvent(for: .question)?.id, "e1", "earliestFirst pops oldest first")
        assertEqual(store.popNextEvent(for: .question)?.id, "e2", "earliestFirst pops middle second")
        assertEqual(store.popNextEvent(for: .question)?.id, "e3", "earliestFirst pops newest last")
        assertEqual(store.isLit(.question), false, "earliestFirst turns off light after last event")
    }

    private func testHotKeyManagerBindingsAndDispatch() {
        assertEqual(
            Set(HotKeyManager.bindings.map(\.status)),
            Set(LightStatus.allCases),
            "all 4 statuses have hotkey bindings"
        )
        assertEqual(
            Set(HotKeyManager.bindings.map(\.id)).count,
            LightStatus.allCases.count,
            "hotkey IDs are unique"
        )
        assertEqual(
            HotKeyManager.bindings.map(\.displayShortcut),
            ["⌃⌥⌘D", "⌃⌥⌘F", "⌃⌥⌘Q", "⌃⌥⌘A"],
            "hotkey display shortcuts"
        )
        assertEqual(
            HotkeyOrder.allCases.map(\.label),
            ["Latest → Earliest", "Earliest → Latest"],
            "HotkeyOrder labels"
        )

        var triggered: [LightStatus] = []
        let manager = HotKeyManager { triggered.append($0) }
        defer { manager.stop() }

        assertEqual(manager.isActive, false, "HotKeyManager inactive before start")
        manager.start()
        assertEqual(manager.isActive, true, "HotKeyManager active after start")
        // Starting again is idempotent (re-registers cleanly without leaking)
        manager.start()
        assertEqual(manager.isActive, true, "HotKeyManager remains active after repeated start")
        manager.stop()
        assertEqual(manager.isActive, false, "HotKeyManager inactive after stop")
        // Stopping again is a safe no-op
        manager.stop()
        assertEqual(manager.isActive, false, "HotKeyManager remains inactive after repeated stop")

        for binding in HotKeyManager.bindings {
            assertEqual(HotKeyManager.status(forHotKeyID: binding.id), binding.status, "ID maps to status")
            manager.handleHotKey(id: binding.id)
        }
        manager.handleHotKey(id: 999)
        assertNil(HotKeyManager.status(forHotKeyID: 999), "unknown hotkey ID maps to nil")
        assertEqual(triggered, [.done, .failed, .question, .approval], "handleHotKey dispatches matching statuses")
    }

    private func testSoundPlayerMapping() {
        assertEqual(SoundPlayer.soundName(for: .done, style: .same), "Glass", "same style done")
        assertEqual(SoundPlayer.soundName(for: .failed, style: .same), "Glass", "same style failed")
        assertEqual(SoundPlayer.soundName(for: .done, style: .different), "Glass", "different style done")
        assertEqual(SoundPlayer.soundName(for: .failed, style: .different), "Basso", "different style failed")
        assertEqual(SoundPlayer.soundName(for: .question, style: .different), "Ping", "different style question")
        assertEqual(SoundPlayer.soundName(for: .approval, style: .different), "Submarine", "different style approval")
        assertEqual(AudioVolume.off.label, "0% (Off)", "AudioVolume.off label")
        assertEqual(AudioVolume.high.label, "75%", "AudioVolume.high label")
        assertEqual(AudioVolume.high.gain, 0.75, "AudioVolume.high gain")
    }

    private func testWidgetSettingsTables() {
        // Pre-formula per-size tables: [compact, medium, large].
        let expected: [(String, KeyPath<PillSize, CGFloat>, [CGFloat])] = [
            ("ledDiameter", \.ledDiameter, [18, 26, 34]),
            ("glowFrame", \.glowFrame, [24, 34, 44]),
            ("spacing", \.spacing, [8, 10, 12]),
            ("verticalPadding", \.verticalPadding, [10, 12, 14]),
            ("horizontalPadding", \.horizontalPadding, [9, 11, 13]),
            ("badgeSize", \.badgeSize, [12, 15, 18]),
            ("gripDotSize", \.gripDotSize, [2.5, 3.0, 3.5]),
            ("gridCornerRadius", \.gridCornerRadius, [16, 20, 24]),
        ]
        for (name, keyPath, values) in expected {
            assertEqual(PillSize.allCases.map { $0[keyPath: keyPath] }, values, "PillSize.\(name)")
        }

        assertEqual(PillSize.allCases.map(\.label), ["Compact", "Medium", "Large"], "PillSize labels")
        assertEqual(BorderStyle.allCases.map(\.label), ["Off", "Static", "Pulsing"], "BorderStyle labels")
        assertEqual(BorderStyle.allCases.map(\.rawValue), ["off", "static", "pulsing"], "BorderStyle raw values")
        assertEqual(LightGlowStyle.allCases.map(\.label), ["Static", "Pulsing"], "LightGlowStyle labels")
        assertEqual(WidgetTheme.allCases.map(\.label), ["Dark", "Light", "System"], "WidgetTheme labels")
        assertEqual(BaseBorderIntensity.allCases.map(\.label), ["Subtle", "Strong"], "BaseBorderIntensity labels")
        assertEqual(
            BaseBorderColor.allCases.map(\.label), ["Rainbow", "Blue", "Green", "Red", "Beige", "Purple"],
            "BaseBorderColor labels")
        assertEqual(WidgetFormat.grid.label, "2×2 Grid", "WidgetFormat keeps its explicit label")
        assertEqual(AudioStyle.same.label, "All the same ding", "AudioStyle keeps its explicit label")
        assertEqual(WidgetFormat.star.id, "star", "rawValue id")
        assertEqual(WorkingTimeout.never.id, 0, "Int rawValue id")
        assertEqual(MenuBarStyle.allCases.map(\.label), ["Compact", "Expanded"], "MenuBarStyle labels")
        assertEqual(HoverStyle.allCases.map(\.label), ["Unified", "Per Light"], "HoverStyle labels")
    }

    private func testMenuBarWidgetHelpers() {
        assertEqual(MenuBarWidgetLayout.formatCount(0), "0", "menu bar count 0")
        assertEqual(MenuBarWidgetLayout.formatCount(9), "9", "menu bar count 9")
        assertEqual(MenuBarWidgetLayout.formatCount(10), "9+", "menu bar count 10 caps at 9+")
        assertEqual(MenuBarWidgetLayout.symbolName(for: .done, lit: true), "checkmark.circle.fill", "lit done symbol")
        assertEqual(MenuBarWidgetLayout.symbolName(for: .done, lit: false), "checkmark.circle", "idle done symbol")
        assertEqual(
            MenuBarWidgetLayout.symbolName(for: .approval, lit: true), "hand.raised.circle.fill",
            "lit approval symbol")

        assertEqual(MenuBarWidgetLayout.status(atX: 0, width: 120), .done, "left edge hits done")
        assertEqual(MenuBarWidgetLayout.status(atX: 29, width: 120), .done, "slot 0 hits done")
        assertEqual(MenuBarWidgetLayout.status(atX: 31, width: 120), .failed, "slot 1 hits failed")
        assertEqual(MenuBarWidgetLayout.status(atX: 65, width: 120), .question, "slot 2 hits question")
        assertEqual(MenuBarWidgetLayout.status(atX: 119, width: 120), .approval, "slot 3 hits approval")
        assertNil(MenuBarWidgetLayout.status(atX: -1, width: 120), "negative x hits nil")
        assertNil(MenuBarWidgetLayout.status(atX: 120, width: 120), "right bound x hits nil")
        assertNil(MenuBarWidgetLayout.status(atX: 10, width: 0), "zero width hits nil")

        assertEqual(
            OverviewHoverCardView.statusOrder,
            [.approval, .question, .failed, .done],
            "overview card lists urgent statuses first"
        )

        let idleImg = MenuBarWidgetRenderer.makeImage(
            counts: [:],
            isWorking: false,
            workingBorderStyle: .pulsing,
            baseBorderStyle: .off,
            baseBorderIntensity: .subtle,
            baseBorderColor: .blue,
            phase: 0.72,
            rainbowPhase: 0
        )
        assertEqual(idleImg.size, MenuBarWidgetLayout.imageSize, "expanded menu bar image has fixed size")
        assertEqual(idleImg.isTemplate, false, "expanded menu bar image preserves status colors")

        assertEqual(
            MenuBarWidgetRenderer.needsAnimation(
                isWorking: false, workingBorderStyle: .pulsing, baseBorderStyle: .off),
            false,
            "idle menu bar widget needs no animation timer"
        )
        assertEqual(
            MenuBarWidgetRenderer.needsAnimation(
                isWorking: true, workingBorderStyle: .pulsing, baseBorderStyle: .off),
            true,
            "pulsing working border needs animation timer"
        )
        assertEqual(
            MenuBarWidgetRenderer.needsAnimation(
                isWorking: true, workingBorderStyle: .static, baseBorderStyle: .pulsing),
            false,
            "static working border overrides pulsing base border"
        )
        assertEqual(
            MenuBarWidgetRenderer.needsAnimation(
                isWorking: false, workingBorderStyle: .pulsing, baseBorderStyle: .pulsing),
            true,
            "pulsing base border needs animation timer when not working"
        )

        let screens: [(frame: NSRect, visibleFrame: NSRect)] = [
            (NSRect(x: 0, y: 0, width: 1440, height: 900), NSRect(x: 0, y: 0, width: 1440, height: 876)),
            (NSRect(x: 1440, y: 0, width: 1920, height: 1080), NSRect(x: 1440, y: 0, width: 1920, height: 1056)),
        ]
        let btnFrame = NSRect(x: 1100, y: 878, width: 126, height: 22)
        assertEqual(
            MenuBarWidgetLayout.hitFrame(at: NSPoint(x: 1150, y: 888), buttonFrame: btnFrame, screenFrames: screens),
            btnFrame,
            "primary monitor menu bar hover hits button frame"
        )
        // Same right-edge offset (1440 - 1226 = 214) mirrored on secondary monitor (1440+1920 - 214 - 126 = 3020)
        assertEqual(
            MenuBarWidgetLayout.hitFrame(at: NSPoint(x: 3050, y: 1068), buttonFrame: btnFrame, screenFrames: screens),
            NSRect(x: 3020, y: 1058, width: 126, height: 22),
            "secondary monitor menu bar hover resolves mirrored frame"
        )
        assertNil(
            MenuBarWidgetLayout.hitFrame(at: NSPoint(x: 3050, y: 500), buttonFrame: btnFrame, screenFrames: screens),
            "pointer below menu bar returns nil"
        )
    }

    private func runCodexCLI(_ payload: Data, socketPath: String) async -> (Int32, String, String) {
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build-swiftc/agent-status-test")
        return await Task.detached {
            let process = Process()
            process.executableURL = binary
            process.arguments = ["hook", "codex"]
            var env = ProcessInfo.processInfo.environment
            env["AGENT_STATUS_SOCKET"] = socketPath
            env["TERM_PROGRAM"] = "iTerm.app"
            env["ITERM_SESSION_ID"] = "native-codex-focus"
            env["LLVM_PROFILE_FILE"] =
                URL(fileURLWithPath: socketPath).deletingLastPathComponent()
                .appendingPathComponent("cli-\(UUID().uuidString).profraw").path
            process.environment = env
            let input = Pipe()
            let output = Pipe()
            let error = Pipe()
            process.standardInput = input
            process.standardOutput = output
            process.standardError = error
            do {
                try process.run()
                try input.fileHandleForWriting.write(contentsOf: payload)
                try input.fileHandleForWriting.close()
                process.waitUntilExit()
                let stdout = String(data: output.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                let stderr = String(data: error.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                return (process.terminationStatus, stdout, stderr)
            } catch {
                return (-1, "", error.localizedDescription)
            }
        }.value
    }

    private func testSocketServerAndIPCClientRoundTrip() async {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let sockDir = "/tmp/as-test-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(sockDir)/ipc.sock"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        let coordinator = CodexStatusCoordinator(store: store, allowedTranscriptRoots: [URL(fileURLWithPath: "/tmp")])
        defer { coordinator.stop() }
        let server = SocketServer(socketPath: sockPath) { request in
            await MainActor.run {
                coordinator.handle(request)
            }
        }

        do {
            try server.start()
        } catch {
            assertEqual(true, false, "SocketServer.start() failed: \(error)")
            return
        }
        defer { server.stop() }

        // Verify 0700 permissions on parent directory and 0600 on socket file
        var dirSt = stat()
        assertEqual(stat(sockDir, &dirSt), 0, "socket dir exists")
        assertEqual(dirSt.st_mode & 0o777, 0o700, "socket dir permissions are 0700")

        var st = stat()
        assertEqual(stat(sockPath, &st), 0, "socket file exists")
        assertEqual(st.st_mode & 0o777, 0o600, "socket permissions are 0600")

        let client = IPCClient(socketPath: sockPath, timeoutSeconds: 2)

        // Run blocking IPCClient calls off the MainActor so the server handler can hop to MainActor
        let pingRes = await Task.detached { try? client.send(IPCRequest(action: .ping)) }.value
        assertEqual(pingRes?.ok, true, "IPC round-trip ping ok")
        assertEqual(pingRes?.message, "pong", "IPC round-trip ping message")

        let setRes = await Task.detached {
            try? client.send(
                IPCRequest(
                    action: .set,
                    status: .question,
                    agent: "agy",
                    project: "agent-status",
                    detail: "Ready?",
                    conversationId: "ipc-1"
                ))
        }.value
        assertEqual(setRes?.ok, true, "IPC round-trip set ok")
        assertEqual(store.isLit(.question), true, "IPC round-trip updated StatusStore")

        let statusRes = await Task.detached { try? client.send(IPCRequest(action: .status)) }.value
        assertEqual(statusRes?.active?["question"]?.first?.detail, "Ready?", "IPC round-trip status returns event")

        // Real CLI subprocesses share Codex state through the same socket, never the production socket.
        let transcript = URL(fileURLWithPath: sockDir).appendingPathComponent("codex.jsonl")
        var transcriptBytes = Data(
            "{\"type\":\"session_meta\",\"payload\":{\"id\":\"ipc-codex\",\"cwd\":\"/tmp/ipc-project\",\"source\":\"cli\"}}\n{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_started\",\"turn_id\":\"ipc-turn\"}}\n"
                .utf8)
        try! transcriptBytes.write(to: transcript)
        func payload(_ name: String, extra: [String: Any] = [:]) -> Data {
            var json: [String: Any] = [
                "hook_event_name": name, "session_id": "ipc-codex", "turn_id": "ipc-turn",
                "cwd": "/tmp/ipc-project", "transcript_path": transcript.path,
            ]
            for (key, value) in extra { json[key] = value }
            return try! JSONSerialization.data(withJSONObject: json)
        }
        for invalid in [Data(), Data("not-json".utf8), Data("{\"hook_event_name\":\"Stop\"}".utf8)] {
            let result = await runCodexCLI(invalid, socketPath: sockPath)
            assertEqual(result.0, 0, "native malformed hook exits zero")
            assertEqual(result.1, "{}\n", "native malformed hook returns empty JSON")
            assertEqual(result.2, "", "native malformed hook has no error output")
        }
        let beforeMissing = Date()
        let missing = await runCodexCLI(payload("UserPromptSubmit"), socketPath: "\(sockDir)/missing.sock")
        assertEqual(missing.0, 0, "native hook missing app exits zero")
        assertEqual(missing.1, "{}\n", "native hook missing app returns empty JSON")
        assertEqual(missing.2, "", "native hook missing app has no error output")
        assertEqual(Date().timeIntervalSince(beforeMissing) < 3, true, "native missing-app hook stays bounded")
        let started = await runCodexCLI(payload("UserPromptSubmit"), socketPath: sockPath)
        assertEqual(started.0, 0, "native working hook exits zero")
        assertEqual(started.1, "{}\n", "native working hook output contract")
        assertEqual(
            store.workingSessions["ipc-codex"]?.focus?.itermSessionId, "native-codex-focus", "native focus survives IPC"
        )
        let command: [String: Any] = [
            "tool_name": "Bash", "tool_use_id": "ipc-command", "tool_input": ["command": "pwd"],
        ]
        _ = await runCodexCLI(payload("PreToolUse", extra: command), socketPath: sockPath)
        _ = await runCodexCLI(
            payload(
                "PermissionRequest",
                extra: [
                    "tool_name": "Bash",
                    "tool_input": ["command": "pwd", "sandbox_permissions": "require_escalated"],
                ]), socketPath: sockPath)
        assertEqual(
            store.events(for: .approval).contains { $0.conversationId == "ipc-codex" }, true,
            "native escalated permission lights Approval")
        _ = await runCodexCLI(payload("PostToolUse", extra: command), socketPath: sockPath)
        assertEqual(
            store.events(for: .approval).contains { $0.conversationId == "ipc-codex" }, false,
            "native escalated command result clears Approval")
        assertEqual(
            store.workingSessions["ipc-codex"] != nil, true, "native escalated command result restores Working")
        let questions: [String: Any] = [
            "tool_name": "request_user_input_async", "tool_use_id": "ipc-question",
            "tool_input": ["questions": [["title": "IPC question?", "options": ["Alpha", "Beta"]]]],
        ]
        _ = await runCodexCLI(payload("PreToolUse", extra: questions), socketPath: sockPath)
        _ = await runCodexCLI(
            payload("PostToolUse", extra: questions.merging(["tool_response": "{\"accepted\":true}"]) { _, b in b }),
            socketPath: sockPath)
        assertEqual(
            store.events(for: .question).contains { $0.conversationId == "ipc-codex" }, true,
            "fresh CLI process acceptance cannot clear prior Question")
        _ = await runCodexCLI(
            payload("Stop", extra: ["last_assistant_message": "Not terminal yet."]), socketPath: sockPath)
        assertEqual(
            store.events(for: .done).contains { $0.conversationId == "ipc-codex" }, false,
            "native Stop cannot emit premature Done")
        transcriptBytes.append(
            Data(
                "{\"type\":\"event_msg\",\"payload\":{\"type\":\"task_complete\",\"turn_id\":\"ipc-turn\",\"error\":{\"message\":\"IPC terminal failure\"}}}\n"
                    .utf8))
        try! transcriptBytes.write(to: transcript)
        var codexStatus: IPCResponse?
        for _ in 0..<100 {
            codexStatus = await Task.detached { try? client.send(IPCRequest(action: .status)) }.value
            if codexStatus?.active?["failed"]?.contains(where: { $0.conversationId == "ipc-codex" }) == true { break }
            try? await Task.sleep(nanoseconds: 20_000_000)
        }
        assertEqual(
            codexStatus?.active?["failed"]?.first?.detail, "IPC terminal failure",
            "native hook plus watcher confirms failure")
        assertEqual(
            store.events(for: .question).contains { $0.conversationId == "ipc-1" }, true,
            "native Codex failure preserves Agy")
        _ = await runCodexCLI(payload("SessionEnd"), socketPath: sockPath)
        assertEqual(
            store.events(for: .failed).contains { $0.conversationId == "ipc-codex" }, false,
            "native exit clears own terminal state")
        assertEqual(
            store.events(for: .question).contains { $0.conversationId == "ipc-1" }, true,
            "native exit never clears other providers")

        // Send malformed JSON directly over raw socket and verify error response
        let badResp = await Task.detached { () -> IPCResponse? in
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return nil }
            defer { Darwin.close(fd) }

            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(sockPath.utf8)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: bytes.count + 1) { dest in
                    for i in 0..<bytes.count { dest[i] = bytes[i] }
                    dest[bytes.count] = 0
                }
            }
            let res = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            guard res == 0 else { return nil }
            let garbage = Array("not-valid-json\n".utf8)
            _ = garbage.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            var buf = [UInt8](repeating: 0, count: 1024)
            let n = Darwin.read(fd, &buf, buf.count)
            guard n > 0 else { return nil }
            return try? JSONDecoder().decode(IPCResponse.self, from: Data(buf[0..<n]))
        }.value
        assertEqual(badResp?.ok, false, "malformed JSON returns ok=false")
        assertEqual(badResp?.message, "Malformed JSON request", "malformed JSON message")

        // ensureListening() is a no-op while healthy
        let restartedWhileHealthy = try? server.ensureListening()
        assertEqual(restartedWhileHealthy, false, "ensureListening() returns false when healthy")

        // Simulate cache cleanup deleting ipc.sock while server is running, then recover
        unlink(sockPath)
        assertEqual(FileManager.default.fileExists(atPath: sockPath), false, "simulated unlink removes socket")
        let failedPing = await Task.detached { try? client.send(IPCRequest(action: .ping)) }.value
        assertNil(failedPing, "ping fails while socket file is missing")

        let restartedAfterUnlink = try? server.ensureListening()
        assertEqual(restartedAfterUnlink, true, "ensureListening() restarts when socket file is missing")
        let recoveredPing = await Task.detached { try? client.send(IPCRequest(action: .ping)) }.value
        assertEqual(recoveredPing?.ok, true, "IPC ping succeeds after ensureListening() recovery")

        // Stop server and verify socket is cleaned up
        server.stop()
        assertEqual(FileManager.default.fileExists(atPath: sockPath), false, "stop() unlinks socket file")
    }

    private func testSocketServerEarlyClientDisconnectDoesNotCrash() async {
        let sockDir = "/tmp/as-test-pipe-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(sockDir)/ipc.sock"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }

        let server = SocketServer(socketPath: sockPath) { _ in
            // Delay slightly so the client closes its end before the server writes the response
            try? await Task.sleep(nanoseconds: 60_000_000)
            return IPCResponse(ok: true, message: "late-pong")
        }
        do {
            try server.start()
        } catch {
            assertEqual(true, false, "SocketServer.start() failed: \(error)")
            return
        }
        defer { server.stop() }

        // Connect, send valid request, and immediately close without reading response
        await Task.detached {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return }
            var addr = sockaddr_un()
            addr.sun_family = sa_family_t(AF_UNIX)
            let bytes = Array(sockPath.utf8)
            withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
                ptr.withMemoryRebound(to: UInt8.self, capacity: bytes.count + 1) { dest in
                    for i in 0..<bytes.count { dest[i] = bytes[i] }
                    dest[bytes.count] = 0
                }
            }
            let res = withUnsafePointer(to: &addr) { ptr in
                ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                    Darwin.connect(fd, $0, socklen_t(MemoryLayout<sockaddr_un>.size))
                }
            }
            if res == 0 {
                let req = Array("{\"action\":\"ping\"}\n".utf8)
                _ = req.withUnsafeBytes { Darwin.write(fd, $0.baseAddress, $0.count) }
            }
            Darwin.close(fd)
        }.value

        // Wait past the server's delayed write to ensure SO_NOSIGPIPE prevents SIGPIPE termination
        try? await Task.sleep(nanoseconds: 120_000_000)

        let client = IPCClient(socketPath: sockPath, timeoutSeconds: 2)
        let followUp = await Task.detached { try? client.send(IPCRequest(action: .ping)) }.value
        assertEqual(followUp?.ok, true, "server remains alive after early client disconnect")
        assertEqual(followUp?.message, "late-pong", "server handles subsequent requests normally")
    }

    private func testHoverPopoverCoordinatorTransitions() async {
        var hasWorking = true
        var isUnified = false
        var shownLights: [LightStatus] = []
        var workingShows = 0
        var overviewAnchors: [HoverPopoverCoordinator.OverviewAnchor] = []
        var hides = 0
        var now: TimeInterval = 0
        var scheduled: [(fireAt: TimeInterval, item: DispatchWorkItem)] = []

        func advance(by delta: TimeInterval) {
            now += delta
            while let due = scheduled.enumerated()
                .filter({ $0.element.fireAt <= now })
                .min(by: { $0.element.fireAt < $1.element.fireAt })
            {
                scheduled.remove(at: due.offset)
                if !due.element.item.isCancelled {
                    due.element.item.perform()
                }
            }
        }

        let coordinator = HoverPopoverCoordinator(
            hideDelay: 0.04,
            workingSwitchDelay: 0.08,
            hasWorkingSessions: { hasWorking },
            isUnifiedHover: { isUnified },
            onShowLight: { status, _ in shownLights.append(status) },
            onShowWorking: { workingShows += 1 },
            onShowOverview: { overviewAnchors.append($0) },
            onHide: { hides += 1 },
            scheduleAfter: { delay, item in
                scheduled.append((fireAt: now + delay, item: item))
            }
        )

        // 1. Hovering a lit LED, moving across housing, and entering the light popover keeps it open
        coordinator.hoverHousing(true)
        coordinator.hoverLight(.done, index: 0, hovering: true)
        workingShows = 0
        assertEqual(coordinator.visibleCard, .light(.done), "hovering Done shows Done card")
        coordinator.hoverLight(.done, index: 0, hovering: false)
        assertEqual(coordinator.visibleCard, .light(.done), "leaving Done onto housing does not immediately switch")
        assertEqual(workingShows, 0, "working card not shown immediately on LED exit")

        advance(by: 0.02)
        coordinator.hoverHousing(false)
        coordinator.hoverCard(true)
        advance(by: 0.10)
        assertEqual(coordinator.visibleCard, .light(.done), "entering Done card cancels working switch and hide")
        assertEqual(workingShows, 0, "working card never hijacked Done card")
        assertEqual(hides, 0, "Done card stayed visible while pointer in card")

        // 2. Moving from Done card back onto housing and staying there switches to Working after delay
        coordinator.hoverCard(false)
        coordinator.hoverHousing(true)
        advance(by: 0.055)
        assertEqual(hides, 0, "returning to housing cancels pending card hide")
        assertEqual(coordinator.visibleCard, .light(.done), "still waiting for switch delay before showing Working")
        advance(by: 0.05)
        assertEqual(coordinator.visibleCard, .working, "staying on housing switches to Working after delay")
        assertEqual(workingShows, 1, "working card shown once after switch delay")

        // 3. Leaving housing hides Working after hideDelay
        coordinator.hoverHousing(false)
        advance(by: 0.07)
        assertEqual(coordinator.visibleCard, nil, "leaving housing hides Working card")
        assertEqual(hides, 1, "onHide called once")

        // 4. Hovering housing directly when no light card is open shows Working immediately
        coordinator.hoverHousing(true)
        assertEqual(coordinator.visibleCard, .working, "direct housing hover shows Working immediately")
        assertEqual(workingShows, 2, "working card shown immediately without delay")

        // 5. Working sessions finishing while Working card is visible dismisses it
        hasWorking = false
        coordinator.workingSessionsDidChange()
        assertEqual(coordinator.visibleCard, nil, "emptying working sessions dismisses Working card")
        assertEqual(hides, 2, "onHide called when working sessions cleared")

        // 6. Working sessions finishing during a pending light->working switch dismisses cleanly
        hasWorking = true
        coordinator.hoverLight(.done, index: 0, hovering: true)
        coordinator.hoverLight(.done, index: 0, hovering: false)
        hasWorking = false
        advance(by: 0.11)
        assertEqual(coordinator.visibleCard, nil, "pending switch hides instead of sticking when working ends")
        assertEqual(workingShows, 2, "no empty working card shown after sessions ended")
        assertEqual(hides, 3, "onHide called when pending switch sees no working sessions")

        // 7. Menu bar hover opens Overview immediately, bridges into card, refreshes live, and hides on exit
        coordinator.overviewDidChange()
        assertEqual(overviewAnchors, [], "overviewDidChange is a no-op when overview is hidden")
        coordinator.hoverMenuBar(true)
        assertEqual(coordinator.visibleCard, .overview(.menuBar), "hovering menu bar opens Overview immediately")
        assertEqual(overviewAnchors, [.menuBar], "onShowOverview called once with menuBar anchor")
        coordinator.overviewDidChange()
        assertEqual(overviewAnchors, [.menuBar, .menuBar], "overviewDidChange refreshes visible menuBar Overview")
        coordinator.hoverMenuBar(false)
        advance(by: 0.02)
        coordinator.hoverCard(true)
        advance(by: 0.08)
        assertEqual(coordinator.visibleCard, .overview(.menuBar), "moving pointer into Overview card keeps it open")
        coordinator.hoverCard(false)
        advance(by: 0.06)
        assertEqual(coordinator.visibleCard, nil, "leaving Overview card hides after hideDelay")
        assertEqual(hides, 4, "onHide called after leaving Overview card")

        // 8. Unified mode on the floating pill opens Overview even when idle, never flickers across LEDs,
        // bridges into the card, refreshes at the pill anchor, and hands off cleanly to the menu bar.
        isUnified = true
        hasWorking = false
        coordinator.hoverHousing(false)
        overviewAnchors.removeAll()

        coordinator.hoverHousing(true)
        assertEqual(
            coordinator.visibleCard, .overview(.pill), "unified housing hover opens pill Overview even when idle")
        assertEqual(overviewAnchors, [.pill], "unified housing hover shows pill anchor once")

        coordinator.hoverLight(.done, index: 0, hovering: true)
        coordinator.hoverLight(.done, index: 0, hovering: false)
        coordinator.hoverLight(.question, index: 2, hovering: true)
        assertEqual(coordinator.visibleCard, .overview(.pill), "sweeping across LEDs keeps pill Overview open")
        assertEqual(overviewAnchors, [.pill], "sweeping across LEDs does not re-present pill Overview")

        coordinator.overviewDidChange()
        assertEqual(overviewAnchors, [.pill, .pill], "overviewDidChange refreshes pill Overview at pill anchor")

        coordinator.hoverLight(.question, index: 2, hovering: false)
        coordinator.hoverHousing(false)
        advance(by: 0.02)
        coordinator.hoverCard(true)
        advance(by: 0.08)
        assertEqual(coordinator.visibleCard, .overview(.pill), "moving from pill into unified card keeps it open")
        coordinator.hoverCard(false)
        advance(by: 0.06)
        assertEqual(coordinator.visibleCard, nil, "leaving unified pill card hides after hideDelay")

        // Direct LED hover without prior housing hover also opens pill Overview, and menu bar takes over cleanly
        coordinator.hoverLight(.failed, index: 1, hovering: true)
        assertEqual(coordinator.visibleCard, .overview(.pill), "direct LED hover in unified mode opens pill Overview")
        coordinator.hoverMenuBar(true)
        assertEqual(coordinator.visibleCard, .overview(.menuBar), "menu bar hover switches anchor to menuBar")
        coordinator.overviewDidChange()
        assertEqual(overviewAnchors.last, .menuBar, "overviewDidChange follows menuBar anchor after handoff")
        coordinator.dismissImmediately()

        // 9. Overview popover placement: menu bar below, vertical left/right centered, horizontal above/below centered
        let screen = NSRect(x: 0, y: 0, width: 1440, height: 900)
        let card = NSSize(width: 240, height: 160)
        assertEqual(
            HoverPopoverController.overviewOrigin(
                cardSize: card, anchorFrame: NSRect(x: 1000, y: 878, width: 148, height: 22),
                format: nil, screenFrame: screen),
            NSPoint(x: 954, y: 712),
            "menu bar overview anchors centered below bar"
        )
        assertEqual(
            HoverPopoverController.overviewOrigin(
                cardSize: card, anchorFrame: NSRect(x: 1350, y: 360, width: 60, height: 180),
                format: .vertical, screenFrame: screen),
            NSPoint(x: 1104, y: 370),
            "vertical pill on right half anchors overview to its left, vertically centered"
        )
        assertEqual(
            HoverPopoverController.overviewOrigin(
                cardSize: card, anchorFrame: NSRect(x: 20, y: 360, width: 60, height: 180),
                format: .vertical, screenFrame: screen),
            NSPoint(x: 86, y: 370),
            "vertical pill on left half anchors overview to its right, vertically centered"
        )
        assertEqual(
            HoverPopoverController.overviewOrigin(
                cardSize: card, anchorFrame: NSRect(x: 600, y: 780, width: 180, height: 60),
                format: .horizontal, screenFrame: screen),
            NSPoint(x: 570, y: 614),
            "horizontal pill on upper half anchors overview centered below"
        )
        assertEqual(
            HoverPopoverController.overviewOrigin(
                cardSize: card, anchorFrame: NSRect(x: 600, y: 40, width: 180, height: 60),
                format: .horizontal, screenFrame: screen),
            NSPoint(x: 570, y: 106),
            "horizontal pill on lower half anchors overview centered above"
        )
    }

    // Fix 1 & Fix 5: AppFocuser argument validation, "--" separator, and no cold app launch
    private func testAppFocuserSecurityValidationAndNoLaunch() {
        // Fix 1: iTerm2 UUID extraction + validation + "--" separator before user data
        let validArgs = AppFocuser.itermOSAScriptArguments(uuid: "w0t2p0:024413B9-A194-4507-A9DF-5B882B24159D")
        assertEqual(validArgs?.count, 4, "valid iTerm osascript args count")
        assertEqual(validArgs?[0], "-e", "iTerm osascript starts with -e")
        assertEqual(validArgs?[2], "--", "iTerm osascript separates options with -- before uuid")
        assertEqual(validArgs?[3], "024413B9-A194-4507-A9DF-5B882B24159D", "iTerm osascript passes extracted uuid")

        assertNil(AppFocuser.itermOSAScriptArguments(uuid: "-eproperty p : 1"), "rejects leading-dash iTerm uuid")
        assertNil(
            AppFocuser.itermOSAScriptArguments(uuid: "w0t0p0:-eproperty p : 1"),
            "rejects leading-dash iTerm uuid after colon")
        assertNil(AppFocuser.itermOSAScriptArguments(uuid: "abc\ndef"), "rejects newline in iTerm uuid")
        assertNil(AppFocuser.itermOSAScriptArguments(uuid: "abc def"), "rejects spaces in iTerm uuid")
        assertNil(AppFocuser.itermOSAScriptArguments(uuid: ""), "rejects empty iTerm uuid")
        assertNil(
            AppFocuser.itermOSAScriptArguments(uuid: String(repeating: "a", count: 129)),
            "rejects overly long iTerm uuid")

        // Fix 1: tmux pane validation
        assertEqual(
            AppFocuser.tmuxCommandArguments(for: "%42"),
            [["select-window", "-t", "%42"], ["select-pane", "-t", "%42"]],
            "accepts valid tmux pane id")
        assertNil(AppFocuser.tmuxCommandArguments(for: "-L"), "rejects flag-like tmux pane")
        assertNil(AppFocuser.tmuxCommandArguments(for: "42"), "rejects tmux pane missing % prefix")
        assertNil(AppFocuser.tmuxCommandArguments(for: "%"), "rejects tmux pane missing digits")
        assertNil(AppFocuser.tmuxCommandArguments(for: "%1;id"), "rejects non-numeric tmux pane suffix")

        // Fix 5: activateApp only activates already-running apps and never cold-launches closed ones
        assertEqual(AppFocuser.activateApp(bundleId: ""), false, "activateApp rejects empty bundleId")
        assertEqual(AppFocuser.activateApp(bundleId: "bad id"), false, "activateApp rejects invalid bundleId")
        assertEqual(
            AppFocuser.activateApp(bundleId: "com.justadamoa.definitely-not-running-app"),
            false,
            "activateApp returns false when app is not running")
        // Verify even an installed system app that isn't running is NOT launched
        let installedClosedCandidates = [
            "com.apple.Chess",
            "com.apple.Stickies",
            "com.apple.grapher",
            "com.apple.VoiceOverUtility",
        ]
        if let candidate = installedClosedCandidates.first(where: {
            NSWorkspace.shared.urlForApplication(withBundleIdentifier: $0) != nil
                && NSRunningApplication.runningApplications(withBundleIdentifier: $0).isEmpty
        }) {
            assertEqual(
                AppFocuser.activateApp(bundleId: candidate),
                false,
                "activateApp does not launch installed non-running app \(candidate)")
            assertEqual(
                NSRunningApplication.runningApplications(withBundleIdentifier: candidate).isEmpty,
                true,
                "non-running app \(candidate) stays closed after activateApp")
        }
    }

    // Fix 2: CodexStatusCoordinator transcript path root enforcement & non-blocking FIFO rejection
    private func testCodexTranscriptPathSecurity() {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let base = URL(fileURLWithPath: "/tmp/as-codex-sec-\(UUID().uuidString)")
        let allowedRoot = base.appendingPathComponent("allowed", isDirectory: true)
        let outsideDir = base.appendingPathComponent("outside", isDirectory: true)
        try! FileManager.default.createDirectory(at: allowedRoot, withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(at: outsideDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: base) }

        func writeMeta(at url: URL, id: String) {
            let line = "{\"type\":\"session_meta\",\"payload\":{\"id\":\"\(id)\",\"source\":\"cli\"}}\n"
            try! Data(line.utf8).write(to: url)
        }

        let validFile = allowedRoot.appendingPathComponent("rollout.jsonl")
        let nonJsonl = allowedRoot.appendingPathComponent("rollout.txt")
        let outsideFile = outsideDir.appendingPathComponent("outside.jsonl")
        let escapeLink = allowedRoot.appendingPathComponent("escape.jsonl")
        let fifoFile = allowedRoot.appendingPathComponent("fifo.jsonl")
        writeMeta(at: validFile, id: "sec-ok")
        writeMeta(at: nonJsonl, id: "sec-ext")
        writeMeta(at: outsideFile, id: "sec-out")
        try! FileManager.default.createSymbolicLink(at: escapeLink, withDestinationURL: outsideFile)
        assertEqual(mkfifo(fifoFile.path, 0o600), 0, "created FIFO inside allowed root")

        func promptReq(id: String, path: String) -> IPCRequest {
            CodexHookProcessor.process(
                payloadData: try! JSONSerialization.data(withJSONObject: [
                    "hook_event_name": "UserPromptSubmit",
                    "session_id": id,
                    "turn_id": "t1",
                    "transcript_path": path,
                ]))!
        }

        // Default coordinator rejects files outside ~/.codex (such as /tmp)
        let defaultCoordinator = CodexStatusCoordinator(store: store, watchesTranscripts: false)
        defer { defaultCoordinator.stop() }
        _ = defaultCoordinator.handle(promptReq(id: "sec-out", path: outsideFile.path))
        assertNil(store.workingSessions["sec-out"], "default CodexStatusCoordinator rejects /tmp transcript")

        // Scoped coordinator enforces allowed root, .jsonl extension, symlink resolution, and regular files
        let scoped = CodexStatusCoordinator(
            store: store, watchesTranscripts: false, allowedTranscriptRoots: [allowedRoot])
        defer { scoped.stop() }

        _ = scoped.handle(promptReq(id: "sec-out", path: outsideFile.path))
        assertNil(store.workingSessions["sec-out"], "rejects transcript outside allowed root")

        _ = scoped.handle(promptReq(id: "sec-out", path: escapeLink.path))
        assertNil(store.workingSessions["sec-out"], "rejects symlink escaping allowed root")

        _ = scoped.handle(promptReq(id: "sec-ext", path: nonJsonl.path))
        assertNil(store.workingSessions["sec-ext"], "rejects non-jsonl transcript")

        _ = scoped.handle(promptReq(id: "sec-fifo", path: fifoFile.path))
        assertNil(store.workingSessions["sec-fifo"], "rejects FIFO inside allowed root without hanging")

        _ = scoped.handle(promptReq(id: "sec-ok", path: validFile.path))
        assertEqual(store.workingSessions["sec-ok"] != nil, true, "accepts valid regular jsonl inside allowed root")
    }

    // Fix 3: StatusStore caps & input sanitization
    private func testStatusStoreBoundsAndSanitization() async {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        // Cap events per status
        for i in 0..<(StatusStore.maxEventsPerStatus + 25) {
            _ = store.handle(
                IPCRequest(action: .set, status: .done, agent: "agy", project: "p", conversationId: "ev-\(i)"))
        }
        assertEqual(
            store.events(for: .done).count,
            StatusStore.maxEventsPerStatus,
            "eventsByStatus capped at maxEventsPerStatus")
        assertEqual(
            store.events(for: .done).first?.conversationId,
            "ev-\(StatusStore.maxEventsPerStatus + 24)",
            "newest event retained when capped")

        // Cap workingSessions
        for i in 0..<(StatusStore.maxWorkingSessions + 20) {
            _ = store.handle(
                IPCRequest(action: .workingStart, agent: "agy", project: "p", conversationId: "w-\(i)"))
        }
        assertEqual(
            store.workingSessions.count,
            StatusStore.maxWorkingSessions,
            "workingSessions capped at maxWorkingSessions")

        // Cap pendingEvents & reject non-finite / clamp excessive delaySeconds
        _ = store.handle(
            IPCRequest(
                action: .set, status: .approval, agent: "agy", project: "p",
                conversationId: "nan-delay", delaySeconds: .nan))
        assertEqual(store.isLit(.approval), true, "NaN delay does not schedule invalid timer and fires immediately")
        _ = store.handle(IPCRequest(action: .clear))

        for i in 0..<(StatusStore.maxPendingEvents + 20) {
            _ = store.handle(
                IPCRequest(
                    action: .set, status: .approval, agent: "agy", project: "p",
                    conversationId: "pend-\(i)", delaySeconds: 999_999))
        }
        assertEqual(
            store.pendingEventCount,
            StatusStore.maxPendingEvents,
            "pendingEvents capped at maxPendingEvents")
        _ = store.handle(IPCRequest(action: .clear))

        // Truncate overly long strings on IPC ingest
        let huge = String(repeating: "x", count: 5000)
        _ = store.handle(
            IPCRequest(
                action: .set,
                status: .question,
                agent: huge,
                project: huge,
                subtitle: huge,
                detail: huge,
                conversationId: huge
            ))
        let event = store.events(for: .question).first
        assertEqual(event?.agent.count, StatusStore.maxIdentifierLength, "agent truncated to maxIdentifierLength")
        assertEqual(event?.project.count, StatusStore.maxIdentifierLength, "project truncated to maxIdentifierLength")
        assertEqual(
            event?.conversationId?.count,
            StatusStore.maxIdentifierLength,
            "conversationId truncated to maxIdentifierLength")
        assertEqual(event?.subtitle?.count, StatusStore.maxSubtitleLength, "subtitle truncated to maxSubtitleLength")
        assertEqual(event?.detail?.count, StatusStore.maxDetailLength, "detail truncated to maxDetailLength")
    }

    // Fix 3 & Fix 4: SocketServer bounded concurrency (no cooperative-pool starvation) & symlink parent dir rejection
    private func testSocketServerConcurrencyCapAndSymlinkDirRejection() async {
        let baseDir = "/tmp/as-sec-sock-\(UUID().uuidString.prefix(8))"
        try! FileManager.default.createDirectory(atPath: baseDir, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(atPath: baseDir) }

        // Fix 4: Reject symlink parent directory
        let realTarget = "\(baseDir)/real"
        let symlinkDir = "\(baseDir)/link"
        try! FileManager.default.createDirectory(atPath: realTarget, withIntermediateDirectories: true)
        try! FileManager.default.createSymbolicLink(atPath: symlinkDir, withDestinationPath: realTarget)
        let badServer = SocketServer(socketPath: "\(symlinkDir)/ipc.sock") { _ in IPCResponse(ok: true) }
        var symlinkRejected = false
        do {
            try badServer.start()
            badServer.stop()
        } catch {
            symlinkRejected = true
        }
        assertEqual(symlinkRejected, true, "SocketServer.start rejects symlink parent directory")

        // Fix 3: Cap concurrent client connections & reject excess connections promptly
        let sockPath = "\(realTarget)/ipc.sock"
        let server = SocketServer(socketPath: sockPath, maxConcurrentClients: 2) { _ in
            IPCResponse(ok: true, message: "pong")
        }
        do {
            try server.start()
        } catch {
            assertEqual(true, false, "bounded SocketServer.start failed: \(error)")
            return
        }
        defer { server.stop() }

        func connectRaw() -> Int32 {
            let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
            guard fd >= 0 else { return -1 }
            let res = UnixSocket.withAddress(path: sockPath) { Darwin.connect(fd, $0, $1) }
            if res != 0 {
                Darwin.close(fd)
                return -1
            }
            return fd
        }

        // Hold both slots open with idle connections (send nothing)
        let idle1 = connectRaw()
        let idle2 = connectRaw()
        assertEqual(idle1 >= 0 && idle2 >= 0, true, "two idle connections accepted up to cap")
        defer {
            if idle1 >= 0 { Darwin.close(idle1) }
            if idle2 >= 0 { Darwin.close(idle2) }
        }
        // Give the accept loop a moment to dispatch both idle connections
        try? await Task.sleep(nanoseconds: 50_000_000)

        // Third connection should be closed immediately instead of stalling/queuing indefinitely
        let client = IPCClient(socketPath: sockPath, timeoutSeconds: 2)
        let start = Date()
        let thirdResult = await Task.detached { try? client.send(IPCRequest(action: .ping)) }.value
        let elapsed = Date().timeIntervalSince(start)
        assertNil(thirdResult, "third connection rejected when concurrency cap (2) is saturated")
        assertEqual(elapsed < 0.8, true, "excess connection fails immediately without waiting for timeout")

        // Closing the idle connections releases permits so subsequent requests succeed
        Darwin.close(idle1)
        Darwin.close(idle2)
        try? await Task.sleep(nanoseconds: 80_000_000)
        let recovered = await Task.detached { try? client.send(IPCRequest(action: .ping)) }.value
        assertEqual(recovered?.ok, true, "server accepts new requests once permits are released")
    }

    private func testCLIHomebrewUpdateAndUninstallBehavior() async {
        let binary = URL(fileURLWithPath: #filePath).deletingLastPathComponent().deletingLastPathComponent()
            .appendingPathComponent(".build-swiftc/agent-status-test")
        let workDir = URL(fileURLWithPath: "/tmp/as-brew-cli-\(UUID().uuidString)")
        let cellarBin = workDir.appendingPathComponent("Cellar/agent-status/0.5.0/bin/agent-status")
        let brewLink = workDir.appendingPathComponent("bin/agent-status")
        try! FileManager.default.createDirectory(
            at: cellarBin.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! FileManager.default.createDirectory(
            at: brewLink.deletingLastPathComponent(), withIntermediateDirectories: true)
        try! Data().write(to: cellarBin)
        try! FileManager.default.createSymbolicLink(at: brewLink, withDestinationURL: cellarBin)
        defer { try? FileManager.default.removeItem(at: workDir) }

        func runCLI(_ args: [String], extraEnv: [String: String] = [:]) async -> (Int32, String, String) {
            await Task.detached {
                let proc = Process()
                proc.executableURL = binary
                proc.arguments = args
                var env = ProcessInfo.processInfo.environment
                env["AGENT_STATUS_EXECUTABLE_PATH"] = brewLink.path
                env["LLVM_PROFILE_FILE"] = workDir.appendingPathComponent("cli-\(UUID().uuidString).profraw").path
                for (k, v) in extraEnv { env[k] = v }
                proc.environment = env
                let out = Pipe()
                let err = Pipe()
                proc.standardOutput = out
                proc.standardError = err
                do {
                    try proc.run()
                    proc.waitUntilExit()
                    let stdout = String(data: out.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    let stderr = String(data: err.fileHandleForReading.readDataToEndOfFile(), encoding: .utf8) ?? ""
                    return (proc.terminationStatus, stdout, stderr)
                } catch {
                    return (-1, "", error.localizedDescription)
                }
            }.value
        }

        // 1. `agent-status update` refuses to create a split install and points to brew upgrade
        let updateRes = await runCLI(["update"])
        assertEqual(updateRes.0, 1, "Homebrew update exits non-zero instead of creating split install")
        assertEqual(
            updateRes.1.contains("brew upgrade agent-status"),
            true,
            "Homebrew update tells user to run brew upgrade agent-status")

        // 2. `agent-status update --check` still checks versions and recommends brew upgrade
        let checkRes = await runCLI(
            ["update", "--check", "--ref", "v0.9.0"],
            extraEnv: ["AGENT_STATUS_CURRENT_VERSION": "0.5.0"])
        assertEqual(checkRes.0, 0, "Homebrew update --check exits 0")
        assertEqual(
            checkRes.1.contains("Update available: v0.5.0 -> v0.9.0"),
            true,
            "Homebrew update --check reports available version")
        assertEqual(
            checkRes.1.contains("brew upgrade agent-status"),
            true,
            "Homebrew update --check recommends brew upgrade")

        // 3. `agent-status uninstall` (full) directs user to brew uninstall instead of leaving brew out of sync
        let uninstallRes = await runCLI(["uninstall"])
        assertEqual(uninstallRes.0, 1, "Homebrew full uninstall exits non-zero")
        assertEqual(
            uninstallRes.1.contains("brew uninstall agent-status"),
            true,
            "Homebrew full uninstall directs user to brew uninstall")
    }
}

@main
struct AppTestMain {
    static func main() async {
        await MainActor.run {
            // Jump into async MainActor runner
        }
        let runner = await MainActor.run { TestRunner() }
        await runner.runAll()
    }
}
