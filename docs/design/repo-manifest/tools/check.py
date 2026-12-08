# /// script
# requires-python = ">=3.11"
# dependencies = ["pyyaml", "jsonschema"]
# ///
"""Run the validator layers in order and print the findings the scan session gets.

Usage: uv run tools/check.py <repo> <manifest.yml> <facts.json> [--probe <workdir> [--reuse] [--only PATH]]

Layers: schema, cross-check, probe. A layer runs only when the one before passed. Exit 0 when
every layer that ran is clean. Warnings follow the layers and never fail the check: a web product's
declared `ui.target.test_id_attribute` that appears nowhere in the product's source.
"""
import os, subprocess, sys
from pathlib import Path

import yaml

HERE = Path(__file__).parent
SKIPPED_DIRS = {".git", "node_modules", "dist", "build", ".next", "coverage", "vendor"}
SOURCE_SUFFIXES = (".ts", ".tsx", ".js", ".jsx", ".mjs", ".cjs", ".vue", ".svelte", ".html", ".astro", ".erb", ".heex", ".eex")


def layer(args):
    r = subprocess.run(["uv", "run", "-q", *args], capture_output=True, text=True)
    return r.returncode, (r.stdout + r.stderr).strip()


def used_in(folder, attribute):
    """Whether `attribute` appears in any source file under `folder`."""
    for root, dirs, files in os.walk(folder):
        dirs[:] = [d for d in dirs if d not in SKIPPED_DIRS]
        for name in files:
            if name.endswith(SOURCE_SUFFIXES):
                try:
                    if attribute in (Path(root) / name).read_text(errors="ignore"):
                        return True
                except OSError:
                    continue
    return False


def warnings(repo, manifest):
    """The warnings of a valid manifest: each declared test id attribute its product's source never uses."""
    found = []
    for n, product in enumerate((yaml.safe_load(open(manifest)) or {}).get("products") or []):
        attribute = ((product.get("ui") or {}).get("target") or {}).get("test_id_attribute")
        if attribute and not used_in(Path(repo) / product.get("path", "."), attribute):
            found.append(f"products[{n}].ui.target.test_id_attribute: {attribute} appears nowhere in {product.get('name')}'s "
                         f"source under {product.get('path', '.')}/; name the attribute its markup uses, or leave it out for data-testid")
    return found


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
    found = warnings(repo, manifest)
    if found:
        print("## warnings\n" + "\n".join(found) + "\n")
    print("All layers clean.")


if __name__ == "__main__":
    main()
