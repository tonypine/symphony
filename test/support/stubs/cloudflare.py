#!/usr/bin/env python3
"""The Cloudflare stand-in of the Linux host end-to-end test: its API, its DNS and its edge, on this machine.

- The API (`/client/v4`, on 127.0.0.1): what Symphony's Cloudflare driver calls. One account (`a1`) and one zone
  (`--zone`, id `z1`); tunnels and DNS records are kept in memory. A probe (an empty POST) is refused as invalid,
  so any token has every permission. A tunnel's token is one `cloudflared tunnel run` takes; its status is
  `healthy` once a connector dialled the tunnel edge stand-in (below), else `inactive`.
  `POST /_stub/lose_next_rules` leaves the next write of a tunnel's rules without an answer and refuses those after
  it; `POST /_stub/land` does that write, late, as often as it is asked.
- DNS (UDP, on 127.0.0.1 `--dns-port`): a name answers `--address` while a CNAME of the zone points it at a live
  tunnel, else NXDOMAIN, as public DNS would for Symphony's outside check.
- The tunnel edge (`--tunnel-edge`, UDP and TCP): where cloudflared dials when started with `TUNNEL_EDGE` set to
  it. Nothing is answered; a datagram or a connection marks that cloudflared ran and dialled here, never
  Cloudflare, and is counted (`dials`). cloudflared's tunnel protocol (its RPC over QUIC or HTTP/2, the edge
  certificate it pins) is not stood in: the edge below passes requests to the service itself, not through
  cloudflared, and the API's size and time limits are not enforced here (the driver's tests own those).
- The edge (HTTPS on `--edge-port` at `--address` only, under `--edge-cert`/`--edge-key`): a request whose Host is a
  name with a CNAME to a live, dialled tunnel and whose path one of that tunnel's ingress rules takes is passed to
  the rule's service, one request per connection (an upgrade stays open); anything else is a 404, as Cloudflare's
  edge does with `http_status:404`. Each request passed on is logged as `{"edge": host, "path": path}`. A rule's
  `http_status` is answered here, and a service named as a container is (`http://site:3000`) is reached through
  the tunnel's connectors on this machine: containers of test/fixtures/deploy_e2e/connector, each taking the
  requests sent with the token of its own tunnel, one after the other. Those of a second host, a container labelled
  `symphony.e2e.host` with a Docker of its own, are reached through it. The edge listens before the API answers;
  if it cannot, or if it stops later, the stand-in exits non-zero with the reason on stderr.

Every listener (the edge, DNS and the tunnel edge) is bound before the API answers and before the ready line
(`cloudflare stub on ...`) is printed. A port in use is tried again for `--bind-wait` seconds (30 by default); a port
still in use then, or any other bind error, ends the stand-in with one line on stderr naming the listener, its
address and the error, and a nonzero status. It never serves its API with a listener down. The edge binds
`--address` alone, the address DNS answers, never every address: a program holding the same port on another
address (the GitHub runner's outbound proxy keeps 127.0.0.2:443) leaves it free.

`GET /_stub/state` answers the tunnels, records, whether a connector dialled and how many dials came since the
last `POST /_stub/reset_dials`; `POST /_stub/hold?name=N` has DNS answer NXDOMAIN for N until
`POST /_stub/release?name=N`, so a test can keep a switch waiting.

Usage:
  sudo python3 -B test/support/stubs/cloudflare.py --zone e2e.test --address 10.1.0.4 --dns-port 15353 \\
    --edge-port 443 --edge-cert edge.pem --edge-key edge-key.pem --tunnel-edge 127.0.0.1:7844 --log cf.jsonl
"""

import argparse
import asyncio
import base64
import errno
import json
import os
import re
import socket
import ssl
import struct
import subprocess
import sys
import threading
import time
import urllib.parse
import uuid
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from stubs._server import StandIn, StubHandler, serve_cli  # noqa: E402

ACCOUNT = "a1"
ZONE_ID = "z1"
API = "/client/v4"
CONNECTOR_LABEL = "symphony.e2e.connector"
CONNECTOR_PORT = 8080
# How long a listener waits for its port while something else holds it (EADDRINUSE), in seconds.
BIND_WAIT = 30.0
HOST_LABEL = "symphony.e2e.host"


def containers(label, docker=("docker",)):
    """The running containers of `docker` with `label`."""
    return subprocess.run([*docker, "ps", "-q", "--filter", f"label={label}"], capture_output=True, text=True).stdout.split()


def connectors():
    """How to reach every connector container that runs on this machine, or on a second host in a container of it: an
    address, or the command that is one connection to it."""
    address = "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}"
    inspected = [subprocess.run(["docker", "inspect", "-f", address, id], capture_output=True, text=True).stdout.split() for id in containers(CONNECTOR_LABEL)]
    here = [(addresses[0], CONNECTOR_PORT) for addresses in inspected if addresses]
    inside = [("docker", "exec", "-i", host, "docker") for host in containers(HOST_LABEL)]
    return here + [[*docker, "exec", "-i", id, "/app/pass"] for docker in inside for id in containers(CONNECTOR_LABEL, docker)]


async def connect(target):
    """One connection to `target`, as connectors/0 gives it: its streams."""
    if isinstance(target, list):
        process = await asyncio.create_subprocess_exec(*target, stdin=subprocess.PIPE, stdout=subprocess.PIPE)
        return process.stdout, process.stdin
    return await asyncio.open_connection(*target)


class Cloudflare:
    """The state the API, DNS and the edge share."""

    def __init__(self, zone, address):
        self.zone = zone
        self.address = address
        self.lock = threading.Lock()
        self.tunnels = {}
        self.records = {}
        self.held = set()
        self.dialled = False
        self.dials = 0
        self.log = None
        self.connectors = connectors
        self.passed = 0
        # The write of a tunnel's rules that gets no answer: "next" while it is awaited, then its tunnel and rules.
        self.late = None
        self.refusing = False
        self.landed = threading.Event()

    def state(self):
        with self.lock:
            return {"tunnels": self.tunnels, "records": self.records, "dialled": self.dialled, "dials": self.dials,
                    "held": sorted(self.held), "refusing": self.refusing}

    def lose_next_rules(self):
        """The next write of a tunnel's rules gets no answer, and those after it are refused until `land`."""
        with self.lock:
            self.late, self.refusing = "next", False
            self.landed.clear()

    def loses(self, tunnel_id, rules):
        """Whether a write of `rules` is the one that gets no answer; it is kept for `land`."""
        with self.lock:
            if self.late != "next":
                return False
            self.late, self.refusing = (tunnel_id, rules), True
            return True

    def land(self):
        """Does the write that got no answer, again each time, and answers the rules it set; None when there was none."""
        with self.lock:
            self.refusing = False
            self.landed.set()
            if self.late in (None, "next"):
                return None
            tunnel_id, rules = self.late
            self.tunnels[tunnel_id]["ingress"] = rules
            return rules

    def live_tunnel(self, name):
        """The tunnel a CNAME of `name` points at, while it exists; None otherwise."""
        with self.lock:
            for record in self.records.values():
                if record.get("name") == name and record.get("type") == "CNAME":
                    tunnel_id = record.get("content", "").removesuffix(".cfargotunnel.com")
                    if tunnel_id in self.tunnels:
                        return tunnel_id
        return None

    def resolve(self, name):
        """The address DNS answers for `name`, or None (NXDOMAIN)."""
        with self.lock:
            if name in self.held:
                return None
        return self.address if self.live_tunnel(name) else None

    def route(self, host, path):
        """The service the edge passes `host` and `path` to, or None for a 404."""
        tunnel_id = self.live_tunnel(host)
        with self.lock:
            if tunnel_id is None or not self.dialled:
                return None
            for rule in self.tunnels[tunnel_id].get("ingress", []):
                if rule.get("hostname") in (None, host) and re.search(rule.get("path") or "", path):
                    return rule.get("service", "")
        return None

    def token(self, tunnel_id):
        """What `cloudflared tunnel run` takes as the token of the tunnel."""
        token = {"a": ACCOUNT, "t": tunnel_id, "s": self.tunnels[tunnel_id]["secret"]}
        return base64.b64encode(json.dumps(token).encode()).decode()

    def upstreams(self, host, service):
        """Where to pass a request for `host` to `service`: each connection to try, and what to say there first."""
        target = urllib.parse.urlsplit(service)
        if target.hostname == "localhost" or re.fullmatch(r"[0-9.]+", target.hostname):
            return [((target.hostname, target.port or 80), b"")]
        greeting = f"{self.token(self.live_tunnel(host))} {target.hostname}:{target.port or 80}\n".encode()
        found = self.connectors()
        self.passed += 1
        first = self.passed % len(found) if found else 0
        return [(address, greeting) for address in found[first:] + found[:first]]


def envelope(result, status=200):
    return status, {"success": 200 <= status < 300, "errors": [], "messages": [], "result": result}


def refused(status, message):
    return status, {"success": False, "errors": [{"code": status, "message": message}], "result": None}


def api(cloudflare, method, route, query, body):
    """Answers one API call: (status, JSON body)."""
    parts = route.removeprefix(API).strip("/").split("/")
    with cloudflare.lock:
        if parts == ["user", "tokens", "verify"]:
            return envelope({"id": "token", "status": "active"})
        if parts == ["zones"]:
            zone = {"id": ZONE_ID, "name": cloudflare.zone, "account": {"id": ACCOUNT, "name": "e2e"}}
            matches = [zone] if query.get("name") in (None, cloudflare.zone) else []
            return 200, {"success": True, "result": matches, "result_info": {"page": 1, "total_pages": 1}}
        if parts[:3] == ["accounts", ACCOUNT, "cfd_tunnel"]:
            return tunnels(cloudflare, method, parts[3:], query, body)
        if parts[:3] == ["zones", ZONE_ID, "dns_records"]:
            return records(cloudflare, method, parts[3:], query, body)
    return refused(404, f"no route {method} {route}")


def tunnels(cloudflare, method, rest, query, body):
    if rest == [] and method == "GET":
        return envelope([{"id": id, "name": t["name"]} for id, t in cloudflare.tunnels.items() if t["name"] == query.get("name")])
    if rest == [] and method == "POST":
        if not body.get("name"):
            return refused(400, "name is required")
        tunnel_id = str(uuid.uuid4())
        cloudflare.tunnels[tunnel_id] = {"name": body["name"], "secret": base64.b64encode(os.urandom(32)).decode(), "ingress": []}
        return envelope({"id": tunnel_id, "name": body["name"]})
    tunnel = cloudflare.tunnels.get(rest[0])
    if tunnel is None:
        return refused(404, "tunnel not found")
    match (method, rest[1:]):
        case ("GET", []):
            return envelope({"id": rest[0], "status": "healthy" if cloudflare.dialled else "inactive"})
        case ("GET", ["token"]):
            return envelope(cloudflare.token(rest[0]))
        case ("GET", ["configurations"]):
            return envelope({"tunnel_id": rest[0], "config": {"ingress": tunnel["ingress"]}})
        case ("PUT", ["configurations"]) if cloudflare.refusing:
            return refused(403, "not now")
        case ("PUT", ["configurations"]):
            tunnel["ingress"] = body.get("config", {}).get("ingress", [])
            return envelope({})
        case ("DELETE", ["connections"]):
            return envelope({})
        case ("DELETE", []):
            del cloudflare.tunnels[rest[0]]
            return envelope({})
    return refused(404, "no such tunnel call")


def records(cloudflare, method, rest, query, body):
    if rest == [] and method == "GET":
        return envelope([dict(r, id=id) for id, r in cloudflare.records.items() if r.get("name") == query.get("name")])
    if rest == [] and method == "POST":
        if not body.get("name"):
            return refused(400, "name is required")
        record_id = uuid.uuid4().hex
        cloudflare.records[record_id] = body
        return envelope(dict(body, id=record_id))
    if rest[0] not in cloudflare.records:
        return refused(404, "record not found")
    match method:
        case "GET":
            return envelope(dict(cloudflare.records[rest[0]], id=rest[0]))
        case "PATCH":
            cloudflare.records[rest[0]] = {**cloudflare.records[rest[0]], **body}
            return envelope({"id": rest[0]})
        case "DELETE":
            del cloudflare.records[rest[0]]
            return envelope({"id": rest[0]})
    return refused(404, "no such record call")


class Handler(StubHandler):
    def call(self):
        split = urllib.parse.urlsplit(self.path)
        query = dict(urllib.parse.parse_qsl(split.query))
        raw = self.request_body()
        body = json.loads(raw) if raw else {}
        cloudflare = self.server.cloudflare
        if self.route == "/_stub/state":
            return self.respond(200, cloudflare.state())
        if self.route == "/_stub/reset_dials":
            with cloudflare.lock:
                cloudflare.dials = 0
            return self.respond(200, {"dials": 0})
        if self.route in ("/_stub/hold", "/_stub/release"):
            with cloudflare.lock:
                (cloudflare.held.add if self.route == "/_stub/hold" else cloudflare.held.discard)(query["name"])
            return self.respond(200, {"held": sorted(cloudflare.held)})
        if self.route == "/_stub/lose_next_rules":
            cloudflare.lose_next_rules()
            return self.respond(200, {})
        if self.route == "/_stub/land":
            return self.respond(200, {"ingress": cloudflare.land()})
        if self.command == "PUT" and self.route.endswith("/configurations"):
            if cloudflare.loses(self.route.split("/")[-2], body.get("config", {}).get("ingress", [])):
                # Whoever asked gives up long before; the connection then closes without a word.
                cloudflare.landed.wait(60)
                self.close_connection = True
                return None
        status, answer = api(cloudflare, self.command, self.route, query, body)
        self.respond(status, answer, sent=body or None)

    do_GET = do_POST = do_PUT = do_PATCH = do_DELETE = call


def dns_answer(cloudflare, query):
    """The DNS answer to the query packet `query`: an A record when the name resolves, else NXDOMAIN."""
    (ident,) = struct.unpack("!H", query[:2])
    labels, offset = [], 12
    while query[offset]:
        length = query[offset]
        labels.append(query[offset + 1:offset + 1 + length].decode())
        offset += 1 + length
    question = query[12:offset + 5]
    qtype, _qclass = struct.unpack("!HH", query[offset + 1:offset + 5])
    address = cloudflare.resolve(".".join(labels).lower())
    if address is None:
        return struct.pack("!HHHHHH", ident, 0x8183, 1, 0, 0, 0) + question
    if qtype != 1:
        return struct.pack("!HHHHHH", ident, 0x8180, 1, 0, 0, 0) + question
    answer = struct.pack("!HHHIH", 0xC00C, 1, 1, 30, 4) + socket.inet_aton(address)
    return struct.pack("!HHHHHH", ident, 0x8180, 1, 1, 0, 0) + question + answer


class BindFailed(Exception):
    """A listener could not get its address: the line to print, naming it, its address and the error."""


def bind(name, kind, host, port, wait=BIND_WAIT, reuse=False):
    """A socket of `kind` bound to `host`:`port` (listening, for TCP). A port in use is tried again until `wait`
    seconds have passed; then, or at once for any other error, raises BindFailed."""
    deadline = time.monotonic() + wait
    while True:
        sock = socket.socket(socket.AF_INET, kind)
        try:
            if reuse:
                sock.setsockopt(socket.SOL_SOCKET, socket.SO_REUSEADDR, 1)
            sock.bind((host, port))
            if kind == socket.SOCK_STREAM:
                sock.listen(128)
            return sock
        except OSError as error:
            sock.close()
            if error.errno != errno.EADDRINUSE or time.monotonic() >= deadline:
                reason = os.strerror(error.errno).lower() if error.errno else str(error)
                waited = f" after {wait:g}s" if error.errno == errno.EADDRINUSE else ""
                raise BindFailed(f"cloudflare stub: the {name} cannot listen on {host}:{port}{waited}: {reason}") from error
            time.sleep(0.1)


def serve_dns(cloudflare, server):
    """Answers DNS queries on `server`, a bound UDP socket."""
    while True:
        query, peer = server.recvfrom(512)
        try:
            server.sendto(dns_answer(cloudflare, query), peer)
        except (IndexError, struct.error, UnicodeDecodeError):
            continue


def bind_tunnel_edge(host, port, wait=BIND_WAIT):
    """The tunnel edge's UDP and TCP sockets on `host`:`port`."""
    udp = bind("tunnel edge (UDP)", socket.SOCK_DGRAM, host, port, wait)
    try:
        return udp, bind("tunnel edge (TCP)", socket.SOCK_STREAM, host, port, wait, reuse=True)
    except BindFailed:
        udp.close()
        raise


def serve_tunnel_edge(cloudflare, host, port, sockets=None):
    """Marks that a connector dialled: a datagram (QUIC) or a connection (HTTP/2). `sockets` are the bound UDP and
    TCP sockets, else they are bound here."""

    def dialled():
        with cloudflare.lock:
            cloudflare.dialled = True
            cloudflare.dials += 1

    udp, tcp = sockets or bind_tunnel_edge(host, port)

    def on_udp():
        while True:
            udp.recvfrom(2048)
            dialled()

    def on_tcp():
        while True:
            connection, _peer = tcp.accept()
            dialled()
            connection.close()

    threading.Thread(target=on_udp, daemon=True).start()
    threading.Thread(target=on_tcp, daemon=True).start()


def edge_head(head):
    """The request line's path and the Host of a request head, and the head to send on: `Connection: close`
    unless it upgrades."""
    lines = head.decode("latin-1").split("\r\n")
    path = lines[0].split(" ")[1]
    headers = [line for line in lines[1:] if line]
    host = next((line.split(":", 1)[1].strip() for line in headers if line.lower().startswith("host:")), "")
    if not any(line.lower().startswith("upgrade:") for line in headers):
        headers = [line for line in headers if not line.lower().startswith("connection:")] + ["Connection: close"]
    return urllib.parse.urlsplit(path).path, host.split(":")[0].lower(), "\r\n".join([lines[0], *headers, "", ""]).encode("latin-1")


async def pipe(reader, writer):
    try:
        while data := await reader.read(65536):
            writer.write(data)
            await writer.drain()
    except (ConnectionError, asyncio.IncompleteReadError):
        pass
    finally:
        writer.close()


async def answer_status(writer, status):
    writer.write(f"HTTP/1.1 {status} Edge\r\nContent-Length: 0\r\nConnection: close\r\n\r\n".encode())
    await writer.drain()
    writer.close()


async def open_upstream(upstreams, head):
    """The first of `upstreams` that answers the request `head`: its streams and what it said so far, or None.
    A connector of another tunnel closes without a word."""
    for target, greeting in upstreams:
        try:
            reader, writer = await asyncio.wait_for(connect(target), 5)
            writer.write(greeting + head)
            first = await reader.read(65536)
        except (OSError, asyncio.TimeoutError):
            continue
        if first:
            return reader, writer, first
        writer.close()
    return None


async def edge_connection(cloudflare, reader, writer):
    try:
        head = await reader.readuntil(b"\r\n\r\n")
        path, host, head = edge_head(head)
        service = cloudflare.route(host, path)
        if service is None or service.startswith("http_status:"):
            return await answer_status(writer, service.removeprefix("http_status:") if service else 404)
        if cloudflare.log is not None:
            cloudflare.log.write({"edge": host, "path": path})
        # A request's body is sent on only once its head was answered, unless it goes straight to a service.
        upstreams = cloudflare.upstreams(host, service)
        if upstreams and not upstreams[0][1]:
            upstream_reader, upstream_writer = await connect(upstreams[0][0])
            upstream_writer.write(head)
        else:
            opened = await open_upstream(upstreams, head)
            if opened is None:
                return await answer_status(writer, 502)
            upstream_reader, upstream_writer, first = opened
            writer.write(first)
        await asyncio.gather(pipe(reader, upstream_writer), pipe(upstream_reader, writer))
    except (ConnectionError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, IndexError, ssl.SSLError):
        writer.close()


def edge_ended(reason):
    """The stand-in never serves its API without an edge: an edge that ends takes the whole process down."""
    print(reason, file=sys.stderr, flush=True)
    os._exit(1)


def serve_edge(cloudflare, address, port, cert, key, on_end=edge_ended, sock=None):
    """Listens on `sock`, a bound TCP socket, else at `address`:`port`, before it returns (a port already taken
    raises OSError here), and serves the edge in a thread. Answers the edge's server; if it ends, `on_end` is
    called with the reason."""
    context = ssl.SSLContext(ssl.PROTOCOL_TLS_SERVER)
    context.load_cert_chain(cert, key)
    context.set_alpn_protocols(["http/1.1"])
    where = {"sock": sock} if sock is not None else {"host": address, "port": port}
    loop = asyncio.new_event_loop()
    try:
        server = loop.run_until_complete(
            asyncio.start_server(lambda r, w: edge_connection(cloudflare, r, w), ssl=context, **where))
    except BaseException:
        loop.close()
        raise

    def run():
        try:
            loop.run_until_complete(server.serve_forever())
            reason = "its server returned"
        except asyncio.CancelledError:
            reason = "its server was closed"
        except BaseException as error:  # noqa: BLE001 - any end is reported, then the process exits
            reason = f"{type(error).__name__}: {error}"
        on_end(f"cloudflare stub: the edge on {address}:{port} stopped: {reason}")

    threading.Thread(target=run, daemon=True).start()
    return server


class CloudflareStub(StandIn):
    def __init__(self, zone, address, port=0, log=None, cloudflare=None):
        super().__init__(Handler, port=port, log=log)
        self.cloudflare = cloudflare or Cloudflare(zone, address)
        self.cloudflare.log = self.server.request_log
        self.server.cloudflare = self.cloudflare


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--zone", required=True)
    parser.add_argument("--address", required=True, help="the address DNS answers and the edge listens at")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--dns-port", type=int, required=True)
    parser.add_argument("--edge-port", type=int, default=443)
    parser.add_argument("--edge-cert", required=True)
    parser.add_argument("--edge-key", required=True)
    parser.add_argument("--tunnel-edge", required=True, help="host:port cloudflared dials (TUNNEL_EDGE)")
    parser.add_argument("--log", type=Path)
    parser.add_argument("--bind-wait", type=float, default=BIND_WAIT,
                        help="seconds a listener waits for its port while it is in use (default %(default)s)")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(sys.argv[1:] if argv is None else argv)
    host, port = args.tunnel_edge.rsplit(":", 1)
    # Every listener is bound here, before the API answers: one that cannot be ends the stand-in, never a thread
    # alone, so the API is never served with a listener down.
    try:
        edge = bind("edge", socket.SOCK_STREAM, args.address, args.edge_port, args.bind_wait, reuse=True)
        dns = bind("DNS", socket.SOCK_DGRAM, "127.0.0.1", args.dns_port, args.bind_wait)
        tunnel_edge = bind_tunnel_edge(host, int(port), args.bind_wait)
    except BindFailed as failed:
        print(failed, file=sys.stderr, flush=True)
        return 1
    cloudflare = Cloudflare(args.zone, args.address)
    serve_edge(cloudflare, args.address, args.edge_port, args.edge_cert, args.edge_key, sock=edge)
    stub = CloudflareStub(args.zone, args.address, port=args.port, log=args.log, cloudflare=cloudflare)
    threading.Thread(target=serve_dns, args=(cloudflare, dns), daemon=True).start()
    serve_tunnel_edge(cloudflare, host, int(port), tunnel_edge)
    serve_cli(stub.server, f"cloudflare stub on {stub.url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
