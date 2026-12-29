#!/usr/bin/env python3
"""Regression tests for OpenCode E2E assertions, mock routing, and failure artifacts. No agent required."""

import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import unittest
import urllib.request
from pathlib import Path
from unittest.mock import MagicMock, call, patch

os.environ.pop("GITHUB_STEP_SUMMARY", None)

ROOT = Path(__file__).resolve().parent.parent
sys.path.insert(0, str(ROOT / "scripts" / "e2e"))

import run_opencode as suite  # noqa: E402
from common import ScenarioResult  # noqa: E402
from mock_openai import MockOpenAIServer, OpenAIResponse, text_response  # noqa: E402


def event(action, status=None, *, session="opencode:ses_a", detail="Finished.", focus=None):
    return {"request": {"action": action, "status": status, "agent": "opencode", "project": "workspace",
        "conversationId": session, "detail": detail, "focus": focus or {}}}


class AssertionTests(unittest.TestCase):
    def test_final_requires_same_session_including_clear(self):
        for foreign in (event("working_start", session="opencode:ses_b"), event("clear", session="opencode:ses_b")):
            with self.subTest(foreign=foreign), self.assertRaises(AssertionError):
                suite.assert_final([foreign, event("working_start"), event("set", "done")], "done", "Finished.")

    def test_final_requires_namespaced_identity_and_project(self):
        for session in (None, "", "ses_a", "opencode:"):
            with self.subTest(session=session), self.assertRaises(AssertionError):
                suite.assert_final([event("working_start", session=session), event("set", "done", session=session)], "done", "Finished.")
        final = event("set", "done")
        final["request"]["project"] = "wrong"
        with self.assertRaises(AssertionError):
            suite.assert_final([event("working_start"), final], "done", "Finished.")

    def test_duplicate_final_is_rejected(self):
        with self.assertRaises(AssertionError):
            suite.assert_final([event("working_start"), event("set", "done"), event("set", "done")], "done", "Finished.")

    def test_question_requires_resumption_and_completion(self):
        prefix = [event("working_start"), event("set", "question", detail="Which color?")]
        for items in (prefix, prefix + [event("set", "done")]):
            with self.subTest(items=items), self.assertRaises(AssertionError):
                suite.assert_attention_resolved(items, "question", "Which color", "Finished.")
        suite.assert_attention_resolved(prefix + [event("working_start"), event("set", "done")], "question", "Which color", "Finished.")

    def test_question_rejects_approval_flash(self):
        items = [event("working_start"), event("set", "approval"), event("set", "question", detail="Which color?"),
            event("working_start"), event("set", "done")]
        with self.assertRaises(AssertionError):
            suite.assert_attention_resolved(items, "question", "Which color", "Finished.")

    def test_cancel_rejects_late_completion_even_when_cleared_again(self):
        for items in ([event("working_start"), event("clear"), event("set", "done")],
                      [event("working_start"), event("set", "done"), event("clear")]):
            with self.subTest(items=items), self.assertRaises(AssertionError):
                suite.assert_cleared_and_quiet(items)
        suite.assert_cleared_and_quiet([event("working_start"), event("clear")])

    def test_focus_checks_every_field_and_event(self):
        good = [event("working_start", focus=suite.EXPECTED_FOCUS), event("set", "done", focus=suite.EXPECTED_FOCUS)]
        suite.assert_focus(good, suite.EXPECTED_FOCUS)
        for key in suite.EXPECTED_FOCUS:
            incomplete = {k: v for k, v in suite.EXPECTED_FOCUS.items() if k != key}
            with self.subTest(key=key), self.assertRaises(AssertionError):
                suite.assert_focus([event("working_start", focus=incomplete), good[-1]], suite.EXPECTED_FOCUS)


class MockTests(unittest.TestCase):
    def test_counts_reset_without_reusing_response_ids(self):
        mock = MockOpenAIServer()
        mock.set_responses([text_response("First")])
        first, _ = mock._pop_response({"messages": []})
        self.assertTrue(mock.wait_served(1, 0.1))
        mock.set_responses([text_response("Second")])
        self.assertEqual(mock.served, 0)
        self.assertEqual(mock.requests, [])
        second, _ = mock._pop_response({"messages": []})
        self.assertGreater(second, first)
        self.assertEqual(mock.served, 1)
        self.assertFalse(mock.wait_served(2, 0.05))

    def test_routes_child_prompt_without_consuming_parent_reply(self):
        mock = MockOpenAIServer()
        mock.set_responses([OpenAIResponse(text="Child", prompt_contains="CHILD"), text_response("Parent")])
        _, parent = mock._pop_response({"messages": [{"role": "user", "content": "Parent"},
            {"role": "assistant", "content": "CHILD"}]})
        _, child = mock._pop_response({"input": [{"role": "user", "content": "CHILD"}]})
        self.assertEqual(parent.text, "Parent")
        self.assertEqual(child.text, "Child")
        self.assertEqual(mock.served, 2)

    def test_auxiliary_requests_do_not_consume_scripted_turns(self):
        with MockOpenAIServer() as mock:
            mock.set_responses([text_response("Scripted reply")])
            for path in ("/chat/completions", "/responses"):
                request = urllib.request.Request(mock.base_url + path,
                    data=json.dumps({"model": "mock-model", "messages": [], "stream": False}).encode(),
                    headers={"Content-Type": "application/json"})
                with urllib.request.urlopen(request, timeout=2) as response:
                    self.assertIn(b"Mock Session", response.read())
            self.assertEqual(mock.served, 0)
            request = urllib.request.Request(mock.base_url + "/chat/completions",
                data=json.dumps({"model": "mock-model", "messages": [], "tools": [{"type": "function"}], "stream": False}).encode(),
                headers={"Content-Type": "application/json"})
            with urllib.request.urlopen(request, timeout=2) as response:
                self.assertIn(b"Scripted reply", response.read())
            self.assertEqual(mock.served, 1)


class RunnerTests(unittest.TestCase):
    def test_tui_pins_model_before_starting_new_or_existing_session(self):
        for existing in (None, "opencode:ses_existing"):
            with self.subTest(existing=existing), tempfile.TemporaryDirectory() as tmp:
                workspace = Path(tmp)
                ctx = suite.Ctx("opencode", workspace, {}, None, None, "http://127.0.0.1:4096")
                with patch.object(ctx, "api", side_effect=[{"data": {"id": "ses_created"}}, {"output": True}, None]) as api, \
                     patch.object(suite, "PtySession") as pty:
                    timeline = MagicMock()
                    timeline.attach_mock(api, "api")
                    timeline.attach_mock(pty, "pty")
                    terminal = pty.return_value.__enter__.return_value
                    terminal.output = "TUI output"
                    terminal.wait_for_output.return_value = True
                    with ctx.tui("Ask color", session_id=existing):
                        pass
                    model = {"providerID": "e2e", "id": "mock-model"}
                    expected = call.api("post", "/api/session/ses_existing/model", {"model": model}) if existing else \
                        call.api("post", "/api/session", {"model": model, "location": {"directory": str(workspace)}})
                    self.assertEqual(timeline.mock_calls[0], expected)
                    session = "ses_existing" if existing else "ses_created"
                    self.assertEqual(pty.call_args.args[0], ["opencode", "--server", ctx.server_url,
                        "--session", session, str(workspace)])
                    timeline.assert_has_calls([
                        call.pty().__enter__().wait_for_output("E2E"),
                        call.api("post", "/api/rpc/agent-status/bound", {"input": {"sessionID": session}}),
                        call.api("post", f"/api/session/{session}/prompt", {"text": "Ask color"}),
                    ])
                    self.assertEqual(api.call_count, 3)
                    terminal.send.assert_not_called()
                    self.assertEqual(ctx.stdout, "TUI output")

    def test_tui_submits_once_after_delayed_split_readiness_marker(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            binary = path / "opencode"
            binary.write_text(f"#!{sys.executable}\n" + """
import os, time
os.write(1, b'Build: E')
time.sleep(0.2)
os.write(1, b'2E\\x1b[37;18Hmock\\n')
time.sleep(10)
""")
            binary.chmod(0o755)
            ctx = suite.Ctx(str(binary), path, dict(os.environ), None, None, "http://127.0.0.1:4096")
            with patch.object(ctx, "api", side_effect=[{"data": {"id": "ses_created"}}, {"output": True}, None]) as api:
                with ctx.tui("Ask color") as pty:
                    self.assertIn("E2E", pty.output)
                    self.assertEqual(api.call_count, 3)
                    self.assertEqual(api.call_args, call("post", "/api/session/ses_created/prompt", {"text": "Ask color"}))

    def test_terminal_binding_retries_registration_errors_and_unbound_sessions(self):
        ctx = suite.Ctx("opencode", Path("/workspace"), {}, None, None, "http://127.0.0.1:4096")
        with patch.object(ctx, "api", side_effect=[AssertionError("RPC HTTP 400"), {"output": False}, {"output": True}]) as api, \
             patch.object(suite.time, "sleep"):
            ctx.wait_bound("ses_created")
        self.assertEqual(api.call_count, 3)
        api.assert_called_with("post", "/api/rpc/agent-status/bound", {"input": {"sessionID": "ses_created"}})

    def test_tui_binding_timeout_preserves_output_without_submitting(self):
        ctx = suite.Ctx("opencode", Path("/workspace"), {}, None, None, "http://127.0.0.1:4096")
        with patch.object(ctx, "api", side_effect=[{"data": {"id": "ses_created"}}, {"output": False}]) as api, \
             patch.object(suite, "PtySession") as pty, \
             patch.object(suite.time, "monotonic", side_effect=[0, 0, 11]), patch.object(suite.time, "sleep"):
            terminal = pty.return_value.__enter__.return_value
            terminal.output = "model ready but focus not bound"
            terminal.wait_for_output.return_value = True
            with self.assertRaisesRegex(AssertionError, "TUI never bound its terminal focus"):
                with ctx.tui("Ask color"):
                    self.fail("prompt submitted before focus binding")
            self.assertEqual(api.call_count, 2)
            self.assertEqual(ctx.stdout, terminal.output)
            pty.return_value.__exit__.assert_called_once()

    def test_tui_readiness_failure_preserves_output_without_submitting(self):
        ctx = suite.Ctx("opencode", Path("/workspace"), {}, None, None, "http://127.0.0.1:4096")
        with patch.object(ctx, "api", return_value={"data": {"id": "ses_created"}}) as api, \
             patch.object(suite, "PtySession") as pty:
            terminal = pty.return_value.__enter__.return_value
            terminal.output = "startup output"
            terminal.wait_for_output.return_value = False
            with self.assertRaisesRegex(AssertionError, "TUI never displayed the mock model"):
                with ctx.tui("Ask color"):
                    self.fail("scenario started before TUI was ready")
            self.assertEqual(api.call_count, 1)
            self.assertEqual(ctx.stdout, "startup output")
            pty.return_value.__exit__.assert_called_once()

    def test_tui_model_selection_failure_does_not_start_an_unpinned_session(self):
        ctx = suite.Ctx("opencode", Path("/workspace"), {}, None, None, "http://127.0.0.1:4096")
        with patch.object(ctx, "api", side_effect=AssertionError("mock model unavailable")), \
             patch.object(suite, "PtySession") as pty, self.assertRaisesRegex(AssertionError, "mock model unavailable"):
            with ctx.tui("Ask color"):
                pass
        pty.assert_not_called()

    def test_startup_failure_preserves_server_logs(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            binary = path / "opencode"
            binary.write_text("#!/bin/sh\necho 'startup failed' >&2\nexit 23\n")
            binary.chmod(0o755)
            result = suite.run_scenario(str(binary), Path(shutil.which("true")), "startup", lambda _: self.fail("scenario ran"), str(path / "artifacts"))
            self.assertFalse(result.passed)
            self.assertIn("private server failed to start", result.message)
            self.assertIn("startup failed", result.stderr)
            self.assertIn("startup failed", (path / "artifacts/startup-server.log").read_text())

    def test_timeout_preserves_output_and_next_scenario_runs(self):
        with tempfile.TemporaryDirectory() as tmp:
            path = Path(tmp)
            binary = path / "opencode"
            binary.write_text("#!/bin/sh\nsleep 10\n")
            binary.chmod(0o755)

            def timeout(ctx):
                ctx.stdout = "TUI output"
                raise subprocess.TimeoutExpired("opencode", 3, output=b"partial stdout", stderr=b"partial stderr")

            with patch.object(suite, "wait_server_ready", return_value=True):
                result = suite.run_scenario(str(binary), Path(shutil.which("true")), "timeout", timeout, str(path))
                following = suite.run_scenario(str(binary), Path(shutil.which("true")), "following", lambda _: "ran", str(path))
            self.assertFalse(result.passed)
            self.assertEqual(result.exit_code, -1)
            self.assertIn("partial stdout", result.stdout)
            self.assertIn("TUI output", result.stdout)
            self.assertIn("partial stderr", result.stderr)
            self.assertTrue(following.passed)

    def test_scenario_blocks_real_providers_and_strips_inherited_opencode_config(self):
        with tempfile.TemporaryDirectory() as tmp:
            binary = Path(tmp) / "opencode"
            binary.write_text("#!/bin/sh\nsleep 10\n")
            binary.chmod(0o755)

            def check(ctx):
                path = Path(ctx.env["XDG_CONFIG_HOME"]) / "opencode/opencode.json"
                config = json.loads(path.read_text())
                self.assertEqual(config["model"], "e2e/mock-model")
                self.assertEqual(set(config["providers"]), {"e2e"})
                self.assertEqual(config["providers"]["e2e"]["settings"]["baseURL"], ctx.mock.base_url)
                self.assertEqual(config["policies"], [
                    {"action": "provider.use", "resource": "*", "effect": "deny"},
                    {"action": "provider.use", "resource": "e2e", "effect": "allow"},
                ])
                self.assertNotIn("OPENCODE_CONFIG_CONTENT", ctx.env)
                self.assertNotIn("OPENCODE_SESSION_ID", ctx.env)
                return "isolated"

            with patch.object(suite, "wait_server_ready", return_value=True), \
                 patch.dict(suite.os.environ, {"OPENCODE_CONFIG_CONTENT": "user settings", "OPENCODE_SESSION_ID": "user session"}):
                result = suite.run_scenario(str(binary), Path(shutil.which("true")), "isolation", check, None)
            self.assertTrue(result.passed, result.message)

    def test_preflight_failures_write_report(self):
        with tempfile.TemporaryDirectory() as tmp:
            with patch.object(sys, "argv", ["run_opencode.py", "--cli", shutil.which("true"), "--artifacts-dir", tmp]), \
                 patch.object(suite.shutil, "which", return_value="/fake/opencode"), \
                 patch.object(suite, "detect_version", return_value="opencode v1.18.0"), \
                 contextlib.redirect_stdout(io.StringIO()):
                self.assertEqual(suite.main(), 1)
            report = json.loads((Path(tmp) / "opencode-e2e-report.json").read_text())
            self.assertFalse(report["results"][0]["passed"])
            self.assertIn("expected OpenCode V2", report["results"][0]["message"])

    def test_unknown_scenario_fails_before_starting_agent(self):
        with patch.object(sys, "argv", ["run_opencode.py", "--only", "unknown"]), \
             patch.object(suite, "run_scenario") as run, contextlib.redirect_stdout(io.StringIO()):
            self.assertEqual(suite.main(), 1)
            run.assert_not_called()


if __name__ == "__main__":
    unittest.main()
