#!/usr/bin/env python3
"""Reusable AF_UNIX IPC recorder mimicking AgentStatus.app for E2E tests."""

import json
import os
import socket
import threading
import time
from pathlib import Path
from typing import Any, Callable, Optional


class SocketRecorder:
    """Listens on a temporary Unix domain socket and records every IPCRequest."""

    def __init__(self, socket_path: Path):
        self.socket_path = Path(socket_path)
        self._lock = threading.Lock()
        self._cond = threading.Condition(self._lock)
        self._events: list[dict[str, Any]] = []
        self._stop = threading.Event()
        self._sock: Optional[socket.socket] = None
        self._thread: Optional[threading.Thread] = None

    def start(self) -> None:
        self.socket_path.parent.mkdir(parents=True, exist_ok=True)
        if self.socket_path.exists():
            self.socket_path.unlink()

        sock = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        sock.bind(str(self.socket_path))
        os.chmod(self.socket_path, 0o600)
        sock.listen(64)
        sock.settimeout(0.2)
        self._sock = sock

        self._thread = threading.Thread(target=self._serve, name="socket-recorder", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        self._stop.set()
        if self._thread is not None:
            self._thread.join(timeout=2.0)
        if self._sock is not None:
            try:
                self._sock.close()
            except OSError:
                pass
        if self.socket_path.exists():
            try:
                self.socket_path.unlink()
            except OSError:
                pass

    def __enter__(self) -> "SocketRecorder":
        self.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.stop()

    def clear(self) -> None:
        with self._lock:
            self._events.clear()

    @property
    def events(self) -> list[dict[str, Any]]:
        with self._lock:
            return list(self._events)

    def wait_for(
        self,
        predicate: Callable[[list[dict[str, Any]]], bool],
        timeout: float = 15.0,
    ) -> bool:
        deadline = time.monotonic() + timeout
        with self._cond:
            while True:
                if predicate(self._events):
                    return True
                remaining = deadline - time.monotonic()
                if remaining <= 0:
                    return False
                self._cond.wait(timeout=min(remaining, 0.25))

    def _serve(self) -> None:
        assert self._sock is not None
        while not self._stop.is_set():
            try:
                conn, _ = self._sock.accept()
            except socket.timeout:
                continue
            except OSError:
                break
            threading.Thread(target=self._handle_client, args=(conn,), daemon=True).start()

    def _handle_client(self, conn: socket.socket) -> None:
        try:
            conn.settimeout(2.0)
            buf = b""
            while b"\n" not in buf:
                chunk = conn.recv(65536)
                if not chunk:
                    break
                buf += chunk
            line = buf.split(b"\n", 1)[0].decode("utf-8", errors="replace").strip()
            if line:
                try:
                    payload = json.loads(line)
                except json.JSONDecodeError:
                    payload = {"_raw": line}
                with self._cond:
                    self._events.append({"ts": time.time(), "request": payload})
                    self._cond.notify_all()
            conn.sendall(b'{"ok":true}\n')
        except OSError:
            pass
        finally:
            try:
                conn.close()
            except OSError:
                pass
