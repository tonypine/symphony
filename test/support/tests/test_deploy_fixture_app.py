"""The deploys' end-to-end fixture app stops as a real server does (test/fixtures/deploy_e2e/app/serve)."""

import os
import signal
import stat
import subprocess
import tempfile
import unittest
from pathlib import Path

SERVE = Path(__file__).resolve().parents[3] / "test" / "fixtures" / "deploy_e2e" / "app" / "serve"


def ended(process, within):
    try:
        process.wait(timeout=within)
        return True
    except subprocess.TimeoutExpired:
        return False


class ServeTest(unittest.TestCase):
    def setUp(self):
        self.folder = Path(tempfile.mkdtemp())
        self.addCleanup(lambda: subprocess.run(["rm", "-rf", str(self.folder)], check=False))
        tools = self.folder / "bin"
        tools.mkdir()
        # A listener that only waits, and says when it was started: the real one is busybox's nc.
        (tools / "nc").write_text(f"#!/bin/sh\necho started > {self.folder}/listening\nexec sleep 600\n")
        (tools / "nc").chmod(stat.S_IRWXU)
        self.environment = {**os.environ, "PATH": f"{tools}:{os.environ['PATH']}", "PORT": "3000"}

    def start(self):
        serve = subprocess.Popen(["/bin/sh", str(SERVE)], env=self.environment)
        self.addCleanup(lambda: serve.poll() is None and serve.kill())
        for _try in range(200):
            if (self.folder / "listening").exists():
                return serve
            ended(serve, 0.05)
        self.fail("the listener never started")

    def request(self):
        """A request the site has taken: a process whose command line names /app/answer, until `done` is there."""
        script = self.folder / "app" / "answer"
        script.parent.mkdir(exist_ok=True)
        script.write_text(f"#!/bin/sh\nwhile [ ! -e {self.folder}/done ]; do sleep 0.05; done\n")
        taken = subprocess.Popen(["/bin/sh", str(script)])
        self.addCleanup(lambda: taken.poll() is None and taken.kill())
        return taken

    def test_told_to_stop_with_no_request_it_ends_at_once(self):
        serve = self.start()
        serve.send_signal(signal.SIGTERM)
        self.assertTrue(ended(serve, 10), "it did not end")
        self.assertEqual(serve.returncode, 0)

    def test_told_to_stop_it_ends_once_the_request_it_had_taken_is_answered(self):
        serve = self.start()
        taken = self.request()
        serve.send_signal(signal.SIGTERM)
        self.assertFalse(ended(serve, 1), "it ended while a request it had taken was not answered")
        (self.folder / "done").write_text("")
        self.assertTrue(ended(taken, 10))
        self.assertTrue(ended(serve, 10), "it did not end once the request was answered")
        self.assertEqual(serve.returncode, 0)


if __name__ == "__main__":
    unittest.main()
