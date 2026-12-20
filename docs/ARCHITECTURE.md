# CLI Usage & Architecture

[← Back to README](../README.md)

## Under the Hood

AgentStatus is intentionally transparent and 100% local — **no network ports, no telemetry, no cloud calls, and zero third-party dependencies**:

```text
  Agent Hook / CLI (agent-status) ──▶ Unix socket (0700/0600) ──▶ AgentStatus.app (in-memory store)
  Local JSONL files (optional)    ──▶ Read-only 2s poll       ──┘   ├── Floating widget & menu bar
                                                                    ├── System sounds & banners
                                                                    └── Click-to-focus (AppKit / iTerm2 / tmux)
```

- **Local-only IPC:** The CLI and agent hooks send single-line JSON messages over a user-private Unix domain socket (`~/Library/Caches/AgentStatus/ipc.sock`, `0700` directory / `0600` socket). Hooks are strictly **fail-open** (1-second timeout, always prints `{}` and exits `0`), so your agent loop is never blocked even if the app isn't running.
- **Optional passive watcher:** When *Watch Session Files* is enabled, the app polls recent local Claude Code (`~/.claude/projects`) and Codex (`~/.codex/sessions`) JSONL files read-only every 2 seconds as a zero-hook fallback, and yields automatically the moment real hooks report for that session.
- **Click-to-focus:** When an event fires, the CLI captures `TERM_PROGRAM`, `__CFBundleIdentifier`, `ITERM_SESSION_ID`, and `TMUX_PANE` from the agent's environment. Clicking a light or banner activates that app via AppKit (`NSRunningApplication`), and for iTerm2/tmux jumps straight to the exact tab and split pane (passing IDs safely via `argv`, never string-interpolated scripts).
- **Privacy & storage:** AgentStatus keeps active prompt/reply snippets in app memory and does not write transcript history. When banners are enabled, snippets are submitted to macOS Notification Center, which can retain them after a light clears. Disabling banners stops new notification submissions; it does not remove already-delivered notifications. UI/audio preferences are saved in standard macOS `UserDefaults` (`com.justadamoa.agent-status`).
- **Near-zero idle overhead:** Runs as a native macOS accessory app (`LSUIElement = true`, no Dock icon). Pulsing animations only mount while a light or working border is active, so idle state uses ~0% CPU.

## CLI Usage

Any agent harness or shell script can control the lights with the `agent-status` CLI:

```bash
# Light up a status (auto-captures current terminal/IDE and project folder)
agent-status set done     --agent agy      --project my-app --detail "All tests passed"
agent-status set failed   --agent claude   --detail "Build failed"
agent-status set question --agent opencode --detail "Need schema choice"
agent-status set approval --agent agy      --detail "Run outside sandbox"

# Show/hide the pulsing orange working border (tracked per --id so multiple agents coexist)
agent-status working start --agent claude --project my-app --id session-1
agent-status working stop  --id session-1

# Inspect or clear lights
agent-status status
agent-status status --json
agent-status clear done
agent-status clear all
agent-status ping

# Check version, self-update, or uninstall
agent-status version
agent-status update --check
agent-status update
agent-status uninstall --hooks-only
agent-status uninstall
```

Override the default Unix socket path (`~/Library/Caches/AgentStatus/ipc.sock`) with `AGENT_STATUS_SOCKET` if needed.
