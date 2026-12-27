#!/usr/bin/env python3
"""Local mock Anthropic Messages API server (SSE) for deterministic, zero-key Claude Code E2E tests."""

import http.server
import json
import threading
import time
from dataclasses import dataclass
from typing import Any, Optional


@dataclass
class AnthropicResponse:
    status: int = 200
    text: Optional[str] = None
    tool_use: Optional[tuple[str, dict[str, Any]]] = None
    error_type: Optional[str] = None
    error_message: Optional[str] = None
    hold_seconds: float = 0.0
    prompt_contains: Optional[str] = None


def request_user_text(request: dict[str, Any]) -> str:
    messages = request.get("messages") or []
    return json.dumps([m for m in messages if isinstance(m, dict) and m.get("role") == "user"])


def text_response(text: str) -> AnthropicResponse:
    return AnthropicResponse(text=text)


def tool_use_response(name: str, tool_input: dict[str, Any]) -> AnthropicResponse:
    return AnthropicResponse(tool_use=(name, tool_input))


def error_response(
    status: int = 401,
    error_type: str = "authentication_error",
    message: str = "Simulated authentication error",
) -> AnthropicResponse:
    return AnthropicResponse(status=status, error_type=error_type, error_message=message)


def slow_text_response(text: str = "Slow reply.", hold_seconds: float = 10.0) -> AnthropicResponse:
    return AnthropicResponse(text=text, hold_seconds=hold_seconds)


class MockAnthropicServer:
    """Scriptable HTTP server speaking Anthropic's /v1/messages SSE protocol."""

    def __init__(self):
        self._lock = threading.Lock()
        self._queue: list[AnthropicResponse] = []
        self._counter = 0
        self._server: Optional[http.server.ThreadingHTTPServer] = None
        self._thread: Optional[threading.Thread] = None
        self.port: int = 0

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}"

    def set_responses(self, responses: list[AnthropicResponse]) -> None:
        """Script the next scripted turns; also resets `served` so counts are per scenario."""
        with self._lock:
            self._queue = list(responses)
            self._counter = 0

    @property
    def served(self) -> int:
        """Number of scripted (tool-bearing) turns requested so far; auxiliary requests are not counted."""
        with self._lock:
            return self._counter

    def wait_served(self, count: int, timeout: float = 10.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.served >= count:
                return True
            time.sleep(0.05)
        return False

    def _pop_response(self, request: Optional[dict[str, Any]] = None) -> tuple[int, AnthropicResponse]:
        user_text = request_user_text(request or {})
        with self._lock:
            self._counter += 1
            idx = self._counter
            for i, spec in enumerate(self._queue):
                if spec.prompt_contains is None or spec.prompt_contains in user_text:
                    return idx, self._queue.pop(i)
        return idx, error_response(500, "api_error", "Mock queue exhausted: unexpected extra request")

    def start(self) -> None:
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw_body = self.rfile.read(length).decode("utf-8", errors="replace") if length else "{}"
                try:
                    req_json = json.loads(raw_body)
                except json.JSONDecodeError:
                    req_json = {}

                if "/count_tokens" in self.path:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b'{"input_tokens":10}')
                    return

                if "/v1/messages" not in self.path:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    self.wfile.write(b"{}")
                    return

                # Claude Code sends auxiliary non-tool /v1/messages requests (e.g. title/suggestion/warmup);
                # answer those quietly without consuming the scripted main-turn queue.
                if not req_json.get("tools"):
                    idx = 0
                    spec = text_response("ok")
                else:
                    idx, spec = parent._pop_response(req_json)
                if spec.status != 200 or spec.error_type is not None:
                    self.send_response(spec.status)
                    self.send_header("Content-Type", "application/json")
                    self.send_header("x-should-retry", "false")
                    self.end_headers()
                    payload = {
                        "type": "error",
                        "error": {
                            "type": spec.error_type or "api_error",
                            "message": spec.error_message or "error",
                        },
                    }
                    self.wfile.write(json.dumps(payload).encode("utf-8"))
                    return

                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                def emit(event_name: str, data: dict[str, Any]) -> bool:
                    try:
                        self.wfile.write(f"event: {event_name}\ndata: {json.dumps(data)}\n\n".encode("utf-8"))
                        self.wfile.flush()
                        return True
                    except OSError:
                        return False

                if not emit(
                    "message_start",
                    {
                        "type": "message_start",
                        "message": {
                            "id": f"msg_mock_{idx}",
                            "type": "message",
                            "role": "assistant",
                            "model": "claude-haiku-4-5-20251001",
                            "content": [],
                            "stop_reason": None,
                            "stop_sequence": None,
                            "usage": {"input_tokens": 10, "output_tokens": 1},
                        },
                    },
                ):
                    return

                if spec.hold_seconds > 0:
                    deadline = time.monotonic() + spec.hold_seconds
                    while time.monotonic() < deadline:
                        time.sleep(0.1)
                        if not emit("ping", {"type": "ping"}):
                            return

                if spec.tool_use is not None:
                    tool_name, tool_input = spec.tool_use
                    emit(
                        "content_block_start",
                        {
                            "type": "content_block_start",
                            "index": 0,
                            "content_block": {
                                "type": "tool_use",
                                "id": f"toolu_mock_{idx}",
                                "name": tool_name,
                                "input": {},
                            },
                        },
                    )
                    emit(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": 0,
                            "delta": {"type": "input_json_delta", "partial_json": json.dumps(tool_input)},
                        },
                    )
                    emit("content_block_stop", {"type": "content_block_stop", "index": 0})
                    emit(
                        "message_delta",
                        {
                            "type": "message_delta",
                            "delta": {"stop_reason": "tool_use", "stop_sequence": None},
                            "usage": {"output_tokens": 10},
                        },
                    )
                else:
                    emit(
                        "content_block_start",
                        {
                            "type": "content_block_start",
                            "index": 0,
                            "content_block": {"type": "text", "text": ""},
                        },
                    )
                    emit(
                        "content_block_delta",
                        {
                            "type": "content_block_delta",
                            "index": 0,
                            "delta": {"type": "text_delta", "text": spec.text or ""},
                        },
                    )
                    emit("content_block_stop", {"type": "content_block_stop", "index": 0})
                    emit(
                        "message_delta",
                        {
                            "type": "message_delta",
                            "delta": {"stop_reason": "end_turn", "stop_sequence": None},
                            "usage": {"output_tokens": 5},
                        },
                    )

                emit("message_stop", {"type": "message_stop"})

            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                self.wfile.write(b"{}")

            def log_message(self, format, *args):
                pass

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, name="mock-anthropic", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
        if self._thread is not None:
            self._thread.join(timeout=2.0)

    def __enter__(self) -> "MockAnthropicServer":
        self.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.stop()
