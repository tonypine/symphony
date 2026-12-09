# Manifest report: full-stack-fastapi-template

## Projects
- `root` (`.`): uv workspace root and prek hooks: ruff on root scripts, typos, check-toml/yaml, large files, zizmor.
- `backend` (`backend`): FastAPI app, uv member `app`: ruff format/check, mypy + ty (slow), pytest against Postgres.
- `frontend` (`frontend`): React/Vite, bun workspace: biome format + biome check, `tsc -p tsconfig.build.json` (slow). No unit tests; Playwright only.
- `emails` (`packages/react-email`): React Email templates: biome only (extends frontend/biome.json).

## Unsure
- Biome split: the repo's one script is `biome check --write --unsafe ./`. I split it into `biome format` and `biome check --formatter-enabled=false`, and dropped `--unsafe` from fix. CI applies the unsafe fixes and auto-commits them, so the result can differ from CI.
- `--reporter=json` (biome) and `--output-format json` (ruff) are my additions so the output can be parsed. The repo doesn't use them.
- The pytest `--junitxml=.cache/pytest-junit.xml` path is my choice. `.cache` is gitignored in backend.
- prek with `--files` and a single hook id is assumed to work like pre-commit. The hooks clone from github.com, so `network` lists it.
- uv version: CI uses `latest-known`. 0.9.26 comes from the backend Dockerfile pin.
- The `wider` trigger list for pytest is my judgment of shared code (conftest, core, models, deps). The repo doesn't define it.
- ruff format on markdown (pre-commit `types_or: markdown`) is left out: I couldn't confirm it works without preview.
- The emails package has a tsconfig but nothing runs tsc on it, so it has no types box.

## CI not covered by the manifest
- Playwright e2e (4 shards in compose) and the docker-compose smoke test: both need the app running, so they belong to QA.
- Backend coverage `--fail-under=90` (whole suite) and the smokeshow `coverage` status.
- end-of-file-fixer / trailing-whitespace: fix-only hooks with no check mode.
- generate-frontend-sdk: regenerates `frontend/src/client` when backend code changes.
- add-release-date.
- The frontend type check runs in CI only inside the Docker build (test-docker-compose, playwright). No PR check runs tsc on its own.
- The pre-commit hook lints only `frontend/` (root `lint` script filters to frontend), so CI never lints `packages/react-email`.

## Schema gaps
- Test preconditions: backend tests need Postgres migrated and seeded (`alembic upgrade head` + `app/initial_data.py` via `scripts/prestart.sh`) at the `.env` DATABASE_URL (localhost:5432, db `app`). `needs` names only the service, and there is no place for a per-run setup step.
- Fix-only checks (formatters with no check mode) have no place.
- Generated-code freshness ("client matches the backend OpenAPI") has no box.
- A suite-wide coverage threshold has no field (`coverage` covers only per-change gaps).
- One CI check covering several boxes and projects (`pre-commit`) has to be repeated as several `ci` entries. The schema allows that, but it's an implicit convention.
- CI auto-commits fixes (pre-commit job pushes "Auto format" commits). Nothing records that CI rewrites the branch.
- App: `seed` comes after `start` in the schema, but CI migrates before `up`. Both work here because compose `run` starts the db.
