# cal.com (cal.diy) manifest report

## Projects (13)
- `calcom-monorepo` (.): root Biome, `yarn type-check:ci`, and the root Vitest (unit, timezone, integration). It covers lib, features, trpc, platform/*, emails and the other packages that have no tool config of their own.
- `@calcom/web` (apps/web): Next.js app (UI plus API routes) on port 3000, built from the root Dockerfile. Has its own tsc check.
- `@calcom/api-v2` (apps/api/v2): NestJS API on port 5555. Jest unit and Jest e2e (Postgres plus Redis). `nest build` serves as its compile check.
- `@calcom/app-store` (tsc; owns the `*.generated.ts` files) and `@calcom/app-store-cli` (the CLI that writes them).
- `@calcom/ui`, `@coss/ui`, `@calcom/embed-core`, `@calcom/embed-react`, `@calcom/embed-snippet`: libraries, each with its own `type-check:ci`.
- `@calcom/atoms` (packages/platform/atoms): npm library. Its CI check is the `build-npm` build.
- `@calcom/prisma`: schema, migrations, `prisma format`, and the check that migrations match the schema.
- `@calcom/docs` (apps/docs): Next.js docs site. Only Biome runs on it.

## Unsure / CI looks wrong
- The CI timezone run is `TZ=America/Los_Angeles VITEST_MODE=timezone yarn test`. But `scripts.test` is `TZ=UTC vitest run`, so it overrides TZ and the "timezone" run actually runs in UTC. I copied CI as is.
- CI runs `yarn test -- --no-isolate`. Under Yarn 4 the `--` is probably passed through to Vitest, which may then ignore `--no-isolate`. I used the documented `yarn test <file>` form (agents/commands.md) and left the flag out.
- `vitest.workspace.ts` looks dead. Vitest 4.1.8 no longer reads workspace files, and `vitest.config.mts` duplicates its logic. So the default include also picks up `embed-react/test/packaged` and `platform/*` tests.
- The yarn install sets `YARN_ENABLE_IMMUTABLE_INSTALLS=false`, so CI never runs a frozen-lockfile install. I copied that.
- Atoms CI build runs `rm -rf packages/platform/atoms/node_modules && yarn install` before `build-npm`. I left that step out.
- The API v2 build job starts Postgres, but the build doesn't appear to use it. `cache-db` only runs `yarn db-seed` on a cache miss (a hit restores a pg_dump); my `before` always seeds.
- CI's `DATABASE_URL` is a secret, but the services and `cache-db` default to `postgresql://postgres:postgres@localhost:5432/calendso`. They are probably the same value.
- Biome: CI lints only the 11 packages with a `lint` script (api-v2, prisma, platform/*, docs never linted) and has no format check; I lint every project, as AGENTS.md says ("Run Biome before pushing"). The file glob for format and lint is borrowed from lint-staged (`*.{js,ts,jsx,tsx}`). That keeps md/yaml files away from Biome, but it also skips json/css formatting.
- The web/api "backend" products are the same Next.js program as the web frontend. The cron-*.yml workflows call its `/api/cron/*` endpoints on a schedule.
- Atoms, platform/enums and platform/utils have `jest` scripts, but their tests are Vitest tests (or `*.spec.ts` that don't exist). CI runs them through the root Vitest, so I mapped Vitest only.

## CI checks the manifest does not cover
- Security audit (`yarn npm audit --severity critical`); web production build (`yarn build`), which needs about 25 CI secrets and vars.
- All Playwright suites (E2E with 8 shards, App Store, Embed Core, Embed React). They need the app running, so they belong to QA.
- `embed-react packaged:tests`.
- Bundle analysis.
- Builds, integration and e2e jobs only run with the `ready-for-e2e` label. External PRs also need a `run-ci` label before anything runs.
- Not PR checks, so not in `ci`: `all-checks.yml` (merge_group), `e2e-atoms.yml` (a workflow_call that nothing calls, so it is orphaned), `i18n.yml` (push to main), the cron-*.yml jobs, changesets release.
- The `.husky/pre-commit` hook is not a box. It runs `biome lint --config-path=biome-staged.json`, which is stricter (nursery `useExplicitType`), plus `prisma format` and `app-store:build && git add`. CI installs with `HUSKY=0`, and so does the workspace install.

## Anything the schema has no place for
- Trigger conditions that combine a path filter, a label (`ready-for-e2e`) and a trust gate (`run-ci` label or author association). `trigger` holds one string.
- A check that needs a service (prisma migrate diff needs Postgres). I modelled it as a test runner, because `services.required_by` only allows tests/qa/live.
- Values CI takes from GitHub `vars` rather than secrets (ALLOWED_HOSTNAMES, NEXT_PUBLIC_WEBAPP_URL, PAYMENT_FEE_*). I listed them under `secrets`.
- `secrets` on format/lint/types checks. The compile builds would need them.
- A git hook that changes and stages files on commit (app-store:build && git add).
