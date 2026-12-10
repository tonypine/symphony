"""Shared helpers for the repo-manifest tools."""
import json, re, subprocess
from pathlib import Path

SKIP_DIRS = {"node_modules", ".git", "build", "dist", "_build", "deps", ".venv", "venv", "vendor",
             "Pods", ".gradle", "DerivedData", "target", ".next", "coverage", ".turbo", ".build"}

ECOSYSTEM_BY_MANIFEST = {
    "package.json": "node", "pyproject.toml": "python", "mix.exs": "elixir",
    "settings.gradle.kts": "gradle", "settings.gradle": "gradle", "build.gradle.kts": "gradle",
    "build.gradle": "gradle", "Cargo.toml": "rust", "go.mod": "go", "Package.swift": "swift",
}

EXTENSIONS = {
    "node": {".js", ".jsx", ".ts", ".tsx", ".mjs", ".cjs", ".mts", ".cts", ".vue", ".svelte", ".astro"},
    "python": {".py", ".pyi"},
    "elixir": {".ex", ".exs", ".heex", ".eex"},
    "gradle": {".kt", ".kts", ".java", ".groovy"},
    "swift": {".swift", ".m", ".mm", ".h"},
    "rust": {".rs"},
    "go": {".go"},
    "shell": {".sh", ".bash", ".zsh"},
}
CODE_EXT = {ext: eco for eco, exts in EXTENSIONS.items() for ext in exts}


def git_files(repo: Path) -> list[str]:
    out = subprocess.run(["git", "-C", str(repo), "ls-files", "-z"], capture_output=True, check=True).stdout
    files = [f for f in out.decode().split("\0") if f]
    return [f for f in files if not any(part in SKIP_DIRS for part in f.split("/")[:-1])]


def glob_to_regex(glob: str) -> re.Pattern:
    glob = glob.strip().removeprefix("./").rstrip("/")
    out, i = "", 0
    while i < len(glob):
        if glob.startswith("**/", i):
            out += "(?:.*/)?"; i += 3
        elif glob.startswith("**", i):
            out += ".*"; i += 2
        elif glob[i] == "*":
            out += "[^/]*"; i += 1
        elif glob[i] == "?":
            out += "[^/]"; i += 1
        elif glob[i] == "{":
            j = glob.index("}", i)
            out += "(?:" + "|".join(re.escape(x) for x in glob[i + 1:j].split(",")) + ")"; i = j + 1
        else:
            out += re.escape(glob[i]); i += 1
    return re.compile("^" + out + "$")


def glob_match(glob: str, path: str) -> bool:
    return bool(glob_to_regex(glob).match(path))


def parent_of(path: str) -> str:
    return path.rsplit("/", 1)[0] if "/" in path else "."


def join(base: str, rel: str) -> str:
    rel = rel.removeprefix("./").rstrip("/")
    if base in (".", ""):
        return rel or "."
    return f"{base}/{rel}" if rel not in ("", ".") else base


def under(path: str, root: str) -> bool:
    return root == "." or path == root or path.startswith(root + "/")


def load_json(path: Path):
    return json.loads(path.read_text())
