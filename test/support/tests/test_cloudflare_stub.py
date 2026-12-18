import asyncio
import http.server
import json
import socket
import socketserver
import ssl
import subprocess
import sys
import tempfile
import threading
import unittest
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from stubs.cloudflare import Cloudflare, CloudflareStub, dns_answer, edge_connection, serve_edge, serve_tunnel_edge  # noqa: E402


def free_port(kind=socket.SOCK_STREAM):
    with socket.socket(socket.AF_INET, kind) as probe:
        probe.bind(("127.0.0.1", 0))
        return probe.getsockname()[1]


def edge_certificate(directory):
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

    def connector(self, token, name):
        """A connector container's stand-in: it answers `name` and the service asked for, to `token`'s tunnel only."""

        class Connector(socketserver.StreamRequestHandler):
            def handle(self):
                given, service = self.rfile.readline().decode().split()
                if given == token:
                    self.wfile.write(f"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\n{name} {service}".encode())

        server = socketserver.ThreadingTCPServer(("127.0.0.1", 0), Connector)
        threading.Thread(target=server.serve_forever, daemon=True).start()
        self.addCleanup(server.server_close)
        self.addCleanup(server.shutdown)
        return server.server_address

    def test_a_service_named_as_a_container_is_reached_through_each_connector_of_its_tunnel(self):
        tunnel = self.bring_up("shop.e2e.test", "http://site:3000")
        rules = [{"hostname": "shop.e2e.test", "path": "^/marker$", "service": "http_status:204"},
                 {"hostname": "shop.e2e.test", "service": "http://site:3000"}, {"service": "http_status:404"}]
        self.call("PUT", f"/accounts/a1/cfd_tunnel/{tunnel}/configurations", {"config": {"ingress": rules}})
        self.assertEqual(self.call("GET", f"/accounts/a1/cfd_tunnel/{tunnel}/configurations")[1]["result"]["config"]["ingress"], rules)
        self.cloudflare.dialled = True

        async def ask(path):
            server = await asyncio.start_server(lambda r, w: edge_connection(self.cloudflare, r, w), "127.0.0.1", 0)
            async with server:
                reader, writer = await asyncio.open_connection(*server.sockets[0].getsockname())
                writer.write(f"GET {path} HTTP/1.1\r\nHost: shop.e2e.test\r\n\r\n".encode())
                answer = (await reader.read()).decode()
                writer.close()
                return answer

        self.cloudflare.connectors = lambda: []
        self.assertIn(" 502 ", asyncio.run(ask("/")))
        self.assertIn(" 204 ", asyncio.run(ask("/marker")))

        token = self.call("GET", f"/accounts/a1/cfd_tunnel/{tunnel}/token")[1]["result"]
        found = [self.connector(token, "one"), self.connector("another-tunnel", "other"), self.connector(token, "two")]
        self.cloudflare.connectors = lambda: found
        answers = [asyncio.run(ask("/")).split("\r\n\r\n")[1] for _ in range(6)]
        self.assertEqual(set(answers), {"one site:3000", "two site:3000"})

    def test_the_edge_passes_a_routed_name_and_path_on_and_answers_404_otherwise(self):
        upstream = http.server.ThreadingHTTPServer(("127.0.0.1", 0), Health)
        threading.Thread(target=upstream.serve_forever, daemon=True).start()
        self.addCleanup(upstream.shutdown)
        self.bring_up("one.e2e.test", f"http://127.0.0.1:{upstream.server_address[1]}")

        with tempfile.TemporaryDirectory() as directory:
            cert, key = edge_certificate(directory)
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


STUB = Path(__file__).resolve().parents[1] / "stubs" / "cloudflare.py"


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
             "--edge-key", self.key, "--tunnel-edge", f"127.0.0.1:{free_port()}"],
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
