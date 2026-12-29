#!/usr/bin/env python3
"""Live OpenCode V2 E2E tests: real server/TUI/plugin/CLI, local mock API and IPC recorder.

Each scenario owns a private server, home, workspace, and socket. No API keys or npm dependencies required.
"""

import argparse
import contextlib
import json
import os
import re
import shutil
import signal
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Callable, Iterator

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from common import (  # noqa: E402
    REPO_ROOT, PtySession, ScenarioResult, assert_working_then_final, clean_env,
    detect_version, emit_summary_and_artifacts, reqs, resolve_cli,
)
from mock_openai import (  # noqa: E402
    MockOpenAIServer, OpenAIResponse, error_response, slow_text_response, text_response, tool_call_response,
)
from socket_recorder import SocketRecorder  # noqa: E402

MODEL = "e2e/mock-model"
TERMINAL_KEYS = ("TERM_PROGRAM", "__CFBundleIdentifier", "ITERM_SESSION_ID", "TERM_SESSION_ID", "TMUX_PANE")
FOCUS_ENV = {
    "TERM_PROGRAM": "iTerm.app", "__CFBundleIdentifier": "com.googlecode.iterm2",
    "ITERM_SESSION_ID": "w0t0p0:E2E-OPENCODE-FOCUS", "TMUX_PANE": "%42",
}
EXPECTED_FOCUS = {
    "bundleId": "com.googlecode.iterm2", "itermSessionId": "w0t0p0:E2E-OPENCODE-FOCUS", "tmuxPane": "%42",
}


def require(condition: Any, message: str) -> None:
    if not condition:
        raise AssertionError(message)


def has_status(events: list[dict[str, Any]], status: str) -> bool:
    return any(r.get("action") == "set" and r.get("status") == status for r in reqs(events))


def has_action(events: list[dict[str, Any]], action: str) -> bool:
    return any(r.get("action") == action for r in reqs(events))


def assert_identity(events: list[dict[str, Any]]) -> str:
    items = reqs(events)
    ids = {r.get("conversationId") for r in items}
    require(len(ids) == 1, f"expected one conversationId; got {ids}")
    session_id = next(iter(ids))
    require(isinstance(session_id, str) and session_id.startswith("opencode:ses_"), f"invalid identity: {session_id!r}")
    require(all(r.get("agent") == "opencode" for r in items if r.get("action") != "clear"), "wrong agent")
    return session_id


def assert_final(events: list[dict[str, Any]], status: str, detail: str, *, working: bool = True) -> str:
    session_id = assert_identity(events)
    items = reqs(events)
    if working:
        ok, message = assert_working_then_final(
            events, "opencode", status, detail, project="workspace", same_conversation=True,
        )
        require(ok, message)
    final = items[-1]
    require(final.get("action") == "set" and final.get("status") == status, f"wrong final event: {final}")
    require(detail in (final.get("detail") or ""), f"missing final detail: {final}")
    require(final.get("project") == "workspace", f"wrong project: {final}")
    require(sum(r.get("action") == "set" and r.get("status") == status for r in items) == 1, "duplicate final light")
    return session_id


def assert_attention_resolved(events: list[dict[str, Any]], status: str, detail: str, final_detail: str) -> None:
    assert_final(events, "done", final_detail)
    items = reqs(events)
    attention = [i for i, r in enumerate(items) if r.get("action") == "set" and r.get("status") == status]
    require(len(attention) == 1, f"expected one {status}; got {items}")
    i = attention[0]
    require(detail in (items[i].get("detail") or ""), f"missing {status} detail")
    require(any(r.get("action") == "working_start" for r in items[:i]), "missing Working before input")
    require(any(r.get("action") == "working_start" for r in items[i + 1:-1]), "input never resumed Working")
    require(not any(r.get("action") == "set" and r.get("status") != status for r in items[:-1]), "unexpected light before Done")


def assert_focus(events: list[dict[str, Any]], expected: dict[str, str]) -> None:
    items = [r for r in reqs(events) if r.get("action") in ("working_start", "set")]
    require(items and all(r.get("focus") == expected for r in items), f"focus mismatch: {items}")


def assert_cleared_and_quiet(events: list[dict[str, Any]]) -> None:
    assert_identity(events)
    items = reqs(events)
    require(items[-1].get("action") == "clear", f"expected final clear: {items}")
    require(not any(r.get("status") in {"done", "failed", "question"} for r in items), f"unexpected terminal light after cancellation: {items}")


def wait_server_ready(url: str, process: subprocess.Popen, timeout: float = 15.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline and process.poll() is None:
        try:
            with urllib.request.urlopen(url + "/api/info", timeout=1.0):
                return True
        except urllib.error.HTTPError as exc:
            if exc.code == 401:  # The private server is ready but requires OPENCODE_PASSWORD.
                return True
        except (OSError, urllib.error.URLError):
            pass
        time.sleep(0.15)
    return False


def install_opencode_plugin(home_dir: Path, xdg_cfg: Path, cli_path: Path) -> None:
    installer = REPO_ROOT / "scripts" / "install-opencode-plugin.sh"
    env = dict(os.environ, HOME=str(home_dir), XDG_CONFIG_HOME=str(xdg_cfg), AGENT_STATUS_CLI=str(cli_path))
    res = subprocess.run(["bash", str(installer)], env=env, capture_output=True, text=True, timeout=15)
    require(res.returncode == 0, f"install-opencode-plugin.sh failed ({res.returncode}): {res.stderr or res.stdout}")


@dataclass
class Ctx:
    binary: str
    workspace: Path
    env: dict[str, str]
    recorder: SocketRecorder
    mock: MockOpenAIServer
    server_url: str
    stdout: str = ""
    stderr: str = ""
    exit_code: int = 0

    def run(self, prompt: str, *, session_id: str | None = None) -> subprocess.CompletedProcess[str]:
        args = [self.binary, "run", "--server", self.server_url, "--model", MODEL]
        if session_id:
            args += ["--session", session_id.removeprefix("opencode:")]
        proc = subprocess.run(args + [prompt], cwd=self.workspace, env=self.env, capture_output=True, text=True, timeout=25)
        self.stdout += proc.stdout
        self.stderr += proc.stderr
        self.exit_code = proc.returncode
        return proc

    def api(self, method: str, path: str, data: dict[str, Any] | None = None) -> Any:
        args = [self.binary, "--server", self.server_url, "api", method, path]
        if data is not None:
            args += ["--data", json.dumps(data)]
        proc = subprocess.run(args, cwd=self.workspace, env=self.env, capture_output=True, text=True, timeout=20)
        self.stderr += proc.stderr
        require(proc.returncode == 0, f"API {method} {path}: {proc.stderr or proc.stdout}")
        return json.loads(proc.stdout) if proc.stdout.strip() else None

    def wait_bound(self, session_id: str) -> None:
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            try:
                result = self.api("post", "/api/rpc/agent-status/bound", {"input": {"sessionID": session_id}})
                if isinstance(result, dict) and result.get("output") is True:
                    return
            except AssertionError:
                pass  # Plugin RPC registration can lag behind the TUI's first rendered frame.
            time.sleep(0.1)
        raise AssertionError("TUI never bound its terminal focus")

    @contextlib.contextmanager
    def tui(self, prompt: str, *, focus: dict[str, str] | None = None, session_id: str | None = None,
            wait_focus: bool = True) -> Iterator[PtySession]:
        # TUI startup sometimes selects an unavailable built-in model; pin the session before submitting a prompt.
        provider, model_id = MODEL.split("/", 1)
        model = {"providerID": provider, "id": model_id}
        if session_id:
            session_id = session_id.removeprefix("opencode:")
            self.api("post", f"/api/session/{session_id}/model", {"model": model})
        else:
            session_id = self.api("post", "/api/session", {
                "model": model, "location": {"directory": str(self.workspace)},
            })["data"]["id"]
        args = [self.binary, "--server", self.server_url, "--session", session_id]
        with PtySession(args + [str(self.workspace)], cwd=self.workspace, env=dict(self.env, **(focus or FOCUS_ENV))) as pty:
            try:
                # -p can leave an unsubmitted draft on slow startup; submit through the API after the TUI mounts.
                # Match one word of "E2E mock": the renderer can put cursor-position escapes between words.
                require(pty.wait_for_output("E2E"), "TUI never displayed the mock model")
                if wait_focus:
                    self.wait_bound(session_id)
                if prompt:
                    self.api("post", f"/api/session/{session_id}/prompt", {"text": prompt})
                yield pty
            finally:
                self.stdout += pty.output

    def wait_status(self, status: str, timeout: float = 15.0) -> None:
        require(
            self.recorder.wait_for(lambda ev: has_status(ev, status), timeout),
            f"no set({status}); served={self.mock.served} got {reqs(self.recorder.events)}",
        )

    def cancel(self, pty: PtySession) -> None:
        pty.send("\x1b")  # Esc (double-Esc cancels in OpenCode TUI)
        time.sleep(0.15)
        pty.send("\x1b")
        require(self.recorder.wait_for(lambda ev: has_action(ev, "clear"), 10), "no clear after Esc")
        time.sleep(1.5)
        assert_cleared_and_quiet(self.recorder.events)


def scenario_done(ctx: Ctx) -> str:
    # 1. Done (run without TUI -> focus must be empty!)
    ctx.mock.set_responses([text_response("All OpenCode checks passed.")])
    proc = ctx.run("Run a quick check")
    require(proc.returncode == 0, "headless run failed")
    ctx.wait_status("done")
    assert_final(ctx.recorder.events, "done", "All OpenCode checks passed.")
    assert_focus(ctx.recorder.events, {})
    return "one session: Working -> Done; headless focus empty"


def scenario_question_text(ctx: Ctx) -> str:
    # 2. Question (text ending with ?)
    ctx.mock.set_responses([text_response("Should I deploy this now?")])
    require(ctx.run("Ask me a question").returncode == 0, "headless run failed")
    ctx.wait_status("question")
    assert_final(ctx.recorder.events, "question", "Should I deploy this now?")
    return "one session: Working -> Question"


def scenario_failed_api_error(ctx: Ctx) -> str:
    # 3. Failed API error (fast errors may coalesce working_start + failed into a single set(failed))
    ctx.mock.set_responses([error_response(401, "Invalid mock API key")])
    require(ctx.run("Trigger an error").returncode != 0, "API failure unexpectedly exited zero")
    ctx.wait_status("failed")
    assert_final(ctx.recorder.events, "failed", "Invalid mock API key", working=False)
    return "one Failed with API error detail; no false Done"


def scenario_tui_focus_bind(ctx: Ctx) -> str:
    # 4. TUI focus binding (tui.ts RPC agent-status.bind -> ITERM_SESSION_ID reaches Done event)
    ctx.mock.set_responses([text_response("TUI bound reply.")])
    with ctx.tui("Say bound"):
        ctx.wait_status("done")
        assert_final(ctx.recorder.events, "done", "TUI bound reply.")
        assert_focus(ctx.recorder.events, EXPECTED_FOCUS)
    return "TUI RPC forwards bundleId / itermSessionId / tmuxPane on every event"


def scenario_approval_shell(ctx: Ctx) -> str:
    # 5. Approval (shell permission.asked -> set(approval) -> approve -> set(done))
    ctx.mock.set_responses([tool_call_response("shell", {"command": "echo opencode-approved"}), text_response("Shell approved.")])
    with ctx.tui("Run shell command") as pty:
        ctx.wait_status("approval")
        time.sleep(0.3)
        pty.send("\r")  # Confirm allow once
        ctx.wait_status("done")
        assert_attention_resolved(ctx.recorder.events, "approval", "shell", "Shell approved.")
        assert_focus(ctx.recorder.events, EXPECTED_FOCUS)
    return "Approval -> allow -> Working -> one Done, same session"


def scenario_question_tool(ctx: Ctx) -> str:
    # 6. Question tool (form.created -> set(question) with question detail, no approval flash)
    ctx.mock.set_responses([
        tool_call_response("question", {"questions": [{"question": "Which color do you prefer?", "header": "Color",
            "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": "Cool"}]}]}),
        text_response("Color noted."),
    ])
    with ctx.tui("Ask color") as pty:
        ctx.wait_status("question")
        time.sleep(0.3)
        pty.send("\r")  # Answer first option
        ctx.wait_status("done")
        assert_attention_resolved(ctx.recorder.events, "question", "Which color", "Color noted.")
    return "Question -> answer -> Working -> one Done; no Approval flash"


def scenario_interrupt_esc(ctx: Ctx) -> str:
    # 7. Interrupt (Esc during slow stream -> session.execution.interrupted -> clear)
    ctx.mock.set_responses([slow_text_response("Should be interrupted", hold_seconds=12.0)])
    with ctx.tui("Start slow reply") as pty:
        require(ctx.mock.wait_served(1), "model never started")
        require(ctx.recorder.wait_for(lambda ev: has_action(ev, "working_start"), 10), "no Working")
        time.sleep(0.4)
        ctx.cancel(pty)
    return "Working -> Esc -> clear; stays quiet"


def scenario_interrupt_during_tool(ctx: Ctx) -> str:
    ctx.mock.set_responses([tool_call_response("shell", {"command": "sleep 30"}), text_response("Should not finish.")])
    with ctx.tui("Run a long command") as pty:
        require(ctx.mock.wait_served(1), "model never started")
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            shells = ctx.api("get", "/api/shell")["data"]
            if any(s.get("command") == "sleep 30" and s.get("status") == "running" for s in shells):
                break
            time.sleep(0.1)
        else:
            raise AssertionError("shell execution never started")
        require(not has_status(ctx.recorder.events, "approval"), "allowed tool asked for approval")
        require(has_action(ctx.recorder.events, "working_start"), "no Working")
        ctx.cancel(pty)
    return "Esc during shell execution clears without a late terminal light"


def scenario_permission_denied(ctx: Ctx) -> str:
    ctx.mock.set_responses([tool_call_response("shell", {"command": "touch denied.txt"}), text_response("Should not run.")])
    with ctx.tui("Create denied.txt"):
        ctx.wait_status("approval")
        session_id = assert_identity(ctx.recorder.events).removeprefix("opencode:")
        pending = ctx.api("get", f"/api/session/{session_id}/permission")["data"]
        require(len(pending) == 1, f"expected one pending permission: {pending}")
        ctx.api("post", f"/api/session/{session_id}/permission/{pending[0]['id']}/reply", {"decision": "reject"})
        require(ctx.recorder.wait_for(lambda ev: has_action(ev, "clear") or has_status(ev, "failed"), 10), "rejection left Approval stuck")
        time.sleep(1.5)
        items = reqs(ctx.recorder.events)
        assert_identity(ctx.recorder.events)
        require(items[-1].get("action") == "clear" or items[-1].get("status") == "failed", f"wrong rejection outcome: {items}")
        require(not (ctx.workspace / "denied.txt").exists(), "rejected command executed")
        require(not has_status(ctx.recorder.events, "done"), "rejection emitted false Done")
    return "real permission rejection removes Approval and does not execute command"


def scenario_sandboxed_command_no_approval(ctx: Ctx) -> str:
    ctx.mock.set_responses([tool_call_response("shell", {"command": "echo e2e-safe"}), text_response("Safe command finished.")])
    require(ctx.run("Run allowed echo").returncode == 0, "allowed command failed")
    ctx.wait_status("done")
    assert_final(ctx.recorder.events, "done", "Safe command finished.")
    require(ctx.mock.served == 2, "tool continuation never reached model")
    require(not has_status(ctx.recorder.events, "approval"), "allowed tool flashed Approval")
    return "allowed shell -> Done, no Approval flash"


def scenario_retry_then_done(ctx: Ctx) -> str:
    ctx.mock.set_responses([error_response(429, "Retry this mock request"), text_response("Retry succeeded.")])
    require(ctx.run("Retry a transient model error").returncode == 0, "retry did not recover")
    ctx.wait_status("done")
    assert_final(ctx.recorder.events, "done", "Retry succeeded.")
    require(ctx.mock.served == 2, f"expected one retry; got {ctx.mock.served} model calls")
    require(not has_status(ctx.recorder.events, "failed"), "retry flashed Failed")
    return "transient API error -> retry -> one Done; no Failed flash"


def scenario_working_heartbeat(ctx: Ctx) -> str:
    ctx.mock.set_responses([slow_text_response("Should be cancelled", hold_seconds=75.0)])
    with ctx.tui("Keep working for a minute") as pty:
        require(ctx.mock.wait_served(1), "model never started")
        require(ctx.recorder.wait_for(lambda ev: sum(r.get("action") == "working_start" for r in reqs(ev)) >= 2, 70),
            "missing 60-second Working heartbeat")
        assert_identity(ctx.recorder.events)
        starts = [e["ts"] for e in ctx.recorder.events if e["request"].get("action") == "working_start"]
        require(starts[-1] - starts[0] >= 59, f"not a timed heartbeat: {starts}")
        assert_focus(ctx.recorder.events, EXPECTED_FOCUS)
        ctx.cancel(pty)
    return "60-second Working heartbeat keeps identity/focus; Esc clears it"


def scenario_late_focus_bind(ctx: Ctx) -> str:
    # Delay only this isolated TUI's RPC until its first unbound Working event arrives.
    tui = Path(ctx.env["XDG_CONFIG_HOME"]) / "opencode/plugins/agent-status/tui.ts"
    source = tui.read_text()
    call = "await context.client.rpc(AgentStatusRpc).bind({ sessionID, env }, { location });"
    require(source.count(call) == 1, "TUI focus fault-injection point changed")
    tui.write_text(source.replace(call,
        'while (!(await import("node:fs")).existsSync(join(homedir(), "focus-ready"))) '
        'await new Promise((resolve) => setTimeout(resolve, 50));\n' + call))
    ctx.mock.set_responses([slow_text_response("Late focus fixed.", hold_seconds=6.0)])
    with ctx.tui("Keep working while the terminal binds", wait_focus=False):
        require(ctx.recorder.wait_for(lambda ev: has_action(ev, "working_start"), 10), "no initial Working")
        first = reqs(ctx.recorder.events)[0]
        require(first.get("focus") == {}, f"terminal bound before fault injection: {first}")
        (Path(ctx.env["HOME"]) / "focus-ready").touch()
        require(ctx.recorder.wait_for(lambda ev: sum(r.get("action") == "working_start" for r in reqs(ev)) >= 2, 10),
            "late binding did not refresh Working immediately")
        starts = [event for event in ctx.recorder.events if event["request"].get("action") == "working_start"]
        require(starts[1]["ts"] - starts[0]["ts"] < 10, "focus waited for the 60-second heartbeat")
        require(starts[1]["request"].get("focus") == EXPECTED_FOCUS, "refreshed Working has no terminal focus")
        ctx.wait_status("done")
        assert_final(ctx.recorder.events, "done", "Late focus fixed.")
        assert_focus(ctx.recorder.events[1:], EXPECTED_FOCUS)
    return "late TUI binding immediately refreshes Working with focus, then exactly one Done"


def scenario_session_end_exit(ctx: Ctx) -> str:
    ctx.mock.set_responses([text_response("Ready to exit.")])
    with ctx.tui("Say ready") as pty:
        ctx.wait_status("done")
        session_id = assert_final(ctx.recorder.events, "done", "Ready to exit.")
        ctx.recorder.clear()
        pty.send("\x15/exit")
        time.sleep(0.3)
        pty.send("\r")
        require(ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), 10), "no clear on /exit")
        require(pty.wait_exit(5) == 0, "TUI did not exit cleanly")
        time.sleep(0.5)
        require(assert_identity(ctx.recorder.events) == session_id, "/exit cleared another session")
        assert_cleared_and_quiet(ctx.recorder.events)
    return "graceful TUI /exit clears exactly its own session"


def scenario_subagent_no_early_done(ctx: Ctx) -> str:
    ctx.mock.set_responses([
        tool_call_response("subagent", {"agent": "general", "description": "E2E child work", "prompt": "E2E_CHILD_REQUEST: say hi"}),
        OpenAIResponse(text="Subagent finished.", hold_seconds=2.0, prompt_contains="E2E_CHILD_REQUEST"),
        text_response("Waiting for subagent."), text_response("Main finished."),
    ])
    with ctx.tui("Spawn a subagent"):
        ctx.wait_status("done", 25)
        time.sleep(1.0)
        root = assert_final(ctx.recorder.events, "done", "Main finished.").removeprefix("opencode:")
        require(ctx.mock.served == 4, f"expected main/tool/child/wakeup turns; got {ctx.mock.served}")
        children = ctx.api("get", f"/api/session?parentID={root}")["data"]
        require(len(children) == 1, f"subagent not created: {children}")
        require(sum(r.get("action") == "set" for r in reqs(ctx.recorder.events)) == 1, "early/child completion light")
        assert_focus(ctx.recorder.events, EXPECTED_FOCUS)
    return "real subagent: root stays Working, then exactly one Done with root focus"


def scenario_subagent_background(ctx: Ctx, *, persistent: bool = False) -> str:
    marker = "E2E_CHILD_BACKGROUND_REQUEST"
    tool = tool_call_response("shell", {"command": "sleep 30", "background": True, "persistent": persistent})
    tool.prompt_contains = marker
    responses = [
        tool_call_response("subagent", {"agent": "general", "description": "Background child",
            "prompt": marker + ": start a background command and finish"}),
        tool,
        OpenAIResponse(text="Child initial reply.", hold_seconds=2.0, prompt_contains=marker),
    ]
    if not persistent:
        responses.append(OpenAIResponse(text="Child background settled.", prompt_contains=marker))
    ctx.mock.set_responses(responses + [text_response("Waiting for child background work."), text_response("Main background finished.")])
    with ctx.tui("Start a child with background work"):
        require(ctx.mock.wait_served(4, 20), f"initial turns incomplete: {ctx.mock.served}")
        time.sleep(4.5)
        root = assert_identity(ctx.recorder.events).removeprefix("opencode:")
        children = ctx.api("get", f"/api/session?parentID={root}")["data"]
        require(len(children) == 1, f"expected one child: {children}")
        shells = ctx.api("get", "/api/shell")["data"]
        running = [shell for shell in shells if shell.get("command") == "sleep 30" and shell.get("status") == "running"
            and shell.get("metadata", {}).get("sessionID") == children[0]["id"]]
        require(len(running) == 1, f"expected a live child background shell: {shells}")
        try:
            if not persistent:
                require(not has_status(ctx.recorder.events, "done"), "premature Done while the child background shell runs")
            require(ctx.recorder.wait_for(lambda ev: any(r.get("detail") == "Main background finished." for r in reqs(ev)),
                10 if persistent else 45), f"no final parent reply; served={ctx.mock.served}")
            assert_final(ctx.recorder.events, "done", "Main background finished.")
            assert_focus(ctx.recorder.events, EXPECTED_FOCUS)
        finally:
            if persistent:
                # This scenario owns the synthetic sleep process; do not leave a persistent server behind.
                with contextlib.suppress(ProcessLookupError):
                    os.kill(running[0]["pid"], signal.SIGTERM)
    return "persistent child shell does not hold Done" if persistent else "child background work finishes before exactly one root Done"


def scenario_subagent_persistent(ctx: Ctx) -> str:
    return scenario_subagent_background(ctx, persistent=True)


def scenario_concurrent_sessions(ctx: Ctx) -> str:
    ctx.mock.set_responses([slow_text_response("A finished.", hold_seconds=5.0), text_response("B finished.")])
    b_env = dict(FOCUS_ENV, ITERM_SESSION_ID="w0t1p0:E2E-SECOND", TMUX_PANE="%43")
    with ctx.tui("Session A work") as a:
        require(ctx.mock.wait_served(1), "session A never reached model")
        with ctx.tui("Session B work", focus=b_env):
            require(ctx.recorder.wait_for(lambda ev: sum(r.get("status") == "done" for r in reqs(ev)) == 2, 20), "missing concurrent completions")
            items = reqs(ctx.recorder.events)
            dones = [r for r in items if r.get("action") == "set"]
            require([r.get("detail") for r in dones] == ["B finished.", "A finished."], f"wrong completion order: {dones}")
            ids = {r.get("conversationId") for r in dones}
            require(len(ids) == 2, "concurrent sessions share identity")
            for done in dones:
                events = [e for e in ctx.recorder.events if e["request"].get("conversationId") == done["conversationId"]]
                assert_final(events, "done", done["detail"])
                expected = EXPECTED_FOCUS if done["detail"] == "A finished." else dict(EXPECTED_FOCUS, itermSessionId="w0t1p0:E2E-SECOND", tmuxPane="%43")
                assert_focus(events, expected)
    return "two concurrent sessions: B finishes first; separate IDs and terminal bindings"


def scenario_reload_rebind(ctx: Ctx) -> str:
    ctx.mock.set_responses([text_response("Before reload.")])
    with ctx.tui("Say before reload") as pty:
        ctx.wait_status("done")
        session_id = assert_final(ctx.recorder.events, "done", "Before reload.")
        ctx.api("post", "/api/location/reload", {})
        ctx.recorder.clear()
        ctx.mock.set_responses([slow_text_response("After reload.", hold_seconds=1.5)])
        pty.send("Say after reload")
        time.sleep(0.3)
        pty.send("\r")
        ctx.wait_status("done", 20)
        require(assert_final(ctx.recorder.events, "done", "After reload.") == session_id, "reload changed session")
        final = reqs(ctx.recorder.events)[-1]
        require(final.get("focus") == EXPECTED_FOCUS, f"TUI failed to rebind after reload: {final}")
    return "same TUI/session regains full terminal focus after server plugin reload"


def scenario_reload_during_approval(ctx: Ctx) -> str:
    ctx.mock.set_responses([tool_call_response("shell", {"command": "echo reload-test"}), text_response("Reload resumed.")])
    with ctx.tui("Run a command, then finish"):
        ctx.wait_status("approval")
        session_id = assert_identity(ctx.recorder.events)
        ctx.api("post", "/api/location/reload", {})
        ctx.wait_status("done", 20)
        require(assert_final(ctx.recorder.events, "done", "Reload resumed.") == session_id, "reload changed session")
        final = reqs(ctx.recorder.events)[-1]
        require(final.get("focus") == EXPECTED_FOCUS, f"lost terminal focus during active reload: {final}")
        assert_focus(ctx.recorder.events, EXPECTED_FOCUS)
    return "reload cancels approval and resumes an instant reply with one Done and full terminal focus"


def scenario_fail_open(ctx: Ctx) -> str:
    ctx.mock.set_responses([text_response("Fail-open reply.")])
    proc = ctx.run("Say fail-open")
    require(proc.returncode == 0 and "Fail-open reply." in proc.stdout, "missing app/CLI broke OpenCode turn")
    require(ctx.mock.served == 1, "turn never reached mock model")
    require(not ctx.recorder.events, "fault injection unexpectedly delivered IPC")
    return "OpenCode completes normally despite missing AgentStatus app/CLI"


SCENARIOS: list[tuple[str, Callable[[Ctx], str]]] = [
    ("done", scenario_done), ("question_text", scenario_question_text), ("failed_api_error", scenario_failed_api_error),
    ("tui_focus_bind", scenario_tui_focus_bind), ("approval_shell", scenario_approval_shell),
    ("question_tool", scenario_question_tool), ("interrupt_esc", scenario_interrupt_esc),
    ("interrupt_during_tool", scenario_interrupt_during_tool), ("permission_denied", scenario_permission_denied),
    ("sandboxed_command_no_approval", scenario_sandboxed_command_no_approval),
    ("retry_then_done", scenario_retry_then_done), ("working_heartbeat", scenario_working_heartbeat),
    ("late_focus_bind", scenario_late_focus_bind),
    ("session_end_exit", scenario_session_end_exit), ("subagent_no_early_done", scenario_subagent_no_early_done),
    ("subagent_background", scenario_subagent_background), ("subagent_persistent", scenario_subagent_persistent),
    ("concurrent_sessions", scenario_concurrent_sessions), ("reload_rebind", scenario_reload_rebind),
    ("reload_during_approval", scenario_reload_during_approval),
    ("missing_app_fail_open", scenario_fail_open), ("missing_cli_fail_open", scenario_fail_open),
]


def run_scenario(binary: str, cli: Path, name: str, fn: Callable[[Ctx], str], artifacts_dir: str | None) -> ScenarioResult:
    start = time.monotonic()
    result = ScenarioResult(name, False, 0, "", [], exit_code=-1)
    with tempfile.TemporaryDirectory(prefix="as-e2e-oc-") as work_tmp, tempfile.TemporaryDirectory(prefix="oc-") as sock_tmp:
        work = Path(work_tmp).resolve()
        home, workspace = work / "home", work / "workspace"
        config, data, cache = work / "config", work / "data", work / "cache"
        process = None
        ctx = None
        logs = work / "server.log"
        try:
            for d in (home, workspace, config, data, cache):
                d.mkdir()
            install_opencode_plugin(home, config, cli)
            (config / "opencode" / "opencode.json").write_text(json.dumps({
                "$schema": "https://opencode.ai/config.json", "update": "disable", "model": MODEL,
                "providers": {"e2e": {
                    "package": "@opencode/ai/providers/openai-compatible/responses",
                    "settings": {"apiKey": "sk-mock-e2e-key", "transport": "http"},
                    "models": {"mock-model": {"name": "E2E mock", "capabilities": {"tools": True},
                        "limit": {"context": 128000, "output": 4096}}},
                }},
                "policies": [
                    {"action": "provider.use", "resource": "*", "effect": "deny"},
                    {"action": "provider.use", "resource": "e2e", "effect": "allow"},
                ],
                "permissions": [
                    {"action": "shell", "resource": "*", "effect": "ask"},
                    {"action": "shell", "resource": "sleep 30", "effect": "allow"},
                    {"action": "shell", "resource": "echo e2e-safe", "effect": "allow"},
                ],
            }), encoding="utf-8")
            with SocketRecorder(Path(sock_tmp).resolve() / "ipc.sock") as recorder, MockOpenAIServer("mock-model") as mock:
                path = config / "opencode" / "opencode.json"
                settings = json.loads(path.read_text())
                settings["providers"]["e2e"]["settings"]["baseURL"] = mock.base_url
                path.write_text(json.dumps(settings), encoding="utf-8")
                base = {k: v for k, v in os.environ.items() if not k.startswith("OPENCODE") and k not in TERMINAL_KEYS}
                env = clean_env(base, HOME=str(home), XDG_CONFIG_HOME=str(config), XDG_DATA_HOME=str(data),
                    XDG_CACHE_HOME=str(cache), AGENT_STATUS_CLI=str(cli), AGENT_STATUS_SOCKET=str(recorder.socket_path),
                    OPENAI_API_KEY="sk-mock-e2e-key", OPENCODE_PASSWORD="mock-e2e-password")
                # Strip terminal env from the server process (matches real background service behavior)
                server_env = dict(env)
                for key in TERMINAL_KEYS:
                    server_env.pop(key, None)
                if name == "missing_app_fail_open":
                    server_env["AGENT_STATUS_SOCKET"] = str(Path(sock_tmp) / "missing.sock")
                if name == "missing_cli_fail_open":
                    server_env["AGENT_STATUS_CLI"] = str(work / "missing-agent-status")
                with socket.socket() as sock:
                    sock.bind(("127.0.0.1", 0))
                    port = sock.getsockname()[1]
                url = f"http://127.0.0.1:{port}"
                ctx = Ctx(binary, workspace, env, recorder, mock, url)
                with logs.open("w") as output:
                    process = subprocess.Popen([binary, "serve", "--hostname", "127.0.0.1", "--port", str(port)],
                        cwd=workspace, env=server_env, stdout=output, stderr=output, text=True, start_new_session=True)
                    try:
                        require(wait_server_ready(url, process), f"OpenCode private server failed to start at {url}")
                        result.message = fn(ctx)
                        result.passed = True
                        result.exit_code = ctx.exit_code
                    finally:
                        try:
                            os.killpg(process.pid, signal.SIGTERM)
                        except ProcessLookupError:
                            pass
                        try:
                            process.wait(5)
                        except subprocess.TimeoutExpired:
                            os.killpg(process.pid, signal.SIGKILL)
                            process.wait(5)
                        result.events = recorder.events
        except subprocess.TimeoutExpired as exc:
            result.message = f"timed out after {exc.timeout}s"
            result.stdout = exc.stdout.decode(errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or "")
            result.stderr = exc.stderr.decode(errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or "")
        except Exception as exc:
            result.message = f"{type(exc).__name__}: {exc}"
        finally:
            if ctx:
                result.stdout = ctx.stdout + result.stdout
                result.stderr = ctx.stderr + result.stderr
            server_log = logs.read_text(errors="replace") if logs.exists() else ""
            for log in sorted((data / "opencode" / "log").glob("*.log")):
                server_log += f"\n{log.name}:\n" + log.read_text(errors="replace")
            result.stderr += "\nServer log:\n" + server_log[-2000:]
            if artifacts_dir:
                out = Path(artifacts_dir)
                out.mkdir(parents=True, exist_ok=True)
                (out / f"{name}-server.log").write_text(server_log, encoding="utf-8")
            result.duration_s = time.monotonic() - start
    return result


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for OpenCode V2 plugin.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    parser.add_argument("--only", action="append", help="Run only the named scenario (repeatable)")
    args = parser.parse_args()
    selected = [(n, f) for n, f in SCENARIOS if not args.only or n in args.only]
    results: list[ScenarioResult] = []
    version = "unknown"
    try:
        require(not args.only or len(selected) == len(set(args.only)), f"unknown --only scenario; known: {[n for n, _ in SCENARIOS]}")
        cli = resolve_cli(args.cli)
        binary = shutil.which("opencode")
        require(binary, "opencode executable not found")
        version = detect_version([binary, "--version"])
        require(re.fullmatch(r"opencode v2\.\d+\.\d+", version), f"expected OpenCode V2 stable CLI; got {version!r} at {binary}")
        print(f"Running OpenCode E2E suite ({version} at {binary}, cli={cli})", flush=True)
        for name, fn in selected:
            print(f"  -> {name} ...", end=" ", flush=True)
            result = run_scenario(binary, cli, name, fn, args.artifacts_dir)
            results.append(result)
            print(f"{'PASS' if result.passed else 'FAIL'} ({result.duration_s:.1f}s) - {result.message}", flush=True)
    except Exception as exc:
        results.append(ScenarioResult("setup", False, 0, str(exc), [], exit_code=-1))
    emit_summary_and_artifacts(agent="opencode", title="OpenCode V2 (`opencode`)", version=version,
        results=results, artifacts_dir=args.artifacts_dir)
    return 0 if results and all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
