#!/usr/bin/env python3
"""Live E2E test suite for GitHub Copilot CLI using a local mock OpenAI server and an IPC socket recorder.

Zero credentials required: Copilot runs in BYOK + offline mode against the mock. Runs the real `copilot` binary +
real `hooks/install-copilot-hooks.py` + real `agent-status` CLI. Every interactive scenario gets a fresh PTY session.
`*_known_gap` scenarios pin behavior Copilot hooks cannot report today (so a fix on their side shows up as a failure).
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
from mock_openai import (  # noqa: E402
    MockOpenAIServer,
    error_response,
    slow_text_response,
    text_response,
    tool_call_response,
)
from socket_recorder import SocketRecorder  # noqa: E402

MODEL = "agent-status-e2e"

# Deterministic click-to-focus environment, so assertions never depend on the terminal running the suite.
FOCUS_ENV = {
    "__CFBundleIdentifier": "com.mitchellh.ghostty",
    "ITERM_SESSION_ID": "w0t0p0:E2E-ITERM-SESSION",
    "TMUX_PANE": "%42",
}
EXPECTED_FOCUS = {"bundleId": "com.mitchellh.ghostty", "itermSessionId": "w0t0p0:E2E-ITERM-SESSION", "tmuxPane": "%42"}
ENTER, ESC, DOWN = "\r", "\x1b", "\x1b[B"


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
    def session(self) -> Iterator[PtySession]:
        """A fresh interactive `copilot` TUI, returned once its footer is on screen."""
        with PtySession(["copilot"], cwd=self.workspace_dir, env=self.env) as pty:
            if not pty.wait_for_output("Interactive", timeout=25.0):
                tail = re.sub(r"\x1b\[[0-9;?]*[a-zA-Z]", "", pty.output)[-400:]
                raise RuntimeError(f"copilot TUI never became ready within 25s; screen tail: {tail!r}")
            time.sleep(1.5)
            yield pty
        time.sleep(0.8)  # let the sessionEnd hook from the killed session land before the next scenario clears


# ----------------------------------------------------------------------------------------------------------------------
# Setup helpers
# ----------------------------------------------------------------------------------------------------------------------


def install_copilot_hooks(copilot_home: Path, cli_path: Path) -> None:
    env = dict(os.environ, COPILOT_HOME=str(copilot_home))
    res = subprocess.run(
        [sys.executable, str(REPO_ROOT / "hooks" / "install-copilot-hooks.py"), str(cli_path)],
        env=env, capture_output=True, text=True, timeout=15,
    )
    if res.returncode != 0:
        raise RuntimeError(f"install-copilot-hooks.py failed ({res.returncode}): {res.stderr or res.stdout}")


def seed_copilot_state(copilot_home: Path, workspace_dir: Path) -> None:
    copilot_home.mkdir(parents=True, exist_ok=True)
    (copilot_home / "config.json").write_text(json.dumps({"trustedFolders": [str(workspace_dir)]}), encoding="utf-8")


def build_env(copilot_home: Path, socket_path: Path, mock_url: str) -> dict[str, str]:
    base = {k: v for k, v in os.environ.items() if not k.startswith(("COPILOT_", "GH_", "GITHUB_"))}
    return clean_env(
        base,
        COPILOT_HOME=str(copilot_home),
        COPILOT_OFFLINE="true",
        COPILOT_PROVIDER_BASE_URL=mock_url,
        COPILOT_PROVIDER_TYPE="openai",
        COPILOT_PROVIDER_API_KEY="sk-mock-e2e-key",
        COPILOT_PROVIDER_WIRE_API="completions",
        COPILOT_MODEL=MODEL,
        AGENT_STATUS_SOCKET=str(socket_path),
        **FOCUS_ENV,
    )


# ----------------------------------------------------------------------------------------------------------------------
# Event helpers
# ----------------------------------------------------------------------------------------------------------------------


def has_status(events: list[dict[str, Any]], status: str) -> bool:
    return any(e["request"].get("action") == "set" and e["request"].get("status") == status for e in events)


def brief(items: list[dict[str, Any]]) -> list[tuple[Any, Any]]:
    return [(r.get("action"), r.get("status")) for r in items]


def sets(items: list[dict[str, Any]], status: str) -> list[dict[str, Any]]:
    return [r for r in items if r.get("action") == "set" and r.get("status") == status]


def send_prompt(pty: PtySession, text: str) -> None:
    pty.send(text)
    time.sleep(0.4)
    pty.send(ENTER)


def press(pty: PtySession, *keys: str) -> None:
    for key in keys:
        pty.send(key)
        time.sleep(0.4)  # the TUI drops key bursts


def create_file_call(ctx: Ctx, name: str):
    return tool_call_response("create", {"path": str(ctx.workspace_dir / name), "file_text": "hi\n"})


# ----------------------------------------------------------------------------------------------------------------------
# Scenarios
# ----------------------------------------------------------------------------------------------------------------------


def scenario_non_interactive_ignored(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Headless reply.")])
    proc = subprocess.run(
        ["copilot", "-p", "Say headless", "--allow-all-tools"],
        cwd=str(ctx.workspace_dir), env=ctx.env, capture_output=True, text=True, timeout=45,
    )
    time.sleep(0.5)
    items = reqs(ctx.recorder.events)
    if "Headless reply." not in proc.stdout:
        return Outcome(False, f"copilot -p did not reach the mock model: {proc.stdout!r} {proc.stderr!r}")
    if items:
        return Outcome(False, f"expected 0 events for copilot -p, got {brief(items)}", proc.stdout)
    return Outcome(True, "copilot -p ignored (0 IPC events)", proc.stdout)


def scenario_hook_fail_open(ctx: Ctx) -> Outcome:
    env = dict(ctx.env, AGENT_STATUS_SOCKET=str(ctx.work_dir / "no-such.sock"))
    t0 = time.monotonic()
    proc = subprocess.run(
        [str(ctx.cli_path), "hook", "copilot", "agentStop"],
        input=json.dumps({"sessionId": "s1", "transcriptPath": "/nonexistent"}),
        env=env, capture_output=True, text=True, timeout=10,
    )
    elapsed = time.monotonic() - t0
    ok = proc.returncode == 0 and proc.stdout.strip() == "{}" and elapsed < 4
    return Outcome(ok, "hook prints {} and exits 0 without a status app" if ok else f"rc={proc.returncode} out={proc.stdout!r} {elapsed:.1f}s")


def scenario_done(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("All Copilot checks passed.")])
    with ctx.session() as pty:
        send_prompt(pty, "Run a quick check")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        ok, msg = assert_working_then_final(
            ctx.recorder.events, "copilot", "done", "All Copilot checks passed.",
            project=ctx.project, same_conversation=True,
        )
        return Outcome(ok, msg, pty.output)


def scenario_question_text(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Should I deploy this now?")])
    with ctx.session() as pty:
        send_prompt(pty, "Ask me a question")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=20.0)
        ok, msg = assert_working_then_final(
            ctx.recorder.events, "copilot", "question", "Should I deploy this now?", same_conversation=True
        )
        return Outcome(ok, msg, pty.output)


def scenario_approval_file(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([create_file_call(ctx, "approval.txt"), text_response("Created.")])
    with ctx.session() as pty:
        send_prompt(pty, "Create approval.txt")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=20.0):
            return Outcome(False, f"no approval event; got {brief(reqs(ctx.recorder.events))}", pty.output)
        time.sleep(0.5)
        press(pty, ENTER)  # "1. Yes"
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        approvals = sets(items, "approval")
        idx = items.index(approvals[0])
        resumed = any(r.get("action") == "working_start" for r in items[idx + 1 :])
        finished = items[-1].get("action") == "set" and items[-1].get("status") == "done"
        detail_ok = approvals[0].get("detail") == "Edit: approval.txt"
        one_conv = len({r.get("conversationId") for r in items}) == 1
        ok = len(approvals) == 1 and resumed and finished and detail_ok and one_conv
        return Outcome(
            ok,
            "notification set(approval) once -> postToolUse working_start -> set(done)" if ok
            else f"approvals={len(approvals)} resumed={resumed} finished={finished} detail={approvals[0].get('detail')!r} events={brief(items)}",
            pty.output,
        )


def scenario_approval_bash(ctx: Ctx) -> Outcome:
    command = "touch copilot-approval-test.txt"
    ctx.mock.set_responses([tool_call_response("bash", {"command": command, "description": "touch"}), text_response("Ran.")])
    with ctx.session() as pty:
        send_prompt(pty, "Create copilot-approval-test.txt")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=20.0):
            return Outcome(False, f"no approval event; got {brief(reqs(ctx.recorder.events))}", pty.output)
        time.sleep(0.5)
        press(pty, ENTER)
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        approvals = sets(items, "approval")
        ok = len(approvals) == 1 and approvals[0].get("detail") == command and items[-1].get("status") == "done"
        return Outcome(ok, "set(approval, detail=command) -> set(done)" if ok else f"events={items}", pty.output)


def scenario_auto_approved_tool_no_approval(ctx: Ctx) -> Outcome:
    # permissionRequest fires even for read-only commands that never show a dialog; only the notification may light 🟡.
    ctx.mock.set_responses([tool_call_response("bash", {"command": "echo e2e", "description": "echo"}), text_response("Echoed.")])
    with ctx.session() as pty:
        send_prompt(pty, "Echo something")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        ok = not sets(items, "approval") and items[-1].get("status") == "done"
        return Outcome(ok, "no approval for an auto-approved tool" if ok else f"events={brief(items)}", pty.output)


def scenario_question_tool(ctx: Ctx) -> Outcome:
    schema = {"properties": {"color": {"type": "string", "title": "Color", "enum": ["red", "blue"]}}}
    ctx.mock.set_responses(
        [tool_call_response("ask_user", {"message": "Which color?", "requestedSchema": schema}), text_response("Thanks.")]
    )
    with ctx.session() as pty:
        send_prompt(pty, "Ask me for a color")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=20.0):
            return Outcome(False, f"no question event; got {brief(reqs(ctx.recorder.events))}", pty.output)
        time.sleep(0.8)
        press(pty, ENTER)  # accept "red"
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        questions = sets(items, "question")
        resumed = any(r.get("action") == "working_start" for r in items[items.index(questions[0]) + 1 :])
        ok = len(questions) == 1 and questions[0].get("detail") == "Which color?" and resumed and items[-1].get("status") == "done"
        return Outcome(
            ok,
            "ask_user: exactly one set(question, detail=message) -> working_start -> set(done)" if ok
            else f"questions={len(questions)} detail={questions[0].get('detail')!r} events={brief(items)}",
            pty.output,
        )


def scenario_permission_denied_known_gap(ctx: Ctx) -> Outcome:
    # Deny fires no hook: the 🟡 stays until the next prompt. If Copilot adds a signal this scenario must change.
    ctx.mock.set_responses([create_file_call(ctx, "denied.txt"), text_response("Denied, ok.")])
    with ctx.session() as pty:
        send_prompt(pty, "Create denied.txt")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=20.0):
            return Outcome(False, f"no approval event; got {brief(reqs(ctx.recorder.events))}", pty.output)
        time.sleep(0.5)
        press(pty, DOWN, DOWN, ENTER)  # "3. No"
        time.sleep(4.0)
        items = reqs(ctx.recorder.events)
        trailing = items[items.index(sets(items, "approval")[0]) + 1 :]
        ok = not trailing
        return Outcome(ok, "known gap: nothing reported after Deny (🟡 stays)" if ok else f"Copilot now reports after deny: {brief(trailing)}", pty.output)


def scenario_interrupt_esc_known_gap(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([slow_text_response("A slow reply.", hold_seconds=20)])
    with ctx.session() as pty:
        send_prompt(pty, "Be slow")
        ctx.recorder.wait_for(lambda ev: any(e["request"].get("action") == "working_start" for e in ev), timeout=15.0)
        time.sleep(1.0)
        press(pty, ESC)
        time.sleep(4.0)
        items = reqs(ctx.recorder.events)
        ok = brief(items) == [("working_start", None)]
        return Outcome(ok, "known gap: Esc reports nothing (🟠 stays)" if ok else f"events after Esc: {brief(items)}", pty.output)


def scenario_api_error_known_gap(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([error_response(401, "bad key")] * 4)
    with ctx.session() as pty:
        send_prompt(pty, "Fail please")
        time.sleep(8.0)
        items = reqs(ctx.recorder.events)
        ok = not sets(items, "failed") and not sets(items, "done")
        return Outcome(ok, "known gap: API errors report no 🔴 (🟠 stays)" if ok else f"events={brief(items)}", pty.output)


def scenario_subagent_no_early_done(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses(
        [
            tool_call_response("task", {"name": "sub1", "prompt": "say hi", "agent_type": "explore", "description": "explore thing", "mode": "sync"}),
            text_response("Sub says hi."),
            text_response("Parent finished."),
        ]
    )
    with ctx.session() as pty:
        send_prompt(pty, "Delegate this")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=25.0)
        time.sleep(1.0)
        items = reqs(ctx.recorder.events)
        dones = sets(items, "done")
        ok = len(dones) == 1 and dones[0].get("detail") == "Parent finished." and items[-1] is dones[0] and len({r.get("conversationId") for r in items}) == 1
        return Outcome(ok, "subagent events ignored; one Done from the parent" if ok else f"dones={[d.get('detail') for d in dones]} events={brief(items)}", pty.output)


def scenario_session_end_exit(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Bye soon.")])
    with ctx.session() as pty:
        send_prompt(pty, "Say bye")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        time.sleep(0.5)
        send_prompt(pty, "/exit")
        ctx.recorder.wait_for(lambda ev: ev and ev[-1]["request"].get("action") == "clear", timeout=10.0)
        items = reqs(ctx.recorder.events)
        last = items[-1] if items else {}
        ok = last.get("action") == "clear" and last.get("status") is None and last.get("conversationId") == items[0].get("conversationId")
        return Outcome(ok, "/exit clears the session's lights" if ok else f"events={brief(items)}", pty.output)


def scenario_focus_env_forwarded(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Focus check.")])
    with ctx.session() as pty:
        send_prompt(pty, "Check focus")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        bad = [r for r in items if r.get("focus") != EXPECTED_FOCUS]
        return Outcome(not bad and bool(items), "every hook request carries the focus env" if not bad and items else f"missing/wrong focus on {brief(bad)}: {bad[:1]}", pty.output)


def scenario_second_turn_not_stale(ctx: Ctx) -> Outcome:
    # events.jsonl still holds turn 1's "?" reply while turn 2 is stopping: the stale-message guard must hold.
    ctx.mock.set_responses([text_response("Which one do you want?")])
    with ctx.session() as pty:
        send_prompt(pty, "First")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=20.0):
            return Outcome(False, f"no question on turn 1; got {brief(reqs(ctx.recorder.events))}", pty.output)
        ctx.mock.set_responses([text_response("All done now.")])
        time.sleep(1.5)  # a message less than the processor's 1 s window old would count as this turn's
        send_prompt(pty, "Second")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        final = items[-1]
        ok = (
            len(sets(items, "question")) == 1 and len(sets(items, "done")) == 1
            and final.get("status") == "done" and final.get("detail") == "All done now."
            and len({r.get("conversationId") for r in items}) == 1
        )
        return Outcome(ok, "turn 2 is Done with its own text, not turn 1's question" if ok else f"events={brief(items)} final={final}", pty.output)


def scenario_deny_then_next_prompt_recovers(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([create_file_call(ctx, "denied-recover.txt")])
    with ctx.session() as pty:
        send_prompt(pty, "Create it")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=20.0):
            return Outcome(False, f"no approval event; got {brief(reqs(ctx.recorder.events))}", pty.output)
        time.sleep(0.5)
        press(pty, DOWN, DOWN, ENTER)  # "3. No"
        time.sleep(3.0)
        ctx.mock.set_responses([text_response("Recovered.")])
        send_prompt(pty, "Try something else")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        items = reqs(ctx.recorder.events)
        after = items[items.index(sets(items, "approval")[0]) + 1 :]
        ok = brief(after) == [("working_start", None), ("set", "done")] and after[-1].get("detail") == "Recovered."
        return Outcome(ok, "the next prompt replaces the stale 🟡 with Working then Done" if ok else f"after approval: {brief(after)}", pty.output)


def scenario_concurrent_sessions(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("Session A finished.")])
    with ctx.session() as a:
        send_prompt(a, "A work")
        if not ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0):
            return Outcome(False, f"session A never finished; got {brief(reqs(ctx.recorder.events))}", a.output)
        ctx.mock.set_responses([create_file_call(ctx, "concurrent-b.txt"), text_response("Session B finished.")])
        with ctx.session() as b:
            send_prompt(b, "B work")
            if not ctx.recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=20.0):
                return Outcome(False, f"session B never asked for approval; got {brief(reqs(ctx.recorder.events))}", b.output)
            time.sleep(0.5)
            items = reqs(ctx.recorder.events)
            id_a = sets(items, "done")[0].get("conversationId")
            id_b = sets(items, "approval")[0].get("conversationId")
            last_a = [r for r in items if r.get("conversationId") == id_a][-1]
            last_b = [r for r in items if r.get("conversationId") == id_b][-1]
            ok = id_a != id_b and last_a.get("status") == "done" and last_b.get("status") == "approval"
            return Outcome(ok, "two sessions keep separate lights (A done, B approval)" if ok else f"id_a={id_a} id_b={id_b} events={brief(items)}", b.output)


def scenario_clear_starts_new_session(ctx: Ctx) -> Outcome:
    ctx.mock.set_responses([text_response("First reply."), text_response("Second reply.")])
    with ctx.session() as pty:
        send_prompt(pty, "One")
        ctx.recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=20.0)
        send_prompt(pty, "/clear")
        ctx.recorder.wait_for(lambda ev: ev and ev[-1]["request"].get("action") == "clear", timeout=10.0)
        time.sleep(0.5)
        send_prompt(pty, "Two")
        ctx.recorder.wait_for(lambda ev: len(sets(reqs(ev), "done")) >= 2, timeout=20.0)
        items = reqs(ctx.recorder.events)
        dones = sets(items, "done")
        clears = [r for r in items if r.get("action") == "clear"]
        ok = (
            len(dones) == 2 and dones[0].get("conversationId") != dones[1].get("conversationId")
            and len(clears) == 1 and clears[0].get("conversationId") == dones[0].get("conversationId")
            and items[-1] is dones[1]
        )
        return Outcome(ok, "/clear clears the old session; the next prompt is a new session" if ok else f"events={brief(items)}", pty.output)


def scenario_installer_roundtrip(ctx: Ctx) -> Outcome:
    env = dict(os.environ, COPILOT_HOME=ctx.env["COPILOT_HOME"])
    installer = [sys.executable, str(REPO_ROOT / "hooks" / "install-copilot-hooks.py")]
    removed = subprocess.run([*installer, "--remove"], env=env, capture_output=True, text=True, timeout=15)
    outcome: Outcome | None = None
    try:
        if removed.returncode != 0:
            outcome = Outcome(False, f"--remove failed: {removed.stderr}")
        else:
            ctx.mock.set_responses([text_response("Hooks are gone.")])
            with ctx.session() as pty:
                send_prompt(pty, "Anything")
                pty.wait_for_output("Hooks are gone.", timeout=20.0)
                time.sleep(1.5)
                items = reqs(ctx.recorder.events)
                if items:
                    outcome = Outcome(False, f"events after --remove: {brief(items)}", pty.output)
    finally:
        restored = subprocess.run([*installer, str(ctx.cli_path)], env=env, capture_output=True, text=True, timeout=15)
    if restored.returncode != 0:
        return Outcome(False, f"reinstall failed, later scenarios are invalid: {restored.stderr}")
    return outcome or Outcome(True, "after --remove no lights are reported; hooks reinstalled")


SCENARIOS: list[tuple[str, Callable[[Ctx], Outcome]]] = [
    ("non_interactive_ignored", scenario_non_interactive_ignored),
    ("hook_fail_open", scenario_hook_fail_open),
    ("done", scenario_done),
    ("question_text", scenario_question_text),
    ("approval_file", scenario_approval_file),
    ("approval_bash", scenario_approval_bash),
    ("auto_approved_tool_no_approval", scenario_auto_approved_tool_no_approval),
    ("question_tool", scenario_question_tool),
    ("permission_denied_known_gap", scenario_permission_denied_known_gap),
    ("interrupt_esc_known_gap", scenario_interrupt_esc_known_gap),
    ("api_error_known_gap", scenario_api_error_known_gap),
    ("subagent_no_early_done", scenario_subagent_no_early_done),
    ("second_turn_not_stale", scenario_second_turn_not_stale),
    ("deny_then_next_prompt_recovers", scenario_deny_then_next_prompt_recovers),
    ("concurrent_sessions", scenario_concurrent_sessions),
    ("clear_starts_new_session", scenario_clear_starts_new_session),
    ("session_end_exit", scenario_session_end_exit),
    ("focus_env_forwarded", scenario_focus_env_forwarded),
    ("installer_roundtrip", scenario_installer_roundtrip),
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
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for GitHub Copilot CLI hooks.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    parser.add_argument("--only", action="append", help="Run only the named scenario (repeatable)")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    copilot_path = shutil.which("copilot")
    version = detect_version(["copilot", "--version"])
    if copilot_path is None or version.startswith("error:") or not re.search(r"\d+\.\d+\.\d+", version):
        print(f"copilot CLI is not usable (path={copilot_path}, version={version!r}); aborting.", file=sys.stderr)
        return 2
    print(f"Running copilot E2E suite (copilot={version} at {copilot_path}, cli={cli_path})", flush=True)

    selected = [(n, f) for n, f in SCENARIOS if not args.only or n in args.only]
    if args.only and len(selected) != len(set(args.only)):
        print(f"Unknown scenario(s) in --only; known: {[n for n, _ in SCENARIOS]}", file=sys.stderr)
        return 2

    with (
        tempfile.TemporaryDirectory(prefix="as-e2e-copilot-") as work_tmp,
        tempfile.TemporaryDirectory(dir="/tmp", prefix="as-e2e-sock-") as sock_tmp,
    ):
        work_path = Path(work_tmp).resolve()
        copilot_home = work_path / "copilot-home"
        workspace_dir = work_path / "workspace"
        workspace_dir.mkdir()

        seed_copilot_state(copilot_home, workspace_dir)
        install_copilot_hooks(copilot_home, cli_path)

        results: list[ScenarioResult] = []
        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockOpenAIServer(MODEL) as mock_server:
            env = build_env(copilot_home, recorder.socket_path, mock_server.base_url)
            ctx = Ctx(
                workspace_dir=workspace_dir, work_dir=work_path, env=env,
                recorder=recorder, mock=mock_server, cli_path=cli_path,
            )
            for name, fn in selected:
                print(f"  -> {name} ...", end=" ", flush=True)
                res = run_scenario(ctx, name, fn)
                results.append(res)
                print(f"{'PASS' if res.passed else 'FAIL'} ({res.duration_s:.1f}s) - {res.message}", flush=True)

    emit_summary_and_artifacts(
        agent="copilot",
        title="GitHub Copilot CLI (`copilot`)",
        version=version,
        results=results,
        artifacts_dir=args.artifacts_dir,
    )
    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
