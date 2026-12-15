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
          agent-status hook <agy|codex|claude>  Read hook JSON from stdin and update lights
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

func run() -> Int32 {
    let args = Array(CommandLine.arguments.dropFirst())
    guard let cmd = args.first else {
        printUsage()
        return 0
    }

    let rest = args.dropFirst()
    let (positional, flags) = parseFlags(rest)
    let client = IPCClient()

    switch cmd {
    case "-h", "--help", "help":
        printUsage()
        return 0

    case "ping":
        do {
            let res = try client.send(IPCRequest(action: .ping))
            print(res.ok ? "ok" : "error: \(res.message ?? "unknown")")
            return res.ok ? 0 : 1
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }

    case "status":
        do {
            let res = try client.send(IPCRequest(action: .status))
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
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }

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
            focus: FocusTarget.fromEnvironment(cwd: cwd)
        )
        do {
            let res = try client.send(req)
            return res.ok ? 0 : 1
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }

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
            focus: sub == "start" ? FocusTarget.fromEnvironment(cwd: cwd) : nil
        )
        do {
            let res = try client.send(req)
            return res.ok ? 0 : 1
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }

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
        do {
            let res = try client.send(req)
            return res.ok ? 0 : 1
        } catch {
            fputs("\(error.localizedDescription)\n", stderr)
            return 1
        }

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

exit(run())
