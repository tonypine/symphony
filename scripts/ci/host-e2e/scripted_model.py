#!/usr/bin/env python3
"""The model of a host end-to-end job: Anthropic's Messages API, answered from a script.

Only the model is faked. The real Claude Code CLI runs in the sandbox, with ANTHROPIC_BASE_URL
naming this server; every turn it asks for is answered with the next reply of the script, so the
agent's tools (Bash, Symphony's MCP tools) run for real.

    scripts/ci/host-e2e/scripted_model.py --script <replies.json> --log <requests.jsonl> [--port 0]
        [--host 127.0.0.1] [--tls-cert <pem> --tls-key <pem>] [--signals <dir>]
        [--script-for "<text>=<replies.json>"]...

prints `scripted model listening on <scheme>://<host>:<port>` once it listens. A sandbox reaches
it only through its egress proxy, which tunnels HTTPS and nothing else: the job serves it over TLS
(`--tls-cert`, `--tls-key`, a certificate the sandbox trusts) on an address the host reaches.

A request whose conversation says <text>, a ticket's ask, is answered from that ticket's own script
(`--script-for`), any other from `--script`.

The script is a JSON list of replies; each reply is a list of content blocks as the Messages API
returns them: `{"type": "text", "text": ...}` or `{"type": "tool_use", "name": ..., "input": {...}}`
(an id is made when it has none), or `{"type": "wait", "signal": <name>}`, which is no content: the
reply is held until the job writes the file <name> in the `--signals` folder, and the model writes
`waiting-<name>` there when it starts holding it, so the job acts while the agent's turn is under
way (at most WAIT_SECONDS). `{{cwd}}` in a tool's input is the agent's working directory, as
Claude Code's system prompt names it (its file tools take absolute paths only); `{{answer_file}}` is
the file the newest prompt of the conversation asks the step's answer in. A request is answered with the reply whose index is the number
of assistant messages already in its conversation, so a resumed session or a retry gets the same
reply again. A request that offers no tools (Claude Code's own side requests: a title, a summary)
is answered with a short text and takes no reply of the script. Past the script's end, the reply
is a text that ends the turn. Every request is appended to the log as one JSON line (path, the
number of its assistant messages, the text its own script was known by, the tool names it offered, the reply index it got, whether
the last tool result in its conversation was an error, such as a refused edit, and what the CLI put
after that result, such as a hook's text), for the job's assertions.
"""

import argparse
import json
import os
import re
import socketserver
import ssl
import sys
import threading
import time
import uuid
from http.server import BaseHTTPRequestHandler, ThreadingHTTPServer

SIDE_REQUEST_TEXT = "ok"
END_OF_SCRIPT_TEXT = "The scripted run has nothing more to do."
WAIT_SECONDS = 600


def reply_index(request):
    """The script's reply a request gets: the number of assistant messages in its conversation."""
    return sum(1 for message in request.get("messages", []) if message.get("role") == "assistant")


def is_side_request(request):
    """A request that offers the agent no tool is one of Claude Code's own, never a turn's."""
    return not request.get("tools")


def tool_results(request):
    """The tool results in a request's conversation, oldest first."""
    return [
        block
        for message in request.get("messages", [])
        if message.get("role") == "user" and isinstance(message.get("content"), list)
        for block in message["content"]
        if isinstance(block, dict) and block.get("type") == "tool_result"
    ]


def last_tool_result(request):
    """The text of the last tool result in a request's conversation (at most 300 characters), or None."""
    results = tool_results(request)
    return " ".join(text for text in texts(results[-1].get("content")) if text)[:300] if results else None


def after_last_tool_result(request):
    """The text that follows the last tool result in a request's conversation, or None without a tool result."""
    said = None
    for message in request.get("messages", []):
        content = message.get("content")
        for block in content if isinstance(content, list) else [content]:
            if isinstance(block, dict) and block.get("type") == "tool_result":
                said = []
            elif said is not None:
                said += texts(block)
    return None if said is None else " ".join(text for text in said if text)


def last_tool_error(request):
    """Whether the last tool result in a request's conversation is an error (a refused tool call)."""
    results = tool_results(request)
    return bool(results) and bool(results[-1].get("is_error"))


def texts(value):
    """Every text in a request's system prompt or messages: a string, a content block or a list of them."""
    if isinstance(value, str):
        return [value]
    if isinstance(value, list):
        return [text for item in value for text in texts(item)]
    if isinstance(value, dict):
        return texts(value.get("text", "")) + texts(value.get("content", ""))
    return []


def working_directory(request):
    """The agent's working directory, as Claude Code names it in the system prompt or, in a resumed
    session, in a message; None when the request names none."""
    for text in texts(request.get("system")) + texts(request.get("messages")):
        found = re.search(r"[Ww]orking directory: ([^\s<]+)", text)
        if found:
            return found.group(1)
    return None


def answer_file(request):
    """The file the step under way asks its answer in, as the newest prompt that names one says; None for none."""
    said = "\n".join(texts(request.get("messages")))
    found = re.findall(r"writing your answer as one JSON object to `([^`]+)`", said)
    return found[-1] if found else None


class UnresolvedCwd(Exception):
    """A tool's input names `{{cwd}}` or `{{answer_file}}` and no request named that path."""


def with_paths(value, paths):
    """`value` (a tool's input) with each name of `paths` (`{{cwd}}`, `{{answer_file}}`) in its strings
    made its path. A name whose path is not known raises UnresolvedCwd: one left as `{{cwd}}/...` is
    relative, and the agent would write it somewhere no stage looks."""
    if isinstance(value, str):
        for name, path in paths.items():
            if name in value and not path:
                raise UnresolvedCwd(value)
            value = value.replace(name, path or "")
        return value
    if isinstance(value, dict):
        return {key: with_paths(item, paths) for key, item in value.items()}
    if isinstance(value, list):
        return [with_paths(item, paths) for item in value]
    return value


def hold(blocks, signals):
    """The reply's blocks without its waits, each held until its signal file exists."""
    kept = []
    for block in blocks:
        if block.get("type") != "wait":
            kept.append(block)
            continue
        name = block["signal"]
        with open(os.path.join(signals, "waiting-" + name), "w", encoding="utf-8"):
            pass
        deadline = time.monotonic() + WAIT_SECONDS
        while not os.path.exists(os.path.join(signals, name)) and time.monotonic() < deadline:
            time.sleep(0.2)
    return kept


# The working directory a request named last: a resumed session's requests may name none.
last_cwd = {"value": None}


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
            cwd = working_directory(request) or last_cwd["value"]
            last_cwd["value"] = cwd
            block["input"] = with_paths(block.get("input", {}), {"{{cwd}}": cwd, "{{answer_file}}": answer_file(request)})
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


def script_for(request, script, own_scripts):
    """The script a request is answered from, after the text it is known by: the one of the text its
    conversation says, else `script`, known by none."""
    if own_scripts:
        said = " ".join(texts(request.get("messages")))
        for text, own in own_scripts.items():
            if text in said:
                return text, own
    return None, script


def make_handler(script, log_path, signals=None, own_scripts=None):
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
            known_by, own = script_for(request, script, own_scripts)
            try:
                blocks, index = content_for(request, own)
            except UnresolvedCwd as unresolved:
                # Loud: the job's stages fail on an "error" line in the requests log.
                self.record({"method": "POST", "path": path, "error": f"no path known for the one named in {unresolved}"})
                self.send_json(500, {"type": "error", "error": {"type": "api_error", "message": "scripted model: a path of the reply is not known"}})
                return
            self.record({
                "method": "POST",
                "path": path,
                "assistant_messages": reply_index(request),
                "script": known_by,
                "tools": sorted(tool.get("name", "") for tool in request.get("tools") or []),
                "reply": index,
                "last_tool_error": last_tool_error(request),
                "cwd": working_directory(request),
                "last_tool_result": last_tool_result(request),
                "after_last_tool_result": after_last_tool_result(request),
            })
            blocks = hold(blocks, signals or ".")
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


class ModelServer(ThreadingHTTPServer):
    """Python's server without its look-up of its own address's name, which nothing reads: on a Mac it is a question to
    the local network, and macOS puts "Allow Python to find devices on local networks?" over the screen."""

    daemon_threads = True

    def server_bind(self):
        socketserver.TCPServer.server_bind(self)
        self.server_name, self.server_port = self.server_address[:2]


def serve(script, log_path, port=0, host="127.0.0.1", signals=None, own_scripts=None):
    return ModelServer((host, port), make_handler(script, log_path, signals, own_scripts))


def read_script(path):
    """The replies of the script at `path`; None when it is not a list of replies."""
    with open(path, encoding="utf-8") as file:
        script = json.load(file)
    return script if isinstance(script, list) and all(isinstance(reply, list) for reply in script) else None


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.splitlines()[0])
    parser.add_argument("--script", required=True)
    parser.add_argument("--log", required=True)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--host", default="127.0.0.1")
    parser.add_argument("--tls-cert")
    parser.add_argument("--tls-key")
    parser.add_argument("--signals", default=".")
    parser.add_argument("--script-for", action="append", default=[], metavar="TEXT=SCRIPT")
    args = parser.parse_args(argv)
    script = read_script(args.script)
    own_scripts = {text: read_script(path) for text, _, path in (own.rpartition("=") for own in args.script_for)}
    if script is None or None in own_scripts.values():
        print("scripted_model: the script must be a list of replies, each a list of content blocks", file=sys.stderr)
        return 2
    server = serve(script, args.log, args.port, args.host, args.signals, own_scripts)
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
