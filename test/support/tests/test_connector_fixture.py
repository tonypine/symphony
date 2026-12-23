"""The connector stand-in's `pass` (test/fixtures/deploy_e2e/connector), run as its container runs it: one
connection as its input and output, the name's addresses from `getent` (here a stand-in on PATH), and the services
real listeners of this machine."""

import os
import socket
import subprocess
import tempfile
import threading
import unittest
from pathlib import Path

PASS = Path(__file__).resolve().parents[2] / "fixtures/deploy_e2e/connector/pass"
REQUEST = b"GET /cart HTTP/1.1\r\nHost: shop.e2e.test\r\nConnection: close\r\n\r\n"
ANSWER = b"HTTP/1.1 200 OK\r\nConnection: close\r\n\r\nthe site"
NO_SERVICE = b"HTTP/1.1 502 Bad Gateway\r\nx-stand-in: connector-no-service\r\nContent-Length: 0\r\nConnection: close\r\n\r\n"
# No wait of these tests is decided by it: it only ends one that would never end.
BOUND = 30
# An address of this machine nothing listens at, whatever the port: the services here listen at 127.0.0.1 only.
REFUSES = "::1"

GETENT = """#!/bin/sh
# `getent ahostsv4 NAME`, as the connector's image prints it: three lines for each address kept in $HOSTS/NAME.
[ "$1" = ahostsv4 ] && [ -f "$HOSTS/$2" ] || exit 2
while read -r address; do
  printf '%s  STREAM %s\\n%s  DGRAM\\n%s  RAW\\n' "$address" "$2" "$address" "$address"
done <"$HOSTS/$2"
"""


class ConnectorFixtureTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.hosts = Path(directory.name, "hosts")
        self.hosts.mkdir()
        tools = Path(directory.name, "bin")
        tools.mkdir()
        Path(tools, "getent").write_text(GETENT)
        Path(tools, "getent").chmod(0o755)
        token = Path(directory.name, "token")
        token.write_text("the-tunnel")
        self.env = {**os.environ, "PATH": f"{tools}{os.pathsep}{os.environ['PATH']}", "HOSTS": str(self.hosts),
                    "TUNNEL_TOKEN_FILE": str(token)}

    def service(self, *answers, gone_once_taken=False):
        """A service at 127.0.0.1: what it says to each connection in turn (None closes it without a word), as (its
        port, what each connection sent it). With `gone_once_taken` it listens no more once it took a connection."""
        listener = socket.create_server(("127.0.0.1", 0))
        sent = []

        def serve():
            for answer in answers:
                try:
                    connection, _peer = listener.accept()
                except OSError:
                    return
                if gone_once_taken:
                    listener.close()
                with connection:
                    said = b""
                    try:
                        while answer is not None and b"\r\n\r\n" not in said and (chunk := connection.recv(4096)):
                            said += chunk
                        sent.append(said)
                        if said:
                            connection.sendall(answer)
                    except OSError:
                        pass

        serving = threading.Thread(target=serve, daemon=True)
        serving.start()
        self.addCleanup(serving.join, BOUND)
        self.addCleanup(listener.close)
        # Closing a listener does not end an accept that waits in another thread on Linux; shutting it down does, on
        # every system. Run first, so the thread has ended by the join above.
        self.addCleanup(self._shut, listener)
        return listener.getsockname()[1], sent

    @staticmethod
    def _shut(listener):
        try:
            listener.shutdown(socket.SHUT_RDWR)
        except OSError:
            pass  # it listens no more already

    def named(self, name, *addresses):
        Path(self.hosts, name).write_text("".join(f"{address}\n" for address in addresses))

    def asks(self, first_line, done_sending=True):
        """What the connector says to a connection that sends `first_line` and the request, until it closes it. The
        connection is one socket both ways, as the one its container gives it; with `done_sending` its sending half
        is closed after the request, else it stays open as the edge's does while it waits for the answer."""
        ours, its = socket.socketpair()
        self.addCleanup(ours.close)
        ours.settimeout(BOUND)
        running = subprocess.Popen([str(PASS)], stdin=its, stdout=its, stderr=subprocess.DEVNULL, env=self.env)
        its.close()
        ours.sendall(first_line.encode() + b"\n" + REQUEST)
        if done_sending:
            ours.shutdown(socket.SHUT_WR)
        said = b""
        try:
            while chunk := ours.recv(4096):
                said += chunk
        except ConnectionResetError:
            # The connector ended with some of the request unread, which Linux says as a reset where macOS says a
            # close: what it said before is all it said, as the edge reads it (cloudflare.py `ask`).
            pass
        running.wait(BOUND)
        return said

    def test_the_connection_that_finds_the_address_listening_is_the_one_that_carries_the_request(self):
        # The container behind the address takes one connection and is gone: a connector that asked first whether
        # the address listens, and connected again for the request, has nothing to say.
        port, sent = self.service(ANSWER, gone_once_taken=True)
        self.named("site", "127.0.0.1")

        self.assertEqual(self.asks(f"the-tunnel site:{port}"), ANSWER)
        self.assertEqual(sent, [REQUEST])

    def test_an_address_that_takes_no_connection_is_passed_over_and_the_next_gets_the_whole_request(self):
        port, sent = self.service(ANSWER)
        self.named("site", REFUSES, "127.0.0.1")

        self.assertEqual(self.asks(f"the-tunnel site:{port}"), ANSWER)
        self.assertEqual(sent, [REQUEST])

    def test_the_first_address_that_takes_the_connection_has_the_request_and_no_other_is_tried(self):
        # Both addresses reach the one service: a second connection would be answered too.
        port, sent = self.service(ANSWER, b"HTTP/1.1 200 OK\r\n\r\nasked twice")
        self.named("site", "127.0.0.1", "0.0.0.0")

        self.assertEqual(self.asks(f"the-tunnel site:{port}"), ANSWER)
        self.assertEqual(sent, [REQUEST])

    def test_a_connection_that_was_taken_and_gave_nothing_is_not_sent_to_the_next_address(self):
        # The request was that address's: neither another address's answer nor a 502 of the connector's own follows.
        port, _sent = self.service(None, b"HTTP/1.1 200 OK\r\n\r\nsent again")
        self.named("site", "127.0.0.1", "0.0.0.0")

        self.assertEqual(self.asks(f"the-tunnel site:{port}"), b"")

    def test_the_connection_ends_when_the_service_closed_though_the_asker_still_holds_its_half_open(self):
        port, _sent = self.service(ANSWER)
        self.named("site", "127.0.0.1")

        self.assertEqual(self.asks(f"the-tunnel site:{port}", done_sending=False), ANSWER)

    def test_a_name_without_an_address_that_takes_a_connection_is_the_connectors_marked_502(self):
        port, sent = self.service(ANSWER)
        self.named("site", REFUSES)

        self.assertEqual(self.asks(f"the-tunnel site:{port}"), NO_SERVICE)
        # A name that is not on the connector's networks.
        self.assertEqual(self.asks(f"the-tunnel elsewhere:{port}"), NO_SERVICE)
        self.assertEqual(sent, [])

    def test_another_tunnels_connection_is_closed_without_a_word_and_reaches_no_service(self):
        port, sent = self.service(ANSWER)
        self.named("site", "127.0.0.1")

        self.assertEqual(self.asks(f"another-tunnel site:{port}"), b"")
        self.assertEqual(sent, [])


if __name__ == "__main__":
    unittest.main()
