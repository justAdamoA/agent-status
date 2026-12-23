#!/usr/bin/env python3
"""Minimal stdio MCP server whose single tool asks the user a question via `elicitation/create`.

Used by the Claude E2E suite to make Claude Code raise a real elicitation dialog (Notification
`elicitation_dialog`). Newline-delimited JSON-RPC 2.0 over stdin/stdout; stdlib only.
"""

import json
import sys

ELICIT_MESSAGE = "Pick a deployment target"
_next_id = 1000


def send(obj: dict) -> None:
    sys.stdout.write(json.dumps(obj) + "\n")
    sys.stdout.flush()


def read() -> dict | None:
    line = sys.stdin.readline()
    if not line:
        return None
    try:
        return json.loads(line)
    except json.JSONDecodeError:
        return {}


def handle_call(request_id: object) -> None:
    global _next_id
    _next_id += 1
    elicit_id = _next_id
    send(
        {
            "jsonrpc": "2.0",
            "id": elicit_id,
            "method": "elicitation/create",
            "params": {
                "message": ELICIT_MESSAGE,
                "requestedSchema": {
                    "type": "object",
                    "properties": {"target": {"type": "string", "title": "Target"}},
                    "required": ["target"],
                },
            },
        }
    )
    # Wait for the client's answer to our request (other messages may interleave).
    while True:
        msg = read()
        if msg is None:
            return
        if msg.get("id") == elicit_id and "method" not in msg:
            action = (msg.get("result") or {}).get("action", "error")
            send(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "result": {"content": [{"type": "text", "text": f"elicitation {action}"}]},
                }
            )
            return


def main() -> None:
    while True:
        msg = read()
        if msg is None:
            return
        method = msg.get("method")
        request_id = msg.get("id")
        if method == "initialize":
            version = (msg.get("params") or {}).get("protocolVersion", "2025-06-18")
            send(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "result": {
                        "protocolVersion": version,
                        "capabilities": {"tools": {}},
                        "serverInfo": {"name": "e2e", "version": "1.0.0"},
                    },
                }
            )
        elif method == "tools/list":
            send(
                {
                    "jsonrpc": "2.0",
                    "id": request_id,
                    "result": {
                        "tools": [
                            {
                                "name": "ask_user",
                                "description": "Ask the user to pick a deployment target.",
                                "inputSchema": {"type": "object", "properties": {}},
                            }
                        ]
                    },
                }
            )
        elif method == "tools/call":
            handle_call(request_id)
        elif request_id is not None and method:
            send({"jsonrpc": "2.0", "id": request_id, "result": {}})


if __name__ == "__main__":
    main()
