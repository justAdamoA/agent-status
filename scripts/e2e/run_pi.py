#!/usr/bin/env python3
"""Live E2E test suite for Pi Coding Agent using a local mock OpenAI server and IPC socket recorder.

Zero API keys required. Runs the real `pi` binary + real `hooks/pi/agent-status.ts` + real `agent-status` CLI.
"""

import argparse
import json
import shutil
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
from mock_openai import (  # noqa: E402
    MockOpenAIServer,
    error_response,
    slow_text_response,
    text_response,
    tool_call_response,
)
from socket_recorder import SocketRecorder  # noqa: E402


def has_status(events: list[dict[str, Any]], status: str) -> bool:
    return any(e["request"].get("action") == "set" and e["request"].get("status") == status for e in events)


def has_action(events: list[dict[str, Any]], action: str) -> bool:
    return any(e["request"].get("action") == action for e in events)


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


def run_non_interactive(
    *,
    workspace_dir: Path,
    env: dict[str, str],
    recorder: SocketRecorder,
    mock_server: MockOpenAIServer,
) -> ScenarioResult:
    recorder.clear()
    mock_server.set_responses([text_response("Headless Pi reply.")])
    start = time.monotonic()
    proc = subprocess.run(
        ["pi", "--provider", "mock", "--model", "mock-model", "-p", "Say headless"],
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
            message=f"expected 0 events for pi -p, got {reqs(events)}",
            events=events,
            exit_code=proc.returncode,
            stdout=proc.stdout,
            stderr=proc.stderr,
        )
    return ScenarioResult(
        name="non_interactive_ignored",
        passed=True,
        duration_s=time.monotonic() - start,
        message="pi -p ignored (0 IPC events)",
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
    mock_server: MockOpenAIServer,
) -> list[ScenarioResult]:
    results: list[ScenarioResult] = []
    with PtySession(["pi", "--provider", "mock", "--model", "mock-model"], cwd=workspace_dir, env=env) as pty:
        time.sleep(2.0)

        def send_prompt(text: str) -> None:
            pty.send(text)
            time.sleep(0.15)
            pty.send("\r")

        # 1. Done
        recorder.clear()
        mock_server.set_responses([text_response("All Pi checks passed.")])
        t0 = time.monotonic()
        send_prompt("Run a quick check")
        recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=12.0)
        ok, msg = assert_working_then_final(
            recorder.events, "pi", "done", "All Pi checks passed.", project=workspace_dir.name, same_conversation=True
        )
        results.append(ScenarioResult("done", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 2. Question (text ending with ?)
        recorder.clear()
        mock_server.set_responses([text_response("Should I deploy this now?")])
        t0 = time.monotonic()
        send_prompt("Ask me a question")
        recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=12.0)
        ok, msg = assert_working_then_final(
            recorder.events, "pi", "question", "Should I deploy this now?", project=workspace_dir.name, same_conversation=True
        )
        results.append(ScenarioResult("question_text", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 3. Retry: a transient 503 must not surface as Failed; only the settled outcome counts
        recorder.clear()
        mock_server.set_responses([error_response(503, "Service temporarily unavailable"), text_response("Recovered after retry.")])
        t0 = time.monotonic()
        send_prompt("Trigger a transient error")
        recorder.wait_for(lambda ev: has_status(ev, "done") or has_status(ev, "failed"), timeout=25.0)
        ok, msg = assert_working_then_final(
            recorder.events, "pi", "done", "Recovered after retry.", project=workspace_dir.name, same_conversation=True
        )
        if ok and has_status(recorder.events, "failed"):
            ok, msg = False, "transient error surfaced as failed before the retry succeeded"
        results.append(ScenarioResult("retry_then_done", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 4. Tool turn: tool call, then the final text decides the status
        recorder.clear()
        mock_server.set_responses([tool_call_response("bash", {"command": "echo e2e-tool"}), text_response("Tool run finished.")])
        t0 = time.monotonic()
        send_prompt("Run a tool")
        recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=12.0)
        ok, msg = assert_working_then_final(
            recorder.events, "pi", "done", "Tool run finished.", project=workspace_dir.name, same_conversation=True
        )
        if ok and sum(1 for r in reqs(recorder.events) if r.get("action") == "set") != 1:
            ok, msg = False, f"expected exactly one set() for a tool turn; got {[r.get('action') for r in reqs(recorder.events)]}"
        results.append(ScenarioResult("tool_turn_done", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 5. Failed API error
        recorder.clear()
        mock_server.set_responses([error_response(401, "Invalid mock API key")])
        t0 = time.monotonic()
        send_prompt("Trigger an error")
        recorder.wait_for(lambda ev: has_status(ev, "failed"), timeout=12.0)
        ok, msg = assert_working_then_final(recorder.events, "pi", "failed")
        results.append(ScenarioResult("failed_api_error", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 6. Failed max tokens (stopReason == length)
        recorder.clear()
        mock_server.set_responses([text_response("Truncated output...", finish_reason="length")])
        t0 = time.monotonic()
        send_prompt("Trigger max tokens")
        recorder.wait_for(lambda ev: has_status(ev, "failed"), timeout=12.0)
        ok, msg = assert_working_then_final(recorder.events, "pi", "failed", "Reply cut off")
        results.append(ScenarioResult("failed_max_tokens", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 7. Abort with Esc
        recorder.clear()
        mock_server.set_responses([slow_text_response("Should be aborted", hold_seconds=12.0)])
        t0 = time.monotonic()
        send_prompt("Start slow reply")
        got_work = recorder.wait_for(lambda ev: has_action(ev, "working_start"), timeout=10.0)
        if got_work:
            time.sleep(0.3)
            pty.send("\x1b")
            recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
        items = reqs(recorder.events)
        ok = any(r.get("action") == "working_start" for r in items) and bool(items) and items[-1].get("action") == "clear"
        msg = "working_start -> Esc -> clear" if ok else f"expected working_start -> clear; got {[r.get('action') for r in items]}"
        results.append(ScenarioResult("abort_esc", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        # 8. Quit (/quit -> session_shutdown -> clear)
        recorder.clear()
        t0 = time.monotonic()
        send_prompt("/quit")
        got_clear = recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=8.0)
        try:
            pty.wait_exit(timeout=5.0)
        except subprocess.TimeoutExpired:
            pass
        ok = got_clear
        msg = "/quit -> session_shutdown clear" if ok else f"missing clear on /quit; got {reqs(recorder.events)}"
        results.append(ScenarioResult("session_quit", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

    return results


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for Pi Coding Agent extension.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    version = detect_version(["pi", "--version"])
    print(f"Running pi E2E suite (pi={version}, cli={cli_path})", flush=True)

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

        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockOpenAIServer("mock-model") as mock_server:
            setup_pi_agent_dir(agent_dir, mock_server.base_url)
            env = clean_env(
                HOME=str(home_dir),
                PI_CODING_AGENT_DIR=str(agent_dir),
                AGENT_STATUS_CLI=str(cli_path),
                AGENT_STATUS_SOCKET=str(recorder.socket_path),
            )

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
        agent="pi",
        title="Pi Coding Agent (`pi`)",
        version=version,
        results=results,
        artifacts_dir=args.artifacts_dir,
    )
    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
