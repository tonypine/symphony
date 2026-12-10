# mayor-profile: scan report

Status: `empty`. The repository holds three files and one commit: `README.md`, `AGENTS.md`,
`WORKFLOW.md`. No lockfile, package manifest, runtime pin, task runner, git hooks, tool config,
CI workflow, compose file or source code.

## Projects

None. AGENTS.md "Stack": not chosen yet; the scaffolding ticket picks it and records it in
`docs/decisions/0001-stack.md`.

## Unsure / CI that looks mistaken

- Nothing unsure. No `.github/workflows/`, so no CI to judge.
- AGENTS.md "Validation" says none yet; WORKFLOW.md says the scaffolding ticket adds the
  commands and a CI workflow. Symphony should rescan when that lands.

## CI not covered

None: there is no CI.

## Anything the schema has no place for

- The pending-scaffold fact: AGENTS.md and WORKFLOW.md name what will define the manifest
  (`docs/decisions/0001-stack.md`, AGENTS.md "Validation", `.github/workflows/`). `status: empty`
  has no field for these rescan triggers.
- AGENTS.md rules (never commit tokens, keys, `.env` files or personal data; synthetic test data)
  are policy, not checks; no box or field holds them.
