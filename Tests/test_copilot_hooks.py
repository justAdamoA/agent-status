#!/usr/bin/env python3
"""Copilot installer regressions; every write stays in a temporary directory."""
import json
import os
from pathlib import Path
import subprocess
import sys
import tempfile
import unittest

ROOT = Path(__file__).resolve().parents[1]
INSTALLER = ROOT / "hooks/install-copilot-hooks.py"


class CopilotInstallerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="agent-status-copilot-test-")
        self.root = Path(self.temporary.name)
        self.home = self.root / "copilot"
        self.path = self.home / "hooks" / "agent-status.json"
        self.cli = str(self.root / "bin" / "agent-status")

    def tearDown(self):
        self.temporary.cleanup()

    def run_installer(self, *args):
        return subprocess.run(
            [sys.executable, str(INSTALLER), *args],
            env={**os.environ, "COPILOT_HOME": str(self.home)},
            text=True, capture_output=True, timeout=10,
        )

    def install(self, *args):
        result = self.run_installer(self.cli, *args)
        self.assertEqual(result.returncode, 0, result.stderr)
        return result

    def test_fresh_install_wires_every_event(self):
        result = self.install()
        self.assertIn("Installed AgentStatus Copilot hooks", result.stdout)
        data = json.loads(self.path.read_text())
        self.assertEqual(data["version"], 1)
        self.assertEqual(
            set(data["hooks"]),
            {"userPromptSubmitted", "preToolUse", "postToolUse", "notification", "agentStop", "sessionEnd"},
        )
        for event, handlers in data["hooks"].items():
            self.assertEqual(len(handlers), 1)
            handler = handlers[0]
            self.assertEqual(handler["type"], "command")
            self.assertIn(f"hook copilot {event}", handler["bash"])
            self.assertIn(self.cli, handler["bash"])
            self.assertLessEqual(handler["timeoutSec"], 10)
        # preToolUse can deny a tool call when it fails, so it only matches ask_user
        self.assertEqual(data["hooks"]["preToolUse"][0]["matcher"], "ask_user")
        self.assertEqual([e for e, h in data["hooks"].items() if "matcher" in h[0]], ["preToolUse"])

    def test_second_install_changes_nothing(self):
        self.install()
        before = self.path.read_bytes()
        mtime = self.path.stat().st_mtime_ns
        result = self.install()
        self.assertIn("already up to date", result.stdout)
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(self.path.stat().st_mtime_ns, mtime)

    def test_cli_path_change_rewrites_our_file(self):
        self.install()
        self.cli = str(self.root / "other" / "agent-status")
        self.install()
        self.assertIn(self.cli, self.path.read_text())

    def test_dry_run_writes_nothing(self):
        result = self.install("--dry-run")
        self.assertIn("dry run", result.stdout)
        self.assertIn("+++", result.stdout)
        self.assertFalse(self.home.exists())

    def test_remove_deletes_only_our_file(self):
        self.install()
        sibling = self.home / "hooks" / "mine.json"
        sibling.write_text('{"version": 1, "hooks": {}}')
        result = self.run_installer("--remove")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.path.exists())
        self.assertTrue(sibling.exists())

    def test_remove_without_install_is_a_noop(self):
        result = self.run_installer("--remove")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already up to date", result.stdout)
        self.assertFalse(self.home.exists())

    def test_foreign_file_is_never_overwritten_or_removed(self):
        self.path.parent.mkdir(parents=True)
        foreign = '{"version": 1, "hooks": {"preToolUse": [{"type": "command", "bash": "./mine.sh"}]}}'
        self.path.write_text(foreign)
        for args in ([self.cli], ["--remove"]):
            result = self.run_installer(*args)
            self.assertEqual(result.returncode, 1)
            self.assertIn("not an AgentStatus hook file", result.stderr)
            self.assertEqual(self.path.read_text(), foreign)

    def test_invalid_json_is_left_untouched(self):
        self.path.parent.mkdir(parents=True)
        self.path.write_text("{not json")
        result = self.run_installer(self.cli)
        self.assertEqual(result.returncode, 1)
        self.assertEqual(self.path.read_text(), "{not json")

    def test_symlinked_file_is_updated_in_place(self):
        target = self.root / "dotfiles" / "agent-status.json"
        target.parent.mkdir(parents=True)
        self.path.parent.mkdir(parents=True)
        self.path.symlink_to(target)
        self.install()
        self.assertTrue(self.path.is_symlink())
        self.assertIn("hook copilot agentStop", target.read_text())

    def test_remove_drops_a_symlink_not_its_target(self):
        target = self.root / "dotfiles" / "agent-status.json"
        target.parent.mkdir(parents=True)
        self.path.parent.mkdir(parents=True)
        self.path.symlink_to(target)
        self.install()
        result = self.run_installer("--remove")
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertFalse(self.path.is_symlink() or self.path.exists())
        self.assertTrue(target.exists())

    def test_unknown_option_and_extra_paths_are_rejected(self):
        self.assertEqual(self.run_installer("--bogus").returncode, 2)
        self.assertEqual(self.run_installer("a", "b").returncode, 2)

    def test_hook_command_is_fail_open(self):
        self.install()
        data = json.loads(self.path.read_text())
        command = data["hooks"]["agentStop"][0]["bash"]
        # CLI missing: still exits 0 and prints an empty JSON object
        missing = subprocess.run(["bash", "-c", command], input="{}", text=True, capture_output=True, timeout=10)
        self.assertEqual((missing.returncode, missing.stdout.strip()), (0, "{}"))
        # CLI present: it receives the hook arguments and stdin
        cli = Path(self.cli)
        cli.parent.mkdir(parents=True)
        cli.write_text('#!/bin/sh\ncat >/dev/null\necho "$@" > "$0.args"\nprintf "{}"\n')
        cli.chmod(0o755)
        present = subprocess.run(["bash", "-c", command], input='{"x":1}', text=True, capture_output=True, timeout=10)
        self.assertEqual((present.returncode, present.stdout.strip()), (0, "{}"))
        self.assertEqual(Path(self.cli + ".args").read_text().strip(), "hook copilot agentStop")


if __name__ == "__main__":
    unittest.main()
