#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_AGY="auto"
INSTALL_CODEX="auto"
INSTALL_PI="auto"
INSTALL_OPENCODE="auto"
INSTALL_CLAUDE="auto"
LAUNCH_APP="yes"
SKIP_BUILD="no"
EXPLICIT_HOOK_FLAG="no"

usage() {
    cat <<'EOF'
Usage: ./scripts/install.sh [options]

Builds and installs AgentStatus.app (~/Applications) and the agent-status CLI (~/.local/bin).
By default, auto-detects installed agent harnesses (~/.gemini, ~/.codex, ~/.pi, ~/.config/opencode, ~/.claude) and wires up their hooks.
For Claude Code this adds hooks to settings.json (backup made once; undo with: make remove-claude-hooks).

Options:
  --agy          Install Antigravity (agy) global hooks (~/.gemini/config/hooks.json)
  --codex        Install OpenAI Codex CLI hooks (~/.codex/hooks.json)
  --pi           Install Pi coding agent extension (~/.pi/agent/extensions/agent-status.ts)
  --opencode     Install OpenCode V2 plugin (~/.config/opencode/plugins/agent-status/index.ts)
  --claude       Install Claude Code hooks (${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json; backup made once)
  --all-hooks    Install hooks/extensions for all supported agents (agy, codex, pi, opencode, claude)
  --no-hooks     Install the app and CLI only (skip all agent hook setup)
  --no-launch    Install without launching AgentStatus.app
  --no-build     Skip rebuilding if dist/ already exists
  -h, --help     Show this help message
EOF
}

set_explicit_hook_mode() {
    if [[ "$EXPLICIT_HOOK_FLAG" == "no" ]]; then
        EXPLICIT_HOOK_FLAG="yes"
        INSTALL_AGY="no"
        INSTALL_CODEX="no"
        INSTALL_PI="no"
        INSTALL_OPENCODE="no"
        INSTALL_CLAUDE="no"
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --agy)       set_explicit_hook_mode; INSTALL_AGY="yes"; shift ;;
        --codex)     set_explicit_hook_mode; INSTALL_CODEX="yes"; shift ;;
        --pi)        set_explicit_hook_mode; INSTALL_PI="yes"; shift ;;
        --opencode)  set_explicit_hook_mode; INSTALL_OPENCODE="yes"; shift ;;
        --claude)    set_explicit_hook_mode; INSTALL_CLAUDE="yes"; shift ;;
        --all-hooks) EXPLICIT_HOOK_FLAG="yes"; INSTALL_AGY="yes"; INSTALL_CODEX="yes"; INSTALL_PI="yes"; INSTALL_OPENCODE="yes"; INSTALL_CLAUDE="yes"; shift ;;
        --no-hooks)  EXPLICIT_HOOK_FLAG="yes"; INSTALL_AGY="no"; INSTALL_CODEX="no"; INSTALL_PI="no"; INSTALL_OPENCODE="no"; INSTALL_CLAUDE="no"; shift ;;
        --no-launch) LAUNCH_APP="no"; shift ;;
        --no-build)  SKIP_BUILD="yes"; shift ;;
        -h|--help)   usage; exit 0 ;;
        *)           echo "Unknown option: $1" >&2; usage >&2; exit 2 ;;
    esac
done

# 1. Verify macOS and Swift compiler
if [[ "$(uname -s)" != "Darwin" ]]; then
    echo "Error: AgentStatus is a macOS application." >&2
    exit 1
fi
if ! command -v swiftc >/dev/null 2>&1; then
    echo "Error: swiftc not found. Install Apple Command Line Tools with: xcode-select --install" >&2
    exit 1
fi

# 2. Build fresh binaries
if [[ "$SKIP_BUILD" != "yes" || ! -d "$ROOT_DIR/dist/AgentStatus.app" || ! -x "$ROOT_DIR/dist/agent-status" ]]; then
    "$ROOT_DIR/scripts/build-app.sh"
fi

# 3. Install CLI to ~/.local/bin/agent-status (atomic replace so self-updates never overwrite an in-use inode)
mkdir -p "$HOME/.local/bin"
cp "$ROOT_DIR/dist/agent-status" "$HOME/.local/bin/agent-status.tmp.$$"
chmod +x "$HOME/.local/bin/agent-status.tmp.$$"
mv -f "$HOME/.local/bin/agent-status.tmp.$$" "$HOME/.local/bin/agent-status"

# 4. Install app bundle to ~/Applications/AgentStatus.app
mkdir -p "$HOME/Applications"
pkill -x AgentStatus 2>/dev/null || true
sleep 0.2
rm -rf "$HOME/Applications/AgentStatus.app"
cp -R "$ROOT_DIR/dist/AgentStatus.app" "$HOME/Applications/AgentStatus.app"
/System/Library/Frameworks/CoreServices.framework/Frameworks/LaunchServices.framework/Support/lsregister -f "$HOME/Applications/AgentStatus.app" 2>/dev/null || true

# 5. Optional agent hook/extension installation
INSTALLED_HOOKS=()

if [[ "$INSTALL_AGY" == "yes" || ( "$INSTALL_AGY" == "auto" && -d "$HOME/.gemini" ) ]]; then
    python3 "$ROOT_DIR/hooks/install-agy-hooks.py" "$HOME/.local/bin/agent-status"
    INSTALLED_HOOKS+=("agy ($HOME/.gemini/config/hooks.json)")
fi

CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
if [[ "$INSTALL_CODEX" == "yes" || ( "$INSTALL_CODEX" == "auto" && -d "$CODEX_DIR" ) ]]; then
    python3 "$ROOT_DIR/hooks/install-codex-hooks.py" "$HOME/.local/bin/agent-status"
    INSTALLED_HOOKS+=("codex ($CODEX_DIR/hooks.json)")
fi

PI_EXT_DIR="$HOME/.pi/agent/extensions"
if [[ "$INSTALL_PI" == "yes" || ( "$INSTALL_PI" == "auto" && -d "$HOME/.pi" ) ]]; then
    mkdir -p "$PI_EXT_DIR"
    cp "$ROOT_DIR/hooks/pi/agent-status.ts" "$PI_EXT_DIR/agent-status.ts"
    echo "Installed Pi extension into $PI_EXT_DIR/agent-status.ts"
    INSTALLED_HOOKS+=("pi ($PI_EXT_DIR/agent-status.ts)")
fi

OPENCODE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
if [[ "$INSTALL_OPENCODE" == "yes" || ( "$INSTALL_OPENCODE" == "auto" && -d "$OPENCODE_DIR" ) ]]; then
    AGENT_STATUS_CLI="$HOME/.local/bin/agent-status" "$ROOT_DIR/scripts/install-opencode-plugin.sh"
    INSTALLED_HOOKS+=("opencode ($OPENCODE_DIR/plugins/agent-status/index.ts)")
fi

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
if [[ "$INSTALL_CLAUDE" == "yes" ]]; then
    python3 "$ROOT_DIR/hooks/install-claude-hooks.py" "$HOME/.local/bin/agent-status"
    INSTALLED_HOOKS+=("claude ($CLAUDE_DIR/settings.json)")
elif [[ "$INSTALL_CLAUDE" == "auto" && -d "$CLAUDE_DIR" ]]; then
    # settings.json is the user's own file: if it cannot be edited safely (e.g. invalid JSON), warn and keep going.
    if python3 "$ROOT_DIR/hooks/install-claude-hooks.py" "$HOME/.local/bin/agent-status"; then
        INSTALLED_HOOKS+=("claude ($CLAUDE_DIR/settings.json)")
        echo "Note: Claude Code hooks were added to $CLAUDE_DIR/settings.json; undo with: agent-status uninstall --claude"
    else
        echo "Warning: Claude Code hooks skipped (settings.json left untouched). Fix it, then run: make install-claude-hooks" >&2
    fi
fi

echo ""
echo "Installed AgentStatus:"
echo "  App:   $HOME/Applications/AgentStatus.app"
echo "  CLI:   $HOME/.local/bin/agent-status"
if [[ ${#INSTALLED_HOOKS[@]} -eq 0 ]]; then
    echo "  Hooks: none (pass --agy, --codex, --pi, --opencode, --claude, or --all-hooks to install)"
else
    for h in "${INSTALLED_HOOKS[@]}"; do
        echo "  Hook:  $h"
    done
fi

# Remind user if ~/.local/bin is not in PATH
case ":$PATH:" in
    *":$HOME/.local/bin:"*) ;;
    *)
        echo ""
        echo "Note: ~/.local/bin is not in your PATH. Add this to your ~/.zshrc to run 'agent-status' directly:"
        echo "  export PATH=\"\$HOME/.local/bin:\$PATH\""
        ;;
esac

if [[ "$LAUNCH_APP" == "yes" ]]; then
    echo ""
    echo "Launching AgentStatus..."
    open "$HOME/Applications/AgentStatus.app"
fi
