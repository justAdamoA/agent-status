#!/usr/bin/env python3
"""Safely installs or removes AgentStatus hooks in ~/.codex/hooks.json (modern Codex CLI)."""

import json
import os
import sys
from pathlib import Path

CODEX_HOME = Path(os.environ.get("CODEX_HOME") or (Path.home() / ".codex"))
HOOKS_FILE = CODEX_HOME / "hooks.json"
DEFAULT_CLI = Path.home() / ".local" / "bin" / "agent-status"
MARKER = "agent-status hook codex"


def is_agent_status_group(group: object) -> bool:
    if not isinstance(group, dict):
        return False
    hooks = group.get("hooks")
    if not isinstance(hooks, list):
        return False
    return any(
        isinstance(h, dict) and MARKER in str(h.get("command", ""))
        for h in hooks
    )


def install(cli: str) -> int:
    cmd = f"{cli} hook codex"
    entries = {
        "UserPromptSubmit": [
            {"hooks": [{"type": "command", "command": cmd, "timeout": 5}]}
        ],
        "PermissionRequest": [
            {"matcher": ".*", "hooks": [{"type": "command", "command": cmd, "timeout": 5}]}
        ],
        "PostToolUse": [
            {"matcher": ".*", "hooks": [{"type": "command", "command": cmd, "timeout": 5}]}
        ],
        "Stop": [
            {"hooks": [{"type": "command", "command": cmd, "timeout": 5}]}
        ],
    }

    CODEX_HOME.mkdir(parents=True, exist_ok=True)

    existing: dict = {}
    if HOOKS_FILE.exists():
        raw = HOOKS_FILE.read_text(encoding="utf-8").strip()
        if raw:
            existing = json.loads(raw)
            if not isinstance(existing, dict):
                print(f"Error: {HOOKS_FILE} is not a JSON object", file=sys.stderr)
                return 1

    hooks_root = existing.get("hooks")
    if not isinstance(hooks_root, dict):
        hooks_root = {}

    for event_name, new_groups in entries.items():
        current = hooks_root.get(event_name)
        if not isinstance(current, list):
            current = []
        cleaned = [g for g in current if not is_agent_status_group(g)]
        cleaned.extend(new_groups)
        hooks_root[event_name] = cleaned

    existing["hooks"] = hooks_root
    HOOKS_FILE.write_text(json.dumps(existing, indent=2) + "\n", encoding="utf-8")
    print(f"Installed AgentStatus hooks into {HOOKS_FILE}")
    print("Note: Run '/hooks' inside Codex once to trust the newly added hooks.")
    return 0


def remove() -> int:
    if not HOOKS_FILE.exists():
        return 0
    raw = HOOKS_FILE.read_text(encoding="utf-8").strip()
    if not raw:
        return 0
    existing = json.loads(raw)
    if not isinstance(existing, dict):
        return 0
    hooks_root = existing.get("hooks")
    if not isinstance(hooks_root, dict):
        return 0

    changed = False
    for event_name in list(hooks_root.keys()):
        groups = hooks_root[event_name]
        if not isinstance(groups, list):
            continue
        cleaned = [g for g in groups if not is_agent_status_group(g)]
        if len(cleaned) != len(groups):
            changed = True
            if cleaned:
                hooks_root[event_name] = cleaned
            else:
                del hooks_root[event_name]

    if changed:
        existing["hooks"] = hooks_root
        HOOKS_FILE.write_text(json.dumps(existing, indent=2) + "\n", encoding="utf-8")
        print(f"Removed AgentStatus hooks from {HOOKS_FILE}")
    return 0


def main() -> int:
    args = sys.argv[1:]
    if "--remove" in args:
        return remove()
    cli = args[0] if args else str(DEFAULT_CLI)
    return install(cli)


if __name__ == "__main__":
    raise SystemExit(main())
