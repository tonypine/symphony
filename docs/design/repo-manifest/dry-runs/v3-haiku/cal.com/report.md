# cal.com manifest report (v3-haiku dry run)

## Projects (20)
- calcom-monorepo (.): biome format; vitest unit, timezone, integration
- @calcom/web (apps/web): lint, types; frontend web
- @calcom/api-v2 (apps/api/v2): format, jest; backend api
- @calcom/app-store: lint, types, generated (husky only)
- @coss/ui, @calcom/embed-core, @calcom/embed-react, @calcom/embed-snippet, @calcom/ui: lint, types
- @calcom/features, @calcom/lib, @calcom/testing, @calcom/trpc: lint
- @calcom/atoms, @calcom/platform-constants, -enums, -utils, -types, -libraries: library, no checks
- @calcom/app-store-cli: tooling, no checks

## Unsure / CI looks mistaken
- Root test script is `TZ=UTC vitest run`; CI's TZ=America/Los_Angeles is overridden, so timezone tests likely run in UTC.
- security-audit first step is `|| true`; only the critical step gates.
- pr.yml filter `has-api-v2-changes` uses `packages/platform-*`; real dirs are `packages/platform/*`.
- CI installs with YARN_ENABLE_IMMUTABLE_INSTALLS=false; lockfile not enforced.
- Format is root-only biome with no CI check; check derived by dropping `--write`. Root format does not reach files owned by projects below it.
- lint runs on changed files via `{files}`; CI lints whole packages.
- `when: ["**"]` on root and api-v2 runners approximates the pr.yml docs-skip gate.
- Jest suites in atoms, platform-enums, platform-utils are not run by CI; not mapped.

## Not covered
- Prisma migration drift check: unmapped (shadow DB).
- 5 e2e suites: unmapped, needs the app running; ci box app.
- apps/docs, apps/api-proxy, example-apps: no lint/type/test scripts, not checked by CI.

## Anything the schema has no place for
- Docs-only skip (has-files-requiring-all-checks negative globs): only as a trigger string.
- Path gating by negative globs: no field; trigger is a string.
