import AgentStatusCore
import Darwin
import Foundation

final class SocketServer: @unchecked Sendable {
    private let socketPath: String
    private let handler: @Sendable (IPCRequest) async -> IPCResponse
    private let queue = DispatchQueue(label: "com.justadamoa.agent-status.socket", qos: .userInteractive)
    private var serverFD: Int32 = -1
    private var acceptSource: DispatchSourceRead?
    private var running = false
    private var boundDev: dev_t = 0
    private var boundIno: ino_t = 0

    init(
        socketPath: String = IPCConstants.socketPath,
        handler: @escaping @Sendable (IPCRequest) async -> IPCResponse
    ) {
        self.socketPath = socketPath
        self.handler = handler
    }

    func start() throws {
        // Ensure parent directory exists with user-only (0700) permissions when outside /tmp
        let parentURL = URL(fileURLWithPath: socketPath).deletingLastPathComponent()
        let parentPath = parentURL.path
        if parentPath != "/tmp" && parentPath != "/private/tmp" {
            try FileManager.default.createDirectory(
                at: parentURL,
                withIntermediateDirectories: true,
                attributes: [.posixPermissions: 0o700]
            )
            chmod(parentPath, 0o700)
        }

        // Remove stale socket file if present
        unlink(socketPath)

        let fd = Darwin.socket(AF_UNIX, SOCK_STREAM, 0)
        guard fd >= 0 else {
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(errno))
        }

        // Prevent SIGPIPE on writes to disconnected clients (inherited by accepted sockets on Darwin)
        UnixSocket.setNoSigPipe(fd)

        guard let bindRes = UnixSocket.withAddress(path: socketPath, { Darwin.bind(fd, $0, $1) }) else {
            Darwin.close(fd)
            throw NSError(
                domain: "SocketServer", code: 1, userInfo: [NSLocalizedDescriptionKey: "Socket path too long"])
        }
        guard bindRes == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        // Restrict socket permissions to current user
        chmod(socketPath, 0o600)

        guard Darwin.listen(fd, 32) == 0 else {
            let err = errno
            Darwin.close(fd)
            throw NSError(domain: NSPOSIXErrorDomain, code: Int(err))
        }

        // Non-blocking listening socket so kqueue/DispatchSource can drain all pending accepts
        let flags = fcntl(fd, F_GETFL, 0)
        if flags >= 0 {
            _ = fcntl(fd, F_SETFL, flags | O_NONBLOCK)
        }

        // Record bound socket inode so we can detect if the file is later deleted or replaced
        var st = stat()
        if lstat(socketPath, &st) == 0 {
            self.boundDev = st.st_dev
            self.boundIno = st.st_ino
        } else {
            self.boundDev = 0
            self.boundIno = 0
        }

        self.serverFD = fd
        self.running = true

        let source = DispatchSource.makeReadSource(fileDescriptor: fd, queue: queue)
        source.setEventHandler { [weak self] in
            self?.acceptPendingConnections(fd: fd)
        }
        source.setCancelHandler {
            Darwin.close(fd)
        }
        self.acceptSource = source
        source.resume()
    }

    /// Checks whether the listening socket is still active and bound to the expected path on disk.
    /// If the socket file was deleted (e.g., cache cleanup) or the server stopped, restarts it.
    /// Returns `true` if the server was restarted, `false` if it was already healthy.
    @discardableResult
    func ensureListening() throws -> Bool {
        if running, serverFD >= 0 {
            var st = stat()
            if lstat(socketPath, &st) == 0,
                (st.st_mode & S_IFMT) == S_IFSOCK,
                st.st_dev == boundDev,
                st.st_ino == boundIno
            {
                return false
            }
        }
        stop()
        try start()
        return true
    }

    func stop() {
        running = false
        boundDev = 0
        boundIno = 0
        if let source = acceptSource {
            acceptSource = nil
            serverFD = -1
            source.cancel()
        } else if serverFD >= 0 {
            Darwin.close(serverFD)
            serverFD = -1
        }
        unlink(socketPath)
    }

    private func acceptPendingConnections(fd: Int32) {
        while running && serverFD == fd {
            var clientAddr = sockaddr()
            var clientLen = socklen_t(MemoryLayout<sockaddr>.size)
            let clientFD = Darwin.accept(fd, &clientAddr, &clientLen)
            guard clientFD >= 0 else { break }

            // Accepted sockets on Darwin inherit O_NONBLOCK from the listener; restore blocking I/O
            // so SO_RCVTIMEO / SO_SNDTIMEO govern reads and writes.
            let clientFlags = fcntl(clientFD, F_GETFL, 0)
            if clientFlags >= 0 {
                _ = fcntl(clientFD, F_SETFL, clientFlags & ~O_NONBLOCK)
            }

            let handler = self.handler
            Task.detached(priority: .userInitiated) {
                await Self.handleClient(fd: clientFD, handler: handler)
            }
        }
    }

    private static func handleClient(
        fd: Int32,
        handler: @Sendable (IPCRequest) async -> IPCResponse
    ) async {
        defer { Darwin.close(fd) }
        UnixSocket.configure(fd, timeoutSeconds: 1)

        let line = (try? UnixSocket.readLine(fd, maxBytes: 65_536)) ?? Data()
        let response: IPCResponse
        if let request = try? UnixSocket.decode(IPCRequest.self, from: line) {
            response = await handler(request)
        } else {
            response = IPCResponse(ok: false, message: "Malformed JSON request")
        }
        if let outData = try? UnixSocket.encodeLine(response) {
            try? UnixSocket.writeAll(fd, outData)
        }
    }
}
