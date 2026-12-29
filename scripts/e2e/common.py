#!/usr/bin/env python3
"""Shared helpers for AgentStatus local-mock E2E test suites."""

import contextlib
import fcntl
import json
import os
import pty
import select
import shutil
import signal
import struct
import subprocess
import termios
import threading
import time
from dataclasses import dataclass
from pathlib import Path
from typing import Any, Optional

REPO_ROOT = Path(__file__).resolve().parent.parent.parent
PROXY_VARS = ("HTTP_PROXY", "HTTPS_PROXY", "ALL_PROXY", "http_proxy", "https_proxy", "all_proxy")


@dataclass
class ScenarioResult:
    name: str
    passed: bool
    duration_s: float
    message: str
    events: list[dict[str, Any]]
    exit_code: int = 0
    stdout: str = ""
    stderr: str = ""


def detect_version(cmd: list[str]) -> str:
    try:
        res = subprocess.run(cmd, capture_output=True, text=True, timeout=10)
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


def clean_env(base: Optional[dict[str, str]] = None, **overrides: str) -> dict[str, str]:
    env = dict(os.environ if base is None else base)
    for var in PROXY_VARS:
        env.pop(var, None)
    env["NO_PROXY"] = "127.0.0.1,localhost"
    env.update(overrides)
    return env


def reqs(events: list[dict[str, Any]]) -> list[dict[str, Any]]:
    return [e["request"] for e in events]


def assert_working_then_final(
    events: list[dict[str, Any]],
    agent: str,
    expected_status: str,
    detail_contains: Optional[str] = None,
    *,
    project: Optional[str] = None,
    same_conversation: bool = False,
) -> tuple[bool, str]:
    """Check working_start then a final set(). With `same_conversation`, every working_start / set must share one
    conversationId (a different id would leave the Working light stuck). `project` pins the final event's project."""
    items = reqs(events)
    if not items:
        return False, "no IPC events received"

    if not any(r.get("action") == "working_start" and r.get("agent") == agent for r in items):
        return False, f"missing working_start; got {[r.get('action') for r in items]}"

    final = items[-1]
    if final.get("action") != "set" or final.get("status") != expected_status:
        return False, f"expected final set({expected_status}), got {final.get('action')}({final.get('status')})"
    if final.get("agent") != agent:
        return False, f"expected agent={agent!r}, got {final.get('agent')!r}"
    if not final.get("conversationId"):
        return False, "missing conversationId on final event"
    if project is not None and final.get("project") != project:
        return False, f"expected project={project!r}, got {final.get('project')!r}"
    if same_conversation:
        ids = {r.get("conversationId") for r in items if r.get("action") in ("working_start", "set")}
        if ids != {final.get("conversationId")}:
            return False, f"conversationId differs between working_start and set: {sorted(map(str, ids))}"
    if detail_contains is not None and detail_contains not in (final.get("detail") or ""):
        return False, f"expected detail containing {detail_contains!r}, got {final.get('detail')!r}"

    return True, f"working_start -> set({expected_status})"


def build_summary_markdown(title: str, version: str, results: list[ScenarioResult]) -> str:
    lines = [
        f"### E2E: {title} (`{version}`)",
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


def emit_summary_and_artifacts(
    *,
    agent: str,
    title: str,
    version: str,
    results: list[ScenarioResult],
    artifacts_dir: Optional[str],
) -> None:
    summary_md = build_summary_markdown(title, version, results)
    print("\n" + summary_md, flush=True)

    summary_file = os.environ.get("GITHUB_STEP_SUMMARY")
    if summary_file:
        with open(summary_file, "a", encoding="utf-8") as fh:
            fh.write(summary_md + "\n")

    if artifacts_dir:
        out_dir = Path(artifacts_dir)
        out_dir.mkdir(parents=True, exist_ok=True)
        report = {
            "agent": agent,
            "version": version,
            "results": [
                {
                    "name": r.name,
                    "passed": r.passed,
                    "duration_s": round(r.duration_s, 3),
                    "message": r.message,
                    "exit_code": r.exit_code,
                    "events": r.events,
                    "stdout": r.stdout[-4000:],
                    "stderr": r.stderr[-2000:],
                }
                for r in results
            ],
        }
        (out_dir / f"{agent}-e2e-report.json").write_text(json.dumps(report, indent=2) + "\n", encoding="utf-8")


class PtySession:
    """Minimal stdlib PTY runner for driving interactive terminal agents without external deps."""

    def __init__(
        self,
        cmd: list[str],
        *,
        cwd: Path,
        env: dict[str, str],
        cols: int = 120,
        rows: int = 40,
    ):
        self.cmd = cmd
        self.cwd = cwd
        self.env = env
        self.cols = cols
        self.rows = rows
        self._master_fd: Optional[int] = None
        self._proc: Optional[subprocess.Popen[bytes]] = None
        self._buf = bytearray()
        self._lock = threading.Lock()
        self._stop = threading.Event()
        self._reader: Optional[threading.Thread] = None

    def start(self) -> None:
        master_fd, slave_fd = pty.openpty()
        winsize = struct.pack("HHHH", self.rows, self.cols, 0, 0)
        fcntl.ioctl(slave_fd, termios.TIOCSWINSZ, winsize)

        env = dict(self.env)
        env.setdefault("TERM", "xterm-256color")

        self._proc = subprocess.Popen(
            self.cmd,
            cwd=str(self.cwd),
            env=env,
            stdin=slave_fd,
            stdout=slave_fd,
            stderr=slave_fd,
            close_fds=True,
            start_new_session=True,
        )
        os.close(slave_fd)
        self._master_fd = master_fd
        self._reader = threading.Thread(target=self._read_loop, name="pty-reader", daemon=True)
        self._reader.start()

    def _read_loop(self) -> None:
        assert self._master_fd is not None
        while not self._stop.is_set():
            try:
                ready, _, _ = select.select([self._master_fd], [], [], 0.1)
            except (OSError, ValueError):
                break
            if not ready:
                if self._proc is not None and self._proc.poll() is not None:
                    break
                continue
            try:
                chunk = os.read(self._master_fd, 4096)
            except OSError:
                break
            if not chunk:
                break
            # Answer terminal Device Status Report (cursor position query) so TUIs don't stall waiting for a terminal.
            if b"\x1b[6n" in chunk:
                try:
                    os.write(self._master_fd, b"\x1b[1;1R")
                except OSError:
                    pass
            with self._lock:
                self._buf.extend(chunk)

    @property
    def output(self) -> str:
        with self._lock:
            return self._buf.decode("utf-8", errors="replace")

    def send(self, data: str | bytes) -> None:
        assert self._master_fd is not None
        raw = data.encode("utf-8") if isinstance(data, str) else data
        os.write(self._master_fd, raw)

    @contextlib.contextmanager
    def buffered_input(self):
        """Queue terminal input while the child is paused to exercise delayed TUI reads."""
        assert self._proc is not None
        self._proc.send_signal(signal.SIGSTOP)
        try:
            _, status = os.waitpid(self._proc.pid, os.WUNTRACED)
            if not os.WIFSTOPPED(status):
                raise RuntimeError("PTY process exited before input could be buffered")
            yield
        finally:
            self._proc.send_signal(signal.SIGCONT)

    def wait_for_output(self, substring: str, timeout: float = 15.0, since: int = 0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if substring in self.output[since:]:
                return True
            if self._proc is not None and self._proc.poll() is not None:
                return substring in self.output[since:]
            time.sleep(0.05)
        return False

    def wait_exit(self, timeout: float = 10.0) -> int:
        assert self._proc is not None
        return self._proc.wait(timeout=timeout)

    def close(self) -> None:
        # Keep draining the PTY until the child is gone: a TUI that blocks writing its exit output ignores SIGTERM.
        if self._proc is not None and self._proc.poll() is None:
            try:
                os.killpg(os.getpgid(self._proc.pid), signal.SIGTERM)
            except OSError:
                pass
            try:
                self._proc.wait(timeout=3.0)
            except subprocess.TimeoutExpired:
                try:
                    os.killpg(os.getpgid(self._proc.pid), signal.SIGKILL)
                except OSError:
                    pass
                try:
                    self._proc.wait(timeout=2.0)
                except subprocess.TimeoutExpired:
                    pass
        self._stop.set()
        if self._reader is not None:
            self._reader.join(timeout=1.0)
        if self._master_fd is not None:
            try:
                os.close(self._master_fd)
            except OSError:
                pass
            self._master_fd = None

    def __enter__(self) -> "PtySession":
        self.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.close()
