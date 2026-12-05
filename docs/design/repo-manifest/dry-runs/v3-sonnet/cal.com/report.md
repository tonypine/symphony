# cal.com (cal.diy) manifest report

## Projects (14)
- calcom-monorepo (.): root tooling; owns Biome, Vitest, turbo; covers packages without own config
- @calcom/web (apps/web): Next.js frontend, port 3000, Dockerfile; lint, tsc, vitest, timezone vitest
- @calcom/api-v2 (apps/api/v2): NestJS backend [api]; jest unit and jest e2e (postgres + redis)
- @calcom/ui, @coss/ui (packages): libraries; biome lint, tsc, vitest (ui only)
- @calcom/app-store: library; lint, tsc, vitest, generated *.generated.* via app-store:build
- @calcom/features: library; lint, vitest, timezone, integration vitest (postgres)
- @calcom/lib, @calcom/trpc, @calcom/prisma, @calcom/testing: lint where a script exists, vitest
- @calcom/embed-core, embed-react, embed-snippet: libraries; lint, tsc, vitest (core, react)

## Unsure
- Format has no CI check; check mode is my `biome format {files}` from `format --write .`. Glob `**/*.{js,jsx,ts,tsx}` comes from lint-staged only, so JSON/CSS never format-check.
- Types run `yarn type-check:ci --filter=<name>` from root so turbo's trpc#build dependency still runs. The filter is mine; CI runs all packages at once.
- Vitest runs from the root for every project (`dir: root`); one run per project repeats the same workspace config.
- Integration `before` is `yarn db-seed` (what cache-db does on a miss); seed needs a migrated DB, turbo chains db-deploy. Untested.
- No Node pin file; node 22 comes from the yarn-install action default (v22.x), README says >=18.
- api-v2 jest e2e secrets list is long; I listed what the workflow sets.

## Looks mistaken in CI
- security-audit: "Report all vulnerabilities" ends in `|| true`, can never fail (the second step is the gate).
- yarn-install sets YARN_ENABLE_IMMUTABLE_INSTALLS=false, so the lockfile is not enforced; copied as is.
- Unit CI passes `yarn test -- --no-isolate`; I wrote `yarn test --no-isolate {files}`.
- e2e-api-v2.yml is named "Check breaking changes and run E2E" but has no breaking-changes step.
- e2e-atoms.yml is not called from pr.yml or all-checks.yml.
- Lint-staged uses a stricter Biome config (useExplicitType) than CI lint.

## CI not covered by the manifest (in unmapped)
- All Playwright e2e (web, app-store, embed-core, embed-react incl. packaged:tests, atoms)
- Security audit, Prisma migrate diff, the three production builds
- Not in CI, not mapped: platform enums/utils jest, atoms jest, k6 performance tests
- No type check exists for features, lib, trpc, api-v2

## Anything the schema has no place for
- A build box (production builds are checks CI runs, only expressible as unmapped).
- A check needing a database but no tests (prisma migrate diff against a shadow DB).
- A project-less "dependency audit" check kind.
- CI name collisions ("Tests" x5) and gating by label/merge_group beyond a single trigger string; ci has no way to say the check needs another job's build.
- Services whose host port differs between CI (5432) and local dev (5450).
