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
import time
import traceback
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from common import REPO_ROOT, PtySession, ScenarioResult, clean_env, detect_version, emit_summary_and_artifacts, resolve_cli
from mock_openai import MockOpenAIServer, OpenAIResponse, error_response, slow_text_response, text_response, tool_call_response
from native_status import NativeStatusServer

MODEL = "gpt-5-mini"
STATUS_SERVER = REPO_ROOT / ".build-swiftc" / "e2e" / "agent-status-e2e-server"
FINAL_STATUSES = {"done", "question", "failed"}


def codex_event_name(request: dict[str, Any]) -> str:
    return str((request.get("codexEvent") or {}).get("name") or "")


def lights(state: dict[str, Any]) -> list[dict[str, Any]]:
    return [event for events in state.get("active", {}).values() for event in events]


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
    session_id: str, project: str, status: str, detail: str,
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
    assert len(finals) == 1, f"early/duplicate/wrong completion notifications: {finals}"
    assert finals[0].get("status") == status and finals[0].get("conversationId") == session_id, finals


def assert_headless(proc: subprocess.CompletedProcess, served: int, events: list[dict[str, Any]]) -> None:
    assert proc.returncode == 0, f"codex exec exited {proc.returncode}: {proc.stderr}"
    assert "Headless Codex reply." in proc.stdout, f"codex exec did not return the mock reply: {proc.stdout}"
    assert served == 1, f"expected one headless model request, got {served}"
    assert not events, f"codex exec emitted hook IPC: {events}"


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
        (self.codex_home / "config.toml").write_text(
            f'model = "{MODEL}"\nmodel_provider = "mock"\napprovals_reviewer = "user"\n'
            f'[model_providers.mock]\nname = "Mock"\nbase_url = "{self.mock.base_url}"\n'
            f'env_key = "OPENAI_API_KEY"\nwire_api = "responses"\nrequest_max_retries = 0\n'
            f'stream_max_retries = {stream_retries}\n', encoding="utf-8",
        )

    @contextlib.contextmanager
    def session(self) -> Iterator[PtySession]:
        with PtySession(
            [self.codex_bin, "--no-daemon", "--no-alt-screen", "--dangerously-bypass-hook-trust",
             "-a", "on-request", "-s", "workspace-write", "-m", MODEL],
            cwd=self.workspace, env=self.env,
        ) as pty:
            try:
                if not pty.wait_for_output("›", timeout=15):
                    raise TimeoutError("Codex TUI never mounted its input prompt")
                yield pty
            finally:
                self.stdout = pty.output
                self.capture()

    def capture(self) -> None:
        self.captured_records = self.server.records
        with contextlib.suppress(OSError, RuntimeError):
            self.verified_state = self.server.status()

    def has_event(self, name: str) -> bool:
        return any(codex_event_name(record["request"]) == name for record in self.server.events)

    def identity(self) -> tuple[str, str, Path]:
        starts = [r for r in self.server.events if codex_event_name(r["request"]) == "UserPromptSubmit"]
        assert len(starts) == 1, f"expected one user turn, got {starts}"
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
        assert_identity(self.server.events, session_id, turn_id, self.workspace.name)
        return session_id, turn_id, transcript

    def assert_working(self) -> None:
        self.server.wait_for(lambda: bool(self.server.status().get("working")))
        session_id, _, _ = self.identity()
        state = self.server.status()
        assert not lights(state), f"premature attention light: {lights(state)}"
        working = state.get("working") or []
        assert len(working) == 1 and working[0].get("id") == session_id, f"wrong Working session: {working}"
        assert not self.server.notifications, f"premature notification: {self.server.notifications}"

    def finish(self, status: str, detail: str, *, allow_approval: bool = False) -> None:
        self.server.wait_for(lambda: any(e.get("status") == status for e in lights(self.server.status())), timeout=20)
        # Both Stop and the transcript watcher can arrive; count notifications after they settle.
        time.sleep(0.4)
        session_id, turn_id, transcript = self.identity()
        state = self.server.status()
        assert_final(state, self.server.notifications, session_id, self.workspace.name, status, detail)
        if not allow_approval:
            assert not any(e.get("status") == "approval" for e in self.server.notifications), "unexpected Approval flash"
        records = [json.loads(line) for line in transcript.read_bytes().splitlines(keepends=True) if line.endswith(b"\n")]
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


def send_prompt(pty: PtySession, text: str) -> None:
    pty.send(text)
    time.sleep(0.15)
    pty.send("\r")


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
        assert pty.wait_for_output("Yes", timeout=5), "approval UI never mounted"
        pty.send("\r")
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
        send_prompt(pty, "\x15/exit")
        ctx.exit_code = pty.wait_exit(timeout=10)
        assert ctx.exit_code == 0, f"/exit returned {ctx.exit_code}"
        ctx.server.wait_for(lambda: ctx.has_event("SessionEnd"))
        ctx.identity()
        ctx.assert_clear()
        assert len(ctx.server.notifications) == 1, "exit emitted another notification"
    return "/exit exited 0 and emitted SessionEnd; native final light and Working cleared"


SCENARIOS: list[tuple[str, Callable[[Ctx], str]]] = [
    ("non_interactive_ignored", scenario_non_interactive_ignored),
    ("done", scenario_done),
    ("question_text", scenario_question_text),
    ("approval_exec_command", scenario_approval_exec_command),
    ("failed_api_error", scenario_failed_api_error),
    ("retry_then_success", scenario_retry_then_success),
    ("interrupt_esc", scenario_interrupt_esc),
    ("session_end_exit", scenario_session_end_exit),
]


def write_artifacts(ctx: Ctx, directory: Path) -> None:
    directory.mkdir(parents=True, exist_ok=True)
    (directory / "terminal.log").write_text(ctx.stdout, encoding="utf-8")
    (directory / "server.log").write_text(ctx.server.output, encoding="utf-8")
    (directory / "mock-requests.json").write_text(json.dumps(ctx.mock.requests, indent=2), encoding="utf-8")
    (directory / "verified-state.json").write_text(json.dumps(ctx.verified_state, indent=2), encoding="utf-8")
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
