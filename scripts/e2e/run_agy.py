#!/usr/bin/env python3
"""Live E2E test suite for Antigravity CLI (agy) using a local mock Gemini server and IPC socket recorder.

Zero API keys required. Runs the real `agy` binary + real `hooks/install-agy-hooks.py` + real `agent-status` CLI.
"""

import argparse
import json
import os
import shutil
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Optional

SCRIPT_DIR = Path(__file__).resolve().parent
REPO_ROOT = SCRIPT_DIR.parent.parent
sys.path.insert(0, str(SCRIPT_DIR))

from mock_gemini import MockGeminiServer, ScriptedResponse, error_response, text_response, tool_call_response  # noqa: E402
from socket_recorder import SocketRecorder  # noqa: E402

PROXY_VARS = ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy")


@dataclass
class Scenario:
    name: str
    responses: list[ScriptedResponse]
    prompt: str
    check: Callable[[list[dict[str, Any]]], tuple[bool, str]]
    extra_args: list[str] = field(default_factory=list)


@dataclass
class ScenarioResult:
    name: str
    passed: bool
    duration_s: float
    message: str
    events: list[dict[str, Any]]
    exit_code: int
    stdout: str
    stderr: str


def detect_agy_version() -> str:
    try:
        res = subprocess.run(["agy", "--version"], capture_output=True, text=True, timeout=10)
        out = (res.stdout or res.stderr).strip()
        return out.splitlines()[0] if out else "unknown"
    except Exception as exc:
        return f"error: {exc}"


def resolve_cli(cli_arg: Optional[str]) -> Path:
    if cli_arg:
        path = Path(cli_arg).expanduser()
        if path.is_file() and os.access(path, os.X_OK):
            return path.resolve()
        raise FileNotFoundError(f"Explicit --cli path is not an executable file: {path}")

    for path in (REPO_ROOT / "dist" / "agent-status", Path.home() / ".local" / "bin" / "agent-status"):
        if path.is_file() and os.access(path, os.X_OK):
            return path.resolve()
    which = shutil.which("agent-status")
    if which:
        return Path(which).resolve()
    raise FileNotFoundError(
        "Could not find executable 'agent-status' binary. Run `make build` or pass --cli /path/to/agent-status."
    )


def install_agy_hooks(home_dir: Path, cli_path: Path) -> None:
    installer = REPO_ROOT / "hooks" / "install-agy-hooks.py"
    env = dict(os.environ, HOME=str(home_dir))
    res = subprocess.run(
        [sys.executable, str(installer), str(cli_path)],
        env=env,
        capture_output=True,
        text=True,
        timeout=15,
    )
    if res.returncode != 0:
        raise RuntimeError(f"install-agy-hooks.py failed ({res.returncode}): {res.stderr or res.stdout}")


def run_agy_turn(
    *,
    home_dir: Path,
    workspace_dir: Path,
    socket_path: Path,
    mock_url: str,
    prompt: str,
    extra_args: list[str],
    timeout: int = 30,
) -> subprocess.CompletedProcess[str]:
    env = os.environ.copy()
    for var in PROXY_VARS:
        env.pop(var, None)
    env["NO_PROXY"] = "127.0.0.1,localhost"
    env["HOME"] = str(home_dir)
    env["GEMINI_API_KEY"] = "mock-e2e-key"
    env["GOOGLE_GEMINI_BASE_URL"] = mock_url
    env["AGENT_STATUS_SOCKET"] = str(socket_path)
    cmd = [
        "agy",
        "--no-server",
        "--settings",
        json.dumps({"modelProvider": "gemini"}),
        "--print-timeout",
        f"{max(5, timeout - 5)}s",
        *extra_args,
        "-p",
        prompt,
    ]
    return subprocess.run(cmd, cwd=str(workspace_dir), env=env, capture_output=True, text=True, timeout=timeout)


def reqs(events: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [e["request"] for e in events]


def assert_working_then_final(
    events: list[dict[str, Any]],
    expected_status: str,
    detail_contains: Optional[str] = None,
) -> tuple[bool, str]:
    items = reqs(events)
    if not items:
        return False, "no IPC events received"

    if not any(r.get("action") == "working_start" and r.get("agent") == "agy" for r in items):
        return False, f"missing working_start; got {[r.get('action') for r in items]}"

    final = items[-1]
    if final.get("action") != "set" or final.get("status") != expected_status:
        return False, f"expected final set({expected_status}), got {final.get('action')}({final.get('status')})"
    if final.get("agent") != "agy":
        return False, f"expected agent='agy', got {final.get('agent')!r}"
    if not final.get("conversationId"):
        return False, "missing conversationId on final event"
    if detail_contains is not None and detail_contains not in (final.get("detail") or ""):
        return False, f"expected detail containing {detail_contains!r}, got {final.get('detail')!r}"

    return True, f"working_start -> set({expected_status})"


def assert_no_approval_done(events: list[dict[str, Any]], detail_contains: str) -> tuple[bool, str]:
    if any(r.get("status") == "approval" for r in reqs(events)):
        return False, f"unexpected approval event in {[r.get('status') for r in reqs(events)]}"
    return assert_working_then_final(events, "done", detail_contains)


def assert_tool_lifecycle(
    events: list[dict[str, Any]],
    *,
    status: str,
    delay: Optional[float] = None,
    detail_contains: Optional[str] = None,
) -> tuple[bool, str]:
    items = reqs(events)
    set_idx = next(
        (
            i
            for i, r in enumerate(items)
            if r.get("action") == "set"
            and r.get("status") == status
            and r.get("delaySeconds") == delay
            and (detail_contains is None or detail_contains in (r.get("detail") or ""))
        ),
        None,
    )
    if set_idx is None:
        return False, f"missing PreToolUse set({status}, delay={delay})"

    conv_id = items[set_idx].get("conversationId")
    cleared = any(
        r.get("action") == "clear" and r.get("status") == status and r.get("conversationId") == conv_id
        for r in items[set_idx + 1 :]
    )
    if not cleared:
        return False, f"missing PostToolUse clear({status}) after set"

    delay_note = f", delay={delay:g}s" if delay is not None else ""
    return True, f"PreToolUse set({status}{delay_note}) -> PostToolUse clear"


def build_scenarios(workspace_dir: Path, outside_dir: Path) -> list[Scenario]:
    return [
        Scenario(
            name="done",
            responses=[text_response("All checks passed.")],
            prompt="Run a quick check",
            check=lambda ev: assert_working_then_final(ev, "done", "All checks passed."),
        ),
        Scenario(
            name="question_text",
            responses=[text_response("Should I deploy this now?")],
            prompt="Ask me before deploying",
            check=lambda ev: assert_working_then_final(ev, "question", "Should I deploy this now?"),
        ),
        Scenario(
            name="sandboxed_command_no_approval",
            responses=[
                tool_call_response(
                    "run_command",
                    {
                        "CommandLine": "echo hello-sandbox",
                        "BypassSandbox": False,
                        "WaitMsBeforeAsync": 5000,
                        "toolSummary": "Echo hello",
                    },
                ),
                text_response("Command finished."),
            ],
            prompt="Run echo hello-sandbox",
            check=lambda ev: assert_no_approval_done(ev, "Command finished."),
            extra_args=["--sandbox", "--dangerously-skip-permissions"],
        ),
        Scenario(
            name="in_workspace_write_no_approval",
            responses=[
                tool_call_response(
                    "write_file",
                    {"Path": str(workspace_dir / "hello.txt"), "Content": "hello\n"},
                ),
                text_response("Wrote hello.txt."),
            ],
            prompt="Create hello.txt",
            check=lambda ev: assert_no_approval_done(ev, "Wrote hello.txt."),
        ),
        Scenario(
            name="approval_bypass_sandbox",
            responses=[
                tool_call_response(
                    "run_command",
                    {
                        "CommandLine": "echo bypass-test",
                        "BypassSandbox": True,
                        "WaitMsBeforeAsync": 5000,
                        "toolSummary": "Bypass sandbox test",
                    },
                ),
                text_response("Handled bypass."),
            ],
            prompt="Run an unsandboxed command",
            check=lambda ev: assert_tool_lifecycle(ev, status="approval", delay=10.0),
            extra_args=["--sandbox", "--dangerously-skip-permissions"],
        ),
        Scenario(
            name="approval_outside_workspace",
            responses=[
                tool_call_response(
                    "write_file",
                    {"Path": str(outside_dir / "outside.txt"), "Content": "outside\n"},
                ),
                text_response("Handled outside write."),
            ],
            prompt="Write outside workspace",
            check=lambda ev: assert_tool_lifecycle(ev, status="approval", delay=2.0),
        ),
        Scenario(
            name="approval_artifact_feedback",
            responses=[
                tool_call_response(
                    "write_file",
                    {
                        "Path": str(workspace_dir / "plan.md"),
                        "Content": "# Plan\n",
                        "ArtifactMetadata": {
                            "Summary": "Plan for review",
                            "UserFacing": True,
                            "RequestFeedback": True,
                        },
                    },
                ),
                text_response("Plan written."),
            ],
            prompt="Write a plan for review",
            check=lambda ev: assert_tool_lifecycle(ev, status="approval", delay=None),
        ),
        Scenario(
            name="question_tool",
            responses=[
                tool_call_response(
                    "ask_question",
                    {"questions": [{"question": "Which color do you prefer?", "options": ["Red", "Blue"]}]},
                ),
                text_response("Got it."),
            ],
            prompt="Ask me a multiple choice question",
            check=lambda ev: assert_tool_lifecycle(ev, status="question", detail_contains="Which color"),
        ),
        Scenario(
            name="failed_api_error",
            responses=[error_response(500, "Simulated upstream failure")],
            prompt="Trigger an API failure",
            check=lambda ev: assert_working_then_final(ev, "failed"),
        ),
    ]


def run_scenario(
    scenario: Scenario,
    *,
    home_dir: Path,
    workspace_dir: Path,
    recorder: SocketRecorder,
    mock_server: MockGeminiServer,
    timeout: int = 30,
) -> ScenarioResult:
    recorder.clear()
    mock_server.set_responses(scenario.responses)
    start = time.monotonic()
    try:
        proc = run_agy_turn(
            home_dir=home_dir,
            workspace_dir=workspace_dir,
            socket_path=recorder.socket_path,
            mock_url=mock_server.base_url,
            prompt=scenario.prompt,
            extra_args=scenario.extra_args,
            timeout=timeout,
        )
        events = recorder.events
        ok, msg = scenario.check(events)
        return ScenarioResult(
            name=scenario.name,
            passed=ok,
            duration_s=time.monotonic() - start,
            message=msg,
            events=events,
            exit_code=proc.returncode,
            stdout=proc.stdout,
            stderr=proc.stderr,
        )
    except subprocess.TimeoutExpired as exc:
        return ScenarioResult(
            name=scenario.name,
            passed=False,
            duration_s=time.monotonic() - start,
            message=f"timed out after {timeout}s",
            events=recorder.events,
            exit_code=-1,
            stdout=exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or ""),
            stderr=exc.stderr.decode("utf-8", errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or ""),
        )


def build_summary_markdown(version: str, results: list[ScenarioResult]) -> str:
    lines = [
        f"### E2E: Antigravity (`agy` `{version}`)",
        "",
        "| Scenario | Result | Duration | Notes |",
        "| --- | --- | --- | --- |",
    ]
    for r in results:
        badge = "✅ Pass" if r.passed else "❌ Fail"
        note = r.message.replace("|", "\\|").replace("\n", " ")
        if len(note) > 120:
            note = note[:117] + "..."
        lines.append(f"| `{r.name}` | {badge} | {r.duration_s:.1f}s | {note} |")
    lines.append("")
    return "\n".join(lines)


def write_artifacts(out_dir: Path, version: str, results: list[ScenarioResult]) -> None:
    out_dir.mkdir(parents=True, exist_ok=True)
    report = {
        "agent": "agy",
        "version": version,
        "results": [
            {
                "name": r.name,
                "passed": r.passed,
                "duration_s": round(r.duration_s, 3),
                "message": r.message,
                "exit_code": r.exit_code,
                "events": r.events,
                "stdout": r.stdout,
                "stderr": r.stderr[-2000:],
            }
            for r in results
        ],
    }
    (out_dir / "agy-e2e-report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for agy hooks.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    version = detect_agy_version()
    print(f"Running agy E2E suite (agy={version}, cli={cli_path})", flush=True)

    # Keep only the socket under /tmp (<104-byte sun_path limit); workspace/outside stay outside /tmp
    # because AgyHookProcessor intentionally exempts /tmp from outside-workspace approval checks.
    with (
        tempfile.TemporaryDirectory(prefix="as-e2e-work-") as work_tmp,
        tempfile.TemporaryDirectory(dir="/tmp", prefix="as-e2e-sock-") as sock_tmp,
    ):
        work_path = Path(work_tmp).resolve()
        home_dir = work_path / "home"
        workspace_dir = work_path / "workspace"
        outside_dir = work_path / "outside"
        home_dir.mkdir()
        workspace_dir.mkdir()
        outside_dir.mkdir()

        install_agy_hooks(home_dir, cli_path)
        scenarios = build_scenarios(workspace_dir, outside_dir)

        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockGeminiServer() as mock_server:
            results: list[ScenarioResult] = []
            for scenario in scenarios:
                print(f"  -> {scenario.name} ...", end=" ", flush=True)
                res = run_scenario(
                    scenario,
                    home_dir=home_dir,
                    workspace_dir=workspace_dir,
                    recorder=recorder,
                    mock_server=mock_server,
                )
                results.append(res)
                print(f"{'PASS' if res.passed else 'FAIL'} ({res.duration_s:.1f}s) - {res.message}", flush=True)

    summary_md = build_summary_markdown(version, results)
    print("\n" + summary_md, flush=True)

    summary_file = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_file:
        with open(summary_file, "a", encoding="utf-8") as fh:
            fh.write(summary_md + "\n")

    if args.artifacts_dir:
        write_artifacts(Path(args.artifacts_dir), version, results)

    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
