#!/usr/bin/env python3
"""Install/remove the AgentStatus GitHub Copilot CLI hooks as one drop-in file.

The file is $COPILOT_HOME/hooks/agent-status.json (default ~/.copilot/hooks/agent-status.json). It is owned
entirely by AgentStatus: an existing file that is not ours is never overwritten or removed.

Usage: install-copilot-hooks.py [CLI_PATH] [--dry-run] [--remove]
"""

import difflib
import json
import os
import shlex
import stat
import sys
import tempfile
from pathlib import Path

DEFAULT_CLI = Path.home() / ".local" / "bin" / "agent-status"
MARKER = "agent-status hook copilot"
FILE_NAME = "agent-status.json"
TIMEOUT_SEC = 5
# Event -> optional tool-name matcher. `preToolUse` is limited to ask_user because a failing preToolUse hook
# denies the tool call; the others never gate anything.
EVENTS = {
    "userPromptSubmitted": None,
    "preToolUse": "ask_user",
    "postToolUse": None,
    "notification": None,
    "agentStop": None,
    "sessionEnd": None,
}


class HooksError(Exception):
    """The drop-in file cannot be changed safely."""


def hooks_path():
    base = os.environ.get("COPILOT_HOME")
    return (Path(base).expanduser() if base else Path.home() / ".copilot") / "hooks" / FILE_NAME


def hook_command(cli, event):
    quoted = shlex.quote(cli)
    return f"[ -x {quoted} ] && {quoted} hook copilot {event} || printf '{{}}\\n' # {MARKER}"


def desired(cli):
    hooks = {}
    for event, matcher in EVENTS.items():
        handler = {"type": "command", "bash": hook_command(cli, event), "timeoutSec": TIMEOUT_SEC}
        if matcher:
            handler["matcher"] = matcher
        hooks[event] = [handler]
    return {"version": 1, "hooks": hooks}


def is_ours(data):
    if not isinstance(data, dict) or not isinstance(data.get("hooks"), dict) or not data["hooks"]:
        return False
    for handlers in data["hooks"].values():
        if not isinstance(handlers, list) or not handlers:
            return False
        for handler in handlers:
            if not isinstance(handler, dict) or MARKER not in str(handler.get("bash", "")):
                return False
    return True


def read_existing(path):
    try:
        raw = path.read_bytes()
    except FileNotFoundError:
        return None, None
    try:
        data = json.loads(raw)
    except ValueError as exc:
        raise HooksError(f"{path} is not valid JSON ({exc})") from exc
    if not is_ours(data):
        raise HooksError(f"{path} exists and is not an AgentStatus hook file")
    return raw, data


def write_atomic(path, text):
    real = path.resolve()
    real.parent.mkdir(parents=True, exist_ok=True)
    mode = stat.S_IMODE(real.stat().st_mode) if real.exists() else 0o644
    fd, temporary = tempfile.mkstemp(prefix=".agent-status-copilot-", suffix=".tmp", dir=real.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            os.fchmod(handle.fileno(), mode)
            handle.write(text.encode("utf-8"))
            handle.flush()
            os.fsync(handle.fileno())
        os.replace(temporary, real)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def run(cli, dry_run=False, remove=False):
    path = hooks_path()
    try:
        raw, data = read_existing(path)
        target = None if remove else desired(cli)
        if target == data:
            print("AgentStatus Copilot hooks already up to date; no files changed.")
            return 0
        text = "" if target is None else json.dumps(target, indent=2, ensure_ascii=False) + "\n"
        if dry_run:
            before = (raw or b"").decode("utf-8")
            sys.stdout.writelines(
                difflib.unified_diff(before.splitlines(True), text.splitlines(True), str(path), str(path) + " (after)")
            )
            print("(dry run: no files changed)")
            return 0
        if remove:
            path.unlink()  # drop the link itself, never the file a symlink points to
        else:
            write_atomic(path, text)
    except (HooksError, OSError) as exc:
        print(f"Error: {exc}; leaving the configuration untouched.", file=sys.stderr)
        return 1
    print(f"{'Removed' if remove else 'Installed'} AgentStatus Copilot hooks: {path}")
    if not remove:
        print("Restart running Copilot sessions to load them.")
    return 0


def main():
    args = sys.argv[1:]
    if "--help" in args or "-h" in args:
        print(__doc__)
        return 0
    flags = {arg for arg in args if arg.startswith("--")}
    if flags - {"--dry-run", "--remove"}:
        print("Unknown option.", file=sys.stderr)
        return 2
    paths = [arg for arg in args if not arg.startswith("--")]
    if len(paths) > 1:
        print("Expected at most one CLI path.", file=sys.stderr)
        return 2
    cli = str(Path(paths[0]).expanduser().absolute()) if paths else str(DEFAULT_CLI)
    return run(cli, "--dry-run" in flags, "--remove" in flags)


if __name__ == "__main__":
    raise SystemExit(main())
