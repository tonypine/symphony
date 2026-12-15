#!/usr/bin/env python3
"""The model of a host end-to-end job: Anthropic's Messages API, answered from a script.

Only the model is faked. The real Claude Code CLI runs in the sandbox, with ANTHROPIC_BASE_URL
naming this server; every turn it asks for is answered with the next reply of the script, so the
agent's tools (Bash, Symphony's MCP tools) run for real.

    scripts/ci/host-e2e/scripted_model.py --script <replies.json> --log <requests.jsonl> [--port 0]
        [--host 127.0.0.1] [--tls-cert <pem> --tls-key <pem>] [--signals <dir>]

prints `scripted model listening on <scheme>://<host>:<port>` once it listens. A sandbox reaches
it only through its egress proxy, which tunnels HTTPS and nothing else: the job serves it over TLS
(`--tls-cert`, `--tls-key`, a certificate the sandbox trusts) on an address the host reaches.

The script is a JSON list of replies, one script every session follows, or a script per session:
`{"sessions": [{"name": ..., "offers": <tool>, "replies": [...]}, ..., {"name": ..., "replies": [...]}]}`.
A turn's request follows the first session whose `offers` names a tool the request offers (the tool
itself, or an MCP tool of that name, `mcp__<server>__<tool>`), else the one with no `offers`: a run's
kind is told by its tools (a QA pass's session offers `qa_verdict`, a coding run's does not), so each
run follows its own script, wherever the other is. Each reply is a list of content blocks as the
Messages API returns them: `{"type": "text", "text": ...}` or `{"type": "tool_use", "name": ..., "input": {...}}`
(an id is made when it has none), or `{"type": "wait", "signal": <name>}`, which is no content: the
reply is held until the job writes the file <name> in the `--signals` folder, and the model writes
`waiting-<name>` there when it starts holding it, so the job acts while the agent's turn is under
way (at most WAIT_SECONDS). `{{cwd}}` in a tool's input is the agent's working directory, as
Claude Code's system prompt names it (its file tools take absolute paths only). A request is answered with the reply of its session's script whose index is
the number of assistant messages already in its conversation, so a resumed session or a retry gets the same
reply again. A request that offers no tools (Claude Code's own side requests: a title, a summary)
is answered with a short text and takes no reply of the script. Past the script's end, the reply
is a text that ends the turn. Every request is appended to the log as one JSON line (path, the
session it followed, the number of its assistant messages, the tool names it offered, the reply index it got, and whether
the last tool result in its conversation was an error, such as a refused edit), for the job's
assertions.
"""

import argparse
import json
import os
import re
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


class UnresolvedCwd(Exception):
    """A tool's input names `{{cwd}}` and no request named the agent's working directory."""


def with_cwd(value, cwd):
    """`value` (a tool's input) with `{{cwd}}` in its strings made the working directory. With no
    working directory known it raises UnresolvedCwd: a path left as `{{cwd}}/...` is relative, and
    the agent would write it somewhere no stage looks."""
    if isinstance(value, str):
        if "{{cwd}}" in value and not cwd:
            raise UnresolvedCwd(value)
        return value.replace("{{cwd}}", cwd) if cwd else value
    if isinstance(value, dict):
        return {key: with_cwd(item, cwd) for key, item in value.items()}
    if isinstance(value, list):
        return [with_cwd(item, cwd) for item in value]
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


class BadScript(Exception):
    """A script that is neither a list of replies nor sessions of them."""


def sessions_of(script):
    """The script's sessions, each {"name", "offers", "replies"}: a list of replies is one session
    every request follows."""
    if isinstance(script, list):
        sessions = [{"name": "script", "offers": None, "replies": script}]
    elif isinstance(script, dict) and isinstance(script.get("sessions"), list) and script["sessions"]:
        sessions = [{"name": session.get("name"), "offers": session.get("offers"), "replies": session.get("replies")} for session in script["sessions"]]
    else:
        raise BadScript("the script must be a list of replies, or {\"sessions\": [...]}")
    for session in sessions:
        replies = session["replies"]
        if not isinstance(replies, list) or not all(isinstance(reply, list) for reply in replies):
            raise BadScript(f"session {session['name']}: its replies must be a list of replies, each a list of content blocks")
    if sum(1 for session in sessions if not session["offers"]) != 1:
        raise BadScript("exactly one session has no `offers`: the one a request offering none of the others' tools follows")
    return sessions


def offers(request, tool):
    """Whether the request offers `tool`, itself or as an MCP tool (mcp__<server>__<tool>)."""
    names = [offered.get("name", "") for offered in request.get("tools") or []]
    return any(name == tool or name.endswith("__" + tool) for name in names)


def session_for(request, sessions):
    """The session a turn's request follows: the first whose tool it offers, else the default."""
    return next((session for session in sessions if session["offers"] and offers(request, session["offers"])), None) or next(
        session for session in sessions if not session["offers"]
    )


def content_for(request, script):
    """The content blocks a request is answered with from `script` (its session's replies), and the
    script index it used (None for none)."""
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
            block["input"] = with_cwd(block.get("input", {}), cwd)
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


def make_handler(script, log_path, signals=None):
    lock = threading.Lock()
    sessions = sessions_of(script)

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
            try:
                session = session_for(request, sessions)
                blocks, index = content_for(request, session["replies"])
            except UnresolvedCwd as unresolved:
                # Loud: the job's stages fail on an "error" line in the requests log.
                self.record({"method": "POST", "path": path, "error": f"no working directory for {{{{cwd}}}} in {unresolved}"})
                self.send_json(500, {"type": "error", "error": {"type": "api_error", "message": "scripted model: no working directory"}})
                return
            self.record({
                "method": "POST",
                "path": path,
                "session": None if is_side_request(request) else session["name"],
                "assistant_messages": reply_index(request),
                "tools": sorted(tool.get("name", "") for tool in request.get("tools") or []),
                "reply": index,
                "last_tool_error": last_tool_error(request),
                "cwd": working_directory(request),
                "last_tool_result": last_tool_result(request),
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


def serve(script, log_path, port=0, host="127.0.0.1", signals=None):
    server = ThreadingHTTPServer((host, port), make_handler(script, log_path, signals))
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
    parser.add_argument("--signals", default=".")
    args = parser.parse_args(argv)
    with open(args.script, encoding="utf-8") as file:
        script = json.load(file)
    try:
        sessions_of(script)
    except BadScript as bad:
        print(f"scripted_model: {bad}", file=sys.stderr)
        return 2
    server = serve(script, args.log, args.port, args.host, args.signals)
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
