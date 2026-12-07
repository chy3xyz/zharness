#!/usr/bin/env python3
"""Scripted OpenAI-compatible server for the RSI reproducibility experiment.

Fully offline: it answers the task turns, the RSI propose call and the RSI
judge call deterministically. The task turns key on two markers:

  * the prompt carries "TASK-<id>";
  * the system prompt carries the proposed patch text ("RSI-PATCH").

Without the patch the mock writes the wrong file (the task fails); with the
patch it writes <id>.txt (the task passes). That makes baseline vs RSI vs
ablation measurable without a real model. It is a pipeline test, not a claim
about real model uplift.
"""
import argparse
import json
import re
import sys
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

PATCH = "RSI-PATCH"


def text_of(message):
    content = message.get("content")
    if isinstance(content, str):
        return content
    if isinstance(content, list):
        return " ".join(p.get("text", "") for p in content if isinstance(p, dict))
    return ""


def reply_text(content):
    return {
        "id": "mock", "object": "chat.completion", "created": 0, "model": "mock",
        "choices": [{"index": 0, "message": {"role": "assistant", "content": content},
                     "finish_reason": "stop"}],
        "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
    }


def reply_tool(call_id, name, arguments):
    return {
        "id": "mock", "object": "chat.completion", "created": 0, "model": "mock",
        "choices": [{"index": 0, "message": {
            "role": "assistant", "content": None,
            "tool_calls": [{"id": call_id, "type": "function",
                            "function": {"name": name, "arguments": arguments}}],
        }, "finish_reason": "tool_calls"}],
        "usage": {"prompt_tokens": 1, "completion_tokens": 1, "total_tokens": 2},
    }


class Handler(BaseHTTPRequestHandler):
    server_version = "rsi-mock/1.0"

    def log_message(self, fmt, *args):
        pass

    def do_POST(self):
        length = int(self.headers.get("content-length") or 0)
        try:
            request = json.loads(self.rfile.read(length) or b"{}")
        except Exception:
            request = {}
        messages = request.get("messages") or []
        joined = "\n".join(text_of(m) for m in messages)
        patched = PATCH in joined
        has_tool = any(m.get("role") == "tool" for m in messages)

        if "Propose exactly two harness patches" in joined:
            return self.send_json(reply_text(json.dumps(self.server.candidates)))
        if "Compare probe A and probe B" in joined:
            return self.send_json(reply_text(self.server.verdict))

        match = re.search(r"TASK-([a-z0-9_-]+)", joined)
        task = match.group(1) if match else "task"
        if not has_tool:
            if patched:
                arguments = json.dumps({"path": task + ".txt", "content": "ok"})
            else:
                arguments = json.dumps({"path": "wrong.txt", "content": "nope"})
            return self.send_json(reply_tool("call_1", "file_write", arguments))
        return self.send_json(reply_text("done"))

    def send_json(self, obj):
        body = json.dumps(obj, separators=(",", ":")).encode()
        self.send_response(200)
        self.send_header("Content-Type", "application/json")
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


def main():
    parser = argparse.ArgumentParser()
    parser.add_argument("--port", type=int, default=11434)
    parser.add_argument("--verdict", choices=["a", "b", "baseline"], default="a")
    parser.add_argument("--candidates", choices=["both", "instruction"], default="both")
    args = parser.parse_args()

    if args.candidates == "instruction":
        candidates = {"candidates": [
            {"kind": "append_instruction", "text": PATCH + ": write the task file with file_write."},
            {"kind": "append_instruction", "text": PATCH + ": prefer file_write over shell."},
        ]}
    else:
        candidates = {"candidates": [
            {"kind": "append_instruction", "text": PATCH + ": write the task file with file_write."},
            {"kind": "tool_order", "tools": ["file_write"]},
        ]}

    server = ThreadingHTTPServer(("127.0.0.1", args.port), Handler)
    server.verdict = args.verdict
    server.candidates = candidates
    print(
        f"mock listening on 127.0.0.1:{args.port} verdict={args.verdict} candidates={args.candidates}",
        file=sys.stderr, flush=True,
    )
    server.serve_forever()


if __name__ == "__main__":
    main()
