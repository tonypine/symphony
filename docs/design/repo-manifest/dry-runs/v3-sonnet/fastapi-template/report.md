# Report: full-stack-fastapi-template

## Projects
- app (backend): Python backend, FastAPI + SQLModel; ruff, mypy, ty, pytest.
- frontend (frontend): React/Vite web app; biome, tsc, generated API client; Playwright goes to unmapped.
- emails (packages/react-email): React Email templates exported to backend HTML; biome only (tooling).
- fastapi-full-stack-template (root): zizmor on workflows; tooling.

## Unsure
- Backend pytest: CI runs `coverage run -m pytest tests/` (scripts/test.sh), I wrote `uv run pytest {files}` with FASTAPI_ENV=development. Coverage is not run, so `coverage` is unset.
- ruff in pre-commit also formats markdown; I limited format `files` to `**/*.py`.
- Frontend `bun run lint` is `biome check --write --unsafe`; I dropped `--unsafe` and wrote a check form. Biome check covers format and lint, so no separate format box.
- `bunx tsc -p tsconfig.build.json` comes from the build script; CI only runs it inside the Docker build, not as its own check.
- Backend mypy/ty run `app` (lint.sh) from backend; pre-commit runs `backend/app` from the root. Same scope.
- Frontend `ignore` and root `ignore` follow biome.json excludes (client, routeTree.gen.ts, components/ui). `app/alembic/**` ignored per ruff/mypy excludes.
- emails: no type check mapped (tsconfig exists, no command anywhere runs it).
- postgres/traefik `live` stage taken from compose.deploy.yml; mailpit not in deploy file.

## Looks mistaken in CI
- backend/scripts/tests-start.sh passes "$@" to test.sh where it becomes the coverage html title, not pytest args, yet backend/README says args go to pytest.
- pre-commit job commits fixes itself (`pushes_commits: true`) and `uv run prek run` uses continue-on-error, failing in a later step.
- Playwright `merge-playwright-reports` and alls-green allow skip of test-playwright, so the check can pass without tests when paths do not match.
- `.env` is tracked with real-looking local default secrets; no secrets listed because tests need none.

## CI not covered by the manifest
- Playwright e2e (needs app), coverage `--fail-under=90`, smokeshow status, prek hygiene hooks (typos, check-yaml/toml, end-of-file-fixer, trailing-whitespace, large files), add-release-date, compose smoke test curl. All in `unmapped`.
- Release, deploy, issue-manager, project, conflict, guard-dependencies workflows: `none`.

## Anything the schema has no place for
- A repository-wide coverage threshold (`--fail-under=90`), not tied to a changed-files run.
- Hooks that run only through a hook runner (prek) with no standalone command, such as typos.
- A check that runs a hook runner over the whole diff and commits fixes (pre-commit job) as one entry with mixed boxes.
- Service `required_by` projects name only; no way to say which service port the tests reach (postgres 5432 comes from the override file).
