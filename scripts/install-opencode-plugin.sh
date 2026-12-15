#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/plugins/agent-status"
SOURCE="$ROOT_DIR/hooks/opencode/agent-status.ts"
DEST="$PLUGIN_DIR/index.ts"
MARKER='// AgentStatus OpenCode V2 plugin. Managed by scripts/install-opencode-plugin.sh.'
REMOVE=0

case "${1:-}" in
    --remove) REMOVE=1 ;;
    -h|--help)
        echo "Usage: $0 [--remove]"
        echo "Install/remove only the OpenCode plugin. Does not change AgentStatus or Antigravity."
        exit 0 ;;
    '') ;;
    *) echo "Unknown option: $1" >&2; exit 2 ;;
esac
if [[ $# -gt 1 ]]; then
    echo "Expected at most one option." >&2
    exit 2
fi

# Refuse symlinked ancestors so installation cannot escape the selected config tree.
path="$PLUGIN_DIR"
while [[ "$path" != / && "$path" != . ]]; do
    if [[ -L "$path" ]]; then
        echo "Refusing symlinked plugin path: $path" >&2
        exit 1
    fi
    path="$(dirname "$path")"
done
if [[ -L "$DEST" || ( -e "$DEST" && ! -f "$DEST" ) ]]; then
    echo "Refusing non-regular plugin file: $DEST" >&2
    exit 1
fi
if [[ -f "$DEST" && "$(head -n 1 "$DEST")" != "$MARKER" ]]; then
    echo "Refusing to overwrite/remove an unmanaged plugin: $DEST" >&2
    exit 1
fi

if [[ "$REMOVE" -eq 0 ]]; then
    CLI="${AGENT_STATUS_CLI:-$HOME/.local/bin/agent-status}"
    if [[ ! -x "$CLI" ]]; then
        echo "Existing agent-status CLI not found: $CLI. Install it separately first." >&2
        exit 1
    fi
    if [[ -f "$DEST" ]] && cmp -s "$SOURCE" "$DEST"; then
        echo "OpenCode plugin already installed: $DEST"
        exit 0
    fi
elif [[ ! -f "$DEST" ]]; then
    echo "OpenCode plugin not installed: $DEST"
    exit 0
fi

if [[ -f "$DEST" ]]; then
    BACKUP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agent-status-opencode-backup.XXXXXX")"
    cp -p "$DEST" "$BACKUP_DIR/index.ts"
    echo "Previous plugin backed up: $BACKUP_DIR/index.ts"
fi

if [[ "$REMOVE" -eq 1 ]]; then
    rm "$DEST"
    echo "Removed only OpenCode plugin: $DEST"
else
    mkdir -p "$PLUGIN_DIR"
    TEMP_FILE="$(mktemp "$PLUGIN_DIR/.index.ts.XXXXXX")"
    trap 'rm -f "$TEMP_FILE"' EXIT
    cp "$SOURCE" "$TEMP_FILE"
    chmod 644 "$TEMP_FILE"
    mv "$TEMP_FILE" "$DEST"
    echo "Installed only OpenCode plugin: $DEST"
fi
echo "OpenCode watches plugins; use /reload if needed. Antigravity and app binaries were not changed."
