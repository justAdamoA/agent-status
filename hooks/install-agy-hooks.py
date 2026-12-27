#!/usr/bin/env python3
"""Safely installs or removes the agent-status hook in ~/.gemini/config/hooks.json."""

import json
import sys
from pathlib import Path

CONFIG_DIR = Path.home() / ".gemini" / "config"
HOOKS_FILE = CONFIG_DIR / "hooks.json"
DEFAULT_CLI = Path.home() / ".local" / "bin" / "agent-status"


def install(cli: str) -> int:
    hook_entry = {
        "PreInvocation": [
            {"type": "command", "command": f"{cli} hook agy", "timeout": 5}
        ],
        "PreToolUse": [
            {
                "matcher": "ask_question|run_command|read_file|write_file|edit_file",
                "hooks": [
                    {"type": "command", "command": f"{cli} hook agy", "timeout": 5}
                ],
            }
        ],
        "PostToolUse": [
            {
                "matcher": "ask_question|run_command|read_file|write_file|edit_file",
                "hooks": [
                    {"type": "command", "command": f"{cli} hook agy", "timeout": 5}
                ],
            }
        ],
        "Stop": [
            {"type": "command", "command": f"{cli} hook agy", "timeout": 5}
        ],
    }

    CONFIG_DIR.mkdir(parents=True, exist_ok=True)

    existing = {}
    if HOOKS_FILE.exists():
        raw = HOOKS_FILE.read_text(encoding="utf-8").strip()
        if raw:
            existing = json.loads(raw)
            if not isinstance(existing, dict):
                print(f"Error: {HOOKS_FILE} is not a JSON object", file=sys.stderr)
                return 1

    if existing.get("agent-status") == hook_entry:
        print(f"AgentStatus agy hooks already up to date: {HOOKS_FILE}")
        return 0

    existing["agent-status"] = hook_entry
    HOOKS_FILE.write_text(json.dumps(existing, indent=2) + "\n", encoding="utf-8")
    print(f"Installed 'agent-status' hook into {HOOKS_FILE}")
    return 0


def remove() -> int:
    if not HOOKS_FILE.exists():
        return 0
    raw = HOOKS_FILE.read_text(encoding="utf-8").strip()
    if not raw:
        return 0
    existing = json.loads(raw)
    if not isinstance(existing, dict) or "agent-status" not in existing:
        return 0

    del existing["agent-status"]
    HOOKS_FILE.write_text(json.dumps(existing, indent=2) + "\n", encoding="utf-8")
    print(f"Removed 'agent-status' hook from {HOOKS_FILE}")
    return 0


def main() -> int:
    args = sys.argv[1:]
    if "--remove" in args:
        return remove()
    cli = args[0] if args else str(DEFAULT_CLI)
    return install(cli)


if __name__ == "__main__":
    raise SystemExit(main())
