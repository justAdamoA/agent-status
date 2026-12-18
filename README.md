<p align="center">
  <img src="assets/banner.jpg" alt="AgentStatus — Native macOS status lights for AI coding agents" width="100%" />
</p>

<p align="center">
  <a href="https://github.com/justadamoa/agent-status/releases/latest"><img src="https://img.shields.io/github/v/release/justadamoa/agent-status?label=Version&color=0969da" alt="Latest Release" /></a>
  <a href="https://github.com/justadamoa/agent-status/actions/workflows/ci.yml"><img src="https://github.com/justadamoa/agent-status/actions/workflows/ci.yml/badge.svg" alt="CI" /></a>
  <a href="#requirements"><img src="https://img.shields.io/badge/macOS-14%2B-000000?logo=apple&logoColor=white" alt="macOS 14+" /></a>
  <a href="#requirements"><img src="https://img.shields.io/badge/Swift-Zero%20Deps-F05138?logo=swift&logoColor=white" alt="Pure Swift" /></a>
  <a href="LICENSE"><img src="https://img.shields.io/badge/License-MIT-2ea44f.svg" alt="License: MIT" /></a>
</p>

## Table of Contents

- [About](#about)
- [Preview](#preview)
- [Features](#features)
- [Under the Hood](#under-the-hood)
- [Configuration & Menu Options](#configuration--menu-options)
- [Requirements](#requirements)
- [Quick Install](#quick-install)
  - [Choosing what to install](#choosing-what-to-install)
  - [Uninstall](#uninstall)
- [Click-to-Focus & macOS Permissions](#click-to-focus--macos-permissions)
- [CLI Usage (Any Agent or Script)](#cli-usage-any-agent-or-script)
- [Supported Agent Integrations](#supported-agent-integrations)
  - [Antigravity (`agy`)](#antigravity-agy)
  - [OpenCode V2](#opencode-v2)
  - [Claude Code](#claude-code)
  - [OpenAI Codex CLI](#openai-codex-cli)
  - [Pi Coding Agent](#pi-coding-agent)
- [Roadmap](#roadmap)
- [Development](#development)
  - [Contributing & Pull Requests](#contributing--pull-requests)
  - [Project Layout](#project-layout)
- [License](#license)

## About

A lightweight, native macOS floating 4-light status indicator for AI coding agents — so you always know when an agent finishes, fails, asks a question, or needs approval, without constantly alt-tabbing back to your terminal.

```text
  🟢  Done      — turn finished
  🔴  Failed    — error or limit reached
  🔵  Question  — waiting for your answer
  🟡  Approval  — waiting for permission / review
```

Built in pure Swift / AppKit / SwiftUI with **zero external dependencies** (no Electron, no Node, no Homebrew packages, no Xcode required).

## Preview

<table>
  <tr>
    <th align="center" width="38%">5-Second Workflow Demo</th>
    <th align="center" width="38%">Floating Widget &amp; Hover Card</th>
    <th align="center" width="24%">Menu Bar &amp; Settings</th>
  </tr>
  <tr>
    <td align="center" width="38%">
      <img src="assets/demo.gif" alt="AgentStatus 5-second workflow demo: Working, Done, Multiple Lights, Click to Clear" width="100%" />
    </td>
    <td align="center" width="38%">
      <img src="assets/floating-pill.png" alt="Floating pill with orange working border, LED symbols, count badge, and hover card" width="100%" />
    </td>
    <td align="center" width="24%">
      <img src="assets/menubar-menu.png" alt="Menu bar icon, active sessions, and Format submenu" width="100%" />
    </td>
  </tr>
</table>

## Features

- **Always-on-top floating widget**: Floats across all macOS Spaces and fullscreen apps without stealing focus. Choose from 4 formats (`Vertical Pill`, `Horizontal Pill`, `2×2 Grid`, `4-Point Star`) and 3 sizes (`Compact`, `Medium`, `Large`), and drag it anywhere (remembers position across restarts).
- **Configurable working border & live duration card**: The widget border glows orange whenever one or more agents are actively working (`Off`, `Static`, or `Pulsing`), returning to its default rim once all agents finish or pause for input (with configurable stale-session `Auto-Expire`: `5 minutes`, `15 minutes`, `1 hour`, or `Never`). Hovering the orange border or housing shows a live **Working** card with each active agent, project, and ticking elapsed timer (`Working for 11:04`) — click any row to jump straight to its terminal.
- **Multiple simultaneous lights**: Multiple agents can keep different lights lit at once (`Static` or `Pulsing` glow), with a count badge when multiple projects share the same status.
- **Hover details**: Hover any light to see which agent and project triggered it, detail text, and elapsed time — or hover the widget housing while working to inspect active sessions and their live durations.
- **Click to focus & clear**: Clicking a lit light clears it and brings the triggering terminal or IDE to the front — with exact tab & split-pane jumping for **iTerm2** and **tmux**, and app activation for any other terminal/IDE (Terminal.app, Ghostty, Warp, WezTerm, Kitty, Alacritty, VS Code, Cursor, Zed, etc.).
- **Menu bar controls**: Quick-glance 4-dot icon with `Clear All`, `Show/Hide Widget`, `Reset Position`, `Format`, `Size`, `Working Border`, `Light Glow`, `Audio`, `Test Lights`, `Launch at Login`, and `Quit`.
- **Audio alerts**: Built-in macOS system sounds with configurable volume (`0%`, `25%`, `50%`, `75%`, `100%`) and style (`All the same ding` or `Different per status`: `Glass`, `Basso`, `Ping`, `Submarine`).
- **macOS Notification Center banners**: Optional top-right macOS notifications with a master on/off switch and per-status toggles (`Done`, `Failed`, `Question`, `Approval`); clicking a banner clears that light and focuses the terminal/app.
- **Simple CLI & local Unix socket**: Works out of the box with **Antigravity (`agy`)** hooks, and any other agent harness (Claude Code, OpenCode, Codex, custom scripts) can drive it via `agent-status`.

## Under the Hood

AgentStatus is intentionally transparent and 100% local — **no network ports, no telemetry, no cloud calls, and zero third-party dependencies**:

```text
  Agent Hook / CLI (agent-status) ──▶ Unix socket (0700/0600) ──▶ AgentStatus.app (in-memory store)
  Local JSONL files (optional)    ──▶ Read-only 2s poll       ──┘   ├── Floating widget & menu bar
                                                                    ├── System sounds & banners
                                                                    └── Click-to-focus (AppKit / iTerm2 / tmux)
```

- **Local-only IPC**: The CLI and agent hooks send single-line JSON messages over a user-private Unix domain socket (`~/Library/Caches/AgentStatus/ipc.sock`, `0700` directory / `0600` socket). Hooks are strictly **fail-open** (1-second timeout, always prints `{}` and exits `0`), so your agent loop is never blocked even if the app isn't running.
- **Optional passive watcher**: When *Watch Session Files* is enabled, the app polls recent local Claude Code (`~/.claude/projects`) and Codex (`~/.codex/sessions`) JSONL files read-only every 2 seconds as a zero-hook fallback, and yields automatically the moment real hooks report for that session.
- **Click-to-focus**: When an event fires, the CLI captures `TERM_PROGRAM`, `__CFBundleIdentifier`, `ITERM_SESSION_ID`, and `TMUX_PANE` from the agent's environment. Clicking a light or banner activates that app via AppKit (`NSRunningApplication`), and for iTerm2/tmux jumps straight to the exact tab and split pane (passing IDs safely via `argv`, never string-interpolated scripts).
- **Privacy & storage**: AgentStatus keeps active prompt/reply snippets in app memory and does not write transcript history. When banners are enabled, snippets are submitted to macOS Notification Center, which can retain them after a light clears. Disabling banners stops new notification submissions; it does not remove already delivered notifications. UI/audio preferences are saved in standard macOS `UserDefaults` (`com.justadamoa.agent-status`).
- **Near-zero idle overhead**: Runs as a native macOS accessory app (`LSUIElement = true`, no Dock icon). Pulsing animations only mount while a light or working border is active, so idle state uses ~0% CPU.

## Configuration & Menu Options

All visual and audio preferences are available from both the **menu bar icon** and the **right-click context menu** on the widget, and persist automatically across restarts:

| Setting | Options | Default | Notes |
| --- | --- | --- | --- |
| **Format** | `Vertical Pill`, `Horizontal Pill`, `2×2 Grid`, `4-Point Star` | `Vertical Pill` | Resizes in place; hover card adapts to the chosen layout |
| **Size** | `Compact`, `Medium`, `Large` | `Medium` | Scales LEDs, housing, grip dots, and count badges |
| **Theme** | `Dark`, `Light`, `System` | `Dark` | Switches floating widget and hover card appearance (`System` follows macOS Appearance) |
| **LED Symbols** | On / Off | On | Shows crisp SF Symbols inside each LED (`✓`, `✕`, `?`, `✋`) for colorblind accessibility |
| **Working Border** | `Off`, `Static`, `Pulsing` | `Pulsing` | Orange rim + grip indicator while one or more agents are actively working |
| **Working Border → Auto-Expire** | `5 minutes`, `15 minutes`, `1 hour`, `Never` | `5 minutes` | Automatically clears stale working sessions if an agent crashes; refreshed on every `PreInvocation` |
| **Base Border** | `Off`, `Static`, `Pulsing` · Intensity (`Subtle`, `Strong`) · Color (`Rainbow`, `Blue`, `Green`, `Red`, `Beige`, `Purple`) | `Off` (`Subtle` · `Blue`) | Optional decorative border when idle (automatically overridden by the orange Working Border while active; `Pulsing` Rainbow gently rotates) |
| **Light Glow** | `Static`, `Pulsing` | `Pulsing` | Controls the outer glow animation on active 🟢🔴🔵🟡 lights |
| **Mute Audio** | On / Off | Off | Silences alert sounds while preserving your saved volume level |
| **Quiet Mode** | Until turned off, `15m`, `30m`, `1h`, `2h` | Off | Silences both audio and macOS notification banners (lights stay active) |
| **Audio → Volume** | `0% (Off)`, `25%`, `50%`, `75%`, `100%` | `75%` | Selecting a non-zero volume plays a quick preview ding |
| **Audio → Style** | `All the same ding`, `Different per status` | `Different per status` | Same: `Glass` for all · Different: 🟢 `Glass`, 🔴 `Basso`, 🔵 `Ping`, 🟡 `Submarine` |
| **Audio → Preview** | Preview Done / Failed / Question / Approval | — | Menu bar only; plays each status sound at the current volume |
| **Notifications → Enabled** | On / Off | On | Master switch to enable or completely disable top-right macOS notification banners |
| **Notifications → Types** | 🟢 `Done`, 🔴 `Failed`, 🔵 `Question`, 🟡 `Approval` | All checked | Toggle macOS notification banners per status; clicking a banner focuses that terminal and clears the light |
| **Watch Session Files** | On / Off | On | Menu bar only; passively watches local Claude Code (`~/.claude/projects`) and Codex (`~/.codex/sessions`) files as a zero-hook fallback (yields automatically when hooks are active) |
| **Test Lights** | Trigger Done / Failed / Question / Approval, Trigger All 4, Test/Stop Working Border | — | Quickly preview lights, sounds, and the working border |
| **Clear All** (`⌘K`) | — | — | Clears all 4 lights, all working sessions (orange border), and any pending approval timers |
| **Show / Hide Widget** | — | Shown | Hides the floating widget while keeping the menu bar indicator active |
| **Reset Position** | — | — | Moves the widget back to the right edge of the display your cursor is on |
| **Launch at Login** | On / Off | Off | Menu bar only; installs/removes `~/Library/LaunchAgents/com.justadamoa.agent-status.plist` |

## Requirements

- macOS 14 (Sonoma) or later (Apple Silicon or Intel)
- Apple Command Line Tools (`xcode-select --install` — provides `swiftc` and `python3`; the full Xcode app is **not** required; `python3` is only used by the optional `agy`, Codex, and Claude Code hook installers, never at runtime)

## Quick Install

```bash
git clone https://github.com/justadamoa/agent-status.git
cd agent-status
make install   # or: mise run install
```

This compiles native binaries, installs:
- `~/Applications/AgentStatus.app`
- `~/.local/bin/agent-status`
- Hooks/plugins **only for the agents already detected on your Mac**:
  - **Antigravity (`agy`)** — `~/.gemini/config/hooks.json` *(if `~/.gemini` exists)*
  - **OpenCode V2** — `~/.config/opencode/plugins/agent-status/index.ts` *(if `~/.config/opencode` exists)*
  - **OpenAI Codex CLI** — `~/.codex/hooks.json` *(if `~/.codex` exists)*
  - **Pi** — `~/.pi/agent/extensions/agent-status.ts` *(if `~/.pi` exists)*

**Claude Code** is opt-in and never auto-detected, because its hooks live in your own `~/.claude/settings.json`: add `ARGS="--claude"` (see below) or run `make install-claude-hooks`.

and launches `AgentStatus.app`.

### Choosing what to install

You don’t need to install every integration — pick whichever flow fits:

```bash
# 1. Recommended: auto-detect and wire up only agents you already have
make install                                  # or: mise run install

# 2. Pick only specific agents (combine any of --agy, --opencode, --codex, --pi, --claude)
make install ARGS="--agy --opencode"          # or: mise run install -- --agy --opencode

# 3. App + CLI only (wire up hooks yourself or use the CLI directly)
make install-no-hooks                         # or: mise run install:no-hooks

# 4. Already installed? Skip rebuilding when adding hooks later
make install ARGS="--no-build --agy --opencode"

# 5. Add or remove just the OpenCode plugin (no rebuild or app restart)
make install-opencode-plugin                  # or: mise run install:opencode
make remove-opencode-plugin                   # or: mise run remove:opencode

# 6. Add or remove just the Claude Code hooks (edits ~/.claude/settings.json; no rebuild or app restart)
make install-claude-hooks ARGS="--dry-run"    # preview the exact diff, writes nothing
make install-claude-hooks                     # or: mise run install:claude
make remove-claude-hooks                      # or: mise run remove:claude
```

Other flags: `--no-launch` (skip launching the app), `--all-hooks` / `make install-all-hooks` (force-install hooks for all 5 agents, including Claude Code, even if their config directories don’t exist yet).

### Uninstall

```bash
make uninstall                  # or: mise run uninstall       (remove app, CLI, LaunchAgent, and all managed hooks/plugins)
make uninstall-purge            # or: mise run uninstall:purge (also delete saved preferences)
```

## Click-to-Focus & macOS Permissions

When an agent triggers a light, `agent-status` captures the terminal/IDE identity from the process environment (`__CFBundleIdentifier`, `TERM_PROGRAM`, `ITERM_SESSION_ID`, `TMUX_PANE`):

- **iTerm2 & tmux**: Clicking a light, hover row, or notification banner jumps straight to the **exact window, tab, and split pane**.
- **All other terminals & IDEs** (Terminal.app, Ghostty, Warp, WezTerm, Kitty, Alacritty, VS Code, Cursor, Zed): Brings the **app** to the front via AppKit.

Codex has a launch requirement for reliable exact-tab focus; see [OpenAI Codex CLI](#openai-codex-cli).

### Enabling exact tab/pane focus in iTerm2

To select a specific tab or split pane inside iTerm2, `AgentStatus.app` sends an Apple Event (`osascript`) to iTerm2. macOS blocks Apple Events between apps until you explicitly allow them:

1. Open **System Settings → Privacy & Security → Automation**.
2. Find **AgentStatus** and toggle **iTerm2** **ON**.

**Why this matters:** Without this permission, clicking a light still brings iTerm2 to the front, but silently falls back to the active tab instead of jumping to the exact tab where your agent finished.

> **Tip after rebuilding:** Because locally built copies of `AgentStatus.app` are ad-hoc signed, rebuilding via `make install` can occasionally invalidate macOS’s saved Automation grant. If iTerm2 stops jumping to the exact tab after an update, re-toggle it in **System Settings → Privacy & Security → Automation** (or run `tccutil reset AppleEvents com.justadamoa.agent-status` to trigger a fresh prompt).

### Why OpenCode V2 doesn’t support click-to-focus yet

Antigravity (`agy`), Pi, and Codex running without a shared background server inherit the terminal environment. Codex TUI’s shared daemon can retain the terminal identity from its startup tab, so that identity does not reliably identify each client; use `codex --no-daemon` for a server owned by the current terminal.

OpenCode V2 works differently: its plugins run inside a **shared background server**, not inside the terminal tab where you’re chatting. That background server may have been started in a different terminal tab—or with no terminal at all—so its environment doesn’t reliably match the session’s real client. Rather than jumping you to the wrong window, the OpenCode plugin intentionally strips inherited terminal metadata. Lights, hover details, sounds, and notification banners all work normally; client-side focus (or an optional fallback terminal setting) is planned on the roadmap.

## CLI Usage (Any Agent or Script)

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
```

Communication runs over a user-private Unix domain socket (`~/Library/Caches/AgentStatus/ipc.sock`, mode `0700` dir / `0600` socket) with zero network ports opened. Override the socket path with `AGENT_STATUS_SOCKET` if needed.

## Supported Agent Integrations

### Antigravity (`agy`)

Wired into `~/.gemini/config/hooks.json` (see [hooks/agy-hooks.json](hooks/agy-hooks.json)) via `agent-status hook agy`:

| Light | `agy` Lifecycle Event |
| --- | --- |
| 🟢 **Done** | `Stop` with normal completion (`NO_TOOL_CALL`, etc.) once `fullyIdle` is not `false` |
| 🔴 **Failed** | `Stop` with `ERROR`, `MAX_INVOCATIONS`, `MAX_TOKEN_BUDGET_EXCEEDED`, or non-empty error |
| 🔵 **Question** | `PreToolUse` on `ask_question`, or `Stop` (`fullyIdle` not `false`) where the assistant's final line ends with `?` |
| 🟡 **Approval** | `PreToolUse` on `run_command` with `BypassSandbox: true` *(10s debounce)* or edits outside workspace *(2s debounce)* so fast Always-Allowed calls cancel silently, or artifacts with `RequestFeedback: true` *(immediate)* |
| 🟠 **Working border** | `PreInvocation` (tracks active sessions by `conversationId`; stays active while background tasks or subagents run, clears on final `Stop`, `ask_question`, or approval) |
| *(Auto-clear)* | `PreInvocation` (clears old light for that conversation), `PostToolUse` on `ask_question`/approval tools, or `Stop` (`USER_CANCELED`) |

Subagent hooks (`conversationId != rootConversationId`) are ignored so background subagents do not spawn stray lights.

**Limits:** In current `agy` releases, pressing **Esc** to cancel, **denying** an approval prompt, or exiting with `/exit` emits no hook events — so an active 🟠 Working border or 🟡 Approval light stays on until the next turn starts, you clear it manually (`⌘K`), or `Auto-Expire` removes it. Non-interactive `agy -p` runs fire the same hooks and environment as interactive sessions and cannot be filtered out. Missing CLI, app, or socket never blocks `agy`.

### OpenCode V2

Auto-discovered local server plugin installed to `~/.config/opencode/plugins/agent-status/index.ts` (see [hooks/opencode/agent-status.ts](hooks/opencode/agent-status.ts); no `opencode.json(c)` edits or npm dependencies required — run `/reload` if OpenCode is already running, or set `AGENT_STATUS_CLI` to override the CLI path):

| Light | OpenCode V2 Event |
| --- | --- |
| 🟠 **Working border** | `session.execution.started` and `session.step.started`; refreshed during long work |
| 🟡 **Approval** | `permission.asked` (immediate; no guesses for auto-allowed tools) |
| 🔵 **Question** | `form.created`, or a successful final reply whose last meaningful line ends with `?` |
| 🟢 **Done** | `session.execution.succeeded` (not intermediate text or individual tool completion) |
| 🔴 **Failed** | `session.execution.failed` (retries and individual tool errors are not terminal failures) |
| *(Auto-clear)* | Work resumes, input resolves, or the session is interrupted, deleted, archived, or moved |

All commands use an explicit `opencode:<session ID>` so multiple sessions and Antigravity remain independent. Pending permissions/forms keep their attention light until resolved. Internal child sessions show input blockers but do not ring for routine completion.

**Click-to-focus:** the shared OpenCode server has no terminal environment, so a small TUI part (`tui.ts`, installed beside `index.ts` with `rpc.ts`) reports `TERM_PROGRAM`, `__CFBundleIdentifier`, `ITERM_SESSION_ID`, `TERM_SESSION_ID`, and `TMUX_PANE` for each session shown in that terminal. The server plugin attaches them to that session's (and its subagents') CLI calls. Sessions never opened in a TUI (desktop app, `opencode run`) stay unfocusable.

**Limits:** Local server only. The plugin observes events after loading; already-pending input may need a new prompt. OpenCode's shared server does not reliably identify each client's terminal, so the plugin omits inherited terminal/pane focus targets rather than activating an unrelated terminal (see [Click-to-Focus & macOS Permissions](#click-to-focus--macos-permissions)). Missing CLI/app/socket never blocks agent execution.

### Claude Code

Added to `${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json` by `hooks/install-claude-hooks.py` (opt-in: `make install ARGS="--claude"` or `make install-claude-hooks`) via `agent-status hook claude`. The installer only adds its own entries next to your existing hooks, keeps a one-time backup (`settings.json.agent-status.bak`), refuses to touch a file that is not valid JSON, and `--dry-run` shows the diff first. Already-running Claude Code sessions may need a restart to pick up new hooks.

| Light | Claude Code Hook Event |
| --- | --- |
| 🟠 **Working border** | `UserPromptSubmit`, `PostToolUse`, and `PostToolUseFailure` (not for interrupted tools) |
| 🟡 **Approval** | `PermissionRequest` *(immediate native event; tools auto-approved by your permission mode never fire it)* |
| 🔵 **Question** | `AskUserQuestion` (via `PermissionRequest`), `Notification` of type `elicitation_dialog`/`agent_needs_input`, or `Stop` where the final line ends with `?` |
| 🟢 **Done** | `Stop` |
| 🔴 **Failed** | `StopFailure` (API errors, auth failures, rate limits) |
| *(Auto-clear)* | `Interrupt` (Esc) and `SessionEnd` (`/exit`) clear that session's lights |

Click-to-focus works the same as Antigravity: hooks run inside your terminal, so the app, iTerm2 tab/pane, and tmux pane are all known.

**Limits:** Non-interactive runs (`claude -p` / SDK, `CLAUDE_CODE_ENTRYPOINT=sdk-cli`) are ignored; only sessions you can see show lights. Permission prompts that Claude Code reports only as a `Notification` (for example sandbox network-access prompts) show no 🟡. The *Watch Session Files* fallback still covers Claude Code without hooks and yields automatically once hooks report for a session. A missing CLI, app, or socket never blocks Claude Code (the hook command exits 0 with no output).

### OpenAI Codex CLI

Local interactive Codex CLI and terminal Codex TUI integration, developed against 0.177.4/0.178.0. The terminal TUI uses app-server rollout tags `source: vscode` and `originator: codex-tui`; this observed pair is accepted alongside ordinary CLI sessions. Hooks in `${CODEX_HOME:-~/.codex}/hooks.json` call `agent-status hook codex`; run `/hooks` inside Codex to review/trust new or changed definitions.

**If exact iTerm2 tab focus matters, start Codex with `codex --no-daemon`.** With plain `codex`, the status lights work, but exact-tab focus is not reliable: the shared daemon can supply a stale ID or another tab's ID. Correct-tab focus passed live tests with `--no-daemon`; shared-daemon focus is a planned follow-up.

| Light | Codex Lifecycle Event |
| --- | --- |
| 🟠 **Working border** | `UserPromptSubmit` and current-turn tool/model activity, while no input is pending |
| 🟡 **Approval** | `PermissionRequest` *(immediate native event)* |
| 🔵 **Question** | `PreToolUse` for `request_user_input_async`, or a verified final reply ending in `?` |
| 🟢 **Done** | Current root rollout `task_complete` without an error or unresolved question |
| 🔴 **Failed** | Current root `task_complete.error`; a failed tool/model attempt alone is not terminal |
| *(Auto-clear)* | `Interrupt` and `SessionEnd` clear only that session |

A Codex-only coordinator combines hook metadata with a read-only watcher of the registered root transcript. `Stop` supplies final text; it does not fire a second completion alert. Commentary and final-answer messages cannot finish a turn by themselves. The passive fallback reads complete metadata and real turn boundaries, so its identity matches hooks even with large session headers.

Once the updated app and CLI are installed, manage only Codex hooks without rebuilding/restarting the app or touching other providers:

```bash
make install-codex-hooks ARGS="--dry-run"
make install-codex-hooks
make remove-codex-hooks
```

The installer preserves unrelated handlers (including mixed groups), refuses invalid JSON/types, makes a one-time backup, writes atomically, preserves mode/symlink, and refuses a detected concurrent edit. Missing CLI/app/socket calls fail open.

**Limits:** Codex TUI shared-daemon hooks can inherit a stale or different tab identity. Exact tab focus requires a client-specific environment; `codex --no-daemon` avoids the shared server, while a client-side bridge for shared-daemon focus remains a follow-up. Requires a readable local rollout. Non-interactive `codex exec` sessions are ignored. Async question submission returns `accepted` immediately, so that result and unrelated tools cannot clear Question; an exact typed choice resolves only one unambiguously matching pending question. Direct card/free-text answer resolution and child-agent blockers remain unverified. Abrupt terminal close may skip `SessionEnd`; existing Working auto-expiry still applies. Idle transcript watchers stop after ten minutes without file/hook activity and resume on the next hook. When a new session registers, Codex registrations inactive for an hour can expire; recent hook/transcript activity protects active turns, and expired turn IDs are retained in a bounded cache to reject late results. Desktop/IDE/cloud clients need separate verification.

### Pi Coding Agent

Auto-discovered TypeScript extension installed to `~/.pi/agent/extensions/agent-status.ts` (see [hooks/pi/agent-status.ts](hooks/pi/agent-status.ts)). Pi runs the extension inside its own process, so the focus environment (`TERM_PROGRAM`, `ITERM_SESSION_ID`, `TMUX_PANE`) reaches the CLI. Verified against Pi 1.10.0:

| Light | Pi Extension Event |
| --- | --- |
| 🟠 **Working border** | `agent_start` (re-sent on every automatic retry and refreshed every 60 s during a run) |
| 🟢 **Done** | `agent_settled` after a normal finish |
| 🔵 **Question** | `agent_settled` when the model's final reply asks you something (see limits) |
| 🔴 **Failed** | `agent_settled` when the last reply is an `error` (API/auth/connection after Pi's retries) or was cut off by the output-token limit (`length`) |
| Cleared | Esc / abort, `/quit`, `/new`, `/resume`, `/reload`, Ctrl+C, closing the terminal |

`agent_end` fires once per retry attempt, so only `agent_settled` (Pi's "nothing more will run" signal) sets Done, Question or Failed. Only interactive sessions report: `pi -p`, JSON and RPC runs are ignored.

**Limits:** A default Pi never asks for approval and has no built-in question UI, so 🟡 Approval does not apply, and 🔵 Question is a best-effort text check on the final reply (a question mark near the end, or phrases like "tell me which…"). A reply that ends with a rhetorical question can show 🔵, and an unusual phrasing can show 🟢. Cancelling an automatic retry with Esc shows 🔴 because Pi reports it like the underlying failure. A hard kill skips cleanup, so the light stays until `Auto-Expire`. tmux, nested/sub-agent Pi, and third-party approval/question packages are untested.

## Roadmap

- [ ] **More agent integrations** — first-class hooks for additional CLI agents
- [ ] **OpenCode click-to-focus** — client-side terminal focus or optional fallback terminal for shared-server sessions
- [ ] **Easier macOS distribution** — Homebrew cask and signed `.dmg` installer
- [ ] **Cross-platform desktop** — Windows and Linux support
- [ ] **Mobile companion** — iOS/Android push notifications & remote status sync

## Development

Use `make` or `mise` (works with Apple Command Line Tools only — no Xcode or Homebrew packages required):

```bash
# Run unit & app/IPC tests (or with llvm-cov coverage report)
make test           # or: mise run test
make coverage       # or: mise run coverage

# OpenCode plugin and installer tests (Node.js 22.18+; no npm dependencies)
make test-opencode  # or: mise run test:opencode

# Claude Code hook installer tests (Python 3 standard library; temp directories only)
make test-claude    # or: mise run test:claude

# Pi extension tests (Node.js 22.18+; replays real captured Pi event sequences)
make test-pi        # or: mise run test:pi

# Format & lint Swift code (uses built-in Swift 6 `swift format` + .swift-format)
make format         # or: mise run format
make lint           # or: mise run lint

# Build release app bundle & CLI into ./dist
make build          # or: mise run build

# Run the full local CI check (lint + coverage + build)
make ci             # or: mise run ci
```

### Contributing & Pull Requests

GitHub Actions (`.github/workflows/ci.yml`) runs formatting/lint (`swift format`, `ShellCheck`), tests with coverage, and the release app build on `macos-15` for every PR. Before opening a PR from a fork, run `make format && make ci` (or `mise run format && mise run ci`) and use [Conventional Commits](https://www.conventionalcommits.org/) (`feat:`, `fix:`, `docs:`, `ci:`, `refactor:`, `test:`).

### Project Layout

```text
Sources/
  AgentStatusCore/   # Shared models, Unix socket IPC client, agy/codex/claude hook classifiers, session file parser
  AgentStatusApp/    # macOS floating widget, hover card, menu bar, notifications, sound player, app focuser
  agent-status-cli/  # Native CLI (`set`, `working`, `clear`, `status`, `ping`, `hook <agy|codex|claude>`)
Tests/               # Core (`run-tests.swift`) and app/IPC (`run-app-tests.swift`) test suites (~91% core & store coverage)
hooks/               # Antigravity, Codex, Claude Code, and Pi hook configs & safe installers
  opencode/          # Optional OpenCode V2 plugin (separate install/remove targets)
scripts/             # build-app.sh, test.sh, install.sh, uninstall.sh, generate-icon.swift
.github/workflows/   # macOS CI workflow (format lint, tests with coverage, app build)
```

## License

[MIT](LICENSE)
