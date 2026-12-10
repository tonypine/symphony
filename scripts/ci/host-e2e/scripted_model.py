#!/usr/bin/env python3
"""The model of a host end-to-end job: Anthropic's Messages API, answered from a script.

Only the model is faked. The real Claude Code CLI runs in the sandbox, with ANTHROPIC_BASE_URL
naming this server; every turn it asks for is answered with the next reply of the script, so the
agent's tools (Bash, Symphony's MCP tools) run for real.

    scripts/ci/host-e2e/scripted_model.py --script <replies.json> --log <requests.jsonl> [--port 0]
        [--host 127.0.0.1] [--tls-cert <pem> --tls-key <pem>]

prints `scripted model listening on <scheme>://<host>:<port>` once it listens. A sandbox reaches
it only through its egress proxy, which tunnels HTTPS and nothing else: the job serves it over TLS
(`--tls-cert`, `--tls-key`, a certificate the sandbox trusts) on an address the host reaches.

The script is a JSON list of replies; each reply is a list of content blocks as the Messages API
returns them: `{"type": "text", "text": ...}` or `{"type": "tool_use", "name": ..., "input": {...}}`
(an id is made when it has none). A request is answered with the reply whose index is the number
of assistant messages already in its conversation, so a resumed session or a retry gets the same
reply again. A request that offers no tools (Claude Code's own side requests: a title, a summary)
is answered with a short text and takes no reply of the script. Past the script's end, the reply
is a text that ends the turn. Every request is appended to the log as one JSON line (path, the
number of its assistant messages, the tool names it offered, the reply index it got), for the
job's assertions.
"""

import argparse
import ssl
import json
import sys
import threading
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SIDE_REQUEST_TEXT = "ok"
END_OF_SCRIPT_TEXT = "The scripted run has nothing more to do."


def reply_index(request):
    """The script's reply a request gets: the number of assistant messages in its conversation."""
    return sum(1 for message in request.get("messages", []) if message.get("role") == "assistant")


def is_side_request(request):
    """A request that offers the agent no tool is one of Claude Code's own, never a turn's."""
    return not request.get("tools")


def content_for(request, script):
    """The content blocks a request is answered with, and the script index it used (None for none)."""
    if is_side_request(request):
        return [{"type": "text", "text": SIDE_REQUEST_TEXT}], None
    index = reply_index(request)
    if index >= len(script):
        return [{"type": "text", "text": END_OF_SCRIPT_TEXT}], index
    blocks = []
    for block in script[index]:
        block = dict(block)
        if block.get("type") == "tool_use":
            block.setdefault("id", "toolu_" + uuid.uuid4().hex[:24])
            block.setdefault("input", {})
        blocks.append(block)
    return blocks, index


def stop_reason(blocks):
    return "tool_use" if any(block["type"] == "tool_use" for block in blocks) else "end_turn"


def message(request, blocks):
    return {
        "id": "msg_" + uuid.uuid4().hex[:24],
        "type": "message",
        "role": "assistant",
        "model": request.get("model", "scripted"),
        "content": blocks,
        "stop_reason": stop_reason(blocks),
        "stop_sequence": None,
        "usage": {"input_tokens": 1, "output_tokens": 1},
    }


def stream_events(request, blocks):
    """The server-sent events of a streamed answer, as (event, data) pairs, in the API's order."""
    whole = message(request, blocks)
    start = dict(whole, content=[], stop_reason=None)
    yield "message_start", {"type": "message_start", "message": start}
    for index, block in enumerate(blocks):
        if block["type"] == "tool_use":
            opening = {"type": "tool_use", "id": block["id"], "name": block["name"], "input": {}}
            delta = {"type": "input_json_delta", "partial_json": json.dumps(block["input"])}
        else:
            opening = {"type": "text", "text": ""}
            delta = {"type": "text_delta", "text": block["text"]}
        yield "content_block_start", {"type": "content_block_start", "index": index, "content_block": opening}
        yield "content_block_delta", {"type": "content_block_delta", "index": index, "delta": delta}
        yield "content_block_stop", {"type": "content_block_stop", "index": index}
    yield "message_delta", {
        "type": "message_delta",
        "delta": {"stop_reason": whole["stop_reason"], "stop_sequence": None},
        "usage": {"output_tokens": 1},
    }
    yield "message_stop", {"type": "message_stop"}


def make_handler(script, log_path):
    lock = threading.Lock()

    class Handler(BaseHTTPRequestHandler):
        protocol_version = "HTTP/1.1"

        def log_message(self, *_args):
            pass

        def record(self, entry):
            with lock, open(log_path, "a", encoding="utf-8") as log:
                log.write(json.dumps(entry) + "\n")

        def send_json(self, status, body):
            data = json.dumps(body).encode()
            self.send_response(status)
            self.send_header("content-type", "application/json")
            self.send_header("content-length", str(len(data)))
            self.end_headers()
            self.wfile.write(data)

        def do_GET(self):
            self.record({"method": "GET", "path": self.path})
            self.send_json(200, {"data": [], "has_more": False})

        def do_HEAD(self):
            self.send_response(200)
            self.send_header("content-length", "0")
            self.end_headers()

        def do_POST(self):
            length = int(self.headers.get("content-length") or 0)
            try:
                request = json.loads(self.rfile.read(length) or b"{}")
            except ValueError:
                self.send_json(400, {"type": "error", "error": {"type": "invalid_request_error", "message": "not JSON"}})
                return
            path = self.path.split("?", 1)[0]
            if path.endswith("/count_tokens"):
                self.record({"method": "POST", "path": path})
                self.send_json(200, {"input_tokens": 1})
                return
            if not path.endswith("/v1/messages"):
                self.record({"method": "POST", "path": path})
                self.send_json(404, {"type": "error", "error": {"type": "not_found_error", "message": path}})
                return
            blocks, index = content_for(request, script)
            self.record({
                "method": "POST",
                "path": path,
                "assistant_messages": reply_index(request),
                "tools": sorted(tool.get("name", "") for tool in request.get("tools") or []),
                "reply": index,
            })
            if not request.get("stream"):
                self.send_json(200, message(request, blocks))
                return
            self.send_response(200)
            self.send_header("content-type", "text/event-stream")
            self.send_header("cache-control", "no-cache")
            self.send_header("connection", "close")
            self.end_headers()
            for event, data in stream_events(request, blocks):
                self.wfile.write(f"event: {event}\ndata: {json.dumps(data)}\n\n".encode())
            self.wfile.flush()
            self.close_connection = True

    return Handler


def serve(script, log_path, port=0, host="127.0.0.1"):
    server = ThreadingHTTPServer((host, port), make_handler(script, log_path))
    server.daemon_threads = True
    return server


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--script", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--tls-cert")
    parser.add_argument("--tls-key")
    args = parser.parse_args(argv)
    with open(args.script, encoding="utf-8") as file:
        script = json.load(file)
    if not isinstance(script, list) or not all(isinstance(reply, list) for reply in script):
        print("scripted_model: the script must be a list of replies, each a list of content blocks", file=sys.stderr)
        return 2
    server = serve(script, args.log, args.port, args.host)
    scheme = "http"
    if args.tls_cert:
        context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
        context.load_cert_chain(args.tls_cert, args.tls_key)
        server.socket = context.wrap_socket(server.socket, server_side=True)
        scheme = "https"
    print(f"scripted model listening on {scheme}://{args.host}:{server.server_address[1]}", flush=True)
    server.serve_forever()
    return 0


if __name__ == "__main__":
    sys.exit(main())
