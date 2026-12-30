#!/usr/bin/env python3
"""Local mock Gemini API server (SSE) for deterministic, zero-key agy E2E tests."""

import http.server
import json
import threading
import time
from dataclasses import dataclass
from typing import Any, Optional


@dataclass
class ScriptedResponse:
    status: int = 200
    parts: Optional[list[dict[str, Any]]] = None
    error_body: Optional[dict[str, Any]] = None
    hold_seconds: float = 0.0


def text_response(text: str) -> ScriptedResponse:
    return ScriptedResponse(parts=[{"text": text}])


def slow_text_response(text: str, hold_seconds: float = 4.0) -> ScriptedResponse:
    return ScriptedResponse(parts=[{"text": text}], hold_seconds=hold_seconds)


def tool_call_response(name: str, args: dict[str, Any]) -> ScriptedResponse:
    return ScriptedResponse(parts=[{"functionCall": {"name": name, "args": args}}])


def error_response(status: int = 500, message: str = "Simulated upstream error") -> ScriptedResponse:
    return ScriptedResponse(
        status=status,
        error_body={
            "error": {
                "code": status,
                "message": message,
                "status": "INTERNAL" if status >= 500 else "INVALID_ARGUMENT",
            }
        },
    )


class MockGeminiServer:
    """Scriptable HTTP server speaking Gemini's streamGenerateContent SSE protocol."""

    def __init__(self):
        self._lock = threading.Lock()
        self._queue: list[ScriptedResponse] = []
        self._counter = 0
        self._server: Optional[http.server.ThreadingHTTPServer] = None
        self._thread: Optional[threading.Thread] = None
        self.port: int = 0

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def set_responses(self, responses: list[ScriptedResponse]) -> None:
        with self._lock:
            self._queue = list(responses)
            self._counter = 0

    @property
    def served(self) -> int:
        with self._lock:
            return self._counter

    def wait_served(self, count: int, timeout: float = 10.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.served >= count:
                return True
            time.sleep(0.05)
        return False

    def _pop_response(self) -> ScriptedResponse:
        with self._lock:
            self._counter += 1
            if self._queue:
                return self._queue.pop(0)
        return error_response(500, "Mock queue exhausted: unexpected extra request")

    def start(self) -> None:
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw_body = self.rfile.read(length).decode("utf-8", errors="replace") if length else ""

                # Interactive agy TUI sends a background title-generation call on the first turn;
                # answer it without consuming scripted scenario responses.
                if "conversation title generator" in raw_body:
                    spec = text_response("E2E Conversation")
                else:
                    spec = parent._pop_response()

                if spec.hold_seconds > 0:
                    time.sleep(spec.hold_seconds)

                if spec.status != 200 or spec.error_body is not None:
                    self.send_response(spec.status)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    payload = spec.error_body or {"error": {"code": spec.status, "message": "error"}}
                    self.wfile.write(json.dumps(payload).encode("utf-8"))
                    return

                chunk = {
                    "candidates": [
                        {
                            "content": {"role": "model", "parts": spec.parts or [{"text": ""}]},
                            "finishReason": "STOP",
                            "index": 0,
                        }
                    ],
                    "usageMetadata": {
                        "promptTokenCount": 10,
                        "candidatesTokenCount": 5,
                        "totalTokenCount": 15,
                    },
                }
                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()
                self.wfile.write(f"data: {json.dumps(chunk)}\n\n".encode("utf-8"))

            def log_message(self, format, *args):
                pass

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, name="mock-gemini", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
        if self._thread is not None:
            self._thread.join(timeout=2.0)

    def __enter__(self) -> "MockGeminiServer":
        self.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.stop()
