#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PURGE_PREFS="no"
REMOVE_APP="yes"
REMOVE_AGY="yes"
REMOVE_CODEX="yes"
REMOVE_PI="yes"
REMOVE_OPENCODE="yes"
REMOVE_CLAUDE="yes"
REMOVE_COPILOT="yes"
EXPLICIT_HOOK_FLAG="no"

usage() {
    cat <<'EOF'
Usage: ./scripts/uninstall.sh [options]

Stops AgentStatus and removes the installed app, CLI, LaunchAgent, and agent hooks/extensions (agy, codex, pi, opencode, claude, copilot).

Options:
  --purge-prefs  Also delete saved preferences (position, format, size, audio settings)
  --hooks-only   Remove all AgentStatus hooks/extensions, keeping the app and CLI installed
  --agy          Remove only Antigravity (agy) hooks (keeps app and CLI)
  --codex        Remove only OpenAI Codex CLI hooks (keeps app and CLI)
  --pi           Remove only the Pi extension (keeps app and CLI)
  --opencode     Remove only the OpenCode plugin (keeps app and CLI)
  --claude       Remove only Claude Code hooks (keeps app and CLI)
  --copilot      Remove only GitHub Copilot CLI hooks (keeps app and CLI)
  -h, --help     Show this help message
EOF
}

set_explicit_hook_mode() {
    if [[ "$EXPLICIT_HOOK_FLAG" == "no" ]]; then
        EXPLICIT_HOOK_FLAG="yes"
        REMOVE_APP="no"
        REMOVE_AGY="no"
        REMOVE_CODEX="no"
        REMOVE_PI="no"
        REMOVE_OPENCODE="no"
        REMOVE_CLAUDE="no"
        REMOVE_COPILOT="no"
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --purge-prefs) PURGE_PREFS="yes"; shift ;;
        --hooks-only)  REMOVE_APP="no"; shift ;;
        --agy)         set_explicit_hook_mode; REMOVE_AGY="yes"; shift ;;
        --codex)       set_explicit_hook_mode; REMOVE_CODEX="yes"; shift ;;
        --pi)          set_explicit_hook_mode; REMOVE_PI="yes"; shift ;;
        --opencode)    set_explicit_hook_mode; REMOVE_OPENCODE="yes"; shift ;;
        --claude)      set_explicit_hook_mode; REMOVE_CLAUDE="yes"; shift ;;
        --copilot)     set_explicit_hook_mode; REMOVE_COPILOT="yes"; shift ;;
        -h|--help)     usage; exit 0 ;;
        *)             echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

if [[ "$REMOVE_APP" == "yes" ]]; then
    echo "Stopping AgentStatus..."
    pkill -x AgentStatus 2>/dev/null || true
    sleep 0.2

    rm -rf "$HOME/Applications/AgentStatus.app"
    rm -f "$HOME/.local/bin/agent-status"
    rm -f "$HOME/Library/LaunchAgents/com.justadamoa.agent-status.plist"
    rm -rf "$HOME/Library/Caches/AgentStatus"
    rm -f "/tmp/agent-status-$(id -u).sock"
fi

if [[ "$REMOVE_AGY" == "yes" && -f "$ROOT_DIR/hooks/install-agy-hooks.py" ]]; then
    python3 "$ROOT_DIR/hooks/install-agy-hooks.py" --remove
fi

if [[ "$REMOVE_CODEX" == "yes" && -f "$ROOT_DIR/hooks/install-codex-hooks.py" ]]; then
    python3 "$ROOT_DIR/hooks/install-codex-hooks.py" --remove
fi

if [[ "$REMOVE_CLAUDE" == "yes" && -f "$ROOT_DIR/hooks/install-claude-hooks.py" ]]; then
    # Never abort the rest of the uninstall because settings.json could not be edited (e.g. invalid JSON).
    python3 "$ROOT_DIR/hooks/install-claude-hooks.py" --remove || echo "Warning: could not remove Claude Code hooks; remove the agent-status entries from settings.json by hand." >&2
fi

if [[ "$REMOVE_COPILOT" == "yes" && -f "$ROOT_DIR/hooks/install-copilot-hooks.py" ]]; then
    # A foreign file with our name is left alone; never abort the rest of the uninstall.
    python3 "$ROOT_DIR/hooks/install-copilot-hooks.py" --remove || echo "Warning: could not remove Copilot CLI hooks; delete ~/.copilot/hooks/agent-status.json by hand." >&2
fi

if [[ "$REMOVE_PI" == "yes" ]]; then
    PI_EXT="$HOME/.pi/agent/extensions/agent-status.ts"
    if [[ -f "$PI_EXT" ]]; then
        rm -f "$PI_EXT"
        echo "Removed Pi extension from $PI_EXT"
    fi
fi

if [[ "$REMOVE_OPENCODE" == "yes" && -x "$ROOT_DIR/scripts/install-opencode-plugin.sh" ]]; then
    AGENT_STATUS_FROM_INSTALLER=1 "$ROOT_DIR/scripts/install-opencode-plugin.sh" --remove || true
fi

if [[ "$PURGE_PREFS" == "yes" ]]; then
    defaults delete com.justadamoa.agent-status 2>/dev/null || true
    echo "Deleted saved preferences."
fi

if [[ "$REMOVE_APP" == "yes" ]]; then
    echo "AgentStatus uninstalled."
else
    echo "Selected AgentStatus hooks removed."
fi
