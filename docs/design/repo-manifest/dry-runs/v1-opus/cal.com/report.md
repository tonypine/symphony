# cal.com manifest scan: report

## Projects
- `calcom-monorepo` (`.`): Yarn 4.12 + Turbo monorepo. Root Biome for format/lint, root Vitest for every unit, timezone and integration test, and `yarn type-check:ci` (turbo) for types. Every package except API v2 belongs here, because Biome and Vitest are only configured at the root.
- `@calcom/api-v2` (`apps/api/v2`): NestJS. Has its own Jest unit and e2e configs, its own format script, and `nest build` as its type check.

## What I was unsure of
- **Install flags.** CI runs `yarn install --inline-builds`. I added `--immutable` to freeze the lockfile (Yarn 4 does this by itself when `CI` is set). Postinstall runs husky and `turbo run post-install`, which runs `prisma generate && prisma format`.
- **Vitest config.** `vitest.workspace.ts` is not referenced anywhere, and Vitest 4.1.8 no longer reads workspace files. I took test patterns from `vitest.config.mts` only.
- **JUnit flags.** I added Vitest's built-in JUnit reporter flags. The repository never uses them.
- **Timezone run is likely a CI bug.** CI runs `TZ=America/Los_Angeles VITEST_MODE=timezone yarn test`, but the `test` script itself starts with `TZ=UTC`, which probably overrides the CI value, so the "timezone" run is really UTC. I copied CI as written.
- **Lint scope.** `turbo lint` only lints the 11 packages that have a `lint` script, so I limited lint `files` to those. `apps/api/v2`, `packages/prisma`, `packages/platform/*` and others have no lint in CI, so they get none here.
- **Format is not enforced in CI.** Only the `format` script and AGENTS.md ask for it, but the box uses the repo's own Biome config.
- **Biome flags.** `--files-ignore-unknown` and `--no-errors-on-unmatched` are Biome flags I added so changed `.md` or `.prisma` files, or files Biome's config ignores, don't fail the box.
- **API v2 type check.** I mapped `yarn turbo run build --filter=@calcom/api-v2` (`nest build`) to types. In CI it only runs with the `ready-for-e2e` label, and its error output may not be plain tsc. CI runs `generate-schemas` before it; I rely on the root `yarn prisma generate` covering that.
- **API v2 unit tests.** They run `yarn dev:build` (builds 6 platform packages) before Jest on every run. That is slow but matches the script; tests import the built packages.
- **Network.** Prisma 6.16 may download engine binaries (probably binaries.prisma.sh) during generate. Nothing in the repository says so, so I left `network` empty.

## CI checks the manifest does not cover
- Critical-severity `yarn npm audit`, `prisma migrate diff` against a shadow database, the web and atoms production builds, and bundle analysis.
- Five Playwright suites (web 8 shards, app-store, embed-core, embed-react plus packaged tests, atoms): they need the app running, so they belong to QA. `e2e-atoms.yml` is not called by any PR workflow.
- The pre-commit lint-staged rule: stricter Biome (`biome-staged.json`) and `prisma format`.
- Everything in the e2e tier (integration, API v2 e2e, builds, Playwright) only runs when a PR has the `ready-for-e2e` label.

## What the schema has no place for
- **Seeded database.** Integration and API v2 e2e tests need Postgres migrated and seeded (CI's `cache-db` action runs `yarn db-seed`). `needs` can only name the service.
- **Secrets and env files.** Integration tests need `DATABASE_URL` and about 30 other values that CI takes from secrets. Vitest loads them from a root `.env`. There is no field for "copy `.env.example` to `.env`".
- **App env.** `environments.app` has no `env` or setup step. `yarn dx` fails its `env-check:common` / `env-check:app-store` prerequisites unless `.env` and `.env.appStore` exist (copied from the `.example` files, plus `NEXTAUTH_SECRET` and `CALENDSO_ENCRYPTION_KEY` per the README).
- **Label-gated checks.** No way to mark a CI check as label-gated, or to mark a path-filtered check (Prisma migrations).
- **Pre-commit hook.** No place for its generator step: `yarn app-store:build` regenerates `packages/app-store/*.generated.*`, which I listed under `ignore`.
