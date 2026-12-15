#!/usr/bin/env python3
"""Safely installs or removes AgentStatus hooks in Claude Code's settings.json.

Usage: install-claude-hooks.py [CLI_PATH] [--dry-run] [--remove]

Target: ${CLAUDE_CONFIG_DIR:-~/.claude}/settings.json. Only the hook groups that run
`agent-status hook claude` are added or removed; every other key and hook is left alone.
"""

import copy
import difflib
import json
import os
import shlex
import shutil
import sys
import tempfile
from pathlib import Path

DEFAULT_CLI = Path.home() / ".local" / "bin" / "agent-status"
TIMEOUT_SECONDS = 5

# (event, matcher). No matcher means "all". PreToolUse is intentionally absent: AskUserQuestion also fires
# PermissionRequest, which is what the processor uses.
EVENTS = [
    ("UserPromptSubmit", None),
    ("PostToolUse", None),
    ("PostToolUseFailure", None),
    ("PermissionRequest", None),
    ("Notification", "^(elicitation_dialog|agent_needs_input)$"),
    ("Stop", None),
    ("StopFailure", None),
    ("Interrupt", None),
    ("SessionEnd", None),
]


class SettingsError(Exception):
    """The settings file cannot be safely modified; it is left untouched."""


def settings_path() -> Path:
    base = os.environ.get("CLAUDE_CONFIG_DIR")
    return (Path(base) if base else Path.home() / ".claude") / "settings.json"


def hook_command(cli: str) -> str:
    """Fail-open: if the CLI is missing the hook silently does nothing instead of erroring on every event."""
    quoted = shlex.quote(cli)
    return f"[ -x {quoted} ] && {quoted} hook claude || true"


def make_group(matcher, cli: str) -> dict:
    group = {}
    if matcher:
        group["matcher"] = matcher
    group["hooks"] = [{"type": "command", "command": hook_command(cli), "timeout": TIMEOUT_SECONDS}]
    return group


def is_ours(group) -> bool:
    if not isinstance(group, dict) or not isinstance(group.get("hooks"), list):
        return False
    for hook in group["hooks"]:
        command = str(hook.get("command", "")) if isinstance(hook, dict) else ""
        if "agent-status" in command and "hook claude" in command:
            return True
    return False


def load(path: Path):
    """Returns (raw text or None when the file does not exist, parsed settings object)."""
    if not path.exists():
        return None, {}
    try:
        text = path.read_bytes().decode("utf-8")
    except UnicodeDecodeError as exc:
        raise SettingsError(f"{path} is not valid UTF-8 ({exc}); leaving it untouched")
    if not text.strip():
        return text, {}
    try:
        data = json.loads(text)
    except ValueError as exc:
        raise SettingsError(f"{path} is not valid JSON ({exc}); leaving it untouched")
    if not isinstance(data, dict):
        raise SettingsError(f"{path} is not a JSON object; leaving it untouched")
    return text, data


def apply(data: dict, cli: str, remove: bool) -> dict:
    """Returns a copy of `data` with our groups installed (or removed). Never mutates `data`."""
    new = copy.deepcopy(data)
    hooks = new.get("hooks")
    if hooks is None:
        hooks = {}
    elif not isinstance(hooks, dict):
        raise SettingsError('"hooks" is not a JSON object; leaving the file untouched')

    ours = {} if remove else dict(EVENTS)
    for event in list(hooks.keys()):
        groups = hooks[event]
        if not isinstance(groups, list):
            if event in dict(EVENTS):
                raise SettingsError(f'"hooks.{event}" is not a list; leaving the file untouched')
            continue
        if event in ours:
            continue  # handled below, keeping the position of an existing group
        others = [g for g in groups if not is_ours(g)]
        if len(others) != len(groups):
            if others:
                hooks[event] = others
            else:
                del hooks[event]

    for event, matcher in ours.items():
        current = hooks.get(event, [])
        others, position = [], None
        for group in current:
            if is_ours(group):
                if position is None:
                    position = len(others)
            else:
                others.append(group)
        others.insert(len(others) if position is None else position, make_group(matcher, cli))
        hooks[event] = others

    if hooks:
        new["hooks"] = hooks
    elif "hooks" in new:
        del new["hooks"]
    return new


def render(data: dict) -> str:
    return json.dumps(data, indent=2, ensure_ascii=False) + "\n"


def backup_once(real: Path):
    """Copies the original aside the first time we modify it; never overwrites an existing backup."""
    backup = real.with_name(real.name + ".agent-status.bak")
    if real.exists() and not backup.exists():
        shutil.copy2(real, backup)
    return backup if backup.exists() else None


def write_atomic(real: Path, new_text: str, expected_old_text) -> None:
    """Temp file in the same directory + fsync + os.replace. Aborts if the file changed since it was read."""
    real.parent.mkdir(parents=True, exist_ok=True)
    current = real.read_bytes().decode("utf-8") if real.exists() else None
    if current != expected_old_text:
        raise SettingsError(f"{real} changed while installing; nothing was written, please run again")
    fd, tmp = tempfile.mkstemp(dir=str(real.parent), prefix=".settings.", suffix=".tmp")
    try:
        with os.fdopen(fd, "wb") as handle:
            handle.write(new_text.encode("utf-8"))
            handle.flush()
            os.fsync(handle.fileno())
        if real.exists():
            shutil.copymode(real, tmp)
        os.replace(tmp, real)
    except BaseException:
        if os.path.exists(tmp):
            os.unlink(tmp)
        raise


def run(cli: str, dry_run: bool, remove: bool) -> int:
    target = settings_path()
    real = Path(os.path.realpath(target))  # keep a symlinked settings.json a symlink
    try:
        old_text, data = load(real)
        new_data = apply(data, cli, remove)
        if new_data == data:
            what = "no AgentStatus hooks found in" if remove else "AgentStatus hooks already up to date in"
            print(f"{what} {real}")
            return 0
        new_text = render(new_data)
        if dry_run:
            diff = difflib.unified_diff(
                (old_text or "").splitlines(True), new_text.splitlines(True), str(real), f"{real} (after)"
            )
            sys.stdout.writelines(diff)
            print("\n(dry run: nothing was written)")
            return 0
        backup = backup_once(real)
        write_atomic(real, new_text, old_text)
    except SettingsError as exc:
        print(f"Error: {exc}", file=sys.stderr)
        return 1

    verb = "Removed AgentStatus hooks from" if remove else "Installed AgentStatus hooks into"
    print(f"{verb} {real}")
    if backup:
        print(f"Backup of the original: {backup}")
    if not remove:
        if not os.access(cli, os.X_OK):
            print(f"Warning: {cli} is not executable yet; the hooks do nothing until it is installed.")
        print("Running Claude Code sessions may need a restart (or a review in /hooks) to load the new hooks.")
    return 0


def main() -> int:
    args = sys.argv[1:]
    dry_run = remove = False
    positional = []
    for arg in args:
        if arg == "--dry-run":
            dry_run = True
        elif arg == "--remove":
            remove = True
        elif arg in ("-h", "--help"):
            print(__doc__)
            return 0
        elif arg.startswith("--"):
            print(f"Unknown option: {arg}", file=sys.stderr)
            return 2
        else:
            positional.append(arg)
    if len(positional) > 1:
        print("Expected at most one CLI path.", file=sys.stderr)
        return 2
    cli = positional[0] if positional else str(DEFAULT_CLI)
    return run(cli, dry_run, remove)


if __name__ == "__main__":
    raise SystemExit(main())
