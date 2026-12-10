# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml"]
# ///
"""Check a manifest against the facts pack and the repository's files.

Usage: uv run tools/crosscheck.py <repo> <manifest.yml> <facts.json>
Prints one finding per line as JSON, then a summary line. Exit 1 when there are findings.
"""
import json, re, shlex, sys
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).parent))
from common import SKIP_DIRS, git_files, glob_match, join, parent_of, under

BOXES = ("format", "lint", "types", "generated", "tests")
RUNNERS = {"npm": "run", "pnpm": None, "yarn": None, "bun": "run"}
MIX_BUILTIN = {"compile", "test", "format", "deps.get", "deps.compile", "deps.unlock", "run", "escript.build", "release",
               "ecto.migrate", "ecto.create", "ecto.setup", "ecto.reset", "help", "hex.audit", "xref", "clean",
               "credo", "dialyzer", "sobelow", "phx.server", "assets.deploy", "deps.audit", "hex.outdated"}
WRAPPERS = {"run", "npx", "bunx", "pnpx", "exec", "dlx", "uv", "uvx", "poetry", "pipenv", "env", "time", "sh", "bash", "-c",
            "python", "python3", "-m", "node", "sudo", "xcrun", "./gradlew", "gradlew", "go", "cargo", "swift"}
GRADLE_STANDARD = re.compile(r"^(assemble\w*|build|check|clean|test\w*|lint\w*|compile\w*|connected\w*|bundle\w*|"
                             r"install\w*|dependencies|tasks|ktlint\w*|detekt\w*|spotless\w*|verify\w*|record\w*|"
                             r"compare\w*|jacoco\w*|koverReport|kover\w*|jar|publish\w*)$")
# Package manager commands that are not package.json scripts (yarn npm audit, pnpm audit, npm outdated...).
PACKAGE_MANAGER_BUILTIN = {"install", "ci", "i", "add", "exec", "x", "dlx", "test", "build", "turbo", "workspaces",
                           "npm", "audit", "outdated", "why", "info", "dedupe", "pack", "publish", "version", "config",
                           "constraints", "up", "upgrade", "list", "ls"}
SERVICE_ALIASES = {"postgresql": "postgres", "pg": "postgres", "mongo": "mongodb", "es": "elasticsearch"}


class Check:
    def __init__(self, repo, manifest, facts):
        self.repo, self.m, self.f = repo, manifest, facts
        self.files = git_files(repo)
        self.findings = []
        self.texts = {}

    def find(self, at, message, evidence=None):
        self.findings.append({"layer": "crosscheck", "at": at, "finding": message, **({"evidence": evidence} if evidence else {})})

    def text(self, rel):
        if rel not in self.texts:
            try:
                self.texts[rel] = (self.repo / rel).read_text(errors="replace")
            except Exception:
                self.texts[rel] = None
        return self.texts[rel]

    # ---------- products ----------
    def owner(self, path):
        """The facts pack's module holding a path: the deepest project whose path holds it."""
        paths = sorted({p["path"] for p in self.f["projects"]} | {"."}, key=lambda x: -len(x) if x != "." else 0)
        return next(x for x in paths if under(path, x))

    def products(self):
        paths = {p["path"] for p in self.f["projects"]} | {s["path"] for s in self.f["stray_manifests"]}
        names = [p.get("name") for p in self.m.get("products") or []]
        for i, p in enumerate(self.m.get("products") or []):
            path = p.get("path")
            if path not in paths and path != ".":
                hint = f"; {path} is inside {self.owner(path)}" if (self.repo / path).exists() else ""
                self.find(f"products[{i}]", f"no module at {path} in the facts: a product's path is a module the facts pack lists{hint}")
        for i, s in enumerate(self.m.get("services") or []):
            for r in s.get("required_by") or []:
                for n in r.get("products") or []:
                    if n not in names:
                        self.find(f"services[{i}].required_by", f"product {n!r} is not in products")
        for i, c in enumerate(self.m.get("ci") or []):
            for n in c.get("products") or []:
                if n not in names:
                    self.find(f"ci[{i}].products", f"product {n!r} is not in products")

    # ---------- entries ----------
    def entries(self):
        """(at, box, entry) for every check, generated step and test runner of the toolchain."""
        tc = self.m.get("toolchain") or {}
        for box in BOXES:
            for j, e in enumerate(tc.get(box) or []):
                yield f"toolchain.{box}[{j}]", box, e

    def entry_dirs(self, entry):
        """The dirs a command runs in: {module_dir} becomes each module its files reach."""
        d = entry.get("dir") or "."
        if "{module_dir}" not in d:
            return [d]
        globs = entry.get("files") or entry.get("test_files") or ["**"]
        owners = {self.owner(x) for x in self.files if any(glob_match(g, x) for g in globs)}
        return sorted(d.replace("{module_dir}", o) for o in owners) or ["."]

    def globs(self):
        for at, box, e in self.entries():
            for key in ("files", "test_files", "paths"):
                for g in e.get(key) or []:
                    hits = [x for x in self.files if glob_match(g, x)]
                    if not hits and key != "paths":
                        self.find(f"{at}.{key}", f"{g} matches no file in the repository: globs are relative to the root")

    # ---------- unclassified ----------
    def unclassified(self):
        tc = self.m.get("toolchain") or {}
        haystack = json.dumps(self.m.get("unmapped") or []) + json.dumps(self.m.get("actions") or [])
        globs = list(tc.get("ignore") or [])
        for _, _, e in self.entries():
            for key in ("files", "test_files", "paths", "when"):
                globs += e.get(key) or []
        for w in tc.get("wider") or []:
            globs += w.get("when") or []
        defaults = any(not (e.get("files") or e.get("test_files") or e.get("paths")) for _, box, e in self.entries()
                       if box in ("format", "lint"))
        for u in self.f["unclassified"]:
            path = u["path"]
            inside = [x for x in self.files if under(x, path)]
            if path in haystack:
                continue
            if any(glob_match(g, x) for g in globs for x in inside):
                continue
            if any(path in cmd for _, cmd, _ in self.commands()):
                continue
            if any(under(p.get("path", ""), path) and p.get("path") != "." for p in self.m.get("products") or []):
                continue
            note = " (a check on every file only formats or lints it)" if defaults else ""
            self.find("unclassified", f"{path} ({u['files_by_kind']}) is not resolved: give it an ignore glob, a check or "
                                      f"runner whose globs match it, or an unmapped entry naming it{note}")

    # ---------- commands and sources ----------
    def commands(self):
        """(at, command, entry) for every command in the manifest, with the dir it runs in."""
        out = []
        tc = self.m.get("toolchain") or {}
        for k in ("install", "prepare"):
            for i, s in enumerate(tc.get(k) or []):
                out.append((f"toolchain.{k}[{i}]", s.get("run", ""), {**s, "_dir": s.get("dir", ".")}))
        for i, w in enumerate(tc.get("wider") or []):
            out.append((f"toolchain.wider[{i}]", w.get("run", ""), {**w, "_dir": "."}))
        for n, product in enumerate(self.m.get("products") or []):
            at = f"products[{n}]"
            app = product.get("app") or {}
            for i, s in enumerate(app.get("prepare") or []):
                out.append((f"{at}.app.prepare[{i}]", s.get("run", ""), {**s, "_dir": s.get("dir", ".")}))
            for k in ("start", "stop"):
                if app.get(k):
                    out.append((f"{at}.app.{k}", app[k].get("run", ""), {**app[k], "_dir": app[k].get("dir", ".")}))
            for i, b in enumerate(app.get("builds") or []):
                out.append((f"{at}.app.builds[{i}]", b.get("run", ""), {**b, "_dir": "."}))
            e2e = product.get("e2e") or {}
            if e2e.get("run"):
                out.append((f"{at}.e2e", e2e["run"], {**e2e, "_dir": product.get("path", ".")}))
        for at, box, e in self.entries():
            for d in self.entry_dirs(e):
                base = {**e, "_dir": d}
                for key in ("check", "fix", "run", "related"):
                    if e.get(key):
                        out.append((f"{at}.{key}", e[key], base))
            for k, s in enumerate(e.get("before") or []):
                out.append((f"{at}.before[{k}]", s["run"], {**s, "_dir": s.get("dir", ".")}))
        for i, a in enumerate(self.m.get("actions") or []):
            out.append((f"actions[{i}]", a.get("run", ""), {**a, "_dir": a.get("dir", ".")}))
        for i, p in enumerate(self.m.get("products") or []):
            build = p.get("build") or ""
            if build and not re.search(r"(^|/)Dockerfile", build):
                out.append((f"products[{i}].build", build, {**p, "_dir": p.get("path", ".")
                            if not build.startswith(("./gradlew", "gradle")) else "."}))
        return out

    def sources(self):
        def walk(node, at):
            if isinstance(node, dict):
                if isinstance(node.get("source"), str):
                    self.source_exists(at, node["source"])
                for k, v in node.items():
                    walk(v, f"{at}.{k}" if at else k)
            elif isinstance(node, list):
                for i, v in enumerate(node):
                    walk(v, f"{at}[{i}]")
        walk(self.m, "")

    def source_exists(self, at, source):
        for path in source_files(source):
            if (self.repo / path).exists() or ("*" in path and any(glob_match(path, x) for x in self.files)):
                continue
            near = [x for x in self.files if x.endswith("/" + path)]
            hint = f": did you mean {near[0]}? Write paths from the repository root" if near else ""
            self.find(f"{at}.source", f"source file {path} does not exist{hint}")

    def command_evidence(self):
        for at, cmd, entry in self.commands():
            source = entry.get("source", "")
            texts = [self.text(x) for x in source_files(source)]
            src_text = "\n".join(x for x in texts if x) + "\n" + source if any(texts) else None
            for segment in split_segments(cmd):
                problem = self.check_segment(segment, entry["_dir"], src_text)
                if problem:
                    self.find(at, problem, f"command: {cmd} | source: {source}")
                    break

    def check_segment(self, segment, d, src_text):
        tokens = [t for t in tokenize(segment) if not re.match(r"^\w+=", t)]
        if not tokens or tokens[0] in ("cd", "cp", "mkdir", "echo", "export", "test", "[", "true", "rm", "touch", "ln", "cat"):
            return None
        prog = tokens[0]
        # package scripts
        if prog in RUNNERS and len(tokens) > 1:
            rest = tokens[1:]
            if rest[0] in ("--filter", "-F", "workspace", "--cwd", "-C", "--prefix", "-w", "--workspace"):
                return None  # targets another package: checked by the program it runs, not here
            if rest[0] in ("run", "run-script"):
                rest = rest[1:]
            elif RUNNERS[prog] == "run":
                return self.check_program(rest, d, src_text) if rest[0] in ("x", "exec") else None
            if not rest or rest[0].startswith("-"):
                return None
            script = rest[0]
            if script in PACKAGE_MANAGER_BUILTIN:
                return None
            for pkg in package_jsons_up(d):
                data = self.json(pkg)
                if data and script in (data.get("scripts") or {}):
                    return None
                deps = {**(data or {}).get("dependencies", {}), **(data or {}).get("devDependencies", {})}
                if prog != "npm" and data and (script in deps or any(d.endswith("/" + script) for d in deps)):
                    return None  # yarn, pnpm and bun also run a dependency's binary
            if self.has_bin(script, d):
                return None
            return f"no package.json script {script!r} in {d} or above"
        if prog == "mix" and len(tokens) > 1:
            task = tokens[1]
            if task.startswith("-"):
                return None
            elixir = [p for p in self.f["projects"] if p["ecosystem"] == "elixir" and under(d, p["path"]) or
                      p["ecosystem"] == "elixir" and p["path"] == d]
            known = set(MIX_BUILTIN)
            for p in elixir:
                known |= set(p.get("scripts") or {}) | set(p.get("mix_tasks") or [])
            if task in known or (src_text and task in src_text):
                return None
            return f"mix task {task!r} is not an alias, a task in lib/mix/tasks, or a known built-in"
        if prog.endswith("gradlew") or prog == "gradle":
            return self.check_gradle(tokens[1:], src_text)
        if prog in ("make", "just") and len(tokens) > 1 and not tokens[1].startswith("-"):
            target = tokens[1]
            for name in ("Makefile", "justfile"):
                t = self.text(join(d, name)) or ""
                if re.search(rf"^{re.escape(target)}\s*:", t, re.M):
                    return None
            return f"no {prog} target {target!r} in {d}"
        return self.check_program(tokens, d, src_text)

    def check_gradle(self, args, src_text):
        gradle_text = "\n".join(self.text(x) or "" for x in self.files if x.endswith((".gradle.kts", ".gradle")))
        for task in args:
            if task.startswith("-") or task == "PLACEHOLDER" or "'" in task:
                continue
            name = task.split(":")[-1]
            if GRADLE_STANDARD.match(name) or name in gradle_text or (src_text and name in src_text):
                continue
            return f"Gradle task {name!r} is not a standard task and appears in no Gradle file or the source"
        return None

    def check_program(self, tokens, d, src_text):
        words = [t for t in tokens if t not in WRAPPERS and not t.startswith("-") and "{" not in t and t != "PLACEHOLDER"]
        if not words:
            return None
        prog = words[0]
        if prog.startswith("$") or prog.split("/")[0] in SKIP_DIRS:
            return None
        if prog.startswith(("./", "scripts/", "bin/")) or "/" in prog:
            target = join(d, prog.removeprefix("./"))
            if not (self.repo / target).exists() and not (self.repo / prog.removeprefix("./")).exists():
                return f"{prog} does not exist (looked in {d})"
            return None
        if src_text is None:
            return None
        name = prog.rsplit("/", 1)[-1]
        if name in src_text:
            return None
        return f"{name!r} does not appear in the source file: the command is not backed by it"

    def has_bin(self, name, d):
        for p in self.f["projects"]:
            if p["ecosystem"] == "node" and name in (p.get("bin") or []):
                return True
        return False

    def json(self, rel):
        t = self.text(rel)
        try:
            return json.loads(t) if t else None
        except Exception:
            return None

    # ---------- CI ----------
    def ci(self):
        all_jobs = self.f["ci_jobs"]
        names = [(c.get("name") or "") for c in self.m.get("ci") or []]
        for i, name in enumerate(names):
            if not any(matches_job(name, j) for j in all_jobs):
                self.find(f"ci[{i}]", f"no CI job named {name!r}")

        def covered(job, seen=()):
            if any(matches_job(n, job) for n in names):
                return True
            called = (job.get("uses") or "").removeprefix("./")
            if called:  # a caller is covered by the jobs of the workflow it calls
                return any(covered(j) for j in all_jobs if j["workflow"] == called)
            callers = [j for j in all_jobs if (j.get("uses") or "").removeprefix("./") == job["workflow"] and j not in seen]
            return any(any(matches_job(n, c) for n in names) for c in callers)

        for j in all_jobs:
            if shows_on_pull_requests(j, all_jobs) and not covered(j):
                self.find("ci", f"CI job {j['name']!r} ({j['workflow']} jobs.{j['job']}) shows on pull requests but is not in ci")

    # ---------- services ----------
    def services(self):
        listed = [SERVICE_ALIASES.get(s.get("name", ""), s.get("name", "")) for s in self.m.get("services") or []]
        unmapped = json.dumps(self.m.get("unmapped") or [])
        wanted = []
        for c in self.f["compose_services"]:
            if c["image"] and not c["build"]:
                wanted.append((c["service"], c["image"], f"{c['file']} services.{c['service']}"))
        for j in self.f["ci_jobs"]:
            for name, image in (j.get("services") or {}).items():
                if image:
                    wanted.append((name, image, f"{j['workflow']} jobs.{j['job']}.services.{name}"))
        seen = set()
        for name, image, where in wanted:
            base = image_base(image)
            if (base, name) in seen:
                continue
            seen.add((base, name))
            if any(l and (l in base or base in l or l == name) for l in listed) or name in unmapped or base in unmapped:
                continue
            self.find("services", f"service {name!r} (image {image}) is not in services or unmapped", where)

    # ---------- requires ----------
    def requires(self):
        everything = []
        tc = self.m.get("toolchain") or {}
        for r in tc.get("requires") or []:
            everything.append(("toolchain.requires", r))
        for at, _, e in self.entries():
            for r in e.get("requires") or []:
                everything.append((f"{at}.requires", r))
        for n, product in enumerate(self.m.get("products") or []):
            for r in (product.get("app") or {}).get("requires") or []:
                everything.append((f"products[{n}].app.requires", r))
        gradle = [p for p in self.f["projects"] if p["ecosystem"] == "gradle"]
        gradle_text = "\n".join(self.text(x) or "" for x in self.files if x.endswith((".gradle.kts", ".gradle", "libs.versions.toml")))
        ci_text = json.dumps(self.f["ci_jobs"])
        for at, r in everything:
            kind, _, version = r.partition(" ")
            if kind in ("android-sdk", "android-emulator"):
                if not gradle or "android" not in gradle_text:
                    self.find(at, f"{r}: no Android Gradle build in the facts")
                elif version and version not in gradle_text and version not in ci_text:
                    self.find(at, f"{r}: version {version} is not in any Gradle file or CI job")
            elif kind == "xcode":
                if not any(p["ecosystem"] == "swift" for p in self.f["projects"]):
                    self.find(at, f"{r}: no Swift package or Xcode project in the facts")
                xcode = (self.f["runtimes"].get("xcode") or {}).get("version")
                if version and version != xcode and version not in ci_text:
                    self.find(at, f"{r}: the facts give Xcode {xcode or 'nowhere'}")
            elif kind == "docker":
                if not self.f["dockerfiles"] and not self.f["compose_services"] and "docker" not in ci_text:
                    self.find(at, "docker: no Dockerfile, compose file or docker use in CI")
            elif kind == "chromium":
                if not re.search(r"playwright|puppeteer|cypress|chrom", json.dumps(self.f["projects"]) + ci_text, re.I):
                    self.find(at, "chromium: nothing in the facts uses a browser")

    def run(self):
        if self.m.get("status") == "mapped" and self.m.get("facts_hash") != self.f["hash"]:
            self.find("facts_hash", f"facts_hash is {self.m.get('facts_hash')!r}; the facts pack's hash is {self.f['hash']!r}")
        if self.m.get("status") != "mapped":
            return self.findings
        for step in (self.products, self.globs, self.unclassified, self.sources, self.command_evidence, self.ci, self.services, self.requires):
            step()
        return self.findings


def source_files(source):
    out = []
    for part in re.split(r";\s*", source):
        token = part.strip().split(" ")[0].strip("`'\"():,") if part.strip() else ""
        if token and ("." in token or "/" in token) and not token.startswith(("http", "$")):
            out.append(token.split(":")[0].split("#")[0])
    return out


def split_segments(cmd):
    """Split on && || ; | outside quotes."""
    out, cur, quote, i = [], "", None, 0
    while i < len(cmd):
        c = cmd[i]
        if quote:
            quote = None if c == quote else quote
        elif c in "'\"":
            quote = c
        elif cmd.startswith(("&&", "||"), i):
            out.append(cur); cur = ""; i += 2; continue
        elif c in ";|":
            out.append(cur); cur = ""; i += 1; continue
        cur += c; i += 1
    out.append(cur)
    return [s.strip() for s in out if s.strip()]


def tokenize(segment):
    try:
        return shlex.split(re.sub(r"\{[^}]*\}", "PLACEHOLDER", segment))
    except ValueError:
        return segment.split()


def package_jsons_up(d):
    out = []
    while True:
        out.append(join(d, "package.json"))
        if d in (".", ""):
            return out
        d = parent_of(d)


def image_base(image):
    name = image.split("@")[0].rsplit("/", 1)[-1].split(":")[0].lower()
    return SERVICE_ALIASES.get(name, name)


def shows_on_pull_requests(job, all_jobs):
    on = job.get("on")
    keys = set(on) if isinstance(on, (dict, list)) else {on}
    if keys & {"pull_request", "pull_request_target", "merge_group"}:
        return True
    if "push" in keys:
        push = on.get("push") if isinstance(on, dict) else None
        branches = (push or {}).get("branches") if isinstance(push, dict) else None
        only_tags = isinstance(push, dict) and push.get("tags") and not branches
        if not only_tags and (not branches or any(b not in ("main", "master", "develop") for b in branches)):
            return True
    if "workflow_call" in keys:
        return any((j.get("uses") or "").removeprefix("./") == job["workflow"] and shows_on_pull_requests(j, all_jobs)
                   for j in all_jobs)
    return False


def matches_job(name, job):
    if not name:
        return False
    if " / " in name:
        return any(matches_job(part, job) for part in name.split(" / "))
    n = name.lower()
    candidates = {job["name"].lower(), job["job"].lower()}
    if job.get("workflow_name"):
        candidates |= {f"{job['workflow_name']} / {c}".lower() for c in list(candidates)}
    for c in candidates:
        pattern = re.escape(c).replace(r"\$\{\{", "").replace(r"\}\}", "")
        pattern = re.sub(r"\\\$\\\{\\\{.*?\\\}\\\}", ".*", re.escape(c))
        if n == c or re.fullmatch(pattern, n) or n.startswith(c + " (") or c.startswith(n + " ("):
            return True
    return False


if __name__ == "__main__":
    repo, manifest, facts = Path(sys.argv[1]).resolve(), yaml.safe_load(open(sys.argv[2])), json.load(open(sys.argv[3]))
    findings = Check(repo, manifest, facts).run()
    for f in findings:
        print(json.dumps(f))
    print(f"crosscheck: {len(findings)} findings" if findings else "crosscheck: clean")
    sys.exit(1 if findings else 0)
