#!/usr/bin/env python3
"""The image registry stand-in of the Linux host end-to-end test: the read half of the registry's HTTP API.

It serves the images under `--root`, each in `<root>/<owner>/<name>/<tag>` as `docker save` writes it, unpacked (an
OCI layout: `index.json` and `blobs/sha256`). As ghcr does, it answers a request with no token with a 401 naming
where to get one, and gives one (`/token`) to `--username` and `--password` only, so a pull without the credential
Symphony hands over fails. Every request is logged.

Usage:
  python3 -B test/support/stubs/registry.py --root images --port 5001 --username puller --password x --log r.jsonl
"""

import argparse
import base64
import json
import re
import sys
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from stubs._server import StandIn, StubHandler, serve_cli  # noqa: E402

TOKEN = "registry-stand-in-token"
DIGEST = re.compile(r"sha256:[0-9a-f]{64}")


def blob(root, name, digest):
    """The file of the blob `digest` of any version of the image `name`, or None."""
    if not DIGEST.fullmatch(digest):
        return None
    return next(iter(sorted((root / name).glob(f"*/blobs/sha256/{digest[7:]}"))), None)


def manifest(root, name, reference):
    """The digest and the media type of the manifest `reference` (a tag or a digest) names, or None."""
    if DIGEST.fullmatch(reference):
        return reference, None
    index = root / name / reference / "index.json"
    if "/" in reference or not index.is_file():
        return None
    described = json.loads(index.read_text())["manifests"][0]
    return described["digest"], described["mediaType"]


class Handler(StubHandler):
    def refuse(self, status, code):
        self.respond(status, {"errors": [{"code": code}]})

    def do_GET(self):
        server = self.server
        authorization = self.headers.get("Authorization", "")
        if self.route == "/token":
            basic = base64.b64encode(f"{server.username}:{server.password}".encode()).decode()
            return self.respond(200, {"token": TOKEN}) if authorization == f"Basic {basic}" else self.refuse(401, "DENIED")
        if authorization != f"Bearer {TOKEN}":
            return self.challenge()
        if self.route == "/v2/":
            return self.respond(200, {})
        match = re.fullmatch(r"/v2/([a-z0-9/_-]+)/(manifests|blobs)/([A-Za-z0-9:._-]+)", self.route)
        if not match or ".." in self.route:
            return self.refuse(404, "NAME_UNKNOWN")
        name, kind, reference = match.groups()
        found = (reference, None) if kind == "blobs" else manifest(server.root, name, reference)
        path = found and blob(server.root, name, found[0])
        if not path:
            return self.refuse(404, "MANIFEST_UNKNOWN" if kind == "manifests" else "BLOB_UNKNOWN")
        media = "application/octet-stream"
        if kind == "manifests":
            media = found[1] or json.loads(path.read_text()).get("mediaType", "application/vnd.oci.image.manifest.v1+json")
        self.digest = found[0]
        with path.open("rb") as file:
            self.respond(200, content_type=media, file=file, length=path.stat().st_size)

    do_HEAD = do_GET
    digest = None

    def end_headers(self):
        if self.digest:
            self.send_header("Docker-Content-Digest", self.digest)
        super().end_headers()

    def challenge(self):
        realm = f'Bearer realm="{self.server.url}/token",service="registry-stand-in"'
        self.send_response(401)
        self.send_header("WWW-Authenticate", realm)
        self.send_header("Content-Length", "0")
        self.end_headers()


class RegistryStub(StandIn):
    def __init__(self, root, username, password, port=0, log=None):
        super().__init__(Handler, port=port, log=log)
        self.server.root, self.server.username, self.server.password = Path(root), username, password


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--root", required=True)
    parser.add_argument("--username", required=True)
    parser.add_argument("--password", required=True)
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--log")
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(sys.argv[1:] if argv is None else argv)
    stub = RegistryStub(args.root, args.username, args.password, port=args.port, log=args.log)
    serve_cli(stub.server, f"registry stub on {stub.url}")
    return 0


if __name__ == "__main__":
    sys.exit(main())
