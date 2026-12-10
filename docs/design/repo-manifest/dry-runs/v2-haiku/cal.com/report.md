# cal.com manifest report (v2-haiku dry run)

## Projects
- cal.com (`.`): biome format and lint, root `yarn lint`, root `yarn type-check:ci`, root vitest unit, timezone and integration runs. Covers every package without its own project.
- api-v2 (`apps/api/v2`): biome format, jest.

## Unsure / looks mistaken in CI
- Timezone run is not timezone-specific. CI sets `TZ=America/Los_Angeles` in front of `yarn test`, but the root `test` script is `TZ=UTC vitest run`, which overrides it. The run is copied as written (env TZ kept), so under Symphony it also runs as UTC. vitest.workspace.ts names it `TimezoneDependentTests:UTC`.
- Biome format has no check entry. CI never runs `biome format`; the repo only has `format --write`. Fix only.
- Lint and types run only from root through turbo. Per-package scripts (apps/web, packages/ui, features, trpc, lib, app-store, embeds, coss-ui) exist but are not split into projects.
- Integration `before` runs `yarn db-seed` on every run. CI seeds once and restores a pg_dump. No migrate step is visible in any workflow; unsure whether the seed migrates.
- Unit `test_files` glob is a guess at vitest's include. Root vitest may also pick up jest specs under packages/platform/*; not verified.
- Workspace node 22 comes from the composite action default (no .nvmrc or engines pin).
- `ci` names for reusable workflows are approximate; GitHub shows them as caller / callee names.
- Security audit: `yarn npm audit ... || true` is non-fatal; only critical severity fails. Box none.
- Root `ignore` globs come from biome.json, not a file cited in the entry.

## CI not covered by the manifest
- Prisma migrations check: unmapped (needs a shadow database).
- Five e2e jobs plus atoms e2e: unmapped, need the app running. e2e-atoms.yml has no caller in pr.yml or all-checks.yml.
- Production builds and bundle analysis: box none.
- Generated code: app-store-cli `generate` writes `*.generated.ts`, but no CI job checks drift, so no generated box.
- Jest suites in packages/platform/enums, utils, atoms: no CI job runs them.

## Anything the schema has no place for
- app has no `env` key; app-level env is only reachable via the start step.
- `ignore` globs have no `source`, so biome.json-derived ignores cannot be cited.
- `ci.trigger` is free text; the "every file except docs/help/..." predicate and label gating have no structure.
- No way to express a dependency between jobs (e2e needs build, analyze needs build, integration needs setup-db).
- No way to say "run this per package through turbo's ^lint"; root `dir` covers it but loses per-package scope.
- Services are free strings (`postgres 18`, `mailhog 1.0.1`); no version or port fields.
- No place for a DB dump cache or one-time seed as distinct from per-run `before`.
