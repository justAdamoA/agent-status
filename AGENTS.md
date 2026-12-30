# AGENTS.md — AgentStatus

Native macOS floating 4-light status indicator (`🟢 Done`, `🔴 Failed`, `🔵 Question`, `🟡 Approval` + `🟠 Working` border) for AI coding agents, built in pure Swift / AppKit / SwiftUI with **zero external dependencies**.

## Build, Test & Install

Use `make`, `mise`, or the shell scripts — **do not rely on `swift build` / `swift test`**, because Macs with Command Line Tools only (without full Xcode) can hit SwiftPM `ManifestAPI` mismatches.

```bash
# Run core + app/IPC tests (or with llvm-cov coverage report)
make test           # ./scripts/test.sh
make coverage       # ./scripts/test.sh --coverage
make test-opencode  # node --test Tests/run-opencode-tests.ts (Node 22.18+)
make test-claude    # python3 Tests/test_claude_hooks.py (Claude hook installer; temp dirs only)
make test-copilot   # python3 Tests/test_copilot_hooks.py (Copilot CLI hook installer; temp dirs only)
make test-pi        # node --test Tests/run-pi-tests.ts (Pi extension; Node 22.18+, fixtures from a real Pi capture)
make test-codex     # Codex hook installer + E2E harness regression tests (Python 3, no Codex required)
make e2e-codex      # Real installed Codex + native headless app state, local mock API, isolated temp homes
make e2e-codex ARGS="--only failed_api_error" # Select a scenario; artifacts saved under .build-swiftc/e2e/artifacts/
make e2e-copilot    # Real installed Copilot CLI (BYOK + COPILOT_OFFLINE against the local mock API), real installer/CLI, IPC recorder; `*_known_gap` scenarios pin what Copilot hooks cannot report

# Format & lint Swift code (built-in Swift 6 `swift format` + .swift-format)
make format
make lint           # strict check, matches CI

# Build release binaries + AgentStatus.app (with AppIcon.icns) into ./dist
make build          # ./scripts/build-app.sh

# Run full local CI check (lint + coverage + build)
make ci

# Install ~/Applications/AgentStatus.app, ~/.local/bin/agent-status, auto-detected hooks, and launch
make install
make install ARGS="--no-build"         # Skip rebuild if dist/ is already fresh
make install ARGS="--no-hooks"         # App + CLI only
make install ARGS="--agy --codex --pi --opencode" # Explicit hook selection
make install-opencode-plugin                      # OpenCode plugin only (no rebuild/restart)
make remove-opencode-plugin                       # Remove OpenCode plugin only
make install ARGS="--claude"                       # Claude Code hooks (auto-detected via ~/.claude; edits ~/.claude/settings.json)
make install-claude-hooks ARGS="--dry-run"         # Preview the settings.json diff; drop ARGS to apply
make remove-claude-hooks                          # Remove only our Claude hooks (uninstall does this too)
make install ARGS="--copilot"                      # Copilot CLI hooks (auto-detected via ~/.copilot; writes only ~/.copilot/hooks/agent-status.json)
make install-copilot-hooks ARGS="--dry-run"        # Preview the drop-in file; drop ARGS to apply (make remove-copilot-hooks removes it)

# Uninstall app, CLI, LaunchAgent, and hooks
make uninstall
make uninstall ARGS="--purge-prefs"
```

Always run `make format` and `make ci` (or `make lint`, `make test`, and `make build`) after code changes.

## Project Layout

- `Sources/AgentStatusCore/` — Shared static library (`libAgentStatusCore.a`):
  - `Models.swift` — `LightStatus`, `FocusTarget`, `StatusEvent`, `WorkingSession`, `IPCAction`, `IPCRequest`, `IPCResponse`
  - `IPCProtocol.swift` — POSIX `AF_UNIX` client (`IPCClient`) over `~/Library/Caches/AgentStatus/ipc.sock` (override via `AGENT_STATUS_SOCKET`)
  - `AgyHookProcessor.swift` — Antigravity (`agy`) lifecycle hook classifier + transcript/markdown summarizer
  - `CodexHookProcessor.swift` — Modern OpenAI Codex CLI (`~/.codex/hooks.json`) hook classifier
  - `ClaudeHookProcessor.swift` — Claude Code (`~/.claude/settings.json`) hook classifier; `conversationId` is the raw `session_id` so the passive watcher yields; ignores `sdk-cli` (`claude -p`) runs
  - `CopilotHookProcessor.swift` — GitHub Copilot CLI (`~/.copilot/hooks/agent-status.json`, camelCase events) classifier; the event name is a CLI argument (`hook copilot <event>`); reads the final reply from the session `events.jsonl` on `agentStop`
  - `SessionFileParser.swift` — Passive JSONL parser for Claude Code (`~/.claude/projects`); Codex passive state comes from `CodexRolloutReader.passiveState`
  - `CodexEvent.swift` / `CodexRolloutReader.swift` / `CodexSessionState.swift` — Codex IPC metadata, bounded rollout (`~/.codex/sessions`) reader, and per-session turn reducer
  - `UnixSocket.swift` — Blocking POSIX `AF_UNIX` helpers shared by `IPCClient` and `SocketServer`; `JSONLines.swift` — JSONL record reading; `Text.swift` — `String?.nonBlank` + shared hook detail strings; `Updater.swift` — version check / self-update
- `Sources/AgentStatusApp/` — Native macOS accessory app (`LSUIElement = true`, no Dock icon):
  - `main.swift` / `AppDelegate.swift` — App entry (`MainActor.assumeIsolated`), menu bar `NSStatusItem` & live 4-dot icon, one closure-backed `NSMenu` shared by the status item and the widget's right-click, LaunchAgent toggle (`~/Library/LaunchAgents/com.justadamoa.agent-status.plist`)
  - `StatusStore.swift` — `@MainActor` source of truth for active lights, `workingSessions`, 2s approval debounce timers, stale-session auto-expiry, Quiet Mode, passive watcher yield, and injectable `UserDefaults` preferences
  - `SocketServer.swift` — POSIX `AF_UNIX` `SOCK_STREAM` server (`0700` dir / `0600` socket permissions, newline-delimited JSON)
  - `SessionFileWatcher.swift` — Passive zero-hook watcher polling local Claude/Codex session files (yields automatically to real hooks)
  - `FloatingPillWindow.swift` — `NonActivatingPanel` (`NSPanel`, `canBecomeKey = false`, `level = .statusBar`, `.canJoinAllSpaces`, `.fullScreenAuxiliary`), persists position & resizes cleanly for all 4 formats; also hosts the shared `NSScreen.visibleFrame(for:)` / `clampOrigin` helpers
  - `PillView.swift` — SwiftUI widget supporting 4 formats (`Vertical Pill`, `Horizontal Pill`, `2×2 Grid`, `4-Point Star`), 3 sizes, `BorderStyle` (`Off`/`Static`/`Pulsing`, used for both Working and Base Border), `LightGlowStyle` (`Static`/`Pulsing`); the settings enums live here too (no SwiftUI `.contextMenu`: right-click shows the status-item menu)
  - `HoverPopover.swift` — Floating non-activating hover card (auto-positioned left/right or above/below depending on widget format and screen side)
  - `AppFocuser.swift` — Click-to-focus via `__CFBundleIdentifier` / `TERM_PROGRAM` fallback, plus exact iTerm2 tab/split-pane AppleScript focus (`ITERM_SESSION_ID`) and `tmux` pane selection (`TMUX_PANE`)
  - `SoundPlayer.swift` — Built-in macOS `/System/Library/Sounds/*.aiff` playback (`Glass`, `Basso`, `Ping`, `Submarine`) with configurable volume and style
  - `NotificationManager.swift` — `UNUserNotificationCenter` banners with status emoji in title, prompt subtitle + reply snippet, and click-to-focus fallback via `userInfo`
- `Sources/agent-status-cli/main.swift` — Fast native CLI (`set`, `working start|stop`, `clear`, `status`, `ping`, `hook agy`, `hook codex`, `hook claude`, `hook copilot <event>`)
- `hooks/` — Hook configs & safe JSON installers (`agy-hooks.json`, `install-agy-hooks.py`, `codex-hooks.json`, `install-codex-hooks.py`, `install-claude-hooks.py`, `install-copilot-hooks.py`, `pi/agent-status.ts`, `opencode/agent-status.ts` (server part, installed as `index.ts`), `opencode/tui.ts` (TUI part), `opencode/rpc.ts` (shared RPC contract))
- `scripts/` — `build-app.sh`, `test.sh`, `install.sh`, `uninstall.sh`, `install-opencode-plugin.sh`, `generate-icon.swift`
- `Tests/` — `run-tests.swift` (core unit tests), `run-app-tests.swift` (`StatusStore`, `SocketServer`, `SoundPlayer`, and live `IPCClient` round-trip tests; both run via `./scripts/test.sh`), `run-opencode-tests.ts` (OpenCode V2 plugin, TUI part & installer tests via `make test-opencode`; `Tests/stubs/` holds minimal `solid-js` / `@opencode/plugin/tui` stand-ins), `test_claude_hooks.py` (Claude hook installer tests via `make test-claude`), `test_copilot_hooks.py` (Copilot installer tests via `make test-copilot`), `run-pi-tests.ts` (Pi extension tests via `make test-pi`; `Tests/Fixtures/pi-captured.json` holds real Pi 1.10.0 replies and event sequences), and `AgentStatusCoreTests/CoreTests.swift` (Swift Testing mirror)
- `.github/workflows/ci.yml` — macOS CI (`swift format lint --strict`, `shellcheck scripts/*.sh`, `./scripts/test.sh --coverage`, `node --test Tests/run-opencode-tests.ts`, `node --test Tests/run-pi-tests.ts`, `python3 Tests/test_claude_hooks.py`, `python3 Tests/test_copilot_hooks.py`, `./scripts/build-app.sh`)
- `.swift-format`, `Makefile`, `mise.toml` — Formatting config and task runners
- `assets/` — `AppIcon.png` (2000×2000 RGBA source icon) and README preview screenshots
- `docs/` — Public user documentation (`INSTALL.md`, `INTEGRATIONS.md`, `CONFIGURATION.md`, `ARCHITECTURE.md`)
- `.agents/docs/` — Local/gitignored roadmap (`TODO.md`), brainstorming (`IDEAS.md`), and integration plans/capture notes

## IPC & Hook Contracts

- **IPC transport**: Single-line JSON over `~/Library/Caches/AgentStatus/ipc.sock` (mode `0700` dir / `0600` socket, ISO-8601 dates). Actions: `set`, `clear`, `status`, `ping`, `working_start`, `working_stop`.
- **Fail-open hooks**: `agent-status hook <provider>` must always print `{}` to stdout and exit `0` even if `AgentStatus.app` isn't running (short 1s socket timeout) so it never blocks or breaks an agent loop.
- **Working sessions**: Keyed by `conversationId` / `--id`. Any `set` event for a `conversationId` removes it from `workingSessions`; `working_start` clears stale finished lights for that `conversationId` and refreshes `updatedAt` (used by configurable `Auto-Expire`).
- **Debounced approvals**: `IPCRequest.delaySeconds` schedules a cancellable timer in `StatusStore`. Used for guessed `agy` approvals (`25.0s` for `BypassSandbox: true` `run_command` to avoid false positives on Always-Allowed network commands, `2.0s` for outside-workspace edits) so Always-Allowed calls cancel silently on `PostToolUse`. Explicit prompts (`ask_question`, `RequestFeedback`, Codex `PermissionRequest`) fire immediately (`delaySeconds == nil`).

- **Pi extension**: runs inside Pi's own process (no shell hooks), so it inherits the terminal env and needs no focus bridge. `agent_end` fires once per retry attempt and is never final: only `agent_settled` sets Done/Question/Failed (Esc is `aborted:true` there → `clear`). It remembers the last assistant message from `agent_end` and ignores everything unless `ctx.mode === "tui"` (`pi -p`/json/rpc are skipped). Pi has no approval or question UI, so Question comes from a text classifier (`findQuestion`) tuned on real replies; change it only together with `Tests/Fixtures/pi-captured.json`. Take the session id from `ctx.sessionManager.getSessionId()`, never the inherited `PI_SESSION_ID` env. Closing an idle tab fires only `process.exit`, hence the synchronous exit fallback.
- **OpenCode click-to-focus**: the server plugin runs in OpenCode's shared background service, which has no terminal environment, so it strips `TERM_PROGRAM` / `__CFBundleIdentifier` / `ITERM_SESSION_ID` / `TERM_SESSION_ID` / `TMUX_PANE` from CLI calls. The TUI part (`hooks/opencode/tui.ts`, runs in the terminal process) calls the plugin RPC `agent-status.bind` with `{sessionID, env}` (passing the session's `location`, because RPC is routed to the per-directory plugin instance), and the server plugin re-adds that env to CLI calls for that session and its subagents. The installer deploys `agent-status.ts` as `index.ts` plus `rpc.ts` and `tui.ts`. `tui.ts` must stay JSX-free so it runs under `node --test`. Sessions never shown in a TUI (desktop app, `opencode run`) are not focusable.
- **Claude Code hooks**: installed into the user's own `settings.json`, so the installer (`hooks/install-claude-hooks.py`) is deliberately strict (it is auto-detected by `install.sh` via `~/.claude`, and a failed auto-install only warns): pure merge that touches only groups whose command contains `agent-status` + `hook claude`, refuses invalid JSON/wrong types without writing, one-time `.bak`, atomic write that preserves mode/symlink and aborts if the file changed mid-run, `--dry-run` diff. The hook command is `[ -x CLI ] && CLI hook claude || true` so a missing CLI never breaks Claude Code. `AskUserQuestion` fires both `PreToolUse` and `PermissionRequest`, so only `PermissionRequest` is hooked (mapped to Question). `Interrupt` (Esc) fires with no `Stop`, so it clears the session. The `permission_prompt` Notification is intentionally ignored (known gap: sandbox network prompts show no 🟡).
- **Copilot CLI hooks**: one drop-in file owned entirely by us (`hooks/install-copilot-hooks.py` never overwrites or removes a file with our name that is not ours). Approval comes from `notification` `permission_prompt` (the only signal that means a dialog is shown; `permissionRequest` also fires for auto-approved tools), Question from `preToolUse` `ask_user` (matcher-limited, because a failing `preToolUse` hook denies the call) or a trailing `?` in the final reply, read from `events.jsonl` (written ~100 ms after `agentStop`, so the processor polls briefly and checks timestamps against stale turns). Esc, Ctrl+C and Deny fire no hook (known gap: lights stay until the next prompt or Auto-Expire; a transcript watcher is the planned fix). `copilot -p` is ignored via the absent `COPILOT_LOADER_PID`. Subagent events (`agentId`) are ignored. Autopilot mode adds an extra turn after replies without `task_complete`, so lights are bumpy there (see `docs/INTEGRATIONS.md`). Findings: `.agents/docs/copilot/COPILOT-FINDINGS.md`.

## macOS & Toolchain Gotchas (Do Not Regress)

1. **No SwiftUI `@State` macro in `AgentStatusApp`**: On newer macOS SDKs with Command Line Tools only, `@State` expands via `SwiftUIMacros` which isn't shipped in CLT. Use `@StateObject` / `@ObservedObject` on tiny `ObservableObject` holders instead.
2. **No `.repeatForever` animations in `NSPanel`/`NSHostingView`**: Repeating CoreAnimation transactions can linger after state turns off. Use a `TimelineView(.animation(minimumInterval: 1.0 / 30.0))` that is **only mounted while pulsing is active** so idle state uses 0% CPU and snaps cleanly to static.
3. **Measure before positioning**: Always use `NSHostingView` and compute `fittingSize` before calling `setFrameOrigin` / `setFrame`, clamped inside `visibleFrame` (never hardcode vertical pill dimensions in `FloatingPillWindowController`).
4. **`.icns` generation**: `scripts/generate-icon.swift` writes `"TOC "` + modern PNG-only chunks (`ic11`, `ic12`, `ic07`, `ic13`, `ic08`, `ic14`, `ic09`, `ic10`) directly from `assets/AppIcon.png` — do **not** add `icp4`/`icp5`/`icp6` (causes garbled thumbnails in macOS `IconServices`) and do not depend on `iconutil`/`sips` (breaks in sandboxes).
5. **Notification Center**:
   - Keep `content.sound = nil` so `SoundPlayer` remains the single source of audio (no double-ding).
   - Always include `bundleId`/`itermSessionId`/`tmuxPane` in `content.userInfo` so clicking a banner still focuses the source even if the light was already cleared.
6. **Zero external dependencies**: Keep all runtime code pure Swift + Apple system frameworks (`AppKit`, `SwiftUI`, `Combine`, `UserNotifications`, `CoreGraphics`, `Darwin`).
7. **Formatting & CI**: Use Apple's built-in `swift format` with `.swift-format` (4-space indent, 120-char line length) and keep `scripts/*.sh` ShellCheck-clean — do **not** add SwiftLint (requires full Xcode on macOS).
8. **AppleScript safety**: Never interpolate untrusted strings into AppleScript source; pass arguments via `on run argv` (`item 1 of argv`) as in `AppFocuser.swift`.

## Adding a New Agent Integration

1. Add a `<Agent>HookProcessor.swift` in `Sources/AgentStatusCore/` (or a lightweight native extension like `hooks/pi/agent-status.ts`) mapping the agent's **current** lifecycle events to `working_start`, `set` (`done`/`failed`/`question`/`approval`), and `clear`.
2. Wire it into `Sources/agent-status-cli/main.swift` (if CLI hook-based) and add safe idempotent install/remove support to `scripts/install.sh` and `scripts/uninstall.sh`.
3. Add unit tests in `Tests/run-tests.swift` and update `README.md`, `docs/INTEGRATIONS.md`, and `.agents/docs/TODO.md`.
