#!/usr/bin/env python3
"""Local mock OpenAI API server (Chat Completions + Responses SSE) for pi, opencode, and codex E2E tests."""

import http.server
import json
import threading
import time
from dataclasses import dataclass
from typing import Any, Optional


@dataclass
class OpenAIResponse:
    status: int = 200
    text: Optional[str] = None
    tool_call: Optional[tuple[str, dict[str, Any]]] = None
    finish_reason: str = "stop"
    error_message: Optional[str] = None
    hold_seconds: float = 0.0
    prompt_contains: Optional[str] = None
    commentary: Optional[str] = None
    release: Optional[threading.Event] = None
    namespace: Optional[str] = None


def text_response(text: str, finish_reason: str = "stop") -> OpenAIResponse:
    return OpenAIResponse(text=text, finish_reason=finish_reason)


def tool_call_response(name: str, args: dict[str, Any], *, namespace: Optional[str] = None) -> OpenAIResponse:
    return OpenAIResponse(tool_call=(name, args), finish_reason="tool_calls", namespace=namespace)


def request_user_text(request: dict[str, Any]) -> str:
    messages = request.get("messages") or request.get("input") or []
    return json.dumps([m for m in messages if isinstance(m, dict) and m.get("role") == "user"])


def error_response(status: int = 401, message: str = "Simulated OpenAI API error") -> OpenAIResponse:
    return OpenAIResponse(status=status, error_message=message)


def slow_text_response(text: str = "Slow reply.", hold_seconds: float = 12.0) -> OpenAIResponse:
    return OpenAIResponse(text=text, hold_seconds=hold_seconds)


class MockOpenAIServer:
    """Scriptable HTTP server speaking OpenAI /v1/chat/completions and /v1/responses SSE protocols."""

    def __init__(self, model_id: str = "mock-model"):
        self.model_id = model_id
        self._lock = threading.Lock()
        self._queue: list[OpenAIResponse] = []
        self._counter = 0
        self._served = 0
        self._requests: list[dict[str, Any]] = []
        self._server: Optional[http.server.ThreadingHTTPServer] = None
        self._thread: Optional[threading.Thread] = None
        self.port: int = 0

    @property
    def base_url(self) -> str:
        return f"http://127.0.0.1:{self.port}/v1"

    def set_responses(self, responses: list[OpenAIResponse]) -> None:
        with self._lock:
            self._queue = list(responses)
            self._served = 0
            self._requests.clear()

    @property
    def served(self) -> int:
        with self._lock:
            return self._served

    @property
    def requests(self) -> list[dict[str, Any]]:
        with self._lock:
            return list(self._requests)

    def wait_served(self, count: int, timeout: float = 10.0) -> bool:
        deadline = time.monotonic() + timeout
        while time.monotonic() < deadline:
            if self.served >= count:
                return True
            time.sleep(0.05)
        return False

    def _pop_response(self, request: Optional[dict[str, Any]] = None) -> tuple[int, OpenAIResponse]:
        request = request or {}
        user_text = request_user_text(request)
        with self._lock:
            self._counter += 1
            self._served += 1
            self._requests.append(request)
            idx = self._counter
            for i, spec in enumerate(self._queue):
                if spec.prompt_contains is None or spec.prompt_contains in user_text:
                    return idx, self._queue.pop(i)
        return idx, error_response(500, "Mock queue exhausted: unexpected extra request")

    def start(self) -> None:
        parent = self

        class Handler(http.server.BaseHTTPRequestHandler):
            def do_GET(self):
                self.send_response(200)
                self.send_header("Content-Type", "application/json")
                self.end_headers()
                if "/models" in self.path:
                    payload = {
                        "object": "list",
                        "data": [{"id": parent.model_id, "object": "model", "owned_by": "mock"}],
                    }
                    self.wfile.write(json.dumps(payload).encode("utf-8"))
                else:
                    self.wfile.write(b"{}")

            def do_POST(self):
                length = int(self.headers.get("Content-Length", "0"))
                raw_body = self.rfile.read(length).decode("utf-8", errors="replace") if length else "{}"
                try:
                    req_json = json.loads(raw_body)
                except json.JSONDecodeError:
                    req_json = {}

                # Title and other auxiliary requests must not consume a scripted agent turn.
                if not req_json.get("tools"):
                    model = req_json.get("model") or parent.model_id
                    if "/responses" in self.path:
                        self._handle_responses(0, model, text_response("Mock Session"))
                    else:
                        self._handle_chat_completions(0, model, text_response("Mock Session"), stream=bool(req_json.get("stream", True)))
                    return

                idx, spec = parent._pop_response(req_json)
                if spec.status != 200 or spec.error_message is not None:
                    self.send_response(spec.status)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    payload = {
                        "error": {
                            "message": spec.error_message or "error",
                            "type": "invalid_request_error" if spec.status < 500 else "server_error",
                            "code": "invalid_api_key" if spec.status == 401 else "mock_error",
                        }
                    }
                    self.wfile.write(json.dumps(payload).encode("utf-8"))
                    return

                model = req_json.get("model") or parent.model_id
                if "/responses" in self.path:
                    self._handle_responses(idx, model, spec)
                else:
                    self._handle_chat_completions(idx, model, spec, stream=bool(req_json.get("stream", True)))

            def _wait_hold(self, seconds: float, release: Optional[threading.Event] = None) -> bool:
                if seconds <= 0 and release is None:
                    return True
                deadline = time.monotonic() + (seconds if seconds > 0 else 15.0)
                while time.monotonic() < deadline:
                    if release is not None and release.is_set():
                        return True
                    time.sleep(0.1)
                    try:
                        self.wfile.write(b": keepalive\n\n")
                        self.wfile.flush()
                    except OSError:
                        return False
                return release is None or release.is_set()

            def _emit_sse(self, data: str, event: Optional[str] = None) -> bool:
                try:
                    if event:
                        self.wfile.write(f"event: {event}\ndata: {data}\n\n".encode("utf-8"))
                    else:
                        self.wfile.write(f"data: {data}\n\n".encode("utf-8"))
                    self.wfile.flush()
                    return True
                except OSError:
                    return False

            def _handle_chat_completions(self, idx: int, model: str, spec: OpenAIResponse, *, stream: bool) -> None:
                created = int(time.time())
                cid = f"chatcmpl-mock-{idx}"
                if not stream:
                    self.send_response(200)
                    self.send_header("Content-Type", "application/json")
                    self.end_headers()
                    msg: dict[str, Any] = {"role": "assistant", "content": spec.text}
                    if spec.tool_call is not None:
                        name, args = spec.tool_call
                        msg = {
                            "role": "assistant",
                            "content": None,
                            "tool_calls": [
                                {
                                    "id": f"call_mock_{idx}",
                                    "type": "function",
                                    "function": {"name": name, "arguments": json.dumps(args)},
                                }
                            ],
                        }
                    body = {
                        "id": cid,
                        "object": "chat.completion",
                        "created": created,
                        "model": model,
                        "choices": [{"index": 0, "message": msg, "finish_reason": spec.finish_reason}],
                        "usage": {"prompt_tokens": 10, "completion_tokens": 5, "total_tokens": 15},
                    }
                    self.wfile.write(json.dumps(body).encode("utf-8"))
                    return

                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                def chunk(delta: dict[str, Any], finish: Optional[str] = None, usage: Optional[dict[str, Any]] = None) -> bool:
                    obj: dict[str, Any] = {
                        "id": cid,
                        "object": "chat.completion.chunk",
                        "created": created,
                        "model": model,
                        "choices": [{"index": 0, "delta": delta, "finish_reason": finish}],
                    }
                    if usage is not None:
                        obj["usage"] = usage
                    return self._emit_sse(json.dumps(obj))

                if not chunk({"role": "assistant", "content": ""}):
                    return
                if not self._wait_hold(spec.hold_seconds):
                    return

                if spec.tool_call is not None:
                    name, args = spec.tool_call
                    chunk(
                        {
                            "tool_calls": [
                                {
                                    "index": 0,
                                    "id": f"call_mock_{idx}",
                                    "type": "function",
                                    "function": {"name": name, "arguments": json.dumps(args)},
                                }
                            ]
                        }
                    )
                    chunk({}, finish="tool_calls")
                else:
                    chunk({"content": spec.text or ""})
                    chunk({}, finish=spec.finish_reason)

                self._emit_sse("[DONE]")

            def _handle_responses(self, idx: int, model: str, spec: OpenAIResponse) -> None:
                resp_id = f"resp_mock_{idx}"
                item_id = f"item_mock_{idx}"
                call_id = f"call_mock_{idx}"
                created = int(time.time())

                self.send_response(200)
                self.send_header("Content-Type", "text/event-stream")
                self.end_headers()

                base_resp = {
                    "id": resp_id,
                    "object": "response",
                    "created_at": created,
                    "status": "in_progress",
                    "model": model,
                    "output": [],
                }
                if not self._emit_sse(json.dumps({"type": "response.created", "response": base_resp}), event="response.created"):
                    return

                if spec.tool_call is not None:
                    if not self._wait_hold(spec.hold_seconds, spec.release):
                        return
                    output = []
                    output_index = 0
                    if spec.commentary is not None:
                        commentary_id = f"commentary_mock_{idx}"
                        commentary_item = {
                            "id": commentary_id, "type": "message", "status": "completed",
                            "role": "assistant", "phase": "commentary",
                            "content": [{"type": "output_text", "text": spec.commentary, "annotations": []}],
                        }
                        self._emit_sse(json.dumps({
                            "type": "response.output_item.added", "output_index": 0,
                            "item": {**commentary_item, "status": "in_progress", "content": []},
                        }), event="response.output_item.added")
                        self._emit_sse(json.dumps({
                            "type": "response.output_text.delta", "item_id": commentary_id,
                            "output_index": 0, "content_index": 0, "delta": spec.commentary,
                        }), event="response.output_text.delta")
                        self._emit_sse(json.dumps({
                            "type": "response.output_text.done", "item_id": commentary_id,
                            "output_index": 0, "content_index": 0, "text": spec.commentary,
                        }), event="response.output_text.done")
                        self._emit_sse(json.dumps({
                            "type": "response.output_item.done", "output_index": 0, "item": commentary_item,
                        }), event="response.output_item.done")
                        output.append(commentary_item)
                        output_index = 1
                    name, args = spec.tool_call
                    args_str = json.dumps(args)
                    fc_item = {
                        "id": item_id,
                        "type": "function_call",
                        "status": "completed",
                        "call_id": call_id,
                        "name": name,
                        "arguments": args_str,
                    }
                    if spec.namespace is not None:
                        fc_item["namespace"] = spec.namespace
                    self._emit_sse(
                        json.dumps({"type": "response.output_item.added", "output_index": output_index, "item": {**fc_item, "status": "in_progress", "arguments": ""}}),
                        event="response.output_item.added",
                    )
                    self._emit_sse(
                        json.dumps({"type": "response.function_call_arguments.delta", "item_id": item_id, "output_index": output_index, "delta": args_str}),
                        event="response.function_call_arguments.delta",
                    )
                    self._emit_sse(
                        json.dumps({"type": "response.function_call_arguments.done", "item_id": item_id, "output_index": output_index, "arguments": args_str}),
                        event="response.function_call_arguments.done",
                    )
                    self._emit_sse(
                        json.dumps({"type": "response.output_item.done", "output_index": output_index, "item": fc_item}),
                        event="response.output_item.done",
                    )
                    done_resp = {
                        **base_resp,
                        "status": "completed",
                        "output": [*output, fc_item],
                        "usage": {"input_tokens": 10, "output_tokens": 5, "total_tokens": 15},
                    }
                else:
                    text = spec.text or ""
                    msg_item = {
                        "id": item_id,
                        "type": "message",
                        "status": "completed",
                        "role": "assistant",
                        "content": [{"type": "output_text", "text": text, "annotations": []}],
                    }
                    self._emit_sse(
                        json.dumps({"type": "response.output_item.added", "output_index": 0, "item": {**msg_item, "status": "in_progress", "content": []}}),
                        event="response.output_item.added",
                    )
                    self._emit_sse(
                        json.dumps({"type": "response.output_text.delta", "item_id": item_id, "output_index": 0, "content_index": 0, "delta": text}),
                        event="response.output_text.delta",
                    )
                    if not self._wait_hold(spec.hold_seconds, spec.release):
                        return
                    self._emit_sse(
                        json.dumps({"type": "response.output_text.done", "item_id": item_id, "output_index": 0, "content_index": 0, "text": text}),
                        event="response.output_text.done",
                    )
                    self._emit_sse(
                        json.dumps({"type": "response.output_item.done", "output_index": 0, "item": msg_item}),
                        event="response.output_item.done",
                    )
                    done_resp = {
                        **base_resp,
                        "status": "completed",
                        "output": [msg_item],
                        "usage": {"input_tokens": 10, "output_tokens": 5, "total_tokens": 15},
                    }

                self._emit_sse(
                    json.dumps({"type": "response.completed", "response": done_resp}),
                    event="response.completed",
                )

            def log_message(self, format, *args):
                pass

        self._server = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Handler)
        self.port = self._server.server_address[1]
        self._thread = threading.Thread(target=self._server.serve_forever, name="mock-openai", daemon=True)
        self._thread.start()

    def stop(self) -> None:
        if self._server is not None:
            self._server.shutdown()
            self._server.server_close()
        if self._thread is not None:
            self._thread.join(timeout=2.0)

    def __enter__(self) -> "MockOpenAIServer":
        self.start()
        return self

    def __exit__(self, exc_type, exc, tb) -> None:
        self.stop()
