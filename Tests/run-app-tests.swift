import AgentStatusCore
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
        testSoundPlayerMapping()
        await testSocketServerAndIPCClientRoundTrip()
        await testSocketServerEarlyClientDisconnectDoesNotCrash()

        print("App tests complete: \(passed) passed, \(failed) failed")
        exit(failed == 0 ? 0 : 1)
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
        assertEqual(store.enabledNotificationTypes, Set(LightStatus.allCases), "default notification types")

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
        store.toggleNotificationType(.done)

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
        assertEqual(reloaded.enabledNotificationTypes.contains(.done), false, "persisted notification types")

        // Expired quiet mode resets on init
        defaults.set(true, forKey: "AgentStatus.QuietModeEnabled")
        defaults.set(Date().addingTimeInterval(-60).timeIntervalSince1970, forKey: "AgentStatus.QuietModeUntil")
        let afterExpiry = StatusStore(defaults: defaults)
        assertEqual(afterExpiry.isQuietModeEnabled, false, "expired quiet mode resets on init")
        assertNil(afterExpiry.quietModeUntil, "expired quietModeUntil cleared")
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
        assertEqual(store.hasAnyActive, true, "hasAnyActive true")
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
        assertEqual(store.hasAnyActive, false, "clear all empties lights")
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

    private func testSocketServerAndIPCClientRoundTrip() async {
        let (store, defaults, suite) = makeIsolatedStore()
        defer { defaults.removePersistentDomain(forName: suite) }

        let sockDir = "/tmp/as-test-\(UUID().uuidString.prefix(8))"
        let sockPath = "\(sockDir)/ipc.sock"
        defer { try? FileManager.default.removeItem(atPath: sockDir) }
        let server = SocketServer(socketPath: sockPath) { request in
            await MainActor.run {
                store.handle(request)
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
