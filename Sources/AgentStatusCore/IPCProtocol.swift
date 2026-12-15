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

        var noSigPipe: Int32 = 1
        _ = withUnsafePointer(to: &noSigPipe) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, ptr, socklen_t(MemoryLayout<Int32>.size))
        }

        var tv = timeval(tv_sec: timeoutSeconds, tv_usec: 0)
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }
        _ = withUnsafePointer(to: &tv) { ptr in
            setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, ptr, socklen_t(MemoryLayout<timeval>.size))
        }

        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let pathBytes = Array(socketPath.utf8)
        let maxLen = MemoryLayout.size(ofValue: addr.sun_path)
        guard pathBytes.count < maxLen else {
            throw IPCClientError.pathTooLong
        }
        withUnsafeMutablePointer(to: &addr.sun_path) { ptr in
            ptr.withMemoryRebound(to: UInt8.self, capacity: maxLen) { dest in
                for i in 0..<pathBytes.count {
                    dest[i] = pathBytes[i]
                }
                dest[pathBytes.count] = 0
            }
        }

        let addrLen = socklen_t(MemoryLayout<sockaddr_un>.size)
        let connectResult = withUnsafePointer(to: &addr) { ptr in
            ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) { sockPtr in
                Darwin.connect(fd, sockPtr, addrLen)
            }
        }
        guard connectResult == 0 else {
            throw IPCClientError.connectFailed(errno)
        }

        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var payload = try encoder.encode(request)
        payload.append(0x0A) // newline delimiter

        try payload.withUnsafeBytes { rawBuf in
            guard let base = rawBuf.baseAddress else { return }
            var totalWritten = 0
            while totalWritten < rawBuf.count {
                let n = Darwin.write(fd, base.advanced(by: totalWritten), rawBuf.count - totalWritten)
                if n < 0 {
                    throw IPCClientError.writeFailed(errno)
                }
                totalWritten += n
            }
        }

        var responseData = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while true {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0 {
                throw IPCClientError.readFailed(errno)
            }
            if n == 0 {
                break
            }
            responseData.append(contentsOf: buffer[0..<n])
            if responseData.contains(0x0A) {
                break
            }
        }

        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        guard
            let trimmed = String(data: responseData, encoding: .utf8)?
                .trimmingCharacters(in: .whitespacesAndNewlines),
            let cleanData = trimmed.data(using: .utf8),
            let response = try? decoder.decode(IPCResponse.self, from: cleanData)
        else {
            throw IPCClientError.invalidResponse
        }
        return response
    }
}
