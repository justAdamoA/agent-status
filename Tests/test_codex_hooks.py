#!/usr/bin/env python3
"""Codex installer regressions; every write stays in a temporary directory."""
import importlib.util
import json
import os
from pathlib import Path
import stat
import subprocess
import sys
import tempfile
import unittest
from unittest import mock

ROOT = Path(__file__).resolve().parents[1]
INSTALLER = ROOT / "hooks/install-codex-hooks.py"
spec = importlib.util.spec_from_file_location("codex_installer", INSTALLER)
installer = importlib.util.module_from_spec(spec)
spec.loader.exec_module(installer)


class CodexInstallerTests(unittest.TestCase):
    def setUp(self):
        self.temporary = tempfile.TemporaryDirectory(prefix="agent-status-codex-test-")
        self.root = Path(self.temporary.name)
        self.home = self.root / "codex"
        self.path = self.home / "hooks.json"
        self.cli = str(self.root / "agent-status")

    def tearDown(self):
        self.temporary.cleanup()

    def run_installer(self, *args):
        return subprocess.run(
            [sys.executable, str(INSTALLER), *args],
            env={**os.environ, "CODEX_HOME": str(self.home)},
            text=True, capture_output=True, timeout=5,
        )

    def write(self, data):
        self.home.mkdir(exist_ok=True)
        self.path.write_text(json.dumps(data, ensure_ascii=False))
        return self.path.read_bytes()

    def test_fresh_install_has_current_events_and_short_exit_timeouts(self):
        result = self.run_installer(self.cli)
        self.assertEqual(result.returncode, 0, result.stderr)
        hooks = json.loads(self.path.read_text())["hooks"]
        self.assertEqual(set(hooks), set(installer.EVENTS))
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o600)
        for event, groups in hooks.items():
            self.assertEqual(len(groups), 1)
            handler = groups[0]["hooks"][0]
            self.assertEqual(handler["timeout"], 3 if event in ("Interrupt", "SessionEnd") else 5)
            self.assertTrue(installer.is_ours(handler))
        self.assertIn("/hooks", result.stdout)

    def test_reinstall_and_remove_are_byte_and_mtime_idempotent(self):
        self.assertEqual(self.run_installer(self.cli).returncode, 0)
        first = (self.path.read_bytes(), self.path.stat().st_mtime_ns)
        self.assertEqual(self.run_installer(self.cli).returncode, 0)
        self.assertEqual((self.path.read_bytes(), self.path.stat().st_mtime_ns), first)
        self.assertEqual(self.run_installer("--remove").returncode, 0)
        removed = (self.path.read_bytes(), self.path.stat().st_mtime_ns)
        self.assertEqual(self.run_installer("--remove").returncode, 0)
        self.assertEqual((self.path.read_bytes(), self.path.stat().st_mtime_ns), removed)

    def test_dry_run_and_missing_remove_create_nothing(self):
        for args in [(self.cli, "--dry-run"), ("--remove",), ("--remove", "--dry-run")]:
            self.assertEqual(self.run_installer(*args).returncode, 0)
            self.assertFalse(self.home.exists())

    def test_dry_run_existing_file_preserves_every_byte_and_mode(self):
        before = self.write({"keep": "é", "hooks": {}})
        self.path.chmod(0o640)
        stamp = self.path.stat().st_mtime_ns
        result = self.run_installer(self.cli, "--dry-run")
        self.assertEqual(result.returncode, 0)
        self.assertIn("+", result.stdout)
        self.assertEqual(self.path.read_bytes(), before)
        self.assertEqual(self.path.stat().st_mtime_ns, stamp)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o640)
        self.assertFalse(self.path.with_name("hooks.json.agent-status.bak").exists())

    def test_invalid_json_utf8_and_empty_file_are_untouched(self):
        self.home.mkdir()
        for raw in [b"not json", b"{", b"", b"\xff"]:
            with self.subTest(raw=raw):
                self.path.write_bytes(raw)
                stamp = self.path.stat().st_mtime_ns
                result = self.run_installer(self.cli)
                self.assertEqual(result.returncode, 1)
                self.assertNotIn("Traceback", result.stderr)
                self.assertEqual(self.path.read_bytes(), raw)
                self.assertEqual(self.path.stat().st_mtime_ns, stamp)

    def test_wrong_types_are_refused_including_unrelated_events(self):
        invalid = [[], {"hooks": None}, {"hooks": []}, {"hooks": {"Stop": {}}},
                   {"hooks": {"FutureEvent": "valuable"}}, {"hooks": {"Stop": [1]}},
                   {"hooks": {"Stop": [{"hooks": None}]}},
                   {"hooks": {"Stop": [{"hooks": [1]}]}},
                   {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": 1}]}]}},
                   {"hooks": {"Stop": [{"hooks": [{"type": "command", "command": ""}]}]}}]
        for obj in invalid:
            with self.subTest(obj=obj):
                before = self.write(obj)
                self.assertEqual(self.run_installer(self.cli).returncode, 1)
                self.assertEqual(self.path.read_bytes(), before)
                self.assertFalse(self.path.with_name("hooks.json.agent-status.bak").exists())

    def test_mixed_group_and_unknown_settings_are_preserved_on_install_remove(self):
        other = {"type": "command", "command": "echo valuable", "timeout": 77}
        group = {"matcher": "my-tool", "custom": "preserve", "hooks": [
            {"type": "command", "command": "/old/agent-status hook codex"}, other]}
        self.write({"setting": "é", "hooks": {"Stop": [group], "FutureEvent": []}})
        self.assertEqual(self.run_installer(self.cli).returncode, 0)
        data = json.loads(self.path.read_text())
        self.assertEqual(data["setting"], "é")
        self.assertEqual(data["hooks"]["Stop"][0], {**group, "hooks": [other]})
        self.assertEqual(data["hooks"]["FutureEvent"], [])
        self.assertEqual(self.run_installer("--remove").returncode, 0)
        self.assertEqual(json.loads(self.path.read_text())["hooks"], {"Stop": [{**group, "hooks": [other]}], "FutureEvent": []})

    def test_literal_echo_of_marker_is_not_owned(self):
        handler = {"type": "command", "command": "echo 'agent-status hook codex'"}
        self.assertFalse(installer.is_ours(handler))
        self.write({"hooks": {"Stop": [{"hooks": [handler]}]}})
        self.assertEqual(self.run_installer("--remove").returncode, 0)
        self.assertEqual(json.loads(self.path.read_text())["hooks"]["Stop"][0]["hooks"], [handler])

    def test_missing_cli_command_returns_empty_json(self):
        result = subprocess.run(installer.hook_command(self.cli), shell=True, executable="/bin/sh",
                                cwd=self.root, input="{}", capture_output=True, text=True)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "{}\n")
        self.assertEqual(result.stderr, "")

    def test_quoted_cli_path_is_literal_and_receives_stdin(self):
        cli = self.root / "agent status'$(touch SHOULD_NOT_EXIST)"
        output = self.root / "invocation.json"
        cli.write_text("#!/usr/bin/env python3\nimport json,sys\nfrom pathlib import Path\n"
                       + f"Path({str(output)!r}).write_text(json.dumps([sys.argv[1:],sys.stdin.read()]))\n"
                       + "print('{}')\n")
        cli.chmod(0o700)
        result = subprocess.run(installer.hook_command(str(cli)), shell=True, executable="/bin/sh",
                                cwd=self.root, input='{"test":true}', capture_output=True, text=True)
        self.assertEqual(result.returncode, 0)
        self.assertEqual(result.stdout, "{}\n")
        self.assertEqual(json.loads(output.read_text()), [["hook", "codex"], '{"test":true}'])
        self.assertFalse((self.root / "SHOULD_NOT_EXIST").exists())
        self.assertEqual(self.run_installer(str(cli)).returncode, 0)
        self.assertEqual(self.run_installer("--remove").returncode, 0)
        self.assertEqual(json.loads(self.path.read_text()), {})

    def test_backup_created_once_and_file_mode_preserved(self):
        before = self.write({"keep": "original"})
        self.path.chmod(0o640)
        self.assertEqual(self.run_installer(self.cli).returncode, 0)
        backup = self.path.with_name("hooks.json.agent-status.bak")
        self.assertEqual(backup.read_bytes(), before)
        self.assertEqual(stat.S_IMODE(self.path.stat().st_mode), 0o640)
        self.assertEqual(self.run_installer(str(self.root / "renamed-cli")).returncode, 0)
        self.assertEqual(backup.read_bytes(), before)

    def test_symlink_is_preserved(self):
        self.home.mkdir()
        real = self.root / "dotfiles.json"
        real.write_text('{"keep":true}')
        real.chmod(0o640)
        self.path.symlink_to(real)
        inode = self.path.lstat().st_ino
        self.assertEqual(self.run_installer(self.cli).returncode, 0)
        self.assertTrue(self.path.is_symlink())
        self.assertEqual(self.path.lstat().st_ino, inode)
        self.assertEqual(stat.S_IMODE(real.stat().st_mode), 0o640)
        self.assertTrue(json.loads(real.read_text())["keep"])

    def test_dangling_symlink_is_refused(self):
        self.home.mkdir()
        missing = self.root / "missing.json"
        self.path.symlink_to(missing)
        self.assertEqual(self.run_installer(self.cli).returncode, 1)
        self.assertTrue(self.path.is_symlink())
        self.assertFalse(missing.exists())

    def test_concurrent_edit_aborts_atomic_write(self):
        self.write({"old": True})
        state = installer.snapshot(self.path)
        concurrent = b'{"new":true}'
        self.path.write_bytes(concurrent)
        with self.assertRaises(installer.HooksError):
            installer.write_atomic(state, '{}\n')
        self.assertEqual(self.path.read_bytes(), concurrent)
        self.assertFalse(list(self.home.glob(".agent-status-codex-*")))

    def test_symlink_retarget_aborts_without_touching_either_file(self):
        self.home.mkdir()
        first, second = self.root / "first.json", self.root / "second.json"
        first.write_text('{}'); second.write_text('{"second":true}')
        self.path.symlink_to(first)
        state = installer.snapshot(self.path)
        self.path.unlink(); self.path.symlink_to(second)
        with self.assertRaises(installer.HooksError):
            installer.write_atomic(state, '{"changed":true}')
        self.assertEqual(first.read_text(), '{}')
        self.assertEqual(second.read_text(), '{"second":true}')

    def test_edit_during_backup_is_detected_before_replace(self):
        self.write({"old": True})
        state = installer.snapshot(self.path)
        original_backup = installer.backup_once
        def change_after_backup(*args):
            result = original_backup(*args)
            self.path.write_text('{"concurrent":true}')
            return result
        with mock.patch.object(installer, "backup_once", side_effect=change_after_backup):
            with self.assertRaises(installer.HooksError):
                installer.write_atomic(state, '{}\n')
        self.assertEqual(self.path.read_text(), '{"concurrent":true}')
        self.assertFalse(list(self.home.glob(".agent-status-codex-*")))

    def test_replace_failure_leaves_original_intact(self):
        before = self.write({"old": True})
        state = installer.snapshot(self.path)
        with mock.patch.object(installer.os, "replace", side_effect=OSError("simulated failure")):
            with self.assertRaises(OSError):
                installer.write_atomic(state, '{}\n')
        self.assertEqual(self.path.read_bytes(), before)
        self.assertFalse(list(self.home.glob(".agent-status-codex-*")))

    def test_template_matches_installer_events(self):
        hooks = json.loads((ROOT / "hooks/codex-hooks.json").read_text())["hooks"]
        self.assertEqual(set(hooks), set(installer.EVENTS))
        for groups in hooks.values():
            self.assertTrue(installer.is_ours(groups[0]["hooks"][0]))


if __name__ == "__main__":
    unittest.main()

