"""Check a repo manifest: it must be YAML and match priv/manifest.schema.json at the repository root.
Usage: uv run --with pyyaml --with jsonschema python validate.py <manifest.yml>"""
import json, os, sys
import jsonschema, yaml
schema = json.load(open(os.path.join(os.path.dirname(os.path.abspath(__file__)), "..", "..", "..", "priv", "manifest.schema.json")))
try:
    doc = yaml.safe_load(open(sys.argv[1]))
except yaml.YAMLError as error:
    print(f"Not valid YAML: {error}"); sys.exit(1)
errors = sorted(jsonschema.Draft202012Validator(schema).iter_errors(doc), key=lambda e: list(e.path))
for error in errors:
    print("/".join(map(str, error.path)) or "(root)", "->", error.message)
print("valid" if not errors else f"{len(errors)} errors"); sys.exit(1 if errors else 0)
