# Report: full-stack-fastapi-template

## Projects (4)
- backend (backend): uv/Python 3.14; ruff format+check, mypy, ty, pytest+coverage (needs postgres 18 and mailpit)
- frontend (frontend): bun; biome check, tsc (build tsconfig), generated API client; Playwright to unmapped
- emails (packages/react-email): biome only; renders backend/app/email-templates
- repo (.): zizmor on workflows, ruff format on markdown

## Unsure
- Repo has no standalone format command for TS: `biome check` does format+lint+imports, so it sits in lint only; format box empty for frontend/emails.
- tsc: only run in the Docker build and deploy.yml, never as a PR check; kept as types (slow).
- Test run uses `coverage run -m pytest {files}` (test.sh uses `tests/`); scripts ignore args, so I replaced the hard-coded target.
- `app.start` is my combination (`up -d --wait backend mailpit`) from two CI jobs and compose.override; Playwright in CI runs inside compose.
- `generated.paths` and `when` written root-relative; schema does not say which base `paths` uses.
- uv version not pinned (CI "latest-known", Dockerfile 0.9.26); omitted from runtimes.
- Did not add `prek install` (git hooks) to prepare: it would make agent commits run auto-fix hooks.

## CI that looks mistaken
- pre-commit hook `local-biome-check` runs `npm run lint` while the repo uses bun, and with `--write --unsafe`: CI auto-commits unsafe fixes. Only `^frontend/` triggers it; packages/react-email is never linted by CI.
- generate-client.sh ends with `bun run lint` (write+unsafe on all frontend), so the "generated" step also rewrites non-generated files.
- pre-commit job continues on error then pushes fix commits, and also fails the job afterwards.
- Playwright `alls-green` allows skip only for test-playwright; merge-reports needs no failure gating.

## CI not covered by the manifest
- typos, generic pre-commit-hooks (toml/yaml/eof/whitespace/large files): prek-only.
- Coverage floor 90%, Playwright, docker compose smoke test (see unmapped).
- Workflows for deploy, release, issue management.

## Anything the schema has no place for
- Single CI job (pre-commit/prek) that runs hooks across several boxes and projects: ci_check allows one box.
- Tool installed only via a hook framework (typos via prek): no way to say "run through prek".
- Generated step with side effects on non-generated files (client script also runs lint --write).
- Matrix/sharded CI checks (test-playwright 1..4/4) and their names.
- Docker compose services as the way tests get postgres/mailpit: `needs` names services but not how they start.
- `paths` base for `generated` is unspecified.
