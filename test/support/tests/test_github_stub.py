import json
import subprocess
import sys
import tempfile
import unittest
from pathlib import Path

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from stubs.github import GitHub  # noqa: E402


def sh(*args, cwd):
    subprocess.run(args, cwd=cwd, check=True, capture_output=True)


class GitHubStubTest(unittest.TestCase):
    def setUp(self):
        self.dir = tempfile.TemporaryDirectory()
        root = Path(self.dir.name)
        self.bare = root / "greet.git"
        work = root / "work"
        sh("git", "init", "-q", "--bare", "-b", "main", str(self.bare), cwd=root)
        sh("git", "clone", "-q", str(self.bare), str(work), cwd=root)
        ident = ["-c", "user.name=t", "-c", "user.email=t@example.test"]
        (work / "a.txt").write_text("a\n")
        sh("git", "add", ".", cwd=work)
        sh("git", *ident, "commit", "-q", "-m", "init", cwd=work)
        sh("git", "push", "-q", "origin", "HEAD:main", cwd=work)
        sh("git", "checkout", "-q", "-b", "e2e-1", cwd=work)
        (work / "b.txt").write_text("b\n")
        sh("git", "add", ".", cwd=work)
        sh("git", *ident, "commit", "-q", "-m", "b", cwd=work)
        sh("git", "push", "-q", "origin", "e2e-1", cwd=work)
        self.github = GitHub({"e2e/greet": str(self.bare)})

    def tearDown(self):
        self.dir.cleanup()

    def read(self, number):
        status, out = self.github.answer(["api", "--include", "graphql", "-f", "query=query { repository { pullRequest(number: $number) { id } } }",
                                          "-f", "owner=e2e", "-f", "name=greet", "-F", f"number={number}"])
        self.assertEqual(status, 200)
        head, body = out.split("\r\n\r\n", 1)
        self.assertTrue(head.startswith("HTTP/2.0 200"))
        return json.loads(body)["data"]["repository"]["pullRequest"]

    def test_a_queued_job_gets_a_registered_runner_and_can_be_rerun(self):
        def api(path, *args):
            status, out = self.github.answer(["api", f"repos/e2e/greet{path}", *args])
            self.assertEqual(status, 200, out)
            return json.loads(out) if out else None

        self.assertFalse(api("")["private"])
        self.assertEqual(api("/actions/runs?status=queued&per_page=100")["workflow_runs"], [])
        job = self.github.stub_job("e2e/greet")
        self.assertEqual(api("/actions/runs?status=queued&per_page=100")["workflow_runs"], [{"id": job["run_id"]}])
        self.assertEqual(api(f"/actions/runs/{job['run_id']}/jobs?per_page=100")["jobs"], [job])
        self.assertEqual(api(f"/actions/runs/{job['run_id']}")["head_repository"], {"full_name": "e2e/greet"})
        made = api("/actions/runners/generate-jitconfig", "--method", "POST", "-f", "name=rnr_1", "-F", "runner_group_id=1")
        self.assertEqual(made["runner"], {"id": 1, "name": "rnr_1"})
        self.github.stub_job("e2e/greet", "failure")
        self.assertEqual(api(f"/actions/jobs/{job['id']}")["runner_name"], "rnr_1")
        self.assertIsNone(api(f"/actions/jobs/{job['id']}/rerun", "--method", "POST"))
        self.assertEqual(self.github.reruns, [job["id"]])

    def test_a_pull_request_opens_reads_and_squash_merges_into_the_bare_repo(self):
        status, url = self.github.answer(["pr", "create", "--repo", "e2e/greet", "--head", "e2e-1", "--base", "main",
                                          "--title", "Add b", "--body", "Adds b."])
        self.assertEqual((status, url), (200, "https://github.com/e2e/greet/pull/1\n"))

        pull = self.read(1)
        self.assertEqual((pull["state"], pull["merged"], pull["changedFiles"]), ("OPEN", False, 1))
        self.assertEqual(self.github.answer(["api", "repos/e2e/greet/contents/.github/workflows?ref=main"])[0], 404)

        status, _out = self.github.answer(["api", "graphql", "-f", "query=mutation { mergePullRequest }", "-f", f"pullRequestId={pull['id']}",
                                           "-f", f"expectedHeadOid={pull['headRefOid']}", "-f", "commitHeadline=Add b (#1)", "-f", "commitBody="])
        self.assertEqual(status, 200)
        merged = self.read(1)
        self.assertEqual((merged["state"], merged["merged"], merged["headRef"]), ("MERGED", True, None))
        files = subprocess.run(["git", "--git-dir", str(self.bare), "ls-tree", "--name-only", "main"],
                               capture_output=True, text=True, check=True).stdout.split()
        self.assertEqual(files, ["a.txt", "b.txt"])

    def test_a_moved_head_is_refused_and_an_unknown_call_names_itself(self):
        self.github.answer(["pr", "create", "--repo", "e2e/greet", "--head", "e2e-1", "--title", "t", "--body", "b"])
        pull = self.read(1)
        status, out = self.github.answer(["api", "graphql", "-f", "query=mutation { mergePullRequest }", "-f", f"pullRequestId={pull['id']}",
                                          "-f", "expectedHeadOid=0000", "-f", "commitHeadline=t", "-f", "commitBody="])
        self.assertEqual(status, 422)
        self.assertIn("expected head oid does not match", out.lower())
        status, out = self.github.answer(["repo", "view"])
        self.assertEqual(status, 404)
        self.assertIn("gh repo view", out)


if __name__ == "__main__":
    unittest.main()
