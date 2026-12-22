#!/usr/bin/env python3
"""Live E2E test suite for OpenAI Codex CLI using a local mock OpenAI Responses server and IPC socket recorder.

Zero API keys required. Runs the real `codex --no-daemon` binary + real `hooks/install-codex-hooks.py` + real `agent-status` CLI.
"""

import argparse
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


def install_codex_hooks(home_dir: Path, codex_home: Path, cli_path: Path) -> None:
    installer = REPO_ROOT / "hooks" / "install-codex-hooks.py"
    env = dict(os.environ, HOME=str(home_dir), CODEX_HOME=str(codex_home))
    res = subprocess.run(
        [sys.executable, str(installer), str(cli_path)],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    if res.returncode != 0:
        raise RuntimeError(f"install-codex-hooks.py failed ({res.returncode}): {res.stderr or res.stdout}")


def codex_event_name(req: dict[str, Any]) -> str:
    return str((req.get("codexEvent") or {}).get("name") or "")


def has_codex_event(events: list[dict[str, Any]], name: str) -> bool:
    return any(codex_event_name(e["request"]) == name for e in events)


def has_status(events: list[dict[str, Any]], status: str) -> bool:
    return any(e["request"].get("action") == "set" and e["request"].get("status") == status for e in events)


def has_action(events: list[dict[str, Any]], action: str) -> bool:
    return any(e["request"].get("action") == action for e in events)


def run_non_interactive(
    *,
    workspace_dir: Path,
    env: dict[str, str],
    recorder: SocketRecorder,
    mock_server: MockOpenAIServer,
) -> ScenarioResult:
    recorder.clear()
    mock_server.set_responses([text_response("Headless Codex reply.")])
    t0 = time.monotonic()
    proc = subprocess.run(
        ["codex", "exec", "-m", "gpt-5-mini", "--skip-git-repo-check", "Say headless"],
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
            duration_s=time.monotonic() - t0,
            message=f"expected 0 events for codex exec, got {reqs(events)}",
            events=events,
            exit_code=proc.returncode,
            stdout=proc.stdout,
            stderr=proc.stderr,
        )
    return ScenarioResult(
        name="non_interactive_ignored",
        passed=True,
        duration_s=time.monotonic() - t0,
        message="codex exec ignored (0 IPC events)",
        events=events,
        exit_code=proc.returncode,
        stdout=proc.stdout,
        stderr=proc.stderr,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for Codex CLI hooks.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    version = detect_version(["codex", "--version"])
    print(f"Running codex E2E suite (codex={version}, cli={cli_path})", flush=True)

    with (
        tempfile.TemporaryDirectory(prefix="as-e2e-codex-", ignore_cleanup_errors=True) as work_tmp,
        tempfile.TemporaryDirectory(dir="/tmp", prefix="as-e2e-sock-") as sock_tmp,
    ):
        work_path = Path(work_tmp).resolve()
        home_dir = work_path / "home"
        codex_home = home_dir / ".codex"
        workspace_dir = work_path / "workspace"
        for d in (home_dir, codex_home, workspace_dir):
            d.mkdir(parents=True)

        install_codex_hooks(home_dir, codex_home, cli_path)

        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockOpenAIServer("gpt-5-mini") as mock_server:
            (codex_home / "config.toml").write_text(
                f'model = "gpt-5-mini"\n'
                f'model_provider = "mock"\n\n'
                f'[model_providers.mock]\n'
                f'name = "Mock"\n'
                f'base_url = "{mock_server.base_url}"\n'
                f'env_key = "OPENAI_API_KEY"\n'
                f'wire_api = "responses"\n',
                encoding="utf-8",
            )
            env = clean_env(
                HOME=str(home_dir),
                CODEX_HOME=str(codex_home),
                OPENAI_API_KEY="sk-mock-e2e-key",
                OPENAI_BASE_URL=mock_server.base_url,
                AGENT_STATUS_SOCKET=str(recorder.socket_path),
            )

            results: list[ScenarioResult] = []
            results.append(
                run_non_interactive(
                    workspace_dir=workspace_dir, env=env, recorder=recorder, mock_server=mock_server
                )
            )

            recorder.clear()
            mock_server.set_responses([text_response("All Codex checks passed.")])

            with PtySession(
                [
                    "codex",
                    "--no-daemon",
                    "--no-alt-screen",
                    "--dangerously-bypass-hook-trust",
                    "-a",
                    "on-request",
                    "-s",
                    "workspace-write",
                    "-m",
                    "gpt-5-mini",
                    "Run a quick check",
                ],
                cwd=workspace_dir,
                env=env,
            ) as pty:
                # 1. Done
                t0 = time.monotonic()
                recorder.wait_for(lambda ev: has_codex_event(ev, "Stop"), timeout=15.0)
                items = reqs(recorder.events)
                stop_ev = next((r for r in items if codex_event_name(r) == "Stop"), None)
                has_start = any(r.get("action") == "working_start" and codex_event_name(r) == "UserPromptSubmit" for r in items)
                ce = (stop_ev or {}).get("codexEvent") or {}
                transcript = ce.get("transcriptPath") or ""
                ok = (
                    has_start
                    and stop_ev is not None
                    and "All Codex checks passed." in (ce.get("reply") or "")
                    and ce.get("replyIsQuestion") is False
                    and bool(transcript)
                    and Path(transcript).is_file()
                )
                msg = (
                    "SessionStart -> working_start -> Stop(done) + rollout"
                    if ok
                    else f"has_start={has_start}, stop={ce}"
                )
                results.append(ScenarioResult("done", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                def send_prompt(text: str) -> None:
                    pty.send(text)
                    time.sleep(0.15)
                    pty.send("\r")

                # 2. Question (text ending with ?)
                time.sleep(0.3)
                recorder.clear()
                mock_server.set_responses([text_response("Should I deploy this now?")])
                t0 = time.monotonic()
                send_prompt("Ask me a question")
                recorder.wait_for(lambda ev: has_codex_event(ev, "Stop"), timeout=15.0)
                items = reqs(recorder.events)
                stop_ev = next((r for r in items if codex_event_name(r) == "Stop"), None)
                ce = (stop_ev or {}).get("codexEvent") or {}
                has_start = any(r.get("action") == "working_start" for r in items)
                ok = (
                    has_start
                    and stop_ev is not None
                    and ce.get("replyIsQuestion") is True
                    and "Should I deploy this now?" in (ce.get("reply") or "")
                )
                msg = (
                    "working_start -> Stop(replyIsQuestion=true)"
                    if ok
                    else f"has_start={has_start}, stop={ce}"
                )
                results.append(ScenarioResult("question_text", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                # 3. Approval (escalated exec_command -> PermissionRequest set(approval) -> approve -> PostToolUse -> Stop)
                time.sleep(0.3)
                recorder.clear()
                mock_server.set_responses(
                    [
                        tool_call_response(
                            "exec_command",
                            {
                                "cmd": "echo codex-escalated-ok",
                                "sandbox_permissions": "require_escalated",
                                "justification": "Test escalated approval",
                            },
                        ),
                        text_response("Escalated command done."),
                    ]
                )
                t0 = time.monotonic()
                mark = len(pty.output)
                send_prompt("Run escalated command")
                got_approval = recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=15.0)
                if got_approval:
                    pty.wait_for_output("Yes", timeout=5.0, since=mark)
                    time.sleep(0.25)
                    pty.send("\r")
                    recorder.wait_for(lambda ev: has_codex_event(ev, "Stop"), timeout=15.0)
                items = reqs(recorder.events)
                approval_idx = next((i for i, r in enumerate(items) if r.get("action") == "set" and r.get("status") == "approval"), None)
                resumed = approval_idx is not None and any(
                    r.get("action") == "working_start" and codex_event_name(r) == "PostToolUse"
                    for r in items[approval_idx + 1 :]
                )
                stopped = any(codex_event_name(r) == "Stop" for r in items)
                ok = approval_idx is not None and resumed and stopped
                msg = (
                    "PermissionRequest set(approval) -> PostToolUse working_start -> Stop"
                    if ok
                    else f"got {[(r.get('action'), r.get('status'), codex_event_name(r)) for r in items]}"
                )
                results.append(ScenarioResult("approval_exec_command", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                # 4. Failed API error (401 -> working_start -> PostModelRequest with error, no Stop done)
                time.sleep(0.3)
                recorder.clear()
                mock_server.set_responses([error_response(401, "Invalid mock API key")])
                t0 = time.monotonic()
                send_prompt("Trigger an API error")
                recorder.wait_for(lambda ev: has_codex_event(ev, "PostModelRequest"), timeout=12.0)
                time.sleep(0.3)
                items = reqs(recorder.events)
                has_work = any(r.get("action") == "working_start" for r in items)
                has_post_model = any(codex_event_name(r) == "PostModelRequest" for r in items)
                no_stop_done = not any(codex_event_name(r) == "Stop" for r in items)
                ok = has_work and has_post_model and no_stop_done
                msg = (
                    "working_start -> PostModelRequest (error, no false Stop)"
                    if ok
                    else f"got {[(r.get('action'), codex_event_name(r)) for r in items]}"
                )
                results.append(ScenarioResult("failed_api_error", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                # 5. Interrupt (Esc during slow stream -> Interrupt -> clear)
                time.sleep(0.3)
                recorder.clear()
                mock_server.set_responses([slow_text_response("Should be interrupted", hold_seconds=12.0)])
                t0 = time.monotonic()
                send_prompt("Start slow reply")
                got_work = recorder.wait_for(lambda ev: has_action(ev, "working_start"), timeout=10.0)
                if got_work:
                    time.sleep(0.4)
                    pty.send("\x1b")  # Esc
                    recorder.wait_for(lambda ev: has_codex_event(ev, "Interrupt"), timeout=10.0)
                items = reqs(recorder.events)
                ok = any(r.get("action") == "working_start" for r in items) and any(
                    r.get("action") == "clear" and codex_event_name(r) == "Interrupt" for r in items
                )
                msg = (
                    "working_start -> Esc -> Interrupt clear"
                    if ok
                    else f"expected working_start -> Interrupt clear; got {[(r.get('action'), codex_event_name(r)) for r in items]}"
                )
                results.append(ScenarioResult("interrupt_esc", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                # 6. SessionEnd (/exit -> clear)
                time.sleep(0.4)
                recorder.clear()
                t0 = time.monotonic()
                pty.send("\x15/exit")
                time.sleep(0.2)
                pty.send("\r")
                got_end = recorder.wait_for(lambda ev: has_codex_event(ev, "SessionEnd"), timeout=10.0)
                try:
                    pty.wait_exit(timeout=5.0)
                except subprocess.TimeoutExpired:
                    pass
                items = reqs(recorder.events)
                ok = got_end and any(r.get("action") == "clear" and codex_event_name(r) == "SessionEnd" for r in items)
                msg = (
                    "/exit -> SessionEnd clear"
                    if ok
                    else f"missing SessionEnd clear; got {[(r.get('action'), codex_event_name(r)) for r in items]}"
                )
                results.append(ScenarioResult("session_end_exit", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

        for res in results:
            print(f"  -> {res.name} ... {'PASS' if res.passed else 'FAIL'} ({res.duration_s:.1f}s) - {res.message}", flush=True)

    emit_summary_and_artifacts(
        agent="codex",
        title="OpenAI Codex CLI (`codex`)",
        version=version,
        results=results,
        artifacts_dir=args.artifacts_dir,
    )
    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
