#!/usr/bin/env python3
"""Live E2E test suite for OpenCode V2 using a local mock OpenAI server and IPC socket recorder.

Zero API keys required. Runs the real `opencode` binary + real `scripts/install-opencode-plugin.sh` + real `agent-status` CLI.
"""

import argparse
import json
import os
import socket
import subprocess
import sys
import tempfile
import time
import urllib.error
import urllib.request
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


def free_port() -> int:
    with socket.socket(socket.AF_INET, socket.SOCK_STREAM) as s:
        s.bind(("127.0.0.1", 0))
        return int(s.getsockname()[1])


def has_status(events: list[dict[str, Any]], status: str) -> bool:
    return any(e["request"].get("action") == "set" and e["request"].get("status") == status for e in events)


def has_action(events: list[dict[str, Any]], action: str) -> bool:
    return any(e["request"].get("action") == action for e in events)


def wait_server_ready(url: str, timeout: float = 15.0) -> bool:
    deadline = time.monotonic() + timeout
    while time.monotonic() < deadline:
        try:
            with urllib.request.urlopen(url, timeout=1.0):
                return True
        except urllib.error.HTTPError:
            return True
        except Exception:
            time.sleep(0.15)
    return False


def install_opencode_plugin(home_dir: Path, xdg_cfg: Path, cli_path: Path) -> None:
    installer = REPO_ROOT / "scripts" / "install-opencode-plugin.sh"
    env = dict(os.environ, HOME=str(home_dir), XDG_CONFIG_HOME=str(xdg_cfg), AGENT_STATUS_CLI=str(cli_path))
    res = subprocess.run(["bash", str(installer)], env=env, capture_output=True, text=True, timeout=15)
    if res.returncode != 0:
        raise RuntimeError(f"install-opencode-plugin.sh failed ({res.returncode}): {res.stderr or res.stdout}")


def run_opencode_cmd(server_url: str, prompt: str, *, workspace_dir: Path, env: dict[str, str], timeout: int = 20) -> subprocess.CompletedProcess[str]:
    return subprocess.run(
        ["opencode", "run", "--server", server_url, "--model", "openai/gpt-4o-mini", prompt],
        cwd=str(workspace_dir),
        env=env,
        capture_output=True,
        text=True,
        timeout=timeout,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for OpenCode V2 plugin.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    version = detect_version(["opencode", "--version"])
    print(f"Running opencode E2E suite (opencode={version}, cli={cli_path})", flush=True)

    with (
        tempfile.TemporaryDirectory(prefix="as-e2e-oc-") as work_tmp,
        tempfile.TemporaryDirectory(dir="/tmp", prefix="as-e2e-sock-") as sock_tmp,
    ):
        work_path = Path(work_tmp).resolve()
        home_dir = work_path / "home"
        xdg_cfg = work_path / "xdg_config"
        xdg_data = work_path / "xdg_data"
        xdg_cache = work_path / "xdg_cache"
        workspace_dir = work_path / "workspace"
        for d in (home_dir, xdg_cfg, xdg_data, xdg_cache, workspace_dir):
            d.mkdir(parents=True)

        install_opencode_plugin(home_dir, xdg_cfg, cli_path)

        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockOpenAIServer("gpt-4o-mini") as mock_server:
            (xdg_cfg / "opencode" / "opencode.json").write_text(
                json.dumps(
                    {
                        "provider": {
                            "openai": {
                                "options": {"baseURL": mock_server.base_url, "apiKey": "sk-mock-e2e-key"},
                                "models": {"gpt-4o-mini": {"name": "GPT-4o Mini"}},
                            }
                        },
                        "permission": {"shell": "ask"},
                        "model": "openai/gpt-4o-mini",
                    }
                ),
                encoding="utf-8",
            )

            env = clean_env(
                HOME=str(home_dir),
                XDG_CONFIG_HOME=str(xdg_cfg),
                XDG_DATA_HOME=str(xdg_data),
                XDG_CACHE_HOME=str(xdg_cache),
                AGENT_STATUS_CLI=str(cli_path),
                AGENT_STATUS_SOCKET=str(recorder.socket_path),
                OPENAI_API_KEY="sk-mock-e2e-key",
                OPENCODE_PASSWORD="mock-e2e-password",
            )
            # Strip terminal env from the server process (matches real background service behavior)
            server_env = dict(env)
            for key in ("TERM_PROGRAM", "__CFBundleIdentifier", "ITERM_SESSION_ID", "TERM_SESSION_ID", "TMUX_PANE"):
                server_env.pop(key, None)

            port = free_port()
            server_url = f"http://127.0.0.1:{port}"
            server_proc = subprocess.Popen(
                ["opencode", "serve", "--hostname", "127.0.0.1", "--port", str(port)],
                cwd=str(workspace_dir),
                env=server_env,
                stdout=subprocess.PIPE,
                stderr=subprocess.PIPE,
                text=True,
            )

            results: list[ScenarioResult] = []
            try:
                if not wait_server_ready(server_url, timeout=15.0):
                    raise RuntimeError(f"opencode serve failed to start on {server_url}")

                # 1. Done (run without TUI -> focus must be empty!)
                recorder.clear()
                mock_server.set_responses([text_response("All OpenCode checks passed.")])
                t0 = time.monotonic()
                proc = run_opencode_cmd(server_url, "Run a quick check", workspace_dir=workspace_dir, env=env)
                recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=10.0)
                ok, msg = assert_working_then_final(recorder.events, "opencode", "done", "All OpenCode checks passed.")
                if ok and reqs(recorder.events)[-1].get("focus"):
                    ok, msg = False, f"expected empty focus for non-TUI run, got {reqs(recorder.events)[-1].get('focus')}"
                results.append(ScenarioResult("done", ok, time.monotonic() - t0, msg, recorder.events, proc.returncode, proc.stdout, proc.stderr))

                # 2. Question (text ending with ?)
                recorder.clear()
                mock_server.set_responses([text_response("Should I deploy this now?")])
                t0 = time.monotonic()
                proc = run_opencode_cmd(server_url, "Ask me a question", workspace_dir=workspace_dir, env=env)
                recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=10.0)
                ok, msg = assert_working_then_final(recorder.events, "opencode", "question", "Should I deploy this now?")
                results.append(ScenarioResult("question_text", ok, time.monotonic() - t0, msg, recorder.events, proc.returncode, proc.stdout, proc.stderr))

                # 3. Failed API error (fast errors may coalesce working_start + failed into a single set(failed))
                recorder.clear()
                mock_server.set_responses([error_response(401, "Invalid mock API key")])
                t0 = time.monotonic()
                proc = run_opencode_cmd(server_url, "Trigger an error", workspace_dir=workspace_dir, env=env)
                recorder.wait_for(lambda ev: has_status(ev, "failed"), timeout=10.0)
                items = reqs(recorder.events)
                final = items[-1] if items else {}
                ok = (
                    final.get("action") == "set"
                    and final.get("status") == "failed"
                    and final.get("agent") == "opencode"
                    and "Invalid mock API key" in (final.get("detail") or "")
                )
                msg = "set(failed) with error detail" if ok else f"expected set(failed); got {items}"
                results.append(ScenarioResult("failed_api_error", ok, time.monotonic() - t0, msg, recorder.events, proc.returncode, proc.stdout, proc.stderr))

                tui_env = dict(
                    env,
                    TERM_PROGRAM="iTerm.app",
                    __CFBundleIdentifier="com.googlecode.iterm2",
                    ITERM_SESSION_ID="w0t0p0:E2E-OPENCODE-FOCUS",
                )

                # 4. TUI focus binding (tui.ts RPC agent-status.bind -> ITERM_SESSION_ID reaches Done event)
                recorder.clear()
                mock_server.set_responses([text_response("TUI bound reply.")])
                t0 = time.monotonic()
                with PtySession(["opencode", "--server", server_url, "-p", "Say bound", str(workspace_dir)], cwd=workspace_dir, env=tui_env) as pty:
                    recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
                    items = reqs(recorder.events)
                    ok, msg = assert_working_then_final(recorder.events, "opencode", "done", "TUI bound reply.")
                    if ok:
                        focus = items[-1].get("focus") or {}
                        if focus.get("itermSessionId") == "w0t0p0:E2E-OPENCODE-FOCUS":
                            msg = "TUI RPC bound ITERM_SESSION_ID -> set(done)"
                        else:
                            ok = False
                            msg = f"missing bound itermSessionId; focus={focus}"
                    results.append(ScenarioResult("tui_focus_bind", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                # 5. Approval (shell permission.asked -> set(approval) -> approve -> set(done))
                recorder.clear()
                mock_server.set_responses(
                    [
                        tool_call_response("shell", {"command": "echo opencode-approved"}),
                        text_response("Shell approved."),
                    ]
                )
                t0 = time.monotonic()
                with PtySession(["opencode", "--server", server_url, "-p", "Run shell command", str(workspace_dir)], cwd=workspace_dir, env=tui_env) as pty:
                    got_approval = recorder.wait_for(lambda ev: has_status(ev, "approval"), timeout=15.0)
                    if got_approval:
                        time.sleep(0.3)
                        pty.send("\r")  # Confirm allow once
                        recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
                    items = reqs(recorder.events)
                    approval_idx = next((i for i, r in enumerate(items) if r.get("action") == "set" and r.get("status") == "approval"), None)
                    finished = bool(items) and items[-1].get("status") == "done"
                    ok = approval_idx is not None and finished
                    msg = (
                        "permission.asked set(approval) -> approve -> set(done)"
                        if ok
                        else f"got {[(r.get('action'), r.get('status')) for r in items]}"
                    )
                    results.append(ScenarioResult("approval_shell", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                # 6. Question tool (form.created -> set(question) with question detail, no approval flash)
                recorder.clear()
                mock_server.set_responses(
                    [
                        tool_call_response(
                            "question",
                            {
                                "questions": [
                                    {
                                        "question": "Which color do you prefer?",
                                        "header": "Color",
                                        "options": [
                                            {"label": "Red", "description": "Warm"},
                                            {"label": "Blue", "description": "Cool"},
                                        ],
                                    }
                                ]
                            },
                        ),
                        text_response("Color noted."),
                    ]
                )
                t0 = time.monotonic()
                with PtySession(["opencode", "--server", server_url, "-p", "Ask color", str(workspace_dir)], cwd=workspace_dir, env=tui_env) as pty:
                    got_q = recorder.wait_for(lambda ev: has_status(ev, "question"), timeout=15.0)
                    if got_q:
                        time.sleep(0.3)
                        pty.send("\r")  # Answer first option
                        recorder.wait_for(lambda ev: has_status(ev, "done"), timeout=15.0)
                    items = reqs(recorder.events)
                    flashed_approval = any(r.get("status") == "approval" for r in items)
                    q_ev = next(
                        (r for r in items if r.get("action") == "set" and r.get("status") == "question" and "Which color" in (r.get("detail") or "")),
                        None,
                    )
                    ok = q_ev is not None and not flashed_approval
                    msg = (
                        "form.created -> set(question) with question detail"
                        if ok
                        else f"flashed_approval={flashed_approval}, events={[(r.get('action'), r.get('status'), r.get('detail')) for r in items]}"
                    )
                    results.append(ScenarioResult("question_tool", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

                # 7. Interrupt (Esc during slow stream -> session.execution.interrupted -> clear)
                recorder.clear()
                mock_server.set_responses([slow_text_response("Should be interrupted", hold_seconds=12.0)])
                t0 = time.monotonic()
                with PtySession(["opencode", "--server", server_url, "-p", "Start slow reply", str(workspace_dir)], cwd=workspace_dir, env=tui_env) as pty:
                    got_work = recorder.wait_for(lambda ev: has_action(ev, "working_start"), timeout=10.0)
                    if got_work:
                        time.sleep(0.4)
                        pty.send("\x1b")  # Esc (double-Esc cancels in OpenCode TUI)
                        time.sleep(0.15)
                        pty.send("\x1b")
                        recorder.wait_for(lambda ev: has_action(ev, "clear"), timeout=10.0)
                    items = reqs(recorder.events)
                    ok = any(r.get("action") == "working_start" for r in items) and any(r.get("action") == "clear" for r in items)
                    msg = (
                        "working_start -> Esc -> clear"
                        if ok
                        else f"expected working_start -> clear; got {[(r.get('action'), r.get('status')) for r in items]}"
                    )
                    results.append(ScenarioResult("interrupt_esc", ok, time.monotonic() - t0, msg, recorder.events, stdout=pty.output))

            finally:
                server_proc.terminate()
                try:
                    server_proc.wait(timeout=5.0)
                except subprocess.TimeoutExpired:
                    server_proc.kill()

        for res in results:
            print(f"  -> {res.name} ... {'PASS' if res.passed else 'FAIL'} ({res.duration_s:.1f}s) - {res.message}", flush=True)

    emit_summary_and_artifacts(
        agent="opencode",
        title="OpenCode V2 (`opencode`)",
        version=version,
        results=results,
        artifacts_dir=args.artifacts_dir,
    )
    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
