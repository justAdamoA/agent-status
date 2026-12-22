import Darwin
import Foundation

public enum IPCConstants {
    public static var socketPath: String {
        if let custom = ProcessInfo.processInfo.environment["AGENT_STATUS_SOCKET"], !custom.isEmpty {
            return custom
        }
        let privateDir = FileManager.default.homeDirectoryForCurrentUser
            .appendingPathComponent("Library/Caches/AgentStatus", isDirectory: true)
        let candidate = privateDir.appendingPathComponent("ipc.sock").path
        // Unix domain socket sun_path is capped at 104 bytes on macOS
        if candidate.utf8.count < 100 {
            return candidate
        }
        return "/tmp/agent-status-\(getuid()).sock"
    }
}

public enum IPCClientError: Error, LocalizedError {
    case socketCreationFailed(Int32)
    case pathTooLong
    case connectFailed(Int32)
    case writeFailed(Int32)
    case readFailed(Int32)
    case invalidResponse

    public var errorDescription: String? {
        switch self {
        case .socketCreationFailed(let err): return "socket() failed: \(String(cString: strerror(err)))"
        case .pathTooLong: return "Socket path exceeds sun_path limit"
        case .connectFailed(let err): return "Could not connect to AgentStatus app (\(String(cString: strerror(err))))"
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
