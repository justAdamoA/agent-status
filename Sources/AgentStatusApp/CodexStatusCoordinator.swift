import AgentStatusCore
import Foundation

/// Codex-only routing. All effects still use the existing StatusStore and IPC actions.
@MainActor
final class CodexStatusCoordinator {
    private struct Session {
        var state = CodexSessionState()
        var url: URL
        var project: String
        var focus: FocusTarget?
        var updatedAt: Date
        var latestEventTime = -Double.greatestFiniteMagnitude
    }
    private let store: StatusStore
    private let watchesTranscripts: Bool
    private let allowedTranscriptRoots: [String]
    private let now: () -> Date
    private var sessions: [String: Session] = [:]
    private var expiredTurns: [String: String] = [:]
    private var expiredSessionIds: [String] = []
    private lazy var watcher = CodexTranscriptWatcher { [weak self] id, outcome in
        Task { @MainActor [weak self] in self?.receive(outcome, sessionId: id) }
    }

    nonisolated static func defaultAllowedTranscriptRoots(
        env: [String: String] = ProcessInfo.processInfo.environment,
        homeDirectory: URL = FileManager.default.homeDirectoryForCurrentUser
    ) -> [URL] {
        var roots = [homeDirectory.appendingPathComponent(".codex", isDirectory: true)]
        if let codexHome = env["CODEX_HOME"].nonBlank {
            roots.append(URL(fileURLWithPath: codexHome, isDirectory: true))
        }
        return roots
    }

    init(
        store: StatusStore,
        watchesTranscripts: Bool = true,
        allowedTranscriptRoots: [URL] = CodexStatusCoordinator.defaultAllowedTranscriptRoots(),
        now: @escaping () -> Date = Date.init
    ) {
        self.store = store
        self.watchesTranscripts = watchesTranscripts
        self.allowedTranscriptRoots = allowedTranscriptRoots.map {
            $0.resolvingSymlinksInPath().standardizedFileURL.path
        }
        self.now = now
    }

    func handle(_ request: IPCRequest) -> IPCResponse {
        guard request.agent == "codex", let event = request.codexEvent else { return store.handle(request) }
        guard let id = request.conversationId.nonBlank, CodexHookProcessor.events.contains(event.name),
            event.agentId == nil, event.timestamp.isFinite
        else { return snapshot() }

        if sessions[id] == nil {
            if let retiredTurn = expiredTurns[id], event.name != "SessionStart",
                !(event.name == "UserPromptSubmit" && event.turnId != retiredTurn)
            {
                return snapshot()
            }
            guard let path = event.transcriptPath.nonBlank, let url = validatedTranscriptURL(forPath: path) else {
                return snapshot()
            }
            guard let metadata = CodexRolloutReader.metadata(at: url), metadata.sessionId == id,
                metadata.supportsHookIntegration
            else { return snapshot() }
            pruneSessions()
            guard sessions.count < 256 else { return snapshot() }
            let project = metadata.project ?? request.project ?? "codex"
            let state = CodexSessionState(retiredTurnId: expiredTurns.removeValue(forKey: id))
            expiredSessionIds.removeAll { $0 == id }
            sessions[id] = Session(state: state, url: url, project: project, focus: request.focus, updatedAt: now())
            // Mark ownership without dropping work already observed passively or lighting an idle session.
            let existing = store.workingSessions[id]
            _ = store.handle(
                IPCRequest(
                    action: existing?.agent == "codex" ? .workingStart : .workingStop,
                    agent: "codex", project: project, conversationId: id, focus: request.focus ?? existing?.focus
                ))
        }
        guard var session = sessions[id] else { return snapshot() }
        if event.timestamp >= session.latestEventTime {
            if let path = event.transcriptPath, path != session.url.path {
                guard let url = validatedTranscriptURL(forPath: path),
                    let metadata = CodexRolloutReader.metadata(at: url), metadata.sessionId == id,
                    metadata.supportsHookIntegration
                else { return snapshot() }
                session.url = url
                session.project = metadata.project ?? session.project
            }
            session.focus = request.focus ?? session.focus
            session.latestEventTime = event.timestamp
        }
        session.updatedAt = now()
        let effect = session.state.apply(event, detail: request.detail)
        sessions[id] = session
        apply(effect, sessionId: id, session: session)
        if session.state.isTerminal || session.state.isClosed {
            watcher.stop(sessionId: id)
        } else if watchesTranscripts, let turnId = session.state.turnId {
            watcher.watch(sessionId: id, turnId: turnId, url: session.url)
        }
        return snapshot()
    }

    private func validatedTranscriptURL(forPath path: String) -> URL? {
        let resolved = URL(fileURLWithPath: path).resolvingSymlinksInPath().standardizedFileURL
        guard resolved.pathExtension.lowercased() == "jsonl" else { return nil }
        let resolvedPath = resolved.path
        let insideAllowedRoot = allowedTranscriptRoots.contains { root in
            let prefix = root.hasSuffix("/") ? root : root + "/"
            return resolvedPath.hasPrefix(prefix)
        }
        guard insideAllowedRoot else { return nil }
        return resolved
    }

    func receive(_ outcome: CodexTurnOutcome, sessionId id: String) {
        guard var session = sessions[id] else { return }
        if !session.state.isTerminal, session.state.turnId == outcome.turnId { session.updatedAt = now() }
        let effect = session.state.apply(outcome)
        sessions[id] = session
        apply(effect, sessionId: id, session: session)
        // A delayed old outcome must not stop the watcher for a newer turn.
        if session.state.isTerminal { watcher.stop(sessionId: id) }
    }

    func stop() { watcher.stopAll() }

    private func apply(_ effect: CodexStateChange?, sessionId: String, session: Session) {
        guard let effect else { return }
        var request = IPCRequest(
            action: .ping, agent: "codex", project: session.project, conversationId: sessionId, focus: session.focus
        )
        switch effect {
        case .working:
            request.action = .workingStart
        case .light(let status, let detail):
            request.action = .set
            request.status = status
            request.detail = detail
        case .clear:
            request.action = .clear
        }
        _ = store.handle(request)
    }

    private func snapshot() -> IPCResponse { store.handle(IPCRequest(action: .status)) }

    private func pruneSessions() {
        let cutoff = now().addingTimeInterval(-3600)
        for id in Array(sessions.keys) {
            guard let session = sessions[id], session.updatedAt < cutoff else { continue }
            // Transcript activity can outlive the last hook during a long model/tool operation.
            if !session.state.isTerminal,
                let attributes = try? FileManager.default.attributesOfItem(atPath: session.url.path),
                let modified = attributes[.modificationDate] as? Date, modified >= cutoff
            {
                continue
            }
            sessions.removeValue(forKey: id)
            watcher.stop(sessionId: id)
            if !session.state.isTerminal { apply(.clear, sessionId: id, session: session) }
            // Retire the last turn without keeping its tools/questions or accepting late results as a new session.
            expiredTurns[id] = session.state.turnId ?? ""
            expiredSessionIds.append(id)
            if expiredSessionIds.count > 256 { expiredTurns.removeValue(forKey: expiredSessionIds.removeFirst()) }
        }
    }
}
