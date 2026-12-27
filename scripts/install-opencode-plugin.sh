#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
PLUGIN_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode/plugins/agent-status"
SOURCE_DIR="$ROOT_DIR/hooks/opencode"
# source name:installed name (index.ts is the server part, tui.ts the TUI part, rpc.ts their shared contract)
FILES=(agent-status.ts:index.ts rpc.ts:rpc.ts tui.ts:tui.ts)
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
for entry in "${FILES[@]}"; do
    dest="$PLUGIN_DIR/${entry#*:}"
    if [[ -L "$dest" || ( -e "$dest" && ! -f "$dest" ) ]]; then
        echo "Refusing non-regular plugin file: $dest" >&2
        exit 1
    fi
    if [[ -f "$dest" && "$(head -n 1 "$dest")" != "$MARKER" ]]; then
        echo "Refusing to overwrite/remove an unmanaged plugin: $dest" >&2
        exit 1
    fi
done

if [[ "$REMOVE" -eq 0 ]]; then
    CLI="${AGENT_STATUS_CLI:-$HOME/.local/bin/agent-status}"
    if [[ ! -x "$CLI" ]]; then
        echo "Existing agent-status CLI not found: $CLI. Install it separately first." >&2
        exit 1
    fi
    current=1
    for entry in "${FILES[@]}"; do
        if ! cmp -s "$SOURCE_DIR/${entry%%:*}" "$PLUGIN_DIR/${entry#*:}" 2>/dev/null; then
            current=0
        fi
    done
    if [[ "$current" -eq 1 ]]; then
        echo "OpenCode plugin already installed: $PLUGIN_DIR"
        exit 0
    fi
else
    present=0
    for entry in "${FILES[@]}"; do
        if [[ -f "$PLUGIN_DIR/${entry#*:}" ]]; then
            present=1
        fi
    done
    if [[ "$present" -eq 0 ]]; then
        echo "OpenCode plugin not installed: $PLUGIN_DIR"
        exit 0
    fi
fi

for entry in "${FILES[@]}"; do
    dest="$PLUGIN_DIR/${entry#*:}"
    [[ -f "$dest" ]] || continue
    if [[ -z "${BACKUP_DIR:-}" ]]; then
        BACKUP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agent-status-opencode-backup.XXXXXX")"
        echo "Previous plugin backed up: $BACKUP_DIR"
    fi
    cp -p "$dest" "$BACKUP_DIR/${entry#*:}"
done

if [[ "$REMOVE" -eq 1 ]]; then
    for entry in "${FILES[@]}"; do
        rm -f "$PLUGIN_DIR/${entry#*:}"
    done
    echo "Removed only OpenCode plugin: $PLUGIN_DIR"
else
    mkdir -p "$PLUGIN_DIR"
    TEMP_FILE=""
    trap 'rm -f "$TEMP_FILE"' EXIT
    for entry in "${FILES[@]}"; do
        TEMP_FILE="$(mktemp "$PLUGIN_DIR/.install.XXXXXX")"
        cp "$SOURCE_DIR/${entry%%:*}" "$TEMP_FILE"
        chmod 644 "$TEMP_FILE"
        mv "$TEMP_FILE" "$PLUGIN_DIR/${entry#*:}"
    done
    echo "Installed only OpenCode plugin: $PLUGIN_DIR"
fi
if [[ "${AGENT_STATUS_FROM_INSTALLER:-0}" != "1" ]]; then
    echo "OpenCode watches plugins; use /reload if needed. Antigravity and app binaries were not changed."
fi
