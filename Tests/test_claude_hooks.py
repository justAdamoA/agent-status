#!/usr/bin/env python3
"""Tests for hooks/install-claude-hooks.py. Standard library only; every run uses a temporary directory.

Run: python3 Tests/test_claude_hooks.py   (or: make test-claude)
"""

import importlib.util
import json
import os
import stat
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

INSTALLER = Path(__file__).resolve().parent.parent / "hooks" / "install-claude-hooks.py"
CC_STATUS = "/Users/me/.config/iterm2/cc-status"

# Shaped like a real settings.json: unrelated keys, non-ASCII text, and hooks from other tools.
BASE = {
    "env": {"SOME_FLAG": "1"},
    "permissions": {"deny": ["Read(./.env)"]},
    "note": "Grüße 日本語",
    "hooks": {
        "Stop": [{"hooks": [{"type": "command", "command": CC_STATUS}]}],
        "PreToolUse": [
            {
                "matcher": "WebSearch",
                "hooks": [
                    {"type": "command", "command": "~/searxng/searxng-hook.sh", "timeout": 15, "statusMessage": "Searching…"}
                ],
            },
            {"hooks": [{"type": "command", "command": CC_STATUS}]},
        ],
    },
}
OUR_EVENTS = {
    "UserPromptSubmit",
    "PostToolUse",
    "PostToolUseFailure",
    "PermissionRequest",
    "Notification",
    "Stop",
    "StopFailure",
    "Interrupt",
    "SessionEnd",
}


def load_module():
    spec = importlib.util.spec_from_file_location("install_claude_hooks", INSTALLER)
    module = importlib.util.module_from_spec(spec)
    spec.loader.exec_module(module)
    return module


class InstallerTestCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.root = Path(self._tmp.name)
        self.home = self.root / "home"
        self.cfg = self.root / "claude-config"
        self.home.mkdir()
        self.cfg.mkdir()
        self.settings = self.cfg / "settings.json"
        self.bak = self.cfg / "settings.json.agent-status.bak"
        self.cli = self.root / "bin" / "agent-status"

    def run_installer(self, *args):
        env = dict(os.environ, HOME=str(self.home), CLAUDE_CONFIG_DIR=str(self.cfg))
        return subprocess.run(
            [sys.executable, str(INSTALLER), *args], env=env, capture_output=True, text=True, timeout=30
        )

    def install(self, *args):
        return self.run_installer(str(self.cli), *args)

    def write_settings(self, data):
        self.settings.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")

    def read_settings(self):
        return json.loads(self.settings.read_text(encoding="utf-8"))

    def our_commands(self, data):
        return [
            h["command"]
            for groups in data["hooks"].values()
            for g in groups
            for h in g["hooks"]
            if "hook claude" in h.get("command", "")
        ]


class FreshInstall(InstallerTestCase):
    def test_creates_settings_with_all_events(self):
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = self.read_settings()
        self.assertEqual(set(data["hooks"]), OUR_EVENTS)
        self.assertNotIn("PreToolUse", data["hooks"])  # AskUserQuestion is covered by PermissionRequest
        for event, groups in data["hooks"].items():
            self.assertEqual(len(groups), 1, event)
            hook = groups[0]["hooks"][0]
            self.assertEqual(hook["type"], "command")
            self.assertEqual(hook["timeout"], 5)
            self.assertIn("hook claude", hook["command"])
        self.assertEqual(
            data["hooks"]["Notification"][0]["matcher"], "^(elicitation_dialog|agent_needs_input)$"
        )
        self.assertNotIn("matcher", data["hooks"]["Stop"][0])
        self.assertFalse(self.bak.exists(), "nothing to back up for a brand-new file")

    def test_second_install_changes_nothing(self):
        self.install()
        before = self.settings.read_bytes()
        mtime = self.settings.stat().st_mtime_ns
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already up to date", result.stdout)
        self.assertEqual(self.settings.read_bytes(), before)
        self.assertEqual(self.settings.stat().st_mtime_ns, mtime)

    def test_new_file_is_private(self):
        self.install()
        self.assertEqual(stat.S_IMODE(self.settings.stat().st_mode), 0o600)

    def test_empty_file_is_treated_as_empty_settings(self):
        self.settings.write_text("  \n", encoding="utf-8")
        self.assertEqual(self.install().returncode, 0)
        self.assertEqual(set(self.read_settings()["hooks"]), OUR_EVENTS)


class ExistingSettings(InstallerTestCase):
    def test_preserves_other_content_and_backs_up(self):
        self.write_settings(BASE)
        original = self.settings.read_bytes()
        result = self.install()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = self.read_settings()
        # everything that was there is still there, unchanged
        for key in ("env", "permissions", "note"):
            self.assertEqual(data[key], BASE[key])
        self.assertEqual(data["hooks"]["PreToolUse"], BASE["hooks"]["PreToolUse"])
        self.assertEqual(data["hooks"]["Stop"][0], BASE["hooks"]["Stop"][0])  # cc-status stays first
        self.assertEqual(len(data["hooks"]["Stop"]), 2)
        self.assertIn("hook claude", data["hooks"]["Stop"][1]["hooks"][0]["command"])
        # non-ASCII text is written as-is, not as \uXXXX escapes
        self.assertIn("Grüße 日本語", self.settings.read_text(encoding="utf-8"))
        # backup is the byte-identical original
        self.assertEqual(self.bak.read_bytes(), original)

    def test_existing_backup_is_never_overwritten(self):
        self.write_settings(BASE)
        self.bak.write_text("sentinel", encoding="utf-8")
        self.assertEqual(self.install().returncode, 0)
        self.assertEqual(self.bak.read_text(encoding="utf-8"), "sentinel")

    def test_file_mode_is_preserved(self):
        self.write_settings(BASE)
        os.chmod(self.settings, 0o640)
        self.install()
        self.assertEqual(stat.S_IMODE(self.settings.stat().st_mode), 0o640)

    def test_reinstall_keeps_position_of_our_groups(self):
        self.write_settings(BASE)
        self.install()
        data = self.read_settings()
        data["hooks"]["Stop"].append({"hooks": [{"type": "command", "command": "/other/tool"}]})
        self.write_settings(data)
        self.install()
        stop = self.read_settings()["hooks"]["Stop"]
        self.assertEqual([("hook claude" in g["hooks"][0]["command"]) for g in stop], [False, True, False])

    def test_cli_path_change_replaces_our_group_without_duplicates(self):
        self.write_settings(BASE)
        self.install()
        other = self.root / "elsewhere" / "agent-status"
        self.run_installer(str(other))
        data = self.read_settings()
        commands = self.our_commands(data)
        self.assertEqual(len(commands), len(OUR_EVENTS))
        self.assertTrue(all(str(other) in c and str(self.cli) not in c for c in commands))

    def test_symlinked_settings_stays_a_symlink(self):
        real_dir = self.root / "dotfiles"
        real_dir.mkdir()
        real = real_dir / "settings.json"
        real.write_text(json.dumps(BASE, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")
        self.settings.symlink_to(real)
        self.assertEqual(self.install().returncode, 0)
        self.assertTrue(self.settings.is_symlink())
        self.assertEqual(set(json.loads(real.read_text(encoding="utf-8"))["hooks"]), OUR_EVENTS | {"PreToolUse"})
        self.assertTrue((real_dir / "settings.json.agent-status.bak").exists())


class Remove(InstallerTestCase):
    def test_remove_restores_the_original_content(self):
        self.write_settings(BASE)
        self.install()
        result = self.run_installer("--remove")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(self.read_settings(), BASE)

    def test_remove_on_fresh_install_drops_empty_hooks(self):
        self.install()
        self.run_installer("--remove")
        self.assertEqual(self.read_settings(), {})

    def test_remove_without_our_hooks_is_a_noop(self):
        self.write_settings(BASE)
        before = self.settings.read_bytes()
        result = self.run_installer("--remove")
        self.assertEqual(result.returncode, 0)
        self.assertIn("no AgentStatus hooks found", result.stdout)
        self.assertEqual(self.settings.read_bytes(), before)
        self.assertFalse(self.bak.exists())

    def test_remove_with_no_settings_file_is_a_noop(self):
        self.assertEqual(self.run_installer("--remove").returncode, 0)
        self.assertFalse(self.settings.exists())

    def test_remove_cleans_stale_groups_from_events_we_no_longer_use(self):
        data = {"hooks": {"PreToolUse": [{"matcher": "AskUserQuestion", "hooks": [
            {"type": "command", "command": "/x/agent-status hook claude", "timeout": 5}]}]}}
        self.write_settings(data)
        self.install()  # install also drops stale groups from unused events
        self.assertNotIn("PreToolUse", self.read_settings()["hooks"])


class RefusesUnsafeInput(InstallerTestCase):
    def assert_untouched(self, content, message):
        self.settings.write_text(content, encoding="utf-8")
        before = self.settings.read_bytes()
        result = self.install()
        self.assertEqual(result.returncode, 1, result.stdout)
        self.assertIn(message, result.stderr)
        self.assertNotIn("Traceback", result.stderr)
        self.assertEqual(self.settings.read_bytes(), before)
        self.assertFalse(self.bak.exists())
        self.assertEqual(sorted(p.name for p in self.cfg.iterdir()), ["settings.json"], "no temp files left behind")

    def test_invalid_json(self):
        self.assert_untouched('{"hooks": {', "not valid JSON")

    def test_root_not_an_object(self):
        self.assert_untouched("[1, 2]", "not a JSON object")

    def test_hooks_not_an_object(self):
        self.assert_untouched('{"hooks": []}', '"hooks" is not a JSON object')

    def test_event_not_a_list(self):
        self.assert_untouched('{"hooks": {"Stop": {"x": 1}}}', '"hooks.Stop" is not a list')

    def test_invalid_json_is_refused_on_remove_too(self):
        self.settings.write_text("nope", encoding="utf-8")
        result = self.run_installer("--remove")
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.settings.read_text(encoding="utf-8"), "nope")

    def test_unknown_option(self):
        self.assertEqual(self.run_installer("--bogus").returncode, 2)

    def test_modification_during_install_is_detected(self):
        module = load_module()
        self.write_settings(BASE)
        old_text, _ = module.load(self.settings)
        self.settings.write_text("{}\n", encoding="utf-8")  # someone else rewrote it after we read it
        with self.assertRaises(module.SettingsError):
            module.write_atomic(self.settings, "{}\n", old_text)
        self.assertEqual(self.settings.read_text(encoding="utf-8"), "{}\n")
        self.assertEqual(sorted(p.name for p in self.cfg.iterdir()), ["settings.json"])


class DryRun(InstallerTestCase):
    def test_prints_a_diff_and_writes_nothing(self):
        self.write_settings(BASE)
        before = self.settings.read_bytes()
        result = self.install("--dry-run")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("+", result.stdout)
        self.assertIn("hook claude", result.stdout)
        self.assertIn("dry run", result.stdout)
        self.assertEqual(self.settings.read_bytes(), before)
        self.assertFalse(self.bak.exists())

    def test_does_not_create_the_config_directory(self):
        missing = self.root / "does-not-exist"
        env = dict(os.environ, HOME=str(self.home), CLAUDE_CONFIG_DIR=str(missing))
        result = subprocess.run(
            [sys.executable, str(INSTALLER), str(self.cli), "--dry-run"], env=env, capture_output=True, text=True
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(missing.exists())


class InstalledCommand(InstallerTestCase):
    """Runs the installed hook command the way Claude Code does: through `sh -c`, payload on stdin."""

    def make_fake_cli(self):
        self.cli = self.root / "my bin" / "agent-status"  # a space in the path must not break the command
        self.cli.parent.mkdir()
        self.cli.write_text(
            '#!/bin/sh\ncat > "$OUT_FILE"\necho "$@" > "$OUT_FILE.args"\necho "{}"\n', encoding="utf-8"
        )
        os.chmod(self.cli, 0o755)

    def stop_command(self):
        return self.read_settings()["hooks"]["Stop"][-1]["hooks"][0]["command"]

    def test_command_passes_stdin_and_arguments_to_the_cli(self):
        self.make_fake_cli()
        self.install()
        out = self.root / "out.json"
        payload = '{"session_id":"s1","hook_event_name":"Stop"}'
        result = subprocess.run(
            ["/bin/sh", "-c", self.stop_command()],
            input=payload, capture_output=True, text=True, env=dict(os.environ, OUT_FILE=str(out)), timeout=30,
        )
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertEqual(out.read_text(encoding="utf-8"), payload)
        self.assertEqual((self.root / "out.json.args").read_text(encoding="utf-8").strip(), "hook claude")

    def test_command_fails_open_when_the_cli_is_missing(self):
        self.make_fake_cli()
        self.install()
        self.cli.unlink()
        result = subprocess.run(
            ["/bin/sh", "-c", self.stop_command()], input="{}", capture_output=True, text=True, timeout=30
        )
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "")
        self.assertEqual(result.stderr, "")

    def test_install_warns_when_the_cli_is_not_installed_yet(self):
        result = self.install()
        self.assertEqual(result.returncode, 0)
        self.assertIn("not executable", result.stdout)


if __name__ == "__main__":
    unittest.main(verbosity=1)
