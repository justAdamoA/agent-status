#!/usr/bin/env python3
"""Install/remove only AgentStatus Codex handlers in CODEX_HOME (default ~/.codex).

Usage: install-codex-hooks.py [CLI_PATH] [--dry-run] [--remove]
"""

import copy
import difflib
import json
import os
import shlex
import stat
import sys
import tempfile
from pathlib import Path

DEFAULT_CLI = Path.home() / ".local" / "bin" / "agent-status"
MARKER = "agent-status hook codex"
EVENTS = (
    "SessionStart", "SessionEnd", "UserPromptSubmit", "PreToolUse", "PermissionRequest", "PostToolUse",
    "Stop", "Interrupt", "PreModelRequest", "PostModelRequest", "PreCompact", "PostCompact",
)


class HooksError(Exception):
    """Configuration cannot be changed safely."""


def hooks_path():
    base = os.environ.get("CODEX_HOME")
    return (Path(base).expanduser() if base else Path.home() / ".codex") / "hooks.json"


def hook_command(cli):
    quoted = shlex.quote(cli)
    return f"[ -x {quoted} ] && {quoted} hook codex || printf '{{}}\\n' # {MARKER}"


def is_ours(handler):
    if handler.get("type") != "command":
        return False
    command = handler.get("command", "")
    try:
        tokens = shlex.split(command, comments=True)
    except ValueError:
        return False
    for i, token in enumerate(tokens[:-2]):
        if tokens[i + 1:i + 3] != ["hook", "codex"]:
            continue
        at_command = i == 0 or tokens[i - 1] in ("&&", ";", "then")
        if at_command and Path(token).name == "agent-status":
            return True
        if command.rstrip().endswith("# " + MARKER) and i == 5 and tokens[:5] == ["[", "-x", token, "]", "&&"]:
            return True
    return False


def validate(data):
    if not isinstance(data, dict):
        raise HooksError("configuration root is not an object")
    hooks = data.get("hooks", {})
    if not isinstance(hooks, dict):
        raise HooksError('"hooks" is not an object')
    for event, groups in hooks.items():
        if not isinstance(groups, list):
            raise HooksError(f'"hooks.{event}" is not a list')
        for group in groups:
            if not isinstance(group, dict) or not isinstance(group.get("hooks", []), list):
                raise HooksError(f'"hooks.{event}" contains an invalid matcher group')
            for handler in group.get("hooks", []):
                if not isinstance(handler, dict):
                    raise HooksError(f'"hooks.{event}" contains a non-object handler')
                if "type" in handler and not isinstance(handler["type"], str):
                    raise HooksError(f'"hooks.{event}" contains an invalid handler type')
                if "command" in handler and not isinstance(handler["command"], str):
                    raise HooksError(f'"hooks.{event}" contains a non-string command')
                if handler.get("type") == "command" and not handler.get("command", "").strip():
                    raise HooksError(f'"hooks.{event}" contains an empty command')


def merge(data, cli, remove=False):
    validate(data)
    result = copy.deepcopy(data)
    hooks = result.get("hooks", {})
    for event in list(hooks):
        groups = []
        changed = False
        for group in hooks[event]:
            handlers = group.get("hooks", [])
            others = [handler for handler in handlers if not is_ours(handler)]
            if len(others) == len(handlers):
                groups.append(group)
            else:
                changed = True
                if others:
                    kept = dict(group)
                    kept["hooks"] = others
                    groups.append(kept)
        if changed:
            if groups:
                hooks[event] = groups
            else:
                del hooks[event]
    if not remove:
        for event in EVENTS:
            handler = {"type": "command", "command": hook_command(cli), "timeout": 3 if event in ("Interrupt", "SessionEnd") else 5}
            hooks.setdefault(event, []).append({"hooks": [handler]})
        result["hooks"] = hooks
    elif hooks:
        result["hooks"] = hooks
    elif "hooks" in result and data.get("hooks"):
        del result["hooks"]
    return result


def signature(path):
    try:
        s = path.lstat()
        return (s.st_dev, s.st_ino, s.st_mode, s.st_size, s.st_mtime_ns)
    except FileNotFoundError:
        return None


def snapshot(path):
    link_signature = signature(path)
    if path.is_symlink() and not path.exists():
        raise HooksError("hooks.json is a dangling symlink")
    real = path.resolve()
    file_signature = signature(real)
    if file_signature is not None and not stat.S_ISREG(file_signature[2]):
        raise HooksError("hooks.json is not a regular file")
    raw = real.read_bytes() if file_signature else None
    try:
        data = json.loads(raw.decode("utf-8")) if raw is not None else {}
    except (ValueError, UnicodeError) as exc:
        raise HooksError(f"invalid JSON/UTF-8: {exc}") from exc
    validate(data)
    return {"path": path, "real": real, "link": link_signature, "file": file_signature, "raw": raw, "data": data}


def check_unchanged(state):
    path, real = state["path"], state["real"]
    current = real.read_bytes() if real.exists() else None
    if path.resolve() != real or signature(path) != state["link"] or signature(real) != state["file"] or current != state["raw"]:
        raise HooksError("hooks.json changed during installation; nothing was replaced")


def backup_once(path, raw, mode):
    backup = path.with_name(path.name + ".agent-status.bak")
    try:
        fd = os.open(backup, os.O_WRONLY | os.O_CREAT | os.O_EXCL, mode)
    except FileExistsError:
        return backup
    try:
        with os.fdopen(fd, "wb") as handle:
            os.fchmod(handle.fileno(), mode)
            handle.write(raw)
            handle.flush()
            os.fsync(handle.fileno())
    except BaseException:
        backup.unlink(missing_ok=True)
        raise
    return backup


def write_atomic(state, text):
    check_unchanged(state)
    real, path = state["real"], state["path"]
    real.parent.mkdir(parents=True, exist_ok=True, mode=0o700)
    mode = stat.S_IMODE(state["file"][2]) if state["file"] else 0o600
    fd, temporary = tempfile.mkstemp(prefix=".agent-status-codex-", suffix=".tmp", dir=real.parent)
    try:
        with os.fdopen(fd, "wb") as handle:
            os.fchmod(handle.fileno(), mode)
            handle.write(text.encode("utf-8"))
            handle.flush()
            os.fsync(handle.fileno())
        check_unchanged(state)
        if state["raw"] is not None:
            backup_once(path, state["raw"], mode)
        check_unchanged(state)
        os.replace(temporary, real)
    finally:
        if os.path.exists(temporary):
            os.unlink(temporary)


def run(cli, dry_run=False, remove=False):
    try:
        state = snapshot(hooks_path())
        new_data = merge(state["data"], cli, remove)
        if new_data == state["data"]:
            print("AgentStatus Codex hooks already up to date; no files changed.")
            return 0
        text = json.dumps(new_data, indent=2, ensure_ascii=False) + "\n"
        if dry_run:
            before = (state["raw"] or b"").decode("utf-8")
            sys.stdout.writelines(difflib.unified_diff(before.splitlines(True), text.splitlines(True), str(state["path"]), str(state["path"]) + " (after)"))
            print("(dry run: no files changed)")
            return 0
        write_atomic(state, text)
    except (HooksError, OSError) as exc:
        print(f"Error: {exc}; leaving the configuration untouched.", file=sys.stderr)
        return 1
    print(f"{'Removed' if remove else 'Installed'} AgentStatus Codex hooks: {state['path']}")
    if not remove:
        print("Use /hooks in Codex to review and trust the new definitions; existing sessions may need a restart.")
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
