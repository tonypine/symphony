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
  `http_status` is answered here, and a service named as a container (`http://site:3000`) is reached through the
  connectors of the request's own tunnel, one after the other, and through no other tunnel's: the containers of
  test/fixtures/deploy_e2e/connector that hold the tunnel's token, on this machine or on a second host, a container
  labelled `symphony.e2e.host` with a Docker of its own. Which tunnel a connector serves is read once, when the
  container is first seen, and kept until it is gone (`Connectors`); a request asks Docker nothing while a
  connector kept for its tunnel answers, and the connectors are listed again every `REFRESH_EVERY` seconds beside
  the requests. A second host's connector is reached over a forwarder that listens in that host, started once
  when the connector is first seen, so a request starts nothing there. Each connector asked is logged as
  `{"connector": id, "tunnel": id, "host": host, "result": ..., "ms": ...}`.
  A request is handed to one connector, as Cloudflare's edge does, and is never sent a second time: the next
  connector of the tunnel is asked only when the one before took no connection, or when it is a second host's and
  is no longer among those that run there, so that the forwarder left of it took the connection and no connector
  the request. On this machine a connection taken is the connector's own, gone since or not. A connector that took
  the request and gave nothing, by closing or within `first_byte_limit`, is a 502 (`edge-connector-gave-nothing`),
  as cloudflared's own. That limit is above the limit of whoever asks in the end-to-end test, so it only ends a
  connection that would hang for good.
  A tunnel no connector runs for answers 530 (Cloudflare's error 1033, `edge-no-connector`), said only when every
  Docker was listed and every connector listed was read: when a Docker was not listed (it gave no answer, or
  another listing of it still ran), the answer is a 502 that says so (`edge-connectors-not-listed`), and when a
  connector that runs could not be read (its token, its address, or the forwarder to it), a 502 that says which
  and what of it (`edge-connector-not-read`). Every answer the edge made itself, those and the 404s and
  `http_status` ones, says so in an `x-stand-in: edge-...` header and, for the 530s and 502s, gives its cause in
  the body; they are logged as `{"answered": ..., "host": host, "why": ...}`, a Docker that was not listed as
  `{"listing": ..., "docker": ...}`, and a connector that was not read as `{"unread": id, "docker": ..., "why": ...}`.
  The edge listens before the API answers; if it cannot, or if it stops later, the stand-in exits non-zero with the
  reason on stderr.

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


HERE = ("docker",)
ADDRESSES = "{{range .NetworkSettings.Networks}}{{.IPAddress}} {{end}}"
# Seconds: a Docker command of a listing, the wait for another listing of the same Docker, a connection to a
# connector, the first bytes of its answer. The last is above the limit of whoever asks in the end-to-end test
# (`curl -m 10`, scripts/ci/host-e2e/move.sh), so that the asker decides what is too slow, as with Cloudflare,
# whose own limit is about 100 s: this one only ends a connection that would hang for good.
DOCKER_LIMIT = 5
LISTING_LIMIT = 5
CONNECT_LIMIT = 5
FIRST_BYTE_LIMIT = 15
# Seconds between two listings of the connectors beside the requests. A request never needs one: when no connector
# kept for its tunnel takes it, it lists by itself.
REFRESH_EVERY = 4
# What a listing of one Docker came to.
LISTED = "listed"
BUSY = "another listing of it was still running"
SILENT = "its Docker gave no answer"
THIS_MACHINE = "this machine"
# The forwarders to a second host's connectors listen in that host from the port after this one.
FORWARD_PORT = 20000


def docker_says(command, limit=DOCKER_LIMIT):
    """What a Docker command printed, or None when it failed or took longer than `limit` seconds."""
    try:
        done = subprocess.run(command, capture_output=True, text=True, timeout=limit)
    except (OSError, subprocess.TimeoutExpired):
        return None
    return done.stdout if done.returncode == 0 else None


def takes_connections(address, tries=10, pause=0.1, limit=0.1, connect=socket.create_connection, sleep=time.sleep):
    """Whether `address` takes a connection, asked up to `tries` times, each for `limit` seconds, `pause` seconds
    apart: about 2 s in all, as the listing that waits for it keeps every other listing of its Docker waiting."""
    for attempt in range(tries):
        try:
            connect(address, timeout=limit).close()
            return True
        except OSError:
            if attempt + 1 < tries:
                sleep(pause)
    return False


class Connector:
    """A connector container: the Docker it runs in (`host` is the second host that Docker is in, None for this
    machine's), the token of the tunnel it serves, and where a connection to it is made."""

    def __init__(self, docker, host, id, token, address):
        self.docker, self.host, self.id, self.token, self.address = docker, host, id, token, address
        self.key = (docker, id)
        self.where = host or THIS_MACHINE


class Connectors:
    """The connector containers that run, on this machine and on each second host, with the tunnel each serves.

    As cloudflared holds one tunnel from its start to its end, a container's token is read once, when a listing
    first shows it, and kept until a listing no longer does (or `forget`). `says` runs a Docker command, as
    `docker_says`; `at` gives where a connector of this machine listens, from its address; `listens` says whether
    a forwarder just started takes connections. `listings` counts the listings of containers asked of a Docker.
    A container that was listed and could not be read is kept apart with what could not be read of it (`not_read`),
    until a listing reads it or no longer shows it: which tunnel it serves is not known meanwhile.
    One listing of a Docker runs at a time (`new_lock` makes the lock of each); another waits for it for
    `listing_limit` seconds, then says it did not list (`BUSY`).
    """

    def __init__(self, says=docker_says, at=lambda address: (address, CONNECTOR_PORT), listens=takes_connections,
                 new_lock=threading.Lock):
        self.says = says
        self.at = at
        self.listens = listens
        self.new_lock = new_lock
        self.listing_limit = LISTING_LIMIT
        self.lock = threading.Lock()
        self.known = {}
        self.running = {}
        self.unread = {}
        self.listing = {}
        self.forwarders = 0
        self.listings = 0

    def of(self, token):
        """The connectors kept for the tunnel `token` runs."""
        with self.lock:
            return [connector for connector in self.known.values() if connector.token == token]

    def forget(self, connector):
        """A connector that took no connection, or closed one without a word, is read again at the next listing."""
        with self.lock:
            if self.known.get(connector.key) is connector:
                del self.known[connector.key]

    def runs(self, connector):
        """Whether the last listing of its Docker showed the connector's container."""
        with self.lock:
            return connector.id in self.running.get(connector.docker, ())

    def not_read(self):
        """The connectors the last listing of their Docker showed and could not read, as (the container, where its
        Docker is, what could not be read)."""
        with self.lock:
            return sorted((id, where, why) for (_docker, id), (where, why) in self.unread.items())

    def dockers(self):
        """Each Docker connectors run in, as (its command, the second host it is in or None), this machine's first,
        and whether the second hosts could be asked for. What is kept of a second host that is gone goes with it."""
        hosts = self.says([*HERE, "ps", "-q", "--filter", f"label={HOST_LABEL}"])
        found = [(HERE, None)] + [((*HERE, "exec", "-i", host, "docker"), host) for host in (hosts or "").split()]
        if hosts is not None:
            with self.lock:
                self.known = {key: kept for key, kept in self.known.items() if key[0] in [docker for docker, _ in found]}
                self.unread = {key: why for key, why in self.unread.items() if key[0] in [docker for docker, _ in found]}
        return found, hosts is not None

    def refresh(self):
        """Lists every Docker again: what each listing came to, by where its Docker is."""
        found, _asked = self.dockers()
        return {host or THIS_MACHINE: self.refresh_one(docker, host) for docker, host in found}

    def refresh_one(self, docker, host):
        """Lists the connectors of one Docker: those gone are dropped, those new are read. A Docker that does not
        answer (a second host that is paused) leaves what is kept of it as it is, and holds up no other Docker's.
        Says what came of it: `LISTED`, `SILENT`, or `BUSY` when another listing of this Docker did not end within
        `listing_limit` (nothing was listed then, and nothing is known that was not before)."""
        with self.lock:
            busy = self.listing.setdefault(docker, self.new_lock())
        # One listing of a Docker at a time, so that a connector is read, and its forwarder started, once.
        if not busy.acquire(timeout=self.listing_limit):
            return BUSY
        try:
            with self.lock:
                self.listings += 1
            listed = self.says([*docker, "ps", "-q", "--filter", f"label={CONNECTOR_LABEL}"])
            if listed is None:
                return SILENT
            with self.lock:
                self.running[docker] = set(listed.split())
                self.known = {key: kept for key, kept in self.known.items() if key[0] != docker or key[1] in listed.split()}
                self.unread = {key: why for key, why in self.unread.items() if key[0] != docker or key[1] in listed.split()}
                new = [id for id in listed.split() if (docker, id) not in self.known]
            for id in new:
                connector, unread = self.read(docker, host, id)
                with self.lock:
                    if connector is not None:
                        self.known[connector.key] = connector
                        self.unread.pop((docker, id), None)
                    else:
                        self.unread[(docker, id)] = (host or THIS_MACHINE, unread)
            return LISTED
        finally:
            busy.release()

    def read(self, docker, host, id):
        """The connector in the container `id` and None, or None and what of it could not be read: its token, its
        address, or the forwarder to it."""
        token = (self.says([*docker, "exec", id, "sh", "-c", 'cat "$TUNNEL_TOKEN_FILE"']) or "").strip()
        if not token:
            return None, "the token in its file was not given"
        addresses = (self.says([*docker, "inspect", "-f", ADDRESSES, id]) or "").split()
        if not addresses:
            return None, "its address was not given"
        if host is None:
            return Connector(docker, host, id, token, self.at(addresses[0])), None
        address, unread = self.forwarded(host, addresses[0])
        return (None, unread) if address is None else (Connector(docker, host, id, token, address), None)

    def forwarded(self, host, address):
        """Starts the forwarder to the connector at `address` inside the second host `host`, and says where it
        listens: a port of the host's own address, each connection to it passed on by the host. None when it does
        not listen, with why."""
        outside = (self.says([*HERE, "inspect", "-f", ADDRESSES, host]) or "").split()
        if not outside:
            return None, f"the address of its host {host} was not given, so no forwarder to it was started"
        with self.lock:
            self.forwarders += 1
            port = str(FORWARD_PORT + self.forwarders)
        if self.says([*HERE, "exec", "-d", host, "nc", "-lk", "-p", port, "-e", "nc", address, str(CONNECTOR_PORT)]) is None:
            return None, f"the forwarder to it could not be started in its host {host}"
        # `exec -d` answers before the forwarder listens. The connection that asks ends at the connector unanswered.
        if not self.listens((outside[0], int(port))):
            return None, f"the forwarder to it in its host {host} took no connection at {outside[0]}:{port}"
        return (outside[0], int(port)), None


def keep_refreshed(connectors, log=None, every=REFRESH_EVERY, stopped=None):
    """Lists the connectors again every `every` seconds, until `stopped` is set (never, from the command line), so
    that a request seldom has to. A listing that fails is written to `log` with its cause, and the next one goes on:
    nothing ends the listings but `stopped`. Answers the thread they run in."""
    stopped = stopped or threading.Event()

    def listing():
        while not stopped.is_set():
            try:
                connectors.refresh()
            except Exception as error:  # noqa: BLE001 - whatever a listing fails of, the next one is still due
                try:
                    if log is not None:
                        log.write({"listing": "failed", "why": "a listing of the connectors beside the requests failed, and "
                                   f"the next one comes in {every} s: {type(error).__name__}: {error}"})
                except OSError:
                    pass
            stopped.wait(every)

    thread = threading.Thread(target=listing, daemon=True)
    thread.start()
    return thread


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
        self.connectors = Connectors()
        self.connect_limit = CONNECT_LIMIT
        self.first_byte_limit = FIRST_BYTE_LIMIT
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

    def tunnel_of(self, name):
        """`live_tunnel`, for a caller that holds the lock."""
        for record in self.records.values():
            if record.get("name") == name and record.get("type") == "CNAME":
                tunnel_id = record.get("content", "").removesuffix(".cfargotunnel.com")
                if tunnel_id in self.tunnels:
                    return tunnel_id
        return None

    def live_tunnel(self, name):
        """The tunnel a CNAME of `name` points at, while it exists; None otherwise."""
        with self.lock:
            return self.tunnel_of(name)

    def resolve(self, name):
        """The address DNS answers for `name`, or None (NXDOMAIN)."""
        with self.lock:
            if name in self.held:
                return None
        return self.address if self.live_tunnel(name) else None

    def route(self, host, path):
        """Where the edge passes `host` and `path` to, as (the tunnel, the service of its rule), or None for a 404.
        Both come from one reading: a CNAME that changes tunnels right after it sends no tunnel's service to
        another tunnel's connector."""
        with self.lock:
            tunnel_id = self.tunnel_of(host)
            if tunnel_id is None or not self.dialled:
                return None
            for rule in self.tunnels[tunnel_id].get("ingress", []):
                if rule.get("hostname") in (None, host) and re.search(rule.get("path") or "", path):
                    return tunnel_id, rule.get("service", "")
        return None

    def token(self, tunnel_id):
        """What `cloudflared tunnel run` takes as the token of the tunnel."""
        token = {"a": ACCOUNT, "t": tunnel_id, "s": self.tunnels[tunnel_id]["secret"]}
        return base64.b64encode(json.dumps(token).encode()).decode()

    def in_turn(self, connectors):
        """`connectors` from another of them at each request, as an edge shares requests among a tunnel's."""
        self.passed += 1
        first = self.passed % len(connectors) if connectors else 0
        return connectors[first:] + connectors[:first]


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


async def answer_status(writer, status, said, body=""):
    """An answer the edge makes itself, which its `x-stand-in` header says: `said`."""
    kind = "Content-Type: text/plain\r\n" if body else ""
    writer.write(f"HTTP/1.1 {status} Edge\r\nx-stand-in: {said}\r\n{kind}Content-Length: {len(body)}\r\nConnection: close\r\n\r\n{body}".encode())
    await writer.drain()
    writer.close()


async def ask(cloudflare, connector, said):
    """Sends `said` over a new connection to `connector`: what came of it, and the streams and its first bytes when
    it answered. No wait is without an end: a connector that takes no connection is left after `connect_limit`,
    one that hangs after `first_byte_limit`."""
    try:
        reader, writer = await asyncio.wait_for(asyncio.open_connection(*connector.address), cloudflare.connect_limit)
    except (OSError, asyncio.TimeoutError):
        return "no connection", None
    try:
        writer.write(said)
        first = await asyncio.wait_for(reader.read(65536), cloudflare.first_byte_limit)
    except asyncio.TimeoutError:
        writer.close()
        return "no answer in time", None
    except OSError:
        first = b""
    if not first:
        writer.close()
        return "closed without a word", None
    return "answered", (reader, writer, first)


async def look_again(connectors, found):
    """Lists the connectors again, each Docker apart from the others, until `found` says there is one to ask or
    every Docker was listed: a Docker that does not answer keeps no request of another's tunnel waiting. Answers
    the Dockers that were not listed, each with why, among those it waited for."""
    loop = asyncio.get_running_loop()
    dockers, asked_for_hosts = await loop.run_in_executor(None, connectors.dockers)
    unlisted = {} if asked_for_hosts else {"the second hosts": SILENT}

    where = {loop.run_in_executor(None, connectors.refresh_one, docker, host): host or THIS_MACHINE for docker, host in dockers}
    pending = set(where)
    while pending and not found():
        done, pending = await asyncio.wait(pending, return_when=asyncio.FIRST_COMPLETED)
        unlisted.update((where[listing], listing.result()) for listing in done if listing.result() != LISTED)
    return unlisted


def gave_nothing(cloudflare, connector, result):
    """The sentence for a connector that was asked and did not answer."""
    how = {"no connection": f"took no connection within {cloudflare.connect_limit} s",
           "no answer in time": f"took the request and said nothing within {cloudflare.first_byte_limit} s",
           "closed without a word": "took the request and closed the connection without a word"}[result]
    return f"the connector {connector.id} on {connector.where} {how}"


async def open_upstream(cloudflare, host, tunnel_id, service, head):
    """The connector of the tunnel that answers the request `head` for `service`: its streams and what it said so
    far, or None with why, as (the `x-stand-in` name of the answer, its status, the cause).

    Only the tunnel's own connectors are asked, those kept first; Docker is asked for them again once, when none of
    those took the request. A request a connector took is never sent to another: the next one is asked only when
    this one took no connection, or when a second host's took one and gave nothing but is no longer among the
    connectors that run there: its forwarder, left behind, took the connection, and no connector the request. On
    this machine nothing stands between, so a connection taken there is the connector's own, gone since or not.
    A tunnel has no connector only when every Docker was listed and every connector listed was read; else the
    answer says which was not, as which tunnel an unread connector serves is not known."""
    token = cloudflare.token(tunnel_id)
    connectors, loop = cloudflare.connectors, asyncio.get_running_loop()
    asked, causes, unlisted = set(), [], {}

    def left():
        return [connector for connector in connectors.of(token) if connector.key not in asked]

    def log(entry):
        if cloudflare.log is not None:
            cloudflare.log.write({**entry, "tunnel": tunnel_id, "host": host})

    def not_listed(where, why):
        unlisted[where] = why
        log({"listing": why, "docker": where})

    for listed_again in (False, True):
        if listed_again and not left():
            for where, why in (await look_again(connectors, left)).items():
                not_listed(where, why)
        for connector in cloudflare.in_turn(left()):
            asked.add(connector.key)
            started = time.monotonic()
            result, opened = await ask(cloudflare, connector, f"{token} {service}\n".encode() + head)
            log({"connector": connector.id, "result": result, "ms": round((time.monotonic() - started) * 1000)})
            if opened is not None:
                return opened, None
            causes.append(gave_nothing(cloudflare, connector, result))
            if result == "no connection":
                # The request went nowhere, so another connector of the tunnel may have it.
                connectors.forget(connector)
                continue
            if result == "closed without a word":
                connectors.forget(connector)
            # The request was taken: by the connector itself on this machine, where the connection is made to it. On
            # a second host the forwarder takes the connection, so a connector that is gone from there did not get it.
            listing = await loop.run_in_executor(None, connectors.refresh_one, connector.docker, connector.host)
            if listing != LISTED:
                not_listed(connector.where, listing)
            if connector.host is None or listing != LISTED or connectors.runs(connector):
                return None, ("edge-connector-gave-nothing", 502, f"{causes[-1]}, and a request a connector took is not sent to another")
            causes[-1] += ", and is no longer among the connectors that run there: its forwarder took the connection, no connector the request"
    unread = connectors.not_read()
    for id, where, why in unread:
        log({"unread": id, "docker": where, "why": why})
    doubts = []
    if unlisted:
        doubts.append(f"not every Docker could be listed ({'; '.join(f'{where}: {why}' for where, why in sorted(unlisted.items()))})")
    if unread:
        doubts.append(f"not every connector that runs could be read ({'; '.join(f'the connector {id} on {where}: {why}' for id, where, why in unread)})")
    doubt = " and ".join(doubts)
    if causes:
        others = f"; whether another runs is not known, as {doubt}" if doubt else ""
        return None, ("edge-connector-gave-nothing", 502, f"no connector of the tunnel {tunnel_id} took the request: {'; '.join(causes)}{others}")
    if doubt:
        return None, ("edge-connectors-not-listed" if unlisted else "edge-connector-not-read", 502,
                      f"no connector is kept for the tunnel {tunnel_id}, and whether one runs is not known, as {doubt}")
    return None, ("edge-no-connector", 530, f"no connector runs for the tunnel {tunnel_id}")


async def answer_unopened(cloudflare, writer, host, tunnel_id, unopened):
    """What the edge says when no connector answered: 530 for a tunnel without one, as Cloudflare (error 1033),
    else 502, each with its cause."""
    said, status, why = unopened
    if cloudflare.log is not None:
        cloudflare.log.write({"answered": said, "host": host, "tunnel": tunnel_id, "status": status, "why": why})
    code = "error code: 1033\n" if status == 530 else ""
    await answer_status(writer, status, said, f"{code}the stand-in's edge: {why}\n")


async def edge_connection(cloudflare, reader, writer):
    try:
        head = await reader.readuntil(b"\r\n\r\n")
        path, host, head = edge_head(head)
        routed = cloudflare.route(host, path)
        if routed is None:
            return await answer_status(writer, 404, "edge-no-route")
        tunnel_id, service = routed
        if service.startswith("http_status:"):
            return await answer_status(writer, service.removeprefix("http_status:"), "edge-rule")
        if cloudflare.log is not None:
            cloudflare.log.write({"edge": host, "path": path})
        # A request's body is sent on only once its head was answered, unless it goes straight to a service.
        target = urllib.parse.urlsplit(service)
        if target.hostname == "localhost" or re.fullmatch(r"[0-9.]+", target.hostname):
            upstream_reader, upstream_writer = await asyncio.open_connection(target.hostname, target.port or 80)
            upstream_writer.write(head)
        else:
            # The tunnel is the one the service was read with, whatever the CNAME names by now.
            opened, unopened = await open_upstream(cloudflare, host, tunnel_id, f"{target.hostname}:{target.port or 80}", head)
            if opened is None:
                return await answer_unopened(cloudflare, writer, host, tunnel_id, unopened)
            upstream_reader, upstream_writer, first = opened
            writer.write(first)
        await asyncio.gather(pipe(reader, upstream_writer), pipe(upstream_reader, writer))
    except (ConnectionError, asyncio.IncompleteReadError, asyncio.LimitOverrunError, IndexError, KeyError, ssl.SSLError):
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
    keep_refreshed(cloudflare.connectors, log=cloudflare.log)
    serve_cli(stub.server, f"cloudflare stub on {stub.url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
