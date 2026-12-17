import base64
import hashlib
import json
import sys
import tempfile
import unittest
import urllib.error
import urllib.request
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from stubs.registry import RegistryStub  # noqa: E402


class RegistryStubTest(unittest.TestCase):
    def setUp(self):
        directory = tempfile.TemporaryDirectory()
        self.addCleanup(directory.cleanup)
        self.layout = Path(directory.name, "e2e/app/abc")
        Path(self.layout, "blobs/sha256").mkdir(parents=True)
        config = self.put(b'{"os":"linux","architecture":"amd64"}')
        self.manifest = json.dumps({"schemaVersion": 2, "config": {"digest": config}, "layers": []}).encode()
        self.digest = self.put(self.manifest)
        media = "application/vnd.oci.image.manifest.v1+json"
        Path(self.layout, "index.json").write_text(json.dumps({"manifests": [{"digest": self.digest, "mediaType": media}]}))
        self.stub = RegistryStub(directory.name, "puller", "secret").start()
        self.addCleanup(self.stub.stop)

    def put(self, content):
        digest = hashlib.sha256(content).hexdigest()
        Path(self.layout, "blobs/sha256", digest).write_bytes(content)
        return f"sha256:{digest}"

    def get(self, path, authorization=None, method="GET"):
        request = urllib.request.Request(self.stub.url + path, headers={"Authorization": authorization} if authorization else {}, method=method)
        try:
            with urllib.request.urlopen(request) as answer:
                return answer.status, answer.read(), answer.headers
        except urllib.error.HTTPError as error:
            with error:
                return error.code, error.read(), error.headers

    def test_a_manifest_is_read_by_tag_and_by_digest_with_the_credential_only(self):
        status, _body, headers = self.get("/v2/e2e/app/manifests/abc")
        self.assertEqual((status, headers["WWW-Authenticate"].split('"')[1]), (401, self.stub.url + "/token"))
        self.assertEqual(self.get("/token", "Basic " + base64.b64encode(b"puller:wrong").decode())[0], 401)
        token = json.loads(self.get("/token", "Basic " + base64.b64encode(b"puller:secret").decode())[1])["token"]
        bearer = f"Bearer {token}"

        for reference in ("abc", self.digest):
            status, body, headers = self.get(f"/v2/e2e/app/manifests/{reference}", bearer)
            self.assertEqual((status, body, headers["Docker-Content-Digest"]), (200, self.manifest, self.digest))
        self.assertEqual(self.get(f"/v2/e2e/app/manifests/{self.digest}", bearer, "HEAD")[:2], (200, b""))
        self.assertEqual(self.get(f"/v2/e2e/app/blobs/{json.loads(self.manifest)['config']['digest']}", bearer)[0], 200)
        for path in ("/v2/e2e/app/manifests/none", "/v2/e2e/other/manifests/abc", "/v2/e2e/app/blobs/abc", "/v2/../app/manifests/abc"):
            self.assertEqual(self.get(path, bearer)[0], 404, path)


if __name__ == "__main__":
    unittest.main()
