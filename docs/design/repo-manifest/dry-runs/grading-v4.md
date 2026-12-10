# Scan dry run v4: grading (2026-12-04)

Sonnet only. Schema v4, the scan prompt v4, a facts pack per repo, and Symphony's check (schema + cross-check) run by the scan itself, at most 3 rounds. The probe ran afterwards, outside the scan.

## Check and probe

| Repo | Rounds | Cross-check: v3 Sonnet → v4 | Probe: v3 Sonnet → v4 (passed / findings / skipped) |
|---|---|---|---|
| Symphony | 2 | 29 → 0 | 18 / 2 / – → 14 / 2 / 2 |
| cycle | 1 | 2 → 0 | 38 / 0 / 4 → 7 / 0 / 10 |
| FastAPI | 2 | 4 → 0 | 15 / 0 / 0 → 16 / 0 / 0 |
| Cal.com | 2 | 21 → 0 | not probed (install too heavy) |
| mayor | 1 | – → 0 | – (`status: empty`) |

Round 1 findings were all CI jobs missing from `ci` (FastAPI 8, Symphony 3, Cal.com 12) plus one compose service (Cal.com `studio`). Every scan fixed them in one round.

The two Symphony probe findings are not manifest errors, so none went back to the scan:
- `mix hex.audit`: main is red (yaml_elixir advisory EEF-CVE-2026-140436). Same as v3.
- `python3 -I Tests/qa-key-test.py`: needs the Accessibility grant that CI's self-hosted runner has and the probe host does not. Schema gap: `hosts: [macos]` can't say "needs a TCC grant".

cycle's drop from 38 to 7 passed is inheritance working: per-module ktlint and lint now inherit from the root, and Gradle test runners take no file, so they are skipped without `--full`.

## Content (by eye, no gold set yet)

| Repo | v4 Sonnet |
|---|---|
| Symphony | backend (api, worker), cli, macOS frontend. **Lost the `scheduled` role** v3 Sonnet had. No validator catches this. |
| cycle | 2 Android frontends, build-logic and :convention with boxes `[]`, all 10 projects listed |
| FastAPI | backend + web frontend + email tooling; Postgres, Mailpit, Adminer, Traefik |
| Cal.com | 14 projects (web, docs, API v2, credential-sync example, app-store, app-store CLI, platform packages with `tests: []`); Postgres, Mailhog, Redis. Unlike v3 Opus, no ui, coss-ui, embeds, atoms or prisma. (There is no API v1: `apps/api` is a dev proxy; see the correction in grading-v3.) |
| mayor | empty |

## Cost

Tokens per scan: mayor 90k, FastAPI 124k, cycle 125k, Symphony 155k, Cal.com 228k; average ~145k (v3 Sonnet ~129k). The check rounds and the facts pack add about 12%.

## What the scans reported about the tools

Facts pack (`facts.py`):
- Cal.com `packages/testing` is a project and also `unclassified`.
- Node pinned in a composite action (`.github/actions/*/action.yml`) isn't read into `runtimes`.
- App-store template `stray_manifests` show `inside_workspace: "."` though they aren't members.

Schema:
- `ci.trigger` has no form for `workflow_run`, or for a path filter plus a label.
- Duplicate PR check names (several Cal.com jobs called "Tests") can't be told apart.
- No place for an APK QA build (`environments.app` needs `start`/`ready`).
- No way to say a test needs a host permission (Accessibility).

Harness:
- The subagents' Write tool refused `report.md` for cycle and Cal.com; the coordinator saved them from the scans' text. Not an issue in a real Symphony run.
- Two scans ran a read-only `ls`/`cat` the dry-run rules didn't allow.

## Verdict

The check loop gets Sonnet to a manifest that passes cross-check and probe in 1–2 rounds on every repo, for ~12% more tokens. What remains is semantic (a dropped role, a different choice of projects to list), which only the gold set measures.

## Against the gold set (draft, 2026-12-04)

Superseded: this scored v4 runs against a v4 gold. The gold set is now v5 (`gold/`), scored by `tools/score.py`; v4 runs can't be scored against it.

Gold manifests for cycle and FastAPI in `gold/<repo>/manifest.yml`: the v4 Opus scan, corrected by hand, pending Tony's review. Opus scores near 100% by construction (the gold starts from its output); the Sonnet numbers are the useful ones. Scored with `tools/score.py`.

| | cycle: Sonnet v4 | cycle: Opus v4 | FastAPI: Sonnet v4 | FastAPI: Opus v4 |
|---|---|---|---|---|
| projects | 9/11 | 11/11 | 4/4 | 4/4 |
| products | 2/5 | 5/5 | 3/3 | 3/3 |
| commands known | 5/20 | 20/20 | 6/15 | 15/15 |
| commands per project | 18/36 | 36/36 | 7/32 | 32/32 |
| runtimes and install | 3/3 | 3/3 | 4/4 | 4/4 |
| ci jobs and boxes | 3/3 | 3/3 | 11/14 | 14/14 |
| probe | 7 / 0 / 10 | 19 / 1 / 5 | 16 / 0 / 0 | 27 / 0 / 0 |

Where Sonnet falls short is commands, not structure:
- cycle: no per-module `lint`, no `{test_names}` on the Gradle runners (so every test run is a whole module), no `when` for dependents.
- FastAPI: none of the repo-wide prek hooks (typos, whitespace, check-yaml, check-toml, large files, zizmor); it put them in `unmapped`.

Opus's one probe finding (`--tests TestData`, a helper matched by `src/test/**/*.kt`) is corrected in the gold.

v4 Opus cost: cycle 136k tokens (1 round), FastAPI 144k (2 rounds), about the same as v4 Sonnet (125k, 124k).
