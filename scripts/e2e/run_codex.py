#!/usr/bin/env python3
"""Real Codex TUI, installer, CLI, coordinator, transcript watcher, and StatusStore; local mock API only.

Each scenario owns fresh temporary homes, workspace, PTY, and native status server. No live app is touched.
"""

import argparse
import contextlib
import json
import os
import re
import shutil
import subprocess
import sys
import tempfile
import threading
import time
import traceback
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from common import REPO_ROOT, PtySession, ScenarioResult, clean_env, detect_version, emit_summary_and_artifacts, resolve_cli
from mock_openai import MockOpenAIServer, OpenAIResponse, error_response, request_user_text, slow_text_response, text_response, tool_call_response
from native_status import NativeStatusServer

MODEL = "agent-status-e2e"
STATUS_SERVER = REPO_ROOT / ".build-swiftc" / "e2e" / "agent-status-e2e-server"
FINAL_STATUSES = {"done", "question", "failed"}


def codex_event_name(request: dict[str, Any]) -> str:
    return str((request.get("codexEvent") or {}).get("name") or "")


def lights(state: dict[str, Any]) -> list[dict[str, Any]]:
    return [event for events in state.get("active", {}).values() for event in events]


def rollout_records(path: Path) -> list[dict[str, Any]]:
    return [json.loads(line) for line in path.read_bytes().splitlines(keepends=True) if line.endswith(b"\n")]


def assert_identity(events: list[dict[str, Any]], session_id: str, turn_id: str, project: str) -> None:
    assert events, "no hook IPC events"
    for record in events:
        request = record["request"]
        assert request.get("agent") == "codex", f"wrong agent: {request}"
        assert request.get("conversationId") == session_id, f"foreign/missing session: {request}"
        assert request.get("project") == project, f"wrong project: {request}"
        event = request.get("codexEvent") or {}
        if event.get("name") not in ("SessionStart", "SessionEnd"):
            assert event.get("turnId") == turn_id, f"foreign/missing turn: {event}"


def assert_final(
    state: dict[str, Any], notifications: list[dict[str, Any]],
    session_id: str, project: str, status: str, detail: str, *, attention: tuple[str, ...] = (),
) -> None:
    active = lights(state)
    assert len(active) == 1, f"expected exactly one {status} light, got {active}"
    event = active[0]
    assert event.get("status") == status, f"wrong final light: {event}"
    assert event.get("conversationId") == session_id, f"wrong final session: {event}"
    assert event.get("agent") == "codex" and event.get("project") == project, f"wrong final metadata: {event}"
    assert detail in (event.get("detail") or ""), f"wrong final detail: {event}"
    assert not state.get("working"), f"Working remained active: {state['working']}"
    finals = [event for event in notifications if event.get("status") in FINAL_STATUSES]
    assert [e.get("status") for e in finals] == [*attention, status], f"early/duplicate/wrong completion notifications: {finals}"
    assert all(e.get("conversationId") == session_id for e in finals), f"foreign completion notification: {finals}"


def assert_attention(state: dict[str, Any], session_id: str, project: str, status: str, detail: str) -> None:
    active = lights(state)
    assert len(active) == 1 and active[0].get("status") == status, f"expected one {status} light: {state}"
    event = active[0]
    assert event.get("conversationId") == session_id, f"foreign attention light: {event}"
    assert event.get("agent") == "codex" and event.get("project") == project, f"wrong attention metadata: {event}"
    assert detail in (event.get("detail") or ""), f"wrong attention detail: {event}"
    assert not state.get("working"), f"Working remained active during {status}: {state}"


def assert_quiet(state: dict[str, Any], notifications: list[dict[str, Any]], *, before: tuple[str, ...] = ()) -> None:
    assert not lights(state) and not state.get("working"), f"cancelled session restarted: {state}"
    assert [e.get("status") for e in notifications] == list(before), f"unexpected notifications after cancellation: {notifications}"


def assert_headless(proc: subprocess.CompletedProcess, served: int, events: list[dict[str, Any]]) -> None:
    assert proc.returncode == 0, f"codex exec exited {proc.returncode}: {proc.stderr}"
    assert "Headless Codex reply." in proc.stdout, f"codex exec did not return the mock reply: {proc.stdout}"
    assert served == 1, f"expected one headless model request, got {served}"
    assert not events, f"codex exec emitted hook IPC: {events}"


def assert_focus(events: list[dict[str, Any]], notifications: list[dict[str, Any]],
                 state: dict[str, Any], expected: dict[str, str]) -> None:
    assert events and notifications, "missing focus-bearing hook or final notification"
    for record in events:
        assert record["request"].get("focus") == expected, f"hook focus mismatch: {record['request']}"
    for event in [*notifications, *lights(state), *(state.get("working") or [])]:
        assert event.get("focus") == expected, f"app-state focus mismatch: {event}"


def assert_multi_session_state(
    state: dict[str, Any], project: str, *, working: dict[str, dict[str, str]],
    active: dict[str, tuple[str, str, dict[str, str]]],
) -> None:
    current_working = state.get("working") or []
    current_active = lights(state)
    assert len(current_working) == len(working) and {e.get("id") for e in current_working} == set(working), state
    assert len(current_active) == len(active) and {e.get("conversationId") for e in current_active} == set(active), state
    for event in [*current_working, *current_active]:
        assert event.get("agent") == "codex" and event.get("project") == project, f"wrong session metadata: {event}"
    for event in current_working:
        assert event.get("focus") == working[event["id"]], f"Working focus crossed sessions: {event}"
    for event in current_active:
        status, detail, focus = active[event["conversationId"]]
        assert event.get("status") == status and detail in (event.get("detail") or ""), f"wrong session light: {event}"
        assert event.get("focus") == focus, f"light focus crossed sessions: {event}"


def assert_fail_open(proc: subprocess.CompletedProcess, elapsed: float) -> None:
    assert proc.returncode == 0, f"hook exited {proc.returncode}: {proc.stderr}"
    assert proc.stdout.strip() == "{}", f"unexpected hook stdout: {proc.stdout!r}"
    assert elapsed < 3, f"hook blocked the agent for {elapsed:.1f}s"


@dataclass
class Ctx:
    work_dir: Path
    codex_bin: str
    cli_path: Path
    server: NativeStatusServer
    mock: MockOpenAIServer
    env: dict[str, str] = field(default_factory=dict)
    stdout: str = ""
    stderr: str = ""
    exit_code: int = 0
    captured_records: list[dict[str, Any]] | None = None
    verified_state: dict[str, Any] | None = None
    snapshots: dict[str, Any] = field(default_factory=dict)
    terminal_outputs: dict[str, str] = field(default_factory=dict)
    ignored_transcripts: set[Path] = field(default_factory=set)

    @property
    def workspace(self) -> Path:
        return self.work_dir / "workspace"

    @property
    def codex_home(self) -> Path:
        return self.work_dir / "home" / ".codex"

    def setup(self, stream_retries: int = 0) -> None:
        self.workspace.mkdir(parents=True, exist_ok=True)
        self.codex_home.mkdir(parents=True, exist_ok=True)
        base = {k: v for k, v in os.environ.items() if not k.startswith(("CODEX_", "OPENAI_"))}
        self.env = clean_env(
            base, HOME=str(self.codex_home.parent), CODEX_HOME=str(self.codex_home),
            OPENAI_API_KEY="sk-mock-e2e-key", AGENT_STATUS_SOCKET=str(self.server.socket_path),
            __CFBundleIdentifier="com.mitchellh.ghostty", ITERM_SESSION_ID="w0t0p0:CODEX-E2E", TMUX_PANE="%42",
        )
        self.configure(stream_retries)
        result = subprocess.run(
            [sys.executable, str(REPO_ROOT / "hooks" / "install-codex-hooks.py"), str(self.cli_path)],
            env=self.env, capture_output=True, text=True, timeout=15,
        )
        if result.returncode:
            raise RuntimeError(f"Codex hook installer failed: {result.stdout}{result.stderr}")

    def configure(self, stream_retries: int = 0) -> None:
        # Real Codex gates async questions on model metadata. Keep that capability explicit,
        # using the public ModelInfo schema instead of depending on a changing real-model catalog.
        catalog = self.codex_home / "e2e-model.json"
        shutil.copyfile(REPO_ROOT / "Tests" / "Fixtures" / "codex-e2e-model.json", catalog)
        (self.codex_home / "config.toml").write_text(
            f'model = "{MODEL}"\nmodel_provider = "mock"\napprovals_reviewer = "user"\n'
            f'model_catalog_json = {json.dumps(str(catalog))}\n'
            f'[model_providers.mock]\nname = "Mock"\nbase_url = "{self.mock.base_url}"\n'
            f'env_key = "OPENAI_API_KEY"\nwire_api = "responses"\nrequest_max_retries = 0\n'
            f'stream_max_retries = {stream_retries}\n', encoding="utf-8",
        )

    @contextlib.contextmanager
    def session(self, *, env: dict[str, str] | None = None, label: str | None = None) -> Iterator[PtySession]:
        with PtySession(
            [self.codex_bin, "--no-daemon", "--no-alt-screen", "--dangerously-bypass-hook-trust",
             "-a", "on-request", "-s", "workspace-write", "-m", MODEL],
            cwd=self.workspace, env=self.env if env is None else env,
        ) as pty:
            try:
                # The prompt glyph appears during loading; the configured model footer does not.
                # SessionStart can be deferred until the first prompt, so it is not a readiness signal.
                if not pty.wait_for_output("AgentStatus E2E", timeout=15):
                    raise TimeoutError("Codex TUI never mounted its input prompt")
                yield pty
            finally:
                if label is None:
                    self.stdout = pty.output
                else:
                    self.terminal_outputs[label] = pty.output
                    self.stdout = "\n\n".join(f"{name}:\n{output}" for name, output in self.terminal_outputs.items())
                self.capture()

    def capture(self) -> None:
        # Closing a second PTY can emit SessionEnd after the scenario has already asserted
        # its result. Keep that verified state/trace; the full log still includes teardown.
        if self.captured_records is None:
            self.captured_records = self.server.records
        if self.verified_state is None:
            with contextlib.suppress(OSError, RuntimeError):
                self.verified_state = self.server.status()

    def has_event(self, name: str) -> bool:
        return any(codex_event_name(record["request"]) == name for record in self.root_events())

    def root_events(self) -> list[dict[str, Any]]:
        return [record for record in self.server.events
                if Path((record["request"].get("codexEvent") or {}).get("transcriptPath") or "") not in self.ignored_transcripts]

    def tool_events(self, name: str, event_name: str) -> list[dict[str, Any]]:
        return [record for record in self.root_events()
                if codex_event_name(record["request"]) == event_name
                and record["request"]["codexEvent"].get("toolName") == name]

    def prompt_events(self) -> list[dict[str, Any]]:
        return [r for r in self.root_events() if codex_event_name(r["request"]) == "UserPromptSubmit"]

    def identity(self) -> tuple[str, str, Path]:
        starts = self.prompt_events()
        assert starts, "missing initial UserPromptSubmit"
        request = starts[0]["request"]
        event = request["codexEvent"]
        session_id, turn_id = request.get("conversationId"), event.get("turnId")
        assert session_id and turn_id and event.get("transcriptPath"), f"missing root identity: {request}"
        initial = starts[0]["response"]
        working = initial.get("working") or []
        assert len(working) == 1 and working[0].get("id") == session_id, f"user prompt never activated native Working: {initial}"
        assert not lights(initial), f"user prompt started with an attention light: {initial}"
        transcript = Path(event["transcriptPath"])
        assert transcript.is_relative_to(self.codex_home), f"transcript escaped the temporary Codex home: {transcript}"
        assert_identity(self.root_events(), session_id, turn_id, self.workspace.name)
        return session_id, turn_id, transcript

    def assert_working(self, *, attention: tuple[str, ...] = ()) -> None:
        self.server.wait_for(lambda: bool(self.server.status().get("working")))
        session_id, _, _ = self.identity()
        state = self.server.status()
        assert not lights(state), f"premature attention light: {lights(state)}"
        working = state.get("working") or []
        assert len(working) == 1 and working[0].get("id") == session_id, f"wrong Working session: {working}"
        assert [e.get("status") for e in self.server.notifications] == list(attention), f"premature notification: {self.server.notifications}"

    def paused(self, status: str, detail: str) -> None:
        self.server.wait_for(lambda: any(e.get("status") == status for e in lights(self.server.status())))
        session_id, _, _ = self.identity()
        assert_attention(self.server.status(), session_id, self.workspace.name, status, detail)
        assert [e.get("status") for e in self.server.notifications] == [status], f"duplicate/wrong attention notifications: {self.server.notifications}"

    def finish(self, status: str, detail: str, *, allow_approval: bool = False, attention: tuple[str, ...] = ()) -> None:
        self.server.wait_for(lambda: self.has_event("UserPromptSubmit"))
        _, current_turn, current_transcript = self.identity()
        # Explicit Question can already be lit before completion. Synchronize on the root outcome,
        # so its presence cannot make an unanswered-question assertion run prematurely.
        self.server.wait_for(lambda: any(
            record.get("type") == "event_msg"
            and record.get("payload", {}).get("type") == "task_complete"
            and record["payload"].get("turn_id") == current_turn
            for record in rollout_records(current_transcript)
        ), timeout=20)
        self.server.wait_for(lambda: any(e.get("status") == status for e in lights(self.server.status())), timeout=20)
        # Both Stop and the transcript watcher can arrive; count notifications after they settle.
        time.sleep(0.4)
        session_id, turn_id, transcript = self.identity()
        state = self.server.status()
        assert_final(state, self.server.notifications, session_id, self.workspace.name, status, detail, attention=attention)
        if not allow_approval:
            assert not any(e.get("status") == "approval" for e in self.server.notifications), "unexpected Approval flash"
        records = rollout_records(transcript)
        assert records, "no complete root rollout records"
        metadata = records[0]
        assert metadata.get("type") == "session_meta", f"invalid root rollout header: {metadata}"
        payload = metadata["payload"]
        assert payload.get("id") == session_id, f"rollout session differs from hooks: {payload}"
        assert payload.get("cwd") == str(self.workspace), f"rollout project differs from hooks: {payload}"
        assert payload.get("source") == "cli" or (
            payload.get("source") == "vscode" and payload.get("originator") == "codex-tui"
        ), f"not a supported local root rollout: {payload}"
        outcomes = [r["payload"] for r in records if r.get("type") == "event_msg"
                    and r.get("payload", {}).get("type") == "task_complete"
                    and r["payload"].get("turn_id") == turn_id]
        assert len(outcomes) == 1, f"expected one current root task_complete: {outcomes}"
        if status == "failed":
            assert outcomes[0].get("error"), f"missing terminal rollout error: {outcomes[0]}"
            assert not self.has_event("Stop"), "terminal API failure incorrectly supplied Stop"
        else:
            assert not outcomes[0].get("error"), f"unexpected terminal rollout error: {outcomes[0]}"
            assert self.has_event("Stop"), "normal completion never supplied Stop"
        self.verified_state = state

    def assert_clear(self) -> None:
        state = self.server.status()
        assert not lights(state) and not state.get("working"), f"session did not clear: {state}"
        self.verified_state = state

    def cleared_and_quiet(self, *, before: tuple[str, ...] = (), duration: float = 1.5) -> None:
        self.server.wait_for(lambda: self.has_event("Interrupt"))
        self.identity()
        deadline = time.monotonic() + duration
        while time.monotonic() < deadline:
            state = self.server.status()
            assert_quiet(state, self.server.notifications, before=before)
            time.sleep(0.05)
        self.assert_clear()


def send_prompt(pty: PtySession, text: str) -> None:
    # A busy TUI can read text and Enter together, treating Enter as a pasted newline.
    # Explicit paste boundaries keep submission separate even when all input is buffered.
    pty.send(f"\x1b[200~{text}\x1b[201~\r")


def scenario_non_interactive_ignored(ctx: Ctx) -> str:
    ctx.mock.set_responses([text_response("Headless Codex reply.")])
    proc = subprocess.run(
        [ctx.codex_bin, "exec", "-m", MODEL, "--skip-git-repo-check", "Say headless"],
        cwd=ctx.workspace, env=ctx.env, capture_output=True, text=True, timeout=20,
    )
    ctx.stdout, ctx.stderr, ctx.exit_code = proc.stdout, proc.stderr, proc.returncode
    assert_headless(proc, ctx.mock.served, ctx.server.events)
    ctx.assert_clear()
    assert not ctx.server.notifications, "headless execution emitted a notification"
    return "codex exec completed the mock reply; zero hook IPC, lights, or Working"


def scenario_done(ctx: Ctx) -> str:
    ctx.mock.set_responses([
        OpenAIResponse(tool_call=("exec_command", {"cmd": "exit 7"}), commentary="Checking before the final reply."),
        slow_text_response("All Codex checks passed.", hold_seconds=2),
    ])
    with ctx.session() as pty:
        send_prompt(pty, "Run a quick check")
        assert ctx.mock.wait_served(2), "tool result never reached the next model request"
        assert ctx.has_event("PostToolUse"), "command never completed"
        assert "code 7" in json.dumps(ctx.mock.requests[1]), "the command failure was not exercised"
        ctx.assert_working()
        ctx.finish("done", "All Codex checks passed.")
    return "commentary + failed tool + final streaming stayed Working; root completion emitted Done once"


def scenario_question_text(ctx: Ctx) -> str:
    ctx.mock.set_responses([slow_text_response("Should I deploy this now?", hold_seconds=2)])
    with ctx.session() as pty:
        send_prompt(pty, "Ask me a question")
        assert ctx.mock.wait_served(1), "model request never started"
        ctx.assert_working()
        ctx.finish("question", "Should I deploy this now?")
    return "final-text Question appeared once at root completion; Working cleared"


def scenario_question_tool(ctx: Ctx) -> str:
    question = "Which test option should I use?"
    gates = [threading.Event() for _ in range(3)]
    ctx.mock.set_responses([
        tool_call_response("request_user_input_async", {"questions": [{"title": question, "options": ["Alpha", "Beta"]}]}),
        tool_call_response("exec_command", {"cmd": "echo unrelated-question-work"}),
        OpenAIResponse(text="Waiting for input.", hold_seconds=15, release=gates[0]),
        OpenAIResponse(text="Clarification received.", hold_seconds=15, release=gates[1]),
        OpenAIResponse(text="Choice recorded.", hold_seconds=15, release=gates[2]),
    ])
    with ctx.session() as pty:
        try:
            send_prompt(pty, "Ask me to choose an option, then continue unrelated work")
            assert ctx.mock.wait_served(3), "question submission and unrelated command did not finish"
            ctx.paused("question", question)
            question_posts = ctx.tool_events("request_user_input_async", "PostToolUse")
            unrelated_posts = ctx.tool_events("Bash", "PostToolUse")
            assert len(question_posts) == 1 and len(unrelated_posts) == 1, "missing question/tool result hooks"
            session_id, _, _ = ctx.identity()
            for record in [question_posts[0], unrelated_posts[0]]:
                assert_attention(record["response"], session_id, ctx.workspace.name, "question", question)
            call_id = question_posts[0]["request"]["codexEvent"]["toolUseId"]
            outputs = [item for item in ctx.mock.requests[1].get("input", [])
                       if item.get("type") == "function_call_output" and item.get("call_id") == call_id]
            assert len(outputs) == 1 and json.loads(outputs[0]["output"]).get("accepted") is True, "missing async acceptance acknowledgement"

            send_prompt(pty, "Please explain the difference first")
            gates[0].set()
            assert ctx.mock.wait_served(4), "clarification never reached the model"
            ctx.server.wait_for(lambda: len(ctx.prompt_events()) == 2)
            assert ctx.prompt_events()[-1]["request"]["codexEvent"].get("prompt") == "Please explain the difference first"
            ctx.paused("question", question)
            assert_attention(ctx.prompt_events()[-1]["response"], session_id, ctx.workspace.name, "question", question)

            send_prompt(pty, "Alpha")
            gates[1].set()
            assert ctx.mock.wait_served(5), "typed answer never reached the model"
            ctx.server.wait_for(lambda: len(ctx.prompt_events()) == 3)
            assert ctx.prompt_events()[-1]["request"]["codexEvent"].get("prompt") == "Alpha"
            ctx.assert_working(attention=("question",))
            gates[2].set()
            ctx.finish("done", "Choice recorded.", attention=("question",))
            assert ctx.mock.served == 5, f"unexpected model requests: {ctx.mock.served}"
        finally:
            for gate in gates:
                gate.set()
    return "Question survived accepted/unrelated results and clarification; exact typed answer resumed Working, then Done once"


def scenario_question_unanswered(ctx: Ctx) -> str:
    question = "Which unresolved option should I use?"
    ctx.mock.set_responses([
        tool_call_response("request_user_input_async", {"questions": [{"title": question, "options": ["Alpha", "Beta"]}]}),
        text_response("Waiting for your answer."),
    ])
    with ctx.session() as pty:
        send_prompt(pty, "Ask a question and leave it unanswered")
        ctx.finish("question", question)
        assert ctx.mock.served == 2 and len(ctx.prompt_events()) == 1, "question was unexpectedly answered"
    return "unanswered structured Question remained after root completion; no false Done or duplicate Question"


def scenario_question_interrupt(ctx: Ctx) -> str:
    question = "Which option should I cancel?"
    gate = threading.Event()
    ctx.mock.set_responses([
        tool_call_response("request_user_input_async", {"questions": [{"title": question, "options": ["Alpha", "Beta"]}]}),
        OpenAIResponse(text="Should never finish.", hold_seconds=15, release=gate),
    ])
    with ctx.session() as pty:
        try:
            send_prompt(pty, "Ask a question while keeping the turn active")
            assert ctx.mock.wait_served(2), "question submission never completed"
            ctx.paused("question", question)
            pty.send("\x1b")
            ctx.server.wait_for(lambda: ctx.has_event("Interrupt"))
            gate.set()
            ctx.cleared_and_quiet(before=("question",))
        finally:
            gate.set()
    return "Esc cleared the pending structured Question; delayed model output did not re-light the session"


def select_approval_option(ctx: Ctx, pty: PtySession, label: str, shortcut: str) -> None:
    attention = lights(ctx.server.status())
    assert len(attention) == 1 and attention[0].get("status") == "approval", attention
    approval = attention[0]
    assert approval.get("id") and approval.get("conversationId"), approval
    trace: dict[str, Any] = {"label": label, "shortcut": shortcut, "approvalId": approval["id"], "attempts": []}
    ctx.snapshots.setdefault("approval_inputs", []).append(trace)
    started = time.monotonic()
    last_output, stable_since = "", started
    first_state_offset: int | None = None
    last_sent: float | None = None
    while time.monotonic() - started < 5:
        now = time.monotonic()
        output = pty.output
        if output != last_output:
            last_output, stable_since = output, now
        states = list(re.finditer(r"\x1b\]7501;state=([^\x1b\x07]*)(?:\x1b\\|\x07)", output))
        state = states[-1] if states else None
        permission = state is not None and state[1].startswith("blocked:") and ":kind=permission" in state[1]
        trace["terminalState"] = state[1] if state else None
        # Scrollback retains the old option. A later terminal state acknowledges
        # dismissal even when the native tool/Interrupt hook has not arrived yet.
        if (last_sent is not None and state is not None and first_state_offset is not None
                and state.start() > first_state_offset and not permission):
            trace["acknowledgement"] = "terminal"
            return
        current = lights(ctx.server.status())
        pending = any(e.get("id") == approval["id"] and e.get("conversationId") == approval["conversationId"]
                      for e in current)
        if not pending:
            assert not any(e.get("status") == "approval" for e in current), "approval request changed before acknowledgement"
            assert last_sent is not None, "approval request resolved before its option was selected"
            trace["acknowledgement"] = "native"
            return
        frame = output[state.end():] if permission else ""
        option_offset = frame.rfind(label)
        frame_end = frame.rfind("\x1b[?2026l")
        complete = option_offset >= 0 and frame_end > option_offset and frame_end > frame.rfind("\x1b[?2026h")
        # Codex drains typeahead after painting a newly shown modal. Wait for the
        # full frame to settle, then retry only this pending request if necessary.
        # Space attempts beyond Codex's one-second guard for press-only terminals.
        if (complete and now - stable_since >= 0.1 and len(trace["attempts"]) < 4
                and (last_sent is None or now - last_sent >= 1.25)):
            if first_state_offset is None:
                first_state_offset = state.start()
            trace["attempts"].append({"elapsed": round(now - started, 3)})
            pty.send(shortcut)
            last_sent = now
        time.sleep(0.05)
    assert trace["attempts"], f"approval UI never mounted a settled option: {label}"
    raise AssertionError(f"approval input was not acknowledged after {len(trace['attempts'])} attempts; {trace}")


def scenario_permission_denied(ctx: Ctx) -> str:
    ctx.mock.set_responses([
        tool_call_response("exec_command", {"cmd": "touch denied.txt", "sandbox_permissions": "require_escalated",
                                           "justification": "Test declining an escalated command"}),
    ])
    with ctx.session() as pty:
        send_prompt(pty, "Create denied.txt with approval")
        ctx.paused("approval", "touch denied.txt")
        select_approval_option(ctx, pty, "No, and tell Codex what to do differently", "\x1b")
        ctx.cleared_and_quiet(before=("approval",))
        assert not (ctx.workspace / "denied.txt").exists(), "denied command executed"
        assert ctx.mock.served == 1, "denied turn unexpectedly resumed model sampling"
    return "No in the approval UI aborted the turn and cleared Approval; command did not execute and no final light appeared"


def scenario_interrupt_during_tool(ctx: Ctx) -> str:
    ctx.mock.set_responses([
        tool_call_response("exec_command", {
            "cmd": "echo running > tool-started; sleep 3; echo finished > tool-finished", "yield_time_ms": 5000,
        }),
    ])
    with ctx.session() as pty:
        # Reproduce a busy CI terminal reading the prompt and Enter in one batch.
        with pty.buffered_input():
            send_prompt(pty, "Run a command that stays active for a few seconds")
        ctx.server.wait_for(lambda: (ctx.workspace / "tool-started").exists())
        assert len(ctx.tool_events("Bash", "PreToolUse")) == 1, "missing running tool hook"
        assert not ctx.tool_events("Bash", "PostToolUse"), "tool already finished before Esc"
        ctx.assert_working()
        pty.send("\x1b")
        ctx.cleared_and_quiet(duration=3.5)
        assert ctx.mock.served == 1, "interrupted tool resumed model sampling"
    return "Esc during a proven running tool cleared Working; session stayed clear beyond the command's original finish time"


def scenario_approval_exec_command(ctx: Ctx) -> str:
    ctx.mock.set_responses([
        tool_call_response("exec_command", {"cmd": "echo codex-escalated-ok", "sandbox_permissions": "require_escalated",
                                           "justification": "Test escalated approval"}),
        slow_text_response("Escalated command done.", hold_seconds=2),
    ])
    with ctx.session() as pty:
        send_prompt(pty, "Run escalated command")
        ctx.server.wait_for(lambda: any(e.get("status") == "approval" for e in lights(ctx.server.status())))
        session_id, _, _ = ctx.identity()
        state = ctx.server.status()
        attention = lights(state)
        assert len(attention) == 1 and attention[0].get("conversationId") == session_id, state
        assert "echo codex-escalated-ok" in (attention[0].get("detail") or ""), attention
        assert not state.get("working"), "Working remained active while awaiting approval"
        select_approval_option(ctx, pty, "Yes, proceed", "y")
        assert ctx.mock.wait_served(2), "approved command never reached the next model request"
        assert ctx.has_event("PostToolUse"), "approved command never completed"
        state = ctx.server.status()
        assert not lights(state) and len(state.get("working") or []) == 1, f"approval did not resume Working: {state}"
        ctx.finish("done", "Escalated command done.", allow_approval=True)
        assert len([e for e in ctx.server.notifications if e.get("status") == "approval"]) == 1, "duplicate approvals"
    return "native Approval paused Working, matched tool result resumed it, root completion emitted Done once"


def scenario_failed_api_error(ctx: Ctx) -> str:
    ctx.mock.set_responses([error_response(400, "Simulated terminal API failure")])
    with ctx.session() as pty:
        send_prompt(pty, "Trigger a terminal API failure")
        ctx.finish("failed", "Simulated terminal API failure")
        assert ctx.mock.served == 1, f"terminal error unexpectedly retried {ctx.mock.served} times"
    return "root task_complete.error emitted Failed once, without Stop; Working cleared"


def scenario_retry_then_success(ctx: Ctx) -> str:
    ctx.configure(stream_retries=1)
    ctx.mock.set_responses([
        error_response(503, "Transient mock outage"), slow_text_response("Recovered successfully.", hold_seconds=2),
    ])
    with ctx.session() as pty:
        send_prompt(pty, "Retry a transient API failure")
        assert ctx.mock.wait_served(2), "Codex never retried the failed request"
        ctx.assert_working()
        ctx.finish("done", "Recovered successfully.")
        assert ctx.mock.served == 2, f"expected one retry, got {ctx.mock.served} model requests"
    return "failed model attempt stayed Working; one retry recovered to Done without a Failed flash"


def scenario_interrupt_esc(ctx: Ctx) -> str:
    ctx.mock.set_responses([slow_text_response("Should be interrupted", hold_seconds=3)])
    with ctx.session() as pty:
        send_prompt(pty, "Start a slow reply")
        assert ctx.mock.wait_served(1), "model request never started"
        ctx.assert_working()
        pty.send("\x1b")
        ctx.server.wait_for(lambda: ctx.has_event("Interrupt"))
        time.sleep(0.8)
        ctx.identity()
        ctx.assert_clear()
        assert not ctx.server.notifications, "interrupted turn emitted a final notification"
    return "Esc emitted Interrupt; native lights and Working cleared without a completion notification"


def scenario_session_end_exit(ctx: Ctx) -> str:
    ctx.mock.set_responses([text_response("Ready to exit.")])
    with ctx.session() as pty:
        send_prompt(pty, "Finish before exiting")
        ctx.finish("done", "Ready to exit.")
        pty.send("\x15")
        send_prompt(pty, "/exit")
        ctx.exit_code = pty.wait_exit(timeout=10)
        assert ctx.exit_code == 0, f"/exit returned {ctx.exit_code}"
        ctx.server.wait_for(lambda: ctx.has_event("SessionEnd"))
        ctx.identity()
        ctx.assert_clear()
        assert len(ctx.server.notifications) == 1, "exit emitted another notification"
    return "/exit exited 0 and emitted SessionEnd; native final light and Working cleared"


def session_trace(ctx: Ctx, prompt: str) -> tuple[str, str, Path]:
    starts = [r["request"] for r in ctx.prompt_events() if r["request"]["codexEvent"].get("prompt") == prompt]
    assert len(starts) == 1, f"expected one start for {prompt!r}: {starts}"
    request = starts[0]
    event = request["codexEvent"]
    session_id, turn_id = request.get("conversationId"), event.get("turnId")
    assert session_id and turn_id and event.get("transcriptPath"), request
    transcript = Path(event["transcriptPath"])
    assert transcript.is_relative_to(ctx.codex_home), f"foreign transcript: {transcript}"
    metadata = rollout_records(transcript)[0]["payload"]
    assert metadata.get("id") == session_id and metadata.get("cwd") == str(ctx.workspace), metadata
    assert_identity([r for r in ctx.root_events() if r["request"].get("conversationId") == session_id],
                    session_id, turn_id, ctx.workspace.name)
    return session_id, turn_id, transcript


def scenario_concurrent_sessions(ctx: Ctx, *, complete_both: bool = False) -> str:
    prompts = {"a": "Run isolated session A", "b": "Run isolated session B"}
    replies = {"a": "Session A finished.", "b": "Session B finished."}
    gates = {name: threading.Event() for name in prompts}
    envs = {
        "a": dict(ctx.env, ITERM_SESSION_ID="w0t0p0:CODEX-E2E-A", TMUX_PANE="%81"),
        "b": dict(ctx.env, __CFBundleIdentifier="com.googlecode.iterm2", ITERM_SESSION_ID="w0t0p0:CODEX-E2E-B", TMUX_PANE="%82"),
    }
    focus = {name: {"bundleId": env["__CFBundleIdentifier"], "itermSessionId": env["ITERM_SESSION_ID"],
                    "tmuxPane": env["TMUX_PANE"]} for name, env in envs.items()}
    ctx.mock.set_responses([OpenAIResponse(text=replies[name], hold_seconds=15, release=gates[name],
                                         prompt_contains=prompts[name]) for name in prompts])
    with ctx.session(env=envs["a"], label="a") as a, ctx.session(env=envs["b"], label="b") as b:
        try:
            send_prompt(a, prompts["a"])
            assert ctx.mock.wait_served(1), "session A never reached the model"
            send_prompt(b, prompts["b"])
            assert ctx.mock.wait_served(2), "session B never reached the model"
            a_id, a_turn, _ = session_trace(ctx, prompts["a"])
            b_id, b_turn, _ = session_trace(ctx, prompts["b"])
            assert a_id != b_id, "two terminals shared a session ID"
            state = ctx.server.status()
            assert_multi_session_state(state, ctx.workspace.name, working={a_id: focus["a"], b_id: focus["b"]}, active={})
            assert not ctx.server.notifications, "a concurrent session completed early"
            ctx.snapshots["both_working"] = state

            gates["b"].set()
            ctx.server.wait_for(lambda: any(e.get("conversationId") == b_id and e.get("status") == "done"
                                           for e in lights(ctx.server.status())))
            b_light = ("done", replies["b"], focus["b"])
            state = ctx.server.status()
            assert_multi_session_state(state, ctx.workspace.name, working={a_id: focus["a"]}, active={b_id: b_light})
            assert [e.get("conversationId") for e in ctx.server.notifications] == [b_id], ctx.server.notifications
            ctx.snapshots["b_done_a_working"] = state

            if complete_both:
                gates["a"].set()
                ctx.server.wait_for(lambda: len(lights(ctx.server.status())) == 2)
                state = ctx.server.status()
                assert_multi_session_state(state, ctx.workspace.name, working={},
                                           active={a_id: ("done", replies["a"], focus["a"]), b_id: b_light})
                assert [e.get("conversationId") for e in ctx.server.notifications] == [b_id, a_id], ctx.server.notifications
                assert all(e.get("status") == "done" for e in ctx.server.notifications), ctx.server.notifications
                ctx.snapshots["both_done"] = state
            else:
                a.send("\x1b")
                ctx.server.wait_for(lambda: any(codex_event_name(r["request"]) == "Interrupt"
                                               and r["request"].get("conversationId") == a_id for r in ctx.server.events))
                gates["a"].set()
                deadline = time.monotonic() + 1.5
                while time.monotonic() < deadline:
                    state = ctx.server.status()
                    assert_multi_session_state(state, ctx.workspace.name, working={}, active={b_id: b_light})
                    assert [e.get("conversationId") for e in ctx.server.notifications] == [b_id], ctx.server.notifications
                    time.sleep(0.05)
                ctx.snapshots["a_interrupted_b_preserved"] = state

            assert all(r["request"].get("conversationId") in {a_id, b_id} for r in ctx.root_events()), "foreign session IPC"
            for session_id, turn_id, name in ((a_id, a_turn, "a"), (b_id, b_turn, "b")):
                events = [r for r in ctx.root_events() if r["request"].get("conversationId") == session_id]
                assert_identity(events, session_id, turn_id, ctx.workspace.name)
                assert all(r["request"].get("focus") == focus[name] for r in events), f"focus crossed into session {name}"
            assert ctx.mock.served == 2, f"unexpected model requests: {ctx.mock.served}"
            ctx.verified_state = state
        finally:
            for gate in gates.values():
                gate.set()
    return ("two sessions completed independently, B before A, with distinct IDs and focus"
            if complete_both else "cancelling A preserved B's Done; distinct IDs, turns, and focus stayed isolated")


def scenario_concurrent_sessions_complete(ctx: Ctx) -> str:
    return scenario_concurrent_sessions(ctx, complete_both=True)


def json_tool_outputs(request: dict[str, Any]) -> list[dict[str, Any]]:
    outputs = []
    for item in request.get("input", []):
        if item.get("type") != "function_call_output" or not isinstance(item.get("output"), str):
            continue
        try:
            parsed = json.loads(item["output"])
        except json.JSONDecodeError:
            continue
        if isinstance(parsed, dict):
            outputs.append(parsed)
    return outputs


def scenario_subagent_no_early_done(ctx: Ctx) -> str:
    parent_prompt, child_prompt = "Run the parent subagent test", "E2E_CHILD_TASK: finish the child task"
    child_reply, parent_reply = "Child task finished.", "Parent task finished."
    child_gate, wait_gate, final_gate = threading.Event(), threading.Event(), threading.Event()
    spawn = tool_call_response("spawn_agent", {"message": child_prompt, "fork_context": False}, namespace="multi_agent_v1")
    spawn.prompt_contains = parent_prompt
    wait = tool_call_response("wait_agent", {"targets": [], "timeout_ms": 10000}, namespace="multi_agent_v1")
    wait.prompt_contains, wait.release, wait.hold_seconds = parent_prompt, wait_gate, 15
    ctx.mock.set_responses([
        spawn,
        OpenAIResponse(text=child_reply, hold_seconds=15, release=child_gate, prompt_contains=child_prompt),
        wait,
        OpenAIResponse(text=parent_reply, hold_seconds=15, release=final_gate, prompt_contains=parent_prompt),
    ])
    with ctx.session() as pty:
        try:
            send_prompt(pty, parent_prompt)
            assert ctx.mock.wait_served(3), "parent and child did not reach the mock API"
            parent_requests = [r for r in ctx.mock.requests if parent_prompt in request_user_text(r)]
            child_requests = [r for r in ctx.mock.requests if child_prompt in request_user_text(r)]
            assert len(parent_requests) == 2 and len(child_requests) == 1, "parent/child mock routing was not isolated"
            spawned = [output for output in json_tool_outputs(parent_requests[1]) if output.get("agent_id")]
            assert len(spawned) == 1, f"missing real spawn result: {json_tool_outputs(parent_requests[1])}"
            child_id = spawned[0]["agent_id"]
            children = [path for path in ctx.codex_home.glob("sessions/**/*.jsonl")
                        if rollout_records(path) and rollout_records(path)[0].get("payload", {}).get("id") == child_id]
            assert len(children) == 1, "spawned child has no unique local rollout"
            child_metadata = rollout_records(children[0])[0]["payload"]
            assert isinstance(child_metadata.get("source"), dict) or child_metadata.get("source") == "subagent", child_metadata
            ctx.ignored_transcripts.add(children[0])
            parent_id, _, _ = ctx.identity()
            assert child_id != parent_id, "child reused the parent's identity"
            assert child_metadata.get("parent_thread_id") == parent_id, "child rollout belongs to another parent"
            ctx.assert_working()
            ctx.snapshots["child_running_parent_working"] = ctx.server.status()
            wait.tool_call[1]["targets"] = [child_id]
            wait_gate.set()
            child_gate.set()
            assert ctx.mock.wait_served(4), "parent never resumed after waiting for the child"
            parent_requests = [r for r in ctx.mock.requests if parent_prompt in request_user_text(r)]
            assert len(parent_requests) == 3, f"unexpected parent model requests: {len(parent_requests)}"
            results = json_tool_outputs(parent_requests[-1])
            assert any(output.get("status", {}).get(child_id, {}).get("completed") == child_reply
                       and output.get("timed_out") is False for output in results), f"wait did not observe child completion: {results}"
            child_outcomes = [r["payload"] for r in rollout_records(children[0])
                              if r.get("type") == "event_msg" and r.get("payload", {}).get("type") == "task_complete"]
            assert child_outcomes and not child_outcomes[-1].get("error"), child_outcomes
            ctx.assert_working()
            ctx.snapshots["child_done_parent_still_working"] = ctx.server.status()
            final_gate.set()
            ctx.finish("done", parent_reply)
            assert ctx.mock.served == 4, f"unexpected model requests: {ctx.mock.served}"
        finally:
            for gate in (child_gate, wait_gate, final_gate):
                gate.set()
    return "real child completed and wait_agent observed it; parent stayed Working until its own single Done"


def scenario_focus_env_forwarded(ctx: Ctx) -> str:
    ctx.env.update(__CFBundleIdentifier="com.googlecode.iterm2", TERM_PROGRAM="Apple_Terminal",
                   ITERM_SESSION_ID="w0t0p0:CODEX-FOCUS", TMUX_PANE="%91")
    scenario_approval_exec_command(ctx)
    expected = {"bundleId": "com.googlecode.iterm2", "itermSessionId": "w0t0p0:CODEX-FOCUS", "tmuxPane": "%91"}
    assert_focus(ctx.server.events, ctx.server.notifications, ctx.verified_state, expected)
    ctx.snapshots["completed_with_focus"] = ctx.verified_state
    return "explicit bundle ID won over TERM_PROGRAM; tab and tmux focus survived hooks, Approval, Working, and Done"


def scenario_focus_term_program_fallback(ctx: Ctx) -> str:
    ctx.env.pop("__CFBundleIdentifier", None)
    ctx.env.update(TERM_PROGRAM="iTerm.app", ITERM_SESSION_ID="w0t0p0:CODEX-FALLBACK", TMUX_PANE="%92")
    scenario_done(ctx)
    expected = {"bundleId": "com.googlecode.iterm2", "itermSessionId": "w0t0p0:CODEX-FALLBACK", "tmuxPane": "%92"}
    assert_focus(ctx.server.events, ctx.server.notifications, ctx.verified_state, expected)
    ctx.snapshots["completed_with_fallback_focus"] = ctx.verified_state
    return "TERM_PROGRAM supplied the bundle ID; tab and tmux focus survived every hook and final app state"


def scenario_hook_fail_open(ctx: Ctx) -> str:
    metadata = {"type": "session_meta", "payload": {"id": "fail-open-control", "source": "cli", "cwd": str(ctx.workspace)}}
    transcript = ctx.codex_home / "control.jsonl"
    transcript.write_text(json.dumps(metadata) + "\n")
    payload = {"hook_event_name": "UserPromptSubmit", "session_id": "fail-open-control", "turn_id": "control-turn",
               "transcript_path": str(transcript), "cwd": str(ctx.workspace), "prompt": "Fail-open control"}
    encoded = json.dumps(payload)
    control = subprocess.run([str(ctx.cli_path), "hook", "codex"], input=encoded, env=ctx.env,
                             capture_output=True, text=True, timeout=3)
    assert control.returncode == 0 and control.stdout.strip() == "{}", control
    assert len(ctx.server.events) == 1 and ctx.server.events[0]["request"].get("action") == "working_start", "valid control never sent IPC"
    assert len(ctx.server.status().get("working") or []) == 1, "control never activated native Working"
    ctx.snapshots["control_metadata"] = metadata
    ctx.snapshots["control_payload"] = payload
    ctx.snapshots["control_working"] = ctx.server.status()
    cleared = subprocess.run([str(ctx.cli_path), "clear", "--conversation-id", "fail-open-control"], env=ctx.env,
                             capture_output=True, text=True, timeout=3)
    assert cleared.returncode == 0, cleared.stderr
    assert ctx.server.events[-1]["request"].get("conversationId") == "fail-open-control", "control clear was not scoped"
    ctx.assert_clear()
    baseline = len(ctx.server.events)
    missing_env = dict(ctx.env, AGENT_STATUS_SOCKET=str(ctx.work_dir / "absent" / "ipc.sock"))
    for data, label in ((encoded, "valid"), ("not JSON", "malformed"), ("", "empty")):
        started = time.monotonic()
        proc = subprocess.run([str(ctx.cli_path), "hook", "codex"], input=data, env=missing_env,
                              capture_output=True, text=True, timeout=3)
        assert_fail_open(proc, time.monotonic() - started)
        ctx.snapshots[f"fail_open_{label}"] = {"exit_code": proc.returncode, "stdout": proc.stdout}
    # Forward the real hook command and record its result, so the live no-app check cannot
    # pass merely because Codex skipped loading or trusting its hook definitions.
    hook_log = ctx.work_dir / "live-hooks.jsonl"
    probe = ctx.work_dir / "agent-status-probe"
    probe.write_text("#!" + sys.executable + "\n" + '''import fcntl, json, os, subprocess, sys, time
raw = sys.stdin.buffer.read()
started = time.monotonic()
result = subprocess.run([os.environ["AGENT_STATUS_E2E_REAL_CLI"], *sys.argv[1:]], input=raw,
                        capture_output=True, timeout=3)
record = {"event": json.loads(raw).get("hook_event_name"), "exit_code": result.returncode,
          "stdout": result.stdout.decode(), "stderr": result.stderr.decode(),
          "elapsed": time.monotonic() - started}
with open(os.environ["AGENT_STATUS_E2E_HOOK_LOG"], "a") as log:
    fcntl.flock(log, fcntl.LOCK_EX)
    log.write(json.dumps(record) + "\\n")
sys.stdout.buffer.write(result.stdout)
sys.stderr.buffer.write(result.stderr)
sys.exit(result.returncode)
''')
    probe.chmod(0o700)
    installed = subprocess.run([sys.executable, str(REPO_ROOT / "hooks/install-codex-hooks.py"), str(probe)],
                               env=ctx.env, capture_output=True, text=True, timeout=15)
    assert installed.returncode == 0, f"failed to install forwarding hook probe: {installed.stderr}"
    missing_env.update(AGENT_STATUS_E2E_REAL_CLI=str(ctx.cli_path), AGENT_STATUS_E2E_HOOK_LOG=str(hook_log))
    ctx.env = missing_env
    ctx.mock.set_responses([text_response("Fail-open session finished.")])
    with ctx.session() as pty:
        send_prompt(pty, "Run a turn with the status app unavailable")
        assert ctx.mock.wait_served(1), "Codex never reached the mock model with hooks disconnected"
        def completed() -> bool:
            return any(record.get("type") == "event_msg" and record.get("payload", {}).get("type") == "task_complete"
                       and record["payload"].get("last_agent_message") == "Fail-open session finished."
                       and not record["payload"].get("error")
                       for path in ctx.codex_home.glob("sessions/**/*.jsonl") for record in rollout_records(path))
        ctx.server.wait_for(completed)
        pty.send("\x15")
        send_prompt(pty, "/exit")
        ctx.exit_code = pty.wait_exit(timeout=10)
        assert ctx.exit_code == 0, f"Codex failed with a missing status socket: {ctx.exit_code}"
        assert len(ctx.server.events) == baseline, "disconnected hooks sent IPC to a different socket"
        assert ctx.mock.served == 1, "fail-open turn unexpectedly retried"
        ctx.assert_clear()
        assert not ctx.server.notifications, "fail-open test emitted an attention notification"
        observed_hooks = [json.loads(line) for line in hook_log.read_text().splitlines()]
        assert {"UserPromptSubmit", "Stop", "SessionEnd"} <= {r.get("event") for r in observed_hooks}, "live hooks did not run"
        for result in observed_hooks:
            assert_fail_open(subprocess.CompletedProcess("hook", result["exit_code"], result["stdout"], result["stderr"]),
                             result["elapsed"])
        ctx.snapshots["live_hook_results"] = observed_hooks
    return "valid control sent IPC; absent app returned {} / exit 0 for valid, malformed, and empty input; real Codex finished and exited"


SCENARIOS: list[tuple[str, Callable[[Ctx], str]]] = [
    ("non_interactive_ignored", scenario_non_interactive_ignored),
    ("done", scenario_done),
    ("question_text", scenario_question_text),
    ("question_tool", scenario_question_tool),
    ("question_unanswered", scenario_question_unanswered),
    ("question_interrupt", scenario_question_interrupt),
    ("approval_exec_command", scenario_approval_exec_command),
    ("permission_denied", scenario_permission_denied),
    ("failed_api_error", scenario_failed_api_error),
    ("retry_then_success", scenario_retry_then_success),
    ("interrupt_esc", scenario_interrupt_esc),
    ("interrupt_during_tool", scenario_interrupt_during_tool),
    ("session_end_exit", scenario_session_end_exit),
    ("subagent_no_early_done", scenario_subagent_no_early_done),
    ("concurrent_sessions", scenario_concurrent_sessions),
    ("concurrent_sessions_complete", scenario_concurrent_sessions_complete),
    ("focus_env_forwarded", scenario_focus_env_forwarded),
    ("focus_term_program_fallback", scenario_focus_term_program_fallback),
    ("hook_fail_open", scenario_hook_fail_open),
]


def write_artifacts(ctx: Ctx, directory: Path) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "terminal.log").write_text(ctx.stdout, encoding="utf-8")
    (directory / "server.log").write_text(ctx.server.output, encoding="utf-8")
    (directory / "mock-requests.json").write_text(json.dumps(ctx.mock.requests, indent=2), encoding="utf-8")
    (directory / "verified-state.json").write_text(json.dumps(ctx.verified_state, indent=2), encoding="utf-8")
    (directory / "verified-snapshots.json").write_text(json.dumps(ctx.snapshots, indent=2), encoding="utf-8")
    for name, output in ctx.terminal_outputs.items():
        (directory / f"terminal-{name}.log").write_text(output, encoding="utf-8")
    if ctx.server.log_path.exists():
        shutil.copyfile(ctx.server.log_path, directory / "state.jsonl")
    for transcript in ctx.codex_home.glob("sessions/**/*.jsonl"):
        destination = directory / "rollouts" / transcript.relative_to(ctx.codex_home / "sessions")
        destination.parent.mkdir(parents=True, exist_ok=True)
        shutil.copyfile(transcript, destination)


def run_scenario(codex_bin: str, cli_path: Path, server_binary: Path, name: str,
                 fn: Callable[[Ctx], str], artifacts_dir: str | None) -> ScenarioResult:
    started = time.monotonic()
    with tempfile.TemporaryDirectory(dir="/tmp", prefix="as-cx-") as temporary:
        work_dir = Path(temporary).resolve()
        ctx = Ctx(work_dir, codex_bin, cli_path, NativeStatusServer(server_binary, work_dir), MockOpenAIServer(MODEL))
        passed = False
        try:
            with ctx.server, ctx.mock:
                ctx.setup()
                message = fn(ctx)
                if ctx.captured_records is None:
                    ctx.capture()
                passed = True
        except Exception as exc:
            message = f"{type(exc).__name__}: {exc}"
            ctx.exit_code = ctx.exit_code or -1
            ctx.stderr += traceback.format_exc()
            if isinstance(exc, subprocess.TimeoutExpired):
                for value, attribute in ((exc.stdout, "stdout"), (exc.stderr, "stderr")):
                    if value:
                        text = value.decode(errors="replace") if isinstance(value, bytes) else value
                        setattr(ctx, attribute, getattr(ctx, attribute) + text)
        records = ctx.captured_records if ctx.captured_records is not None else ctx.server.records
        if artifacts_dir:
            try:
                write_artifacts(ctx, Path(artifacts_dir) / name)
            except OSError as exc:
                passed = False
                ctx.exit_code = -1
                message += f"; writing artifacts failed: {exc}"
        return ScenarioResult(name, passed, time.monotonic() - started, message,
                              [r for r in records if r["type"] == "request"], ctx.exit_code,
                              ctx.stdout, ctx.stderr + ctx.server.output)


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests through the real Codex app state.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--codex-bin", default="codex", help="Codex binary name or path")
    parser.add_argument("--status-server", default=str(STATUS_SERVER), help="Native helper built by make e2e-server")
    default_artifacts = REPO_ROOT / ".build-swiftc" / "e2e" / "artifacts" / time.strftime("%Y%m%d-%H%M%S")
    parser.add_argument("--artifacts-dir", default=str(default_artifacts),
                        help="Directory for terminal, rollout, IPC, and state artifacts (default: timestamped build directory)")
    parser.add_argument("--only", action="append", help="Run only the named scenario (repeatable)")
    args = parser.parse_args()
    version = "unknown"
    results: list[ScenarioResult] = []
    try:
        selected = [(n, f) for n, f in SCENARIOS if not args.only or n in args.only]
        if args.only and len(selected) != len(set(args.only)):
            raise ValueError(f"unknown scenario in --only; known: {[n for n, _ in SCENARIOS]}")
        codex_bin = shutil.which(args.codex_bin)
        if codex_bin is None:
            raise FileNotFoundError(f"Codex CLI not found: {args.codex_bin}")
        version = detect_version([codex_bin, "--version"])
        if not re.fullmatch(r"codex-cli \d+\.\d+\.\d+", version):
            raise RuntimeError(f"Codex CLI is not usable: {version}")
        cli_path = resolve_cli(args.cli)
        server_binary = Path(args.status_server).expanduser().resolve()
        if not server_binary.is_file() or not os.access(server_binary, os.X_OK):
            raise FileNotFoundError(f"native status helper missing at {server_binary}; run make e2e-server")
        print(f"Running Codex E2E (codex={version} at {codex_bin}, cli={cli_path}, server={server_binary})", flush=True)
        for name, fn in selected:
            print(f"  -> {name} ...", end=" ", flush=True)
            result = run_scenario(codex_bin, cli_path, server_binary, name, fn, args.artifacts_dir)
            results.append(result)
            print(f"{'PASS' if result.passed else 'FAIL'} ({result.duration_s:.1f}s) - {result.message}", flush=True)
    except Exception as exc:
        results.append(ScenarioResult("preflight", False, 0, f"{type(exc).__name__}: {exc}", [], exit_code=-1))
    emit_summary_and_artifacts(agent="codex", title="OpenAI Codex CLI", version=version,
                               results=results, artifacts_dir=args.artifacts_dir)
    print(f"Artifacts: {args.artifacts_dir}", flush=True)
    return 0 if results and all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
