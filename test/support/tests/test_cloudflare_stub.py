import asyncio
import contextlib
import http.server
import io
import json
import re
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import time
import unittest
import unittest.mock
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from stubs import cloudflare as stand_in  # noqa: E402
from stubs.cloudflare import (ADDRESSES, BUSY, CONNECTOR_LABEL, FIRST_BYTE_LIMIT, FORWARD_PORT, HERE, HOST_LABEL,  # noqa: E402
                               LISTED, REFRESH_EVERY, SILENT, Cloudflare, CloudflareStub, Connectors, dns_answer, edge_connection,
                               keep_refreshed, serve_edge, serve_tunnel_edge, takes_connections)

MOVE_STAGE = Path(__file__).resolve().parents[3] / "scripts/ci/host-e2e/move.sh"


def free_port(kind=socket.SOCK_STREAM):
    with socket.socket(socket.AF_INET, kind) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


STUB = Path(__file__).resolve().parents[1] / "stubs" / "cloudflare.py"


def edge_certificate(directory):
    """A self-signed certificate and key for *.e2e.test in `directory`."""
    cert, key = Path(directory, "edge.pem"), Path(directory, "edge-key.pem")
    subprocess.run(["openssl", "req", "-x509", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                    "-subj", "/CN=e2e.test", "-addext", "subjectAltName=DNS:*.e2e.test", "-days", "1",
                    "-keyout", str(key), "-out", str(cert)], check=True, capture_output=True)
    return str(cert), str(key)


def query(name, qtype=1):
    labels = b"".join(bytes([len(part)]) + part.encode() for part in name.split("."))
    return b"\x12\x34\x01\x00\x00\x01\x00\x00\x00\x00\x00\x00" + labels + b"\x00" + qtype.to_bytes(2, "big") + b"\x00\x01"


class Health(http.server.BaseHTTPRequestHandler):
    def log_message(self, *args):
        pass

    def do_GET(self):
        body = json.dumps({"ok": True, "path": self.path, "connection": self.headers.get("Connection")}).encode()
        self.send_response(200)
        self.send_header("Content-Length", str(len(body)))
        self.end_headers()
        self.wfile.write(body)


class Docker:
    """Docker's stand-in for `Connectors`: the connector containers of this machine (`here`) and of each second host
    (`hosts`), as id -> (the token in its file, its address), and every command asked. A listing of a Docker named
    in `held` (None names this machine's) waits for that event, with no limit, as a paused host's would, and gives
    nothing; `asked` says one waits. The token of a container named in `read_held` is given only after that event:
    `reading` says its reading waits, and `read_twice` that it was asked for while it did. What is named in `fails`
    gets no answer: "hosts" (the listing of the second hosts), ("token", id) and ("address", id) of a container or
    of a second host, ("forwarder", host) for the start of one in that host."""

    def __init__(self):
        self.commands = []
        self.here = {}
        self.hosts = {}
        self.held = {}
        self.asked = threading.Event()
        self.read_held = {}
        self.reading = threading.Event()
        self.read_twice = threading.Event()
        self.fails = set()

    def __call__(self, command, limit=None):
        self.commands.append(command)
        host = command[3] if command[1:3] == ["exec", "-i"] else None
        containers, rest = (self.hosts[host], command[5:]) if host else (self.here, command[1:])
        match rest:
            case ["ps", "-q", "--filter", label] if label == f"label={HOST_LABEL}":
                return None if "hosts" in self.fails else "\n".join(self.hosts)
            case ["ps", "-q", "--filter", label] if label == f"label={CONNECTOR_LABEL}":
                if host in self.held:
                    self.asked.set()
                    self.held[host].wait()
                    return None
                return "\n".join(containers)
            case ["exec", id, "sh", "-c", 'cat "$TUNNEL_TOKEN_FILE"']:
                if id in self.read_held:
                    (self.read_twice if self.reading.is_set() else self.reading).set()
                    self.read_held[id].wait()
                return None if ("token", id) in self.fails else containers[id][0] + "\n"
            case ["inspect", "-f", form, id] if form == ADDRESSES:
                if ("address", id) in self.fails:
                    return None
                return "10.9.9.9 " if id in self.hosts else f"{containers[id][1]} "
            case ["exec", "-d", inside, "nc", "-lk", "-p", _, "-e", "nc", _, "8080"]:
                return None if ("forwarder", inside) in self.fails else ""
        raise AssertionError(f"a Docker command the stand-in does not run: {command}")

    def listings(self):
        return [command for command in self.commands if "ps" in command]

    def reads(self):
        """The readings of a container's token."""
        return [command for command in self.commands if command[-1].startswith("cat ")]

    def forwarders(self):
        return [command for command in self.commands if "-d" in command]


class WatchedLock:
    """A lock that sets `waited` when it is asked for while it is held."""

    def __init__(self, waited):
        self.lock, self.waited = threading.Lock(), waited

    def acquire(self, timeout=-1):
        if self.lock.locked():
            self.waited.set()
        return self.lock.acquire(timeout=timeout)

    def release(self):
        self.lock.release()


class Kept:
    """The request log, with something done at each entry written: `at(entry)`."""

    def __init__(self, log, at):
        self.log, self.at = log, at

    def write(self, entry):
        self.log.write(entry)
        self.at(entry)


class CloudflareStubTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        self.addCleanup(self.dir.cleanup)
        self.stub = CloudflareStub("e2e.test", "127.0.0.1", log=Path(self.dir.name, "requests.jsonl")).start()
        self.cloudflare = self.stub.cloudflare

    def tearDown(self):
        self.stub.stop()

    def call(self, method, path, body=None):
        data = json.dumps(body).encode() if body is not None else None
        request = urllib.request.Request(self.stub.url + "/client/v4" + path, data=data, method=method)
        try:
            with urllib.request.urlopen(request) as answer:
                return answer.status, json.loads(answer.read())
        except urllib.error.HTTPError as error:
            with error:
                return error.code, json.loads(error.read())

    def call_stub(self, method, path):
        with urllib.request.urlopen(urllib.request.Request(self.stub.url + path, data=b"", method=method)) as answer:
            return json.loads(answer.read())

    def bring_up(self, name, service):
        """A tunnel with an ingress for `name` to `service`, and the CNAME pointing `name` at it."""
        _status, created = self.call("POST", "/accounts/a1/cfd_tunnel", {"name": "symphony-e2e", "config_src": "cloudflare"})
        tunnel = created["result"]["id"]
        rules = [{"hostname": name, "path": "^(/api/v1/health)(/.*)?$", "service": service}, {"service": "http_status:404"}]
        self.call("PUT", f"/accounts/a1/cfd_tunnel/{tunnel}/configurations", {"config": {"ingress": rules}})
        self.call("POST", "/zones/z1/dns_records", {"type": "CNAME", "name": name, "content": f"{tunnel}.cfargotunnel.com", "proxied": True})
        return tunnel

    def test_any_token_may_do_everything_and_probes_are_refused_as_invalid(self):
        self.assertEqual(self.call("GET", "/user/tokens/verify")[1]["result"]["status"], "active")
        zones = self.call("GET", "/zones?page=1&per_page=50")[1]["result"]
        self.assertEqual(zones, [{"id": "z1", "name": "e2e.test", "account": {"id": "a1", "name": "e2e"}}])
        self.assertEqual(self.call("POST", "/accounts/a1/cfd_tunnel", {})[0], 400)
        self.assertEqual(self.call("POST", "/zones/z1/dns_records", {})[0], 400)
        self.assertEqual(self.call("GET", "/accounts/a1/cfd_tunnel/missing")[0], 404)

    def test_a_tunnel_is_healthy_once_dialled_its_token_runs_it_and_it_deletes(self):
        tunnel = self.bring_up("one.e2e.test", "http://127.0.0.1:1")
        self.assertEqual(self.call("GET", "/accounts/a1/cfd_tunnel?name=symphony-e2e&is_deleted=false")[1]["result"][0]["id"], tunnel)
        self.assertEqual(self.call("GET", f"/accounts/a1/cfd_tunnel/{tunnel}")[1]["result"]["status"], "inactive")
        token = json.loads(__import__("base64").b64decode(self.call("GET", f"/accounts/a1/cfd_tunnel/{tunnel}/token")[1]["result"]))
        self.assertEqual((token["a"], token["t"]), ("a1", tunnel))

        port = free_port(socket.SOCK_DGRAM)
        serve_tunnel_edge(self.cloudflare, "127.0.0.1", port)
        with socket.socket(socket.AF_INET, socket.SOCK_DGRAM) as connector:
            connector.sendto(b"quic", ("127.0.0.1", port))
        for _ in range(50):
            if self.cloudflare.dialled:
                break
            threading.Event().wait(0.05)
        self.assertEqual(self.call("GET", f"/accounts/a1/cfd_tunnel/{tunnel}")[1]["result"]["status"], "healthy")
        self.assertGreaterEqual(self.cloudflare.state()["dials"], 1)

        # Dials are counted from a reset; the tunnel stays healthy.
        self.assertEqual(self.call_stub("POST", "/_stub/reset_dials"), {"dials": 0})
        self.assertEqual(self.cloudflare.state()["dials"], 0)
        self.assertEqual(self.call("GET", f"/accounts/a1/cfd_tunnel/{tunnel}")[1]["result"]["status"], "healthy")

        self.assertEqual(self.call("DELETE", f"/accounts/a1/cfd_tunnel/{tunnel}/connections")[0], 200)
        self.assertEqual(self.call("DELETE", f"/accounts/a1/cfd_tunnel/{tunnel}")[0], 200)
        self.assertEqual(self.call("DELETE", f"/accounts/a1/cfd_tunnel/{tunnel}")[0], 404)

    def test_a_write_of_rules_can_be_left_without_an_answer_and_done_late(self):
        tunnel = self.bring_up("one.e2e.test", "http://old:1")
        path = f"/accounts/a1/cfd_tunnel/{tunnel}/configurations"
        rules = [{"hostname": "one.e2e.test", "service": "http://new:1"}]
        ingress = lambda: self.call("GET", path)[1]["result"]["config"]["ingress"]  # noqa: E731
        before = ingress()
        self.assertEqual(self.call_stub("POST", "/_stub/land"), {"ingress": None})

        self.call_stub("POST", "/_stub/lose_next_rules")
        data = json.dumps({"config": {"ingress": rules}}).encode()
        with self.assertRaises(TimeoutError):
            urllib.request.urlopen(urllib.request.Request(self.stub.url + "/client/v4" + path, data=data, method="PUT"), timeout=0.2)
        self.assertEqual(ingress(), before)
        self.assertTrue(self.cloudflare.state()["refusing"])
        self.assertEqual(self.call("PUT", path, {"config": {"ingress": []}})[0], 403)

        self.assertEqual(self.call_stub("POST", "/_stub/land"), {"ingress": rules})
        self.assertEqual(ingress(), rules)
        self.assertEqual(self.call("PUT", path, {"config": {"ingress": before}})[0], 200)
        self.assertEqual(self.call_stub("POST", "/_stub/land"), {"ingress": rules})
        self.assertEqual(ingress(), rules)

    def test_dns_answers_a_name_with_a_cname_to_a_live_tunnel_unless_held(self):
        self.assertEqual(dns_answer(self.cloudflare, query("one.e2e.test"))[3] & 0x0F, 3)
        self.bring_up("one.e2e.test", "http://127.0.0.1:1")
        answer = dns_answer(self.cloudflare, query("one.e2e.test"))
        self.assertEqual(answer[3] & 0x0F, 0)
        self.assertEqual(answer[-4:], socket.inet_aton("127.0.0.1"))
        self.assertEqual(int.from_bytes(answer[6:8], "big"), 1)
        self.assertEqual(int.from_bytes(dns_answer(self.cloudflare, query("one.e2e.test", 28))[6:8], "big"), 0)

        urllib.request.urlopen(urllib.request.Request(self.stub.url + "/_stub/hold?name=one.e2e.test", method="POST"))
        self.assertEqual(dns_answer(self.cloudflare, query("one.e2e.test"))[3] & 0x0F, 3)
        urllib.request.urlopen(urllib.request.Request(self.stub.url + "/_stub/release?name=one.e2e.test", method="POST"))
        self.assertEqual(dns_answer(self.cloudflare, query("one.e2e.test"))[3] & 0x0F, 0)

        records = self.call("GET", "/zones/z1/dns_records?name=one.e2e.test")[1]["result"]
        self.assertEqual(self.call("PATCH", f"/zones/z1/dns_records/{records[0]['id']}", {"content": "elsewhere.example"})[0], 200)
        self.assertEqual(dns_answer(self.cloudflare, query("one.e2e.test"))[3] & 0x0F, 3)
        self.assertEqual(self.call("DELETE", f"/zones/z1/dns_records/{records[0]['id']}")[0], 200)
        self.assertEqual(self.call("GET", f"/zones/z1/dns_records/{records[0]['id']}")[0], 404)

    def connector(self, token, name, hangs=None):
        """A connector container's stand-in: it answers `name` and the service asked for, to `token`'s tunnel only,
        and keeps every first line it was sent in `calls`. With `hangs`, it says nothing until that event."""
        calls = []

        class Connector(socketserver.StreamRequestHandler):
            def handle(self):
                given, service = self.rfile.readline().decode().split()
                calls.append((given, service))
                if hangs is not None:
                    hangs.wait()
                elif given == token:
                    self.wfile.write(f"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{name} {service}".encode())

        server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Connector)
        server.daemon_threads = True
        server.calls = calls
        threading.Thread(target=server.serve_forever, args=(0.01,), daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server

    def site(self, name, service="http://site:3000"):
        """A tunnel that passes `name` to a service named as a container, dialled: the tunnel and its token."""
        _status, created = self.call("POST", "/accounts/a1/cfd_tunnel", {"name": name})
        tunnel = created["result"]["id"]
        rules = [{"hostname": name, "path": "^/marker$", "service": "http_status:204"}, {"hostname": name, "service": service},
                 {"service": "http_status:404"}]
        self.call("PUT", f"/accounts/a1/cfd_tunnel/{tunnel}/configurations", {"config": {"ingress": rules}})
        self.call("POST", "/zones/z1/dns_records", {"type": "CNAME", "name": name, "content": f"{tunnel}.cfargotunnel.com"})
        self.cloudflare.dialled = True
        return tunnel, self.call("GET", f"/accounts/a1/cfd_tunnel/{tunnel}/token")[1]["result"]

    def edge_certificate(self):
        """A certificate of the edge's for `*.e2e.test` and its key, as files kept for as long as the test."""
        cert, key = Path(self.dir.name, "edge.pem"), Path(self.dir.name, "edge-key.pem")
        subprocess.run(["openssl", "req", "-x509", "-nodes", "-newkey", "ec", "-pkeyopt", "ec_paramgen_curve:P-256",
                        "-subj", "/CN=e2e.test", "-addext", "subjectAltName=DNS:*.e2e.test", "-days", "1",
                        "-keyout", str(key), "-out", str(cert)], check=True, capture_output=True)
        return str(cert), str(key)

    def docker(self):
        """Docker's stand-in, asked by the stub's connectors: a container's address is the port its stand-in has."""
        docker = Docker()
        self.cloudflare.connectors = Connectors(says=docker, at=lambda port: ("127.0.0.1", int(port)), listens=lambda address: True)
        return docker

    def edge(self):
        """The edge, served without TLS for as long as the test: what it answers a GET of `path` at `host`, as
        (the head's lines, the body)."""
        loop = asyncio.new_event_loop()
        serving = threading.Thread(target=loop.run_forever, daemon=True)
        serving.start()
        serve = asyncio.start_server(lambda r, w: edge_connection(self.cloudflare, r, w), "127.0.0.1", 0)
        server = asyncio.run_coroutine_threadsafe(serve, loop).result(10)
        address = server.sockets[0].getsockname()

        def stop():
            loop.call_soon_threadsafe(server.close)
            loop.call_soon_threadsafe(loop.stop)
            serving.join(10)
            loop.close()

        self.addCleanup(stop)

        def get(host, path="/", timeout=30):
            with socket.create_connection(address, timeout=timeout) as connection:
                connection.sendall(f"GET {path} HTTP/1.1\r\nHost: {host}\r\n\r\n".encode())
                answer = b""
                while chunk := connection.recv(4096):
                    answer += chunk
            head, _, body = answer.decode().partition("\r\n\r\n")
            return head.split("\r\n"), body

        return get

    def attempts(self):
        return [(entry["connector"], entry["result"]) for entry in self.stub.requests if "connector" in entry]

    def test_a_request_reaches_the_connectors_of_its_own_tunnel_only_each_in_turn(self):
        shop, shop_token = self.site("shop.e2e.test")
        other, other_token = self.site("other.e2e.test", "http://api:4000")
        docker, get = self.docker(), self.edge()
        one, two = self.connector(shop_token, "one"), self.connector(shop_token, "two")
        third, far = self.connector(other_token, "third"), self.connector(other_token, "far")
        docker.here = {"c1": (shop_token, one.server_address[1]), "c3": (other_token, third.server_address[1]),
                       "c2": (shop_token, two.server_address[1])}
        docker.hosts = {"sites-1": {"c4": (other_token, far.server_address[1])}}

        answers = [get("shop.e2e.test") for _ in range(6)]
        self.assertEqual({head[0] for head, _body in answers}, {"HTTP/1.1 200 OK"})
        self.assertEqual({body for _head, body in answers}, {"one site:3000", "two site:3000"})
        # Not one connection reached a connector of the other tunnel, on this machine or on the second host.
        self.assertEqual((third.calls, far.calls), ([], []))
        self.assertEqual(sorted(one.calls + two.calls), [(shop_token, "site:3000")] * 6)

        # The other tunnel's requests go to its own connector, once the one no forwarder of this test reaches is gone.
        docker.hosts = {"sites-1": {}}
        self.cloudflare.connectors.refresh()
        self.assertEqual(get("other.e2e.test")[1], "third api:4000")
        self.assertEqual(len(one.calls + two.calls), 6)
        logged = [entry for entry in self.stub.requests if "connector" in entry]
        self.assertEqual({(entry["tunnel"], entry["connector"]) for entry in logged}, {(shop, "c1"), (shop, "c2"), (other, "c3")})
        self.assertTrue(all(entry["result"] == "answered" and entry["ms"] >= 0 and entry["host"].endswith(".e2e.test") for entry in logged))
        # What the request log keeps says no token.
        self.assertNotIn(shop_token, json.dumps(self.stub.requests))

    def test_a_tunnel_without_a_connector_answers_530_and_each_answer_of_the_edges_own_names_it(self):
        tunnel, token = self.site("shop.e2e.test")
        _other, other_token = self.site("other.e2e.test")
        docker, get = self.docker(), self.edge()
        another = self.connector(other_token, "another")
        docker.here = {"c9": (other_token, another.server_address[1])}

        head, body = get("shop.e2e.test")
        self.assertEqual(head[0], "HTTP/1.1 530 Edge")
        self.assertIn("x-stand-in: edge-no-connector", head)
        self.assertIn("error code: 1033", body)
        self.assertIn(tunnel, body)
        self.assertEqual(another.calls, [])
        self.assertIn({"answered": "edge-no-connector", "host": "shop.e2e.test", "tunnel": tunnel, "status": 530,
                       "why": f"no connector runs for the tunnel {tunnel}"}, self.stub.requests)

        # A rule's own status and a name or path no rule takes are the edge's too; a connector's answer is not.
        head, _body = get("shop.e2e.test", "/marker")
        self.assertEqual((head[0], "x-stand-in: edge-rule" in head), ("HTTP/1.1 204 Edge", True))
        head, _body = get("nowhere.e2e.test")
        self.assertEqual((head[0], "x-stand-in: edge-no-route" in head), ("HTTP/1.1 404 Edge", True))
        head, body = get("other.e2e.test")
        self.assertEqual((head[0], body), ("HTTP/1.1 200 OK", "another site:3000"))
        self.assertFalse([line for line in head if line.lower().startswith("x-stand-in")])

    def test_a_connector_that_took_the_request_and_says_nothing_is_a_502_kept_and_no_other_gets_the_request(self):
        tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        released = threading.Event()
        self.addCleanup(released.set)
        one, two = self.connector(token, "one", hangs=released), self.connector(token, "two", hangs=released)
        docker.here = {"c1": (token, one.server_address[1]), "c2": (token, two.server_address[1])}
        self.cloudflare.connectors.refresh()
        kept = self.cloudflare.connectors.of(token)
        # The limit is over at once: no real wait decides what this test sees.
        self.cloudflare.first_byte_limit = 0

        head, body = get("shop.e2e.test", timeout=5)
        self.assertEqual((head[0], "x-stand-in: edge-connector-gave-nothing" in head), ("HTTP/1.1 502 Edge", True))
        # The request went to one connector of the tunnel, and to no other after it.
        (asked, result), = self.attempts()
        self.assertEqual(result, "no answer in time")
        self.assertIn(f"the connector {asked} on this machine took the request and said nothing within 0 s", body)
        self.assertIn("a request a connector took is not sent to another", body)
        self.assertIn({"answered": "edge-connector-gave-nothing", "host": "shop.e2e.test", "tunnel": tunnel, "status": 502,
                       "why": body.removeprefix("the stand-in's edge: ").strip()}, self.stub.requests)
        # The one that hung is kept as it was read: its token is not read again, now or at the next listing.
        self.cloudflare.connectors.refresh()
        self.assertEqual([id(connector) for connector in self.cloudflare.connectors.of(token)], [id(connector) for connector in kept])
        self.assertEqual(len(docker.reads()), 2)

    def test_a_connector_that_closes_without_a_word_while_another_of_its_tunnel_runs_is_a_502_not_asked_again(self):
        _tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        # One connector of the tunnel drops every request it takes; the other answers.
        drops, live = self.connector("no-tunnel", "drops"), self.connector(token, "live")
        docker.here = {"c1": (token, drops.server_address[1]), "c2": (token, live.server_address[1])}

        # Requests go to one or the other, in turn: one that was dropped is the edge's 502, and is not sent to the
        # other connector. Each request asked one connector, whichever it was.
        answers = [get("shop.e2e.test")[0][0] for _ in range(4)]
        self.assertEqual(set(answers), {"HTTP/1.1 200 OK", "HTTP/1.1 502 Edge"})
        attempts = self.attempts()
        self.assertEqual(len(attempts), 4)
        self.assertEqual(set(attempts), {("c1", "closed without a word"), ("c2", "answered")})
        self.assertEqual(len(live.calls), answers.count("HTTP/1.1 200 OK"))

    def test_a_request_goes_to_the_next_connector_of_this_machine_only_when_one_took_no_connection(self):
        _tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        dead, live = self.connector(token, "dead"), self.connector(token, "live")
        docker.here = {"c1": (token, dead.server_address[1]), "c2": (token, live.server_address[1])}
        self.cloudflare.connectors.refresh()
        dead.shutdown()
        dead.server_close()

        # No connection: the request went nowhere, so the other connector kept for the tunnel has it, twice in two.
        asked = list(docker.commands)
        self.assertEqual([get("shop.e2e.test")[1] for _ in range(2)], ["live site:3000"] * 2)
        self.assertEqual(sorted(self.attempts()), [("c1", "no connection"), ("c2", "answered"), ("c2", "answered")])
        self.assertEqual(docker.commands, asked)

        # A connection taken on this machine is the connector's own: one that took the request, closed, and is gone
        # from those that run by the time Docker is asked had the request, so the one in its place is not sent it.
        gone, new = self.connector("no-tunnel", "gone"), self.connector(token, "new")
        docker.here = {"c3": (token, gone.server_address[1])}
        self.cloudflare.connectors.refresh()
        docker.here = {"c4": (token, new.server_address[1])}
        head, body = get("shop.e2e.test")
        self.assertEqual((head[0], "x-stand-in: edge-connector-gave-nothing" in head), ("HTTP/1.1 502 Edge", True))
        self.assertIn("the connector c3 on this machine took the request and closed the connection without a word, "
                      "and a request a connector took is not sent to another", body)
        self.assertEqual(self.attempts()[-1], ("c3", "closed without a word"))
        self.assertEqual((gone.calls, new.calls), ([(token, "site:3000")], []))
        # The one in its place was read by the listing that found the other gone, and has the next request.
        self.assertEqual(get("shop.e2e.test")[1], "new site:3000")

    def test_a_forwarder_left_of_a_second_hosts_connector_that_is_gone_took_no_request_so_the_one_in_its_place_has_it(self):
        _tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        # The forwarder to a second host's connector, here: a connection to the stand-in the container's address names.
        self.cloudflare.connectors.forwarded = lambda host, address: (("127.0.0.1", int(address)), None)
        left_behind, new = self.connector("no-tunnel", "left behind"), self.connector(token, "new")
        docker.hosts = {"sites-1": {"c3": (token, left_behind.server_address[1])}}
        self.cloudflare.connectors.refresh()
        docker.hosts = {"sites-1": {"c4": (token, new.server_address[1])}}

        # The forwarder took the connection and closed it: the connector is no longer among those that run there,
        # so no connector had the request, and the one that took its place is asked.
        self.assertEqual(get("shop.e2e.test")[1], "new site:3000")
        self.assertEqual(self.attempts(), [("c3", "closed without a word"), ("c4", "answered")])

        # One that still runs there took the request itself: no other connector of the tunnel is sent it.
        drops, other = self.connector("no-tunnel", "drops"), self.connector(token, "other")
        docker.hosts = {"sites-1": {"c5": (token, drops.server_address[1])}}
        self.cloudflare.connectors.refresh()
        docker.hosts["sites-1"]["c6"] = (token, other.server_address[1])
        head, body = get("shop.e2e.test")
        self.assertEqual((head[0], "x-stand-in: edge-connector-gave-nothing" in head), ("HTTP/1.1 502 Edge", True))
        self.assertIn("the connector c5 on sites-1 took the request and closed the connection without a word, "
                      "and a request a connector took is not sent to another", body)
        self.assertEqual(other.calls, [])

    def test_a_connector_that_takes_no_connection_within_the_limit_is_left(self):
        _tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        live = self.connector(token, "live")
        docker.here = {"c1": (token, live.server_address[1])}
        # The limit is over at once, so the connection to a connector that would answer is given up.
        self.cloudflare.connect_limit = 0

        head, body = get("shop.e2e.test")
        self.assertEqual((head[0], "x-stand-in: edge-connector-gave-nothing" in head), ("HTTP/1.1 502 Edge", True))
        self.assertIn("the connector c1 on this machine took no connection within 0 s", body)
        self.assertEqual(self.attempts(), [("c1", "no connection")])
        self.assertEqual(live.calls, [])

    def test_the_first_byte_limit_is_above_the_limit_of_the_move_stages_own_asking(self):
        # The stage asks with `curl -m N`: an answer that comes within N seconds is the stage's to judge, so the
        # stand-in may not give up on a connector before.
        asked_with = re.findall(r"curl -sS -m (\d+) --cacert", MOVE_STAGE.read_text())
        self.assertEqual(len(asked_with), 1, "the move stage's one asking of the address")
        self.assertGreater(FIRST_BYTE_LIMIT, int(asked_with[0]))
        self.assertEqual(self.cloudflare.first_byte_limit, FIRST_BYTE_LIMIT)

    def test_a_cname_that_changes_tunnels_while_a_request_is_routed_sends_one_tunnels_service_to_its_own_connector(self):
        _first, first_token = self.site("shop.e2e.test", "http://site:3000")
        second, second_token = self.site("elsewhere.e2e.test")
        self.call("PUT", f"/accounts/a1/cfd_tunnel/{second}/configurations", {"config": {"ingress": [{"service": "http://api:4000"}]}})
        docker, get = self.docker(), self.edge()
        one, two = self.connector(first_token, "one"), self.connector(second_token, "two")
        docker.here = {"c1": (first_token, one.server_address[1]), "c2": (second_token, two.server_address[1])}
        record = self.call("GET", "/zones/z1/dns_records?name=shop.e2e.test")[1]["result"][0]["id"]

        # The name is switched to the second tunnel once the request was routed, before a connector is chosen.
        def switch(entry):
            if entry.get("edge") == "shop.e2e.test":
                self.assertEqual(self.call("PATCH", f"/zones/z1/dns_records/{record}", {"content": f"{second}.cfargotunnel.com"})[0], 200)

        self.cloudflare.log = Kept(self.cloudflare.log, switch)
        self.assertEqual(get("shop.e2e.test")[1], "one site:3000")
        self.assertEqual((one.calls, two.calls), ([(first_token, "site:3000")], []))
        # The next request is read whole from the second tunnel: its service, its connector.
        self.assertEqual(get("shop.e2e.test")[1], "two api:4000")
        self.assertEqual(self.cloudflare.route("shop.e2e.test", "/"), (second, "http://api:4000"))

    def test_a_listing_another_holds_is_said_so_and_never_answered_as_no_connector(self):
        tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        connectors = self.cloudflare.connectors
        live = self.connector(token, "live")
        docker.here = {"c1": (token, live.server_address[1])}
        # Another listing of this machine's Docker runs and does not end; the wait for it is over at once.
        docker.held[None] = threading.Event()
        other = threading.Thread(target=connectors.refresh_one, args=(HERE, None), daemon=True)
        other.start()
        self.addCleanup(other.join, 10)
        self.addCleanup(docker.held[None].set)
        self.assertTrue(docker.asked.wait(10))
        connectors.listing_limit = 0

        head, body = get("shop.e2e.test", timeout=5)
        self.assertEqual((head[0], "x-stand-in: edge-connectors-not-listed" in head), ("HTTP/1.1 502 Edge", True))
        self.assertNotIn("1033", body)
        self.assertIn(f"whether one runs is not known, as not every Docker could be listed (this machine: {BUSY})", body)
        self.assertIn({"listing": BUSY, "docker": "this machine", "host": "shop.e2e.test", "tunnel": tunnel}, self.stub.requests)
        self.assertEqual([entry["answered"] for entry in self.stub.requests if "answered" in entry], ["edge-connectors-not-listed"])

        # A Docker that gives no answer is not "no connector" either; one that was listed and has none is.
        docker.held[None].set()
        other.join(10)
        self.assertEqual(connectors.refresh_one(HERE, None), SILENT)
        head, body = get("shop.e2e.test")
        self.assertEqual(head[0], "HTTP/1.1 502 Edge")
        self.assertIn(f"this machine: {SILENT}", body)
        del docker.held[None]
        docker.here = {}
        self.assertEqual(connectors.refresh_one(HERE, None), LISTED)
        self.assertEqual(get("shop.e2e.test")[0][0], "HTTP/1.1 530 Edge")

    def test_a_connector_that_runs_and_could_not_be_read_is_said_so_and_never_answered_as_no_connector(self):
        tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        connectors = self.cloudflare.connectors
        live = self.connector(token, "live")
        docker.here = {"c1": (token, live.server_address[1])}

        def unread(why):
            """The edge's answer while the one connector that runs could not be read, for `why` (what it is once the
            edge answered, when it is a function): what the log says was not read."""
            logged = len(self.stub.requests)
            head, body = get("shop.e2e.test")
            why = why() if callable(why) else why
            self.assertEqual((head[0], "x-stand-in: edge-connector-not-read" in head), ("HTTP/1.1 502 Edge", True))
            self.assertNotIn("1033", body)
            self.assertEqual(body, f"the stand-in's edge: no connector is kept for the tunnel {tunnel}, and whether one runs is not "
                             f"known, as not every connector that runs could be read ({why})\n")
            new = self.stub.requests[logged:]
            self.assertEqual([entry["answered"] for entry in new if "answered" in entry], ["edge-connector-not-read"])
            return [entry for entry in new if "unread" in entry]

        # Its token, then its address: which tunnel it serves, or where it is, is not known, and the log says which.
        docker.fails = {("token", "c1")}
        self.assertEqual(unread("the connector c1 on this machine: the token in its file was not given"),
                         [{"unread": "c1", "docker": "this machine", "why": "the token in its file was not given",
                           "host": "shop.e2e.test", "tunnel": tunnel}])
        docker.fails = {("address", "c1")}
        unread("the connector c1 on this machine: its address was not given")
        self.assertEqual(live.calls, [])
        # Read at the next listing, it has the request.
        docker.fails = set()
        self.assertEqual(get("shop.e2e.test")[1], "live site:3000")
        self.assertEqual(connectors.not_read(), [])

        # A second host's: the forwarder to it, which is not started, or takes no connection.
        docker.here, docker.hosts = {}, {"sites-1": {"c2": (token, "172.19.0.3")}}
        docker.fails = {("address", "sites-1")}
        connectors.refresh()
        unread("the connector c2 on sites-1: the address of its host sites-1 was not given, so no forwarder to it was started")
        docker.fails = {("forwarder", "sites-1")}
        unread("the connector c2 on sites-1: the forwarder to it could not be started in its host sites-1")
        docker.fails, connectors.listens = set(), lambda address: False
        # Each listing starts another forwarder for it, at the next port.
        (entry,) = unread(lambda: "the connector c2 on sites-1: the forwarder to it in its host sites-1 took no connection at "
                          f"10.9.9.9:{FORWARD_PORT + connectors.forwarders}")
        self.assertEqual((entry["unread"], entry["docker"]), ("c2", "sites-1"))

        # With a Docker that was not listed as well, both are said, under the name of the first.
        docker.fails = {"hosts"}
        head, body = get("shop.e2e.test")
        self.assertIn("x-stand-in: edge-connectors-not-listed", head)
        self.assertIn(f"as not every Docker could be listed (the second hosts: {SILENT}) and not every connector that runs could be read "
                      "(the connector c2 on sites-1: the forwarder to it", body)

        # Gone from its Docker, or its second host gone, it is no longer in doubt: the tunnel has no connector.
        docker.fails, docker.hosts = set(), {"sites-1": {}}
        self.assertEqual(get("shop.e2e.test")[0][0], "HTTP/1.1 530 Edge")
        docker.hosts = {"sites-1": {"c2": (token, "172.19.0.3")}}
        self.assertEqual(get("shop.e2e.test")[0][0], "HTTP/1.1 502 Edge")
        docker.hosts = {}
        self.assertEqual(get("shop.e2e.test")[0][0], "HTTP/1.1 530 Edge")
        self.assertEqual(connectors.not_read(), [])

    def test_the_wait_for_a_forwarder_to_listen_ends_within_about_two_seconds(self):
        spent = []

        def refused(address, timeout):
            spent.append(timeout)
            raise ConnectionRefusedError

        self.assertFalse(takes_connections(("10.9.9.9", 20001), connect=refused, sleep=spent.append))
        self.assertGreater(len(spent), 2)
        self.assertLessEqual(sum(spent), 2)

        class Taken:
            def close(self):
                pass

        self.assertTrue(takes_connections(("10.9.9.9", 20001), connect=lambda address, timeout: Taken(), sleep=spent.append))

    def test_a_connector_is_read_and_its_forwarder_started_once_when_two_listings_of_its_docker_coincide(self):
        docker, waited = Docker(), threading.Event()
        docker.read_twice = waited
        connectors = Connectors(says=docker, listens=lambda address: True, new_lock=lambda: WatchedLock(waited))
        docker.hosts = {"sites-1": {"c2": ("token-two", "172.19.0.3")}}
        docker.read_held["c2"] = threading.Event()
        self.addCleanup(docker.read_held["c2"].set)
        (_here, (second, host)), _asked = connectors.dockers()

        # The listing beside the requests reads the new connector's token, and waits for it.
        beside = threading.Thread(target=connectors.refresh, daemon=True)
        beside.start()
        self.assertTrue(docker.reading.wait(10))
        # A request that found no connector for its tunnel lists the same Docker meanwhile: it comes to wait for the
        # first listing (or, without the lock of that Docker, to read the connector a second time).
        missed = threading.Thread(target=connectors.refresh_one, args=(second, host), daemon=True)
        missed.start()
        self.assertTrue(waited.wait(10))
        docker.read_held["c2"].set()
        beside.join(10)
        missed.join(10)

        self.assertEqual((beside.is_alive(), missed.is_alive()), (False, False))
        self.assertEqual((len(docker.reads()), len(docker.forwarders())), (1, 1))
        self.assertEqual([connector.address for connector in connectors.of("token-two")], [("10.9.9.9", FORWARD_PORT + 1)])

    def test_the_listing_beside_the_requests_goes_on_after_one_that_failed_and_says_why(self):
        stopped = threading.Event()

        class Listed:
            passes = 0

            def refresh(self):
                self.passes += 1
                if self.passes == 1:
                    raise RuntimeError("Docker said something no listing expects")
                if self.passes == 3:
                    stopped.set()

        listed = Listed()
        thread = keep_refreshed(listed, log=self.cloudflare.log, every=0, stopped=stopped)
        thread.join(10)
        self.assertFalse(thread.is_alive())
        self.assertEqual(listed.passes, 3)
        failed = [entry for entry in self.stub.requests if entry.get("listing") == "failed"]
        self.assertEqual(len(failed), 1)
        self.assertIn("RuntimeError: Docker said something no listing expects", failed[0]["why"])
        # Seldom enough to be no load on the runner: a request that needs a listing does it itself.
        self.assertTrue(3 <= REFRESH_EVERY <= 5)

    def test_the_stand_in_started_from_its_command_line_lists_the_connectors_beside_the_requests_with_its_requests_log(self):
        stopped, dns_served = threading.Event(), threading.Event()
        started = {}

        class Listed:
            passes = 0

            def refresh(self):
                self.passes += 1
                if self.passes == 1:
                    raise RuntimeError("Docker said something no listing expects")
                stopped.set()

        def beside(connectors, log=None):
            # The listing as the command line starts it, but for its pace, and ended by this test.
            started["listing"] = keep_refreshed(connectors, log=log, every=0, stopped=stopped)

        def dns(cloudflare, bound):
            started["dns"] = (cloudflare, bound)
            dns_served.set()

        # Each server it starts is a stand-in here, so that nothing is left listening or running behind the test; the
        # API's own is bound and never served.
        with unittest.mock.patch.multiple(
                stand_in, Connectors=Listed, keep_refreshed=beside, serve_dns=dns,
                bind=lambda name, kind, host, port, wait, reuse=False: (name, host, port),
                bind_tunnel_edge=lambda host, port, wait: ("tunnel edge", host, port),
                serve_tunnel_edge=lambda cloudflare, host, port, bound: started.update(tunnel_edge=(cloudflare, bound)),
                serve_edge=lambda cloudflare, address, port, cert, key, sock: started.update(edge=(cloudflare, sock, cert, key)),
                serve_cli=lambda server, banner: started.update(api=server)):
            self.addCleanup(stopped.set)
            self.assertEqual(stand_in.main(["--zone", "e2e.test", "--address", "127.0.0.1", "--dns-port", "15353", "--edge-port", "8443",
                                            "--edge-cert", "edge.pem", "--edge-key", "edge-key.pem", "--tunnel-edge", "127.0.0.1:7844",
                                            "--log", str(Path(self.dir.name, "started.jsonl"))]), 0)
        self.addCleanup(started["api"].server_close)
        cloudflare = started["api"].cloudflare
        started["listing"].join(10)
        self.assertFalse(started["listing"].is_alive())
        self.assertEqual(cloudflare.connectors.passes, 2)
        # The listing that failed is in the requests log the stand-in was started with: it was handed that log.
        logged = started["api"].request_log.entries()
        self.assertEqual([entry.get("listing") for entry in logged], ["failed"])
        self.assertIn("RuntimeError: Docker said something no listing expects", logged[0]["why"])
        self.assertTrue(dns_served.wait(10))
        self.assertEqual((started["dns"], started["tunnel_edge"], started["edge"]),
                         ((cloudflare, ("DNS", "127.0.0.1", 15353)), (cloudflare, ("tunnel edge", "127.0.0.1", 7844)),
                          (cloudflare, ("edge", "127.0.0.1", 8443), "edge.pem", "edge-key.pem")))

    def test_docker_is_asked_once_for_a_connector_not_at_each_request_and_again_when_it_is_replaced(self):
        _tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        old = self.connector(token, "old")
        docker.here = {"c1": (token, old.server_address[1])}

        self.assertEqual(get("shop.e2e.test")[1], "old site:3000")
        asked = list(docker.commands)
        self.assertEqual(len([command for command in asked if "cat" in command[-1]]), 1)
        self.assertEqual([get("shop.e2e.test")[1] for _ in range(5)], ["old site:3000"] * 5)
        self.assertEqual(docker.commands, asked)

        # Another container takes its place: the one kept takes no connection, Docker is asked, and the new one is read.
        old.shutdown()
        old.server_close()
        new = self.connector(token, "new")
        docker.here = {"c2": (token, new.server_address[1])}
        self.assertEqual(get("shop.e2e.test")[1], "new site:3000")
        self.assertEqual(self.attempts()[-2:], [("c1", "no connection"), ("c2", "answered")])
        self.assertEqual([connector.id for connector in self.cloudflare.connectors.of(token)], ["c2"])
        asked = list(docker.commands)
        self.assertEqual(get("shop.e2e.test")[1], "new site:3000")
        self.assertEqual(docker.commands, asked)

        # A listing off the request's path (the stub's own, every few seconds) finds a replacement before a request does.
        newer = self.connector(token, "newer")
        docker.here = {"c3": (token, newer.server_address[1])}
        self.cloudflare.connectors.refresh()
        asked = list(docker.commands)
        self.assertEqual(get("shop.e2e.test")[1], "newer site:3000")
        self.assertEqual(docker.commands, asked)

    def test_a_connector_that_closes_without_a_word_is_read_again_and_the_edge_answers_502(self):
        _tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        # A container kept from before it was started again with another tunnel's token.
        moved = self.connector("another-tunnel", "moved")
        docker.here = {"c1": (token, moved.server_address[1])}
        self.cloudflare.connectors.refresh()
        docker.here = {"c1": ("another-tunnel", moved.server_address[1])}

        head, body = get("shop.e2e.test")
        self.assertEqual((head[0], "x-stand-in: edge-connector-gave-nothing" in head), ("HTTP/1.1 502 Edge", True))
        self.assertIn("the connector c1 on this machine took the request and closed the connection without a word", body)
        self.assertEqual(self.attempts(), [("c1", "closed without a word")])
        self.assertEqual(self.cloudflare.connectors.of(token), [])
        self.assertEqual([connector.id for connector in self.cloudflare.connectors.of("another-tunnel")], ["c1"])
        self.assertEqual(get("shop.e2e.test")[0][0], "HTTP/1.1 530 Edge")

    def test_a_second_hosts_connector_is_reached_over_a_forwarder_started_once(self):
        docker = Docker()
        tried = []
        connectors = Connectors(says=docker, listens=lambda address: tried.append(address) or True)
        docker.here = {"c1": ("token-one", "172.18.0.5")}
        docker.hosts = {"sites-1": {"c2": ("token-two", "172.19.0.3")}}
        connectors.refresh()
        self.assertEqual([connector.address for connector in connectors.of("token-one")], [("172.18.0.5", 8080)])
        self.assertEqual([connector.address for connector in connectors.of("token-two")], [("10.9.9.9", FORWARD_PORT + 1)])
        forwarder = ["docker", "exec", "-d", "sites-1", "nc", "-lk", "-p", str(FORWARD_PORT + 1), "-e", "nc", "172.19.0.3", "8080"]
        self.assertEqual([command for command in docker.commands if "-d" in command], [forwarder])
        self.assertEqual(tried, [("10.9.9.9", FORWARD_PORT + 1)])

        # Listed again: nothing is read or started anew.
        asked = len(docker.commands)
        connectors.refresh()
        self.assertEqual(docker.commands[asked:], docker.listings()[-3:])
        self.assertEqual(connectors.listings, 4)

        # The second hosts could not be asked for: what is kept of them stays as it is, read and forwarded once.
        docker.fails = {"hosts"}
        self.assertEqual(connectors.dockers(), ([(HERE, None)], False))
        self.assertEqual(connectors.refresh(), {"this machine": LISTED})
        self.assertEqual([connector.address for connector in connectors.of("token-two")], [("10.9.9.9", FORWARD_PORT + 1)])
        docker.fails = set()
        connectors.refresh()
        self.assertEqual((len(docker.reads()), len(docker.forwarders())), (2, 1))

        # A second host whose Docker does not answer keeps its connector; one that is gone takes it along.
        docker.held["sites-1"] = threading.Event()
        docker.held["sites-1"].set()
        connectors.refresh()
        self.assertEqual([connector.id for connector in connectors.of("token-two")], ["c2"])
        docker.hosts = {}
        connectors.refresh()
        self.assertEqual((connectors.of("token-two"), [connector.id for connector in connectors.of("token-one")]), ([], ["c1"]))

        # A forwarder that does not come to listen: the connector is not kept, and is read again at the next listing.
        deaf = Connectors(says=docker, listens=lambda address: False)
        docker.hosts = {"sites-1": {"c2": ("token-two", "172.19.0.3")}}
        del docker.held["sites-1"]
        deaf.refresh()
        self.assertEqual(deaf.of("token-two"), [])
        deaf.listens = lambda address: True
        deaf.refresh()
        self.assertEqual([connector.address for connector in deaf.of("token-two")], [("10.9.9.9", FORWARD_PORT + 2)])

    def test_a_second_host_whose_docker_hangs_keeps_no_request_of_another_tunnel_waiting(self):
        _tunnel, token = self.site("shop.e2e.test")
        docker, get = self.docker(), self.edge()
        here = self.connector(token, "here")
        docker.hosts = {"sites-1": {}}
        docker.held["sites-1"] = threading.Event()
        self.addCleanup(docker.held["sites-1"].set)
        docker.here = {"c1": (token, here.server_address[1])}

        # Nothing is kept yet, so this request has Docker asked: it is answered while the second host's listing
        # still hangs, which only the end of this test releases. Were the request to wait for it, it would get no
        # answer at all, and the short limit here says so at once.
        self.assertEqual(get("shop.e2e.test", timeout=5)[1], "here site:3000")
        self.assertTrue(docker.asked.is_set())
        self.assertFalse(docker.held["sites-1"].is_set())

    def test_the_edge_passes_a_routed_name_and_path_on_and_answers_404_otherwise(self):
        upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Health)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.server_close)
        self.addCleanup(upstream.shutdown)
        self.bring_up("one.e2e.test", f"http://127.0.0.1:{upstream.server_address[1]}")

        cert, key = self.edge_certificate()
        port = free_port()
        serve_edge(self.cloudflare, "127.0.0.1", port, str(cert), str(key))
        context = ssl.create_default_context(cafile=str(cert))

        def get(host, path):
            for _ in range(50):
                try:
                    connection = socket.create_connection(("127.0.0.1", port))
                    break
                except ConnectionRefusedError:
                    threading.Event().wait(0.05)
            with context.wrap_socket(connection, server_hostname=host) as tls:
                tls.sendall(f"GET {path} HTTP/1.1\r\nHost: {host}\r\nConnection: keep-alive\r\n\r\n".encode())
                answer = b""
                while chunk := tls.recv(4096):
                    answer += chunk
                return answer.decode()

        # Not dialled yet: the tunnel has no connector.
        self.assertIn(" 404 ", get("one.e2e.test", "/api/v1/health"))
        self.cloudflare.dialled = True
        answer = get("one.e2e.test", "/api/v1/health")
        self.assertIn(" 200 ", answer)
        self.assertIn('"connection": "close"', answer)
        self.assertIn(" 404 ", get("one.e2e.test", "/api/v1/state"))
        self.assertIn(" 404 ", get("two.e2e.test", "/api/v1/health"))
        # Only what was passed on is logged as the edge's.
        self.assertEqual([e for e in self.stub.requests if "edge" in e], [{"edge": "one.e2e.test", "path": "/api/v1/health"}])


def hold(kind, host, port):
    """A socket holding `host`:`port` as another program would: listening, for TCP."""
    holder = socket.socket(socket.AF_INET, kind)
    holder.bind((host, port))
    if kind == socket.SOCK_STREAM:
        holder.listen()
    return holder


class BindTest(unittest.TestCase):
    """The stand-in run as the end-to-end script runs it, with one of its ports held by another program."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.cert, self.key = edge_certificate(directory.name)
        self.ports = {"api": free_port(), "edge": free_port(), "dns": free_port(socket.SOCK_DGRAM),
                      "tunnel": free_port(socket.SOCK_DGRAM)}

    def start(self, bind_wait):
        process = subprocess.Popen(
            [sys.executable, "-B", str(STUB), "--zone", "e2e.test", "--address", "127.0.0.1",
             "--port", str(self.ports["api"]), "--dns-port", str(self.ports["dns"]), "--edge-port", str(self.ports["edge"]),
             "--edge-cert", str(self.cert), "--edge-key", str(self.key),
             "--tunnel-edge", f"127.0.0.1:{self.ports['tunnel']}", "--bind-wait", str(bind_wait)],
            stdout=subprocess.PIPE, stderr=subprocess.PIPE, text=True)
        self.addCleanup(process.wait)
        self.addCleanup(process.kill)
        return process

    def assert_ends_naming(self, kind, host, port):
        with hold(kind, host, port):
            began = time.monotonic()
            process = self.start(bind_wait=0.5)
            stdout, stderr = process.communicate(timeout=20)
        self.assertNotEqual(process.returncode, 0)
        self.assertGreaterEqual(time.monotonic() - began, 0.5)
        self.assertIn(f"{host}:{port}", stderr)
        self.assertIn("address already in use", stderr)
        self.assertEqual(len(stderr.strip().splitlines()), 1, stderr)
        self.assertNotIn("cloudflare stub on", stdout)

    def test_a_held_edge_port_ends_it_with_an_error_naming_the_port(self):
        self.assert_ends_naming(socket.SOCK_STREAM, "127.0.0.1", self.ports["edge"])

    def test_a_held_dns_port_ends_it_with_an_error_naming_the_port(self):
        self.assert_ends_naming(socket.SOCK_DGRAM, "127.0.0.1", self.ports["dns"])

    def test_a_held_tunnel_edge_port_ends_it_with_an_error_naming_the_port(self):
        self.assert_ends_naming(socket.SOCK_DGRAM, "127.0.0.1", self.ports["tunnel"])
        self.assert_ends_naming(socket.SOCK_STREAM, "127.0.0.1", self.ports["tunnel"])

    def test_its_api_never_answers_while_a_port_is_held(self):
        with hold(socket.SOCK_STREAM, "127.0.0.1", self.ports["edge"]):
            process = self.start(bind_wait=5)
            threading.Event().wait(1)
            with self.assertRaises(OSError):
                urllib.request.urlopen(f"http://127.0.0.1:{self.ports['api']}/_stub/state", timeout=1)
        self.assertIsNone(process.poll())

    def test_an_edge_port_freed_within_the_wait_is_taken_and_serves_tls(self):
        holder = hold(socket.SOCK_STREAM, "127.0.0.1", self.ports["edge"])
        process = self.start(bind_wait=20)
        threading.Event().wait(1)
        self.assertIsNone(process.poll())
        holder.close()
        self.assertIn("cloudflare stub on", process.stdout.readline())

        context = ssl.create_default_context(cafile=str(self.cert))
        with socket.create_connection(("127.0.0.1", self.ports["edge"]), timeout=5) as connection:
            with context.wrap_socket(connection, server_hostname="one.e2e.test") as tls:
                tls.sendall(b"GET / HTTP/1.1\r\nHost: one.e2e.test\r\n\r\n")
                self.assertIn(b" 404 ", tls.recv(4096))
        with urllib.request.urlopen(f"http://127.0.0.1:{self.ports['api']}/_stub/state", timeout=5) as answer:
            self.assertEqual(answer.status, 200)

    def test_its_edge_binds_its_address_alone_never_every_address(self):
        # GitHub's runners keep an outbound proxy on 127.0.0.2:443 for the whole job: an edge on every address
        # (0.0.0.0) could never bind there, one on the address DNS answers does.
        bound = []

        def recording_bind(name, kind, host, port, wait=0, reuse=False):
            bound.append((name, host, port))
            raise stand_in.BindFailed(f"cloudflare stub: the {name} stops here")

        with unittest.mock.patch.object(stand_in, "bind", recording_bind), contextlib.redirect_stderr(io.StringIO()):
            status = stand_in.main(["--zone", "e2e.test", "--address", "192.0.2.7", "--dns-port", "15353",
                                    "--edge-port", str(self.ports["edge"]), "--edge-cert", str(self.cert),
                                    "--edge-key", str(self.key), "--tunnel-edge", "127.0.0.1:7844"])
        self.assertEqual(status, 1)
        self.assertEqual(bound, [("edge", "192.0.2.7", self.ports["edge"])])


class CloudflareEdgeStartTest(unittest.TestCase):
    """The edge listens before the stand-in says it is up, only at --address, and the stand-in ends with it."""

    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.cert, self.key = edge_certificate(directory.name)

    def test_started_with_its_edge_port_taken_it_exits_naming_the_port_and_never_says_it_is_up(self):
        taken = socket.socket(socket.AF_INET, socket.SOCK_STREAM)
        self.addCleanup(taken.close)
        taken.bind(("127.0.0.1", 0))
        taken.listen()
        edge_port = taken.getsockname()[1]
        api_port = free_port()

        result = subprocess.run(
            [sys.executable, "-B", str(STUB), "--zone", "e2e.test", "--address", "127.0.0.1", "--port", str(api_port),
             "--dns-port", str(free_port(socket.SOCK_DGRAM)), "--edge-port", str(edge_port), "--edge-cert", self.cert,
             "--edge-key", self.key, "--tunnel-edge", f"127.0.0.1:{free_port()}", "--bind-wait", "0.5"],
            capture_output=True, text=True, timeout=30)

        self.assertNotEqual(result.returncode, 0)
        self.assertIn(f"the edge cannot listen on 127.0.0.1:{edge_port}", result.stderr)
        self.assertNotIn("cloudflare stub on", result.stdout)
        with self.assertRaises(ConnectionRefusedError):
            socket.create_connection(("127.0.0.1", api_port), timeout=5).close()

    def test_the_edge_listens_only_at_the_address_it_is_given(self):
        ended = []
        server = serve_edge(Cloudflare("e2e.test", "127.0.0.1"), "127.0.0.1", 0, self.cert, self.key, on_end=ended.append)
        self.addCleanup(lambda: server.get_loop().call_soon_threadsafe(server.close))
        self.assertEqual([sock.getsockname()[0] for sock in server.sockets], ["127.0.0.1"])

    def test_an_edge_that_stops_after_it_started_takes_the_stand_in_down_with_the_reason(self):
        script = (
            "import sys, threading\n"
            f"sys.path.insert(0, {str(STUB.parents[1])!r})\n"
            "from stubs.cloudflare import Cloudflare, serve_edge\n"
            f"server = serve_edge(Cloudflare('e2e.test', '127.0.0.1'), '127.0.0.1', 0, {self.cert!r}, {self.key!r})\n"
            "print('edge up', flush=True)\n"
            "server.get_loop().call_soon_threadsafe(server.close)\n"
            "threading.Event().wait(30)\n"
            "print('still serving', flush=True)\n"
        )
        result = subprocess.run([sys.executable, "-B", "-c", script], capture_output=True, text=True, timeout=30)

        self.assertEqual(result.returncode, 1)
        self.assertIn("edge up", result.stdout)
        self.assertNotIn("still serving", result.stdout)
        self.assertRegex(result.stderr, r"the edge on 127\.0\.0\.1:\d+ stopped: its server was closed")


if __name__ == "__main__":
    unittest.main()
