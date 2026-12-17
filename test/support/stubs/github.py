#!/usr/bin/env python3
"""The GitHub stand-in of the remote-run end-to-end test: a stateful answer to the `gh` calls Symphony makes.

Symphony's fake `gh` (test/support/stubs/fake-gh, on the engine's PATH as `gh`) POSTs each call to
$SYMPHONY_QA_GH_URL as a form body, `argc` then one `arg` per argument, as gh.py takes them. Where gh.py answers
from a fixed file, this stand-in keeps pull requests: `gh pr create` opens one on a repository's bare git repo,
the reads answer from it and from the bare repo's branches, and the merge mutation squash-merges the head into
the base in the bare repo and marks the pull request merged. A repository has no workflow, no required check
and no ruleset, so a head counts as green with no CI. `POST /_stub/job?repo=owner/name` queues a job that asks for a
runner of Symphony's, and `POST /_stub/job?repo=owner/name&conclusion=failure` ends it, on the runner that was registered last;
`GET /_stub/actions` answers the jobs, the registrations and the reruns. A call it does not know is a 404 that names it.

Usage:
  python3 -B test/support/stubs/github.py --repo owner/name=/path/to/name.git --port 8125 --log github.log

`GET /pulls` answers the pull requests it keeps, as JSON, for the test to assert on.
"""

import argparse
import json
import re
import subprocess
import sys
import tempfile
import threading
from pathlib import Path
from urllib.parse import parse_qsl, urlsplit

sys.path.insert(0, str(Path(__file__).resolve().parents[1]))

from stubs._server import StandIn, StubHandler, serve_cli  # noqa: E402
from stubs.gh import GhStubError, command_line, read_call  # noqa: E402

LOGIN = "symphony-e2e"


def git(bare, *args, cwd=None):
    result = subprocess.run(["git", *(["--git-dir", str(bare)] if cwd is None else []), *args],
                            cwd=cwd, capture_output=True, text=True)
    if result.returncode != 0:
        raise GhStubError(f"git {' '.join(args)}: {result.stderr.strip()}")
    return result.stdout.strip()


class PullRequest:
    def __init__(self, number, owner, name, head, base, title, body, draft):
        self.number, self.owner, self.name = number, owner, name
        self.head, self.base, self.title, self.body, self.draft = head, base, title, body, draft
        self.state, self.merged, self.merge_commit = "OPEN", False, None

    @property
    def url(self):
        return f"https://github.com/{self.owner}/{self.name}/pull/{self.number}"

    @property
    def node_id(self):
        return f"PR_e2e_{self.owner}_{self.name}_{self.number}"


class GitHub:
    """The pull requests of the repositories `repos` ({"owner/name": bare repo path}) names."""

    def __init__(self, repos):
        self.repos = {key: Path(path) for key, path in repos.items()}
        self.pulls = []
        self.jobs, self.registered, self.reruns = [], [], []
        self.lock = threading.Lock()

    # -- reads of the bare repo ------------------------------------------------------------------

    def bare(self, repo):
        if repo not in self.repos:
            raise GhStubError(f"no repository {repo} (the stand-in has {', '.join(self.repos)})")
        return self.repos[repo]

    def ref(self, repo, branch):
        try:
            return git(self.bare(repo), "rev-parse", f"refs/heads/{branch}")
        except GhStubError:
            return None

    def default_branch(self, repo):
        return git(self.bare(repo), "symbolic-ref", "--short", "HEAD")

    def changed_files(self, repo, base, head):
        out = git(self.bare(repo), "diff", "--name-only", f"{base}...{head}")
        return [line for line in out.splitlines() if line]

    def pull(self, owner, name, number):
        for pull in self.pulls:
            if (pull.owner, pull.name, pull.number) == (owner, name, int(number)):
                return pull
        raise GhStubError(f"no pull request {owner}/{name}#{number}")

    def pull_by_url(self, url):
        match = re.fullmatch(r"https://github\.com/([^/]+)/([^/]+)/pull/(\d+)", url)
        if not match:
            raise GhStubError(f"not a pull request URL: {url}")
        return self.pull(*match.groups())

    def pull_by_node(self, node_id):
        for pull in self.pulls:
            if pull.node_id == node_id:
                return pull
        raise GhStubError(f"no pull request with id {node_id}")

    # -- the shapes gh answers -------------------------------------------------------------------

    def graphql_pull(self, pull):
        repo = f"{pull.owner}/{pull.name}"
        head_oid = self.ref(repo, pull.head) if not pull.merged else pull.merge_head
        base_oid = self.ref(repo, pull.base)
        files = self.changed_files(repo, base_oid, head_oid) if head_oid and not pull.merged else []
        return {
            "id": pull.node_id, "number": pull.number, "url": pull.url, "title": pull.title, "body": pull.body,
            "state": pull.state, "isDraft": pull.draft, "merged": pull.merged,
            "baseRefName": pull.base, "baseRefOid": base_oid, "headRefName": pull.head, "headRefOid": head_oid,
            "headRef": None if pull.merged else {"name": pull.head},
            "mergeable": "MERGEABLE", "mergeStateStatus": "CLEAN", "reviewDecision": None,
            "changedFiles": len(files), "additions": 1, "deletions": 0, "autoMergeRequest": None,
            "isCrossRepository": False, "author": {"login": LOGIN},
            "headRepository": {"name": pull.name, "owner": {"login": pull.owner}},
            "comments": [], "reviews": [], "updatedAt": "2026-01-01T00:00:00Z",
            "statusCheckRollup": [],
            "commits": {"nodes": [{"commit": {"oid": head_oid, "statusCheckRollup": None}}]},
            "files": {"nodes": [{"path": path} for path in files]},
        }

    # -- the calls -------------------------------------------------------------------------------

    def answer(self, args):
        with self.lock:
            try:
                return self._answer(args)
            except GhStubError as error:
                return 422, f"gh stub (github.py): {error}\n"

    def _answer(self, args):
        if args[:2] == ["pr", "create"]:
            return self.create(options(args[2:]))
        if args[:2] == ["pr", "view"]:
            pull = self.pull_by_url(args[2])
            fields = options(args[3:]).get("--json", "")
            data = self.graphql_pull(pull)
            return 200, json.dumps({field: data.get(field) for field in fields.split(",") if field})
        if args[:2] == ["pr", "list"]:
            return 200, "[]"
        if args[:2] == ["run", "list"]:
            return 200, "[]"
        if args and args[0] == "api":
            return self.api(args[1:])
        return 404, f"gh stub (github.py): no answer for: {command_line(args)}\n"

    def create(self, opts):
        repo = opts.get("--repo")
        owner, name = repo.split("/", 1)
        head = opts.get("--head")
        base = opts.get("--base") or self.default_branch(repo)
        if self.ref(repo, head) is None:
            return 422, f"pull request create failed: head branch {head} is not on {repo}\n"
        for pull in self.pulls:
            if pull.head == head and pull.state == "OPEN":
                return 422, f"a pull request for branch \"{head}\" into branch \"{base}\" already exists:\n{pull.url}\n"
        pull = PullRequest(len(self.pulls) + 1, owner, name, head, base, opts.get("--title", ""),
                           opts.get("--body", ""), "--draft" in opts)
        self.pulls.append(pull)
        return 200, pull.url + "\n"

    def api(self, args):
        include = "--include" in args
        args = [arg for arg in args if arg != "--include"]
        opts = options(args)
        endpoint = next((arg for arg in args if not arg.startswith("-") and not is_option_value(args, arg)), "")
        fields = graphql_fields(args)

        if endpoint == "graphql":
            status, body = self.graphql(fields)
        elif endpoint == "user":
            return 200, LOGIN + "\n" if "--jq" in opts else json.dumps({"login": LOGIN})
        else:
            status, body = self.rest(endpoint, {**opts, "fields": fields})
        if include:
            reason = {200: "OK", 404: "Not Found", 304: "Not Modified"}.get(status, "Error")
            body = f"HTTP/2.0 {status} {reason}\r\nContent-Type: application/json\r\n\r\n{body}"
            return (200 if status == 304 else status), body
        return status, body

    def graphql(self, fields):
        query = fields.get("query", "")
        if "mergePullRequest" in query:
            return self.merge(self.pull_by_node(fields["pullRequestId"]), fields)
        if "enablePullRequestAutoMerge" in query or "disablePullRequestAutoMerge" in query:
            return 200, json.dumps({"data": {}})
        repo = f"{fields.get('owner')}/{fields.get('name')}"
        if "pullRequests(" in query:
            nodes = [self.graphql_pull(pull) for pull in self.pulls
                     if f"{pull.owner}/{pull.name}" == repo and pull.state == "OPEN"]
            return 200, json.dumps({"data": {"repository": {"pullRequests": {"nodes": nodes}}}})
        if "pullRequest(" in query and "number" in fields:
            pull = self.pull(fields["owner"], fields["name"], fields["number"])
            repository = {"defaultBranchRef": {"name": self.default_branch(repo)}, "pullRequest": self.graphql_pull(pull)}
            return 200, json.dumps({"data": {"repository": repository}})
        return 404, f"gh stub (github.py): no answer for the GraphQL query {query[:200]!r}\n"

    def merge(self, pull, fields):
        repo = f"{pull.owner}/{pull.name}"
        head_oid = self.ref(repo, pull.head)
        if pull.state != "OPEN":
            return 422, json.dumps({"errors": [{"message": "Pull Request is not mergeable"}]})
        if fields.get("expectedHeadOid") and fields["expectedHeadOid"] != head_oid:
            return 422, json.dumps({"errors": [{"message": "Expected head oid does not match"}]})
        bare = self.bare(repo)
        with tempfile.TemporaryDirectory() as work:
            git(None, "clone", "-q", "--branch", pull.base, str(bare), work, cwd=".")
            git(None, "-c", "user.name=GitHub", "-c", "user.email=noreply@github.com", "fetch", "-q", "origin",
                pull.head, cwd=work)
            git(None, "merge", "--squash", "FETCH_HEAD", cwd=work)
            message = (fields.get("commitHeadline") or f"{pull.title} (#{pull.number})") + "\n\n" + fields.get("commitBody", "")
            git(None, "-c", "user.name=GitHub", "-c", "user.email=noreply@github.com", "commit", "-q", "-m", message, cwd=work)
            git(None, "push", "-q", "origin", f"HEAD:refs/heads/{pull.base}", cwd=work)
            pull.merge_commit = git(None, "rev-parse", "HEAD", cwd=work)
        pull.merge_head, pull.state, pull.merged = head_oid, "MERGED", True
        merged = {"state": "MERGED", "merged": True, "mergeCommit": {"oid": pull.merge_commit}}
        return 200, json.dumps({"data": {"mergePullRequest": {"pullRequest": merged}}})

    def rest(self, endpoint, opts):
        path, _, _query = endpoint.partition("?")
        parts = path.split("/")
        if parts[:1] != ["repos"] or len(parts) < 3:
            return 404, json.dumps({"message": "Not Found"}) + "\ngh: Not Found (HTTP 404)\n"
        repo, rest = "/".join(parts[1:3]), parts[3:]
        if repo == "tonypine/symphony" and rest == ["releases", "latest"]:
            return 304, ""
        if rest[:2] == ["contents", ".github"]:
            return 404, json.dumps({"message": "Not Found"}) + "\ngh: Not Found (HTTP 404)\n"
        if rest[:2] == ["rules", "branches"]:
            return 200, "[]"
        if rest[:1] == ["branches"] and len(rest) == 2:
            return 200, json.dumps({"name": rest[1], "commit": {"sha": self.ref(repo, rest[1])}, "protected": False})
        if rest[:1] == ["actions"]:
            answer = self.actions(repo, rest[1:], _query, opts)
            if answer:
                return answer
        if not rest:
            return 200, json.dumps({"full_name": repo, "private": False})
        if rest[:1] == ["pulls"] and len(rest) == 3 and rest[2] in ("comments", "reviews"):
            return 200, "[]"
        if rest[:1] == ["issues"] and len(rest) == 3 and rest[2] == "comments":
            return 200, "[]"
        if rest[:1] == ["pulls"] and len(rest) == 2:
            pull = self.pull(*repo.split("/"), rest[1])
            data = self.graphql_pull(pull)
            if "--jq" in opts:
                return 200, json.dumps({"head": data["headRefOid"], "base_ref": pull.base})
            return 200, json.dumps({"number": pull.number, "state": pull.state.lower(), "merged": pull.merged,
                                    "head": {"sha": data["headRefOid"], "ref": pull.head},
                                    "base": {"sha": data["baseRefOid"], "ref": pull.base},
                                    "merge_commit_sha": pull.merge_commit})
        if rest[:1] == ["compare"] and len(rest) >= 2:
            base, _, head = "/".join(rest[1:]).partition("...")
            files = self.changed_files(repo, base, head)
            base_sha = git(self.bare(repo), "merge-base", base, head)
            return 200, json.dumps({"base": base_sha, "changed_files": len(files)})
        return 404, json.dumps({"message": "Not Found"}) + f"\ngh: Not Found (HTTP 404) {endpoint}\n"

    def actions(self, repo, rest, query, opts):
        """GitHub's Actions API as Symphony's runners use it, over the jobs `stub_job` queued."""
        jobs = [job for job in self.jobs if job["repo"] == repo]
        if rest == ["permissions", "fork-pr-contributor-approval"]:
            return 200, json.dumps({"approval_policy": "all_external_contributors"})
        if rest == ["runs"]:
            status = dict(part.split("=", 1) for part in query.split("&") if "=" in part).get("status")
            runs = sorted({job["run_id"] for job in jobs if status in (None, job["status"])})
            return 200, json.dumps({"total_count": len(runs), "workflow_runs": [{"id": run} for run in runs]})
        if rest[:1] == ["runs"] and rest[1].isdigit():
            of_run = [job for job in jobs if job["run_id"] == int(rest[1])]
            if rest[2:] == ["jobs"]:
                return 200, json.dumps({"jobs": of_run})
            if len(rest) == 2 and of_run:
                return 200, json.dumps({"id": int(rest[1]), "path": ".github/workflows/ci.yml", "head_repository": {"full_name": repo}})
        if rest[:1] == ["jobs"]:
            job = next((job for job in jobs if job["id"] == int(rest[1])), None)
            if job and rest[2:] == ["rerun"]:
                self.reruns.append(job["id"])
                return 200, ""
            if job:
                return 200, json.dumps(job)
        if rest == ["runners", "generate-jitconfig"]:
            runner = {"id": len(self.registered) + 1, "name": opts["fields"]["name"]}
            self.registered.append(runner)
            return 200, json.dumps({"runner": runner, "encoded_jit_config": "bm90IGEgY29uZmlndXJhdGlvbg=="})
        if rest == ["runners"]:
            return 200, json.dumps({"runners": self.registered})
        if rest[:1] == ["runners"] and opts.get("--method") == "DELETE":
            return 200, ""
        return None

    def stub_job(self, repo, conclusion=None):
        with self.lock:
            if conclusion:
                self.jobs[-1].update(status="completed", conclusion=conclusion, runner_name=self.registered[-1]["name"])
            else:
                number = 600 + len(self.jobs)
                self.jobs.append({"repo": repo, "id": number, "run_id": number - 100, "run_attempt": 1, "workflow_name": "ci", "name": "test",
                                  "html_url": f"https://github.com/{repo}/actions/runs/{number - 100}/job/{number}",
                                  "labels": ["symphony-linux"], "head_branch": "main", "head_sha": self.ref(repo, "main"), "status": "queued",
                                  "conclusion": None, "runner_name": None, "created_at": "2026-12-17T10:00:00Z", "started_at": None,
                                  "completed_at": None})
            return self.jobs[-1]

    def snapshot(self):
        with self.lock:
            return [{"number": p.number, "url": p.url, "head": p.head, "base": p.base, "title": p.title,
                     "state": p.state, "merged": p.merged, "merge_commit": p.merge_commit} for p in self.pulls]


VALUE_OPTIONS = {"--repo", "--head", "--base", "--title", "--body", "--json", "--jq", "--hostname", "--method", "-X",
                 "-f", "-F", "--field", "--raw-field", "--template", "-q", "-H", "--header"}


def options(args):
    """The `--name value` options of a call (and flags as `--name: True`); repeated ones keep the last."""
    found, index = {}, 0
    while index < len(args):
        arg = args[index]
        if arg in VALUE_OPTIONS and index + 1 < len(args):
            found[arg] = args[index + 1]
            index += 2
        else:
            if arg.startswith("-"):
                found[arg] = True
            index += 1
    return found


def is_option_value(args, arg):
    index = args.index(arg)
    return index > 0 and args[index - 1] in VALUE_OPTIONS


def graphql_fields(args):
    """The `-f name=value` / `-F name=value` fields of a `gh api` call."""
    fields = {}
    for flag, value in zip(args, args[1:]):
        if flag in ("-f", "-F", "--field", "--raw-field") and "=" in value:
            name, _, field = value.partition("=")
            fields[name] = field
    return fields


def _handler(stub):
    class Handler(StubHandler):
        def do_POST(self):  # noqa: N802 - BaseHTTPRequestHandler's name
            body = self.request_body().decode(errors="replace")
            if self.route == "/_stub/job":
                query = dict(parse_qsl(urlsplit(self.path).query))
                return self.respond(200, json.dumps(stub.github.stub_job(query["repo"], query.get("conclusion"))))
            try:
                args = read_call(body)
            except GhStubError as error:
                return self.respond(400, f"gh stub: {error}\n", content_type="text/plain", sent=body)
            status, output = stub.github.answer(args)
            return self.respond(status, output, content_type="text/plain", fields={"args": args, "status": status})

        def do_GET(self):  # noqa: N802
            if self.route == "/pulls":
                return self.respond(200, json.dumps(stub.github.snapshot()))
            if self.route == "/_stub/actions":
                github = stub.github
                return self.respond(200, json.dumps({"jobs": github.jobs, "registered": github.registered, "reruns": github.reruns}))
            return self.respond(404, "github stub: POST each call to /, GET /pulls\n", content_type="text/plain")

    return Handler


class GitHubStub(StandIn):
    def __init__(self, repos, *, port=0, log=None):
        self.github = GitHub(repos)
        super().__init__(_handler(self), port=port, log=log)


def parse_args(argv):
    parser = argparse.ArgumentParser(description=__doc__.split("\n\n")[0])
    parser.add_argument("--repo", action="append", default=[], required=True,
                        help="owner/name=/path/to/bare.git, once per repository")
    parser.add_argument("--port", type=int, default=0)
    parser.add_argument("--log", type=Path)
    return parser.parse_args(argv)


def main(argv=None):
    args = parse_args(sys.argv[1:] if argv is None else argv)
    repos = dict(entry.split("=", 1) for entry in args.repo)
    stub = GitHubStub(repos, port=args.port, log=args.log)
    serve_cli(stub.server, f"github stub on {stub.url} (repos {', '.join(repos)}, log {args.log or 'none'})")
    return 0


if __name__ == "__main__":
    sys.exit(main())
