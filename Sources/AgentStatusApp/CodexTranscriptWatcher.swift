import AgentStatusCore
import Foundation

/// Watches only hook-registered active root transcripts, independently of passive-provider ownership.
final class CodexTranscriptWatcher: @unchecked Sendable {
    private struct Registration {
        var url: URL
        var turnId: String
        var signature: String?
        var lastActivity = Date()
    }
    private let queue = DispatchQueue(label: "com.justadamoa.agent-status.codex-watcher", qos: .utility)
    private var registrations: [String: Registration] = [:]
    private var timer: DispatchSourceTimer?
    private let onOutcome: @Sendable (String, CodexTurnOutcome) -> Void

    init(onOutcome: @escaping @Sendable (String, CodexTurnOutcome) -> Void) {
        self.onOutcome = onOutcome
    }

    deinit { timer?.cancel() }

    func watch(sessionId: String, turnId: String, url: URL) {
        queue.async { [weak self] in
            guard let self else { return }
            if var existing = self.registrations[sessionId], existing.turnId == turnId && existing.url == url {
                existing.lastActivity = Date()
                self.registrations[sessionId] = existing
                return
            }
            self.registrations[sessionId] = Registration(url: url, turnId: turnId)
            if self.timer == nil {
                let timer = DispatchSource.makeTimerSource(queue: self.queue)
                timer.schedule(deadline: .now() + 0.2, repeating: 0.2, leeway: .milliseconds(50))
                timer.setEventHandler { [weak self] in self?.scan() }
                self.timer = timer
                timer.resume()
            }
            self.scan()
        }
    }

    func stop(sessionId: String) {
        queue.async { [weak self] in
            guard let self else { return }
            self.registrations.removeValue(forKey: sessionId)
            self.stopTimerIfIdle()
        }
    }

    func stopAll() {
        queue.async { [weak self] in
            guard let self else { return }
            self.registrations.removeAll()
            self.stopTimerIfIdle()
        }
    }

    private func stopTimerIfIdle() {
        if registrations.isEmpty {
            timer?.cancel()
            timer = nil
        }
    }

    private func scan() {
        for id in Array(registrations.keys) {
            if let existing = registrations[id], Date().timeIntervalSince(existing.lastActivity) > 600 {
                registrations.removeValue(forKey: id)
                continue
            }
            guard var registration = registrations[id],
                let attributes = try? FileManager.default.attributesOfItem(atPath: registration.url.path)
            else { continue }
            let modified = (attributes[.modificationDate] as? Date)?.timeIntervalSince1970 ?? 0
            let signature = "\(attributes[.systemFileNumber] ?? 0):\(attributes[.size] ?? 0):\(modified)"
            if registration.signature == signature { continue }
            registration.signature = signature
            registration.lastActivity = Date()
            registrations[id] = registration
            if let outcome = CodexRolloutReader.latestOutcome(at: registration.url, turnId: registration.turnId) {
                registrations.removeValue(forKey: id)
                onOutcome(id, outcome)
            }
        }
        stopTimerIfIdle()
    }
}
