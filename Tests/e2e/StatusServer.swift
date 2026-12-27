import AgentStatusCore
import Darwin
import Foundation

/// Test-only host for the same Codex routing used by AppDelegate, without windows or audio.
@main
struct E2EStatusServer {
    @MainActor
    static func main() async {
        guard CommandLine.arguments.count == 3 else {
            fputs("Usage: agent-status-e2e-server SOCKET LOG\n", stderr)
            exit(2)
        }
        let suite = "com.justadamoa.agent-status.e2e.\(UUID().uuidString)"
        let defaults = UserDefaults(suiteName: suite)!
        defer { defaults.removePersistentDomain(forName: suite) }
        do {
            let log = try EventLog(path: CommandLine.arguments[2])
            let store = StatusStore(defaults: defaults)
            let workDir = URL(fileURLWithPath: CommandLine.arguments[1]).deletingLastPathComponent()
            let coordinator = CodexStatusCoordinator(
                store: store,
                allowedTranscriptRoots: [workDir] + CodexStatusCoordinator.defaultAllowedTranscriptRoots()
            )
            defer { coordinator.stop() }
            store.onEventAdded = { event in
                log.write(Record(type: "event_added", event: event))
            }
            let server = SocketServer(socketPath: CommandLine.arguments[1]) { request in
                await MainActor.run {
                    let response = coordinator.handle(request)
                    if request.action != .status {
                        log.write(Record(type: "request", request: request, response: response))
                    }
                    return response
                }
            }
            try server.start()
            defer { server.stop() }
            var sources: [DispatchSourceSignal] = []
            var stopping = false
            await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
                for number in [SIGINT, SIGTERM] {
                    signal(number, SIG_IGN)
                    let source = DispatchSource.makeSignalSource(signal: number, queue: .main)
                    source.setEventHandler {
                        guard !stopping else { return }
                        stopping = true
                        continuation.resume()
                    }
                    sources.append(source)
                    source.resume()
                }
            }
            for source in sources { source.cancel() }
        } catch {
            fputs("E2E status server: \(error)\n", stderr)
            exit(1)
        }
    }
}

private struct Record: Encodable {
    var type: String
    var ts = Date().timeIntervalSince1970
    var request: IPCRequest?
    var response: IPCResponse?
    var event: StatusEvent?
}

@MainActor
private final class EventLog {
    private let handle: FileHandle
    private let encoder = JSONEncoder()

    init(path: String) throws {
        guard FileManager.default.createFile(atPath: path, contents: nil, attributes: [.posixPermissions: 0o600]) else {
            throw CocoaError(.fileWriteUnknown)
        }
        handle = try FileHandle(forWritingTo: URL(fileURLWithPath: path))
        encoder.dateEncodingStrategy = .iso8601
    }

    deinit { try? handle.close() }

    func write(_ record: Record) {
        do {
            var data = try encoder.encode(record)
            data.append(0x0A)
            try handle.write(contentsOf: data)
        } catch {
            fputs("E2E event log: \(error)\n", stderr)
            exit(1)
        }
    }
}
