import Darwin
import Foundation

/// Blocking POSIX `AF_UNIX` helpers shared by `IPCClient` and the app's `SocketServer`.
/// The wire format is one ISO-8601 JSON value per line.
public enum UnixSocket {
    /// Calls `body` with a filled `sockaddr_un` for `path`, or returns nil if the path exceeds `sun_path`.
    public static func withAddress<R>(
        path: String, _ body: (UnsafePointer<sockaddr>, socklen_t) throws -> R
    ) rethrows -> R? {
        var addr = sockaddr_un()
        addr.sun_family = sa_family_t(AF_UNIX)
        let capacity = MemoryLayout.size(ofValue: addr.sun_path)
        guard path.utf8.count < capacity else { return nil }
        withUnsafeMutableBytes(of: &addr.sun_path) { raw in
            _ = strlcpy(raw.baseAddress!.assumingMemoryBound(to: CChar.self), path, capacity)
        }
        return try withUnsafePointer(to: &addr) { ptr in
            try ptr.withMemoryRebound(to: sockaddr.self, capacity: 1) {
                try body($0, socklen_t(MemoryLayout<sockaddr_un>.size))
            }
        }
    }

    /// Returns `true` only when the connected `AF_UNIX` peer runs as the same effective user as this process.
    public static func isSameEffectiveUser(_ fd: Int32) -> Bool {
        guard fd >= 0 else { return false }
        var peerUID: uid_t = 0
        var peerGID: gid_t = 0
        guard getpeereid(fd, &peerUID, &peerGID) == 0 else { return false }
        return peerUID == geteuid()
    }

    /// Prevents SIGPIPE on writes to a disconnected peer (inherited by accepted sockets on Darwin).
    public static func setNoSigPipe(_ fd: Int32) {
        var on: Int32 = 1
        setsockopt(fd, SOL_SOCKET, SO_NOSIGPIPE, &on, socklen_t(MemoryLayout<Int32>.size))
    }

    /// Disables SIGPIPE and bounds every blocking read and write by `seconds`.
    public static func configure(_ fd: Int32, timeoutSeconds seconds: Int) {
        setNoSigPipe(fd)
        var tv = timeval(tv_sec: seconds, tv_usec: 0)
        let size = socklen_t(MemoryLayout<timeval>.size)
        setsockopt(fd, SOL_SOCKET, SO_RCVTIMEO, &tv, size)
        setsockopt(fd, SOL_SOCKET, SO_SNDTIMEO, &tv, size)
    }

    /// Writes all of `data`, throwing the `errno` of the first failed write.
    public static func writeAll(_ fd: Int32, _ data: Data) throws {
        try data.withUnsafeBytes { raw in
            guard let base = raw.baseAddress else { return }
            var written = 0
            while written < raw.count {
                let n = Darwin.write(fd, base.advanced(by: written), raw.count - written)
                guard n > 0 else { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
                written += n
            }
        }
    }

    /// Reads until the first newline, EOF, a read error/timeout, or about `maxBytes`, and returns the bytes before
    /// the newline. Throws only when the read fails before any byte arrived.
    public static func readLine(_ fd: Int32, maxBytes: Int = .max) throws -> Data {
        var data = Data()
        var buffer = [UInt8](repeating: 0, count: 4096)
        while data.count < maxBytes {
            let n = Darwin.read(fd, &buffer, buffer.count)
            if n < 0, data.isEmpty { throw POSIXError(POSIXErrorCode(rawValue: errno) ?? .EIO) }
            if n <= 0 { break }
            data.append(contentsOf: buffer[0..<n])
            if let newline = data.firstIndex(of: 0x0A) { return data[..<newline] }
        }
        return data
    }

    /// Encodes `value` as one newline-terminated ISO-8601 JSON line.
    public static func encodeLine<T: Encodable>(_ value: T) throws -> Data {
        let encoder = JSONEncoder()
        encoder.dateEncodingStrategy = .iso8601
        var data = try encoder.encode(value)
        data.append(0x0A)
        return data
    }

    public static func decode<T: Decodable>(_ type: T.Type, from data: Data) throws -> T {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        return try decoder.decode(type, from: data)
    }
}
