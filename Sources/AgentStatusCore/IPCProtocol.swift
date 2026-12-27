import Darwin
import Foundation

public enum IPCConstants {
    public static var socketPath: String {
        resolveSocketPath(
            env: ProcessInfo.processInfo.environment,
            homeDirectory: FileManager.default.homeDirectoryForCurrentUser,
            temporaryDirectory: FileManager.default.temporaryDirectory,
            uid: geteuid()
        )
    }

    /// Resolves the IPC socket path while respecting macOS's 104-byte `sun_path` cap and avoiding bare `/tmp` files.
    public static func resolveSocketPath(
        env: [String: String],
        homeDirectory: URL,
        temporaryDirectory: URL,
        uid: uid_t
    ) -> String {
        if let custom = env["AGENT_STATUS_SOCKET"], !custom.isEmpty {
            return custom
        }
        let cachesCandidate =
            homeDirectory
            .appendingPathComponent("Library/Caches/AgentStatus", isDirectory: true)
            .appendingPathComponent("ipc.sock").path
        // Unix domain socket sun_path is capped at 104 bytes on macOS
        if cachesCandidate.utf8.count < 100 {
            return cachesCandidate
        }
        let tempCandidate =
            temporaryDirectory
            .appendingPathComponent("agent-status-\(uid)", isDirectory: true)
            .appendingPathComponent("ipc.sock").path
        if tempCandidate.utf8.count < 100 {
            return tempCandidate
        }
        return "/tmp/agent-status-\(uid)/ipc.sock"
    }
}

public enum IPCClientError: Error, LocalizedError {
    case socketCreationFailed(Int32)
    case pathTooLong
    case connectFailed(Int32)
    case untrustedPeer
    case writeFailed(Int32)
    case readFailed(Int32)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let err): return "socket() failed: \(String(cString: strerror(err)))"
        case .pathTooLong: return "Socket path exceeds sun_path limit"
        case .connectFailed(let err): return "Could not connect to AgentStatus app (\(String(cString: strerror(err))))"
        case .untrustedPeer: return "Refused connection to AgentStatus socket owned by another user"
        case .writeFailed(let err): return "write() failed: \(String(cString: strerror(err)))"
        case .readFailed(let err): return "read() failed: \(String(cString: strerror(err)))"
        case .invalidResponse: return "Invalid response from AgentStatus app"
        }
    }
}

public struct IPCClient: Sendable {
    public let socketPath: String
    public let timeoutSeconds: Int

    public init(socketPath: String = IPCConstants.socketPath, timeoutSeconds: Int = 1) {
        self.socketPath = socketPath
        self.timeoutSeconds = timeoutSeconds
    }

    public func send(_ request: IPCRequest) throws -> IPCResponse {
        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw IPCClientError.socketCreationFailed(errno)
        }
        defer { Darwin.close(fd) }
        UnixSocket.configure(fd, timeoutSeconds: timeoutSeconds)

        guard let connectResult = UnixSocket.withAddress(path: socketPath, { Darwin.connect(fd, $0, $1) }) else {
            throw IPCClientError.pathTooLong
        }
        guard connectResult == 0 else {
            throw IPCClientError.connectFailed(errno)
        }
        guard UnixSocket.isSameEffectiveUser(fd) else {
            throw IPCClientError.untrustedPeer
        }

        do {
            try UnixSocket.writeAll(fd, try UnixSocket.encodeLine(request))
        } catch let error as POSIXError {
            throw IPCClientError.writeFailed(error.code.rawValue)
        }
        let responseData: Data
        do {
            responseData = try UnixSocket.readLine(fd)
        } catch let error as POSIXError {
            throw IPCClientError.readFailed(error.code.rawValue)
        }
        guard let response = try? UnixSocket.decode(IPCResponse.self, from: responseData) else {
            throw IPCClientError.invalidResponse
        }
        return response
    }
}
