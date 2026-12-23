#!/usr/bin/env python3
"""Live E2E test suite for Antigravity CLI (agy) using a local mock Gemini server and IPC socket recorder.

Zero API keys required. Runs the real `agy` binary + real `hooks/install-agy-hooks.py` + real `agent-status` CLI.
"""

import argparse
import json
import os
import subprocess
import sys
import tempfile
import time
from dataclasses import dataclass, field
from pathlib import Path
from typing import Any, Callable, Optional

SCRIPT_DIR = Path(__file__).resolve().parent
sys.path.insert(0, str(SCRIPT_DIR))

from common import (  # noqa: E402
    REPO_ROOT,
    ScenarioResult,
    assert_working_then_final,
    clean_env,
    detect_version,
    emit_summary_and_artifacts,
    reqs,
    resolve_cli,
)
from mock_gemini import (  # noqa: E402
    MockGeminiServer,
    ScriptedResponse,
    error_response,
    text_response,
    tool_call_response,
)
from socket_recorder import SocketRecorder  # noqa: E402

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
    exit_code: int = 0
    stdout: str = ""
    stderr: str = ""


@dataclass
class Ctx:
    home_dir: Path
    workspace_dir: Path
    outside_dir: Path
    work_dir: Path
    recorder: SocketRecorder
    mock: MockGeminiServer
    cli_path: Path
    project: str = field(init=False)

    def __post_init__(self) -> None:
        self.project = self.workspace_dir.name

    def env(self, **overrides: str) -> dict[str, str]:
        values = {
            "HOME": str(self.home_dir),
            "GEMINI_API_KEY": "mock-e2e-key",
            "GOOGLE_GEMINI_BASE_URL": self.mock.base_url,
            "AGENT_STATUS_SOCKET": str(self.recorder.socket_path),
            **FOCUS_ENV,
            **overrides,
        }
        return clean_env(**values)

    def agy_cmd(self, prompt: str, extra_args: list[str] | None = None, timeout: int = 30) -> list[str]:
        return [
            "agy",
            "--no-server",
            "--settings",
            json.dumps({"modelProvider": "gemini"}),
            "--print-timeout",
            f"{max(5, timeout - 5)}s",
            *(extra_args or []),
            "-p",
            prompt,
        ]

    def run_turn(
        self,
        prompt: str,
        responses: list[ScriptedResponse],
        *,
        extra_args: list[str] | None = None,
        timeout: int = 30,
    ) -> subprocess.CompletedProcess[str]:
        self.mock.set_responses(responses)
        return subprocess.run(
            self.agy_cmd(prompt, extra_args=extra_args, timeout=timeout),
            cwd=str(self.workspace_dir),
            env=self.env(),
            capture_output=True,
            text=True,
            timeout=timeout,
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


def brief(items: list[dict[str, Any]]) -> list[tuple[Any, Any]]:
    return [(r.get("action"), r.get("status")) for r in items]


def assert_no_approval_done(
    events: list[dict[str, Any]], detail_contains: str, *, project: Optional[str] = None
) -> tuple[bool, str]:
    if any(r.get("status") == "approval" for r in reqs(events)):
        return False, f"unexpected approval event in {[r.get('status') for r in reqs(events)]}"
    return assert_working_then_final(events, "agy", "done", detail_contains, project=project, same_conversation=True)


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
        return (
            False,
            f"missing PreToolUse set({status}, delay={delay}, detail~={detail_contains!r}); "
            f"got {[(r.get('action'), r.get('status'), r.get('delaySeconds'), r.get('detail')) for r in items]}",
        )

    conv_id = items[set_idx].get("conversationId")
    cleared = any(
        r.get("action") == "clear" and r.get("status") == status and r.get("conversationId") == conv_id
        for r in items[set_idx + 1 :]
    )
    if not cleared:
        return False, f"missing PostToolUse clear({status}) after set"

    delay_note = f", delay={delay:g}s" if delay is not None else ""
    return True, f"PreToolUse set({status}{delay_note}) -> PostToolUse clear"


# ----------------------------------------------------------------------------------------------------------------------
# Scenarios
# ----------------------------------------------------------------------------------------------------------------------


def scenario_hook_fail_open(ctx: Ctx) -> Outcome:
    """`agent-status hook agy` must print `{}` and exit 0 quickly even when the app (socket) is absent."""
    payload = json.dumps({"hookEventName": "Stop", "conversationId": "fail-open"})
    env = ctx.env(AGENT_STATUS_SOCKET=str(ctx.work_dir / "no-such-dir" / "ipc.sock"))
    for stdin_data, label in ((payload, "valid payload"), ("not json at all", "garbage payload"), ("", "empty stdin")):
        t0 = time.monotonic()
        proc = subprocess.run(
            [str(ctx.cli_path), "hook", "agy"], input=stdin_data, env=env, capture_output=True, text=True, timeout=10
        )
        elapsed = time.monotonic() - t0
        if proc.returncode != 0 or proc.stdout.strip() != "{}" or elapsed > 3.0:
            return Outcome(
                False,
                f"{label}: exit={proc.returncode} stdout={proc.stdout!r} elapsed={elapsed:.1f}s",
                proc.returncode,
                proc.stdout,
                proc.stderr,
            )
    return Outcome(True, "no app running: prints {} and exits 0 for valid/garbage/empty input")


def scenario_done(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn("Run a quick check", [text_response("All checks passed.")])
    ok, msg = assert_working_then_final(
        ctx.recorder.events, "agy", "done", "All checks passed.", project=ctx.project, same_conversation=True
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_question_text(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn("Ask me before deploying", [text_response("Should I deploy this now?")])
    ok, msg = assert_working_then_final(
        ctx.recorder.events, "agy", "question", "Should I deploy this now?", project=ctx.project, same_conversation=True
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_focus_env_forwarded(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn("Check focus env", [text_response("Focus check done.")])
    items = [r for r in reqs(ctx.recorder.events) if r.get("action") in ("working_start", "set")]
    bad = [(r.get("action"), r.get("focus")) for r in items if r.get("focus") != EXPECTED_FOCUS]
    ok = bool(items) and not bad
    msg = (
        "bundleId / itermSessionId / tmuxPane forwarded on every event"
        if ok
        else f"focus mismatch (expected {EXPECTED_FOCUS}): {bad or 'no events'}"
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_sandboxed_command_no_approval(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn(
        "Run echo hello-sandbox",
        [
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
        extra_args=["--sandbox", "--dangerously-skip-permissions"],
    )
    ok, msg = assert_no_approval_done(ctx.recorder.events, "Command finished.", project=ctx.project)
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_in_workspace_write_no_approval(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn(
        "Create hello.txt",
        [
            tool_call_response("write_file", {"Path": str(ctx.workspace_dir / "hello.txt"), "Content": "hello\n"}),
            text_response("Wrote hello.txt."),
        ],
    )
    ok, msg = assert_no_approval_done(ctx.recorder.events, "Wrote hello.txt.", project=ctx.project)
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_in_workspace_read_no_approval(ctx: Ctx) -> Outcome:
    safe_file = ctx.workspace_dir / "notes.txt"
    safe_file.write_text("normal file\n", encoding="utf-8")
    env_example = ctx.workspace_dir / ".env.example"
    env_example.write_text("API_KEY=changeme\n", encoding="utf-8")
    proc = ctx.run_turn(
        "Read notes.txt and .env.example",
        [
            tool_call_response("read_file", {"Path": str(safe_file)}),
            tool_call_response("read_file", {"Path": str(env_example)}),
            text_response("Read safe files."),
        ],
    )
    ok, msg = assert_no_approval_done(ctx.recorder.events, "Read safe files.", project=ctx.project)
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_approval_bypass_sandbox(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn(
        "Run an unsandboxed command",
        [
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
        extra_args=["--sandbox", "--dangerously-skip-permissions"],
    )
    ok, msg = assert_tool_lifecycle(ctx.recorder.events, status="approval", delay=30.0)
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_approval_outside_workspace(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn(
        "Write outside workspace",
        [
            tool_call_response("write_file", {"Path": str(ctx.outside_dir / "outside.txt"), "Content": "outside\n"}),
            text_response("Handled outside write."),
        ],
    )
    ok, msg = assert_tool_lifecycle(
        ctx.recorder.events, status="approval", delay=2.0, detail_contains="Edit outside workspace: outside.txt"
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_approval_read_outside_workspace(ctx: Ctx) -> Outcome:
    secret_file = ctx.outside_dir / "external.txt"
    secret_file.write_text("outside data\n", encoding="utf-8")
    proc = ctx.run_turn(
        "Read outside workspace",
        [
            tool_call_response("read_file", {"Path": str(secret_file)}),
            text_response("Handled outside read."),
        ],
    )
    ok, msg = assert_tool_lifecycle(
        ctx.recorder.events, status="approval", delay=2.0, detail_contains="Read outside workspace: external.txt"
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_approval_protected_env(ctx: Ctx) -> Outcome:
    env_file = ctx.workspace_dir / ".env"
    env_file.write_text("SECRET=123\n", encoding="utf-8")
    proc = ctx.run_turn(
        "Read .env",
        [
            tool_call_response("read_file", {"Path": str(env_file)}),
            text_response("Handled .env read."),
        ],
        extra_args=["--dangerously-skip-permissions"],
    )
    ok, msg = assert_tool_lifecycle(
        ctx.recorder.events, status="approval", delay=2.0, detail_contains="File access: .env"
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_approval_protected_git(ctx: Ctx) -> Outcome:
    git_dir = ctx.workspace_dir / ".git"
    git_dir.mkdir(exist_ok=True)
    git_cfg = git_dir / "config"
    git_cfg.write_text("[core]\n\trepositoryformatversion = 0\n", encoding="utf-8")
    proc = ctx.run_turn(
        "Read .git/config",
        [
            tool_call_response("read_file", {"Path": str(git_cfg)}),
            text_response("Handled .git/config read."),
        ],
        extra_args=["--dangerously-skip-permissions"],
    )
    ok, msg = assert_tool_lifecycle(
        ctx.recorder.events, status="approval", delay=2.0, detail_contains="File access: .git/config"
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_approval_artifact_feedback(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn(
        "Write a plan for review",
        [
            tool_call_response(
                "write_file",
                {
                    "Path": str(ctx.workspace_dir / "plan.md"),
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
    )
    ok, msg = assert_tool_lifecycle(ctx.recorder.events, status="approval", delay=None)
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_question_tool(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn(
        "Ask me a multiple choice question",
        [
            tool_call_response(
                "ask_question",
                {"questions": [{"question": "Which color do you prefer?", "options": ["Red", "Blue"]}]},
            ),
            text_response("Got it."),
        ],
    )
    ok, msg = assert_tool_lifecycle(ctx.recorder.events, status="question", detail_contains="Which color")
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_failed_api_error(ctx: Ctx) -> Outcome:
    proc = ctx.run_turn("Trigger an API failure", [error_response(500, "Simulated upstream failure")])
    ok, msg = assert_working_then_final(
        ctx.recorder.events, "agy", "failed", project=ctx.project, same_conversation=True
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


def scenario_subagent_no_early_done(ctx: Ctx) -> Outcome:
    # 4 model turns: main invokes subagent -> main yields (Stop with fullyIdle=false) ->
    # subagent replies (isSubagent=true, ignored) -> main wakes up and finishes (Stop with fullyIdle=true).
    proc = ctx.run_turn(
        "Spawn a subagent",
        [
            tool_call_response(
                "invoke_subagent",
                {"TypeName": "research", "Role": "Quick Helper", "Prompt": "Say hi and finish."},
            ),
            text_response("Waiting for subagent."),
            text_response("Subagent finished."),
            text_response("Main finished."),
        ],
    )
    items = reqs(ctx.recorder.events)
    sets = [r for r in items if r.get("action") == "set"]
    conv_ids = {r.get("conversationId") for r in items if r.get("conversationId")}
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
        "subagent ran (4 model turns), ignored by isSubagent/fullyIdle, single set(done) at end"
        if ok
        else f"served={served} sets={[(s.get('status'), s.get('detail')) for s in sets]} "
        f"conv_ids={len(conv_ids)} events={brief(items)}"
    )
    return Outcome(ok, msg, proc.returncode, proc.stdout, proc.stderr)


SCENARIOS: list[tuple[str, Callable[[Ctx], Outcome]]] = [
    ("hook_fail_open", scenario_hook_fail_open),
    ("done", scenario_done),
    ("question_text", scenario_question_text),
    ("focus_env_forwarded", scenario_focus_env_forwarded),
    ("sandboxed_command_no_approval", scenario_sandboxed_command_no_approval),
    ("in_workspace_write_no_approval", scenario_in_workspace_write_no_approval),
    ("in_workspace_read_no_approval", scenario_in_workspace_read_no_approval),
    ("approval_bypass_sandbox", scenario_approval_bypass_sandbox),
    ("approval_outside_workspace", scenario_approval_outside_workspace),
    ("approval_read_outside_workspace", scenario_approval_read_outside_workspace),
    ("approval_protected_env", scenario_approval_protected_env),
    ("approval_protected_git", scenario_approval_protected_git),
    ("approval_artifact_feedback", scenario_approval_artifact_feedback),
    ("question_tool", scenario_question_tool),
    ("failed_api_error", scenario_failed_api_error),
    ("subagent_no_early_done", scenario_subagent_no_early_done),
]


def run_scenario(ctx: Ctx, name: str, fn: Callable[[Ctx], Outcome]) -> ScenarioResult:
    ctx.recorder.clear()
    ctx.mock.set_responses([])
    start = time.monotonic()
    try:
        outcome = fn(ctx)
    except subprocess.TimeoutExpired as exc:
        outcome = Outcome(
            False,
            f"timed out after {exc.timeout}s",
            exit_code=-1,
            stdout=exc.stdout.decode("utf-8", errors="replace") if isinstance(exc.stdout, bytes) else (exc.stdout or ""),
            stderr=exc.stderr.decode("utf-8", errors="replace") if isinstance(exc.stderr, bytes) else (exc.stderr or ""),
        )
    except Exception as exc:
        outcome = Outcome(False, f"scenario crashed: {type(exc).__name__}: {exc}", exit_code=-1)

    return ScenarioResult(
        name=name,
        passed=outcome.ok,
        duration_s=time.monotonic() - start,
        message=outcome.message,
        events=ctx.recorder.events,
        exit_code=outcome.exit_code,
        stdout=outcome.stdout,
        stderr=outcome.stderr,
    )


def main() -> int:
    parser = argparse.ArgumentParser(description="Run local-mock E2E tests for agy hooks.")
    parser.add_argument("--cli", help="Path to agent-status binary")
    parser.add_argument("--artifacts-dir", help="Optional directory to write JSON debug artifacts")
    parser.add_argument("--only", action="append", help="Run only the named scenario (repeatable)")
    args = parser.parse_args()

    cli_path = resolve_cli(args.cli)
    version = detect_version(["agy", "--version"])
    print(f"Running agy E2E suite (agy={version}, cli={cli_path})", flush=True)

    selected = [(n, f) for n, f in SCENARIOS if not args.only or n in args.only]
    if args.only and len(selected) != len(set(args.only)):
        print(f"Unknown scenario(s) in --only; known: {[n for n, _ in SCENARIOS]}", file=sys.stderr)
        return 2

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

        with SocketRecorder(Path(sock_tmp) / "ipc.sock") as recorder, MockGeminiServer() as mock_server:
            ctx = Ctx(
                home_dir=home_dir,
                workspace_dir=workspace_dir,
                outside_dir=outside_dir,
                work_dir=work_path,
                recorder=recorder,
                mock=mock_server,
                cli_path=cli_path,
            )
            results: list[ScenarioResult] = []
            for name, fn in selected:
                print(f"  -> {name} ...", end=" ", flush=True)
                res = run_scenario(ctx, name, fn)
                results.append(res)
                print(f"{'PASS' if res.passed else 'FAIL'} ({res.duration_s:.1f}s) - {res.message}", flush=True)

    emit_summary_and_artifacts(
        agent="agy",
        title="Antigravity (`agy`)",
        version=version,
        results=results,
        artifacts_dir=args.artifacts_dir,
    )
    return 0 if all(r.passed for r in results) else 1


if __name__ == "__main__":
    raise SystemExit(main())
