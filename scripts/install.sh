#!/usr/bin/env bash
set -euo pipefail

ROOT_DIR="$(cd "$(dirname "$0")/.." && pwd)"
INSTALL_AGY="auto"
INSTALL_CODEX="auto"
INSTALL_PI="auto"
INSTALL_OPENCODE="auto"
INSTALL_CLAUDE="auto"
INSTALL_COPILOT="auto"
LAUNCH_APP="yes"
SKIP_BUILD="no"
EXPLICIT_HOOK_FLAG="no"

usage() {
    cat <<'EOF'
Usage: ./scripts/install.sh [options]

Builds and installs AgentStatus.app (~/Applications) and the agent-status CLI (~/.local/bin).
By default, auto-detects installed agent harnesses (~/.gemini, ~/.codex, ~/.pi, ~/.config/opencode, ~/.claude, ~/.copilot) and wires up their hooks.
For Claude Code this adds hooks to settings.json (backup made once; undo with: make remove-claude-hooks).

Options:
  --agy          Install Antigravity (agy) global hooks (~/.gemini/config/hooks.json)
  --codex        Install OpenAI Codex CLI hooks (~/.codex/hooks.json)
  --pi           Install Pi coding agent extension (~/.pi/agent/extensions/agent-status.ts)
  --opencode     Install OpenCode V2 plugin (~/.config/opencode/plugins/agent-status/index.ts)
  --claude       Install Claude Code hooks (${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json; backup made once)
  --copilot      Install GitHub Copilot CLI hooks (${COPILOT_HOME:-~/.copilot}/hooks/agent-status.json)
  --all-hooks    Install hooks/extensions for all supported agents (agy, codex, pi, opencode, claude, copilot)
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
        INSTALL_COPILOT="no"
    fi
}

while [[ $# -gt 0 ]]; do
    case "$1" in
        --agy)       set_explicit_hook_mode; INSTALL_AGY="yes"; shift ;;
        --codex)     set_explicit_hook_mode; INSTALL_CODEX="yes"; shift ;;
        --pi)        set_explicit_hook_mode; INSTALL_PI="yes"; shift ;;
        --opencode)  set_explicit_hook_mode; INSTALL_OPENCODE="yes"; shift ;;
        --claude)    set_explicit_hook_mode; INSTALL_CLAUDE="yes"; shift ;;
        --copilot)   set_explicit_hook_mode; INSTALL_COPILOT="yes"; shift ;;
        --all-hooks) EXPLICIT_HOOK_FLAG="yes"; INSTALL_AGY="yes"; INSTALL_CODEX="yes"; INSTALL_PI="yes"; INSTALL_OPENCODE="yes"; INSTALL_CLAUDE="yes"; INSTALL_COPILOT="yes"; shift ;;
        --no-hooks)  EXPLICIT_HOOK_FLAG="yes"; INSTALL_AGY="no"; INSTALL_CODEX="no"; INSTALL_PI="no"; INSTALL_OPENCODE="no"; INSTALL_CLAUDE="no"; INSTALL_COPILOT="no"; shift ;;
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
HOOKS_HEADER_PRINTED="no"

log_hook() {
    if [[ "$HOOKS_HEADER_PRINTED" == "no" ]]; then
        echo ""
        echo "Configuring hooks:"
        HOOKS_HEADER_PRINTED="yes"
    fi
    local tag="[$1]"
    printf '  %-10s %s\n' "$tag" "$2"
}

if [[ "$INSTALL_AGY" == "yes" || ( "$INSTALL_AGY" == "auto" && -d "$HOME/.gemini" ) ]]; then
    agy_out="$(python3 "$ROOT_DIR/hooks/install-agy-hooks.py" "$HOME/.local/bin/agent-status")"
    if [[ "$agy_out" == *"already up to date"* ]]; then
        log_hook "agy" "Already up to date ($HOME/.gemini/config/hooks.json)"
    else
        log_hook "agy" "Installed hooks ($HOME/.gemini/config/hooks.json)"
    fi
    INSTALLED_HOOKS+=("agy")
fi

CODEX_DIR="${CODEX_HOME:-$HOME/.codex}"
if [[ "$INSTALL_CODEX" == "yes" || ( "$INSTALL_CODEX" == "auto" && -d "$CODEX_DIR" ) ]]; then
    codex_out="$(python3 "$ROOT_DIR/hooks/install-codex-hooks.py" "$HOME/.local/bin/agent-status")"
    if [[ "$codex_out" == *"already up to date"* ]]; then
        log_hook "codex" "Already up to date ($CODEX_DIR/hooks.json)"
    else
        log_hook "codex" "Installed hooks ($CODEX_DIR/hooks.json)"
    fi
    INSTALLED_HOOKS+=("codex")
fi

PI_EXT_DIR="$HOME/.pi/agent/extensions"
if [[ "$INSTALL_PI" == "yes" || ( "$INSTALL_PI" == "auto" && -d "$HOME/.pi" ) ]]; then
    mkdir -p "$PI_EXT_DIR"
    if cmp -s "$ROOT_DIR/hooks/pi/agent-status.ts" "$PI_EXT_DIR/agent-status.ts" 2>/dev/null; then
        log_hook "pi" "Already up to date ($PI_EXT_DIR/agent-status.ts)"
    else
        cp "$ROOT_DIR/hooks/pi/agent-status.ts" "$PI_EXT_DIR/agent-status.ts"
        log_hook "pi" "Installed extension ($PI_EXT_DIR/agent-status.ts)"
    fi
    INSTALLED_HOOKS+=("pi")
fi

OPENCODE_DIR="${XDG_CONFIG_HOME:-$HOME/.config}/opencode"
if [[ "$INSTALL_OPENCODE" == "yes" || ( "$INSTALL_OPENCODE" == "auto" && -d "$OPENCODE_DIR" ) ]]; then
    opencode_out="$(AGENT_STATUS_FROM_INSTALLER=1 AGENT_STATUS_CLI="$HOME/.local/bin/agent-status" "$ROOT_DIR/scripts/install-opencode-plugin.sh")"
    if [[ "$opencode_out" == *"already installed"* ]]; then
        log_hook "opencode" "Already up to date ($OPENCODE_DIR/plugins/agent-status)"
    else
        log_hook "opencode" "Installed plugin ($OPENCODE_DIR/plugins/agent-status)"
    fi
    INSTALLED_HOOKS+=("opencode")
fi

CLAUDE_DIR="${CLAUDE_CONFIG_DIR:-$HOME/.claude}"
if [[ "$INSTALL_CLAUDE" == "yes" ]]; then
    claude_out="$(python3 "$ROOT_DIR/hooks/install-claude-hooks.py" "$HOME/.local/bin/agent-status")"
    if [[ "$claude_out" == *"already up to date"* ]]; then
        log_hook "claude" "Already up to date ($CLAUDE_DIR/settings.json)"
    else
        log_hook "claude" "Installed hooks ($CLAUDE_DIR/settings.json)"
    fi
    INSTALLED_HOOKS+=("claude")
elif [[ "$INSTALL_CLAUDE" == "auto" && -d "$CLAUDE_DIR" ]]; then
    # settings.json is the user's own file: if it cannot be edited safely (e.g. invalid JSON), warn and keep going.
    if claude_out="$(python3 "$ROOT_DIR/hooks/install-claude-hooks.py" "$HOME/.local/bin/agent-status")"; then
        if [[ "$claude_out" == *"already up to date"* ]]; then
            log_hook "claude" "Already up to date ($CLAUDE_DIR/settings.json)"
        else
            log_hook "claude" "Installed hooks ($CLAUDE_DIR/settings.json)"
        fi
        INSTALLED_HOOKS+=("claude")
    else
        log_hook "claude" "Skipped ($CLAUDE_DIR/settings.json left untouched; fix it, then run: make install-claude-hooks)" >&2
    fi
fi

COPILOT_DIR="${COPILOT_HOME:-$HOME/.copilot}"
if [[ "$INSTALL_COPILOT" == "yes" ]]; then
    copilot_out="$(python3 "$ROOT_DIR/hooks/install-copilot-hooks.py" "$HOME/.local/bin/agent-status")"
    if [[ "$copilot_out" == *"already up to date"* ]]; then
        log_hook "copilot" "Already up to date ($COPILOT_DIR/hooks/agent-status.json)"
    else
        log_hook "copilot" "Installed hooks ($COPILOT_DIR/hooks/agent-status.json)"
    fi
    INSTALLED_HOOKS+=("copilot")
elif [[ "$INSTALL_COPILOT" == "auto" && -d "$COPILOT_DIR" ]]; then
    # The drop-in file is ours alone; if a foreign file occupies the name, warn and keep going.
    if copilot_out="$(python3 "$ROOT_DIR/hooks/install-copilot-hooks.py" "$HOME/.local/bin/agent-status")"; then
        if [[ "$copilot_out" == *"already up to date"* ]]; then
            log_hook "copilot" "Already up to date ($COPILOT_DIR/hooks/agent-status.json)"
        else
            log_hook "copilot" "Installed hooks ($COPILOT_DIR/hooks/agent-status.json)"
        fi
        INSTALLED_HOOKS+=("copilot")
    else
        log_hook "copilot" "Skipped ($COPILOT_DIR/hooks/agent-status.json left untouched; fix it, then run: make install-copilot-hooks)" >&2
    fi
fi

echo ""
echo "Installed AgentStatus:"
echo "  App:   $HOME/Applications/AgentStatus.app"
echo "  CLI:   $HOME/.local/bin/agent-status"
if [[ ${#INSTALLED_HOOKS[@]} -eq 0 ]]; then
    echo "  Hooks: none (pass --agy, --codex, --pi, --opencode, --claude, --copilot, or --all-hooks to install)"
else
    hooks_list=""
    for h in "${INSTALLED_HOOKS[@]}"; do
        if [[ -z "$hooks_list" ]]; then
            hooks_list="$h"
        else
            hooks_list="$hooks_list, $h"
        fi
    done
    echo "  Hooks: $hooks_list"
    echo ""
    echo "Note: Remove any hook anytime with: agent-status uninstall --<agy|codex|pi|opencode|claude|copilot>"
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
