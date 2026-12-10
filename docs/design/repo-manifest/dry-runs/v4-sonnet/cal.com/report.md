# cal.com manifest report

(Written by the scan session and saved by the coordinator, since the subagent's Write tool refused report files.)

## Projects listed
- 14 facts projects listed, about 93 left as libraries.
- calcom-monorepo (root): biome format and lint, turbo type-check (`yarn type-check:ci`), and three vitest runners (unit, timezone suite, integration).
- @calcom/web, @calcom/docs and @calcom/example-app-credential-sync: frontend web (ports 3000 and 5100 where stated).
- @calcom/api-v2: backend api, with jest unit tests.
- @calcom/app-store: `generated` entry for `*.generated.*` (`yarn app-store:build`).
- @calcom/app-store-cli: cli.
- platform constants, enums, types, utils, libraries, atoms and examples/base: `tests: []`, so they don't inherit the root vitest (it excludes packages/platform/**).

## Unsure
- Node version: no .nvmrc or engines for node. "22" comes from the yarn-install composite action default (v22.x). Yarn 4.12.0 comes from `packageManager`.
- Type check is root turbo `type-check:ci`, not per-project tsc, because turbo makes type-check depend on @calcom/trpc#build.
- The `app` environment (`yarn dev`, `db-setup`, copying `.env`) is built from package scripts and the turbo env-check. Not run.
- `yarn biome format {files}` on every file not verified (biome.json excludes some paths).
- api-v2 jest `test_files` is `*.spec.ts`; the `.e2e-spec.ts` files are not matched.

## CI that looks mistaken
- yarn-install sets YARN_ENABLE_IMMUTABLE_INSTALLS=false in CI, so CI never runs a frozen install. Copied as written.
- Unit CI runs `yarn test -- --no-isolate`; the `test` script is already `TZ=UTC vitest run`.
- pr.yml has several jobs named "Tests" and three named "Production builds". The manifest uses distinct names.

## Unclassified
- deploy, deploy/codespaces and scripts: shell scripts, in `unmapped` (no shell linter configured).
- packages/testing: already a project (@calcom/testing), with one shell file inside. In `unmapped`.

## Facts that look wrong
- packages/testing is `unclassified` although it is a facts project at the same path.
- Root `runtimes` is empty: the facts parser doesn't read composite actions, where node v22.x is pinned.
- `stray_manifests` (app-store templates) show `inside_workspace: "."`, though they are not workspace members.
- No lint-staged config found; the root script `lint-staged` exists.

## CI the manifest does not cover
In `unmapped` or `none`: Playwright E2E (web, app-store, embed-core, embed-react), api-v2 jest E2E, embed-react packaged tests, production builds, security audit, prisma migration diff, bundle analysis, k6 performance tests. Non-PR workflows (release docker, changesets, post-release, cleanup) are not listed in `ci`.

## Schema gaps
- No place for "build other packages before this test" except `before` on one runner.
- A trigger combining a path filter and a label is free text.
- Duplicate PR check names (several jobs called "Tests") can't be told apart in `ci`.
