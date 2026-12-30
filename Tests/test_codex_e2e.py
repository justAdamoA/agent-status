#!/usr/bin/env python3
"""Codex E2E regression checks: reject false positives and preserve diagnostics when scenarios fail."""

import contextlib
import io
import json
import os
import shutil
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.request
from pathlib import Path
from unittest.mock import Mock, patch

os.environ.pop("GITHUB_STEP_SUMMARY", None)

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

    def test_structured_question_requires_exact_attention_then_completion(self):
        question, done = final_event("question"), final_event()
        state = {"active": {"done": [done]}, "working": []}
        suite.assert_final(state, [question, done], "root", "workspace", "done", "Finished.", attention=("question",))
        for notifications in ([done], [question, question, done], [question, final_event("failed"), done]):
            with self.subTest(notifications=notifications), self.assertRaises(AssertionError):
                suite.assert_final(state, notifications, "root", "workspace", "done", "Finished.", attention=("question",))

    def test_question_pause_rejects_approval_flash_wrong_identity_and_working(self):
        question = final_event("question")
        suite.assert_attention({"active": {"question": [question]}}, "root", "workspace", "question", "Finished.")
        for state in ({"active": {}}, {"active": {"approval": [final_event("approval")]}},
                      {"active": {"question": [final_event("question", session="child")]}},
                      {"active": {"question": [question]}, "working": [{"id": "root"}]}):
            with self.subTest(state=state), self.assertRaises(AssertionError):
                suite.assert_attention(state, "root", "workspace", "question", "Finished.")

    def test_cancel_rejects_late_completion_even_after_another_clear(self):
        cleared = {"active": {}, "working": []}
        approval = final_event("approval")
        suite.assert_quiet(cleared, [approval], before=("approval",))
        for notifications in ([approval, final_event()], [approval, final_event("failed")],
                              [approval, final_event("question")], [approval, approval]):
            with self.subTest(notifications=notifications), self.assertRaises(AssertionError):
                suite.assert_quiet(cleared, notifications, before=("approval",))
        with self.assertRaises(AssertionError):
            suite.assert_quiet({"working": [{"id": "root"}]}, [])

    def test_same_turn_clarification_preserves_root_identity(self):
        from types import SimpleNamespace

        with tempfile.TemporaryDirectory() as tmp:
            directory = Path(tmp)
            start, follow_up = hook(), hook()
            path = str(directory / "home/.codex/rollout.jsonl")
            for event in (start, follow_up):
                event["request"]["codexEvent"]["transcriptPath"] = path
            start["response"] = {"active": {}, "working": [{"id": "root"}]}
            follow_up["response"] = {"active": {"question": [final_event("question")]}, "working": []}
            ctx = suite.Ctx(directory, "codex", Path("/unused"), SimpleNamespace(events=[start, follow_up]), None)
            self.assertEqual(ctx.identity()[:2], ("root", "turn"))
            follow_up["request"]["codexEvent"]["turnId"] = "different-turn"
            with self.assertRaises(AssertionError):
                ctx.identity()

    def test_concurrent_state_preserves_b_done_while_a_is_working(self):
        a_focus, b_focus = {"itermSessionId": "a"}, {"itermSessionId": "b"}
        a = {"id": "a", "agent": "codex", "project": "workspace", "focus": a_focus}
        b = final_event(session="b") | {"focus": b_focus}
        expected = {"working": {"a": a_focus}, "active": {"b": ("done", "Finished.", b_focus)}}
        suite.assert_multi_session_state({"working": [a], "active": {"done": [b]}}, "workspace", **expected)
        for state in ({"working": [a], "active": {}}, {"working": [], "active": {"done": [b]}},
                      {"working": [a], "active": {"done": [b | {"conversationId": "a"}]}},
                      {"working": [a, a], "active": {"done": [b]}}):
            with self.subTest(state=state), self.assertRaises(AssertionError):
                suite.assert_multi_session_state(state, "workspace", **expected)
        suite.assert_multi_session_state({"working": [], "active": {"done": [b]}}, "workspace",
                                         working={}, active=expected["active"])

    def test_two_completed_sessions_keep_both_events_on_the_same_light(self):
        focus = {"itermSessionId": "tab"}
        a, b = [final_event(session=name) | {"focus": focus} for name in ("a", "b")]
        expected = {name: ("done", "Finished.", focus) for name in ("a", "b")}
        suite.assert_multi_session_state({"active": {"done": [a, b]}}, "workspace", working={}, active=expected)
        for events in ([a], [b], [a, a]):
            with self.subTest(events=events), self.assertRaises(AssertionError):
                suite.assert_multi_session_state({"active": {"done": events}}, "workspace", working={}, active=expected)

    def test_concurrent_state_rejects_focus_and_project_crossing_sessions(self):
        a_focus, b_focus = {"itermSessionId": "a"}, {"itermSessionId": "b"}
        a = {"id": "a", "agent": "codex", "project": "workspace", "focus": a_focus}
        b = final_event(session="b") | {"focus": b_focus}
        for wrong_a, wrong_b in ((a | {"focus": b_focus}, b), (a, b | {"focus": a_focus}),
                                 (a | {"project": "other"}, b), (a, b | {"agent": "claude"})):
            with self.subTest(a=wrong_a, b=wrong_b), self.assertRaises(AssertionError):
                suite.assert_multi_session_state({"working": [wrong_a], "active": {"done": [wrong_b]}}, "workspace",
                                                 working={"a": a_focus}, active={"b": ("done", "Finished.", b_focus)})

    def test_focus_checks_every_field_on_every_hook(self):
        expected = {"bundleId": "com.googlecode.iterm2", "itermSessionId": "tab", "tmuxPane": "%91"}
        events = [hook(name) for name in ("SessionStart", "UserPromptSubmit", "Stop", "SessionEnd")]
        for record in events:
            record["request"]["focus"] = expected
        final = final_event() | {"focus": expected}
        state = {"active": {"done": [final]}}
        suite.assert_focus(events, [final], state, expected)
        for index in range(len(events)):
            for field in expected:
                incomplete = {key: value for key, value in expected.items() if key != field}
                wrong = [r if i != index else {"request": r["request"] | {"focus": incomplete}} for i, r in enumerate(events)]
                with self.subTest(index=index, field=field), self.assertRaises(AssertionError):
                    suite.assert_focus(wrong, [final], state, expected)

    def test_focus_checks_native_working_lights_and_notifications(self):
        expected, stale = {"itermSessionId": "current"}, {"itermSessionId": "another-tab"}
        events = [hook()]
        events[0]["request"]["focus"] = expected
        good = final_event() | {"focus": expected}
        bad = good | {"focus": stale}
        for notifications, state in (([bad], {"active": {"done": [good]}}),
                                     ([good], {"active": {"done": [bad]}}),
                                     ([good], {"working": [{"id": "root", "focus": stale}]})):
            with self.subTest(state=state), self.assertRaises(AssertionError):
                suite.assert_focus(events, notifications, state, expected)

    def test_fail_open_requires_zero_exit_empty_json_and_bounded_time(self):
        suite.assert_fail_open(subprocess.CompletedProcess("hook", 0, "{}\n", ""), 0.1)
        for proc, elapsed in ((subprocess.CompletedProcess("hook", 1, "{}", "failed"), 0.1),
                              (subprocess.CompletedProcess("hook", 0, "", ""), 0.1),
                              (subprocess.CompletedProcess("hook", 0, "{}\ndebug", ""), 0.1),
                              (subprocess.CompletedProcess("hook", 0, "{}", ""), 3.0)):
            with self.subTest(proc=proc, elapsed=elapsed), self.assertRaises(AssertionError):
                suite.assert_fail_open(proc, elapsed)


class MockTests(unittest.TestCase):
    def request(self, mock):
        return urllib.request.Request(mock.base_url + "/responses", data=json.dumps({
            "model": suite.MODEL, "tools": [{"type": "function", "name": "test"}],
            "input": [{"role": "user", "content": "Test gate"}],
        }).encode(), headers={"Content-Type": "application/json"})

    def test_response_finishes_only_after_driver_releases_it(self):
        gate, started, completed = threading.Event(), threading.Event(), threading.Event()
        failures = []
        with suite.MockOpenAIServer(suite.MODEL) as mock:
            mock.set_responses([suite.OpenAIResponse(text="Gated reply", hold_seconds=3, release=gate)])

            def read():
                try:
                    with urllib.request.urlopen(self.request(mock), timeout=4) as response:
                        for line in response:
                            if b'"type": "response.output_text.delta"' in line:
                                started.set()
                            if b'"type": "response.completed"' in line:
                                completed.set()
                except Exception as exc:
                    failures.append(exc)

            reader = threading.Thread(target=read, daemon=True)
            reader.start()
            try:
                self.assertTrue(started.wait(2), "gated response never started")
                self.assertFalse(completed.is_set(), "mock completed before input was submitted")
            finally:
                gate.set()
                reader.join(timeout=4)
            self.assertFalse(reader.is_alive())
            self.assertEqual(failures, [])
            self.assertTrue(completed.is_set())

    def test_unreleased_gate_times_out_without_inventing_completion(self):
        with suite.MockOpenAIServer(suite.MODEL) as mock:
            mock.set_responses([suite.OpenAIResponse(text="Unreleased", hold_seconds=0.1, release=threading.Event())])
            with urllib.request.urlopen(self.request(mock), timeout=2) as response:
                output = response.read()
            self.assertIn(b"response.output_text.delta", output)
            self.assertNotIn(b'"type": "response.completed"', output)


class RunnerTests(unittest.TestCase):
    def approval_context(self, output):
        approved = threading.Event()
        approval = final_event("approval") | {"detail": "echo codex-escalated-ok"}
        paused = {"active": {"approval": [approval]}, "working": []}
        resumed = {"active": {}, "working": [{"id": "root"}]}
        pty = Mock()
        pty.wait_for_output.side_effect = lambda text, **_: text in output

        def send(data):
            # A press-only terminal cannot distinguish a second Enter from a held
            # submit key. Codex's view-transition guard consumes that early Enter.
            if data == "y":
                approved.set()

        pty.send.side_effect = send
        ctx = Mock()
        ctx.session.return_value = contextlib.nullcontext(pty)
        ctx.server.status.side_effect = lambda: resumed if approved.is_set() else paused
        ctx.server.wait_for.side_effect = lambda condition: self.assertTrue(condition())
        ctx.server.notifications = [approval]
        ctx.identity.return_value = ("root", "turn", Path("/unused"))
        ctx.mock.wait_served.side_effect = lambda count: count == 2 and approved.is_set()
        ctx.has_event.side_effect = lambda name: name == "PostToolUse" and approved.is_set()
        ctx.finish.side_effect = lambda *_, **__: self.assertTrue(approved.is_set())
        return ctx, pty

    def test_approval_resumes_when_early_enter_is_suppressed(self):
        ctx, pty = self.approval_context("1. Yes, proceed (y)\n2. Yes, and don't ask again (p)")
        suite.scenario_approval_exec_command(ctx)
        ctx.finish.assert_called_once_with("done", "Escalated command done.", allow_approval=True)

    def test_approval_requires_allow_once_option_before_sending_a_decision(self):
        ctx, pty = self.approval_context("Yes, and don't ask again (p)")
        with self.assertRaisesRegex(AssertionError, "approval UI never mounted"):
            suite.scenario_approval_exec_command(ctx)
        self.assertEqual(pty.send.call_count, 1, "sent an approval decision without the allow-once option")
        ctx.mock.wait_served.assert_not_called()
        ctx.finish.assert_not_called()

    def test_verified_concurrent_state_survives_session_cleanup(self):
        from types import SimpleNamespace

        event = hook(session="b")
        verified = {"active": {"done": [final_event(session="b")]}, "working": []}
        server = SimpleNamespace(records=[event], status=lambda: {"active": {}, "working": []})
        ctx = suite.Ctx(Path("/tmp/unused"), "codex", Path("/unused"), server, None)
        ctx.verified_state = verified
        ctx.capture()
        server.records = [event, hook("SessionEnd", session="b")]
        ctx.capture()
        self.assertEqual(ctx.verified_state, verified, "teardown overwrote the state asserted by the scenario")
        self.assertEqual(ctx.captured_records, [event], "teardown events entered the verified trace")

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
