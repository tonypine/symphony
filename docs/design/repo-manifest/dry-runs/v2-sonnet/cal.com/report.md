# cal.com (cal.diy) manifest report

## Projects (14)
- root `.`: one root biome.json (format, lint), vitest for packages without own project; owns prisma, emails, i18n, platform atoms/enums/constants/types/libraries
- web `apps/web`: tsc-absolute, biome lint, vitest (unit, timezone, integration)
- app-store `packages/app-store`: tsc, `yarn app-store:build` generated files, vitest
- ui, coss-ui, lib, features, trpc, testing: biome (+ tsc for ui/coss-ui; vitest for ui/lib/features/trpc)
- embed-core, embed-react, embed-snippet `packages/embeds/*`: tsc, biome, vitest (core, react)
- platform-utils `packages/platform/utils`: jest `./tests`
- api-v2 `apps/api/v2`: jest (`*.spec.ts`), format `src test`

## Unsure
- No Node version file (`.nvmrc` missing though README says `nvm use`): node "22" comes from the yarn-install action default `v22.x`.
- Install copies CI: `yarn install --inline-builds` with immutable installs OFF (CI sets YARN_ENABLE_IMMUTABLE_INSTALLS=false). No frozen-lockfile command exists in the repo.
- Type checks run `yarn type-check:ci` in the project dir, without turbo; the `@calcom/trpc build` that turbo runs first is an install step. embed-react chains the embed-core and embed-snippet builds (turbo.json dependsOn); not verified.
- `{files}` with `dir: root` assumed root-relative paths.
- Integration tests and `needs`/secrets lists copied from integration-tests.yml; `before: yarn db-seed` from the cache-db action. Real need for all those secrets unknown.
- Repo's own pre-commit lint uses biome-staged.json (nursery useExplicitType); CI uses plain `biome lint .`. I followed CI.
- `app` block: `yarn dev` + `db-deploy` + `db-seed` from the README; CI e2e instead builds and runs `yarn workspace @calcom/web start`. docker-compose.yml is a production-style stack, not used.

## Looks mistaken in CI
- No format check anywhere in CI or the hook; `format` only exists as `--write`. The format `check` is my `biome format {files}` without `--write`, not a repo command.
- `required` job in pr.yml never lists `e2e-atoms`, and e2e-atoms.yml is not called from pr.yml or all-checks.yml; it never runs.
- unit-tests passes `yarn test -- --no-isolate`; I dropped `--no-isolate` (a CI speed flag, would break per-file runs).
- vitest workspace excludes `packages/platform/**`, and atoms' jest matches only `*.spec.ts`, so atoms `*.test.ts` run nowhere.
- Several jobs share the name "Tests" (unit, API v2 unit, integration, e2e...); ci entry names are my disambiguation.
- pr.yml jobs need the `has-files-requiring-all-checks` filter; build/e2e/integration only run with label `ready-for-e2e` (merge queue runs all).

## CI not covered by the manifest (in `unmapped`)
Security audit, prisma migrations-vs-schema check (postgres shadow DB), web/API v2/atoms production builds, all Playwright e2e jobs (box app). bundle analysis, setup-db, PR title check: box none.

## Anything the schema has no place for
- A check that is neither a file check nor a build: whole-repo invariants (migrations match schema, dependency audit).
- A generated-files check keyed to a path list in another project (`packages/app-store-cli/src/**`) is only expressible through `when`.
- Platform-specific postgres version per service in `needs` is free text; no place for a shadow-database role.
- No place for a test runner that is configured but never run by CI (atoms).
