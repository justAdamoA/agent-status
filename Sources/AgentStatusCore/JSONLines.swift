import Darwin
import Foundation

public enum JSONLines {
    /// Opens `url` non-blockingly and verifies via `fstat` that it is a regular file (rejecting FIFOs, devices,
    /// sockets, and directories without ever blocking on `open`).
    public static func openRegularFile(at url: URL) -> FileHandle? {
        guard url.isFileURL else { return nil }
        let fd = Darwin.open(url.path, O_RDONLY | O_NONBLOCK | O_CLOEXEC)
        guard fd >= 0 else { return nil }
        var st = stat()
        guard fstat(fd, &st) == 0, (st.st_mode & S_IFMT) == S_IFREG else {
            Darwin.close(fd)
            return nil
        }
        return FileHandle(fileDescriptor: fd, closeOnDealloc: true)
    }

    /// Parses the JSON-object lines in the last `limit` bytes of a JSONL file. A line cut by the window start is
    /// skipped. The final line counts only once newline-terminated unless `includeUnterminated` is set; a partial
    /// final line (including a partial UTF-8 code point) cannot affect earlier records.
    public static func tailRecords(at url: URL, limit: Int, includeUnterminated: Bool = false) -> [[String: Any]] {
        guard limit > 0, let handle = openRegularFile(at: url) else { return [] }
        defer { try? handle.close() }
        guard let size = try? handle.seekToEnd(), size > 0 else { return [] }
        let offset = size > UInt64(limit) ? size - UInt64(limit) : 0
        do {
            var startsAtBoundary = offset == 0
            if offset > 0 {
                try handle.seek(toOffset: offset - 1)
                startsAtBoundary = (try handle.read(upToCount: 1))?.first == 0x0A
            }
            try handle.seek(toOffset: offset)
            guard var bytes = try handle.read(upToCount: limit), !bytes.isEmpty else { return [] }
            if !startsAtBoundary {
                guard let firstNewline = bytes.firstIndex(of: 0x0A) else { return [] }
                bytes = Data(bytes[bytes.index(after: firstNewline)...])
            }
            if !includeUnterminated {
                guard let lastNewline = bytes.lastIndex(of: 0x0A) else { return [] }
                bytes = Data(bytes[..<lastNewline])
            }
            return bytes.split(separator: 0x0A).compactMap { object(from: Data($0)) }
        } catch {
            return []
        }
    }

    static func object(from data: Data) -> [String: Any]? {
        try? JSONSerialization.jsonObject(with: data) as? [String: Any]
    }
}
