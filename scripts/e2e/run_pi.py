#!/usr/bin/env python3
"""Live E2E test suite for Pi Coding Agent using a local mock OpenAI server and IPC socket recorder.

Zero API keys required. Runs the real `pi` binary + real `hooks/pi/agent-status.ts` + real `agent-status` CLI.
Every interactive scenario gets its own fresh `pi` PTY session, so one broken scenario cannot cascade.
"""

import argparse
import contextlib
import json
import re
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Iterator

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from common import (  # noqa: E402
    REPO_ROOT,
    PtySession,
    ScenarioResult,
    assert_working_then_final,
    clean_env,
    detect_version,
    emit_summary_and_artifacts,
    reqs,
    resolve_cli,
)
from mock_openai import (  # noqa: E402
    MockOpenAIServer,
    error_response,
    slow_text_response,
    text_response,
    tool_call_response,
)
from socket_recorder import SocketRecorder  # noqa: E402

PI_ARGS = ["pi", "--provider", "mock", "--model", "mock-model"]
READY_MARKER = "mock-model"  # shown in Pi's footer once the TUI (and its extensions) are mounted
MIN_PI_MAJOR = 1  # `agent_settled` is absent in 0.73.1 (the deprecated @mariozechner package); 1.x has it

# Deterministic click-to-focus environment, so assertions never depend on the terminal running the suite.
FOCUS_ENV = {
    "__CFBundleIdentifier": "com.mitchellh.ghostty",
    "ITERM_SESSION_ID": "w0t0p0:E2E-ITERM-SESSION",
    "TMUX_PANE": "%42",
}
EXPECTED_FOCUS = {"bundleId": "com.mitchellh.ghostty", "itermSessionId": "w0t0p0:E2E-ITERM-SESSION", "tmuxPane": "%42"}


@dataclass
class Outcome:
    ok: bool
    message: str
    stdout: str = ""


@dataclass
class Ctx:
    workspace_dir: Path
    work_dir: Path
    env: dict[str, str]
    recorder: SocketRecorder
    mock: MockOpenAIServer
    cli_path: Path
    project: str = field(init=False)

    def __post_init__(self) -> None:
        self.project = self.workspace_dir.name

    @contextlib.contextmanager
    def session(self, env: dict[str, str] | None = None) -> Iterator[PtySession]:
        """A fresh interactive `pi` TUI, returned only once its footer is mounted and the screen is stable."""
        with PtySession(PI_ARGS, cwd=self.workspace_dir, env=env or self.env) as pty:
            if not wait_until_ready(pty):
                tail = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", pty.output)[-400:]
                raise RuntimeError(f"pi TUI never became ready within 20s; screen tail: {tail!r}")
            time.sleep(0.3)
            yield pty
        time.sleep(0.6)  # let the exit-time clear from the killed session land before the next scenario resets


# ----------------------------------------------------------------------------------------------------------------------
# Setup
# ----------------------------------------------------------------------------------------------------------------------


def setup_pi_agent_dir(agent_dir: Path, mock_url: str) -> None:
    ext_dir = agent_dir / "extensions"
    ext_dir.mkdir(parents=True, exist_ok=True)
    shutil.copy(REPO_ROOT / "hooks" / "pi" / "agent-status.ts", ext_dir / "agent-status.ts")
    (agent_dir / "models.json").write_text(
        json.dumps(
            {
                "providers": {
                    "mock": {
                        "baseUrl": mock_url,
                        "api": "openai-completions",
                        "apiKey": "mock-e2e-key",
                        "models": [{"id": "mock-model"}],
                    }
                }
            }
        ),
        encoding="utf-8",
    )
    (agent_dir / "settings.json").write_text(
        json.dumps({"defaultProvider": "mock", "defaultModel": "mock-model"}),
        encoding="utf-8",
    )


# ----------------------------------------------------------------------------------------------------------------------
# Helpers
# ----------------------------------------------------------------------------------------------------------------------


def has_status(events: list[dict[str, Any]], status: str) -> bool:
    return any(e["request"].get("action") == "set" and e["request"].get("status") == status for e in events)


def has_action(events: list[dict[str, Any]], action: str) -> bool:
    return any(e["request"].get("action") == action for e in events)


def brief(items: list[dict[str, Any]]) -> list[tuple[Any, Any]]:
    return [(r.get("action"), r.get("status")) for r in items]


def set_events(items: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [r for r in items if r.get("action") == "set"]


def wait_until_ready(pty: PtySession, timeout: float = 20.0) -> bool:
    """Ready = the footer marker is on screen and the TUI has stopped redrawing for 0.6s."""
    deadline = time.monotonic() + timeout
    last_len, stable_since = -1, time.monotonic()
    while time.monotonic() < deadline:
        out = pty.output
        if len(out) != last_len:
            last_len, stable_since = len(out), time.monotonic()
        elif READY_MARKER in out and time.monotonic() - stable_since >= 0.6:
            return True
        time.sleep(0.05)
    return False


def send_prompt(pty: PtySession, text: str) -> None:
    pty.send(text)
    time.sleep(0.15)
    pty.send("\r")


def final_check(ctx: Ctx, status: str, detail: str | None, pty: PtySession) -> Outcome:
    """Standard Working -> final set(status) check with project and conversation consistency."""
    ok, msg = assert_working_then_final(
        ctx.recorder.events, "pi", status, detail, project=ctx.project, same_conversation=True
    )
    return Outcome(ok, msg, pty.output)


def cleared_and_quiet(ctx: Ctx) -> Outcome | None:
    """After an interrupt-style scenario: the last event must be `clear` after a settle period (a late settle would
    re-light the session) and no Done/Question/Failed light may have appeared. Returns an Outcome on failure."""
    time.sleep(1.5)
    items = reqs(ctx.recorder.events)
    if not items or items[-1].get("action") != "clear":
        return Outcome(False, f"expected final clear after settling; got {brief(items)}")
    bad = [r.get("status") for r in set_events(items) if r.get("status") in ("done", "question", "failed")]
    if bad:
        return Outcome(False, f"unexpected lights during interrupt: {bad}; events={brief(items)}")
    return None


# ----------------------------------------------------------------------------------------------------------------------
# Scenarios
# ----------------------------------------------------------------------------------------------------------------------


def scenario_non_interactive_ignored(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Headless Pi reply.")])
    proc = subprocess.run(
        [*PI_ARGS, "-p", "Say headless"],
        cwd=str(ctx.workspace_dir),
        env=ctx.env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    time.sleep(0.5)
    items = reqs(ctx.recorder.events)
    if items:
        return Outcome(False, f"expected 0 events for pi -p, got {brief(items)}", proc.stdout + proc.stderr)
    return Outcome(True, "pi -p ignored (0 IPC events)", proc.stdout + proc.stderr)


def scenario_cli_missing_fail_open(ctx: Ctx) -> Outcome:
    """A missing agent-status CLI must never disturb Pi: the turn still completes and nothing is reported."""
    env = dict(ctx.env, AGENT_STATUS_CLI=str(ctx.work_dir / "no-such-dir" / "agent-status"))
    ctx.mock.set_responses([text_response("Pi still works without the CLI.")])
    with ctx.session(env) as pty:
        send_prompt(pty, "Say hello")
        shown = pty.wait_for_output("Pi still works without the CLI.", timeout=15.0)
        time.sleep(0.5)
        items = reqs(ctx.recorder.events)
        ok = shown and not items
        msg = (
            "CLI missing: reply still rendered, no IPC events, no crash"
            if ok
            else f"reply_shown={shown} events={brief(items)}"
        )
        return Outcome(ok, msg, pty.output)


def scenario_done(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("All Pi checks passed.")])
    with ctx.session() as pty:
        send_prompt(pty, "Run a quick check")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=12.0)
        return final_check(ctx, "done", "All Pi checks passed.", pty)


def scenario_question_text(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Should I deploy this now?")])
    with ctx.session() as pty:
        send_prompt(pty, "Ask me a question")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=12.0)
        return final_check(ctx, "question", "Should I deploy this now?", pty)


def scenario_retry_then_done(ctx: Ctx) -> Outcome:
    """A transient 503 must not surface as Failed: only the settled outcome counts."""
    ctx.mock.set_responses([error_response(503, "Service temporarily unavailable"), text_response("Recovered after retry.")])
    with ctx.session() as pty:
        send_prompt(pty, "Trigger a transient error")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done") or has_status(ev, "failed"), timeout=25.0)
        out = final_check(ctx, "done", "Recovered after retry.", pty)
        if out.ok and has_status(ctx.recorder.events, "failed"):
            return Outcome(False, "transient error surfaced as failed before the retry succeeded", pty.output)
        if out.ok and ctx.mock.served != 2:
            return Outcome(False, f"expected 2 model requests (503 + retry), got {ctx.mock.served}", pty.output)
        return out


def scenario_tool_turn_done(ctx: Ctx) -> Outcome:
    """Several tool calls before the final text: Working throughout, exactly one set(done) at the very end."""
    ctx.mock.set_responses(
        [
            tool_call_response("bash", {"command": "echo e2e-tool-one"}),
            tool_call_response("bash", {"command": "echo e2e-tool-two"}),
            text_response("Tool run finished."),
        ]
    )
    with ctx.session() as pty:
        send_prompt(pty, "Run tools")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        time.sleep(1.0)  # a premature settle between tool calls would show up as an extra set()
        out = final_check(ctx, "done", "Tool run finished.", pty)
        items = reqs(ctx.recorder.events)
        if out.ok and (len(set_events(items)) != 1 or ctx.mock.served != 3):
            return Outcome(False, f"sets={len(set_events(items))} served={ctx.mock.served} events={brief(items)}", pty.output)
        if out.ok:
            out.message = "3 model turns (2 tool calls), exactly one set(done) at the end, one conversationId"
        return out


def scenario_failed_api_error(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([error_response(401, "Invalid mock API key")])
    with ctx.session() as pty:
        send_prompt(pty, "Trigger an error")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "failed"), timeout=12.0)
        return final_check(ctx, "failed", "Invalid mock API key", pty)


def scenario_failed_max_tokens(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Truncated output...", finish_reason="length")])
    with ctx.session() as pty:
        send_prompt(pty, "Trigger max tokens")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "failed"), timeout=12.0)
        return final_check(ctx, "failed", "Reply cut off", pty)


def scenario_interrupt_esc(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([slow_text_response("Should be aborted", hold_seconds=12.0)])
    with ctx.session() as pty:
        send_prompt(pty, "Start slow reply")
        if not ctx.recorder.wait_for(lambda ev: has_action(ev, "working_start"), timeout=10.0):
            return Outcome(False, "no working_start", pty.output)
        time.sleep(0.4)
        pty.send("\x1b")  # Esc
        ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        failure = cleared_and_quiet(ctx)
        if failure:
            failure.stdout = pty.output
            return failure
        return Outcome(True, "working_start -> Esc -> clear (and quiet afterwards)", pty.output)


def scenario_interrupt_during_tool(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([tool_call_response("bash", {"command": "sleep 30"}), text_response("Should never be reached.")])
    with ctx.session() as pty:
        send_prompt(pty, "Run a long command")
        if not ctx.mock.wait_served(1, timeout=10.0) or not pty.wait_for_output("sleep 30", timeout=10.0):
            return Outcome(False, "tool never started", pty.output)
        time.sleep(1.0)
        pty.send("\x1b")  # Esc while the tool runs
        ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        failure = cleared_and_quiet(ctx)
        if failure:
            failure.stdout = pty.output
            return failure
        return Outcome(True, "working_start -> Esc during tool -> clear (and quiet afterwards)", pty.output)


def scenario_concurrent_sessions(ctx: Ctx) -> Outcome:
    # A: slow reply. B: quick reply issued while A is still streaming. Lights must stay per session.
    ctx.mock.set_responses([slow_text_response("A finished.", hold_seconds=5.0), text_response("B finished.")])
    with ctx.session() as a, ctx.session() as b:
        send_prompt(a, "Session A work")
        if not ctx.mock.wait_served(1, timeout=10.0):
            return Outcome(False, "session A never reached the model", a.output)
        send_prompt(b, "Session B work")
        ctx.recorder.wait_for(lambda ev: sum(1 for e in ev if e["request"].get("status") == "done") >= 2, timeout=25.0)
        items = reqs(ctx.recorder.events)
        dones = {r.get("detail"): r.get("conversationId") for r in set_events(items) if r.get("status") == "done"}
        a_id, b_id = dones.get("A finished."), dones.get("B finished.")
        starts = {r.get("conversationId") for r in items if r.get("action") == "working_start"}
        done_order = [r.get("detail") for r in set_events(items) if r.get("status") == "done"]
        ok = bool(a_id) and bool(b_id) and a_id != b_id and starts == {a_id, b_id} and done_order == ["B finished.", "A finished."]
        msg = (
            "two sessions: distinct conversationIds, each with working_start + its own Done (B before A)"
            if ok
            else f"dones={dones} starts={sorted(map(str, starts))} order={done_order} events={brief(items)}"
        )
        return Outcome(ok, msg, a.output)


def scenario_focus_env_forwarded(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Focus check done.")])
    with ctx.session() as pty:
        send_prompt(pty, "Check focus env")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        items = reqs(ctx.recorder.events)
        bad = [(r.get("action"), r.get("focus")) for r in items if r.get("focus") != EXPECTED_FOCUS]
        ok = bool(items) and not bad
        msg = (
            "bundleId / itermSessionId / tmuxPane forwarded on every event"
            if ok
            else f"focus mismatch (expected {EXPECTED_FOCUS}): {bad or 'no events'}"
        )
        return Outcome(ok, msg, pty.output)


def scenario_session_quit(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Ready to quit.")])
    with ctx.session() as pty:
        send_prompt(pty, "Say ready")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=12.0)
        time.sleep(0.4)
        ctx.recorder.clear()
        pty.send("\x15/quit")  # Ctrl+U clears any restored draft before /quit
        time.sleep(0.3)
        pty.send("\r")
        got_clear = ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=8.0)
        try:
            pty.wait_exit(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
        time.sleep(0.5)
        items = reqs(ctx.recorder.events)
        ok = got_clear and brief(items) == [("clear", None)]
        msg = "/quit -> session_shutdown -> exactly one clear" if ok else f"expected one clear on /quit; got {brief(items)}"
        return Outcome(ok, msg, pty.output)


SCENARIOS: list[tuple[str, Callable[[Ctx], Outcome]]] = [
    ("non_interactive_ignored", scenario_non_interactive_ignored),
    ("cli_missing_fail_open", scenario_cli_missing_fail_open),
    ("done", scenario_done),
    ("question_text", scenario_question_text),
    ("retry_then_done", scenario_retry_then_done),
    ("tool_turn_done", scenario_tool_turn_done),
    ("failed_api_error", scenario_failed_api_error),
    ("failed_max_tokens", scenario_failed_max_tokens),
    ("interrupt_esc", scenario_interrupt_esc),
    ("interrupt_during_tool", scenario_interrupt_during_tool),
    ("concurrent_sessions", scenario_concurrent_sessions),
    ("focus_env_forwarded", scenario_focus_env_forwarded),
    ("session_quit", scenario_session_quit),
]


def run_scenario(ctx: Ctx, name: str, fn: Callable[[Ctx], Outcome]) -> ScenarioResult:
    ctx.recorder.clear()
    ctx.mock.set_responses([])
    t0 = time.monotonic()
    try:
        outcome = fn(ctx)
    except Exception as exc:  # a crashing scenario must not take the whole suite down
        outcome = Outcome(False, f"scenario crashed: {type(exc).__name__}: {exc}")
    return ScenarioResult(
        name=name,
        passed=outcome.ok,
        duration_s=time.monotonic() - t0,
        message=outcome.message,
        events=ctx.recorder.events,
        stdout=re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", outcome.stdout),
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for Pi Coding Agent extension.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    parser.add_argument("--only", action="append", help="Run only the named scenario (repeatable)")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    pi_path = shutil.which("pi")
    version = detect_version(["pi", "--version"])
    match = re.search(r"(\d+)\.\d+\.\d+", version)
    if pi_path is None or match is None:
        print(f"pi CLI is not usable (path={pi_path}, version={version!r}); aborting.", file=sys.stderr)
        return 2
    if int(match.group(1)) < MIN_PI_MAJOR:
        print(
            f"pi {version} is too old: the extension needs the `agent_settled` event (Pi {MIN_PI_MAJOR}.x). "
            "Install `@earendil-works/pi-coding-agent`, not the deprecated `@mariozechner/pi-coding-agent`.",
            file=sys.stderr,
        )
        return 2
    print(f"Running pi E2E suite (pi={version} at {pi_path}, cli={cli_path})", flush=True)

    selected = [(n, f) for n, f in SCENARIOS if not args.only or n in args.only]
    if args.only and len(selected) != len(set(args.only)):
        print(f"Unknown scenario(s) in --only; known: {[n for n, _ in SCENARIOS]}", file=sys.stderr)
        return 2

    with (
        tempfile.TemporaryDirectory(prefix="as-e2e-pi-") as work_tmp,
        tempfile.TemporaryDirectory(dir="/tmp", prefix="as-e2e-sock-") as sock_tmp,
    ):
        work_path = Path(work_tmp).resolve()
        home_dir = work_path / "home"
        agent_dir = work_path / "agent"
        workspace_dir = work_path / "workspace"
        home_dir.mkdir()
        workspace_dir.mkdir()

        results: list[ScenarioResult] = []
        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockOpenAIServer("mock-model") as mock_server:
            setup_pi_agent_dir(agent_dir, mock_server.base_url)
            env = clean_env(
                HOME=str(home_dir),
                PI_CODING_AGENT_DIR=str(agent_dir),
                AGENT_STATUS_CLI=str(cli_path),
                AGENT_STATUS_SOCKET=str(recorder.socket_path),
                **FOCUS_ENV,
            )
            ctx = Ctx(
                workspace_dir=workspace_dir,
                work_dir=work_path,
                env=env,
                recorder=recorder,
                mock=mock_server,
                cli_path=cli_path,
            )
            for name, fn in selected:
                print(f"  -> {name} ...", end=" ", flush=True)
                res = run_scenario(ctx, name, fn)
                results.append(res)
                print(f"{'PASS' if res.passed else 'FAIL'} ({res.duration_s:.1f}s) - {res.message}", flush=True)

    emit_summary_and_artifacts(
        agent="pi",
        title="Pi Coding Agent (`pi`)",
        version=version,
        results=results,
        artifacts_dir=args.artifacts_dir,
    )
    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
