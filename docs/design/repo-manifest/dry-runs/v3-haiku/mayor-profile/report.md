# mayor-profile: manifest report (v3, haiku dry run)

## Projects

None. Status `empty`.

## Basis

- Tracked files: `AGENTS.md`, `README.md`, `WORKFLOW.md` (`git ls-files`). No code, lockfile, task runner, tool config, or `.github/workflows/`.
- `AGENTS.md` "## Stack": "Not chosen yet." "## Validation": "None yet: there is nothing to build."
- Nothing was run. Validator: `valid`.

## Unsure / CI

- `WORKFLOW.md` is a Symphony workflow prompt, not a repository CI file. Its prompt says a scaffold ticket adds validation commands to `AGENTS.md` and a workflow under `.github/workflows/`. Neither exists yet.
- No CI checks exist, so nothing is in `ci`, `unmapped` or `services`.

## CI runs the manifest does not cover

None. No CI in the repository.

## Anything the schema has no place for

- Why the repo is empty: no field; I used YAML comments in the manifest.
- The stack choice pending, and the rule that the scaffold ticket records it in `docs/decisions/0001-stack.md`: no field.
- Symphony's `WORKFLOW.md` prompt (Liquid template): not a repo fact the schema describes.
- Rule that the scaffold ticket must fill `AGENTS.md` Validation and add CI: no field for "planned validation".
