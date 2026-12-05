# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml"]
# ///
"""Score a v5 manifest against the gold manifest of the same repo.

uv run tools/score.py <gold.yml> <candidate.yml> [--json]

Areas, each scored as matched / gold total, with misses and extras listed:
- products: by (path, kind); details adds platform or roles;
- services: by name, or by the compose service the source cites; stages adds the stages;
- commands: (box, command, dir) of every check, generated step and runner;
- scope: for commands in both, the same files / test_files globs;
- runtimes and install;
- ci: jobs by name, with their boxes.
"""

import json
import re
import sys

import yaml

BOXES = ("format", "lint", "types", "generated", "tests")


def norm_cmd(cmd):
    return re.sub(r"\s+", " ", (cmd or "").strip())


def norm_dir(d):
    d = (d or ".").strip().rstrip("/")
    return "." if d in ("", "./") else d


def entry_command(box, entry):
    return entry.get("run") if box in ("tests", "generated") else entry.get("check") or entry.get("fix")


def score_area(gold_keys, cand_keys):
    matched = gold_keys & cand_keys
    return {
        "matched": len(matched),
        "gold": len(gold_keys),
        "missed": sorted(map(str, gold_keys - cand_keys)),
        "extra": sorted(map(str, cand_keys - gold_keys)),
    }


def products(manifest, detailed):
    # Products can share a path and kind (two apps in one Swift package): count them, don't merge them.
    keys = set()
    for p in manifest.get("products") or []:
        key = (norm_dir(p.get("path")), p.get("kind"))
        if detailed:
            key += (p.get("platform") or ",".join(sorted(p.get("roles") or [])),)
        occurrence = 1
        while key + (occurrence,) in keys:
            occurrence += 1
        keys.add(key + (occurrence,))
    return keys


def compose_key(source):
    match = re.search(r"services\.([\w-]+)", source or "")
    return match.group(1) if match else None


def services(manifest, detailed):
    keys = set()
    for s in manifest.get("services") or []:
        name = compose_key(s.get("source")) or s.get("name")
        stages = ",".join(sorted({r.get("stage") for r in s.get("required_by") or []}))
        keys.add((name, stages) if detailed else name)
    return keys


def commands(manifest):
    toolchain = manifest.get("toolchain") or {}
    result = {}
    for box in BOXES:
        for entry in toolchain.get(box) or []:
            key = (box, norm_cmd(entry_command(box, entry)), norm_dir(entry.get("dir")))
            result[key] = tuple(sorted(entry.get("test_files") or entry.get("files") or entry.get("paths") or []))
    return result


def runtimes_and_install(manifest):
    toolchain = manifest.get("toolchain") or {}
    keys = {("runtime", k, str(v)) for k, v in (toolchain.get("runtimes") or {}).items()}
    keys |= {("install", norm_cmd(step.get("run"))) for step in toolchain.get("install") or []}
    return keys


def ci(manifest):
    return {(job.get("name"), ",".join(sorted(job.get("boxes") or []))) for job in manifest.get("ci") or []}


def main(argv):
    as_json = "--json" in argv
    args = [a for a in argv if a != "--json"]
    gold = yaml.safe_load(open(args[0]))
    cand = yaml.safe_load(open(args[1]))
    gold_cmds, cand_cmds = commands(gold), commands(cand)
    shared = gold_cmds.keys() & cand_cmds.keys()

    report = {
        "products": score_area(products(gold, False), products(cand, False)),
        "products (details)": score_area(products(gold, True), products(cand, True)),
        "services": score_area(services(gold, False), services(cand, False)),
        "services (stages)": score_area(services(gold, True), services(cand, True)),
        "commands": score_area(set(gold_cmds), set(cand_cmds)),
        "scope": score_area({(k, gold_cmds[k]) for k in shared}, {(k, cand_cmds[k]) for k in shared}),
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
