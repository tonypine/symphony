# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml", "jsonschema"]
# ///
"""Run the validator layers in order and print the findings the scan session gets.

Usage: uv run tools/check.py <repo> <manifest.yml> <facts.json> [--probe <workdir> [--reuse] [--only PATH]]

Layers: schema, cross-check, probe. A layer runs only when the one before passed. Exit 0 when
every layer that ran is clean.
"""
import json, subprocess, sys
from pathlib import Path

HERE = Path(__file__).parent


def layer(args):
    r = subprocess.run(["uv", "run", "-q", *args], capture_output=True, text=True)
    return r.returncode, (r.stdout + r.stderr).strip()


def main():
    repo, manifest, facts = sys.argv[1:4]
    steps = [("schema", [str(HERE.parent / "validate.py"), manifest]),
             ("crosscheck", [str(HERE / "crosscheck.py"), repo, manifest, facts])]
    if "--probe" in sys.argv:
        i = sys.argv.index("--probe")
        extra = [a for a in sys.argv[i + 2:] if a in ("--reuse", "--full")]
        if "--only" in sys.argv:
            extra += ["--only", sys.argv[sys.argv.index("--only") + 1]]
        steps.append(("probe", [str(HERE / "probe.py"), repo, manifest, facts, sys.argv[i + 1], *extra]))
    for name, args in steps:
        code, out = layer(args)
        print(f"## {name}\n{out}\n")
        if code != 0:
            print(f"Fix the {name} findings above, then run this check again.")
            sys.exit(1)
    print("All layers clean.")


if __name__ == "__main__":
    main()
