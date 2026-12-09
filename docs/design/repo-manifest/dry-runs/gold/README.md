# Gold set (schema v5)

One hand-corrected manifest per repo: what a scan should produce. `tools/score.py <gold> <candidate>`
scores a run against it. Each file's header lists what was corrected and what is still open.

| Repo | Products | Services | Commands | CI jobs | Checks |
|---|---|---|---|---|---|
| cycle | 2 (Android app, catalog app) | none | 9 | 3 | schema, crosscheck, probe |
| fastapi-template | 2 (backend api, web frontend) | 4 | 16 | 14 | schema, crosscheck, probe |
| symphony | 4 (server, CLI, Mac app, gallery) | none | 26 | 23 | schema, crosscheck, probe |
| cal.com | 7 (web, api v2, docs, 4 libraries) | 3 | 13 | 28 | schema, crosscheck (no probe: monorepo install too heavy) |
| mayor-profile | empty repo | | | | schema |

Status: pending Tony's review.
