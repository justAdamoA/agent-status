#!/usr/bin/env python3
"""Tests for hooks/install-agy-hooks.py. Standard library only; every run uses a temporary directory.

Run: python3 Tests/test_agy_hooks.py   (or: make test-agy)
"""

import json
import os
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

ROOT = Path(__file__).resolve().parent.parent
INSTALLER = ROOT / "hooks" / "install-agy-hooks.py"
TEMPLATE = ROOT / "hooks" / "agy-hooks.json"

EXPECTED_EVENTS = {"PreInvocation", "PreToolUse", "PostToolUse", "Stop"}
EXPECTED_MATCHER = "ask_question|run_command|read_file|write_file|edit_file"

OTHER_HOOK = {
    "lint-checker": {
        "note": "Grüße 日本語",
        "PostToolUse": [
            {
                "matcher": "edit_file",
                "hooks": [{"type": "command", "command": "./scripts/lint.sh", "timeout": 10}],
            }
        ],
    }
}


class AgyInstallerTestCase(unittest.TestCase):
    def setUp(self):
        self._tmp = tempfile.TemporaryDirectory()
        self.addCleanup(self._tmp.cleanup)
        self.home = Path(self._tmp.name) / "home"
        self.home.mkdir()
        self.hooks_file = self.home / ".gemini" / "config" / "hooks.json"
        self.cli = self.home / "custom-bin" / "agent-status"

    def run_installer(self, *args):
        env = dict(os.environ, HOME=str(self.home))
        return subprocess.run(
            [sys.executable, str(INSTALLER), *args],
            env=env,
            capture_output=True,
            text=True,
            timeout=30,
        )

    def read_hooks(self):
        return json.loads(self.hooks_file.read_text(encoding="utf-8"))

    def write_hooks(self, data):
        self.hooks_file.parent.mkdir(parents=True, exist_ok=True)
        self.hooks_file.write_text(json.dumps(data, indent=2, ensure_ascii=False) + "\n", encoding="utf-8")


class FreshInstallTests(AgyInstallerTestCase):
    def test_creates_config_dir_and_hooks_file(self):
        result = self.run_installer(str(self.cli))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertTrue(self.hooks_file.exists())

        data = self.read_hooks()
        self.assertEqual(set(data.keys()), {"agent-status"})
        entry = data["agent-status"]
        self.assertEqual(set(entry.keys()), EXPECTED_EVENTS)

        expected_cmd = f"{self.cli} hook agy"
        for flat_event in ("PreInvocation", "Stop"):
            self.assertEqual(len(entry[flat_event]), 1)
            self.assertEqual(entry[flat_event][0], {"type": "command", "command": expected_cmd, "timeout": 5})

        for tool_event in ("PreToolUse", "PostToolUse"):
            self.assertEqual(len(entry[tool_event]), 1)
            group = entry[tool_event][0]
            self.assertEqual(group["matcher"], EXPECTED_MATCHER)
            self.assertEqual(group["hooks"], [{"type": "command", "command": expected_cmd, "timeout": 5}])

    def test_default_cli_path_uses_home_local_bin(self):
        result = self.run_installer()
        self.assertEqual(result.returncode, 0, result.stderr)
        data = self.read_hooks()
        expected_cmd = f"{self.home / '.local' / 'bin' / 'agent-status'} hook agy"
        self.assertEqual(data["agent-status"]["Stop"][0]["command"], expected_cmd)

    def test_matches_reference_template_shape(self):
        template = json.loads(TEMPLATE.read_text(encoding="utf-8"))
        self.run_installer("~/.local/bin/agent-status")
        installed = self.read_hooks()
        self.assertEqual(installed, template)

    def test_second_install_is_idempotent(self):
        self.run_installer(str(self.cli))
        first = self.hooks_file.read_text(encoding="utf-8")
        result = self.run_installer(str(self.cli))
        self.assertEqual(result.returncode, 0, result.stderr)
        self.assertIn("already up to date", result.stdout)
        self.assertEqual(self.hooks_file.read_text(encoding="utf-8"), first)


class MergeAndErrorTests(AgyInstallerTestCase):
    def test_preserves_other_hooks_on_install_and_remove(self):
        self.write_hooks(OTHER_HOOK)

        res = self.run_installer(str(self.cli))
        self.assertEqual(res.returncode, 0, res.stderr)
        data = self.read_hooks()
        self.assertEqual(data["lint-checker"], OTHER_HOOK["lint-checker"])
        self.assertIn("agent-status", data)

        res = self.run_installer("--remove")
        self.assertEqual(res.returncode, 0, res.stderr)
        after = self.read_hooks()
        self.assertEqual(after, OTHER_HOOK)

    def test_handles_empty_hooks_file(self):
        self.hooks_file.parent.mkdir(parents=True, exist_ok=True)
        self.hooks_file.write_text("   \n", encoding="utf-8")

        res = self.run_installer(str(self.cli))
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertIn("agent-status", self.read_hooks())

    def test_rejects_non_object_root_without_overwriting(self):
        self.hooks_file.parent.mkdir(parents=True, exist_ok=True)
        raw = '["not", "an", "object"]\n'
        self.hooks_file.write_text(raw, encoding="utf-8")

        res = self.run_installer(str(self.cli))
        self.assertEqual(res.returncode, 1)
        self.assertIn("not a JSON object", res.stderr)
        self.assertEqual(self.hooks_file.read_text(encoding="utf-8"), raw)


class RemoveTests(AgyInstallerTestCase):
    def test_remove_when_missing_file_succeeds(self):
        res = self.run_installer("--remove")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertFalse(self.hooks_file.exists())

    def test_remove_when_not_installed_is_noop(self):
        self.write_hooks(OTHER_HOOK)
        before = self.hooks_file.read_text(encoding="utf-8")
        res = self.run_installer("--remove")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.hooks_file.read_text(encoding="utf-8"), before)

    def test_remove_handles_empty_file(self):
        self.hooks_file.parent.mkdir(parents=True, exist_ok=True)
        self.hooks_file.write_text("", encoding="utf-8")
        res = self.run_installer("--remove")
        self.assertEqual(res.returncode, 0, res.stderr)
        self.assertEqual(self.hooks_file.read_text(encoding="utf-8"), "")


if __name__ == "__main__":
    unittest.main()
