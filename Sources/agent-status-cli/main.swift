import AgentStatusCore
import Foundation

func printUsage() {
    let text = """
        agent-status — Control the AgentStatus macOS traffic-light indicator

        Usage:
          agent-status set <done|failed|question|approval> [--agent NAME] [--project NAME] [--session TEXT] [--detail TEXT] [--conversation-id ID]
          agent-status working <start|stop> [--agent NAME] [--project NAME] [--id ID]
          agent-status clear [done|failed|question|approval|all] [--conversation-id ID]
          agent-status status [--json]
          agent-status ping
          agent-status update [--check] [--force] [--ref TAG|BRANCH] [--no-hooks] [--no-launch]
          agent-status uninstall [--purge-prefs] [--hooks-only] [--agy|--codex|--pi|--opencode|--claude|--copilot]
          agent-status version
          agent-status hook <agy|codex|claude>  Read hook JSON from stdin and update lights
          agent-status hook copilot <event>     Same for GitHub Copilot CLI (event name given as argument)
        """
    print(text)
}

func parseFlags(_ args: ArraySlice<String>) -> (positional: [String], flags: [String: String]) {
    var positional: [String] = []
    var flags: [String: String] = [:]
    var i = args.startIndex
    while i < args.endIndex {
        let arg = args[i]
        if arg.hasPrefix("--") {
            let key = String(arg.dropFirst(2))
            let next = args.index(after: i)
            if next < args.endIndex && !args[next].hasPrefix("--") {
                flags[key] = args[next]
                i = args.index(after: next)
            } else {
                flags[key] = "true"
                i = next
            }
        } else {
            positional.append(arg)
            i = args.index(after: i)
        }
    }
    return (positional, flags)
}

/// Sends `request` to the app, printing the error to stderr and returning nil when the app is unreachable.
func send(_ request: IPCRequest) -> IPCResponse? {
    do {
        return try IPCClient().send(request)
    } catch {
        fputs("\(error.localizedDescription)\n", stderr)
        return nil
    }
}

func run() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else {
        printUsage()
        return 0
    }

    let rest = args.dropFirst()
    let (positional, flags) = parseFlags(rest)

    switch cmd {
    case "-h", "--help", "help":
        printUsage()
        return 0

    case "-v", "--version", "version":
        print("agent-status \(AgentStatusVersion.display(AgentStatusVersion.current()))")
        return 0

    case "update":
        return runUpdate(positional: positional, flags: flags)

    case "uninstall":
        return runUninstall(positional: positional, flags: flags)

    case "ping":
        guard let res = send(IPCRequest(action: .ping)) else { return 1 }
        print(res.ok ? "ok" : "error: \(res.message ?? "unknown")")
        return res.ok ? 0 : 1

    case "status":
        guard let res = send(IPCRequest(action: .status)) else { return 1 }
        if flags["json"] != nil {
            let encoder = JSONEncoder()
            encoder.outputFormatting = [.prettyPrinted, .sortedKeys]
            encoder.dateEncodingStrategy = .iso8601
            if let data = try? encoder.encode(res), let str = String(data: data, encoding: .utf8) {
                print(str)
            }
        } else {
            let active = res.active ?? [:]
            let working = res.working ?? []
            if active.isEmpty && working.isEmpty {
                print("All lights clear")
            } else {
                if !working.isEmpty {
                    let summary = working.map { "\($0.agent)·\($0.project)" }.joined(separator: ", ")
                    print("🟠 Working: \(summary)")
                }
                for status in LightStatus.allCases {
                    if let list = active[status.rawValue], !list.isEmpty {
                        let summary = list.map { "\($0.agent)·\($0.project)" }.joined(separator: ", ")
                        print("\(status.emoji) \(status.label): \(summary)")
                    }
                }
            }
        }
        return 0

    case "set":
        guard let rawStatus = positional.first,
            let status = LightStatus(rawValue: rawStatus.lowercased())
        else {
            fputs("Expected status: done | failed | question | approval\n", stderr)
            return 2
        }
        let cwd = FileManager.default.currentDirectoryPath
        let defaultProject = URL(fileURLWithPath: cwd).lastPathComponent
        let req = IPCRequest(
            action: .set,
            status: status,
            agent: flags["agent"] ?? "cli",
            project: flags["project"] ?? defaultProject,
            subtitle: flags["session"] ?? flags["subtitle"],
            detail: flags["detail"],
            conversationId: flags["conversation-id"],
            focus: FocusTarget.fromEnvironment()
        )
        return send(req)?.ok == true ? 0 : 1

    case "working":
        guard let sub = positional.first?.lowercased(), sub == "start" || sub == "stop" else {
            fputs("Expected: agent-status working <start|stop> [--agent NAME] [--project NAME] [--id ID]\n", stderr)
            return 2
        }
        let cwd = FileManager.default.currentDirectoryPath
        let defaultProject = URL(fileURLWithPath: cwd).lastPathComponent
        let agent = flags["agent"] ?? "cli"
        let project = flags["project"] ?? defaultProject
        let sessionId = flags["id"] ?? flags["conversation-id"] ?? (flags["all"] != nil ? nil : "\(agent):\(project)")
        let req = IPCRequest(
            action: sub == "start" ? .workingStart : .workingStop,
            agent: agent,
            project: project,
            conversationId: sessionId,
            focus: sub == "start" ? FocusTarget.fromEnvironment() : nil
        )
        return send(req)?.ok == true ? 0 : 1

    case "clear":
        var status: LightStatus? = nil
        if let raw = positional.first, raw.lowercased() != "all" {
            guard let parsed = LightStatus(rawValue: raw.lowercased()) else {
                fputs("Expected status: done | failed | question | approval | all\n", stderr)
                return 2
            }
            status = parsed
        }
        let req = IPCRequest(
            action: .clear,
            status: status,
            conversationId: flags["conversation-id"]
        )
        return send(req)?.ok == true ? 0 : 1

    case "hook":
        let provider = positional.first?.lowercased() ?? "agy"
        let stdinData = FileHandle.standardInput.readDataToEndOfFile()
        let request: IPCRequest?
        switch provider {
        case "agy":
            request = AgyHookProcessor.process(payloadData: stdinData)
        case "codex":
            request = CodexHookProcessor.process(payloadData: stdinData)
        case "claude":
            request = ClaudeHookProcessor.process(payloadData: stdinData)
        case "copilot":
            request =
                positional.count > 1
                ? CopilotHookProcessor.process(event: positional[1], payloadData: stdinData) : nil
        default:
            fputs("Unsupported hook provider: \(provider)\n", stderr)
            print("{}")
            return 0
        }
        if let request {
            // Never fail or block the agent if the macOS app isn't running
            _ = try? IPCClient(timeoutSeconds: 1).send(request)
        }
        // Always output valid empty JSON per hook contract
        print("{}")
        return 0

    default:
        fputs("Unknown command: \(cmd)\n", stderr)
        printUsage()
        return 2
    }
}

func runUpdate(positional: [String], flags: [String: String]) -> Int32 {
    if flags["help"] != nil {
        print(
            """
            Usage: agent-status update [options]

            Checks for a newer GitHub Release of AgentStatus, downloads it, and runs the installer.

            Options:
              --check              Check if an update is available without installing
              --force              Reinstall even if already on the latest version
              --ref <tag|branch>   Install a specific release tag or branch (e.g. v0.5.0 or main)
              --version <tag>      Alias for --ref
              --no-hooks           Skip agent hook installation
              --all-hooks          Install hooks for all supported agents
              --no-launch          Skip relaunching AgentStatus.app
              --agy, --codex, --pi, --opencode, --claude, --copilot
                                   Install hooks only for the specified agent(s)
            """)
        return 0
    }

    let knownUpdaterFlags: Set<String> = ["check", "force", "ref", "version", "repo", "help"]
    let forwardableFlags: [String] = [
        "agy", "codex", "pi", "opencode", "claude", "copilot", "all-hooks", "no-hooks", "no-launch",
    ]
    let allowedFlags = knownUpdaterFlags.union(forwardableFlags)

    if let extra = positional.first {
        fputs("Unexpected argument: \(extra)\n", stderr)
        return 2
    }
    for key in flags.keys.sorted() where !allowedFlags.contains(key) {
        fputs("Unknown option for update: --\(key)\n", stderr)
        return 2
    }

    let env = ProcessInfo.processInfo.environment
    let repo = flags["repo"] ?? env["AGENT_STATUS_REPO"] ?? AgentStatusUpdater.defaultRepo
    let checkOnly = flags["check"] != nil
    let force = flags["force"] != nil
    let isHomebrew = AgentStatusUpdater.isHomebrewManaged()

    if isHomebrew && !checkOnly {
        print("AgentStatus was installed via Homebrew.")
        print("Upgrade with: brew upgrade agent-status")
        return 1
    }

    let explicitRef = flags["ref"] ?? flags["version"] ?? env["AGENT_STATUS_REF"]
    let tarballOverride = env["AGENT_STATUS_TARBALL_URL"]
    let current = AgentStatusVersion.current()

    let targetRef: String
    if let explicitRef, !explicitRef.isEmpty, explicitRef != "true" {
        targetRef = explicitRef
    } else {
        do {
            targetRef = try AgentStatusUpdater.resolveLatestRef(repo: repo)
        } catch {
            fputs("Error: \(error.localizedDescription)\n", stderr)
            return 1
        }
    }

    let upToDate = AgentStatusVersion.isUpToDate(current: current, target: targetRef)
    let currentLabel = AgentStatusVersion.display(current)
    let targetLabel = AgentStatusVersion.display(targetRef)

    if checkOnly {
        if upToDate {
            print("AgentStatus \(currentLabel) is up to date.")
        } else {
            print("Update available: \(currentLabel) -> \(targetLabel)")
            print(
                isHomebrew
                    ? "Run 'brew upgrade agent-status' to install."
                    : "Run 'agent-status update' to install."
            )
        }
        return 0
    }

    if upToDate && !force {
        print("AgentStatus \(currentLabel) is already up to date.")
        return 0
    }

    print("Updating AgentStatus (\(currentLabel) -> \(targetLabel))...")

    let installArgs = forwardableFlags.compactMap { flags[$0] != nil ? "--\($0)" : nil }
    do {
        return try AgentStatusUpdater.downloadAndInstall(
            repo: repo,
            ref: targetRef,
            tarballURLOverride: tarballOverride,
            installArgs: installArgs
        )
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

func runUninstall(positional: [String], flags: [String: String]) -> Int32 {
    if flags["help"] != nil {
        print(
            """
            Usage: agent-status uninstall [options]

            Stops AgentStatus and removes the app, CLI, LaunchAgent, and all managed agent hooks/extensions.
            Pass --hooks-only or specific agent flags to remove hooks while keeping the app and CLI installed.

            Options:
              --purge-prefs  Also delete saved preferences (position, format, size, audio settings)
              --hooks-only   Remove all AgentStatus hooks/extensions, keeping the app and CLI
              --agy          Remove only Antigravity (agy) hooks
              --codex        Remove only OpenAI Codex CLI hooks
              --pi           Remove only the Pi extension
              --opencode     Remove only the OpenCode plugin
              --claude       Remove only Claude Code hooks
              --copilot      Remove only GitHub Copilot CLI hooks
            """)
        return 0
    }

    let forwardableFlags: [String] = [
        "purge-prefs", "hooks-only", "agy", "codex", "pi", "opencode", "claude", "copilot",
    ]
    let allowedFlags = Set(forwardableFlags).union(["help"])

    if let extra = positional.first {
        fputs("Unexpected argument: \(extra)\n", stderr)
        return 2
    }
    for key in flags.keys.sorted() where !allowedFlags.contains(key) {
        fputs("Unknown option for uninstall: --\(key)\n", stderr)
        return 2
    }

    let env = ProcessInfo.processInfo.environment
    let isHomebrew = AgentStatusUpdater.isHomebrewManaged()
    let hookOnlyFlags = ["hooks-only", "agy", "codex", "pi", "opencode", "claude", "copilot"]
    let removesApp = !hookOnlyFlags.contains { flags[$0] != nil }
    if isHomebrew && removesApp {
        print("AgentStatus was installed via Homebrew.")
        print("To remove hooks first: agent-status uninstall --hooks-only")
        print("To uninstall the app and CLI: brew uninstall agent-status")
        return 1
    }

    let appBundlePath =
        env["AGENT_STATUS_APP_PATH"]
        ?? AgentStatusUpdater.homebrewAppBundlePath()
        ?? AgentStatusVersion.defaultAppBundlePath
    let args = forwardableFlags.compactMap { flags[$0] != nil ? "--\($0)" : nil }

    do {
        return try AgentStatusUpdater.uninstall(appBundlePath: appBundlePath, arguments: args)
    } catch {
        fputs("Error: \(error.localizedDescription)\n", stderr)
        return 1
    }
}

exit(run())
