# Repo map report: full-stack-fastapi-template (v3, haiku dry run)

## Projects (4)
- fastapi-full-stack-template (root, path ".") - ruff format/lint on root scripts/hooks, zizmor on workflows
- app (backend, FastAPI api, pytest, mypy, ty, ruff)
- frontend (React/Vite web, biome, tsc, generated SDK)
- emails (packages/react-email, biome lint, exports templates into backend)

## Unsure / looks mistaken in CI
- Frontend lint is `biome check --write --unsafe`. Pre-commit runs it and the pre-commit job pushes fixes (pushes_commits). Manifest uses the check-only form without --write/--unsafe; CI behaviour differs (fixes, not fails).
- pre-commit biome hook runs `npm run lint`, but the repo uses bun. Works only if npm exists on the runner.
- `generate-client.sh` ends with `bun run lint` (write + unsafe), so the generated box also runs a fixer.
- backend lint.sh ruff checks only `app`; pre-commit ruff covers all python (scripts, tests). Format.sh formats `app scripts`. Mismatch, mapped as written.
- Backend coverage gate is repo-wide 90 (not changed lines); placed in unmapped.
- emails `lint` script is not run by any CI (root `lint` filters frontend only). Mapped anyway, flagged.
- emails export (`email:export`) writes backend templates but nothing checks they are current; mapped as an action, not a generated box.
- Frontend tests (Playwright) need the app running, so unmapped with reason and in ci as box app.
- Types box for frontend uses `tsc -p tsconfig.build.json`, taken from the build script; no CI job runs it alone.
- frontend biome: placed in lint, though `biome check` also formats. Format box left empty for frontend and emails.

## CI not covered by the manifest
- Not PR checks, so no ci entry: deploy.yml, deploy-docker-compose.yml, prepare-release.yml, create-draft-release.yml, bump-pre-commit-hooks.yml, issue-manager.yml, add-to-project.yml, smokeshow.yml.
- Pre-commit hooks typos and pre-commit-hooks and add-release-date: in unmapped.
- uv has no pinned version in CI (latest-known); not recorded in runtimes.

## Anything the schema has no place for
- A repo-wide coverage threshold (`coverage report --fail-under=90`): unmapped only; the coverage flag is changed-lines.
- Deploy and release workflows (live deploy, release PRs): no field for deploy commands or release flows.
- Pre-commit pushing fixes back to the PR branch: only as `pushes_commits` on the ci entry.
- Pinned Dockerfile uv 0.9.26 vs CI latest-known: no field for a tool version used only in Docker builds.
- Dev values in the committed root `.env` used by compose and tests: names listed nowhere (no secrets field for dev defaults).
