"""Check a repo manifest: it must be YAML and match the manifest schema of its version at the repository
root: priv/manifest.schema.json for v7, priv/manifest.v6.schema.json or priv/manifest.v5.schema.json for
an older manifest (which Symphony upgrades to v7 in memory when it reads it). The map's own rules
(references, ids, ownership) are Symphony's: run `manifest_check` for them.
Usage: uv run --with pyyaml --with jsonschema python validate.py <manifest.yml>"""
import json, os, sys
import jsonschema, yaml
PRIV = os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "priv")
SCHEMAS = {5: "manifest.v5.schema.json", 6: "manifest.v6.schema.json", 7: "manifest.schema.json"}
try:
    doc = yaml.safe_load(open(sys.argv[1]))
except yaml.YAMLError as error:
    print(f"Not valid YAML: {error}"); sys.exit(1)
version = doc.get("version") if isinstance(doc, dict) else None
schema = json.load(open(os.path.join(PRIV, SCHEMAS.get(version, SCHEMAS[7]))))
errors = sorted(jsonschema.Draft202012Validator(schema).iter_errors(doc), key=lambda e: list(e.path))
for error in errors:
    print("/".join(map(str, error.path)) or "(root)", "->", error.message)
print("valid" if not errors else f"{len(errors)} errors"); sys.exit(1 if errors else 0)
