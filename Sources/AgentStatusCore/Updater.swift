import Foundation

public enum AgentStatusVersion {
    public static var defaultAppBundlePath: String {
        let home = ProcessInfo.processInfo.environment["HOME"] ?? NSHomeDirectory()
        return (home as NSString).appendingPathComponent("Applications/AgentStatus.app")
    }

    public static func current(
        bundle: Bundle = .main,
        appBundlePath: String = defaultAppBundlePath,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String {
        if let override = environment["AGENT_STATUS_CURRENT_VERSION"].nonBlank {
            return override
        }
        if let embedded = (bundle.object(forInfoDictionaryKey: "CFBundleShortVersionString") as? String).nonBlank {
            return embedded
        }
        let plistPath = (appBundlePath as NSString).appendingPathComponent("Contents/Info.plist")
        return (NSDictionary(contentsOfFile: plistPath)?["CFBundleShortVersionString"] as? String).nonBlank ?? "dev"
    }

    /// Strips a leading `v` / `V` when followed by a digit (e.g. `v0.4.0` -> `0.4.0`).
    public static func normalize(_ raw: String) -> String {
        let trimmed = raw.trimmingCharacters(in: .whitespacesAndNewlines)
        if trimmed.count >= 2,
            let first = trimmed.first, first == "v" || first == "V",
            let second = trimmed.dropFirst().first, second.isNumber
        {
            return String(trimmed.dropFirst())
        }
        return trimmed
    }

    /// Parses simple numeric semver strings (`1.2` or `1.2.3`) into `[major, minor, patch]`.
    /// Returns `nil` for branch names (`main`, `dev`) or pre-release suffixes.
    public static func parseSemver(_ raw: String) -> [Int]? {
        let normalized = normalize(raw)
        let parts = normalized.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count == 2 || parts.count == 3 else { return nil }
        var nums: [Int] = []
        for part in parts {
            guard !part.isEmpty, part.allSatisfy(\.isNumber), let value = Int(part), value >= 0 else {
                return nil
            }
            nums.append(value)
        }
        if nums.count == 2 {
            nums.append(0)
        }
        return nums
    }

    public static func compare(_ lhs: String, _ rhs: String) -> ComparisonResult? {
        guard let a = parseSemver(lhs), let b = parseSemver(rhs) else { return nil }
        if a == b { return .orderedSame }
        return a.lexicographicallyPrecedes(b) ? .orderedAscending : .orderedDescending
    }

    /// Returns `true` when both versions are semver and `current >= target`.
    /// Non-semver targets (e.g. `main`) or `dev` builds are treated as not up to date.
    public static func isUpToDate(current: String, target: String) -> Bool {
        guard let cmp = compare(current, target) else { return false }
        return cmp != .orderedAscending
    }

    /// Human-friendly display label (`v0.4.0` for semver, raw string for branches like `main`).
    public static func display(_ raw: String) -> String {
        let normalized = normalize(raw)
        return parseSemver(normalized) != nil ? "v\(normalized)" : normalized
    }
}

public enum UpdaterError: Error, LocalizedError, Equatable {
    case commandFailed(String)
    case missingInstallScript
    case missingUninstallSupport(String)

    public var errorDescription: String? {
        switch self {
        case .commandFailed(let message):
            return message
        case .missingInstallScript:
            return "Downloaded archive is missing scripts/install.sh."
        case .missingUninstallSupport(let appBundlePath):
            return
                "Could not find bundled uninstall scripts inside \(appBundlePath). "
                + "If you already deleted AgentStatus.app, remove ~/.local/bin/agent-status and any agent hooks manually (or run ./scripts/uninstall.sh from a git clone)."
        }
    }
}

public enum AgentStatusUpdater {
    public static let defaultRepo = "justadamoa/agent-status"

    /// Returns `true` when the running CLI binary lives inside a Homebrew Cellar (`.../Cellar/agent-status/...`).
    public static func isHomebrewManaged(
        executablePath: String = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        homebrewAppBundlePath(executablePath: executablePath, environment: environment) != nil
    }

    /// Resolves the sibling `AgentStatus.app` inside a Homebrew Cellar when running from a Homebrew install.
    public static func homebrewAppBundlePath(
        executablePath: String = Bundle.main.executablePath ?? ProcessInfo.processInfo.arguments.first ?? "",
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> String? {
        let rawPath = environment["AGENT_STATUS_EXECUTABLE_PATH"].nonBlank ?? executablePath
        guard !rawPath.isEmpty else { return nil }
        let resolved = URL(fileURLWithPath: rawPath).resolvingSymlinksInPath().standardizedFileURL
        guard resolved.path.contains("/Cellar/agent-status/") else { return nil }
        return
            resolved
            .deletingLastPathComponent()
            .deletingLastPathComponent()
            .appendingPathComponent("AgentStatus.app").path
    }

    public static func extractTag(fromReleaseRedirectURL url: String) -> String? {
        let marker = "/releases/tag/"
        guard let range = url.range(of: marker) else { return nil }
        var tag = String(url[range.upperBound...])
            .trimmingCharacters(in: .whitespacesAndNewlines)
        if let queryIndex = tag.firstIndex(where: { $0 == "?" || $0 == "#" }) {
            tag = String(tag[..<queryIndex])
        }
        while tag.hasSuffix("/") {
            tag.removeLast()
        }
        return tag.isEmpty ? nil : tag
    }

    public static func tarballURL(repo: String = defaultRepo, ref: String) -> String {
        "https://github.com/\(repo)/archive/\(ref).tar.gz"
    }

    public static func buildVersion(forRef ref: String) -> String {
        if AgentStatusVersion.parseSemver(ref) != nil {
            return AgentStatusVersion.normalize(ref)
        }
        return ref.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    /// Resolves the latest GitHub Release tag without hitting the rate-limited REST API.
    /// Falls back to `"main"` if the repository has no published releases yet.
    public static func resolveLatestRef(repo: String = defaultRepo) throws -> String {
        let url = "https://github.com/\(repo)/releases/latest"
        let (status, stdout, stderr) = try runCapture(
            executable: "/usr/bin/curl",
            arguments: ["-fsSL", "-o", "/dev/null", "-w", "%{url_effective}", url]
        )
        guard status == 0 else {
            throw failure("check latest release", context: " from \(url)", stderr: stderr)
        }
        return extractTag(fromReleaseRedirectURL: stdout) ?? "main"
    }

    public static func downloadAndInstall(
        repo: String = defaultRepo,
        ref: String,
        tarballURLOverride: String? = nil,
        installArgs: [String] = []
    ) throws -> Int32 {
        let fm = FileManager.default
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("agent-status-update-\(UUID().uuidString)")
        let srcDir = tempRoot.appendingPathComponent("src")
        let tarballPath = tempRoot.appendingPathComponent("source.tar.gz")

        try fm.createDirectory(at: srcDir, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }

        let downloadURL = tarballURLOverride ?? tarballURL(repo: repo, ref: ref)
        let (dlStatus, _, dlStderr) = try runCapture(
            executable: "/usr/bin/curl",
            arguments: ["-fsSL", "-o", tarballPath.path, downloadURL]
        )
        guard dlStatus == 0 else {
            throw failure("download \(downloadURL)", stderr: dlStderr)
        }

        let (tarStatus, _, tarStderr) = try runCapture(
            executable: "/usr/bin/tar",
            arguments: ["-xzf", tarballPath.path, "-C", srcDir.path, "--strip-components=1"]
        )
        guard tarStatus == 0 else {
            throw failure("extract archive", stderr: tarStderr)
        }

        let installScript = srcDir.appendingPathComponent("scripts/install.sh")
        guard fm.fileExists(atPath: installScript.path) else {
            throw UpdaterError.missingInstallScript
        }

        var env = ProcessInfo.processInfo.environment
        env["AGENT_STATUS_VERSION"] = buildVersion(forRef: ref)

        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [installScript.path] + installArgs
        process.environment = env
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    public static func uninstall(
        appBundlePath: String = AgentStatusVersion.defaultAppBundlePath,
        arguments: [String] = []
    ) throws -> Int32 {
        let fm = FileManager.default
        let supportSource = URL(fileURLWithPath: appBundlePath)
            .appendingPathComponent("Contents/Resources/support")
        let sourceScript = supportSource.appendingPathComponent("scripts/uninstall.sh")
        guard fm.fileExists(atPath: sourceScript.path) else {
            throw UpdaterError.missingUninstallSupport(appBundlePath)
        }

        // Copy to a temp directory so uninstall.sh can safely delete AgentStatus.app without removing itself mid-run.
        let tempRoot = fm.temporaryDirectory.appendingPathComponent("agent-status-uninstall-\(UUID().uuidString)")
        let tempSupport = tempRoot.appendingPathComponent("support")
        try fm.createDirectory(at: tempRoot, withIntermediateDirectories: true)
        defer { try? fm.removeItem(at: tempRoot) }
        try fm.copyItem(at: supportSource, to: tempSupport)

        let tempScript = tempSupport.appendingPathComponent("scripts/uninstall.sh")
        let process = Process()
        process.executableURL = URL(fileURLWithPath: "/bin/bash")
        process.arguments = [tempScript.path] + arguments
        process.environment = ProcessInfo.processInfo.environment
        try process.run()
        process.waitUntilExit()
        return process.terminationStatus
    }

    /// `Failed to <action>: <stderr>`, or `Failed to <action><context>.` when stderr is blank.
    private static func failure(_ action: String, context: String = "", stderr: String) -> UpdaterError {
        guard let detail = Optional(stderr).nonBlank else { return .commandFailed("Failed to \(action)\(context).") }
        return .commandFailed("Failed to \(action): \(detail)")
    }

    private static func runCapture(executable: String, arguments: [String]) throws -> (Int32, String, String) {
        let process = Process()
        process.executableURL = URL(fileURLWithPath: executable)
        process.arguments = arguments

        let outPipe = Pipe()
        let errPipe = Pipe()
        process.standardOutput = outPipe
        process.standardError = errPipe

        try process.run()
        let outData = outPipe.fileHandleForReading.readDataToEndOfFile()
        let errData = errPipe.fileHandleForReading.readDataToEndOfFile()
        process.waitUntilExit()

        let stdout = String(data: outData, encoding: .utf8) ?? ""
        let stderr = String(data: errData, encoding: .utf8) ?? ""
        return (process.terminationStatus, stdout, stderr)
    }
}
