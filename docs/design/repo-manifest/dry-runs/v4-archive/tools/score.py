# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml"]
# ///
"""Score a manifest against the gold manifest of the same repo.

uv run tools/score.py <gold.yml> <candidate.yml> <facts.json> [--json]

Areas, each scored as matched / gold total, with misses and extras listed:
- projects: listed projects, by path;
- products: per (project path, kind); roles and platform must match too;
- services: by name, or by the compose service the source cites; stages must match;
- commands (known): every (box, command) the manifest lists, wherever;
- commands (per project): the effective commands of every facts project (inheritance applied);
- runtimes and install;
- ci: jobs by name; boxes must match.
"""

import json
import re
import sys

import yaml

BOXES = ("format", "lint", "types", "tests", "generated")


def norm_path(path):
    path = (path or ".").strip().rstrip("/")
    return "." if path in ("", "./") else path.removeprefix("./")


def norm_cmd(cmd):
    return re.sub(r"\s+", " ", (cmd or "").strip())


def entry_command(box, entry):
    if box in ("tests", "generated"):
        return entry.get("run")
    return entry.get("check")


def ancestors(path):
    if path == ".":
        return ["."]
    parts = path.split("/")
    return ["/".join(parts[:i]) for i in range(len(parts), 0, -1)] + ["."]


def effective_commands(manifest, facts_paths):
    listed = {norm_path(p.get("path")): p for p in manifest.get("projects") or []}
    result = set()
    for path in facts_paths:
        for box in BOXES:
            for ancestor in ancestors(path):
                project = listed.get(ancestor)
                if project is not None and box in project:
                    for entry in project[box] or []:
                        result.add((path, box, norm_cmd(entry_command(box, entry))))
                    break
    return result


def known_commands(manifest):
    result = set()
    for project in manifest.get("projects") or []:
        for box in BOXES:
            for entry in project.get(box) or []:
                result.add((box, norm_cmd(entry_command(box, entry))))
    return result


def compose_key(source):
    match = re.search(r"services\.([\w-]+)", source or "")
    return match.group(1) if match else None


def stages(service):
    return sorted({r.get("stage") for r in service.get("required_by") or []})


def score_area(gold_keys, cand_keys):
    matched = gold_keys & cand_keys
    return {
        "matched": len(matched),
        "gold": len(gold_keys),
        "missed": sorted(map(str, gold_keys - cand_keys)),
        "extra": sorted(map(str, cand_keys - gold_keys)),
    }


def products(manifest):
    keys = set()
    for project in manifest.get("projects") or []:
        for product in project.get("produces") or []:
            detail = product.get("platform") or ",".join(sorted(product.get("roles") or []))
            keys.add((norm_path(project.get("path")), product.get("kind"), detail))
    return keys


def services(manifest):
    keys = set()
    for service in manifest.get("services") or []:
        name = compose_key(service.get("source")) or service.get("name")
        keys.add((name, ",".join(stages(service))))
    return keys


def services_by_name(manifest):
    return {(compose_key(s.get("source")) or s.get("name")) for s in manifest.get("services") or []}


def runtimes_and_install(manifest):
    workspace = (manifest.get("environments") or {}).get("workspace") or {}
    keys = {("runtime", k, str(v)) for k, v in (workspace.get("runtimes") or {}).items()}
    keys |= {("install", norm_cmd(step.get("run"))) for step in workspace.get("install") or []}
    return keys


def ci(manifest):
    return {(job.get("name"), ",".join(sorted(job.get("boxes") or []))) for job in manifest.get("ci") or []}


def main(argv):
    as_json = "--json" in argv
    args = [a for a in argv if a != "--json"]
    gold = yaml.safe_load(open(args[0]))
    cand = yaml.safe_load(open(args[1]))
    facts = json.load(open(args[2]))
    facts_paths = sorted({norm_path(p["path"]) for p in facts.get("projects", [])} | {"."})

    report = {
        "projects": score_area(
            {norm_path(p.get("path")) for p in gold.get("projects") or []},
            {norm_path(p.get("path")) for p in cand.get("projects") or []},
        ),
        "products": score_area(products(gold), products(cand)),
        "services (found)": score_area(services_by_name(gold), services_by_name(cand)),
        "services (stages)": score_area(services(gold), services(cand)),
        "commands (known)": score_area(known_commands(gold), known_commands(cand)),
        "commands (per project)": score_area(
            effective_commands(gold, facts_paths), effective_commands(cand, facts_paths)
        ),
        "runtimes and install": score_area(runtimes_and_install(gold), runtimes_and_install(cand)),
        "ci": score_area(ci(gold), ci(cand)),
    }

    if as_json:
        print(json.dumps(report, indent=2))
        return
    for area, result in report.items():
        print(f"{area}: {result['matched']}/{result['gold']}, {len(result['extra'])} extra")
        for key in result["missed"]:
            print(f"  missed {key}")
        for key in result["extra"]:
            print(f"  extra  {key}")


if __name__ == "__main__":
    main(sys.argv[1:])
