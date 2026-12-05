# Scan dry run v2: grading (2026-12-04)

Same prompt and schema v2 for Sonnet and Haiku; Opus ran v1 (looser prompt) as the baseline.

| Repo | Opus v1 | Sonnet v2 | Haiku v2 |
|---|---|---|---|
| Symphony | Good. cover.changed, credo on files, Dialyzer to CI per AGENTS.md | Not valid YAML (unquoted colon in a source) | Weak. `mix test` with no files (the full suite AGENTS.md forbids), no cover.changed, credo not on files |
| cycle | Good. 8 projects | Good. 8 projects, wider cited from AGENTS.md | 8 projects, no report written |
| Cal.com | Good. 2 projects (root Biome and Vitest, API v2) | Over-split into 14 projects, each running root tools from the package directory; likely broken commands | 2 projects, but a format "check" that writes (`biome format --write`) |
| FastAPI | Good, but invented wider paths and reporter flags | Good. pytest on files, Biome without --unsafe | Wrong: the release-date script as a lint check; tests run the whole suite with a coverage floor |
| mayor | Empty | Empty | Empty |

Tokens per scan were about the same for all three models (80k to 190k), since most of it is reading the repository.

v2 prompt fixes that held for both models: no reporter or output flags added, every entry cites a source, mayor marked empty.
