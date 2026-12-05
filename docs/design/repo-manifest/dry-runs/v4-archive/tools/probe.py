# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml"]
# ///
"""Run each manifest command once, on one real file, in a disposable clone.

Usage: uv run tools/probe.py <repo> <manifest.yml> <facts.json> <workdir> [--reuse] [--only PATH] [--full]

The clone is of the repository's committed HEAD, which is expected to pass its own checks: any
command that fails on it is a finding. --reuse keeps an earlier clone and its installs.
--only limits the probe to projects whose path starts with PATH. --full also runs commands
that take no file (a whole test suite).
"""
import json, os, platform, re, shlex, shutil, subprocess, sys, time
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).parent))
from common import CODE_EXT, glob_match, join, under

BOXES = ("format", "lint", "types", "tests", "generated")
TOOL_EXT = {
    "biome": {".js", ".jsx", ".ts", ".tsx", ".json", ".css"}, "eslint": {".js", ".jsx", ".ts", ".tsx"},
    "prettier": {".js", ".jsx", ".ts", ".tsx", ".css", ".md", ".json"}, "tsc": {".ts", ".tsx"},
    "ruff": {".py"}, "mypy": {".py"}, "ty": {".py"}, "pytest": {".py"},
    "credo": {".ex", ".exs"}, "mix-format": {".ex", ".exs"}, "mix-compile": {".ex"}, "exunit": {".exs"},
    "swift": {".swift"}, "swiftlint": {".swift"}, "ktlint": {".kt", ".kts"}, "android-lint": {".kt", ".java", ".xml"},
    "gradle": {".kt", ".java"}, "golangci-lint": {".go"}, "go": {".go"}, "clippy": {".rs"}, "rustfmt": {".rs"},
    "cargo": {".rs"}, "vitest": {".ts", ".tsx", ".js"}, "jest": {".ts", ".tsx", ".js"}, "shell": {".sh"},
}
IMAGES = {"mailpit": "axllent/mailpit", "mailhog": "mailhog/mailhog", "minio": "minio/minio", "localstack": "localstack/localstack",
          "opensearch": "opensearchproject/opensearch", "elasticsearch": "elasticsearch", "valkey": "valkey/valkey",
          "clickhouse": "clickhouse/clickhouse-server", "mailcatcher": "schickling/mailcatcher"}
HOST = "macos" if platform.system() == "Darwin" else "linux"


class Probe:
    def __init__(self, repo, manifest, facts, workdir, reuse=False, only=None, full=False):
        self.repo, self.m, self.f = repo, manifest, facts
        self.clone = workdir / "clone"
        self.log = open(workdir / "probe.log", "a")
        self.only, self.full = only, full
        self.findings, self.passed, self.skipped = [], [], []
        workdir.mkdir(parents=True, exist_ok=True)
        if not (reuse and self.clone.exists()):
            shutil.rmtree(self.clone, ignore_errors=True)
            subprocess.run(["git", "clone", "-q", str(repo), str(self.clone)], check=True)
            self.fresh = True
        else:
            self.fresh = False
        out = subprocess.run(["git", "-C", str(self.clone), "ls-files"], capture_output=True, text=True).stdout
        self.files = out.split()
        self.docker = shutil.which("docker") and subprocess.run(["docker", "info"], capture_output=True).returncode == 0
        self.started = []
        runtimes = ((manifest.get("environments") or {}).get("workspace") or {}).get("runtimes") or {}
        pins = [f"{k}@{v}" for k, v in runtimes.items() if re.fullmatch(r"[\w.+-]+", str(v)) and k != "xcode"]
        self.prefix = f"mise exec {' '.join(pins)} -- " if pins and shutil.which("mise") else ""
        subprocess.run(["mise", "trust", "-q", str(self.clone)], capture_output=True)
        owners = {p["path"] for p in facts["projects"]} | {p["path"] for p in manifest.get("projects") or []}
        self.owner_paths = sorted(owners, key=lambda p: -len(p) if p != "." else 0)

    # ---------- running ----------
    def sh(self, cmd, cwd, env=None, timeout=600):
        started = time.time()
        self.log.write(f"\n$ (cd {cwd.relative_to(self.clone) if cwd != self.clone else '.'}) {cmd}\n")
        try:
            r = subprocess.run(["bash", "-c", self.prefix + "bash -c " + shlex.quote(cmd)], cwd=cwd, capture_output=True, text=True, timeout=timeout,
                               env={**{k: v for k, v in os.environ.items() if k != "VIRTUAL_ENV"}, **(env or {})})
            out, code = (r.stdout + r.stderr), r.returncode
        except subprocess.TimeoutExpired as e:
            out, code = f"timed out after {timeout}s\n{(e.stdout or b'')[-2000:]}", -1
        self.log.write(out[-4000:] + f"\n[exit {code}, {time.time() - started:.0f}s]\n")
        self.log.flush()
        return code, out, time.time() - started

    def record(self, at, cmd, code, out, seconds, note=None):
        if code == 0:
            self.passed.append({"at": at, "command": cmd, "seconds": round(seconds)})
            return True
        tail = "\n".join(out.strip().splitlines()[-25:])
        self.findings.append({"layer": "probe", "at": at, "command": cmd,
                              "finding": note or ("timed out" if code == -1 else f"exit {code} on a clean checkout"),
                              "evidence": tail})
        return False

    def skip(self, at, why):
        self.skipped.append({"at": at, "why": why})

    def reset(self):
        subprocess.run(["git", "checkout", "-q", "--", "."], cwd=self.clone)

    def changed(self, pathspecs=None):
        r = subprocess.run(["git", "status", "--porcelain", "--untracked-files=no", "--", *(pathspecs or ["."])],
                           cwd=self.clone, capture_output=True, text=True)
        return r.stdout.strip()

    # ---------- environment ----------
    def prepare(self):
        ws = (self.m.get("environments") or {}).get("workspace") or {}
        env = ws.get("env") or {}
        if not self.fresh:
            return True
        for key in ("install", "prepare"):
            for i, step in enumerate(ws.get(key) or []):
                at = f"environments.workspace.{key}[{i}]"
                code, out, secs = self.sh(step["run"], self.clone / step.get("dir", "."), {**env, **(step.get("env") or {})}, 1800)
                if not self.record(at, step["run"], code, out, secs):
                    return False
        return True

    def services_for(self, project_name):
        needed = []
        for s in self.m.get("services") or []:
            for r in s.get("required_by") or []:
                if r.get("stage") == "tests" and (not r.get("projects") or project_name in r["projects"]):
                    needed.append(s)
        return needed

    def start_services(self, services, at):
        if not services:
            return True
        if not self.docker:
            self.skip(at, f"needs {', '.join(s['name'] for s in services)}: Docker is not running on this host")
            return False
        for s in services:
            if s["name"] in self.started:
                continue
            compose = re.search(r"((?:[\w./-]+/)?(?:docker-)?compose[\w.-]*\.ya?ml) services\.([\w-]+)", s.get("source", ""))
            if compose:
                # the repository's own definition: its env, healthcheck and ports
                file, service = compose.groups()
                # compose.yml and its override load together by default; an override alone is not a project
                default = bool(re.fullmatch(r"(docker-)?compose(\.override)?\.ya?ml", file.rsplit("/", 1)[-1]))
                cmd = f"docker compose {'' if default and '/' not in file else f'-f {file} '}up -d --wait {service}"
                code, out, secs = self.sh(cmd, self.clone, timeout=600)
                if code != 0:
                    self.skip(at, f"could not start {s['name']} from {file}: {out.strip()[-300:]}")
                    return False
                self.started.append(s["name"])
                self.compose_used = True
                continue
            image = IMAGES.get(s["name"], s["name"]) + (f":{s['version']}" if s.get("version") else "")
            port = s.get("port")
            env = {"postgres": "-e POSTGRES_PASSWORD=postgres -e POSTGRES_HOST_AUTH_METHOD=trust",
                   "mysql": "-e MYSQL_ALLOW_EMPTY_PASSWORD=yes"}.get(s["name"], "")
            cmd = f"docker run -d --rm --name probe-{s['name']} {env} {f'-p {port}:{port}' if port else ''} {image}"
            code, out, secs = self.sh(cmd, self.clone, timeout=300)
            if code != 0:
                self.skip(at, f"could not start {s['name']}: {out.strip()[-200:]}")
                return False
            self.started.append(s["name"])
        if any(not getattr(self, "compose_used", False) for _ in [0]):
            time.sleep(5)
        return True

    def stop_services(self):
        if getattr(self, "compose_used", False):
            subprocess.run(["docker", "compose", "down", "-v", "--remove-orphans"], cwd=self.clone, capture_output=True)
        for name in self.started:
            subprocess.run(["docker", "rm", "-f", f"probe-{name}"], capture_output=True)

    # ---------- files ----------
    def owner(self, path):
        return next(p for p in self.owner_paths if under(path, p))

    def pick(self, project, entry, kind):
        base = project["path"]
        ignore = [join(base, g) for g in project.get("ignore") or []]
        globs = None
        if kind == "tests":
            globs = [join(base, g) for g in entry.get("test_files") or []]
        elif entry.get("files"):
            globs = [join(base, g) for g in entry["files"]]
        exts = TOOL_EXT.get(entry.get("tool", ""), set())
        candidates = []
        for x in self.files:
            if not under(x, base) or self.owner(x) != base and not globs:
                continue
            if any(glob_match(g, x) for g in ignore):
                continue
            ext = "." + x.rsplit(".", 1)[-1] if "." in x.rsplit("/", 1)[-1] else ""
            if globs is not None:
                if not any(glob_match(g, x) for g in globs):
                    continue
            elif exts and ext not in exts:
                continue
            elif not exts and ext not in CODE_EXT:
                continue
            if kind == "sources" and re.search(r"(^|/)(tests?|__tests__|spec)/|[._-](test|spec)\.", x):
                continue
            candidates.append(x)
        code_first = sorted(candidates, key=lambda x: ("." + x.rsplit(".", 1)[-1] not in CODE_EXT, x))
        sized = [x for x in code_first if (self.clone / x).stat().st_size > 200]
        return (sized or code_first or [None])[0]

    def fill(self, cmd, file, cwd_rel):
        if file is None:
            return cmd
        rel = os.path.relpath(file, cwd_rel if cwd_rel != "." else ".")
        stem = Path(file).stem
        values = {"files": [rel], "sources": [rel], "test_names": [stem]}

        def sub(m):
            name, sep, tpl = m.group(1), m.group(3), m.group(5)
            items = values.get(name, [rel])
            if tpl is not None:
                return " ".join(tpl.replace("%", i) for i in items)
            return (sep if sep is not None else " ").join(items)
        return re.sub(r"\{(files|sources|test_names)(/([^}]*))?(:([^}]*))?\}", sub, cmd)

    # ---------- probing ----------
    def run_entry(self, i, project, box, j, entry):
        at = f"projects[{i}].{box}[{j}]"
        if entry.get("hosts") and HOST not in entry["hosts"] or project.get("host", HOST) != HOST and project.get("host") == "macos":
            return self.skip(at, f"runs on {entry.get('hosts') or project.get('host')}, this host is {HOST}")
        for name in entry.get("secrets") or []:
            if name not in os.environ:
                return self.skip(at, f"needs secret {name}")
        dir_rel = project["path"] if entry.get("dir", "project") == "project" else "."
        cwd = self.clone / dir_rel
        env = {**((self.m.get("environments") or {}).get("workspace") or {}).get("env", {}), **(entry.get("env") or {})}
        timeout = 300 if entry.get("cost") == "fast" else 1800

        if box == "generated":
            code, out, secs = self.sh(entry["run"], cwd, env, timeout)
            if self.record(f"{at}.run", entry["run"], code, out, secs):
                diff = self.changed([join(project["path"], p) for p in entry["paths"]] if entry.get("paths") else None)
                if diff:
                    self.findings.append({"layer": "probe", "at": f"{at}.run", "command": entry["run"],
                                          "finding": "generation changed committed files on a clean checkout", "evidence": diff[:1500]})
            self.reset()
            return

        if box == "tests":
            if not self.start_services(self.services_for(project["name"]), at):
                return
            for k, step in enumerate(entry.get("before") or []):
                code, out, secs = self.sh(step["run"], self.clone / step.get("dir", "."), env, 900)
                if not self.record(f"{at}.before[{k}]", step["run"], code, out, secs):
                    return
            keys = [("run", "tests"), ("related", "sources")]
        else:
            keys = [("check", "sources"), ("fix", "sources")]

        for key, kind in keys:
            cmd = entry.get(key)
            if not cmd:
                continue
            takes_files = bool(re.search(r"\{(files|sources|test_names)", cmd))
            if not takes_files and box == "tests" and not self.full:
                self.skip(f"{at}.{key}", "takes no file: runs the whole suite (use --full)")
                continue
            file = self.pick(project, entry, kind) if takes_files else None
            if takes_files and file is None:
                self.skip(f"{at}.{key}", "no file in the project matches it")
                continue
            filled = self.fill(cmd, file, dir_rel)
            code, out, secs = self.sh(filled, cwd, env, timeout)
            if key == "fix":
                diff = self.changed()
                self.reset()
                if code == 0 and diff:
                    self.findings.append({"layer": "probe", "at": f"{at}.fix", "command": filled,
                                          "finding": "fix changed a file that is clean on main: fix and check disagree",
                                          "evidence": diff[:800]})
                    continue
            self.record(f"{at}.{key}", filled, code, out, secs)

    def run(self):
        try:
            if not self.prepare():
                return
            for i, project in enumerate(self.m.get("projects") or []):
                if self.only and not under(project["path"], self.only):
                    continue
                for box in BOXES:
                    for j, entry in enumerate(project.get(box) or []):
                        self.run_entry(i, project, box, j, entry)
        finally:
            self.stop_services()
            self.reset()


if __name__ == "__main__":
    args = [a for a in sys.argv[1:] if not a.startswith("--")]
    only = sys.argv[sys.argv.index("--only") + 1] if "--only" in sys.argv else None
    if only in args:
        args.remove(only)
    repo, manifest, facts, workdir = Path(args[0]).resolve(), yaml.safe_load(open(args[1])), json.load(open(args[2])), Path(args[3])
    workdir.mkdir(parents=True, exist_ok=True)
    p = Probe(repo, manifest, facts, workdir, reuse="--reuse" in sys.argv, only=only, full="--full" in sys.argv)
    p.run()
    for f in p.findings:
        print(json.dumps(f))
    for s in p.skipped:
        print(json.dumps({"layer": "probe", "skipped": s["at"], "why": s["why"]}))
    print(f"probe: {len(p.passed)} passed, {len(p.findings)} findings, {len(p.skipped)} skipped (log: {workdir / 'probe.log'})")
    sys.exit(1 if p.findings else 0)
