# Supported Integrations & Limits

[← Back to README](../README.md)

All integrations are strictly **fail-open** — a missing CLI, stopped `AgentStatus.app`, or unavailable socket never blocks or breaks an agent loop.

## Tested Versions

| Agent | Last Verified | Date | Notes |
| --- | --- | --- | --- |
| [Antigravity (`agy`)](#antigravity-agy) | `1.6.6` | 2026-12-30 | 19 live PTY E2E scenarios (`make e2e-agy`) passed, including multi-turn, concurrent sessions, and `-p` known-gap probe (still identical hooks/env to TUI) |
| [Claude Code](#claude-code) | `2.1.358` | 2026-12-29 | Changelog checked through `2.1.358` (no hook or payload changes); 15 live E2E scenarios (`make e2e-claude`) passed; `Interrupt` hook requires `2.1.335+` |
| [OpenAI Codex CLI](#openai-codex-cli) | `0.180.0` | 2026-12-29 | 45 installer/harness tests and 19 live E2E scenarios through the native coordinator/store passed (`make test-codex`, `make e2e-codex`), including buffered terminal input during tool interruption; last GUI smoke test on `0.178.0` (`--no-daemon`) |
| [OpenCode V2](#opencode-v2) | `2.7.0` | 2026-12-29 | 45 plugin tests, 21 E2E harness tests, and 22 live E2E scenarios (`make e2e-opencode`) passed, including late startup binding, finite subagent background work, persistent shells, and mid-turn reload focus; original event capture on `2.5.1` |
| [Pi Coding Agent](#pi-coding-agent) | `1.12.0` | 2026-12-29 | Changelog checked on `1.12.0` (no extension-event changes); 13 extension tests and 13 live E2E scenarios (`make e2e-pi`) passed; live capture on `1.10.0` |
| [GitHub Copilot CLI](#github-copilot-cli) | `1.0.129` | 2026-12-28 | Hook payloads captured live against a mock model (BYOK, offline); 11 installer tests and 19 live E2E scenarios (`make e2e-copilot`) passed; not yet verified on the GitHub-hosted model path or in tmux |

---

## Antigravity (`agy`)

Wired into `~/.gemini/config/hooks.json` (see [hooks/agy-hooks.json](../hooks/agy-hooks.json)) via `agent-status hook agy`:

| Light | `agy` Lifecycle Event |
| --- | --- |
| 🟢 **Done** | `Stop` with normal completion (`NO_TOOL_CALL`, etc.) once `fullyIdle` is not `false` |
| 🔴 **Failed** | `Stop` with `ERROR`, `MAX_INVOCATIONS`, `MAX_TOKEN_BUDGET_EXCEEDED`, or non-empty error |
| 🔵 **Question** | `PreToolUse` on `ask_question`, or `Stop` (`fullyIdle` not `false`) where the assistant's final line ends with `?` |
| 🟡 **Approval** | `PreToolUse` on `run_command` with `BypassSandbox: true` *(25s debounce)*, or file reads/edits outside workspace or on protected paths like `.git/` and `.env*` *(2s debounce)* so fast Always-Allowed calls cancel silently, or artifacts with `RequestFeedback: true` *(immediate)* |
| 🟠 **Working border** | `PreInvocation` (tracks active sessions by `conversationId`; stays active while background tasks or subagents run, clears on final `Stop`, `ask_question`, or approval) |
| *(Auto-clear)* | `PreInvocation` (clears old light for that conversation), `PostToolUse` on `ask_question`/approval tools, or `Stop` (`USER_CANCELED`) |

Subagent hooks (`conversationId != rootConversationId`) are ignored so background subagents do not spawn stray lights.

**Limits:** In current `agy` releases, pressing **Esc** to cancel, **denying** an approval prompt, or exiting with `/exit` emits no hook events — so an active 🟠 Working border or 🟡 Approval light stays on until the next turn starts, you clear it manually (`⌘K`), or `Auto-Expire` removes it. Non-interactive `agy -p` runs fire the same hooks and environment as interactive sessions and cannot be filtered out.

---

## Claude Code

Added to `${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json` by [hooks/install-claude-hooks.py](../hooks/install-claude-hooks.py) (auto-detected when `~/.claude` exists by `make install`; or run `make install-claude-hooks` on its own) via `agent-status hook claude`. The installer only adds its own entries next to your existing hooks, keeps a one-time backup (`settings.json.agent-status.bak`), refuses to touch a file that is not valid JSON, and `--dry-run` shows the diff first. Already-running Claude Code sessions may need a restart to pick up new hooks.

| Light | Claude Code Hook Event |
| --- | --- |
| 🟠 **Working border** | `UserPromptSubmit`, `PostToolUse`, `PostToolUseFailure` (not for interrupted tools), and `Stop` while finite background work (subagent, workflow, teammate, or one-shot wakeup) is pending |
| 🟡 **Approval** | `PermissionRequest` *(immediate native event; tools auto-approved by your permission mode never fire it)* |
| 🔵 **Question** | `AskUserQuestion` (via `PermissionRequest`), `Notification` of type `elicitation_dialog`/`agent_needs_input`, or `Stop` where the final line ends with `?` |
| 🟢 **Done** | `Stop` (when no finite background work is pending) |
| 🔴 **Failed** | `StopFailure` (API errors, auth failures, rate limits) |
| *(Auto-clear)* | `Interrupt` (Esc) and `SessionEnd` (`/exit`) clear that session's lights |

Click-to-focus works out of the box: hooks run inside your terminal, so the app, iTerm2 tab/pane, and tmux pane are all captured.

**Limits:** Non-interactive runs (`claude -p` / SDK, `CLAUDE_CODE_ENTRYPOINT=sdk-cli`) are ignored; only sessions you can see show lights. Permission prompts that Claude Code reports only as a `Notification` (for example sandbox network-access prompts) show no 🟡. The *Watch Session Files* fallback still covers Claude Code without hooks and yields automatically once hooks report for a session.

---

## GitHub Copilot CLI

Installed as one drop-in file, `${COPILOT_HOME:-~/.copilot}/hooks/agent-status.json`, by [hooks/install-copilot-hooks.py](../hooks/install-copilot-hooks.py) (auto-detected when `~/.copilot` exists by `make install`; or run `make install-copilot-hooks` on its own, `ARGS="--dry-run"` previews). The file is owned by AgentStatus: an existing file with that name that is not ours is never overwritten or removed. Hooks call `agent-status hook copilot <event>`. Already-running Copilot sessions need a restart.

| Light | Copilot CLI Hook Event |
| --- | --- |
| 🟠 **Working border** | `userPromptSubmitted`, `postToolUse` |
| 🟡 **Approval** | `notification` of type `permission_prompt` *(fires only when the approval dialog is actually shown; `permissionRequest` also fires for auto-approved tools, so it is not used)* |
| 🔵 **Question** | `preToolUse` for the `ask_user` tool (limited to that tool by a matcher), or `agentStop` where the final reply ends with `?` (read from the session's `events.jsonl`) |
| 🟢 **Done** | `agentStop` |
| *(Auto-clear)* | `sessionEnd` (`/exit`, `/clear`, terminal close) clears that session's lights |

Click-to-focus works out of the box: hooks run inside your terminal, so the app, iTerm2 tab/pane, and tmux pane are captured.

**Limits:** Esc, Ctrl+C and denying a permission prompt fire no Copilot hook, so the 🟠/🟡 light stays until your next prompt or Auto-Expire. API failures show no 🔴 (Copilot only reports each retry attempt). Subagent events are ignored. Outside autopilot each prompt fires exactly one `agentStop`. In autopilot mode Copilot starts an extra turn after any reply that did not call `task_complete`, and each turn fires its own `userPromptSubmitted`/`agentStop`: the light briefly flips to 🟠 and the final turn's 🟢 replaces an earlier 🔵 or 🟢 (with a second sound/banner). Lights are therefore bumpy in autopilot; normal interactive sessions are unaffected. With assisted permissions (an LLM auto-approves requests) the 🟡 can flash for a moment before the tool runs. `copilot -p` runs are ignored (detected by the missing `COPILOT_LOADER_PID`, which is undocumented). Claude-style hooks in a repo's `.claude/settings.json` also run inside Copilot sessions, so a repo that ships `agent-status hook claude` there would be reported as Claude.

---

## OpenAI Codex CLI

Local interactive Codex CLI and terminal Codex TUI integration, developed against 0.177.4/0.178.0. Hooks in `${CODEX_HOME:-~/.codex}/hooks.json` call `agent-status hook codex`; run `/hooks` inside Codex to review/trust new or changed definitions.

> **Exact iTerm2 tab focus:** Start Codex with `codex --no-daemon`. With plain `codex`, status lights work normally, but exact-tab focus is not reliable because the shared daemon can supply a stale or another tab's ID. Shared-daemon focus is on the roadmap.

| Light | Codex Lifecycle Event |
| --- | --- |
| 🟠 **Working border** | `UserPromptSubmit` and current-turn tool/model activity, while no input is pending |
| 🟡 **Approval** | `PermissionRequest` *(immediate native event)* |
| 🔵 **Question** | `PreToolUse` for `request_user_input_async`, or a verified final reply ending in `?` |
| 🟢 **Done** | Current root rollout `task_complete` without an error or unresolved question |
| 🔴 **Failed** | Current root `task_complete.error`; a failed tool/model attempt alone is not terminal |
| *(Auto-clear)* | `Interrupt` and `SessionEnd` clear only that session |

A Codex-only coordinator combines hook metadata with a read-only watcher of the registered root transcript. `Stop` supplies final text; it does not fire a second completion alert. Commentary and final-answer messages cannot finish a turn by themselves.

**Local verification:** `make e2e-codex` builds a headless test server from the real app sources and runs the installed Codex against a local mock API and an explicit synthetic test-model catalog, with no API key required. Each scenario has its own temporary home, workspace, and terminal session. It checks actual lights, Working, root rollout completion, and completion-callback counts, including terminal API failure, recovery after a retry, structured questions and typed answers, approval rejection, interruption during tools, real subagent completion, concurrent-session isolation, terminal focus metadata, and fail-open hooks (including a real Codex turn with its status socket unavailable). Use `ARGS="--only done"` to select a scenario; full terminal, rollout, IPC, and state artifacts are saved under `.build-swiftc/e2e/artifacts/`. `make test-codex` checks the installer and harness without Codex. These tests do not exercise window rendering, sounds, notification banners, or AppleScript focus.

The harness submits prompts with bracketed paste so buffered terminal input cannot fold Enter into the pasted text and leave the prompt unsubmitted. `interrupt_during_tool` deliberately buffers input to reproduce a busy CI terminal, then verifies that the tool starts before Esc and the session stays clear beyond the command's original finish time.

Manage Codex hooks independently without rebuilding/restarting the app:

```bash
make install-codex-hooks ARGS="--dry-run"
make install-codex-hooks
make remove-codex-hooks
```

**Limits:** Requires a readable local rollout. Non-interactive `codex exec` sessions are ignored. Async question submission returns `accepted` immediately, so that result and unrelated tools cannot clear Question; an exact typed choice resolves only one unambiguously matching pending question. Direct card/free-text answer resolution and child-agent blockers remain unverified. Abrupt terminal close may skip `SessionEnd` (existing Working auto-expiry still applies). Idle transcript watchers stop after 10 minutes without file/hook activity and resume on the next hook. Desktop/IDE/cloud clients need separate verification.

---

## OpenCode V2

Auto-discovered local server plugin installed to `~/.config/opencode/plugins/agent-status/` (see [hooks/opencode/agent-status.ts](../hooks/opencode/agent-status.ts); no `opencode.json(c)` edits or npm dependencies required — run `/reload` if OpenCode is already running, or set `AGENT_STATUS_CLI` to override the CLI path):

| Light | OpenCode V2 Event |
| --- | --- |
| 🟠 **Working border** | `session.execution.started` and `session.step.started`; refreshed during long work and held while nested subagent jobs run, including their finite background work |
| 🟡 **Approval** | `permission.asked` (immediate; no guesses for auto-allowed tools) |
| 🔵 **Question** | `form.created`, or a successful final reply whose last meaningful line ends with `?` |
| 🟢 **Done** | `session.execution.succeeded` after tracked subagent jobs settle (not intermediate text or individual tool completion) |
| 🔴 **Failed** | `session.execution.failed` (retries and individual tool errors are not terminal failures) |
| *(Auto-clear)* | Work resumes, input resolves, or the session is interrupted, deleted, archived, or moved |

All commands use an explicit `opencode:<session ID>` so multiple sessions remain independent. Working refreshes every 60 seconds during long runs. Pending permissions/forms keep their attention light until resolved. Internal child sessions show input blockers without ringing for routine completion, even when their session metadata is temporarily unavailable.

Subagent jobs are tracked through `experimental.job.updated`: a child execution can succeed before its background work finishes. The parent stays Working until the job settles, then waits briefly for its final reply. Shells marked `persistent: true` do not hold subagent completion.

**Click-to-focus:** OpenCode's shared background server has no terminal environment, so a lightweight TUI companion (`tui.ts`, installed beside `index.ts` and `rpc.ts`) binds each TUI session's `TERM_PROGRAM`, `__CFBundleIdentifier`, `ITERM_SESSION_ID`, `TERM_SESSION_ID`, and `TMUX_PANE` to the server plugin (covering the session and its subagents). Sessions never opened in a TUI (desktop app, `opencode run`) remain unfocusable rather than jumping to an unrelated terminal.

The TUI rebinds on plugin reload and resumed steps. Active terminal bindings survive for up to five seconds across a server plugin reload, in process memory only, so even an instant resumed reply keeps its focus target before the RPC arrives.

On a cold start, the first Working event can precede the TUI's binding. A late binding refreshes that session's Working light immediately rather than waiting for the next heartbeat. Identical rebinds are ignored, and binding never resends Question, Approval, or completion alerts. The E2E harness checks the read-only `agent-status.bound` RPC before submitting a prompt, with a separate gated test covering late binding.

**Limits:** Local server only. The plugin observes events after loading; already-pending input or subagent jobs may need a new prompt. `experimental.job.updated` is an experimental OpenCode API, covered by unit and live integration tests.

---

## Pi Coding Agent

Auto-discovered TypeScript extension installed to `~/.pi/agent/extensions/agent-status.ts` (see [hooks/pi/agent-status.ts](../hooks/pi/agent-status.ts)). Pi runs the extension inside its own process, so the terminal focus environment (`TERM_PROGRAM`, `ITERM_SESSION_ID`, `TMUX_PANE`) reaches the CLI directly. Verified against Pi 1.12.0 (event capture from 1.10.0):

| Light | Pi Extension Event |
| --- | --- |
| 🟠 **Working border** | `agent_start` (re-sent on every automatic retry and refreshed every 60 s during a run) |
| 🟢 **Done** | `agent_settled` after a normal finish |
| 🔵 **Question** | `agent_settled` when the model's final reply asks you something (see limits) |
| 🔴 **Failed** | `agent_settled` when the last reply is an `error` (API/auth/connection after Pi's retries) or was cut off by the output-token limit (`length`) |
| *(Auto-clear)* | Esc / abort, `/quit`, `/new`, `/resume`, `/reload`, Ctrl+C, closing the terminal |

`agent_end` fires once per retry attempt, so only `agent_settled` (Pi's "nothing more will run" signal) sets Done, Question, or Failed. Only interactive sessions report: `pi -p`, JSON, and RPC runs are ignored. Install Pi from `@earendil-works/pi-coding-agent`: the deprecated `@mariozechner/pi-coding-agent` stops at 0.73.1, which has no `agent_settled`, so no final light would ever show.

**Limits:** Default Pi never asks for approval and has no built-in question UI, so 🟡 Approval does not apply, and 🔵 Question is a best-effort text check on the final reply (a question mark near the end, or phrases like "tell me which…"). A reply ending with a rhetorical question can show 🔵, and unusual phrasing can show 🟢. Cancelling an automatic retry with Esc shows 🔴 because Pi reports it like the underlying failure. A hard kill skips cleanup until `Auto-Expire`. `tmux`, nested/sub-agent Pi, and third-party approval/question packages are untested.
