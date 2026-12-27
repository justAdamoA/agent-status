#!/usr/bin/env python3
"""Live E2E test suite for Claude Code using a local mock Anthropic server and IPC socket recorder.

Zero API keys required. Runs the real `claude` binary + real `hooks/install-claude-hooks.py` + real `agent-status` CLI.
Every interactive scenario gets its own fresh `claude` PTY session, so one broken scenario cannot cascade.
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
from mock_anthropic import (  # noqa: E402
    AnthropicResponse,
    MockAnthropicServer,
    error_response,
    slow_text_response,
    text_response,
    tool_use_response,
)
from socket_recorder import SocketRecorder  # noqa: E402

MOCK_API_KEY = "sk-ant-mock-e2e-key"
MODEL = "claude-haiku-4-5-20251001"
PROMPT_GLYPH = "❯"  # input prompt marker; the footer text is redrawn incrementally so it cannot be matched reliably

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
    mock: MockAnthropicServer
    cli_path: Path
    project: str = field(init=False)

    def __post_init__(self) -> None:
        self.project = self.workspace_dir.name

    @contextlib.contextmanager
    def session(self, extra_args: tuple[str, ...] = ()) -> Iterator[PtySession]:
        """A fresh interactive `claude` TUI, returned only once its input prompt is mounted."""
        with PtySession(["claude", "--model", MODEL, *extra_args], cwd=self.workspace_dir, env=self.env) as pty:
            if not wait_until_ready(pty):
                tail = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", pty.output)[-400:]
                raise RuntimeError(f"claude TUI never became ready within 20s; screen tail: {tail!r}")
            time.sleep(0.3)
            yield pty
        time.sleep(0.6)  # let a SessionEnd hook from the killed session land before the next scenario clears


# ----------------------------------------------------------------------------------------------------------------------
# Setup helpers
# ----------------------------------------------------------------------------------------------------------------------


def install_claude_hooks(home_dir: Path, cfg_dir: Path, cli_path: Path) -> None:
    installer = REPO_ROOT / "hooks" / "install-claude-hooks.py"
    env = dict(os.environ, HOME=str(home_dir), CLAUDE_CONFIG_DIR=str(cfg_dir))
    res = subprocess.run(
        [sys.executable, str(installer), str(cli_path)],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    if res.returncode != 0:
        raise RuntimeError(f"install-claude-hooks.py failed ({res.returncode}): {res.stderr or res.stdout}")


def seed_claude_state(home_dir: Path, cfg_dir: Path, workspace_dir: Path) -> None:
    state = json.dumps(
        {
            "hasCompletedOnboarding": True,
            "numStartups": 1,
            "theme": "dark",
            "customApiKeyResponses": {"approved": [MOCK_API_KEY], "rejected": []},
            "projects": {str(workspace_dir): {"hasTrustDialogAccepted": True, "allowedTools": []}},
        }
    )
    (home_dir / ".claude.json").write_text(state, encoding="utf-8")
    (cfg_dir / ".claude.json").write_text(state, encoding="utf-8")


def build_claude_env(home_dir: Path, cfg_dir: Path, socket_path: Path, mock_url: str) -> dict[str, str]:
    return clean_env(
        HOME=str(home_dir),
        CLAUDE_CONFIG_DIR=str(cfg_dir),
        ANTHROPIC_API_KEY=MOCK_API_KEY,
        ANTHROPIC_BASE_URL=mock_url,
        AGENT_STATUS_SOCKET=str(socket_path),
        CLAUDE_CODE_DISABLE_NONESSENTIAL_TRAFFIC="1",
        DISABLE_AUTOUPDATER="1",
        **FOCUS_ENV,
    )


# ----------------------------------------------------------------------------------------------------------------------
# Event helpers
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
    """Ready = the input prompt glyph is on screen and the TUI has stopped redrawing for 0.6s."""
    deadline = time.monotonic() + timeout
    last_len, stable_since = -1, time.monotonic()
    while time.monotonic() < deadline:
        out = pty.output
        if len(out) != last_len:
            last_len, stable_since = len(out), time.monotonic()
        elif PROMPT_GLYPH in out and time.monotonic() - stable_since >= 0.6:
            return True
        time.sleep(0.05)
    return False


def send_prompt(pty: PtySession, text: str) -> None:
    pty.send(text)
    time.sleep(0.15)
    pty.send("\r")


def answer_permission_no(pty: PtySession) -> None:
    """Pick option 3 ("No") on the permission dialog: Down, Down, Enter (sent separately; the TUI drops bursts)."""
    for key in ("\x1b[B", "\x1b[B", "\r"):
        pty.send(key)
        time.sleep(0.3)


# ----------------------------------------------------------------------------------------------------------------------
# Scenarios
# ----------------------------------------------------------------------------------------------------------------------


def scenario_non_interactive_ignored(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Headless reply.")])
    proc = subprocess.run(
        ["claude", "--model", MODEL, "-p", "Say headless"],
        cwd=str(ctx.workspace_dir),
        env=ctx.env,
        capture_output=True,
        text=True,
        timeout=30,
    )
    time.sleep(0.5)
    items = reqs(ctx.recorder.events)
    if items:
        return Outcome(False, f"expected 0 events for claude -p, got {brief(items)}", proc.stdout + proc.stderr)
    return Outcome(True, "claude -p ignored (0 IPC events)", proc.stdout + proc.stderr)


def scenario_done(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("All Claude checks passed.")])
    with ctx.session() as pty:
        send_prompt(pty, "Run a quick check")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        ok, msg = assert_working_then_final(
            ctx.recorder.events, "claude", "done", "All Claude checks passed.", project=ctx.project, same_conversation=True
        )
        return Outcome(ok, msg, pty.output)


def scenario_question_text(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Should I deploy this now?")])
    with ctx.session() as pty:
        send_prompt(pty, "Ask me a question")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=15.0)
        ok, msg = assert_working_then_final(
            ctx.recorder.events, "claude", "question", "Should I deploy this now?", same_conversation=True
        )
        return Outcome(ok, msg, pty.output)


def scenario_approval_bash(ctx: Ctx) -> Outcome:
    command = "touch claude-approval-test.txt"
    ctx.mock.set_responses(
        [tool_use_response("Bash", {"command": command, "description": "Create test file"}), text_response("Command finished.")]
    )
    with ctx.session() as pty:
        send_prompt(pty, "Create claude-approval-test.txt")
        if ctx.recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=15.0):
            pty.wait_for_output("Yes", timeout=5.0)
            time.sleep(0.25)
            pty.send("\r")  # Confirm "1. Yes"
            ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        items = reqs(ctx.recorder.events)
        approval = next((r for r in items if r.get("action") == "set" and r.get("status") == "approval"), None)
        if approval is None:
            return Outcome(False, f"no approval event; got {brief(items)}", pty.output)
        idx = items.index(approval)
        resumed = any(r.get("action") == "working_start" for r in items[idx + 1 :])
        finished = items[-1].get("action") == "set" and items[-1].get("status") == "done"
        detail_ok = command in (approval.get("detail") or "")
        same_conv = len({r.get("conversationId") for r in items}) == 1
        ok = resumed and finished and detail_ok and same_conv
        msg = (
            "PermissionRequest set(approval, detail=command) -> PostToolUse working_start -> set(done)"
            if ok
            else f"resumed={resumed} finished={finished} detail={approval.get('detail')!r} same_conv={same_conv} "
            f"events={brief(items)}"
        )
        return Outcome(ok, msg, pty.output)


def scenario_question_tool(ctx: Ctx) -> Outcome:
    question = {
        "question": "Which color do you prefer?",
        "header": "Color",
        "options": [{"label": "Red", "description": "Warm"}, {"label": "Blue", "description": "Cool"}],
        "multiSelect": False,
    }
    ctx.mock.set_responses([tool_use_response("AskUserQuestion", {"questions": [question]}), text_response("Color noted.")])
    with ctx.session() as pty:
        send_prompt(pty, "Ask me a color question")
        if ctx.recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=15.0):
            pty.wait_for_output("Red", timeout=5.0)
            time.sleep(0.3)
            pty.send("\r")  # Select first option ("1. Red")
            ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        items = reqs(ctx.recorder.events)
        flashed_approval = any(r.get("status") == "approval" for r in items)
        q_event = next(
            (r for r in items if r.get("action") == "set" and r.get("status") == "question" and "Which color" in (r.get("detail") or "")),
            None,
        )
        ok = q_event is not None and not flashed_approval
        msg = (
            "AskUserQuestion -> set(question) with no approval flash"
            if ok
            else f"flashed_approval={flashed_approval}, events={[(r.get('action'), r.get('status'), r.get('detail')) for r in items]}"
        )
        return Outcome(ok, msg, pty.output)


def scenario_failed_api_error(ctx: Ctx) -> Outcome:
    # 400 invalid_request_error is non-retryable -> StopFailure
    ctx.mock.set_responses([error_response(400, "invalid_request_error", "Simulated invalid request")])
    with ctx.session() as pty:
        send_prompt(pty, "Trigger an API failure")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "failed"), timeout=15.0)
        ok, msg = assert_working_then_final(ctx.recorder.events, "claude", "failed", same_conversation=True)
        return Outcome(ok, msg, pty.output)


def _cleared_and_quiet(ctx: Ctx) -> Outcome | None:
    """After an interrupt-style scenario: the last event must be `clear` after a settle period (a late Stop would
    re-light the session) and no Done/Question/Failed light may have appeared. Returns an Outcome on failure."""
    time.sleep(1.5)
    items = reqs(ctx.recorder.events)
    if not items or items[-1].get("action") != "clear":
        return Outcome(False, f"expected final clear after settling; got {brief(items)}")
    bad = [r.get("status") for r in set_events(items) if r.get("status") in ("done", "question", "failed")]
    if bad:
        return Outcome(False, f"unexpected lights during interrupt: {bad}; events={brief(items)}")
    return None


def scenario_interrupt_esc(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([slow_text_response("Should be canceled", hold_seconds=12.0)])
    with ctx.session() as pty:
        send_prompt(pty, "Start a slow response")
        if not ctx.recorder.wait_for(lambda ev: has_action(ev, "working_start"), timeout=10.0):
            return Outcome(False, "no working_start", pty.output)
        time.sleep(0.4)
        pty.send("\x1b")  # Esc
        ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        failure = _cleared_and_quiet(ctx)
        if failure:
            failure.stdout = pty.output
            return failure
        return Outcome(True, "working_start -> Esc -> clear (and quiet afterwards)", pty.output)


def scenario_interrupt_during_tool(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([tool_use_response("Bash", {"command": "sleep 30", "description": "Sleep"})])
    with ctx.session(("--allowedTools", "Bash(sleep:*)")) as pty:
        send_prompt(pty, "Run a long command")
        if not ctx.mock.wait_served(1, timeout=10.0) or not pty.wait_for_output("sleep 30", timeout=10.0):
            return Outcome(False, "tool never started", pty.output)
        time.sleep(1.0)
        if has_status(ctx.recorder.events, "approval"):
            return Outcome(False, "tool unexpectedly asked for approval (allowedTools not honoured)", pty.output)
        pty.send("\x1b")  # Esc while the tool runs
        ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        failure = _cleared_and_quiet(ctx)
        if failure:
            failure.stdout = pty.output
            return failure
        return Outcome(True, "working_start -> Esc during tool -> clear (PostToolUseFailure ignored)", pty.output)


def scenario_permission_denied(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([tool_use_response("Bash", {"command": "touch denied.txt", "description": "Create file"})])
    with ctx.session() as pty:
        send_prompt(pty, "Create denied.txt")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=15.0):
            return Outcome(False, f"no approval; got {brief(reqs(ctx.recorder.events))}", pty.output)
        pty.wait_for_output("No", timeout=5.0)
        time.sleep(0.4)
        answer_permission_no(pty)
        ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        failure = _cleared_and_quiet(ctx)
        if failure:
            failure.stdout = pty.output
            return failure
        items = reqs(ctx.recorder.events)
        if not has_status(ctx.recorder.events, "approval"):
            return Outcome(False, f"approval missing; got {brief(items)}", pty.output)
        return Outcome(True, "set(approval) -> No -> clear (approval light not left stuck)", pty.output)


def scenario_subagent_no_early_done(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses(
        [
            tool_use_response(
                "Agent",
                {
                    "description": "Greeter",
                    "prompt": "E2E_CHILD_REQUEST: Say hi",
                    "subagent_type": "general-purpose",
                    "run_in_background": True,
                },
            ),
            AnthropicResponse(text="Subagent done.", hold_seconds=1.5, prompt_contains="E2E_CHILD_REQUEST"),
            text_response("Waiting for subagent."),
            text_response("Main finished."),
        ]
    )
    with ctx.session() as pty:
        send_prompt(pty, "Spawn a subagent")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        time.sleep(1.0)
        items = reqs(ctx.recorder.events)
        sets = set_events(items)
        conv_ids = {r.get("conversationId") for r in items}
        served = ctx.mock.served
        ok = (
            served == 4
            and len(sets) == 1
            and sets[0].get("status") == "done"
            and "Main finished." in (sets[0].get("detail") or "")
            and items[-1] is sets[0]
            and len(conv_ids) == 1
        )
        msg = (
            "subagent ran (4 model turns), root stayed Working, exactly one set(done) at the very end, one conversationId"
            if ok
            else f"served={served} sets={[(s.get('status'), s.get('detail')) for s in sets]} "
            f"conv_ids={len(conv_ids)} events={brief(items)}"
        )
        return Outcome(ok, msg, pty.output)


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
        ok = bool(a_id) and bool(b_id) and a_id != b_id and starts == {a_id, b_id}
        done_order = [r.get("detail") for r in set_events(items) if r.get("status") == "done"]
        ok = ok and done_order == ["B finished.", "A finished."]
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


def scenario_notification_elicitation(ctx: Ctx) -> Outcome:
    mcp_config = ctx.work_dir / "mcp.json"
    mcp_config.write_text(
        json.dumps({"mcpServers": {"e2e": {"command": sys.executable, "args": [str(SCRIPT_DIR / "mock_mcp_elicit.py")]}}}),
        encoding="utf-8",
    )
    ctx.mock.set_responses([tool_use_response("mcp__e2e__ask_user", {}), text_response("Elicitation handled.")])
    args = ("--mcp-config", str(mcp_config), "--strict-mcp-config", "--allowedTools", "mcp__e2e__ask_user")
    with ctx.session(args) as pty:
        time.sleep(3.0)  # let the MCP server connect and register its tool
        send_prompt(pty, "Ask the MCP tool")
        got = ctx.recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        question = next((r for r in set_events(items) if r.get("status") == "question"), None)
        if not got or question is None:
            return Outcome(False, f"no question light from elicitation; got {brief(items)}", pty.output)
        pty.send("\x1b")  # cancel the dialog; the session is torn down afterwards
        return Outcome(True, "MCP elicitation dialog -> Notification(elicitation_dialog) -> set(question)", pty.output)


def scenario_session_end_exit(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Ready to exit.")])
    with ctx.session() as pty:
        send_prompt(pty, "Say ready")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        time.sleep(0.4)
        ctx.recorder.clear()
        pty.send("\x15/exit")  # Ctrl+U clears any restored draft before /exit
        time.sleep(0.3)
        pty.send("\r")
        got_clear = ctx.recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        try:
            pty.wait_exit(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
        msg = "/exit -> SessionEnd clear" if got_clear else f"missing clear on /exit; got {brief(reqs(ctx.recorder.events))}"
        return Outcome(got_clear, msg, pty.output)


def scenario_hook_fail_open(ctx: Ctx) -> Outcome:
    """`agent-status hook claude` must print `{}` and exit 0 quickly even when the app (socket) is absent."""
    payload = json.dumps({"hook_event_name": "Stop", "session_id": "fail-open", "last_assistant_message": "x"})
    env = dict(ctx.env, AGENT_STATUS_SOCKET=str(ctx.work_dir / "no-such-dir" / "ipc.sock"))
    for stdin_data, label in ((payload, "valid payload"), ("not json at all", "garbage payload"), ("", "empty stdin")):
        t0 = time.monotonic()
        proc = subprocess.run(
            [str(ctx.cli_path), "hook", "claude"], input=stdin_data, env=env, capture_output=True, text=True, timeout=10
        )
        elapsed = time.monotonic() - t0
        if proc.returncode != 0 or proc.stdout.strip() != "{}" or elapsed > 3.0:
            return Outcome(
                False, f"{label}: exit={proc.returncode} stdout={proc.stdout!r} elapsed={elapsed:.1f}s", proc.stderr
            )
    return Outcome(True, "no app running: prints {} and exits 0 for valid/garbage/empty input", "")


SCENARIOS: list[tuple[str, Callable[[Ctx], Outcome]]] = [
    ("non_interactive_ignored", scenario_non_interactive_ignored),
    ("hook_fail_open", scenario_hook_fail_open),
    ("done", scenario_done),
    ("question_text", scenario_question_text),
    ("approval_bash", scenario_approval_bash),
    ("question_tool", scenario_question_tool),
    ("failed_api_error", scenario_failed_api_error),
    ("interrupt_esc", scenario_interrupt_esc),
    ("interrupt_during_tool", scenario_interrupt_during_tool),
    ("permission_denied", scenario_permission_denied),
    ("subagent_no_early_done", scenario_subagent_no_early_done),
    ("concurrent_sessions", scenario_concurrent_sessions),
    ("focus_env_forwarded", scenario_focus_env_forwarded),
    ("notification_elicitation", scenario_notification_elicitation),
    ("session_end_exit", scenario_session_end_exit),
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
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for Claude Code hooks.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    parser.add_argument("--only", action="append", help="Run only the named scenario (repeatable)")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    claude_path = shutil.which("claude")
    version = detect_version(["claude", "--version"])
    if claude_path is None or version.startswith("error:") or not re.match(r"^\d+\.\d+\.\d+", version):
        print(f"claude CLI is not usable (path={claude_path}, version={version!r}); aborting.", file=sys.stderr)
        return 2
    print(f"Running claude E2E suite (claude={version} at {claude_path}, cli={cli_path})", flush=True)

    selected = [(n, f) for n, f in SCENARIOS if not args.only or n in args.only]
    if args.only and len(selected) != len(set(args.only)):
        print(f"Unknown scenario(s) in --only; known: {[n for n, _ in SCENARIOS]}", file=sys.stderr)
        return 2

    with (
        tempfile.TemporaryDirectory(prefix="as-e2e-claude-") as work_tmp,
        tempfile.TemporaryDirectory(dir="/tmp", prefix="as-e2e-sock-") as sock_tmp,
    ):
        work_path = Path(work_tmp).resolve()
        home_dir = work_path / "home"
        cfg_dir = home_dir / ".claude"
        workspace_dir = work_path / "workspace"
        home_dir.mkdir()
        cfg_dir.mkdir()
        workspace_dir.mkdir()

        seed_claude_state(home_dir, cfg_dir, workspace_dir)
        install_claude_hooks(home_dir, cfg_dir, cli_path)

        results: list[ScenarioResult] = []
        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockAnthropicServer() as mock_server:
            env = build_claude_env(home_dir, cfg_dir, recorder.socket_path, mock_server.base_url)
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
        agent="claude",
        title="Claude Code (`claude`)",
        version=version,
        results=results,
        artifacts_dir=args.artifacts_dir,
    )
    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
