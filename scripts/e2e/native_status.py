"""Driver for the real, headless AgentStatus test server (Python standard library only)."""

import json
import socket
import subprocess
import time
from pathlib import Path
from typing import Any, Callable


class NativeStatusServer:
    def __init__(self, binary: Path, work_dir: Path):
        self.socket_path = work_dir / "ipc.sock"
        self.log_path = work_dir / "state.jsonl"
        self.output_path = work_dir / "server.log"
        self.binary = binary
        self.process: subprocess.Popen | None = None
        self._output = None

    def start(self) -> None:
        self._output = self.output_path.open("w", encoding="utf-8")
        self.process = subprocess.Popen(
            [str(self.binary), str(self.socket_path), str(self.log_path)],
            stdout=self._output, stderr=subprocess.STDOUT,
        )
        deadline = time.monotonic() + 10
        while time.monotonic() < deadline:
            if self.process.poll() is not None:
                raise RuntimeError(f"native status server exited {self.process.returncode}: {self.output}")
            if self.socket_path.exists():
                try:
                    self.status()
                    return
                except OSError:
                    pass
            time.sleep(0.05)
        raise TimeoutError(f"native status server never became ready: {self.output}")

    @property
    def output(self) -> str:
        return self.output_path.read_text(encoding="utf-8") if self.output_path.exists() else ""

    @property
    def records(self) -> list[dict[str, Any]]:
        if not self.log_path.exists():
            return []
        lines = self.log_path.read_bytes().splitlines(keepends=True)
        return [json.loads(line) for line in lines if line.endswith(b"\n")]

    @property
    def events(self) -> list[dict[str, Any]]:
        return [record for record in self.records if record["type"] == "request"]

    @property
    def notifications(self) -> list[dict[str, Any]]:
        return [record["event"] for record in self.records if record["type"] == "event_added"]

    def status(self) -> dict[str, Any]:
        with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as client:
            client.settimeout(2)
            client.connect(str(self.socket_path))
            client.sendall(b'{"action":"status"}\n')
            data = bytearray()
            while b"\n" not in data:
                chunk = client.recv(65536)
                if not chunk:
                    raise RuntimeError("native status server closed without a response")
                data.extend(chunk)
                if len(data) > 1_048_576:
                    raise RuntimeError("native status response exceeded 1 MiB")
            result = json.loads(data.split(b"\n", 1)[0])
            if not result.get("ok"):
                raise RuntimeError(f"native status request failed: {result}")
            return result

    def wait_for(self, predicate: Callable[[], bool], timeout: float = 15) -> None:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.process is not None and self.process.poll() is not None:
                raise RuntimeError(f"native status server exited: {self.output}")
            if predicate():
                return
            time.sleep(0.05)
        raise TimeoutError(f"expected native state was not observed within {timeout}s; status={self.status()}")

    def close(self) -> None:
        if self.process is not None and self.process.poll() is None:
            self.process.terminate()
            try:
                self.process.wait(timeout=3)
            except subprocess.TimeoutExpired:
                self.process.kill()
                self.process.wait(timeout=3)
        if self._output is not None:
            self._output.close()

    def __enter__(self):
        try:
            self.start()
        except BaseException:
            self.close()
            raise
        return self

    def __exit__(self, *_):
        self.close()
