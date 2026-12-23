#!/usr/bin/env python3
"""Codex E2E regression checks: reject false positives and preserve diagnostics when scenarios fail."""

import contextlib
import io
import json
import shutil
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path
from unittest.mock import patch

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "e2e"))
import run_codex as suite
from native_status import NativeStatusServer


def final_event(status="done", session="root"):
    return {"status": status, "conversationId": session, "agent": "codex", "project": "workspace", "detail": "Finished."}


def hook(name="UserPromptSubmit", session="root", turn="turn"):
    return {"request": {"agent": "codex", "project": "workspace", "conversationId": session,
                        "codexEvent": {"name": name, "turnId": turn}}}


class AssertionTests(unittest.TestCase):
    def test_headless_rejects_startup_failure_even_without_ipc(self):
        with self.assertRaises(AssertionError):
            suite.assert_headless(subprocess.CompletedProcess("codex", 17, "", "startup failed"), 0, [])

    def test_headless_requires_expected_reply_and_model_execution(self):
        proc = subprocess.CompletedProcess("codex", 0, "Headless Codex reply.", "")
        suite.assert_headless(proc, 1, [])
        for wrong_proc, served, events in (
            (subprocess.CompletedProcess("codex", 0, "", ""), 1, []),
            (proc, 0, []), (proc, 2, []), (proc, 1, [hook()]),
        ):
            with self.subTest(served=served, events=events), self.assertRaises(AssertionError):
                suite.assert_headless(wrong_proc, served, events)

    def test_final_requires_real_light_and_no_working(self):
        event = final_event()
        suite.assert_final({"active": {"done": [event]}, "working": []}, [event], "root", "workspace", "done", "Finished.")
        for state in ({"active": {}}, {"active": {"done": [event]}, "working": [{"id": "root"}]},
                      {"active": {"done": [event, event]}}):
            with self.subTest(state=state), self.assertRaises(AssertionError):
                suite.assert_final(state, [event], "root", "workspace", "done", "Finished.")

    def test_final_rejects_early_failure_and_duplicate_notifications(self):
        event = final_event()
        state = {"active": {"done": [event]}, "working": []}
        for notifications in ([], [event, event], [final_event("failed"), event], [final_event(session="child")]):
            with self.subTest(notifications=notifications), self.assertRaises(AssertionError):
                suite.assert_final(state, notifications, "root", "workspace", "done", "Finished.")

    def test_final_rejects_wrong_status_identity_project_and_detail(self):
        for key, value in (("status", "failed"), ("conversationId", "child"), ("agent", "agy"),
                           ("project", "other"), ("detail", "Commentary.")):
            event = final_event() | {key: value}
            with self.subTest(key=key), self.assertRaises(AssertionError):
                suite.assert_final({"active": {"done": [event]}}, [event], "root", "workspace", "done", "Finished.")

    def test_hook_identity_includes_clear_and_turn_correlation(self):
        suite.assert_identity([hook(), hook("SessionEnd", turn=None)], "root", "turn", "workspace")
        for wrong in (hook(session=None), hook(session="child"), hook(turn=None), hook(turn="old"),
                      hook("SessionEnd", session="other")):
            with self.subTest(wrong=wrong), self.assertRaises(AssertionError):
                suite.assert_identity([hook(), wrong], "root", "turn", "workspace")

    def test_user_prompt_must_activate_native_working(self):
        from types import SimpleNamespace

        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            request = hook()
            request["request"]["codexEvent"]["transcriptPath"] = str(directory / "home/.codex/rollout.jsonl")
            request["response"] = {"ok": True, "active": {}, "working": []}
            ctx = suite.Ctx(directory, "codex", Path("/unused"), SimpleNamespace(events=[request]), None)
            with self.assertRaisesRegex(AssertionError, "never activated native Working"):
                ctx.identity()
            request["response"]["working"] = [{"id": "root"}]
            self.assertEqual(ctx.identity()[:2], ("root", "turn"))


class RunnerTests(unittest.TestCase):
    def test_startup_failure_preserves_native_server_log_and_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            binary = directory / "server"
            binary.write_text("#!/bin/sh\necho 'native startup failed' >&2\nexit 23\n")
            binary.chmod(0o755)
            result = suite.run_scenario("codex", Path(shutil.which("true")), binary, "startup",
                                        lambda _: self.fail("scenario should not run"), str(directory / "artifacts"))
            self.assertFalse(result.passed)
            self.assertIn("exited 23", result.message)
            self.assertIn("native startup failed", result.stderr)
            self.assertIn("native startup failed", (directory / "artifacts/startup/server.log").read_text())

    def test_timeout_preserves_output_and_following_scenario_runs_in_fresh_home(self):
        homes = []
        with tempfile.TemporaryDirectory() as tmp, \
             patch.object(NativeStatusServer, "start"), patch.object(suite.MockOpenAIServer, "start"):
            def timeout(ctx):
                homes.append(ctx.codex_home)
                ctx.stdout = "TUI output\n"
                raise subprocess.TimeoutExpired("codex", 3, output=b"partial stdout", stderr=b"partial stderr")

            def following(ctx):
                homes.append(ctx.codex_home)
                self.assertNotEqual(homes[0], homes[1])
                self.assertFalse(homes[0].exists())
                return "following scenario ran"

            binary = Path(shutil.which("true"))
            failed = suite.run_scenario("codex", binary, binary, "timeout", timeout, tmp)
            passed = suite.run_scenario("codex", binary, binary, "following", following, tmp)
            self.assertFalse(failed.passed)
            self.assertEqual(failed.exit_code, -1)
            self.assertIn("TUI output", failed.stdout)
            self.assertIn("partial stdout", failed.stdout)
            self.assertIn("partial stderr", failed.stderr)
            self.assertIn("partial stdout", (Path(tmp) / "timeout/terminal.log").read_text())
            self.assertTrue(passed.passed, passed.message)

    def test_isolated_environment_drops_inherited_codex_and_openai_settings(self):
        with patch.object(NativeStatusServer, "start"), patch.object(suite.MockOpenAIServer, "start"), \
             patch.dict(suite.os.environ, {"CODEX_INTERNAL_ORIGINATOR_OVERRIDE": "user-session",
                                          "OPENAI_BASE_URL": "https://real-provider.invalid", "OPENAI_API_KEY": "real-key"}):
            def check(ctx):
                self.assertNotIn("CODEX_INTERNAL_ORIGINATOR_OVERRIDE", ctx.env)
                self.assertNotIn("OPENAI_BASE_URL", ctx.env)
                self.assertEqual(ctx.env["OPENAI_API_KEY"], "sk-mock-e2e-key")
                self.assertEqual(ctx.env["AGENT_STATUS_SOCKET"], str(ctx.server.socket_path))
                self.assertEqual(ctx.env["CODEX_HOME"], str(ctx.codex_home))
                config = (ctx.codex_home / "config.toml").read_text()
                self.assertIn(ctx.mock.base_url, config)
                self.assertIn('stream_max_retries = 0', config)
                return "isolated"

            binary = Path(shutil.which("true"))
            result = suite.run_scenario("codex", binary, binary, "isolation", check, None)
            self.assertTrue(result.passed, result.message)

    def test_artifact_failure_does_not_crash_the_runner(self):
        with patch.object(NativeStatusServer, "start"), patch.object(suite.MockOpenAIServer, "start"), \
             patch.object(suite, "write_artifacts", side_effect=OSError("unavailable directory")):
            binary = Path(shutil.which("true"))
            result = suite.run_scenario("codex", binary, binary, "artifact", lambda _: "ran", "/unused")
            self.assertFalse(result.passed)
            self.assertIn("writing artifacts failed", result.message)

    def test_unknown_scenario_writes_report_without_starting_codex(self):
        with tempfile.TemporaryDirectory() as tmp, \
             patch.object(sys, "argv", ["run_codex.py", "--only", "unknown", "--artifacts-dir", tmp]), \
             patch.object(suite, "run_scenario") as run, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(suite.main(), 1)
            run.assert_not_called()
            report = json.loads((Path(tmp) / "codex-e2e-report.json").read_text())
            self.assertIn("unknown scenario", report["results"][0]["message"])

    def test_unusable_codex_version_writes_preflight_report(self):
        with tempfile.TemporaryDirectory() as tmp, \
             patch.object(sys, "argv", ["run_codex.py", "--artifacts-dir", tmp]), \
             patch.object(suite.shutil, "which", return_value="/fake/codex"), \
             patch.object(suite, "detect_version", return_value="unknown"), contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(suite.main(), 1)
            report = json.loads((Path(tmp) / "codex-e2e-report.json").read_text())
            self.assertFalse(report["results"][0]["passed"])
            self.assertIn("not usable", report["results"][0]["message"])

    def test_native_records_ignore_partial_jsonl_writes(self):
        with tempfile.TemporaryDirectory() as tmp:
            server = NativeStatusServer(Path("/unused"), Path(tmp))
            server.log_path.write_bytes(b'{"type":"request","request":{"action":"ping"}}\n{"type":"\xf0\x9f')
            self.assertEqual(len(server.events), 1)


if __name__ == "__main__":
    unittest.main()
