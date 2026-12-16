"""A relayed UI session through a macOS host agent, as a run's runner opens one
(SymphonyElixir.Runner.UiSessions): POST /run/ui-session on a sandbox's desktop socket, then the UI
driver protocol over the same connection once the agent answers 101, then each picture read back
through GET /run/ui-session/evidence on the same socket, then the pass ended through
POST /run/ui-session/end, which answers once all it started is gone.

    python3 -I scripts/ci/host-e2e/ui_session.py --socket <desktop.sock> --tree <adapter tree> \\
        --bundle-id <id> --app-path <App.app> --pass <pass id> --picture <out.png>

The app is started by its path, as a QA pass starts the build its run made in the sandbox's home.

It says hello, starts the app, looks, reads the look's picture back (a PNG) into --picture, stops
the app, closes the session and has the agent end the pass. An app the agent says still runs, any refusal, protocol error or picture that is not a PNG fails it
(exit 1), naming the step. Run as root: the desktop socket is the sandbox user's and root's.
"""

import argparse
import json
import socket
import sys
import urllib.parse

PROTOCOL = 5
RELAY_PATH = "/run/ui-session"
EVIDENCE_PATH = "/run/ui-session/evidence"
END_PATH = "/run/ui-session/end"
PNG_SIGNATURE = b"\x89PNG\r\n\x1a\n"


class SessionFailed(Exception):
    """A step of the session that did not do what it should, named in the message."""


def read_head(connection, buffered=b""):
    """The status, the headers and what came after them, read from connection."""
    while b"\r\n\r\n" not in buffered:
        chunk = connection.recv(65536)
        if not chunk:
            raise SessionFailed(f"the agent closed the connection before it answered: {buffered!r}")
        buffered += chunk
    head, rest = buffered.split(b"\r\n\r\n", 1)
    lines = head.decode("latin-1").split("\r\n")
    status = int(lines[0].split(" ", 2)[1])
    headers = {}
    for line in lines[1:]:
        name, _, value = line.partition(":")
        headers[name.strip().lower()] = value.strip()
    return status, headers, rest


def read_body(connection, headers, rest):
    """The body of an answer whose head is read: by its Content-Length, else up to the close."""
    length = headers.get("content-length")
    while length is None or len(rest) < int(length):
        chunk = connection.recv(65536)
        if not chunk:
            break
        rest += chunk
    return rest if length is None else rest[: int(length)]


class Session:
    """One relayed session: the connection the agent switched to the UI driver protocol."""

    def __init__(self, socket_path, request, timeout):
        self.connection = socket.socket(socket.AF_UNIX, socket.SOCK_STREAM)
        self.connection.settimeout(timeout)
        self.connection.connect(socket_path)
        body = json.dumps(request).encode()
        self.connection.sendall(
            f"POST {RELAY_PATH} HTTP/1.1\r\nHost: localhost\r\nContent-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\n\r\n".encode() + body
        )
        status, headers, rest = read_head(self.connection)
        if status != 101:
            answer = read_body(self.connection, headers, rest).decode(errors="replace").strip()
            raise SessionFailed(f"the agent refused the session ({status}): {answer}")
        self.evidence_pass = headers.get("symphony-evidence-pass")
        self.buffered = rest
        self.next_id = 0

    def call(self, method, params):
        """The result of method, or SessionFailed naming its error, or how the adapter ended."""
        self.next_id += 1
        frame = {"jsonrpc": "2.0", "id": self.next_id, "method": method, "params": params}
        self.connection.sendall((json.dumps(frame) + "\n").encode())
        while True:
            message = self.read_message()
            if message.get("method") == "$/ended":
                raise SessionFailed(f"{method}: the adapter ended: {json.dumps(message.get('params'))}")
            if message.get("id") != self.next_id:
                continue
            if "error" in message:
                raise SessionFailed(f"{method}: {json.dumps(message['error'])}")
            return message.get("result")

    def read_message(self):
        while b"\n" not in self.buffered:
            chunk = self.connection.recv(65536)
            if not chunk:
                raise SessionFailed(f"the session's stream ended: {self.buffered!r}")
            self.buffered += chunk
        line, self.buffered = self.buffered.split(b"\n", 1)
        return json.loads(line) if line.strip() else {}

    def close(self):
        self.connection.close()


def fetch_evidence(socket_path, evidence_pass, name, timeout):
    """One file of the pass's evidence the host keeps, read through the agent."""
    query = urllib.parse.urlencode({"pass": evidence_pass, "name": name})
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(timeout)
        connection.connect(socket_path)
        connection.sendall(f"GET {EVIDENCE_PATH}?{query} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\n\r\n".encode())
        status, headers, rest = read_head(connection)
        body = read_body(connection, headers, rest)
    if status != 200:
        raise SessionFailed(f"the agent refused the picture {name} ({status}): {body.decode(errors='replace').strip()}")
    return body


def end_pass(socket_path, pass_id, timeout):
    """Ends the pass, its sessions closed, as the runner does before it tells the pass's result."""
    body = json.dumps({"pass_id": pass_id}).encode()
    with socket.socket(socket.AF_UNIX, socket.SOCK_STREAM) as connection:
        connection.settimeout(timeout)
        connection.connect(socket_path)
        connection.sendall(
            f"POST {END_PATH} HTTP/1.1\r\nHost: localhost\r\nConnection: close\r\nContent-Type: application/json\r\n"
            f"Content-Length: {len(body)}\r\n\r\n".encode() + body
        )
        status, headers, rest = read_head(connection)
        answer = read_body(connection, headers, rest).decode(errors="replace").strip()
    if status != 200:
        raise SessionFailed(f"the agent refused to end the pass ({status}): {answer}")
    ended = json.loads(answer)
    if not ended["closed"]:
        raise SessionFailed(f"the pass is not closed: {ended.get('detail')}")
    return ended


def run_session(socket_path, tree, target, pass_id, picture_path, timeout=300, log=print):
    """Says hello, starts target (`bundle_id`, `app_path`), looks, reads the look's picture back into picture_path, stops
    the app and ends the pass. Answers the look's size."""
    request = {
        "adapter": "macos-appium",
        "tree": tree,
        "target": {"bundle_id": target["bundle_id"]},
        "evidence_dir": "/tmp/symphony-ui-evidence",
        "pass_id": pass_id,
    }
    session = Session(socket_path, request, timeout)
    try:
        if session.evidence_pass != pass_id:
            raise SessionFailed(f"the 101 names the pass {session.evidence_pass!r}, not {pass_id!r}")
        hello = session.call("hello", {"protocol": PROTOCOL})
        log(f"hello: {hello.get('adapter')} {hello.get('version')}, protocol {hello.get('protocol')}")
        if hello.get("adapter") != "macos-appium":
            raise SessionFailed(f"hello: answered by {hello.get('adapter')!r}")
        started = session.call("start", {"target": target})
        log(f"start: {json.dumps(started)}")
        look = session.call("look", {"target": "window", "depth": 2})
        size = look["picture_size"]
        log(f"look: {look['picture']} {size['width']}x{size['height']} pixels, density {look['pixel_density']}")
        picture = fetch_evidence(socket_path, pass_id, look["picture"], timeout)
        if not picture.startswith(PNG_SIGNATURE):
            raise SessionFailed(f"the picture {look['picture']} read back is not a PNG: {picture[:16]!r}")
        with open(picture_path, "wb") as out:
            out.write(picture)
        log(f"picture: {len(picture)} bytes read back into {picture_path}")
        session.call("stop", {})
    finally:
        session.close()
    log(f"end: {json.dumps(end_pass(socket_path, pass_id, timeout))}")
    return size["width"], size["height"]


def main(argv=None):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n", 1)[0])
    parser.add_argument("--socket", required=True)
    parser.add_argument("--tree", required=True)
    parser.add_argument("--bundle-id", required=True)
    parser.add_argument("--app-path", required=True)
    parser.add_argument("--pass", dest="pass_id", required=True)
    parser.add_argument("--picture", required=True)
    parser.add_argument("--timeout", type=float, default=300)
    arguments = parser.parse_args(argv)
    try:
        target = {"bundle_id": arguments.bundle_id, "app_path": arguments.app_path}
        run_session(arguments.socket, arguments.tree, target, arguments.pass_id, arguments.picture, arguments.timeout)
    except (SessionFailed, OSError, ValueError, KeyError, AttributeError, TypeError) as error:
        print(f"ui session: {type(error).__name__}: {error}", file=sys.stderr)
        return 1
    return 0


if __name__ == "__main__":
    sys.exit(main())
