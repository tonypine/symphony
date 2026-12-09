# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml"]
# ///
"""Read what a repository declares and write facts.json for the scan.

Usage: uv run tools/facts.py <repo> [<out.json>]

Facts come from declarations only. A file a parser cannot read goes under `unreadable`;
it never turns into an empty list.
"""
import hashlib, json, re, sys, tomllib
from pathlib import Path

import yaml

sys.path.insert(0, str(Path(__file__).parent))
from common import (CODE_EXT, ECOSYSTEM_BY_MANIFEST, git_files, glob_match, join, parent_of, under)

TOOL_CONFIGS = [
    "biome.json", "biome.jsonc", ".eslintrc", ".eslintrc.js", ".eslintrc.cjs", ".eslintrc.json", ".eslintrc.yml",
    "eslint.config.js", "eslint.config.mjs", "eslint.config.cjs", "eslint.config.ts", ".prettierrc", ".prettierrc.json",
    ".prettierrc.js", ".prettierrc.cjs", "prettier.config.js", "prettier.config.mjs", ".prettierignore",
    "tsconfig.json", "vitest.config.ts", "vitest.config.mts", "vitest.config.js", "vitest.workspace.ts", "jest.config.js",
    "jest.config.ts", "playwright.config.ts", "cypress.config.ts", "turbo.json", "nx.json", "lint-staged.config.js",
    ".lintstagedrc", ".lintstagedrc.json", "ruff.toml", ".ruff.toml", "mypy.ini", "pytest.ini", "tox.ini", "setup.cfg",
    ".flake8", ".credo.exs", ".formatter.exs", ".dialyzer_ignore.exs", "detekt.yml", ".editorconfig", "lint.xml",
    ".swiftlint.yml", ".swiftformat", "rustfmt.toml", ".rustfmt.toml", "clippy.toml", ".golangci.yml", ".golangci.yaml",
    "Makefile", "justfile", "Taskfile.yml", "Dockerfile", ".env.example",
]
LOCKFILES = {
    "package-lock.json": "npm", "yarn.lock": "yarn", "pnpm-lock.yaml": "pnpm", "bun.lock": "bun", "bun.lockb": "bun",
    "uv.lock": "uv", "poetry.lock": "poetry", "Pipfile.lock": "pipenv", "requirements.txt": "pip", "mix.lock": "mix",
    "Cargo.lock": "cargo", "go.sum": "go", "Package.resolved": "swiftpm", "gradle/wrapper/gradle-wrapper.properties": "gradle",
    "Gemfile.lock": "bundler",
}


class Facts:
    def __init__(self, repo: Path):
        self.repo = repo
        self.files = git_files(repo)
        self.fileset = set(self.files)
        self.dirs = {parent_of(f) for f in self.files}
        self.unreadable = []

    def read(self, rel):
        try:
            return (self.repo / rel).read_text()
        except Exception as error:
            self.unreadable.append({"file": rel, "error": str(error)})
            return None

    def toml(self, rel):
        text = self.read(rel)
        if text is None:
            return None
        try:
            return tomllib.loads(text)
        except Exception as error:
            self.unreadable.append({"file": rel, "error": f"TOML: {error}"})

    def json(self, rel):
        text = self.read(rel)
        if text is None:
            return None
        try:
            return json.loads(text)
        except Exception as error:
            # package.json may not hold comments, but tsconfig-style files may
            self.unreadable.append({"file": rel, "error": f"JSON: {error}"})

    def yaml(self, rel):
        text = self.read(rel)
        if text is None:
            return None
        try:
            return yaml.safe_load(text)
        except Exception as error:
            self.unreadable.append({"file": rel, "error": f"YAML: {error}"})

    def manifests(self, name):
        return sorted(f for f in self.files if f == name or f.endswith("/" + name))

    def dirs_matching(self, base, globs, marker):
        """Directories under base, matching the workspace globs, that hold marker."""
        include = [join(base, g) for g in globs if not g.startswith("!")]
        exclude = [join(base, g[1:]) for g in globs if g.startswith("!")]
        found = []
        for manifest in self.manifests(marker):
            d = parent_of(manifest)
            if d == base:
                continue
            if any(glob_match(g, d) for g in include) and not any(glob_match(g, d) for g in exclude):
                found.append(d)
        return sorted(found)


# ---------- per ecosystem ----------

def node_projects(f: Facts):
    projects, roots = [], []
    for manifest in f.manifests("package.json"):
        data = f.json(manifest)
        if data is None:
            continue
        d = parent_of(manifest)
        globs = data.get("workspaces")
        if isinstance(globs, dict):
            globs = globs.get("packages")
        pnpm = join(d, "pnpm-workspace.yaml")
        if pnpm in f.fileset:
            globs = (f.yaml(pnpm) or {}).get("packages") or globs
        if globs:
            roots.append({"path": d, "ecosystem": "node", "declared_in": pnpm if pnpm in f.fileset else manifest,
                          "members": f.dirs_matching(d, globs, "package.json"), "globs": globs})
        projects.append(node_project(f, manifest, data))
    return projects, roots


def node_project(f, manifest, data):
    d = parent_of(manifest)
    deps = {}
    for key in ("dependencies", "devDependencies", "peerDependencies"):
        deps.update(data.get(key) or {})
    configs = [k for k in ("eslintConfig", "prettier", "jest", "lint-staged", "biome") if k in data]
    return {
        "path": d, "ecosystem": "node", "manifest": manifest, "name": data.get("name"),
        "private": data.get("private"), "scripts": data.get("scripts") or {},
        "bin": sorted((data.get("bin") or {}).keys()) if isinstance(data.get("bin"), dict) else data.get("bin"),
        "manifest_config_keys": configs,
        "_deps": deps,
        "runtimes": {k: v for k, v in (("engines", data.get("engines")), ("packageManager", data.get("packageManager"))) if v},
    }


def python_projects(f: Facts):
    projects, roots = [], []
    for manifest in f.manifests("pyproject.toml"):
        data = f.toml(manifest)
        if data is None:
            continue
        d = parent_of(manifest)
        tool = data.get("tool") or {}
        uv_ws = (tool.get("uv") or {}).get("workspace")
        if uv_ws:
            globs = list(uv_ws.get("members") or []) + ["!" + g for g in uv_ws.get("exclude") or []]
            roots.append({"path": d, "ecosystem": "python", "declared_in": manifest, "globs": globs,
                          "members": f.dirs_matching(d, globs, "pyproject.toml")})
        project = data.get("project") or {}
        poetry = tool.get("poetry") or {}
        tasks = {}
        for runner in ("poe", "pdm", "hatch", "taskipy"):
            section = tool.get(runner) or {}
            for key in ("tasks", "scripts"):
                if isinstance(section.get(key), dict):
                    tasks.update({k: v if isinstance(v, str) else json.dumps(v) for k, v in section[key].items()})
        deps = [re.split(r"[ <>=!~\[;]", x, 1)[0] for x in project.get("dependencies") or []]
        for group in (data.get("dependency-groups") or {}).values():
            deps += [re.split(r"[ <>=!~\[;]", x, 1)[0] for x in group if isinstance(x, str)]
        projects.append({
            "path": d, "ecosystem": "python", "manifest": manifest,
            "name": project.get("name") or poetry.get("name"),
            "scripts": tasks, "entry_points": sorted((project.get("scripts") or {}).keys()),
            "manifest_config_keys": sorted(k for k in tool if k not in ("uv",)),
            "_deps": {x: "" for x in deps},
            "runtimes": {"requires-python": project["requires-python"]} if project.get("requires-python") else {},
        })
    return projects, roots


def elixir_projects(f: Facts):
    projects, roots = [], []
    for manifest in f.manifests("mix.exs"):
        text = f.read(manifest)
        if text is None:
            continue
        d = parent_of(manifest)
        apps_path = re.search(r'apps_path:\s*"([^"]+)"', text)
        if apps_path:
            roots.append({"path": d, "ecosystem": "elixir", "declared_in": manifest, "globs": [apps_path.group(1) + "/*"],
                          "members": f.dirs_matching(d, [apps_path.group(1) + "/*"], "mix.exs")})
        app = re.search(r"app:\s*:(\w+)", text)
        aliases = {}
        block = re.search(r"defp aliases do\s*\[(.*?)\n\s*\]\s*\n\s*end", text, re.S)
        if block:
            for m in re.finditer(r'^\s*"?([\w.:-]+)"?:\s*(.+?)(?=,?\s*$)', block.group(1), re.M):
                aliases[m.group(1)] = m.group(2).strip().rstrip(",")
        deps = {m.group(1): "" for m in re.finditer(r"\{:(\w+),", text)}
        tasks = []
        for task_file in f.files:
            if under(task_file, d) and "/lib/mix/tasks/" in "/" + task_file and task_file.endswith(".ex"):
                m = re.search(r"defmodule Mix\.Tasks\.([\w.]+)", f.read(task_file) or "")
                if m:
                    tasks.append(".".join(re.sub(r"(?<!^)([A-Z])", r"_\1", x).lower() for x in m.group(1).split(".")))
        elixir = re.search(r'elixir:\s*"([^"]+)"', text)
        projects.append({"path": d, "ecosystem": "elixir", "manifest": manifest, "name": app.group(1) if app else None,
                         "scripts": aliases, "mix_tasks": sorted(tasks), "manifest_config_keys": [], "_deps": deps,
                         "runtimes": {"elixir": elixir.group(1)} if elixir else {}})
    return projects, roots


def gradle_projects(f: Facts):
    projects, roots = [], []
    settings_files = f.manifests("settings.gradle.kts") + f.manifests("settings.gradle")
    claimed = set()
    for settings in settings_files:
        text = f.read(settings)
        if text is None:
            continue
        d = parent_of(settings)
        name = re.search(r'rootProject\.name\s*=\s*"([^"]+)"', text)
        includes = []
        for m in re.finditer(r"\binclude\b\s*\(?([^)\n]+)\)?", text):
            includes += re.findall(r"""["']:?([\w:.-]+)["']""", m.group(1))
        by_path = {join(d, inc.replace(":", "/")): ":" + inc for inc in includes}
        members = sorted(by_path)
        builds = [join(d, b) for b in re.findall(r'includeBuild\(\s*"([^"]+)"', text)]
        roots.append({"path": d, "ecosystem": "gradle", "declared_in": settings, "members": members,
                      "included_builds": builds})
        projects.append(gradle_project(f, d, name.group(1) if name else None, settings))
        claimed.add(d)
        for member in members:
            projects.append(gradle_project(f, member, by_path[member], None))
            claimed.add(member)
    for build in f.manifests("build.gradle.kts") + f.manifests("build.gradle"):
        d = parent_of(build)
        if d not in claimed and not any(r["path"] == d for r in roots):
            projects.append(gradle_project(f, d, None, None))
            claimed.add(d)
    return projects, roots


def gradle_project(f, d, name, settings):
    build = next((join(d, b) for b in ("build.gradle.kts", "build.gradle") if join(d, b) in f.fileset), None)
    text = f.read(build) if build else ""
    text = text or ""
    deps = {m: "" for m in re.findall(r'project\(\s*"(:[\w:.-]+)"', text)}
    for m in re.findall(r"projects\.([\w.]+)", text):
        deps[":" + ":".join(re.sub(r"(?<!^)([A-Z])", r"-\1", part).lower() for part in m.split("."))] = ""
    plugins = sorted(set(re.findall(r'id\(\s*"([^"]+)"', text) + re.findall(r"alias\(libs\.plugins\.([\w.]+)\)", text)))
    runtimes = {}
    for pattern, key in ((r"compileSdk\s*=\s*(\d+)", "android-compileSdk"), (r"targetSdk\s*=\s*(\d+)", "android-targetSdk"),
                         (r"jvmToolchain\((\d+)\)", "jvm"), (r"JavaLanguageVersion\.of\((\d+)\)", "jvm")):
        m = re.search(pattern, text)
        if m:
            runtimes[key] = m.group(1)
    return {"path": d, "ecosystem": "gradle", "manifest": build or settings, "name": name, "scripts": {},
            "plugins": plugins, "manifest_config_keys": [], "_deps": deps, "runtimes": runtimes}


def simple_projects(f: Facts):
    projects, roots = [], []
    for manifest in f.manifests("Cargo.toml"):
        data = f.toml(manifest)
        if data is None:
            continue
        d = parent_of(manifest)
        ws = data.get("workspace")
        if ws:
            globs = list(ws.get("members") or []) + ["!" + g for g in ws.get("exclude") or []]
            roots.append({"path": d, "ecosystem": "rust", "declared_in": manifest, "globs": globs,
                          "members": f.dirs_matching(d, globs, "Cargo.toml")})
        if data.get("package"):
            deps = {k: "" for k, v in (data.get("dependencies") or {}).items() if isinstance(v, dict) and "path" in v}
            projects.append({"path": d, "ecosystem": "rust", "manifest": manifest, "name": data["package"].get("name"),
                             "scripts": {}, "manifest_config_keys": [], "_deps": deps, "runtimes": {}})
    for work in f.manifests("go.work"):
        text = f.read(work) or ""
        d = parent_of(work)
        uses = re.findall(r"^\s*(?:use\s+)?(\./[\w./-]+|\.)\s*$", text, re.M)
        roots.append({"path": d, "ecosystem": "go", "declared_in": work, "members": sorted({join(d, u) for u in uses})})
    for manifest in f.manifests("go.mod"):
        text = f.read(manifest) or ""
        mod = re.search(r"^module\s+(\S+)", text, re.M)
        go = re.search(r"^go\s+(\S+)", text, re.M)
        projects.append({"path": parent_of(manifest), "ecosystem": "go", "manifest": manifest,
                         "name": mod.group(1) if mod else None, "scripts": {}, "manifest_config_keys": [], "_deps": {},
                         "runtimes": {"go": go.group(1)} if go else {}})
    for manifest in f.manifests("Package.swift"):
        text = f.read(manifest) or ""
        name = re.search(r'name:\s*"([^"]+)"', text)
        tools = re.search(r"swift-tools-version:\s*([\d.]+)", text)
        platforms = sorted(set(re.findall(r"\.(macOS|iOS|tvOS|watchOS|visionOS)\(", text)))
        products = re.findall(r'\.(executable|library)\(\s*name:\s*"([^"]+)"', text)
        projects.append({"path": parent_of(manifest), "ecosystem": "swift", "manifest": manifest,
                         "name": name.group(1) if name else None, "scripts": {}, "manifest_config_keys": [],
                         "platforms": platforms, "products": [f"{k} {n}" for k, n in products], "_deps": {},
                         "runtimes": {"swift-tools": tools.group(1)} if tools else {}})
    xcode = sorted({f_.split(".xcodeproj/")[0] + ".xcodeproj" for f_ in f.files if ".xcodeproj/" in f_})
    for proj in xcode:
        projects.append({"path": parent_of(proj), "ecosystem": "swift", "manifest": proj,
                         "name": proj.rsplit("/", 1)[-1].removesuffix(".xcodeproj"), "scripts": {},
                         "manifest_config_keys": [], "_deps": {}, "runtimes": {}})
    return projects, roots


# ---------- repo-wide ----------

def runtimes(f: Facts):
    found = {}
    if ".tool-versions" in f.fileset:
        for line in (f.read(".tool-versions") or "").splitlines():
            parts = line.split("#")[0].split()
            if len(parts) >= 2:
                found[parts[0]] = {"version": parts[1], "source": ".tool-versions"}
    for name in ("mise.toml", ".mise.toml"):
        if name in f.fileset:
            for k, v in ((f.toml(name) or {}).get("tools") or {}).items():
                found[k] = {"version": v if isinstance(v, str) else json.dumps(v), "source": name}
    for name, key in ((".nvmrc", "node"), (".node-version", "node"), (".python-version", "python"),
                      (".xcode-version", "xcode"), (".ruby-version", "ruby"), (".java-version", "java")):
        for path in f.manifests(name):
            found.setdefault(key if path == name else f"{key} ({parent_of(path)})",
                             {"version": (f.read(path) or "").strip(), "source": path})
    return found


def compose(f: Facts):
    out = []
    for path in f.files:
        base = path.rsplit("/", 1)[-1]
        if not re.match(r"^(docker-)?compose(\.[\w-]+)*\.ya?ml$", base):
            continue
        data = f.yaml(path) or {}
        for name, svc in (data.get("services") or {}).items():
            svc = svc or {}
            out.append({"file": path, "service": name, "image": svc.get("image"), "build": bool(svc.get("build")),
                        "ports": [str(p) for p in svc.get("ports") or []], "profiles": svc.get("profiles") or [],
                        "depends_on": sorted(svc["depends_on"]) if isinstance(svc.get("depends_on"), (list, dict)) else []})
    return out


def ci(f: Facts):
    jobs, other = [], []
    for path in sorted(f.files):
        if path.startswith(".github/workflows/") and path.endswith((".yml", ".yaml")):
            data = f.yaml(path)
            if not isinstance(data, dict):
                continue
            on = data.get("on", data.get(True))
            text = f.read(path) or ""
            for job_id, job in (data.get("jobs") or {}).items():
                job = job or {}
                steps = job.get("steps") or []
                body = json.dumps(job)
                jobs.append({
                    "workflow": path, "workflow_name": data.get("name"), "job": job_id, "name": job.get("name") or job_id,
                    "on": on, "if": job.get("if"), "runs_on": job.get("runs-on"),
                    "matrix": (job.get("strategy") or {}).get("matrix"),
                    "needs": job.get("needs"), "uses": job.get("uses"),
                    "services": {k: (v or {}).get("image") if isinstance(v, dict) else v
                                 for k, v in (job.get("services") or {}).items()},
                    "steps": [{"name": s.get("name"), "uses": s.get("uses"), "run": s.get("run"),
                               "working-directory": s.get("working-directory"), "with": s.get("with")}
                              for s in steps if isinstance(s, dict)],
                    "secrets": sorted(set(re.findall(r"secrets\.(\w+)", body))),
                    "vars": sorted(set(re.findall(r"vars\.(\w+)", body))),
                })
        elif path in (".gitlab-ci.yml", "bitbucket-pipelines.yml", "azure-pipelines.yml", ".travis.yml") \
                or path.startswith((".circleci/", ".buildkite/")):
            other.append(path)
    return jobs, other


def git_hooks(f: Facts):
    names = (".pre-commit-config.yaml", "prek.toml", "lefthook.yml", ".lintstagedrc", ".lintstagedrc.json",
             "lint-staged.config.js")
    return sorted(p for p in f.files if p.startswith((".githooks/", ".husky/")) or p.rsplit("/", 1)[-1] in names)


def docs(f: Facts):
    return sorted(p for p in f.files if p.rsplit("/", 1)[-1] in ("AGENTS.md", "CLAUDE.md")
                  or (p.count("/") == 0 and p.endswith(".md"))
                  or re.match(r"^[^/]+/(README|CONTRIBUTING|development)\.md$", p))


def tool_configs(f: Facts, d):
    return sorted(c for c in TOOL_CONFIGS if join(d, c) in f.fileset) + \
        sorted(p.rsplit("/", 1)[-1] for p in f.files if parent_of(p) == d and re.match(r"tsconfig\..+\.json$", p.rsplit("/", 1)[-1]))


def collect(repo: Path):
    f = Facts(repo)
    projects, roots = [], []
    for parser in (node_projects, python_projects, elixir_projects, gradle_projects, simple_projects):
        p, r = parser(f)
        projects += p
        roots += r

    # membership: a project is a workspace member, a workspace root, standalone, or stray
    member_of = {}
    for root in roots:
        for m in root["members"]:
            member_of[(m, root["ecosystem"])] = root["path"]
        for b in root.get("included_builds", []):
            member_of[(b, root["ecosystem"])] = root["path"] + " (included build)"
    root_keys = {(r["path"], r["ecosystem"]) for r in roots}
    kept, strays = [], []
    for p in projects:
        key = (p["path"], p["ecosystem"])
        if key in member_of:
            p["workspace"] = member_of[key]
        elif key in root_keys:
            p["workspace"] = "root"
        else:
            covering = [r for r in roots if r["ecosystem"] == p["ecosystem"] and under(p["path"], r["path"])]
            if covering:
                strays.append({"path": p["path"], "manifest": p["manifest"], "name": p.get("name"),
                               "inside_workspace": covering[0]["path"]})
                continue
            p["workspace"] = None
        kept.append(p)

    for p in kept:
        deps = p.pop("_deps")
        names = {q["name"] for q in kept if q.get("name") and q["ecosystem"] == p["ecosystem"] and q is not p}
        p["workspace_deps"] = sorted(d for d, v in deps.items() if d in names or str(v).startswith("workspace:"))
        p["tool_configs"] = tool_configs(f, p["path"])
        p["code_files"] = sum(1 for x in f.files if under(x, p["path"]) and nearest(kept, x) is p)
    kept.sort(key=lambda p: (p["path"], p["ecosystem"]))

    # unclassified: code files whose nearest project is of another ecosystem, or none
    groups = {}
    for x in f.files:
        ext = "." + x.rsplit(".", 1)[-1] if "." in x.rsplit("/", 1)[-1] else ""
        base = x.rsplit("/", 1)[-1]
        eco = CODE_EXT.get(ext)
        if not eco:
            continue
        owners = [p for p in kept if under(x, p["path"])]
        if any(p["ecosystem"] == eco or (eco == "node" and p["ecosystem"] == "node") for p in owners):
            continue
        if eco == "gradle" and any(p["ecosystem"] == "gradle" for p in owners):
            continue
        key = "/".join(x.split("/")[:2]) if x.count("/") >= 2 else parent_of(x)
        groups.setdefault(key, {}).setdefault(eco, 0)
        groups[key][eco] += 1
    unclassified = [{"path": k, "files_by_kind": v} for k, v in sorted(groups.items())]

    jobs, other_ci = ci(f)
    facts = {
        "repo": repo.name,
        "files": len(f.files),
        "workspaces": roots,
        "projects": kept,
        "stray_manifests": strays,
        "runtimes": runtimes(f),
        "lockfiles": [{"file": p, "manager": m} for p in f.files for k, m in LOCKFILES.items() if p == k or p.endswith("/" + k)],
        "dockerfiles": sorted(p for p in f.files if p.rsplit("/", 1)[-1].startswith("Dockerfile")),
        "compose_services": compose(f),
        "ci_jobs": jobs,
        "other_ci": other_ci,
        "git_hooks": git_hooks(f),
        "docs": docs(f),
        "root_tool_configs": tool_configs(f, "."),
        "unclassified": unclassified,
        "unreadable": f.unreadable,
    }
    facts["hash"] = hashlib.sha256(json.dumps(facts, sort_keys=True, default=str).encode()).hexdigest()[:16]
    return facts


def nearest(projects, path):
    owners = [p for p in projects if under(path, p["path"])]
    return max(owners, key=lambda p: len(p["path"]) if p["path"] != "." else 0, default=None)


if __name__ == "__main__":
    repo = Path(sys.argv[1]).resolve()
    out = json.dumps(collect(repo), indent=1, default=str)
    if len(sys.argv) > 2:
        Path(sys.argv[2]).write_text(out + "\n")
    else:
        print(out)
