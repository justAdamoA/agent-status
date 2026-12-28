# Installation & Permissions

[← Back to README](../README.md)

## Requirements

- **macOS 14 (Sonoma)** or later (Apple Silicon or Intel)
- **Apple Command Line Tools** (`xcode-select --install`) — provides `swiftc` and `python3`. The full Xcode app is **not** required, and `python3` is only used by the optional `agy`, Codex, Claude Code, and Copilot CLI hook installers (never at runtime).

## Quick Install

### One-line install (recommended)

```bash
curl -fsSL https://agentstatus.app/install.sh | bash
```

Pass any installer flags after `--`:

```bash
# Install app + CLI only (skip all hooks)
curl -fsSL https://agentstatus.app/install.sh | bash -s -- --no-hooks

# Install from main instead of the latest release tag
curl -fsSL https://agentstatus.app/install.sh | bash -s -- --ref main
```

### Homebrew

```bash
brew install justadamoa/tap/agent-status
```

Homebrew installs the `agent-status` CLI into your `PATH` and places `AgentStatus.app` inside the Homebrew prefix (Homebrew's sandbox does not edit files in `$HOME` during `brew install`). To finish setup:

```bash
# Wire up hooks for detected agents (supports --agy, --codex, --pi, --opencode, --claude, --copilot, --all-hooks)
"$(brew --prefix agent-status)/share/agent-status/setup-hooks.sh"

# Optionally link into ~/Applications for Spotlight, then launch
mkdir -p ~/Applications
ln -sf "$(brew --prefix agent-status)/AgentStatus.app" ~/Applications/AgentStatus.app
open "$(brew --prefix agent-status)/AgentStatus.app"
```

Upgrade anytime with `brew upgrade agent-status`. To uninstall, remove hooks first if desired (`"$(brew --prefix agent-status)/share/agent-status/setup-hooks.sh" --remove`), then run `brew uninstall agent-status`.

### Or install from a local git clone

```bash
git clone https://github.com/justadamoa/agent-status.git
cd agent-status
make install   # or: mise run install
```

Both flows compile native release binaries locally (avoiding macOS Gatekeeper quarantine warnings) and install:

- `~/Applications/AgentStatus.app`
- `~/.local/bin/agent-status`
- Hooks/plugins **only for the tools already detected on your Mac**:
  - **Antigravity (`agy`)** — `~/.gemini/config/hooks.json` *(if `~/.gemini` exists)*
  - **OpenCode V2** — `~/.config/opencode/plugins/agent-status/` *(if `~/.config/opencode` exists)*
  - **OpenAI Codex CLI** — `~/.codex/hooks.json` *(if `~/.codex` exists)*
  - **Pi** — `~/.pi/agent/extensions/agent-status.ts` *(if `~/.pi` exists)*
  - **Claude Code** — `~/.claude/settings.json` *(if `~/.claude` or `$CLAUDE_CONFIG_DIR` exists)*
  - **GitHub Copilot CLI** — `~/.copilot/hooks/agent-status.json` *(if `~/.copilot` or `$COPILOT_HOME` exists; a single drop-in file that only AgentStatus owns)*

Claude Code's hooks live in your own `settings.json`, so the installer only merges its own entries, keeps a one-time backup, and never touches an invalid JSON file (it warns and the rest of the install continues). Remove just Claude hooks anytime with `agent-status uninstall --claude`, or preview from a local clone with `make install-claude-hooks ARGS="--dry-run"`.

Finally, `install.sh` / `make install` launches `AgentStatus.app`.

## Updating

Update an existing installation to the latest GitHub Release anytime:

```bash
agent-status update              # Download latest release, rebuild, reinstall, and relaunch
agent-status update --check      # Check for a newer version without installing
agent-status update --force      # Reinstall even if already on the latest version
agent-status update --ref main   # Install the latest commit on main
agent-status version             # Print installed version
```

`agent-status update` also accepts `--no-hooks`, `--all-hooks`, `--no-launch`, and per-agent flags (`--agy`, `--codex`, `--pi`, `--opencode`, `--claude`, `--copilot`).

## Choosing What to Install

You don't need to install every integration — pick whichever flow fits:

```bash
# 1. Recommended: auto-detect and wire up only tools you already have
make install                                  # or: mise run install

# 2. Pick only specific tools (combine any of --agy, --opencode, --codex, --pi, --claude, --copilot)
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

# 7. Add or remove just the Codex hooks (edits ~/.codex/hooks.json; no rebuild or app restart)
make install-codex-hooks ARGS="--dry-run"
make install-codex-hooks
make remove-codex-hooks

# 8. Add or remove just the GitHub Copilot CLI hooks (one drop-in file, ~/.copilot/hooks/agent-status.json)
make install-copilot-hooks ARGS="--dry-run"
make install-copilot-hooks                    # or: mise run install:copilot
make remove-copilot-hooks                     # or: mise run remove:copilot
```

Other flags:

- `--no-launch` — skip launching `AgentStatus.app` after install
- `--all-hooks` / `make install-all-hooks` — force-install hooks for all 6 integrations even if their config directories don't exist yet

## Uninstall

Works directly from the CLI (offline, no git clone needed):

```bash
agent-status uninstall               # Remove app, CLI, LaunchAgent, and all managed hooks/plugins
agent-status uninstall --purge-prefs # Also delete saved preferences
agent-status uninstall --hooks-only  # Remove all hooks/plugins, keep the app and CLI
agent-status uninstall --claude      # Remove only Claude Code hooks (also: --codex, --agy, --opencode, --pi, --copilot)
```

From a local git clone, `make uninstall` / `make uninstall-purge` (or `mise run uninstall`) invoke the same script.

## Click-to-Focus & macOS Permissions

When an agent triggers a light, `agent-status` captures the terminal/IDE identity from the process environment (`__CFBundleIdentifier`, `TERM_PROGRAM`, `ITERM_SESSION_ID`, `TMUX_PANE`):

- **iTerm2:** Jumps straight to the **exact window, tab, and split pane** via Apple Events (`osascript`).
- **tmux:** Selects the **exact window and pane** via the `tmux` CLI and activates the host terminal app (no macOS permissions required).
- **All other terminals & IDEs:** Brings the **host application** to the front via AppKit (`NSRunningApplication.activate`; no macOS permissions required).

### Enabling Exact Tab/Pane Focus in iTerm2

Because selecting a specific tab or split pane inside iTerm2 uses an Apple Event, macOS requires a one-time Automation grant:

1. Open **System Settings → Privacy & Security → Automation**.
2. Find **AgentStatus** and toggle **iTerm2** **ON**.

Without this permission, clicking a light still brings iTerm2 to the front, but falls back to whichever tab is already active.

> **Tip after rebuilding:** Because locally built copies of `AgentStatus.app` are ad-hoc signed, rebuilding via `make install` can occasionally invalidate macOS's saved Automation grant. If iTerm2 stops jumping to the exact tab after an update, re-toggle it in **System Settings → Privacy & Security → Automation** (or run `tccutil reset AppleEvents com.justadamoa.agent-status` to trigger a fresh prompt).
