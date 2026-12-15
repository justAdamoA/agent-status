#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PURGE_PREFS="no"

usage() {
    cat <<'EOF'
Usage: ./scripts/uninstall.sh [options]

Stops AgentStatus and removes the installed app, CLI, LaunchAgent, and agent hooks/extensions (agy, codex, pi, opencode, claude).

Options:
  --purge-prefs  Also delete saved preferences (position, format, size, audio settings)
  -h, --help     Show this help message
EOF
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --purge-prefs) PURGE_PREFS="yes"; shift ;;
        -h|--help)     usage; exit 0 ;;
        *)             echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

echo "Stopping AgentStatus..."
pkill -x AgentStatus 2>/dev/null || true
sleep 0.2

rm -rf "$HOME/Applications/AgentStatus.app"
rm -f "$HOME/.local/bin/agent-status"
rm -f "$HOME/Library/LaunchAgents/com.justadamoa.agent-status.plist"
rm -rf "$HOME/Library/Caches/AgentStatus"
rm -f "/tmp/agent-status-$(id -u).sock"

if [[ -f "$ROOT_DIR/hooks/install-agy-hooks.py" ]]; then
    python3 "$ROOT_DIR/hooks/install-agy-hooks.py" --remove
fi

if [[ -f "$ROOT_DIR/hooks/install-codex-hooks.py" ]]; then
    python3 "$ROOT_DIR/hooks/install-codex-hooks.py" --remove
fi

if [[ -f "$ROOT_DIR/hooks/install-claude-hooks.py" ]]; then
    # Never abort the rest of the uninstall because settings.json could not be edited (e.g. invalid JSON).
    python3 "$ROOT_DIR/hooks/install-claude-hooks.py" --remove || echo "Warning: could not remove Claude Code hooks; remove the agent-status entries from settings.json by hand." >&2
fi

PI_EXT="$HOME/.pi/agent/extensions/agent-status.ts"
if [[ -f "$PI_EXT" ]]; then
    rm -f "$PI_EXT"
    echo "Removed Pi extension from $PI_EXT"
fi

if [[ -x "$ROOT_DIR/scripts/install-opencode-plugin.sh" ]]; then
    "$ROOT_DIR/scripts/install-opencode-plugin.sh" --remove || true
fi

if [[ "$PURGE_PREFS" == "yes" ]]; then
    defaults delete com.justadamoa.agent-status 2>/dev/null || true
    echo "Deleted saved preferences."
fi

echo "AgentStatus uninstalled."
