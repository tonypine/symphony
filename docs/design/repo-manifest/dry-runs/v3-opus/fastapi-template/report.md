# full-stack-fastapi-template: scan report

## Projects
- `fastapi-full-stack-template` (`.`): tooling; repo-wide prek hooks (typos, eof/whitespace, check-yaml/toml, large files), ruff on scripts/ and hooks/, zizmor, release-date stamp.
- `app` (`backend`): FastAPI backend, roles api, port 8000, backend/Dockerfile (also serves the built frontend); ruff, mypy, ty, pytest with Postgres + Mailpit.
- `frontend` (`frontend`): React/Vite web frontend, built into backend/app/frontend; Biome, tsc, generated OpenAPI client; Playwright is QA.
- `emails` (`packages/react-email`): React Email templates exported to backend/app/email-templates; Biome only. Kind `tooling` is a guess (could be `library`).

## Unsure
- mypy and ty run from the root (`uv run mypy backend/app`, as the pre-commit hook does). mypy reads config from the cwd upward, so backend/pyproject.toml `[tool.mypy] strict = true` probably does not apply in CI; ty likely misses `[tool.ty.terminal] error-on-warning` too. backend/scripts/lint.sh runs them from backend/ with the config. Kept CI's form.
- `ruff format` hook includes markdown (`types_or: [python, markdown]`); copied as is, unsure ruff formats .md.
- Repo-wide hooks use `prek run <id> --all-files` (slow) because `{files}` only carries the root project's files.
- `add_latest_release_date.py` stamps today's date: output depends on the day it runs.
- `uv run prek install -f` in prepare installs a commit hook that runs generate-client and `biome --write --unsafe` on every agent commit.
- Mailpit and adminer images have no tag; versions left out. Node is not pinned, but the biome hook calls `npm run lint` (works on GitHub runners because node is preinstalled); the manifest calls `bunx biome` directly.

## CI that looks mistaken
- test-docker-compose: `curl http://localhost:8000` and the health-check curl have no `-f`, so an HTTP 4xx/5xx passes. Only a refused connection fails.
- tests-start.sh/test.sh: the args (`"Coverage for <sha>"`, or `-x` per backend/README) become the coverage HTML title. They never reach pytest, contrary to the README.
- pre-commit: `biome check --write --unsafe` and `ruff --fix` run in CI, and the bot commits unsafe Biome fixes to the branch.
- guard-dependencies watches only root `pyproject.toml` and `uv.lock`, not `backend/pyproject.toml`, where the backend's dependencies live.
- `emails` lint is never run: the biome hook only matches `^frontend/`.

## CI not covered by the manifest
- Playwright e2e (4 shards) and the compose smoke curls: QA (unmapped).
- `coverage report --fail-under=90` on the whole suite, and the Smokeshow `coverage` status: unmapped.
- frontend tsc runs in CI only inside the Docker image build (`bun run build`).

## Schema has no place for
- A check that applies to every project's changed files (repo-wide pre-commit hooks): `{files}` is per project, so these run `--all-files` from the root project with `when: ["**"]`.
- A whole-suite coverage threshold (`--fail-under=90`), as opposed to changed-code coverage.
- A CI check posted as a commit status by a `workflow_run` workflow (Smokeshow `coverage`), as opposed to a job on the PR.
