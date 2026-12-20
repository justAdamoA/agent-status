#!/usr/bin/env bash
set -euo pipefail

# One-line installer for AgentStatus:
#   curl -fsSL https://raw.githubusercontent.com/justadamoa/agent-status/main/install.sh | bash
#
# Pass installer flags after `--`:
#   curl -fsSL https://raw.githubusercontent.com/justadamoa/agent-status/main/install.sh | bash -s -- --no-hooks
#   curl -fsSL https://raw.githubusercontent.com/justadamoa/agent-status/main/install.sh | bash -s -- --ref main

TMP_DIR=""

cleanup() {
    if [[ -n "$TMP_DIR" && -d "$TMP_DIR" ]]; then
        rm -rf "$TMP_DIR"
    fi
}
trap cleanup EXIT

usage() {
    cat <<'EOF'
Usage: install.sh [options]

Downloads the latest AgentStatus release (falling back to main), builds native binaries locally,
and installs AgentStatus.app (~/Applications), agent-status CLI (~/.local/bin), and auto-detected hooks.

Options:
  --ref <tag|branch>   Install a specific release tag or branch (default: latest release)
  --version <tag>      Alias for --ref
  --repo <owner/name>  GitHub repository (default: justadamoa/agent-status)
  -h, --help           Show this help message

All other flags (--agy, --codex, --pi, --opencode, --claude, --all-hooks, --no-hooks, --no-launch)
are forwarded directly to scripts/install.sh.
EOF
}

resolve_latest_ref() {
    local repo="$1"
    local url="https://github.com/${repo}/releases/latest"
    local effective_url
    effective_url="$(curl -fsSL -o /dev/null -w '%{url_effective}' "$url")"
    if [[ "$effective_url" == *"/releases/tag/"* ]]; then
        local tag="${effective_url##*/releases/tag/}"
        tag="${tag%%\?*}"
        tag="${tag%%#*}"
        tag="${tag%/}"
        if [[ -n "$tag" ]]; then
            printf '%s\n' "$tag"
            return 0
        fi
    fi
    printf 'main\n'
}

main() {
    local repo="${AGENT_STATUS_REPO:-justadamoa/agent-status}"
    local ref="${AGENT_STATUS_REF:-}"
    local passthrough=()

    while [[ $# -gt 0 ]]; do
        case "$1" in
            --ref|--version)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: $1 requires a value." >&2
                    exit 2
                fi
                ref="$2"
                shift 2
                ;;
            --repo)
                if [[ $# -lt 2 || -z "$2" ]]; then
                    echo "Error: --repo requires a value." >&2
                    exit 2
                fi
                repo="$2"
                shift 2
                ;;
            -h|--help)
                usage
                exit 0
                ;;
            *)
                passthrough+=("$1")
                shift
                ;;
        esac
    done

    if [[ "$(uname -s)" != "Darwin" ]]; then
        echo "Error: AgentStatus is a macOS application." >&2
        exit 1
    fi
    if ! command -v swiftc >/dev/null 2>&1; then
        echo "Error: swiftc not found. Install Apple Command Line Tools with: xcode-select --install" >&2
        exit 1
    fi
    if ! command -v curl >/dev/null 2>&1 || ! command -v tar >/dev/null 2>&1; then
        echo "Error: curl and tar are required to install AgentStatus." >&2
        exit 1
    fi

    if [[ -z "$ref" ]]; then
        echo "Checking latest AgentStatus release..."
        ref="$(resolve_latest_ref "$repo")"
    fi

    local tarball_url="${AGENT_STATUS_TARBALL_URL:-https://github.com/${repo}/archive/${ref}.tar.gz}"

    TMP_DIR="$(mktemp -d "${TMPDIR:-/tmp}/agent-status-install.XXXXXX")"
    local tarball="$TMP_DIR/source.tar.gz"
    local src_dir="$TMP_DIR/src"
    mkdir -p "$src_dir"

    echo "Downloading AgentStatus (${ref})..."
    curl -fsSL -o "$tarball" "$tarball_url"
    tar -xzf "$tarball" -C "$src_dir" --strip-components=1

    if [[ ! -f "$src_dir/scripts/install.sh" ]]; then
        echo "Error: downloaded archive is missing scripts/install.sh." >&2
        exit 1
    fi

    local build_version="$ref"
    if [[ "$ref" =~ ^[vV][0-9]+\.[0-9]+ ]]; then
        build_version="${ref:1}"
    fi

    AGENT_STATUS_VERSION="$build_version" bash "$src_dir/scripts/install.sh" "${passthrough[@]+"${passthrough[@]}"}"
}

main "$@"
