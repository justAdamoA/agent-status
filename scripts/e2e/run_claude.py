#!/usr/bin/env python3
"""Live E2E test suite for Claude Code using a local mock Anthropic server and IPC socket recorder.

Zero API keys required. Runs the real `claude` binary + real `hooks/install-claude-hooks.py` + real `agent-status` CLI.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
from pathlib import Path
from typing import Any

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
    MockAnthropicServer,
    error_response,
    slow_text_response,
    text_response,
    tool_use_response,
)
from socket_recorder import SocketRecorder  # noqa: E402

MOCK_API_KEY = "sk-ant-mock-e2e-key"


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
    )


def has_status(events: list[dict[str, Any]], status: str) -> bool:
    return any(e["request"].get("action") == "set" and e["request"].get("status") == status for e in events)


def has_action(events: list[dict[str, Any]], action: str) -> bool:
    return any(e["request"].get("action") == action for e in events)


def run_non_interactive(
    *,
    workspace_dir: Path,
    env: dict[str, str],
    recorder: SocketRecorder,
    mock_server: MockAnthropicServer,
) -> ScenarioResult:
    recorder.clear()
    mock_server.set_responses([text_response("Headless reply.")])
    start = time.monotonic()
    proc = subprocess.run(
        ["claude", "--model", "claude-haiku-4-5-20251001", "-p", "Say headless"],
        cwd=str(workspace_dir),
        env=env,
        capture_output=True,
        text=True,
        timeout=20,
    )
    events = recorder.events
    if events:
        return ScenarioResult(
            name="non_interactive_ignored",
            passed=False,
            duration_s=time.monotonic() - start,
            message=f"expected 0 events for claude -p, got {reqs(events)}",
            events=events,
            exit_code=proc.returncode,
            stdout=proc.stdout,
            stderr=proc.stderr,
        )
    return ScenarioResult(
        name="non_interactive_ignored",
        passed=True,
        duration_s=time.monotonic() - start,
        message="claude -p ignored (0 IPC events)",
        events=events,
        exit_code=proc.returncode,
        stdout=proc.stdout,
        stderr=proc.stderr,
    )


def run_interactive_scenarios(
    *,
    workspace_dir: Path,
    env: dict[str, str],
    recorder: SocketRecorder,
    mock_server: MockAnthropicServer,
) -> list[ScenarioResult]:
    results: list[ScenarioResult] = []
    with PtySession(["claude", "--model", "claude-haiku-4-5-20251001"], cwd=workspace_dir, env=env) as pty:
        # Give the TUI a moment to mount its input prompt
        time.sleep(2.5)

        def send_prompt(text: str) -> None:
            pty.send(text)
            time.sleep(0.15)
            pty.send("\r")

        # 1. Done
        recorder.clear()
        mock_server.set_responses([text_response("All Claude checks passed.")])
        t0 = time.monotonic()
        send_prompt("Run a quick check")
        recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        ok, msg = assert_working_then_final(recorder.events, "claude", "done", "All Claude checks passed.")
        results.append(ScenarioResult("done", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 2. Question (text ending with ?)
        recorder.clear()
        mock_server.set_responses([text_response("Should I deploy this now?")])
        t0 = time.monotonic()
        send_prompt("Ask me a question")
        recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=15.0)
        ok, msg = assert_working_then_final(recorder.events, "claude", "question", "Should I deploy this now?")
        results.append(ScenarioResult("question_text", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 3. Approval (Bash PermissionRequest -> approve -> PostToolUse working_start -> Done)
        recorder.clear()
        mock_server.set_responses(
            [
                tool_use_response("Bash", {"command": "touch claude-approval-test.txt", "description": "Create test file"}),
                text_response("Command finished."),
            ]
        )
        t0 = time.monotonic()
        mark = len(pty.output)
        send_prompt("Create claude-approval-test.txt")
        got_approval = recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=15.0)
        if got_approval:
            pty.wait_for_output("Yes", timeout=5.0, since=mark)
            time.sleep(0.25)
            pty.send("\r")  # Confirm "1. Yes" on permission prompt
            recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        items = reqs(recorder.events)
        approval_idx = next((i for i, r in enumerate(items) if r.get("action") == "set" and r.get("status") == "approval"), None)
        resumed = approval_idx is not None and any(r.get("action") == "working_start" for r in items[approval_idx + 1 :])
        finished = items[-1].get("status") == "done" if items else False
        ok = approval_idx is not None and resumed and finished
        msg = (
            "PermissionRequest set(approval) -> PostToolUse working_start -> set(done)"
            if ok
            else f"expected approval -> working_start -> done; got {[(r.get('action'), r.get('status')) for r in items]}"
        )
        results.append(ScenarioResult("approval_bash", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 4. AskUserQuestion (PermissionRequest mapped to Question, no Approval flash)
        recorder.clear()
        mock_server.set_responses(
            [
                tool_use_response(
                    "AskUserQuestion",
                    {
                        "questions": [
                            {
                                "question": "Which color do you prefer?",
                                "header": "Color",
                                "options": [
                                    {"label": "Red", "description": "Warm"},
                                    {"label": "Blue", "description": "Cool"},
                                ],
                                "multiSelect": False,
                            }
                        ]
                    },
                ),
                text_response("Color noted."),
            ]
        )
        t0 = time.monotonic()
        mark = len(pty.output)
        send_prompt("Ask me a color question")
        got_q = recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=15.0)
        if got_q:
            pty.wait_for_output("Red", timeout=5.0, since=mark)
            time.sleep(0.3)
            pty.send("\r")  # Select first option ("1. Red")
            recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
        items = reqs(recorder.events)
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
        results.append(ScenarioResult("question_tool", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 5. Failed API error (StopFailure -> set(failed); 400 invalid_request_error is non-retryable)
        recorder.clear()
        mock_server.set_responses([error_response(400, "invalid_request_error", "Simulated invalid request")])
        t0 = time.monotonic()
        send_prompt("Trigger an auth failure")
        recorder.wait_for(lambda ev: has_status(ev, "failed"), timeout=15.0)
        ok, msg = assert_working_then_final(recorder.events, "claude", "failed")
        results.append(ScenarioResult("failed_api_error", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 6. Interrupt (Esc during slow stream -> Interrupt -> clear)
        recorder.clear()
        mock_server.set_responses([slow_text_response("Should be canceled", hold_seconds=12.0)])
        t0 = time.monotonic()
        send_prompt("Start a slow response")
        got_work = recorder.wait_for(lambda ev: has_action(ev, "working_start"), timeout=10.0)
        if got_work:
            time.sleep(0.4)
            pty.send("\x1b")  # Esc
            recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        items = reqs(recorder.events)
        ok = any(r.get("action") == "working_start" for r in items) and bool(items) and items[-1].get("action") == "clear"
        msg = "working_start -> Esc -> clear" if ok else f"expected working_start -> clear; got {[r.get('action') for r in items]}"
        results.append(ScenarioResult("interrupt_esc", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 7. SessionEnd (/exit -> clear)
        time.sleep(0.4)
        recorder.clear()
        t0 = time.monotonic()
        pty.send("\x15/exit")  # Ctrl+U clears any restored interrupted draft before /exit
        time.sleep(0.3)
        pty.send("\r")
        got_clear = recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        try:
            pty.wait_exit(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
        ok = got_clear
        msg = "/exit -> SessionEnd clear" if ok else f"missing clear on /exit; got {reqs(recorder.events)}"
        results.append(ScenarioResult("session_end_exit", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

    return results


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for Claude Code hooks.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    version = detect_version(["claude", "--version"])
    print(f"Running claude E2E suite (claude={version}, cli={cli_path})", flush=True)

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

        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockAnthropicServer() as mock_server:
            env = build_claude_env(home_dir, cfg_dir, recorder.socket_path, mock_server.base_url)

            results: list[ScenarioResult] = []
            print("  -> non_interactive_ignored ...", end=" ", flush=True)
            res0 = run_non_interactive(
                workspace_dir=workspace_dir, env=env, recorder=recorder, mock_server=mock_server
            )
            results.append(res0)
            print(f"{'PASS' if res0.passed else 'FAIL'} ({res0.duration_s:.1f}s) - {res0.message}", flush=True)

            interactive_results = run_interactive_scenarios(
                workspace_dir=workspace_dir, env=env, recorder=recorder, mock_server=mock_server
            )
            for res in interactive_results:
                print(f"  -> {res.name} ... {'PASS' if res.passed else 'FAIL'} ({res.duration_s:.1f}s) - {res.message}", flush=True)
            results.extend(interactive_results)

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
