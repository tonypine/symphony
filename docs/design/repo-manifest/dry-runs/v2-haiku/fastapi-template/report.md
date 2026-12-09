# Repo manifest report: full-stack-fastapi-template

Validates against manifest.schema.json (0 errors). Read-only; nothing run in the repo.

## Projects (4)
- root (.): zizmor over workflows; add-release-date fixer on release-notes.md.
- backend: ruff format and check, mypy, ty, pytest with coverage (needs postgres 18, mailpit).
- frontend: biome, tsc on tsconfig.build.json, client generation into src/client.
- emails (packages/react-email): biome.

## Unsure or looks mistaken
- pre-commit's biome hook and every lint script run `biome check --write --unsafe`, so CI applies unsafe fixes and pushes them. The box drops --unsafe.
- test-backend's 90% gate is total coverage (`coverage report --fail-under=90`), not changed lines. It sits in the run string; coverage is false.
- backend/scripts/lint.sh checks only app/; pre-commit ruff checks all Python, tests included. The box follows {files}, so tests are linted too.
- packages/react-email has a tsconfig no script runs, and pre-commit's biome hook matches only frontend/. Its emails are linted by nothing in CI.
- Biome formats as well as lints, so it sits in lint only; frontend has no format box.
- openapi.json is gitignored, so the generated paths list only frontend/src/client/**.
- Dockerfiles use bun:1 (floating) where CI pins 1.3.12. No Node version is pinned anywhere; Vite 8 needs one. Not recorded.
- biome and tsc run as `bunx` because a dir-project command has no node_modules/.bin on PATH. An assumption about Symphony's runner.
- tests.tool "pytest" is wrapped by `coverage run`; whether Symphony's reader copes is unknown.
- Actions create-migration, migrate, export-email-templates and test-in-docker come from README and scripts, not CI. Unverified.

## CI not covered by the manifest
- Not PR checks, not placed: deploy.yml, deploy-docker-compose.yml, prepare-release.yml, create-draft-release.yml, bump-pre-commit-hooks.yml, issue-manager.yml, add-to-project.yml.
- Placed as app box (QA), listed in unmapped: frontend Playwright suite; test-docker-compose smoke test.
- Listed in unmapped: typos and pre-commit-hooks file checks (prek-installed, no repo command).

## Anything the schema has no place for
- pre-commit is one PR check spanning format, lint, types and generated; ci.box takes one value (set to lint).
- Trigger text: smokeshow is `workflow_run` and playwright is paths-gated through dorny; the trigger field is free text and the schema describes only always, label and paths.
- No field for a total coverage threshold; coverage describes changed lines only.
- network lists hosts without a source each; docker.io covers Docker Hub images (postgres, mailpit, adminer, traefik) that have no host in their names.
- Playwright sharding (shards 1-4) collapses into one ci entry; no field for a matrix.
- No field for an unsafe-fix policy or for a fix that CI pushes back to the branch (pushes_commits covers only the latter).
