# Scan dry run v3: grading (2026-12-04)

Same prompt, schema v3 and validator for all three models. All 15 manifests validate.

| Repo | Opus | Sonnet | Haiku |
|---|---|---|---|
| Symphony | backend (api, worker, scheduled), cli, macOS frontend; 21 commands | Same products; 16 commands | Missed the CLI and the scheduled role |
| cycle | 2 Android frontends, build-logic as a project; 32 commands | Same products; 30 commands | Same products; 12 commands (thin) |
| FastAPI | backend + web frontend; Postgres, Mailpit, Traefik, Adminer with stages | Same; backend named `app` (its pyproject name, per the rule) | Missed Traefik and Adminer; added a docker requirement |
| Cal.com | 13 projects; also listed the docs site, app-store CLI, ui, coss-ui, embeds, atoms and prisma; Redis | 14 projects; web + API v2 only; Redis | 20 projects; web + API v2 only; missed Redis |
| mayor | empty | empty | empty |

Tokens per scan, average of the five: Opus ~152k, Sonnet ~129k, Haiku ~141k.

Cal.com declares 113 workspace packages (80 are app-store integrations, one package each); no model listed them all.

Correction: an earlier version of this table said Opus found an API v1. There is none in this checkout. `apps/api` is `@calcom/api-proxy`, a 2-file dev proxy forwarding `/` to a v1 on port 3003 that is no longer in the repo; no model listed it.
