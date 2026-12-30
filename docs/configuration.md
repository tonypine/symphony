# Symphony Configuration Reference

Symphony reads operator configuration from `symphony.yml` and repo-local prompt policy from
`WORKFLOW.md`.

`symphony.yml` is plain YAML. It has no version key, no front-matter fences, and no compatibility
aliases for the pre-release schema. Old top-level keys such as `tracker`, `repos`, `workspace`,
`pr_review`, `ci`, `quality_gate`, `review_agent`, `dependencies`, `observability`, and `server`
are rejected with migration guidance.

## At A Glance

Required sections:

- `issues`
- `repositories`
- `execution`
- `runs`

Common optional sections:

- `tickets`
- `workspaces`
- `pull_requests`
- `code_review`
- `auto_review`
- `dashboard`
- `issue_gate`
- `watchdog`
- `dependency_audit`
- `notifications`
- `human_actions`
- `ledger`
- `reports`
- `phases`
- `dispatch`
- `verification`
- `workers`
- `github`

Minimal config:

```yaml
issues:
  provider: linear

repositories:
  - key: my-repo
    workflow: ./WORKFLOW.md

workspaces:
  root: ~/code/workspaces

execution:
  harnesses:
    claude:
      command: claude --dangerously-skip-permissions --verbose
      small_model:
        anthropic: claude-haiku-4-5

runs:
  default:
    harness: claude
    provider: anthropic
    model: claude-opus-5-5
```

`symphony init` writes this file. The repo-root `symphony.yml` is the full sample.

## File Split

`symphony.yml` owns operator concerns: issue source, repository routing, workspaces, the harnesses
and what each kind of run starts with, pollers, gates, dashboard, notifications, and worker hosts.

Each repository listed in `repositories` has a `WORKFLOW.md`. That file owns repo-local prompt text
and optional front-matter keys for `hooks`, `prompts`, `verification`, `validation`, and
`auto_review.playbooks` overrides, and `human_actions.enabled` to turn human-action updates off for
that repository.

Relative repository workflow paths resolve from the directory containing `symphony.yml`.

Symphony reloads both files when they change. An edit that changes what dispatch reads (a slot
limit, `tickets.priorities`, the terminal states) runs a dispatch cycle at once, so
a ticket it frees starts within seconds instead of at the next poll. An edit it rejects (an unknown or removed key, an
invalid value, YAML that doesn't parse) does not stop it: it keeps running the last settings that
loaded, logs the reason, and lists the rejected file under `problems` in `GET /api/v1/setup`
(the key or line, the reason, and since when) until the file loads again. The same list warns
about each deprecated key the file still sets, with what replaced it and, for a key that does
nothing now, a fix that removes it. It also checks each repo's `route` against the tickets its
last poll fetched: tickets that don't route back to the repo (with a fix that adds their project
id to `route.projects`), a route value Linear has no project or team for, two repos taking the same
tickets, and a route that has matched nothing for 24 hours. It flags each repository with no Linear
team (an error), and one whose team is found only through its projects or tickets (a warning,
with a fix that sets `route.team`). In each routed Linear team it checks the labels Symphony
applies or reads (`Blocked`, `Needs Decision`, the CI labels, `qa:skip`, each `escalate.labels` entry and the others), with a fix that
creates a missing one; a label one typo away from one of them; the deprecated `human-action`
label in `escalate.labels` (a fix removes it) or on open tickets; and tickets whose `Blocked` or
`Needs Decision` label disagrees with the hold Symphony keeps, with a fix that re-syncs the label.
`POST /api/v1/setup/fixes` runs a Linear fix the last check proposed, and
`POST /api/v1/setup/refresh` checks again at once; with `?repo=<key>`, either one keeps the
problems of that repo and the global ones. See [SPEC.md](../SPEC.md) for the problem shape.

## Settings in the macOS app

Every `symphony.yml` setting gets a control in the macOS app, or a person's exemption. When a
ticket adds a setting, its plan includes the control: in the same PR, or in a sibling sub-ticket
in the parent's plan, which the epic review checks, with a `## User walkthrough` for the new control.

CI enforces it. `mix settings.ui_coverage`, part of `mix lint` (so of `make all` and the `lint`
job), lists every setting as a dotted key path from the config schema
(`SystemSchema.operator_key_paths/0`), such as `auto_review.playbooks` or
`repositories[].route.team` for a key of every repository. It fails, naming each key, when a key is
in neither of these:

- **The app's manifest**, `SettingsUIManifest.keyPaths` in
  `macos/Sources/SymphonyBarCore/SettingsUIManifest.swift`: the keys Settings, Repos and the
  Director's Factory › Runs read and write, one string literal per line. A key holding a free-form map, such
  as `runs`, covers everything under it. A Swift test runs every line-editor write
  and fails when one writes a key the manifest doesn't list, or the manifest lists a key no editor
  writes. The task also fails when the manifest lists a key that is not a setting. It may list a
  path inside a setting that holds a map, such as `auto_review.playbooks.macos_app.build`, when
  the app edits that one entry; the setting itself still needs its own entry or exemption.
- **The exemption file**, `config/settings_ui_exempt.yml`: entries with a `key` (a key path, or
  `prefix.*` for every key under the prefix, including later ones) or a `keys` list, a `reason`,
  and an optional `ticket` for the planned control. The task warns about an exemption that matches
  no setting or covers a key the manifest now lists, so a person can remove it.

Only a person can exempt a setting. The exemption file is an agent-protected path: the agent
sandbox denies writing it, and the `protected-paths-check` check fails a Symphony PR whose own commits
change it. A person's decision that allows the change clears it for Symphony.

To add a setting: add its control to the app, list its key in the manifest, and extend the line
editor and its tests. To exempt one, a person adds it to the exemption file with the reason, in the
same PR; when the ticket reaches Merging Symphony asks them to allow the change, one pick in the Inbox. A person can
also let the ticket's next agent run edit the file by picking an option that allows it in the
ticket's decision request (see [Allowing a change to a protected path](security.md#allowing-a-change-to-a-protected-path)). `WORKFLOW.md` front matter (repo-owned settings) is not covered.

## Renamed keys are migrated

A release that renames or removes a key rewrites your file for you. `SymphonyElixir.Config.Migration`
holds the table: each old key, the sibling it became or nothing, the ticket and the release. A row may
also move a key's value to a key in another section: `execution.usage_limit.headroom_utilization`
becomes `execution.providers.anthropic.reserve`, written where it belongs, unless that key is already
set (TP-1535). A row with nothing in its place drops a key that no longer does anything:
`execution.concurrency.force_label`, `execution.concurrency.forced_max` and
`execution.concurrency.forced_stale_after_hours` are removed with the force feature (TP-1611), so a
ticket carrying the old label is dispatched like any other; `execution.concurrency.finishing_max`,
`execution.concurrency.max_by_issue_state` and `execution.concurrency.epic_lanes` are removed once a
slot belongs to one ticket until it is done (TP-1616); `issues.states.plan_review`, `runs.breakdown`
and `phases.breakdown` are removed with the `Plan Review` state and the `breakdown` run kind.
Remote runs (release 0.0.1.1223) remove `phases.implementation`, `phases.rework`, `phases.ci_fix`
and `phases.review_feedback` (the coding runs follow Symphony's own step list, with the commands of
the repository's manifest), `issues.states.active` (the states that get runs are Symphony's own
flow), `auto_review.worker_host` (QA runs on Symphony's hosts, so there is no QA machine to name),
`auto_review.android` and `auto_review.playbooks.android_app.apk_path`, `apk_paths` and
`application_ids` (Android QA runs on a host, where the manifest's product names the app), and
`auto_review.playbooks.macos_app.requires` and `build_timeout_ms` (QA runs on a host, whose tools the
manifest's toolchain names and which builds the app from the manifest's product).

- Symphony migrates the file once when it starts (`symphony` and `symphony run`), and logs a note.
  `symphony config migrate --config <file>` does the same by hand.
- A migration touches only the lines of the keys it moves. A one-line comment naming the ticket marks
  each one, and the file as it was stays beside it as `<file>.before-v<version>`, which the previous
  build still reads. When both the old key and its new name are set, your new name stays and the old
  block goes.
- `symphony check --migrate --config <file>` says what the file reads as once migrated, on a hidden
  copy, without changing it. It prints `Migrated: <note>` per key, and a refusal lists every key the
  build can't read, with its line. The macOS app runs it with a downloaded build
  [before it installs it](../macos/README.md#update).
- A key with no row in the table is still refused at load, with what to do instead: one that moved
  to another section, or to a different shape, such as `tracker` or `dispatch.max_concurrent`. So is
  a key in the table written inline (`ledger: {artifact_retention_days: 3}`), which can't be rewritten
  one line at a time: the refusal names only the keys left in place, each with its line
  (``Lines it can't rewrite: 1 (`ledger.artifact_retention_days`)``).

The `agent` section is moved the same way, by a rewrite of its own
(`SymphonyElixir.Config.Migration.RunsRewrite`), since it changed shape as well as name:

- `agent:` is renamed to `execution:` where it stands, so the settings that stay under it
  (`concurrency`, `limits`, `timeouts`, `prompts`, `permissions`, `mcp`, `usage_limit`) keep their
  place and their comments.
- The run keys are removed from their lines and written as two generated blocks:
  `execution.harnesses`, under `execution:`, and `runs:`, after the `execution` block. The run keys
  are `agent.runtime`, `agent.command`, `agent.model`, `agent.effort`, `agent.provider`,
  `agent.small_model` and `agent.run_profiles`, and `runtime`, `command`, `model` and `effort` in
  `code_review` and `auto_review`. A comment on a removed line goes with it.
- `runs.default.harness` comes from `agent.runtime`, and `execution.harnesses.<harness>.command`
  from `agent.command`.
- `runs.default.provider` comes from `agent.provider`, else `anthropic` for `claude` and `openai`
  for `codex`.
- `runs.default.model` comes from `agent.model`, else from the model the command passed
  (`--model`, or codex's `model=` override), which is then removed from the command. Claude's
  `--effort` moves to `runs.default.effort` the same way. Codex's `model_reasoning_effort` stays in
  its command.
- Each `agent.run_profiles.<kind>` becomes `runs.<kind>`. A profile for a kind that no longer runs
  is dropped.
- The reviewer's settings in `code_review` become `runs.code_review`, and the QA agent's in
  `auto_review` become `runs.qa`.
- Each `repositories[].agent` block becomes that repository's `runs` block.
- `agent.permissions.outer_sandbox.runtime` becomes `kind`, and an MCP server's `runtimes` list
  becomes `harnesses`.
- The small model: a claude run on `anthropic` gets
  `execution.harnesses.claude.small_model.anthropic`. A claude run on another provider gets
  `small_model` in its entry: `agent.small_model`, else the run's own model, which is where those
  runs sent their background calls.
- A file with no model anywhere is not moved. The start stops with a message that names the key to
  set (``no model is set for the runs; set `agent.model`, which becomes `runs.default.model` ``)
  and writes nothing. So does a file with no `agent.command`, or with an `agent.runtime` other
  than `claude` or `codex`.
- An `agent` section written inline (`agent: {runtime: claude}`) can't be moved one line at a time.
  The refusal names its line.

A build with this change refuses a file that still has `agent`, once loaded:
`` unknown symphony.yml key `agent` ``. Only the rewrite at start reads it.

The server a Mac app QA pass started beside the app is removed by a rewrite of its own
(`SymphonyElixir.Config.Migration.DevServerMove`, feat/remote-runs). A QA pass runs on a host, and
the server it starts is a product of the repository's manifest (`app.needs`):

- Every playbook's `dev_server` and `live` go.
- `verification.dev_server` goes when a `macos_app` playbook had `live` or `dev_server: true`, or
  its `runs` rule is `every_qa_pass` or `live_qa_pass`. That server never ran on Symphony's host,
  so it is dropped, not kept on Symphony's host, where it would start on every agent run. A
  `verification` section left empty goes with it. This runs before the table's rows.
- The `macos_app` playbook's `dev_server_port` and `launch_env` go.
- `verification.dev_server.runs` goes: the server it describes runs only on Symphony's host.

A `symphony.yml` is rewritten in place at `symphony start` and `symphony run` (and checked by
`symphony check --migrate`), with a comment naming TP-1663 where each key was and the file as it
was kept beside it. A repository's `WORKFLOW.md` is carried over the same way when it loads, in
memory, so every repository's file and every open ticket's branch keeps working with no edit. Once
loaded, a playbook that still sets `dev_server` or `live` is refused:
`` auto_review.playbooks.<kind>.<key> is gone: the server a QA pass starts is a product of the repo manifest (app.needs) ``.

A ticket that renames or removes a key adds its row in the same pull request. CI's `build` job loads
the previous release's `symphony.yml` and `WORKFLOW.md` on the new build, with their migration applied
(`scripts/ci/previous-release-config-check.sh`).

## Repository manifest

A repository's `.symphony/manifest.yml` is what Symphony runs it by, on a host: the commands of
Symphony's step list and what QA drives. It is the repository's, reviewed as a pull request, never
`symphony.yml`'s. Symphony reads it from the base branch at each dispatch and validates it against
`priv/manifest.schema.json` (version 7, the architecture map); a version 6 or 5 file is checked
against `priv/manifest.v6.schema.json` or `priv/manifest.v5.schema.json` and upgraded in memory. A
version 7 file must also keep the map's rules (every reference resolves, every id is unique, kinds
and platforms fit) and, at a push and in `manifest_check`, own every file the repository tracks and name `{list}` in a
gallery's `draw_args`. A branch that still draws one entry a run is not held: its pass's Gallery step
fails, saying whether to merge the base branch or to change the manifest. A repository with no manifest holds its
coding runs and QA passes ("No manifest"), and so does one whose manifest on the base branch fails
that validation ("Invalid manifest", with the problems), until a push to the base branch changes it:
the dispatch is never tried again on the same commit. A branch never brings such a manifest to
GitHub: a push that changes `.symphony/manifest.yml` since the base branch (`github_push_branch`, or
a run's push on a host) is refused with the same problems while the file fails the validation, or when it
adds a command with a shell operator that runs without a shell; a
push that leaves the manifest alone is refused only when its tree breaks the map (a new file no
entry owns, a removed path a part still claims).

- `toolchain`: the runtimes (mise tools and versions), the `install` and `prepare` commands (a runtime
  or a command that exists only on some platforms names them, `linux` or `macos`:
  `xcodegen: {version: "2.49.0", platforms: [macos]}`, `platforms: [macos]` on the command; a run on
  another platform is given neither, so it never tries to install the tool), and the
  boxes of checks (`format`, `lint`, `types`, `generated`, `tests`, `wider`), each entry scoped by
  globs and a `cost` (`fast` runs in the code loop), a `tests` or `wider` one with the `before` steps to run
  first; each command of these boxes runs without a shell, so one with a shell operator as a word (`&&`, `|`, `>`)
  is not started and fails its step, which says what to write instead; the `secrets` the run needs, by name; the extra
  hosts its runs reach (`network`).
- `parts`: what the software is made of (clients, services, workers, libraries, catalogs,
  databases, queues, caches, runtimes, externals), each with its dash-case `id`, `kind`,
  `platforms`, the `paths` it owns, what it `uses`, `runs_in` and `ships_with` or its `delivery`,
  its `build`, its `app` (how its app environment is prepared, started and known to be up, with its
  `services`), its `ui` by platform (the UI adapter QA drives it with, its `app_id`, and the
  `launch_settings` a pass may start it in, and its named `places`: what opens each and what proves it) and its `catalog`. A catalog part (`catalogs`) is never
  QA's subject.
- `connections`: which part talks to which (`from`, `to`, `protocol`); a client's app starts the
  apps it connects to first.
- `scenarios`: the end-to-end workflows, what each `covers` (parts or `from>to` connections), and
  its `run` line or the CI `workflow` it runs in.
- `design_documents` (optional): the documents that say how the interface must look, each a `path`
  and what it `covers` in one line; QA judges by them after the ticket's own designs.
- `shared`: paths no part owns and the parts a change to them reaches.
- `services`: what production needs (postgres, redis, file-storage...), which a Linux run starts beside its
  sandbox.

A run goes to a `macos` host when a toolchain or a check in it targets macOS, else to a `linux` one;
an Android emulator run goes to a host whose sandboxes offer the emulator. The design and the
schema's fields: [design/repo-manifest/README.md](design/repo-manifest/README.md).

## Top-Level Sections

### `issues`

Issue-source configuration.

```yaml
issues:
  provider: linear
  poll_interval_ms: 30000
  linear:
    endpoint: https://api.linear.app/graphql
    api_key: $LINEAR_API_KEY
    assignee: me
    scope:
      project_slug: my-project
      team: ENG
      labels: [backend]
  states:
    terminal: [Closed, Cancelled, Canceled, Duplicate, Done]
    waiting_on_sub_issues: Waiting on sub-tickets
    code_review: Code Review
    qa: QA
    epic_review: Epic Review
    ci_fix: CI Fix
```

- `provider`: `linear` or `memory`. `memory` is a fake Linear for tests: it reads its issues from
  `memory.issues_file` (relative to the folder holding `symphony.yml`), a JSON list of
  `{"id", "identifier", "state", "title", "description", "labels"}` objects (with an optional
  `"team": {"key", "name"}` and `"project": {"id", "name", "slug_id"}`), on every fetch, so a test
  can change them while Symphony runs. Entries with `"kind": "project"` (`id`, `name`, `slug_id`) or
  `"kind": "team"` (`id`, `key`, `name`) are the fake workspace's projects and teams: a route that
  names a project by any of them polls its issues, as Linear does. A project's optional `"teams"`
  lists its team keys; without it, the project is in the teams of its issues. Symphony writes into
  the file as into Linear: a state move (with an entry in the issue's `"history"`), a label, a
  comment and a reply (`"comments"`), each moving the issue's `"updatedAt"`.
- `poll_interval_ms`: issue candidate polling cadence. Each scheduler tick costs roughly one Linear
  request per running, watched, and due-repo lookup (about 3 per tick with work in flight), so the
  default `30000` spends about 360 of a personal key's 2,500 requests/hour before agent tool calls.
  The dashboard's refresh line shows requests since the last poll and the budget Linear reports left.
  Below 10% of the hourly limit Symphony stretches this interval 2x (4x below 5%) until the budget
  recovers. When Linear answers `RATELIMITED`, Symphony pauses all Linear calls (polling, retries,
  agent tools) for one minute, then sends one probe request: if it succeeds, Linear calls resume; if
  not, the pause doubles, up to five minutes. A state move Symphony or the Director makes polls that
  ticket's repo at once, ahead of its stagger, so what the move unblocks dispatches within seconds.
  Moves made before that poll starts share it; a move made after it started, within two seconds of
  the first, is polled once more two seconds after the first.
- `linear.scope`: default Linear scope. Repo routes can narrow or replace this per repo.
- The active states, where a ticket gets runs, are not a setting: they are Symphony's flow, the same
  for every install: `Todo`, `In Progress`, `Rework`, `Merging`, the waiting state and the phase
  states. A `states.active` a previous release's file still sets is removed from it at start, with
  a note in the file and the file as it was kept beside it.
- `states.terminal`: states that stop active runs and allow cleanup.
- `states.waiting_on_sub_issues`: the state a plan ticket (label `plan`, or `breakdown`, its older
  name) waits in while its sub-tickets are
  worked, default `Waiting on sub-tickets`; `null` turns it off. It is an active state, but an issue in it is dispatched only for the epic review, once it is
  a plan ticket whose sub-tickets are all terminal, or that has none left (each re-parented to
  another epic or deleted): Symphony moves it to `states.epic_review` and runs the review there. Any other ticket whose PR merges with a
  sub-ticket still open outside `Backlog` moves here instead of `Done`; Symphony moves it to `Done`
  itself, with no run and a comment listing how each sub-ticket ended, once every sub-ticket outside
  `Backlog` is terminal or none is left; one a person moves here waits for them. `Backlog` sub-tickets stay there for a person to promote and hold nothing: with only those
  open the ticket goes to `Done` on merge. With the state off it
  goes to `Done` on merge as before. Tickets that went `Done` before this wait existed are not
  revisited: `mix symphony.done_with_open_subtickets --config /path/to/symphony.yml` lists every
  parent in a terminal state with sub-tickets still open, without changing anything. When it cannot
  read a repository, it names that repository above the list and exits non-zero. Agents cannot move an issue here
  (`linear_update_state` refuses it). Create it in Linear as a started state just
  after In Progress. At startup Symphony checks the configured teams have it; when it is missing,
  Symphony logs a warning and parents keep waiting `In Progress` until restart.

- `states.human_review`: retired with the `Human Review` state. A config that still sets it loads
  with a deprecation warning and the key is dropped: a decision request pauses the ticket in its
  phase on a **Needs Decision** hold. `In Review`, `Human Review` and `Plan Review` are retired
  states (`TransitionGuard.retired_states/0`): the guard refuses every
  move into them, and at startup Symphony logs each ticket still in one at error level and lists
  it in the dashboard's **Drain report** with the move that frees it.

- `states.plan_review`: retired with the `Plan Review` state. A config that still sets it is
  migrated at load and the key is dropped.

- `states.code_review`, `states.qa`, `states.epic_review` and `states.ci_fix`:
  the machine-owned phase states — the board columns — defaulting to `Code Review`, `QA`,
  `Epic Review` and `CI Fix`; `null` turns one off. At startup Symphony finds each
  one in the configured teams (the `issues` team and each repository's: its `route.team`, else the
  teams of the projects its route names, else the teams of the tickets it polls) and creates it as a started state when it is missing, logging what
  it created; a second start finds them all and creates nothing. A state renamed or deleted in
  Linear is reported at startup with its exact name and the `issues.states.*` key to point at the
  new name, and is then recreated, so a name is never silently duplicated. The
  machine enters them and dispatch picks them up — `Code Review` for the reviewer run, `QA` for the
  QA pass, `CI Fix` for mechanical repair, and `Epic Review` for the automatic close of a plan
  parent whose sub-issues are all terminal (pass -> `Done`; gaps -> each defect filed as a follow-up
  sub-ticket in `Todo` under the same epic with the epic's priority, with the parent back in
  `Waiting on sub-tickets`). They sit in Linear's `started` group, beside `In Progress`, so they
  read as active columns.

For Linear, configure at least one global scope under `issues.linear.scope` or repo-level route
selector under `repositories[].route`.

### `tickets`

Which tickets may start new work, by Linear priority. Empty (the default) lets every priority
start.

```yaml
tickets:
  priorities: [urgent, high]
```

- `priorities`: the Linear priorities allowed to start new work: `urgent` (1), `high` (2),
  `medium` (3), `low` (4) and `none` (0, Linear's "No priority"). The numbers `0`–`4` and
  `no priority` are accepted too, and an issue Linear reports with no priority reads as `none`.
  An issue whose priority is not listed is not dispatched: Symphony waits with free lanes even
  when it sits in an active state such as `Todo`. Use it to focus a limited API budget, for
  example on `[urgent, high]` only. It never stops a run already under way (a retry waiting for a
  slot), so it only gates fresh picks. Empty or
  `null` turns the filter off. `/api/v1/state` lists each ticket it holds back under
  `dispatch_skipped` (`priority medium is not in tickets.priorities (urgent, high)`).

### `repositories`

Repository routing and repo workflow resolution. At least one repository is required.

```yaml
repositories:
  - key: web
    prefix: WB
    workflow: ./workflows/web.md
    default: true
    base_branch: main
    route:
      team: ENG
      projects: [web-platform]
      labels: [frontend]
      assignee: me
    workspace:
      strategy: worktree
      repo: ~/code/web
      fetch_before_dispatch: true
    runs:
      default: { provider: openrouter, model: anthropic/claude-sonnet-4.5 }
```

- `key`: unique repo key used in dashboards, run records, and prompt context. Keys must also remain
  unique after workspace path sanitization.
- `prefix`: the repo's identifier prefix, the letters before the number of a ticket Symphony
  numbers itself (`SY` in `SY-12`). 2 to 6 letters or digits, starting with a letter; it compares
  without regard to case and is kept uppercase. Symphony refuses the config, naming the repo, the
  prefix and the reason, when a prefix is not of that form, is a key of the repo's Linear team (its
  `route.team`, else the `issues` team), or is another repo's prefix. A team Symphony finds only
  through Linear, such as the team of the projects a repo is routed by, is checked once it is known:
  the Setup check **Each repo's identifier prefix** reports such a prefix as an error whose fix
  removes it, and no identifier is issued under it. Each repo keeps its own ticket sequence: a
  prefix change continues the numbers under the new prefix (`SY-2`, then `NEW-3`), and identifiers
  already issued stay as they are. The macOS app's Repos page's **Linear routing** sheet sets it in its
  **Identifier prefix** field, refuses the same prefixes under the field, and shows the default
  prefix as the empty field's placeholder.

  A repo with no `prefix` has a default one, from its key: its letters and digits, uppercased, with
  leading digits dropped (`my-app` gives `MYAPP`; a key that leaves fewer than two gets `REPO` after
  them, so `x` gives `XREPO`). The default is the first two of them, else the first three and so on
  up to six (`MY`, `MYA`, `MYAP`…), else the first two followed by 2, 3, 4… (`MY2`), whichever comes
  first that is no repo's set prefix, no earlier repo's default (in the order of `repositories`) and
  no Linear team key of any repo. Setting `prefix` keeps a repo's prefix fixed when repos or teams
  change.
- `workflow`: path to that repo's `WORKFLOW.md`; defaults to `WORKFLOW.md`.
- `workflow_source`: where the workflow is read from; `ref` (default) or `local`.
  - `ref` reads the file committed on the fetched remote base branch of the git checkout that
    contains `workflow` (`origin/<base_branch>`, or `origin/HEAD` then `origin/main` then
    `origin/master` when `base_branch` is unset). Uncommitted or unpulled edits in that checkout
    never reach a run. Symphony reads the ref at startup, again on every dispatch after the
    pre-dispatch `git fetch origin` (it fetches the checkout itself when
    `fetch_before_dispatch` is on and the checkout is not the worktree source it already
    fetched), and when GitHub's webhook delivers a push to the base branch or a pull request
    merged into it (it fetches the base first), so a fix merged into `WORKFLOW.md` reaches the
    next dispatch with no restart. The committed file is copied to `<state root>/workflows/<key>/`.
    A workflow whose body is `{% render "playbook" %}` takes its instruction files from the same
    ref, and the copy holds the expanded text (see [playbook](playbook.md#the-whole-playbook-in-one-line)). If the file is
    missing or invalid on the ref, Symphony logs an error and keeps the last good workflow, and
    `GET /api/v1/repos` reports the workflow as `missing` or `invalid` with that error until the
    ref loads again. A file whose prompt does not render is invalid too: each time it reads the ref,
    Symphony renders the ticket prompt (and `prompts.pr`, when set) for a sample ticket, as a run
    does, and the error names each variable, filter or playbook partial it does not know.
    A prompt that needs a newer Symphony build is not reported as broken: the repository's tickets
    wait for that build. If the workflow in use stops rendering, because an update removed
    a name it uses, a run that starts holds its ticket ("Invalid WORKFLOW.md") with no retry, until
    a fix is pushed to the base branch or Symphony is updated again.
    Until the ref has been read once (for example a local-only checkout with no `origin`
    remote, or an `origin` whose default branch is not `HEAD`, `main` or `master` while
    `base_branch` is unset), Symphony logs a warning and reads `workflow` from disk instead, then
    switches to the ref without a restart once it resolves. Set `base_branch`, or
    `workflow_source: local`, to settle it.
  - `local` reads `workflow` from disk and reloads it when it changes. Use it while developing
    a workflow. A `workflow` path outside any git checkout is always read this way.
- `default`: at most one repo can be the fallback route.
- `base_branch`: optional branch used for the Code Review reviewer's diff context and as the
  base a new worktree branches off (preferring `origin/<base_branch>`); when unset, a new
  worktree branches off the source repo's current HEAD.
- `route`: Linear team, project, label, or assignee selectors.
- `workspace`: per-repo override for workspace population (`strategy`, `repo`,
  `fetch_before_dispatch`), or `source` for a repo Symphony clones itself (see below).
- `runs`: what each kind of run starts with for issues routed to this repo: a `default` entry and
  the run kinds, with the same keys as the top-level [`runs`](#runs). Each field it sets wins over
  the top-level one. Errors name the key, such as `repositories[web].runs.landing.effort`.
- `acceptance_gate`: deprecated with the retired acceptance gate (see
  [`auto_review`](#the-retired-acceptance-gates-escalation-rules)). Its `escalate` rules add to the
  global ones and feed this repo's Code Review; its `mode` sets `manual_review` when that is unset;
  `max_turns` and `timeout_ms` do nothing.
- `state_machine`: retired. Every repo runs the one ticket state machine of
  [`docs/design/state-machine.md`](design/state-machine.md); a config that still sets the key loads
  with a deprecation warning and the key is dropped. Dispatch picks up the active states (`Todo`, `In Progress`, `Rework`, `Merging`) and the
  phase states (`states.code_review`, `states.qa`, `states.epic_review`, `states.ci_fix`). Work is
  reviewed in the `Code Review` state, so the reviewer must be on: with `code_review.enabled`
  off, `Code Review` tickets are parked (a `code_review_reviewer_disabled` signal is recorded)
  instead of being dispatched. A
  `Code Review` run also checks the repo's `auto_review.acceptance_gate.escalate` rules before its
  reviewer starts, and runs the reviewer once per head. A risk rule (`paths`, `diff_patterns`,
  `dependencies`, `max_changed_lines`, `busy_files`) puts its finding in plain words in the
  reviewer's instructions and in the verdict's summary — the size as added, changed and removed
  lines — so the one review weighs it. On an approval, a person rule (`labels`,
  `ticket_patterns`), and a risk rule whose `escalate.on_match` key is `ask` (default `inform`),
  pauses the ticket on a **Needs Decision** hold whose confirmation continues into QA; otherwise the
  approval routes at once. A reviewer block, or a review still
  inconclusive after two retries, pauses the ticket on a Needs Decision hold too. See
  [`docs/design/state-machine.md`](design/state-machine.md).
- `manual_review`: who decides that a verified ticket merges, `off` (the default) or `on`
  ([`docs/design/state-machine.md`](design/state-machine.md), **Manual review**). It controls
  decision authority on the ticket path, not verification: the machine verifies the same way either
  way. `off` moves the ticket on its verdicts — Code Review approve → QA, QA pass → Merging. `on`
  pauses the last step into Merging on a person: the verdict carries a **Needs Decision** hold whose
  request is the summary to decide from (the recommendation, the Code Review reasons, the QA result
  and the PR link), and confirming continues into Merging exactly as when `off`, while a redirect
  (Send to Rework) directs a move instead. Rework verdicts, CI Fix and holds behave the same in both
  modes, and the epic path is unaffected. The macOS Repos edit sheet sets it with a Manual review
  picker.

  The retired `auto_review.acceptance_gate.mode` (and a repo's `acceptance_gate.mode`) is deprecated
  and maps onto this setting, with a warning logged once per config: `shadow` → `on`, and `off`,
  `enforce` and `decide` → `off`; `watch` was operator monitoring, not a person stopping the ticket,
  so it is `off` too. A repo's own `manual_review` wins over whichever mode applies to it, and a
  repo that sets no `manual_review` keeps the mode's answer.
- `internet_access`: what the sandboxes of the repo's runs on a host reach, `strict` (the default)
  or `open`, for every run kind and on both host kinds (a Linux container, a macOS sandbox user).
  Either way a sandbox's only way out is the host agent's egress proxy, which tunnels HTTPS
  `CONNECT` and serves the host's package cache to the sandboxes that may reach the package's
  registry, and nothing else. `strict` reaches only the run's allow list: the model's API, Symphony,
  GitHub, the package registries of the manifest's runtimes, the hosts the repository manifest's
  `toolchain.network` names and the repo's `execution.permissions.network.allowed_domains`. `open` reaches any public host on any port besides: the proxy resolves
  a host the allow list does not name and refuses it when it resolves to an address that is not
  public (loopback, private, link-local, the tailnet's), so the host, its other sandboxes and its
  network stay out of reach. A host the proxy refuses gets a `403` that names it and says why, in the status line, the
  `X-Symphony-Egress` header and the body. The sandbox names the proxy in `HTTPS_PROXY` and `HTTP_PROXY`, and sets
  `NODE_USE_ENV_PROXY=1`, without which Node ignores them (Node 22.21 and 24.5 on read it). Java and Erlang's `:httpc`
  read neither: a program of theirs is given the proxy in its own settings. A run is told in its prompt which hosts it reaches and to ask for another one with
  a question to the person (a QA pass blocks the step on it), and the Conductor plans with the same list (its facts'
  `reachable_hosts`). Symphony reads it at each dispatch, so a change applies to the next
  run without a restart. The macOS Repos edit sheet's Source sets it with **Let runs reach any host
  on the internet**.
- `browser_downloads`: whether the repo's coding runs download the browsers its own Playwright tests
  need, `on` (the default) or `off`. It applies to a repo with a web product. A run already has
  headless Chromium for one Playwright version, the web QA adapter's. With `on`, the run may also
  reach `cdn.playwright.dev`, and after the repo's installs Symphony gets headless Chromium for each
  other Playwright version the repo installed, and again when the agent changes the version. A Linux
  host keeps each file, so it downloads a version once. With `off`, or when a download fails, the
  tests of those versions are left to CI. The macOS Repos edit sheet's Source sets it with **Let
  runs download the browsers of the repo's Playwright**.

Routing validation rejects duplicate keys, workspace-sanitized key collisions, identical routes,
ambiguous team catch-alls, multiple defaults, and multi-repo global worktree settings that do not
provide per-repo workspace overrides.

`GET /api/v1/repos` lists every repository with its source (local checkout or Symphony's clone, and
whether the clone exists yet), its GitHub repository, its route, whether its `WORKFLOW.md` is
valid, missing or invalid, its last fetch before a dispatch and the worktrees of its running agents.
See `SPEC.md` (section 13.8.2) for the response shape.

#### A repo Symphony clones itself

A repo does not need a local checkout. Set `workspace.source` to the GitHub repository instead of
`workspace.repo`, and Symphony keeps its own clone of it:

```yaml
repositories:
  - key: web
    workflow: WORKFLOW.md   # a path inside the repository
    workspace:
      source: acme/web      # or https://github.com/acme/web, git@github.com:acme/web.git
```

- The clone lives at `<workspaces.clones_root>/<owner>/<repo>`, by default
  `~/.local/share/symphony/repos/acme/web`. It has no working tree of its own. Agent worktrees and
  their `auto/<issue>` branches are made from it the way `strategy: worktree` makes them from a
  local checkout, so they live in the clone, never in a folder of yours. Symphony never reads or
  writes your own checkout of the repo, if you have one.
- Symphony clones it at startup when it is missing (and again on the next dispatch if it is
  deleted), then fetches it before every dispatch (`fetch_before_dispatch`, on by default).
  Dispatches for the same repo wait for each other's clone or fetch.
- Symphony clones over SSH, `git@github.com:<owner>/<repo>.git`, whatever form `source` is written
  in, with the SSH keys your own git uses. It runs git with credential helpers turned off, so an
  HTTPS remote could not push.
- `WORKFLOW.md` is read from the clone's fetched base branch, as with `workflow_source: ref`.
  Without `base_branch`, new worktrees branch off the fetched `origin/HEAD`.
- A failed clone or fetch fails that dispatch with an error naming the repo key, and the issue is
  retried; other repos keep running. A clone that cannot be made the first time Symphony starts
  stops startup, because the repo has no `WORKFLOW.md` to read yet. The startup error names the repo,
  the URL and folder it cloned, and git's error, and the log file keeps it too.
- `symphony check` does not clone. Before the first clone it checks the rest of the config, skips
  the repo's `WORKFLOW.md` and prints a warning saying Symphony clones the repo when it starts, so a
  repo added while Symphony runs can be applied with a restart.

Symphony rejects `source` when it is not `owner/repo` or a github.com URL, and together with
`workspace.repo`, `workspace.strategy: clone`, `workflow_source: local`, a `workflow` path outside
the repository (absolute, `~` or `..`), or `workers.ssh_hosts` (the clone stays on this machine).

Symphony's own repository needs no setting. A released app knows the commit and repository it was
built from, so a `Todo` ticket blocked by a fix merged in that repository stays in `Todo` after the
fix is `Done`, until the running app includes the fix's merge commit. The dashboard and
`/api/v1/state` say why ("waiting for an app update: TP-419 merged in `9f54098`, running
`d3d301b`"), and the menu bar shows "Update to unblock N tickets". While the fix's release build
isn't published, the held ticket and the menu bar say what that build is at instead ("Waiting for
the v0.0.1.750 build with TP-419's fix: queued on GitHub for 23 min"). Symphony reruns a release build
GitHub cancelled for lack of a machine, twice, then asks whether to keep retrying; a build that
failed for a real reason pauses Symphony with the failure and asks whether to rerun it
(`docs/pr-ci-decisions.md`, "Release builds"). Put the `skip-update-hold` label
on the held ticket, or on a blocker that needs no app update (a docs-only or `WORKFLOW.md` change),
to release it at `Done`. Blockers merged in other repositories, and every blocker when Symphony runs
from a checkout, release their tickets at `Done`.

The label does not opt out of one wait: while the running build is behind `main` on the files the
prompt rendering must agree with (the prompt builder, the workflow loader, the instruction
assembly), every ticket of Symphony's own repository waits for the build that has them ("Holding
for the v0.0.1.839 build: the instructions on main need it"), since its instructions come from
`main` and would not render on the running build. The first poll after the app updates releases
them.

### `workspaces`

Workspace root, population defaults, attachments, and cleanup.

```yaml
workspaces:
  root: ~/code/symphony-workspaces
  clones_root: ~/.local/share/symphony/repos
  strategy: clone
  repo: ~/code/source-repo
  fetch_before_dispatch: true
  git_network_timeout_ms: 300000
  attachments:
    allowed_hosts: [github.com]
    public_upload_extensions: [.png, .jpg, .jpeg, .gif, .webp, .svg, .pdf]
  cleanup:
    enabled: true
    max_age_days: 14
    interval_ms: 3600000
    min_free_bytes: 10737418240
    orphan_action: log
    trash_dir: .trash
```

#### Workspace cleanup

Removing a workspace is an allow list: Symphony removes one only when the ticket ended (Done,
Canceled), when a person asked for it (Start over), or when the age collector finds an old workspace
whose ticket has ended or no longer exists. SPEC.md §9.1 ("Workspace persistence") is the list. A
Stop, a run displaced by a Start, and a run that times out, fails, is refused or is cut short by an
app update keep the workspace as it is, uncommitted changes included, and the ticket's next run
continues in it.

`cleanup.max_age_days` (default `14`) is the age at which the collector, every `cleanup.interval_ms`,
looks at a workspace: it removes it only when its ticket has ended or no longer exists. An open
ticket's workspace is kept however old it is, and so is one whose ticket could not be read.
`cleanup.orphan_action` (`log` by default, or `delete`, `trash` into `cleanup.trash_dir`) is what the
startup sweep does with a folder no tracked ticket, run or retry names, again only when its ticket
has ended or no longer exists.

`git_network_timeout_ms` (default `300000`, 5 minutes) is the wall-clock limit of each `git clone`,
`fetch`, `pull`, `push` or `ls-remote` Symphony runs on this host. At the limit Symphony stops git and the
`ssh` it started, logs an error naming the repo and command, and the call fails. Settings in the
macOS app edits it as Git network timeout, in minutes.

`clones_root` is where Symphony keeps its clones of `repositories[].workspace.source` repos
(default `~/.local/share/symphony/repos`). An agent's git commands write into that clone, so keep
it out of the agent sandbox's denied folders: not under `~/Library/Application Support`, for
example.

Issue workspaces are created under `workspaces.root/<repo_key>/<issue_key>`. The agent cwd is always
the issue workspace, never the source repository. For SSH workers, configure `workspaces.root` as an
absolute path on the remote host; remote workspace validation rejects relative and `~` roots because
they cannot be expanded safely on the orchestrator host.

Each run on the local host gets a private temp folder, `/tmp/symphony-run-<hash of the workspace>`
(Symphony's own temp folder when it can't write to `/tmp`), passed to a Claude agent as
`CLAUDE_CODE_TMPDIR` and to a Codex agent as `TMPDIR`, and writable in its sandbox. A Code Review
run's reviewer gets it too. So the agent's `$TMPDIR` is the run's own, and concurrent runs no
longer share the `/tmp/claude-<uid>` every Claude session uses or Symphony's own temp folder. The
folder is removed when the run succeeds and kept, with a log line naming it, when the run fails, so
you can look at what the agent left there; the issue's next run starts with an empty one. A run that
can't create it logs a warning and keeps the harness's default temp folder. Runs on a remote worker
keep that host's temp folder.

On macOS a local Claude session also gets the env that lets `swift build` and `swift test` run in
its sandbox: `DIRHELPER_USER_DIR_SUFFIX=symphony/none` and
`SWIFTPM_MODULECACHE_OVERRIDE=<temp folder>/swiftpm-module-cache` (see `docs/security.md`).

When a run on the local host ends, after the `after_run` hook, Symphony stops every process still
running in the issue workspace or the run's temp folder or started from either (by working folder
or a path on the command line), including ones the agent detached with `&`, `nohup` or `setsid`,
and the ones tied to the agent's Claude Code task folder under `/tmp/claude-<uid>/`. It sends
SIGTERM, then SIGKILL after a grace period, and logs each one with its pid, CPU time and command.
Symphony itself, and commands it is still running, are never signalled.

**Storage inventory and cleanup planning** are read-only today. Use the dry-run task to inspect
estimated storage use before deciding whether to archive or remove anything manually:

```bash
mix symphony.cleanup --dry-run --config /path/to/symphony.yml
```

The report includes app log usage, audit usage by day, run-store usage, workspace-root usage, the
run-store core dump directory, and known Symphony temp directory patterns such as MCP socket dirs
and per-session agent homes. Override roots explicitly when inspecting an offline install:

```bash
mix symphony.cleanup --dry-run \
  --state-root /path/to/state-root \
  --logs-root /path/to/logs-root \
  --workspace-root /path/to/workspaces \
  --temp-root /path/to/tmp
```

Symphony's own folders default to `~/Library/Application Support/symphony` (state) and
`~/Library/Logs/symphony` (logs) on macOS. Elsewhere (a Linux server, CI) they follow the XDG base
directories: state in `$XDG_DATA_HOME/symphony` (else `~/.local/share/symphony`), logs in
`$XDG_STATE_HOME/symphony` (else `~/.local/state/symphony`). A release adds a `release` folder to
each. `SYMPHONY_STATE_ROOT` and `SYMPHONY_LOGS_ROOT` override them.

Where hosts reach Symphony (a Symphony started without the Mac app reads these at boot):
`SYMPHONY_AGENT_URL` names the address of the agent channel (`https://<name>/agent`; a public name
with a public certificate works as is). Without it and without Tailscale, hosts reach Symphony's
own HTTPS listener on this machine's network address, port 4443 (`SYMPHONY_HOSTS_PORT`, `off` for
none), under a certificate its own certificate authority (`<state root>/hosts-tls`) signs; an
enrolment at that address hands the host the authority. See [Runs on hosts](../README.md).

When `--temp-root` is omitted, Symphony scans the system temp directory and `/tmp` for known
per-session Symphony temp patterns. The task does not delete files; `--apply` is rejected until
explicit deletion controls exist.

### `execution`

How every run is executed: each harness's command, and the limits, timeouts, prompts, permissions
and MCP settings every run shares. What each kind of run starts with is [`runs`](#runs).

```yaml
execution:
  harnesses:
    claude:
      command: claude --dangerously-skip-permissions --verbose
      small_model:
        anthropic: claude-haiku-4-5
  concurrency:
    max_total: 10
  limits:
    max_turns: 20
    retry_backoff_max_ms: 300000
    tokens_per_issue:
    tokens_per_day:
  usage_limit:
    auto_pause: true
    resume_margin_seconds: 120
    unknown_reset_retry_seconds: 900
    sign_in_ask_after_seconds: 1800
  providers:
    anthropic:
      reserve:
      base_url:
    opencode-go:
      reserve:
  prompts:
    include_project_guides: true
    project_guide_files: [AGENTS.md]
    codex_stdio_soft_limit_bytes: 65536
  permissions:
    approval_policy:
    filesystem:
      sandbox: workspace-write
      turn_policy:
        type: workspaceWrite
      allow_read_paths: []
      allow_write_paths: []
    network:
      mode: allowlist
      allowed_domains: []
      denied_domains: []
    outer_sandbox:
      kind: none
      command: srt
      enable_weaker_network_isolation: false
  mcp:
    inherit: none
    allowed_servers: []
    servers: {}
  timeouts:
    turn_ms: 3600000
    read_ms: 30000
    stall_ms: 300000
    command_ms: 600000
    mcp_tool_ms: 600000
```

- `harnesses`: a map of harness id to its settings. A harness is the agent program that runs a
  session: `claude`, `codex` or `opencode`. Any other id is a load error.
  - `command`: the command that starts the harness, for every run on it. It must not pass
    `--model` or `--effort`: the run's entry in [`runs`](#runs) sets both. A run kind may bring a
    command of its own (`runs.<kind>.command`).
  - `small_model`: a map of provider to the model the harness calls in the background (titles,
    summaries), for runs on that provider. `claude` and `opencode` make such calls and `codex`
    does not. A provider the harness does not reach is a load error. See
    [Small models](#small-models).
- `concurrency.max_total`: maximum concurrent issue workers.
- `permissions.approval_policy`: unset by default, which gives each run its harness's default:
  `never` on `claude` and `opencode`, and the `reject` map on `codex` (see
  [Codex-specific: sandbox](#codex-specific-sandbox)).
- `limits.tokens_per_issue` and `limits.tokens_per_day`: explicit `null` disables that cap.
- `permissions.filesystem.allow_read_paths`: extra read-only host paths rendered into Codex
  filesystem permissions.
- `permissions.filesystem.allow_write_paths`: extra writable host paths emitted to the Claude
  harness as `sandbox.filesystem.allowWrite`. Use it to broaden Claude Code's default writable
  set (workspace + `/tmp`) — e.g. to grant test runs access to a configured MCP socket root.
  For Gradle builds, add `~/.gradle` so builds share its caches. Daemons don't come with it:
  each local agent run in a Gradle project (`gradlew`, `settings.gradle` or
  `settings.gradle.kts` at the workspace root) starts with
  `GRADLE_OPTS="-Dorg.gradle.daemon.registry.base=<workspace>/.gradle-daemons"`, so its Gradle
  daemons register in its own workspace (git ignores the folder) rather than in
  `~/.gradle/daemon`, where a daemon started in one agent's sandbox would serve, and fail, builds
  in another workspace. A daemon's working folder is in that registry, so the run's end stops it
  (see `workspaces` above). If `.gradle-daemons` is a symlink or a file, the run gets no
  `GRADLE_OPTS`, and Symphony only ever creates the folder's `.gitignore`, never overwrites it, so
  it never writes outside the workspace. Local hooks run outside the sandbox and build without a daemon:
  Symphony appends `-Dorg.gradle.daemon=false` to the host's `GRADLE_OPTS`. Neither applies on SSH
  workers.
  Elixir's tool caches need no entry here. Each local agent run may write one cache folder,
  `~/Library/Caches/symphony/agent` on macOS (`$XDG_CACHE_HOME/symphony/agent` or
  `~/.cache/symphony/agent` elsewhere), shared by all runs, and starts with `HEX_HOME=<folder>/hex`,
  `ELIXIR_MAKE_CACHE_DIR=<folder>/elixir_make` and `SYMPHONY_AGENT_CACHE_DIR=<folder>` (for the
  repo's own tools, such as Dialyxir's `plt_core_path`). Before each launch, Symphony copies into it
  the Hex packages, Hex registry cache (`cache.ets`) and `elixir_make` archives the host's caches
  hold and it lacks, so deps the host fetched resolve offline; the host's caches stay read-only, and
  `hex.config` is never copied, so private Hex organizations resolve only from deps a hook fetched.
  Symphony only writes plain directories in the folder, never through a link, and when the folder
  itself is not a plain directory the run gets neither the env nor the write access. Hooks and SSH
  workers keep their own env.
  On macOS a local agent also starts with `SSL_CERT_FILE` naming every certificate authority macOS
  trusts, unless Symphony's own environment names a file: `/etc/ssl/cert.pem` lacks some, and a
  sandbox can't ask the system for the rest, so its `curl` would refuse sites whose certificate is
  good. Symphony keeps the file beside that folder, in
  `~/Library/Caches/symphony/root-certificates.pem`, which no agent may write.
  A local agent's shell also has a `python3` of its own, the version a host's sandbox has, first on
  its PATH. Symphony downloads it before the first session that has a shell, checks it and keeps it
  beside that folder, in `~/Library/Caches/symphony/tools`, which no agent may write. Hooks, SSH workers and
  the commands Symphony runs itself don't have it. When it can't be installed, the session runs
  with the machine's own and the log says why (`agent_python.unavailable`).
- `permissions.outer_sandbox`: optional outer sandbox wrapper, currently used for Codex SRT.

**Concurrency and turns:**

- `concurrency.max_total` is the number of slots: how many tickets Symphony works at once. A slot
  belongs to a ticket from its first run until it is done, through every phase (coding, review, QA,
  CI, a build, `Merging`), its machine steps, a question to you and any time with no run; it is
  given up only when the ticket is done, waits on another ticket or its sub-tickets, or you stop it,
  move it to Backlog or cancel it. A free slot goes to the first ticket in the queue that can start;
  a slot a parent holds goes to its next sub-ticket until the parent is done (SPEC.md Section 8.3).
- Nothing else limits the slots: a ticket in `Merging` keeps its slot with no allowance of its own,
  no phase has a limit of its own, and no slot is reserved for epics. The former
  `concurrency.finishing_max`, `concurrency.max_by_issue_state` and `concurrency.epic_lanes` are
  removed from `symphony.yml` on load (see "Renamed keys are migrated"). `/api/v1/state` keeps
  `epic_lanes` and `finishing`, empty. The dispatch log line carries `slot=shared`.
- Dispatch goes in the stored queue order (the README's "Dispatch order and priority"). A ticket
  that finds no free slot is not retried with backoff: it keeps its attempt and starts on the first
  poll after a slot frees (a ticket giving its slot up triggers that poll). `/api/v1/state` shows
  the slots and their holders (`slots`) and what is waiting for a slot and why (`slot_waiting`).
  A `Merging` ticket held while CI runs on its head is listed there as `waiting for CI on <sha>`; it
  keeps the slot it holds.
  `/api/v1/state` also lists the issue ids Symphony holds a claim on (`claimed`); a claim with no
  running agent, retry or slot wait is released at the end of the next poll. Every other candidate
  the last poll passed over is listed under `dispatch_skipped` with the gate that held it (`blocked
  by MT-2`, `on a Needs Decision hold`, a usage limit, the `tickets.priorities` filter, ...) and
  since when.
- `limits.max_turns` caps how many back-to-back turns Symphony will run in a single worker
  invocation when a turn completes but the issue is still active. Codex reuses one `threadId`
  across these turns; Claude relaunches per turn (workspace + prompt provide continuation).
- `timeouts.command_ms` caps a single shell command or tool call. `run_tests`, `run_e2e_tests` and
  `run_checks` end their own commands, so a turn waits for their limits when those are longer. Set `0` to disable.
- `timeouts.stall_ms` (default `300000`, 5 minutes) restarts a run whose agent has not produced its
  first transcript event for that long. Like the watchdog, it acts only on a run whose silence is
  proven: one with no session id and no agent event is unobserved and never restarted (see
  [`watchdog`](#watchdog)). Set `0` to disable.
- `timeouts.mcp_tool_ms` (default `600000`, 10 minutes) caps one call of Symphony's own MCP tools
  (`linear_*`, `github_*`): a call still running then is stopped and answered with a
  `tool_timeout` error. QA tools keep their own timeouts. Settings in the macOS app edits it as
  MCP tool timeout, in minutes.

**Token budgets:**

- `limits.tokens_per_issue` (default `500000`) and `limits.tokens_per_day` (default `5000000`,
  UTC-aligned) are guardrails. Raise either to a larger positive integer, or set to `null` to
  disable.
- The per-issue cap stops only the over-budget issue without retrying and asks the Director what
  now in the Inbox: "Give it another budget" starts one more run with the same limit at once (no
  restart, no settings change), "Start it over from main" restarts it, and "Keep it paused" (or an
  answer in words) leaves it paused on "Its token budget is spent". The daily cap pauses new
  dispatch for the day while already-running agents continue.
- Codex app-server and Claude stream-json usage events are normalized into uncached input, cached
  input, cache-creation input, and output buckets. Symphony warns if a budget is active with a
  command that may not report token usage.
- The dashboard surfaces daily usage, daily remaining headroom, and per-issue usage. Cached,
  cache-created, fresh input, and output tokens are shown separately when reported.

**Usage limits:**

- `usage_limit.auto_pause` (default `true`): when a run ends on the Claude or Codex usage limit, Symphony
  holds new runs of that provider until the limit resets instead of failing the run. The retry
  keeps its attempt, gets no backoff and no `run_failed` notification, and the run is recorded as
  `usage_limited`. Runs on another provider (for example a `runs` entry on `openrouter`) keep
  dispatching, and a weekly Opus limit holds only Opus runs. A limit for another provider that a
  run itself sees also leaves that run alone: an OpenRouter run through the claude harness can see
  the Claude subscription's window, which records the Claude hold but lets the OpenRouter run retry
  with the normal backoff instead of waiting for the Claude reset. Codex runs on `openai` are
  their own provider: a Codex limit holds only Codex runs, and a Claude limit never
  holds them. A new run whose provider is held starts on the first of its
  [fallbacks](#fallbacks) whose provider is free, and waits only when all are held. `false` keeps
  the old behaviour: the
  run fails and retries with the normal backoff.
- `usage_limit.resume_margin_seconds` (default `120`, `>= 0`): added to the reset time the provider
  reports before runs resume.
- `usage_limit.unknown_reset_retry_seconds` (default `900`, `>= 60`): how long the hold lasts when
  no reset time is known (neither in the rejection nor remembered for that window). It also caps
  the wait between probes while Claude or Codex can't reach its API (a network or DNS outage): that hold
  starts whatever `auto_pause` says, probes after 60 seconds and doubles the wait after each
  failed probe. A released outage hold is remembered this long (at least 10 minutes), so a QA run
  that finds the outage again keeps the backoff.
- A Claude agent that can't sign in to its model (the provider refused it at once: `Failed to
  authenticate. API Error: 403 …`, an invalid key, an expired token) is held the same way, for a
  second cause: no attempt is counted, no QA verdict follow-up is sent, and the probe on the same
  backoff starts the held runs by itself once a sign-in works again. The ticket and Home read
  "The agent can't sign in to Claude", with the provider's message and since when.
- `usage_limit.sign_in_ask_after_seconds` (default `1800`, `>= 60`; Settings › Timeouts): how long a
  sign-in hold lasts before Symphony asks a person once, in the Inbox, with the provider's message
  and "sign in again" as the suggested action. Answering "I signed in again" checks the hold at
  once, as Try Now does. The question is withdrawn when the hold lifts.
- At the resume time one held run (the first in dispatch order) goes out alone. If Claude accepts
  it, the other held runs follow; if it hits the limit again, the hold starts over from the new
  reset time (or `unknown_reset_retry_seconds`). New Claude work stays held meanwhile.
- When the limit comes back before its recorded reset, **Try Now** (the Director's status-bar
  menu, the dispatch control's popover and Home's pause notice, or `POST /api/v1/control/resume`
  with the hold's `condition`, see `docs/control-api.md`) sends that first held run out at once.
  The provider decides as at the resume time: allowed, every held run follows; refused, the hold
  pauses again on the provider's latest reset and reads `Claude's 5-hour limit is still on, until
  23:02 UTC-3`. Resume Dispatch never lifts a usage limit; with only a hold in place it answers that
  nothing was lifted.
- The hold is kept across restarts and is separate from the operator pause: resuming never
  clears a pause you set.
- While a hold is in place, the dashboards show `Paused: Claude 5-hour limit, resumes ~14:05`
  (local time), `/api/v1/state` lists it under `usage_limits`, and `dispatch_state.blockers` has a
  `usage_limit` entry. The `usage_limit_paused` and `usage_limit_resumed` notifications go out once
  when a hold starts and once when it clears, not once per held run. A hold clears when the first
  run is accepted, not when it goes out, and a first run that hits the limit again sends nothing.
- `providers.<provider>.reserve` (default `null`, no reserve; else `> 0` and `<= 1`, for example
  `0.9`): where new runs on that provider stop, as a share of any of its usage windows, so the rest
  of the limit is left for your own sessions. Factory › Providers sets it ("Stop new runs at") and
  draws each usage meter's stop mark there. Only a provider whose usage Symphony reads takes a
  reserve: `anthropic`, whose windows the Claude Code CLI reports (its usage request, and its runs),
  and `opencode-go`, whose windows its usage API reports (below). Any other provider is refused, naming the key (`` `execution.providers.openai.reserve` is not accepted: Symphony can't
  read OpenAI's usage ``), and so is a provider no harness reaches.
  - Symphony reads Anthropic's usage from the Claude Code CLI's usage request (no model turn, no
    tokens) at start, when a run on Anthropic ends, and before one starts, so a
    run past the reserve is held even right after a restart. A per-model weekly limit counts as
    that model family's week and holds only its runs. When that read, or a running Claude agent,
    reports a window at or above the reserve, Anthropic is at its reserve until that window resets (plus `resume_margin_seconds`). It is unavailable for new runs
    the way a paused provider is: a new run starts on the first fallback of its kind of run that can
    take it, and a ticket with no free fallback reads `Waiting: Anthropic is at its 90% reserve`.
  - Runs in flight and their continuations keep going, and landing runs (`Merging`) still start.
  - The hold is kept across restarts, logs
    `Usage limit headroom hold provider=… utilization=… reserve=…`, shows on the dashboards as
    `Holding new runs: Anthropic at its 90% reserve, resets ~14:05`, is listed under `usage_limits`
    with `phase: headroom` and its `reserve`, and sends one `usage_limit_headroom` notification when
    it starts and one `usage_limit_resumed` when it clears. It clears at the reset time without a
    first run going out alone. A real usage limit hit meanwhile turns it into the pause above.
  - The state's `providers` list gives each provider's `reserve` and `at_reserve`. Factory › Runs
    says `Anthropic is at its 90 % reserve` on a line on it, and the menu bar
    `Holding new runs: Claude at its 90% reserve, resets ~14:05`.
  - A running Claude agent only reports utilization once it passes its own warning threshold (seen
    at `0.75`); the usage read above reports it at any level.
  - It replaces `usage_limit.headroom_utilization`, which v0.0.1.998 moves to
    `providers.anthropic.reserve` when Symphony starts (TP-1535).
  - OpenCode Go (TP-1642): Symphony reads its usage from its usage API,
    `GET https://opencode.ai/inference/go/v1/usage` with `OPENCODE_API_KEY` as a bearer token: the
    5-hour (`five_hour`), weekly (`seven_day`) and monthly (`monthly`) windows, each with the share
    used and its reset. It reads at start, before a run on OpenCode Go starts and when one
    ends; there is no poller, and it only reads. The state shows the latest reading and starts no read.
    The windows show on OpenCode Go's Providers entry as Anthropic's do, and a window at or above
    `providers.opencode-go.reserve` holds it at its reserve the same way, a used-up window too. A
    read that fails (no key, a 401, a 403 for a key Go doesn't cover, no network) keeps the last
    windows, logs `Provider usage read failed; keeping the last windows provider=opencode-go
    reason=…` (no key only at debug level), and holds or fails no run.

- `providers.anthropic.base_url` (default `null`, Claude's own endpoint; else an `http://` or
  `https://` address, kept without a trailing slash): the endpoint claude reaches Anthropic at, a
  gateway or a stand-in model. Every Claude run on Anthropic gets it as `ANTHROPIC_BASE_URL` with
  its own sign-in, on this Mac and on hosts (the run spec's `agent.base_url`, which the runner gives
  Claude Code). A run on another provider keeps that provider's own endpoint. Factory › Providers ›
  Anthropic's Model endpoint sets it: written to the `symphony.yml` named in Settings once `symphony
  check` passes, or, with none, sent to Symphony (`POST /api/v1/control/providers/anthropic/base_url`
  with `base_url`, or null), which writes its own. Another provider's `base_url` is refused, naming
  the key.

**Project guides:**

- `prompts.include_project_guides` defaults to `true`. Set it to `false` to omit the injected
  `## Project conventions` prompt section. A prompt that ends in an output contract, such as the
  reviewer's verdict, gets the section above that contract, so the contract stays last.
- `prompts.project_guide_files: null` uses the runner default: `["CLAUDE.md"]` for Claude, `[]`
  for Codex. Codex keeps relying on native workspace `AGENTS.md` discovery unless an explicit list
  is configured.
- Explicit entries must be relative workspace paths and cannot contain `..`. Missing files are
  skipped. `@path` import lines are resolved recursively inside the workspace with size, depth, and
  file-count caps.
- `prompts.codex_stdio_soft_limit_bytes` defaults to `65536`. Codex first-turn prompts larger than
  this (in bytes) are replaced by a compact bootstrap prompt (see **Codex prompt transport** below).
  Lower it if SRT-sandboxed Codex sessions still hit app-server stdout transport failures; the value
  must be greater than `0`.

**Network access:**

| `permissions.network.mode` | Behavior |
| --- | --- |
| `allowlist` (default) | Codex sandbox network switch on, with a thread-level allow map: Symphony built-in dev domains + `allowed_domains` - `denied_domains`. |
| `open` | Codex sandbox network switch on without a Symphony-managed overlay (broad `networkAccess: true`). Rejected when SRT is enabled. |
| `block` | Codex sandbox network switch off (`networkAccess: false`). |

`denied_domains` always wins over built-in and user-provided `allowed_domains`.

On a host run (a Linux container or a macOS sandbox user), `allowed_domains` less `denied_domains`
is added to the run's allow list (see `repositories[].internet_access`), read at each dispatch;
`mode: block` adds none. The built-in dev domains are not sent: the host agent allows the model's
API, Symphony, GitHub and the registries of the manifest's runtimes by itself. Its proxy has no
deny list, so `denied_domains` only removes a host from what the repository adds; it does not block
one the host agent allows by itself.

#### Codex-specific: sandbox

These keys are Codex-only and use safer defaults when omitted:

| Key | Default | Notes |
| --- | --- | --- |
| `execution.permissions.approval_policy` | `{"reject":{"sandbox_approval":true,"rules":true,"mcp_elicitations":true}}` | String values supported by the local Codex schema: `untrusted`, `on-failure`, `on-request`, `auto_approve_all`. Object-form `reject` is the Codex default in Symphony. The wire value `never` is **not** supported here; use `auto_approve_all` for unattended mode. |
| `execution.permissions.filesystem.sandbox` | `workspace-write` | Supported values: `read-only`, `workspace-write`, `danger-full-access`. |
| `execution.permissions.filesystem.turn_policy` | `workspaceWrite` rooted at the issue workspace | When set explicitly, Symphony still ensures the issue workspace stays in `writableRoots`, and adds the `.git` directory plus Git's `--git-dir` and `--git-common-dir` (so branch/commit/fetch/push work for clones and linked worktrees). Other policy fields depend on the targeted Codex app-server version. |
| `execution.permissions.network.mode` | `allowlist` | See table above. |
| `execution.permissions.outer_sandbox.kind` | `none` | Optional outer SRT wrapper. |

Codex native `workspace-write` sandboxing is the default compatibility path. Symphony injects a
managed permission profile containing the sensitive read-deny list, but current Codex versions can
either fail shell execution when only that profile is used or drop it when legacy thread/turn
sandbox fields are sent. **Treat native Codex deny-list enforcement as best-effort** unless your
Codex version has been verified with a shell-execution probe. Use
`execution.permissions.outer_sandbox.kind: srt` when deny rules must be enforced while shell
commands remain available.

#### Codex-specific: `outer_sandbox: srt`

An optional outer-sandbox wrapper using `@anthropic-ai/sandbox-runtime`.

- `kind: srt` wraps the launch as
  `srt --settings <temp-settings.json> sh -c <prelude-and-codex-command-with-codex-config>`.
  It is supported on the `codex` harness only: with `kind: srt`, a run kind on another harness is a
  load error.
  The prelude rewrites localhost HTTP(S) proxy environment values to `127.0.0.1` and sets
  `SSL_CERT_FILE=/etc/ssl/cert.pem` only when it is unset.
- `command` defaults to `srt`; can be a shell-like string when a wrapper such as `mise exec -- srt`
  is needed.
- With SRT enabled, Symphony sends Codex an `externalSandbox` turn policy so SRT owns command
  sandbox enforcement (avoids nesting `sandbox-exec` inside `sandbox-exec`).
- With SRT enabled, Symphony keeps its implicit local MCP server on a managed Unix socket and
  grants SRT access only to that per-session socket directory through `network.allowUnixSockets`.
  The MCP server still requires the per-session token before accepting messages.
- Symphony prefers a managed Unix socket. If the OS denies that managed socket bind with `EPERM`,
  Symphony falls back to a random `127.0.0.1` loopback TCP port. Explicit socket paths remain
  strict and report the bind error.
- Managed socket dirs live under `SYMPHONY_MCP_SOCKET_ROOT` when set, otherwise under `/tmp` when
  Symphony can write there, otherwise under `TMPDIR` (for example a sandbox's `/tmp/claude-501`).
  Symphony logs the root it chose at startup. When `<root>/symphony-mcp-<id>/sock` would not fit
  the 104-byte Unix `sun_path` limit, the dir is named after a short hash of the session ID.
- Symphony emits `enableWeakerNestedSandbox: true` for Linux/Docker compatibility.
  `enable_weaker_network_isolation` maps directly to the same SRT setting; keep it `false`
  unless required.
- Symphony generates the temporary settings file from `execution.permissions.network`,
  `execution.permissions.filesystem.allow_read_paths`, the issue workspace, linked-worktree Git
  metadata roots, and the shared sensitive-path deny lists. The file is removed when the session
  stops.
- Shell startup files such as `~/.zshrc`, `~/.zshenv`, and `~/.bash_profile` are in both the
  read-deny and write-deny lists. For local SRT-wrapped Codex launches, Symphony disables shell
  startup files so the wrapper does not need profile access under SRT. Codex may still log a
  non-fatal PATH update warning when writes are blocked; Symphony does not grant access to silence
  that warning.
- `execution.permissions.network.mode: open` is **rejected** with SRT (no unrestricted domain
  wildcard). Use `allowlist` or `block`.
- **Local only:** remote SSH workers reject `kind: srt` because the temp settings file is
  generated on the orchestrator host.
- SRT wraps the entire Codex process tree, so it cannot distinguish Codex's own credential reads
  from commands launched beneath Codex. Treat this as an additional OS guardrail, not a complete
  credential isolation boundary.

Known issue: Codex app-server stdio can fail under SRT with
`codex_app_server_transport::transport::stdio: Failed to write to stdout: Resource temporarily unavailable (os error 35)`.
This has been observed around bursty/larger app-server protocol frames, often while SRT-wrapped
Codex is also logging network-side failures. Symphony drains stdout in a dedicated process and
compacts noisy notification fields after decoding, but it cannot compact or retry a frame that
Codex fails to write before Symphony receives it. For stability-sensitive runs, prefer disabling
SRT for Codex until Codex/SRT stdio behavior is hardened. Debug logs include `Codex stdout frame`
entries with raw byte counts, method, item type/status, and noisy-field byte counts to correlate
the last successfully received frames before a stdio write failure.

#### `execution.mcp`

Controls which MCP servers the agent can reach. Symphony always exposes its built-in `symphony`
MCP server; every other server is gated by this section.

| Key | Description |
| --- | --- |
| `inherit` (default `none`) | `none` ignores the host's own harness config. `allowlist` inherits servers named in `allowed_servers` (requires non-empty list). `all` inherits every host server except `symphony` - **Codex only**, rejected for Claude. |
| `allowed_servers` | Only meaningful with `inherit: allowlist`. Setting it with `none` or `all` is rejected. |
| `servers` | Map of `name` to declaration. Reserved name: `symphony`. |

Per-server declaration:

| Key | Type | Notes |
| --- | --- | --- |
| `transport` | string, default `stdio` | `stdio` \| `http` \| `sse`. **`http`/`sse` with `codex` in `harnesses` is rejected.** |
| `command`, `args`, `env` | strings / list / map | Required for `stdio`. `env` is a map of string keys/values. |
| `url`, `headers` | string / map | Required for `http` and `sse`. |
| `harnesses` | list, default `["claude", "codex", "opencode"]` | Restricts which harnesses the server is published to. `harnesses: ["claude"]` is the typical way to expose HTTP/SSE MCP to Claude without violating Codex's stdio invariant. |

**Env-var expansion** in `env` and `headers`: a value that is exactly `$NAME` (where `NAME` matches
`[A-Za-z_][A-Za-z0-9_]*`) is resolved from the orchestrator's environment at config-load time.
A set var substitutes the value; an empty var drops the entry; a missing var keeps the literal
`$NAME` (so misconfigurations surface at the MCP server's own startup), and Setup
(`GET /api/v1/setup`) reports it as a `secrets` error naming the key and the variable. Embedded
references (`"Bearer $TOKEN"`) are **not** expanded - use a whole-value reference or pre-compose
the literal.

**Harness-specific wiring:**

- **Codex:** Symphony writes a fresh `CODEX_HOME` per session containing a generated `config.toml`
  (symphony + inherited + declared servers) and a symlink to the operator's `~/.codex/auth.json`
  when present (skipped with a warning if missing). If the operator has a Codex
  `cloud-requirements-cache.json`, Symphony copies it into the temporary home so Codex can load
  workspace-managed policy requirements. If Codex refreshes that cache during the session, Symphony
  syncs the fresher copy back to the operator's Codex home before deleting the temporary home. The
  generated path is added to the sandbox filesystem deny-read list so the agent cannot read its own
  `auth.json`/`config.toml`/`AGENTS.md`/cloud requirements cache. Remote workers also receive a
  per-session `/tmp/symphony-codex-home-<id>` directory; Symphony tears both down at session stop.
- **Codex prompt transport:** when the fully rendered first-turn prompt is larger than Symphony's
  app-server stdio soft limit (`execution.prompts.codex_stdio_soft_limit_bytes`, default 65536),
  Symphony sends a compact bootstrap prompt instead. The compact
  prompt keeps the hard security rules and directs Codex to load issue details through scoped
  `linear_*` tools, preventing large echoed `userMessage` events from wedging the app-server
  stdout stream. Symphony also injects Codex-only guidance to run noisy validation commands
  through a log file and print only the exit status plus a short tail, reducing the chance that
  large `aggregatedOutput` events hit Codex app-server stdio write limits. Symphony also injects
  `tool_output_token_limit=4096` into Codex launches so completed command lifecycle payloads stay
  below the app-server's practical stdio frame size. During initialize, Symphony opts out of Codex
  `turn/diff/updated`, `item/commandExecution/outputDelta`, and `item/fileChange/outputDelta`
  notifications, whose aggregated diffs and streaming output can become too large for the stdio
  stream on broad changes. Symphony drains the app-server stdout port in a dedicated process before
  decoding and transcript/audit handling so slow event callbacks do not block the OS pipe. Executor
  sessions additionally opt out of `item/agentMessage/delta`; read-only reviewer sessions keep
  agent-message deltas enabled so reviewer JSON can still be reconstructed from streamed text.
  Terminal `item/completed` notifications remain enabled for command tracking, and Symphony
  compacts known noisy string fields before forwarding them to the transcript/audit pipeline.
  Linear comment create/update dynamic tools return compact acknowledgements rather than echoing
  full comment bodies back into Codex.
- **Codex remote workers:** `inherit: allowlist` and `inherit: all` are rejected (Symphony only
  reads the orchestrator's host config). Declare servers explicitly under `servers`.
- **Claude:** `inherit: allowlist` reads only the top-level `mcpServers` map in
  `~/.claude.json`. Plugin MCP (`~/.claude/plugins/*/.mcp.json`), project `.mcp.json`, and
  `.claude/settings.json` enable/disable semantics are excluded. Declare those servers explicitly
  when needed.
- **OpenCode:** each session's own config holds Symphony's server and the declared servers whose
  `harnesses` list has `opencode`. The operator's OpenCode config is never read.

### `runs`

What each kind of run starts with: its harness, the provider that serves its model, the model, and
optionally an effort, a small model and a command of its own. A cheap run (landing, a CI fix) need
not use the same model and effort as an implementation run.

```yaml
execution:
  harnesses:
    claude:
      command: claude --dangerously-skip-permissions --verbose
      small_model:
        anthropic: claude-haiku-4-5
        openrouter: anthropic/claude-haiku-4.5
    codex:
      command: codex --config model_reasoning_effort=high app-server

runs:
  default:
    harness: claude
    provider: anthropic
    model: claude-opus-5-5
    effort: medium
  implementation:
    fallbacks:
      - { model: claude-sonnet-5-5 }
      - { harness: codex, provider: openai, model: gpt-5.5 }
  landing: { model: claude-sonnet-5-5, effort: low }
  ci_fix: { provider: openrouter, model: deepseek/deepseek-flash }
  qa: { harness: codex, provider: openai, model: gpt-5.5 }

repositories:
  - key: web
    workflow: ./workflows/web.md
    runs:
      default: { effort: low }
      landing: { model: claude-haiku-4-5 }
```

**Entries:**

An entry is `default` or a run kind. Any other name is a load error, as is an unknown key in an
entry.

| Key | Values | Notes |
| --- | --- | --- |
| `harness` | `claude`, `codex`, `opencode` | The agent program that runs the session. |
| `provider` | `anthropic`, `openai`, `openrouter`, `opencode-go` | Who serves the model. It must be one the harness reaches. |
| `model` | string | The model id, as the provider names it. |
| `effort` | `low`, `medium`, `high`, `xhigh`, `max` | Optional. |
| `small_model` | string | Optional. The model for the harness's background calls on this entry's runs. |
| `command` | string | Optional, in a run kind's entry only. That kind's own command, in place of its harness's. It must not pass `--model` or `--effort`. |
| `fallbacks` | list | Optional. Alternatives for when the provider is held; see [Fallbacks](#fallbacks). |

**Run kinds:**

Symphony classifies each run when it dispatches it. The first match wins:

| Kind | The run |
| --- | --- |
| `epic_review` | A plan ticket whose sub-issues are all terminal: the epic review. |
| `landing` | A ticket in `Merging`. |
| `rework` | A ticket in `Rework`. |
| `code_review` | A ticket in `Code Review`: the Code Review run and its reviewer. |
| `qa` | A ticket in `QA`: the QA agent's run. |
| `epic_review` | A ticket in the epic review state. |
| `ci_fix` | A ticket in the CI fix state, or a continuation after red CI. |
| `review_feedback` | A continuation after PR review comments. |
| `implementation` | Everything else. |

`conductor` is a run kind no dispatch classifies to: it is the Conductor's short turn at a junction of
a ticket's life (see [`conductor`](#conductor)). `runs.conductor` picks its harness, provider, model,
effort and fallbacks like any kind's entry, falling back to `runs.default`; a strong model suits it.
It takes no step list under `phases`.

**Resolution:**

Each field resolves on its own, for the repository the issue is routed to. The first entry that
sets it wins:

1. `repositories[].runs.<kind>`
2. `repositories[].runs.default`
3. `runs.<kind>`
4. `runs.default`

Nothing is built in. Every run kind must resolve a `harness`, a `provider` and a `model`, or
`symphony.yml` does not load. `effort` is optional: with none set, the harness starts without one.
`command` is the exception: a run kind's own command is read from that kind's entries only, never
from `default`, and a run without one uses `execution.harnesses.<harness>.command`.

`WORKFLOW.md` front matter cannot set any of these. A per-repository choice goes under that
repository's `repositories[].runs`.

The kind and what it starts with are chosen once, when the run is dispatched, from the current
config: an edit applies to the next dispatch without a restart. Every continuation turn of a run
keeps its choice. A CI fix or review feedback re-activation is a new run with its own kind.

**Harnesses and providers:**

| Harness | Providers it reaches | Small model |
| --- | --- | --- |
| `claude` | `anthropic`, `openrouter`, `opencode-go` | Required |
| `codex` | `openai`, `opencode-go` | None |
| `opencode` | `opencode-go` | Required |

`claude` is the primary harness. `anthropic` is claude's own provider and `openai` is codex's own:
the harness signs in to it by itself, and Symphony passes no key. `openrouter` needs
`OPENROUTER_API_KEY` and `opencode-go` needs `OPENCODE_API_KEY`, both read from Symphony's own
environment. A provider that needs a key starts runs on the local host only, so it is a config
error with `workers.ssh_hosts`.

- Every `claude` run starts with `CLAUDE_CODE_FORK_SUBAGENT=0`: a run never forks itself. A fork
  is a copy of the session with its whole context, on the same model, so each of its calls reads
  that context again. A sub-agent started from a brief stays available.
- Every `claude` run (implementation, review, QA, Conductor, plan trace, on this host, on a worker
  and in a remote run's runner) starts with none of the operator's personal Claude context. Its
  argv carries `--setting-sources ""`, so no user, project or local settings file and none of the
  CLAUDE.md files they bring load, only Symphony's own `--settings` and `--mcp-config`. Its env
  carries `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`, so the operator's auto-memory
  (`~/.claude/projects/<repository>/memory/MEMORY.md`, which the CLI keys by git repository and so
  finds from every workspace of a repository the operator works in) never loads. The project's own
  instructions reach the run in its prompt (`prompts.include_project_guides`). Sign-in is
  untouched: the CLI keeps its own login, so the logged-in account's email still reaches the
  session as the CLI's account context.
- `claude` starts with `--model <model>` and, when an effort resolves, `--effort <effort>`,
  appended after Symphony's own flags. On `anthropic` Symphony sets no provider env. On
  `openrouter` it sets:
  - `ANTHROPIC_BASE_URL=https://openrouter.ai/api`;
  - `ANTHROPIC_AUTH_TOKEN=<OPENROUTER_API_KEY>`;
  - `ANTHROPIC_API_KEY=` (empty);
  - `CLAUDE_CODE_SUBAGENT_MODEL=<model>`, so subagents use the same model;
  - `ANTHROPIC_DEFAULT_SONNET_MODEL=<model>` and `ANTHROPIC_DEFAULT_OPUS_MODEL=<model>`, so Claude
    Code's model aliases use the same model instead of Anthropic's own ids, which OpenRouter does
    not know.

  In QA mode the base URL is the QA stub's instead (see [OpenRouter in QA](#qa-passes)). On
  `opencode-go` the env has the same shape, on
  `ANTHROPIC_BASE_URL=https://opencode.ai/inference/go/anthropic` with
  `ANTHROPIC_AUTH_TOKEN=<OPENCODE_API_KEY>`.
- `codex` gets the run's model and provider as `--config` overrides, spliced into its command
  before the `app-server` subcommand: `model="<model>"`, and on `opencode-go` also
  `model_provider=opencode-go` with the table entry
  `model_providers.opencode-go.base_url="https://opencode.ai/inference/go/openai/v1"`,
  `env_key="OPENCODE_API_KEY"`, `wire_api="responses"`. A run's `effort` is not applied on
  `codex`: set `model_reasoning_effort` in `execution.harnesses.codex.command`. Symphony logs a
  warning when a codex run starts with an effort set.
- `opencode` starts one `opencode run --format json` per turn with `--model <provider>/<model>`,
  and continues the session of the turn before with `--session`. OpenCode has no sandbox of its
  own, so each turn runs inside Symphony's: the same Seatbelt or bwrap confinement the
  verification dev server's build uses. It can write the workspace and the session's own folder
  only, and it reaches the network only through Symphony's allowlisting egress proxy: the
  provider's hosts and the ones `execution.permissions.network` allows. Each session has a home of
  its own, so the operator's OpenCode config, sign-ins and MCP servers never reach a run. Its
  config holds Symphony's tools and the `execution.mcp.servers` declared for `opencode`. Runs
  start on the local host only.

`opencode-go` serves the OpenCode Go subscription's models. Console serves the same model ids (the
[Go table](https://opencode.ai/docs/console/go), such as `kimi-k3` or `glm-5.3-flash`) over an
Anthropic-compatible and an OpenAI-compatible endpoint, so the model id is the same on every
harness.

- `OPENROUTER_API_KEY` (environment variable): the OpenRouter API key. It is never written to
  `symphony.yml` and reaches the agent only through the subprocess env, as
  `ANTHROPIC_AUTH_TOKEN`. When it is unset, an `openrouter` run fails before `claude` starts and
  logs `OpenRouter run cannot start: OPENROUTER_API_KEY is not set run_kind=<kind>`; retries work
  as for any other failed start. `symphony check` prints a warning naming the run kinds that use
  `openrouter` while the variable is unset.
- `OPENCODE_API_KEY` (environment variable): the OpenCode API key, from a Console workspace with a
  Go subscription. Like `OPENROUTER_API_KEY`, it is never written to `symphony.yml` and reaches the
  agent only through the subprocess env. When it is unset, an `opencode-go` run fails before the
  harness starts; `symphony check` warns naming the run kinds that use `opencode-go` while the
  variable is unset.

#### Small models

`claude` and `opencode` call a second, small model in the background (titles, summaries). A session
talks to one provider only, so that model must be named for the run's provider. The first one set
wins:

1. the run's `small_model`, resolved like any other field;
2. `execution.harnesses.<harness>.small_model.<provider>`.

A run on such a harness with neither is a load error. `codex` makes no such calls and needs none.

Titles and summaries are frequent, short calls, so a cheap model keeps them from billing at the
run's model's rate. With `claude`, Symphony passes the small model as
`ANTHROPIC_DEFAULT_HAIKU_MODEL` and `ANTHROPIC_SMALL_FAST_MODEL`, on every provider.

#### Fallbacks

`fallbacks` on an entry is an ordered list of alternatives for when its provider cannot take a new
run. Each one is a map that sets what differs from the entry's own choice: `harness`, `provider`,
`model`, `effort`, `small_model`.

- One that keeps the harness and the provider keeps the entry's model, small model and command
  unless it sets its own.
- One that changes the harness or the provider must name its `model`. Its small model is the one
  for its own harness and provider, and one that changes the harness takes that harness's command.
- A fallback cannot set `command` or `fallbacks`.
- Every fallback must resolve like any run: its harness must reach its provider, and have a
  command and, where it needs one, a small model.

A new run whose provider is held by a usage limit (**Usage limits** under
[`execution`](#execution)) starts on the first fallback
whose provider is free. It waits only when its own choice and every fallback are held, and then it
waits on its own choice. A continuation of a run in progress stays on its own choice.

The list is taken whole from the first entry that sets one, in the resolution order above: a
`fallbacks` list on `runs.landing` replaces the one on `runs.default` for landing runs.

#### Load errors

`symphony.yml` does not load, and `symphony check` reports the message, when an entry is wrong.
Each message names the key to edit. A repository's block is checked the same way and named
by its key (`repositories[web].runs.landing`).

| Cause | Message |
| --- | --- |
| A run kind resolves no harness, provider or model | ``runs.implementation resolves no harness; set `harness` there or in runs.default`` |
| An entry that is not `default` or a run kind | `runs.deploy is not a run kind; expected default or one of: implementation, rework, ...` |
| An unknown key in an entry | ``runs.default has unknown key `runtime`; expected any of: harness, provider, model, effort, small_model, command, fallbacks`` |
| An unknown harness, provider or effort | `repositories[web].runs.landing.effort must be one of: low, medium, high, xhigh, max` |
| A provider the harness does not reach | `runs.qa runs the codex harness on anthropic, which it cannot reach; codex runs on: openai, opencode-go` |
| A harness with no command | `runs.qa runs the claude harness, which has no command; set execution.harnesses.claude.command` |
| No small model for the run's provider | `runs.qa runs the claude harness on opencode-go with no small model for its background calls; set execution.harnesses.claude.small_model.opencode-go` |
| `command` in `default` | `runs.default.command is a run kind's own; a harness's command for every run is execution.harnesses.<harness>.command` |
| A command that passes a model or an effort | `execution.harnesses.claude.command must not pass --model; the run's entry sets the model and effort` |
| A fallback that changes the harness or provider with no model | ``runs.default.fallbacks[0] changes the harness or the provider, so it must set `model` `` |
| A provider that needs a key, with `workers.ssh_hosts` | `runs.landing.provider openrouter is not supported with workers.ssh_hosts; OpenRouter runs start on the local host only` |
| An `execution` setting the run's harness cannot do | `execution.mcp.inherit="all" is not supported on the claude harness; declare MCP servers explicitly (runs.implementation runs the claude harness)` |
| The old section | `` unknown symphony.yml key `agent` `` |

#### OpenRouter model checks

Symphony agents need tool use, so an OpenRouter model must list `tools` in `supported_parameters`
on OpenRouter's models API (`GET https://openrouter.ai/api/v1/models`, the QA stub's in QA mode,
read without the key and cached in process for an hour). When `OPENROUTER_API_KEY` is set,
`symphony check` asks that API for every run kind on `openrouter` and reports, naming the key that
set the model or effort (such as `runs.landing.model` or `repositories[api].runs.default.effort`):

- an error for a model id OpenRouter does not list, for example
  `` runs.landing.model: OpenRouter has no model `acme/typo` ``;
- an error for a model without `tools`, for example
  `` runs.landing.model: OpenRouter model `acme/chat-only` does not support tools; Symphony runs need tool use ``;
- an error for a small model OpenRouter does not list, for example
  `` execution.harnesses.claude.small_model.openrouter: OpenRouter has no model `acme/typo` ``. The
  small model needs no `tools`;
- a warning when `effort` is set for a model that does not list `reasoning`:
  `` runs.implementation.effort: OpenRouter model `acme/tools-only` does not support reasoning; its runs start without --effort xhigh ``.

When the API cannot be reached, `check` prints a warning and does not fail. Before an OpenRouter
run starts, Symphony looks the model up the same way: a model without `tools` fails the run before
`claude` starts and logs `OpenRouter run cannot start: model <id> does not support tools
run_kind=<kind>; set <key> to a model that lists tools`, where `<key>` is the model key `check`
names; a model without `reasoning` starts without `--effort` and logs a warning once per model. If
the lookup fails, or OpenRouter does not list the model, the run starts anyway and logs a warning,
so an OpenRouter outage does not block work.

#### Where a run's choice shows

- The run history record keeps `run_kind`, `model`, `effort` and `provider`, so do the run's
  `run.started` and `run.ended` events on the ticket's history (and the run's header in the
  ticket's timeline, whose summary names the model), and the dispatch log line shows
  `run_kind=… model=… effort=…` (`default` when no effort is set). A `review_feedback` dispatch
  also names the latest pending PR comment it answers: `trigger_comment_id=…
  trigger_comment_author=… trigger_comment="<first line>" pending_comments=<n>`. Code
  Review's reviewer runs inside the Code Review run, so that run's record also keeps
  `reviewer_profile` next to `reviewer_tokens`; other runs record no reviewer profile. A QA run's
  record keeps its own `run_kind: qa`, `model` and `effort`.
- The Mac app and the terminal status dashboard show the kind, model and effort of each
  running run (and its reviewer's, for a Code Review run) and of the recent runs.

### `pull_requests`

PR review polling, review-comment handling, CI polling, and learning capture.

```yaml
pull_requests:
  enabled: true
  poll_interval_ms: 30000
  auto_merge: true
  review_comments:
    rework_delay_minutes: 1
    stale_after_days: 7
    ignored_reviewers: []
    reply_after_addressing: true
    request_review_after_push: false
  checks:
    enabled: true
    log_excerpt_lines: 200
    retry_failed_once: true
    max_fix_attempts: 10
    landing_wait_timeout_ms: 1800000
  learnings:
    enabled: false
    provider: anthropic
    model: claude-haiku-4-5-20251001
    max_total_per_repo: 500
    max_per_run: 3
```

- `enabled: true` enables PR review polling.
- `enabled: false` keeps tracker-state-driven review behavior.
- `poll_interval_ms` is shared by PR review polling and CI polling when checks are enabled.
- PR polling runs the PR and CI watcher ([PR and CI decisions](pr-ci-decisions.md)): each poll it
  reads every watched ticket's PR, decides what its phase and PR call for, and acts. A PR that
  conflicts with its base branch sends the ticket to `CI Fix` with the conflict's context in the
  next prompt; the agent still owns the merge resolution. A ticket on a `Blocked` or `Needs
  Decision` hold is never moved by its PR: it waits for the hold to clear.
- `review_comments.ignored_reviewers` skips those accounts entirely. The Linear GitHub
  integration's linkback comment is always skipped: comments by `linear-code`, `linear-code[bot]`
  or `linear[bot]`, and any comment whose body starts with `<!-- linear-linkback -->`. Comments
  from the PR author and the current `gh` user still count as review feedback, so your own review comments on an
  agent PR send the issue back to work on the same PR. Symphony ends every PR comment it posts
  with a hidden `<!-- symphony:agent -->` marker and skips those.
- `checks.retry_failed_once` reruns the failed jobs of a red head once before a `CI Fix` run. Tests that
  fail for the first time on the pull request, none known to fail now and then, go to `CI Fix` first; they are
  rerun once only when that run changed nothing.
- `checks.max_fix_attempts` (default 10) is a backstop for the `CI Fix` runs sent for failed
  checks, not a budget. Once that many were sent for red heads, or 3 runs in a row met the same
  failure (the same check and first error line) whatever the count, the backstop stops them: it
  files a fix ticket for the failing check (self-heal component `ci:<check>`), or reuses the open
  one, and holds the ticket on it with a `Blocked` hold, in place, instead of asking anyone (D15).
  The hold clears by itself once the fix ticket is done, and the count restarts. Conflicts have no
  limit that asks: a conflict gets 3 fix runs whatever this says; back after those, the ticket waits
  on the open PRs that share its files, as a `Blocked` hold and Linear blocked-by links (D14), or
  goes to `Rework` when none does (D16). Both counts reset once the PR is green and conflict-free.
  See [When CI keeps failing](pr-ci-decisions.md#when-ci-keeps-failing) and
  [Competing PRs](pr-ci-decisions.md#competing-prs). `checks.escalate_to_state` is deprecated: it
  loads with a warning and does nothing.
- `checks.landing_wait_timeout_ms` bounds how long a `Merging` PR may stay `BLOCKED` by branch
  protection on a green head before a landing agent takes it over, and how long a landing run that
  ended on pending checks waits for its head to settle. In any phase it is also how long a head waits
  for a check its base branch requires before a person is asked whether to go on without it, and
  how long a head with no check at all waits for its first one when the base branch has workflows
  (a base without workflow files has no CI, which counts as green).
- `auto_merge` (default: `true`, needs `enabled: true`) lands `Merging` tickets with GitHub
  auto-merge instead of a landing agent, so they take no agent slot:
  - A ticket Symphony moves into `Merging` is looked at right away. A PR that is already `CLEAN`
    with green checks (or none) is squash-merged at once, before the base branch can move on and
    leave it behind; otherwise auto-merge takes it.
  - Symphony turns on auto-merge (squash, the PR title and body) once per PR head. GitHub merges it
    when the required checks pass, and Symphony moves the ticket to `Done` (or to the waiting state
    when started sub-tickets are open). When GitHub refuses auto-merge (the PR can already merge, no
    branch protection, or the repository doesn't allow it), the PR is squash-merged once it is
    green and can merge. A head that moved under the call is read again on the next poll.
  - A PR that is `BEHIND` the base branch gets one GitHub "Update branch" per head; CI runs on the
    merged code and auto-merge fires when it passes. The CI runs still going on the head it
    replaced are cancelled. A PR that waits for another to land first (see the landing order below)
    is updated once that one has landed. This branch upkeep is not a landing step: it runs for an
    open PR in every phase, whatever this setting says, whenever no run is working on the ticket
    and the ticket holds a slot (U1 in `docs/pr-ci-decisions.md`). A ticket without a slot is
    updated, rerun and fixed once it takes one.
  - A rerun of a red head's failed jobs leaves auto-merge on. A `CI Fix` run for the red head, or one
    for a merge conflict, turns auto-merge off before it starts: the fix goes back through review, and
    the ticket's return to `Merging` turns auto-merge back on. Auto-merge is never turned on while the
    PR conflicts. The audit log (`auto_merge_disabled`) and a ticket
    comment record it.
  - A failed `protected-paths-check` check holds the PR back even though the base branch doesn't require
    it: auto-merge goes off and the ticket waits in `Merging` on a Needs Decision hold, unless a
    decision on the ticket unlocks every protected path the PR changes. See
    [Security](security.md#what-blocks-the-merge).
  - A person's push to the PR while it is in `Merging` turns auto-merge off and sends the ticket back
    to `Code Review`: the approval covered the diff before that push.
  - A PR that stays `BLOCKED` by branch protection on a green head past
    `checks.landing_wait_timeout_ms` goes to the landing agent, with a comment on the ticket.
  - `/api/v1/state` (`auto_merge`) and the dashboard show each `Merging` PR, whether auto-merge is on
    and what the watcher decided, for example "Checks are running on PR #12: auto-merge lands it
    when they pass".
  - Landing order: when open PRs change the same files, each merge would reopen a conflict on the
    others. So Symphony reads the files of every open PR on each poll and lands PRs that share a
    file one after another: the ticket furthest along first (`Merging`, QA, Code Review, `Rework`; a
    ticket in `CI Fix` keeps the place of the state it returns to), then, of those equally far, the PRs
    that don't conflict with the base branch, then the one longest in its state. The others keep working, but get no conflict fix and no
    "Update branch" until the PR ahead of them lands; then each merges the base branch once, with
    its changes. A PR on a hold, or one whose state and head haven't moved for two hours, holds no
    one up. A PR that conflicts while one ahead shares its files,
    or whose conflict came back after its 3 fix runs while other open PRs share them, waits on them
    as a Linear blocked-by link and a `Blocked` hold ("Waiting on MT-1 to land: they change the
    same files (SPEC.md)"), which clears by itself once they land or leave the race; Symphony
    removes only the links it added. `/api/v1/state` lists the waits under `landing_waits`
    ("Lands after MT-1: they change the same files (lib/a.ex)"), the Mac app's ticket page shows
    them as Lands after, and the agent's first prompt names the open PRs that share files with its
    own, so it can stack on one instead. Nothing to configure.
  - Moving a ticket out of `Merging` to any state but `Done` (by hand in Linear, or with the
    Director's Undo) turns auto-merge off on the next poll, with a ticket comment and an
    `auto_merge_disabled` audit event (`reason: "left_merging"`), so the PR doesn't merge without
    the approval. Moving it back to `Merging` turns auto-merge on again.
  - Repository requirements: **Allow auto-merge** on (`allow_auto_merge`), and branch protection on
    the base branch with required status checks. Requiring branches to be up to date before merging
    (`strict`) is recommended, so GitHub never merges stale code; Symphony keeps the branch updated.
    **Allow squash merging** must be on. Every required check must report on every PR (a
    path-filtered required check that never runs keeps the PR `BLOCKED` until the fallback).

### `code_review`

Code Review's reviewer: the read-only agent the `Code Review` state runs on the pull request's
diff (see [`design/state-machine.md`](design/state-machine.md)).

```yaml
code_review:
  enabled: true
```

`enabled` is the section's only key. The reviewer's harness, provider, model, effort and command
are the `code_review` entry of [`runs`](#runs): `runs.code_review`, or the routed repository's
`repositories[].runs.code_review`. With `enabled: false` no reviewer
exists, so Symphony parks the repo's `Code Review` tickets with the reason recorded
(`code_review_reviewer_disabled`) and dispatches no run.

The reviewer reads the pull request's committed diff for code quality and bugs: correctness, tests
for new branches, error handling, and the repo's code rules from its `AGENTS.md` / `CLAUDE.md`. It
also judges the change against the ticket: each acceptance criterion, its scope and its intent, and
it follows the decisions a person recorded on the ticket. Its prompt tells it not to run the test
suite, coverage or Dialyzer, which CI runs. Checks are split by cost: agents run cheap, targeted
checks locally (format, compile, lint, the tests for the changed code; Symphony's own list is in
its `WORKFLOW.md`), and the full suite, coverage and Dialyzer run only in CI. An implementation run
writes its code, runs its checks and pushes; no reviewer runs before the push.

The reviewer's prompt carries the pull request's title and description, read once when the review
starts, beside the ticket and its plan, each written once; it says so when the ticket has no open pull
request, the description is empty or GitHub could not be read. It carries no line of the diff: it names
every changed file with its status, its added and removed lines and whether it is source, lock, generated or
binary, and gives the `git diff` command and the base commit that read the diff whole. With them come the
commit messages, the paths of the tests named after a changed file that the change does not touch, where the
functions it adds are used, and the evidence on the ticket's record.

The reviewer records its verdict with the `review_verdict` tool, whose input schema is the verdict
contract (`approve`, `request_changes` or `block`, findings with file, line range, quoted snippet,
summary and suggested fix, `comments`: notes that are not findings, as text, one to a line, and
`checks`: each check of the ticket's plan, by its id, stated proved or
not with the evidence). A verdict it cannot read is refused naming the argument, what was sent and what is
taken, with an example verdict, and logged whole. The tool refuses an `approve` while a check of the plan is unstated or stated
unproved, naming those checks, so a review cannot approve past a check it did not prove. The review
answers for every check but the ones a person waived and the ones QA proves (`qa_step`,
`design_match`). The same rule holds for a verdict read from the final message, and for a change
request Symphony would turn into an approval because all its findings were against recorded
decisions: with a check left open it stays a change request naming that check. A reviewer that ends its turn without calling it is read from
the JSON in its final message instead. Both are read leniently (`Approved`, `changes_requested`, a
line range `"12-15"`, a reversed pair), and a verdict Symphony still cannot read gets one repair
turn in the same session, with the error, before the review counts as inconclusive. A finding
whose quote cannot be found in the diff or the file is kept as a comment marked "could not be
placed" and the verdict stands; only a change request none of whose findings can be placed is
unverifiable.

The verdict also carries a `trace`: the path the change lives on (its `segments`) and what is missing
on it (its `gaps`, each major or minor). The tool refuses an `approve` with no trace or with a major
gap open. A major gap makes the verdict a change request even with no finding, since it may sit
outside the diff, where no finding can quote a line.

The reviewer judges the change on its own first: its prompt leaves out the Conductor's instructions,
and it has no `ticket_events` tool and none that read the pull request's comments. While an earlier
review's change request stands (nothing approved the change, QA did not judge it and the ticket was not restarted since), a second
turn of the same session is given what it asked for and marks each item `closed`, `partly` or
`open`; that turn's verdict is the review's, and one item still open keeps it from approving. The
fifth change request since the last approval, decision of the Director or Restart pauses the ticket on a
question instead of sending it to Rework again. Only picking its "Continue to QA" sends that head to QA;
an answer in other words gets it a new review.

The reviewer is told to read the whole change before it decides and to list every finding it would
block on in one verdict, so the rework run answers them together. A reviewer that runs out of time
or turns before reading every changed file names them in the verdict's `unread_files`, and the
review counts as inconclusive (`review_incomplete`) and runs again, rather than approving or
blocking on part of the change. A change request records its number of findings on its verdict; on
a pull request reviewed before, Symphony compares each finding's lines with the last reviewed head
and marks a finding on lines that did not change since as "missed earlier", in the findings comment
and on the verdict. The Mac app's ticket page shows both counts on the verdict's row
("3 findings · 1 missed earlier").

`/api/v1/state` counts inconclusive Code Review runs per cause
(`counts.review_inconclusive`), and the Mac app's ticket page shows the cause on the run's row.

The pre-push reviewer that used to review an implementation run's commits before its first push
is removed. A `symphony.yml` that still has `pre_push_review:` is [migrated](#renamed-keys-are-migrated)
to `code_review` at start.

### `auto_review`

The QA agent's settings: the agent the `QA` state runs on the PR head, beside its CI (see
[`design/state-machine.md`](design/state-machine.md)), and its epic review runs on the base branch.
The block keeps its name from the retired `Auto Review` state, which bundled the CI wait, a QA pass
and the acceptance gate; that state and the gate are gone.

Every QA pass runs on a host: Symphony runs the pass's guards on its own clone of the repository at
the pull request's head (no workspace, `before_run` hook or dev server on the Mac), then sends it
to a host the repository's manifest (`.symphony/manifest.yml`) places it on, and applies the verdict
when the run ends. A repository with no manifest holds the pass ("No manifest"). The runner starts
the app environment of each product with one (`products[].app`) and the agent drives them through
the `ui_*` tools; with none, the agent checks the change from the host's shell. A usage limit that
ended the run's agent holds the ticket, never as a block. These settings still shape the pass (its
playbooks, its agent's turns). The products'
`app.services` (names of the manifest's `services`, such as `postgres` or `redis`) start as
containers beside the run's sandbox on a Linux host, each reachable at its name and port:
`postgres:5432` with no password, its image the service's `version` as a tag (`latest` when none).
For a QA pass the host starts only the images the manifest names this way, whatever the run's code asks for.
In a code run no service starts by itself but what its apps and tests need. Before an app starts
(`ui_start_app`), in a coding, rework or QA run, the `app.services` of the product and of what it
connects to start, as the manifest of the run's own checkout says them then, unless they run already:
a branch that makes its API need `redis` has it at the next start. One that cannot start is answered
by name with its own error. Before a test runner of the
manifest runs (`run_tests`, or the Changed tests step), the services it needs start, unless they run already.
They are the ones its entry names in `services` (`services: [postgres]`; `[]` for none), else every service
`required_by` the stage `tests`; `before` and the tests have their variables. The tests start from a clean
place, as in CI: they have their own database (`tests`) on the server the app uses too, their own Redis
database (1) and their own bucket (`tests`), so an app the agent opened, and its QA seed, never show in them. A
server with no such places (`rabbitmq`, `nats`, any other image) is the same for both. One that cannot start is
reported by name with its own error, as no result of the tests. The manifest's `services` are the catalogue, and the
run's agent also reads it with the `services` tool and starts the one its work needs with
`start_service` (a declared name, a known name such as `redis`, or a Docker Hub image). The
service runs beside the sandbox until the run ends, its address is in the environment of the run's
commands (`REDIS_URL`, `DATABASE_URL`, ...), and the ticket's record shows it (`service.started`).
The Conductor attaches the services a ticket's plan needs when it plans the ticket; the ticket's
runs then start with them already running.
`file-storage` gives a run the server, variables and bucket (`files`, and `tests` for the tests) a deploy gives, with throwaway
data and public test keys. `minio` starts the same server on port 9000 with the keys
`minioadmin`/`minioadmin`, no variables and no bucket; name `minio/minio` with a version for MinIO itself.
Each service holds half a CPU and 512 MB of the run's slot and a process limit; too many for that
share half the slot evenly, each at least 0.1 CPU and 64 MB (a slot too small for them starts
none). The sandbox keeps what they leave, at least half the slot, while they run and gets its
whole slot back after, even when a service never started. A missing
image is pulled first (up to 10 minutes) and the run waits up to 3 minutes for each to run, to be
healthy when its image declares a healthcheck, and to answer on the port it listens on inside its
container: its image's own for a service Symphony names (`5432`, `6379`, ...), else the service's
`port` in the manifest, which is the container's port, not a host port mapping. A service past
either bound, or one that exits, is reported as an environment fault naming it (and the port that
did not answer). A macOS host starts none, so a product that needs
them is reported as an environment fault there. A pass that ends blocked on what the host could
not give it self-heals: an app that built but did not start files a `dev_server` fix
ticket in the repository, an adapter, service or host fault (or an app still running there once the pass closed; one no one could check is only noted on the ticket) a `qa_environment` one in Symphony,
and a missing grant or secret (`app.secrets` the run holds no value for) asks a person once,
naming it. A change whose own code does not build there (an `app.prepare` step or an `app.builds`
entry that exits non-zero) is not the environment's: the pass fails to `Rework` with the command,
its exit status and the end of its output.

A build is made once per source tree. An `app.builds` entry's `artifact` and an `app.prepare` step's
`artifacts` name what a build leaves, relative to the repository root: asked for again on the same
sources, platform and tools, by a later step, pass or run of the ticket, it is put back instead of
run. The sources are the workspace as it is, uncommitted changes included and ignored files left out.
A step that names nothing it leaves runs each time, so never name any on one that migrates or seeds.
Three more keys are optional:

- `inputs`: the only paths the build is made from, so a change elsewhere takes the build already
  made. A path that feeds it and is missing here gives a stale build: when unsure, leave the key out.
- `input_env`: the variables its result depends on, such as a build number. The step's own `env` is
  always among them.
- `keep`: the compiler's own folders (`.build`, `target`), which are no part of the sources.

```yaml
app:
  prepare:
    - run: pnpm build
      artifacts: [apps/web/dist, apps/api/dist]
      source: package.json scripts.build
```

While a coding run goes on, each new commit's builds, those of the clients its changes reach, are made
in the background, in a copy of the workspace set to that commit, so the QA pass after it finds them
made. They take the run's turn for a heavy step on the host.

A step of a GitHub workflow has the same on Symphony's runners, as a command. There the builds are
shared by the repository's jobs, and a `--keep` folder is saved per branch, so a build of changed
sources compiles the change alone:

```sh
symphony-build --artifact dist --keep node_modules/.cache -- pnpm build
```

With no `--artifact`, a command that must run each time, such as the tests, runs on what its compiler
kept: `symphony-build --keep .build -- swift test`.

`symphony-build --help` lists its options. The builds stay on the ticket's own disk, or on the
repository's cache disk for GitHub jobs; one not used for 14 days goes, and sooner while the disk has
less than 20 GB free.

```yaml
auto_review:
  max_turns: 20
  timeout_ms: 1800000
  skip_globs: []
  playbooks: {}
```

`auto_review.worker_host` (the QA VM a `macos_app` pass ran in over SSH) and `auto_review.android`
(the Mac's emulator) are removed: QA runs on Symphony's hosts, and a product's emulator is the
manifest's. Symphony drops both from the file when it starts (see
[Renamed keys are migrated](#renamed-keys-are-migrated)).

The QA agent's harness, provider, model, effort and command are the `qa` entry of
[`runs`](#runs): `runs.qa`, or the routed repository's `repositories[].runs.qa`.

The old Auto Review keys still load, each with one deprecation warning per config naming what
replaced it, and do nothing: `enabled`, `state` (the `QA` state's name is `issues.states.qa`),
`max_concurrent` (QA runs take agent slots), `max_fix_attempts` (a QA fail returns the ticket to
`Rework` on the same PR) and `run_on`. They leave the schema once the deprecation window ends. No
ticket can enter the `Auto Review` state any more; one still sitting there is named in an error at
startup, for a person to move it on by hand.

#### QA passes

A QA pass is one agent session given its playbooks, unless `phases.qa.stepped` is on and the pass
runs one playbook with a step list (the `cli` playbook may run beside it): then Symphony walks the
list, step by step (see
[Stepped QA passes](#stepped-qa-passes)).

Before any agent runs, Symphony decides whether the PR needs QA and which playbooks apply:

| Signal | Result |
| --- | --- |
| `qa:skip` label | skipped |
| `qa:<kind>` label (for example `qa:cli`) | that playbook runs |
| the change reaches a client on the repository's map | the playbook of each reached client's platform runs, one pass per client and platform |
| `## User walkthrough` in the ticket | `cli` playbook runs |
| a custom playbook's `paths` changed | that playbook runs |
| no map, or a changed file the map does not own | every enabled playbook runs |
| nothing else (docs, tests, `skip_globs`, a catalog alone, a part no client reaches) | skipped (internal changes rely on tests and Code Review) |

What a change reaches is read from the repository's map (`.symphony/manifest.yml`): each changed
file's owning part, every part that uses, runs in or catalogs it, and every part with a connection
to one, so a server change reaches the clients that call it. A built-in playbook drives the
clients on its platform (`cli` a client on no platform, `macos_app` `macos`, `android_app`
`android`, `web` `web`); its `paths` are ignored. The catalogs that show a reached part on a
pass's platform are that pass's instrument, all of them; a catalog is never a pass's subject. The
reach is recorded on the ticket's timeline ("The change reaches ..."). A change reaching several
clients or platforms gets one QA run per pass, each placed by its platform, its verdict on the
timeline ("QA pass on mac-app on macos: fail"); the ticket's verdict is the worst of them, naming
its pass, and a rerun runs every pass again.

A ticket with a plan is never skipped while its plan holds an open check only QA proves (`proof:
qa` or `design`, of any kind): the plan asked for the pass, so a `qa:skip` label or a docs-only
change does not skip it, and every enabled playbook runs. QA walks each such check, a check that
is not of kind `qa` from its statement.

The `cli` playbook builds the CLI, runs the walkthrough commands with
throwaway config and state under `$TMPDIR`, and attaches a command transcript. A CLI pass
typically costs 1–4 minutes and 50–150k tokens.

The QA agent (`runs.qa`) runs in the ticket's sandbox on a host, on the runner's clone at the PR
head (the run's branch is `qa/<identifier>`). It can read the issue, its parent and the PR; the
evidence it keeps reaches Symphony with the run's reports. It cannot move the issue, comment
or write to GitHub. The session stops at `timeout_ms`, `max_turns`,
or `execution.limits.tokens_per_issue`.

The QA agent records its verdict with the `qa_verdict` tool, offered to QA passes (and epic
reviews) only, as its last act. Its input schema is the verdict contract: `pass`, `fail` or
`blocked`, the steps, `findings` (each with the step, the viewport, what was expected, what
happened and the evidence, rendered to one line of the report's `### Findings`), a `reason` for a
block, and `needs_person`, `needs_dev_server`, `covered_by` and `scope` as before. The call is the
verdict, recorded the moment it arrives: a pass whose agent then ends its turn without a word
still has it, and the QA report and the rework run read its findings. A verdict the tool cannot
read comes back with the error, so the agent fixes it and calls again. It is read leniently
(`PASS`, `failed`, a single finding object instead of a list). An agent that ends its turn without
the call is read from the JSON in its final message instead, for one release. A turn with neither
gets one follow-up turn in the same session asking for the `qa_verdict` call, and the QA report
notes "verdict after 1 follow-up". When that follow-up comes back empty (the agent process
exited, or its turn was finalised with no answer), the pass runs again once in the same run, as
the same attempt: the log says `qa_verdict_missing: ... retrying the pass as the same attempt`, no
blocked attempt is spent, and the report notes "pass run again once after a missing verdict". A
pass that misses its verdict again is `blocked` as before.

**The design QA judges a UI against.** A plan keeps its Screens document and `screens.html` on
the parent, so a QA pass (and an epic review) reads more than the ticket's own documents:
`linear_get_document` lists and reads, read-only, the documents the parent's runs created as well
(listed under `parentDocuments`); any other issue's documents stay refused, and writing stays
limited to the ticket's own. Every other run reads only its own issue's documents. Before the agent
starts, Symphony downloads the HTML files and images attached to the ticket and to its parent (only
files on `uploads.linear.app`, the newest attachment of each title, up to 20 per issue and 20 MB
per file) into `design/` in the pass's temp folder, and the prompt names each file's path, or says
none is attached. A file it cannot download is logged and left out. The prompt names where the
design comes from, in order: the ticket's and the parent's Screens documents and HTML screens, then
the documents the repository's manifest declares (`design_documents`, each by its path and what it
covers, as the head's manifest has them). For a repository that declares none, the prompt says so and
names what stands in: the app's existing screens and, when the map has a catalog, its changed stories.

QA never runs the test suite, `make all`, coverage or Dialyzer: CI runs them on the PR head
beside the pass and gates the merge, so the prompt and every built-in playbook tell the agent to rely on CI and to build
only what it needs to use the change. The epic review judges a criterion that asks for tests,
coverage or CI to pass by CI's runs on the base branch head it tests, read with `gh run list` where
the sandbox allows `gh`, else through GitHub's public API: green runs make the step `pass` with the
run URLs, a failed run makes it `fail` naming the failing job and the run (so it is filed as a gap),
and it is `skipped` only when no run can be read or a run is still in progress. Symphony waits for
CI before it dispatches the epic review: while a workflow run on the head of the base branch is
unfinished, the epic is not dispatched. It is paused on that commit with a reason that names the
branch, the commit and the workflows still running ("Waiting for CI on main at <commit>: release,
macos still running"), listed under `dispatch_skipped` with that line, and no run starts. The
completion of the last of those runs, as GitHub's `workflow_run` or `check_suite` delivery tells
Symphony, lifts the pause and dispatches the review at once; the dispatch reads the base branch
again, so a branch that moved on to a commit with CI still going makes the epic wait on that commit.
At boot the waits are checked once, so an epic whose CI finished while Symphony was stopped is
dispatched; `Unblock` lets the epic go before CI finishes. A run still unfinished after two hours is
not waited on, and nothing the check can't read (no GitHub repository, a failed read) is either.
Should CI start between that check and the run, the review starts again a minute later, without a
verdict or a retry attempt, and these restarts don't count as a dispatch loop. That wait on one
commit is bounded: once it has lasted an hour, Symphony starts the review no more and
puts the epic on a `Blocked` hold whose reason names the commit and the workflows still running; the
Inbox lists it, and `Unblock` starts the wait again from zero. The public API is
`api.github.com`, which is not in the built-in network allowlist; add it to
`execution.permissions.network.allowed_domains` for the fallback to work.

A commit whose runs finished with a failed one is not judged at once: Symphony reruns the failed
jobs of each failed run once per commit (`gh run rerun <id> --failed`, as the PR watcher reruns a
red PR head before CI Fix) and waits for the rerun the same way, the hour starting again. A run
green on its rerun is a flake: Symphony records a `ci_flake` signal on the epic with the commit, the
runs and the failed job and test names it read before the rerun, files nothing, and the review
judges a green commit. A run red again is judged as before, and its follow-up quotes the second
failure's log. The review's report names what the rerun found in its `ci_rerun` pre-check. A commit
is never rerun twice: the rerun is recorded on the epic before it is made, and a review that cannot
record it does not rerun.

**One follow-up per defect.** The epic review's agent names, for each failing step, the defect it
rests on (`"defect"` in its answer: a few words saying what is broken). Steps that fail for the same
cause carry the same defect, matched without regard to case or surrounding spaces, and a plan-level
step that fails only because a design-check step failed names that step's defect. Symphony files one
follow-up per defect: titled `Epic review fails: <defect>`, its description lists every step that
rests on it, each with its details and evidence, and its acceptance criteria list every one of those
steps, so the next review marks them. A failing step that names no defect is a follow-up of its own,
titled after the step. A defect's follow-up answers to every `gap` label of its steps and waits on
what any of them waits on, except on one another.

**Which steps QA walks.** Each step of a `## User walkthrough` is proved in one place
([ADR 0003](adr/0003-automated-tests-first-qa-last-resort.md)), and three parties share the work:

- the person writing the ticket describes the user's flow in plain steps, each with `Expected:`,
  and names no test and no check;
- the implementer, who writes the tests, records the test that proves each step a test of the PR
  covers through the `linear_record_walkthrough_proofs` tool, which records each proof as an
  `evidence` event on the ticket's history and refuses a check name, a step the walkthrough lacks
  and a step its author ended with `Proved by: QA`;
- CI runs the tests on the pull request, and the merge waits for CI.

**A test proof is complete when it is recorded, and CI gates the merge.** This is the one rule for
every walkthrough step and every plan check a test proves: that the test is there is the proof, a proof naming a test Symphony cannot find is refused when it is recorded (below), and CI runs
the test on the pull request, where a red check blocks the merge and comes back by itself. Nothing
in between reads CI for a proof: a QA pass neither waits for nor reads the pull request's checks on
a proof's account.

The ticket's history is the only source of a step's proof: nothing reads a `Proved by:` line from
the description. A step an event proves is proved by that test (the latest event of the step
wins), named as the code or `mix test` names it: a test file (`test/foo_test.exs`), a test or
scenario name (`does X`), a describe plus a test name (`foo/1 does X`), or a file and a name
(`test/foo_test.exs: does X`). QA does not walk it: the QA pass reads the proved steps from the
events alone and hands them to the agent as proved, named with their tests, and the report lists
each under `### Pre-checks` as `proved` with its test. A proof recorded in the older form
`<check> › <test>` is read as proved by the test; the check name in it changes nothing. QA walks
every other step.

When a proof is recorded, Symphony looks for its test in the run's checkout and refuses one it
cannot find (`SymphonyElixir.QaPreCheck.missing_test/3`): a part with a `/` (or a file name such as
`check_test.exs`, with or without a `:line`) must be a tracked file or folder, and any other part,
such as a test or scenario name, must appear in the tracked files, within the file named before it
when there is one (`test/foo_test.exs › "does X"`, `test/foo_test.exs: does X` or
`test/foo_test.exs does X`). A part that opens with a file the rest is not in is also read as one
name, so a test named `WORKFLOW.md front matter cannot set the agent` is found. A name is found as
text (a test name or a describe alone) or as ExUnit's full test name, the describe and the test
joined by a space, as `mix test` prints it (with its leading `test ` and trailing `(Module)` too),
though the two sit on different lines, or as a Swift test's class plus method. In the JavaScript or
TypeScript file a proof names, the name Vitest or Jest prints for a parameterized test (`it.each`) is
found by its title, each placeholder (`%s`, `$name`) standing for any text. A name found nowhere
is refused naming the file it narrowed to (or the checkout) and the forms tried.

Symphony shows the proofs in the description as a block it renders from the events, one
`- Step 1 · Proved by: …` line per proved step between
`<!-- symphony:proofs:start -->` and `<!-- symphony:proofs:end -->` at the end of the walkthrough,
in the pause projector's description pass. The walkthrough ends at the next heading or at the
summary block's marker (or the marker of a Decisions section an older description still carries), so a write of those blocks keeps the proofs; the rest of the description stays as the person wrote
it. A `Proved by: QA` the author wrote stays in their step's text and keeps an implementer's proof
off that step. `SymphonyElixir.Walkthrough` reads the walkthrough into steps, and the QA prompt
lists the proved steps and the steps to walk when an event proves at least one. The `macos_app`
playbook's live server is asked for only by a plan's QA check QA walks: one a recorded test proves
asks for nothing.

First the QA run brings its workspace to the PR's current head (GitHub's `refs/pull/<number>/head`),
so a branch that upkeep updated after the approve is judged at its new head. It uses the rule every
review, QA and landing run shares (`SymphonyElixir.WorkspaceSync`, recorded as a `workspace.synced`
event): the newest of the workspace's head, the PR's head and a run's recorded unpushed head wins,
unpushed work is pushed first, the workspace is reset only when it holds no local change and no
commit the PR lacks, and a workspace with either is `blocked` naming it.

The instructions that write walkthroughs (the plan pipeline, new issues filed during a
run, and the ticket templates) ask for plain steps that name no test and no check. A step that needs
an environment QA lacks (a signed build, a device, real credentials) is an acceptance criterion
asking for an automated harness; a judgment by sight, or a step that needs a QA tool, ends with
`Proved by: QA`. A plan never puts one journey both in a sub-ticket's walkthrough and in an
end-to-end ticket: the end-to-end ticket owns it. The implementation instructions (the feature
ticket type, the start, execution and rework steps) have the implementer plan a test for every step
code can drive and record each with `linear_record_walkthrough_proofs` before the code step ends, once its test is written,
naming only tests in its PR.

**OpenRouter in QA.** QA never uses a real, paid OpenRouter or OpenCode Go key. OpenRouter flows (Test
connection on the macOS app's provider pages, OpenRouter's model list on Factory › Runs, `symphony check` on an `openrouter`
profile, an OpenRouter run) are tested against a stub OpenRouter, `SymphonyElixir.OpenRouter.Stub`,
which listens on `127.0.0.1` only and answers with canned data:

| Request | Answer |
| --- | --- |
| `GET /api/v1/key` | for the key `sk-or-v1-symphony-qa-stub`, the label `Symphony QA stub`, $1.25 used of a $10.00 limit, $8.75 left; any other key or none gets a 401, so the provider page says the key is rejected |
| `GET /api/opencode-go/v1/models` | OpenCode Go's models list for Test connection on its provider page: `kimi-k3` and `symphony-qa-go` for the same valid key; any other key or none gets a 401 |
| `GET /api/opencode-go/v1/usage` | OpenCode Go's usage in its usage API's shape, for the same valid key: the 5 hours (`rolling`) at 30 % resetting in 2 hours, the week at 92 % in 3 days, the month at 55 % in 20 days, all `ok`; any other key or none gets a 401. Symphony reads it in QA mode in place of OpenCode Go's, and the live QA server (`scripts/qa-server-start.sh`) runs a stub beside it with `OPENCODE_API_KEY` set to the stub's key and a `0.9` reserve for OpenCode Go and OpenCode Go as every kind of run's fallback, so it is in use and held at its reserve |
| `GET /api/v1/models` | `symphony-qa/reasoning-tools` (tools and reasoning), `symphony-qa/tools-only` (tools, no reasoning) and `symphony-qa/no-tools` (no tools) |
| `POST /api/v1/messages` | with the valid key, a canned Anthropic message (JSON, or SSE when the request streams) naming the model it was asked for |

It logs each request (method, path, model, whether the key was accepted), never the key. The
Mac app product's app environment in Symphony's own manifest starts one on port 4100 and points the
app at it (`SYMPHONY_QA_OPENROUTER_URL`); the live QA server (`scripts/qa-server-start.sh`) runs
another beside it. The `cli` playbook starts
one with `symphony openrouter-stub [--port <port>]`, which prints its URL and the variables to export.

Symphony and the app use the stub only in QA mode: `SYMPHONY_QA_OPENROUTER_URL` (the stub's API
base, such as `http://127.0.0.1:4100/api`) counts only while `SYMPHONY_BAR_QA_ROOT` is set too, and
only for an `http` or `https` URL on a loopback host (`127.0.0.1`, `localhost`, `::1`). Otherwise a
run, `symphony check` and the app always talk to `https://openrouter.ai`, whatever the environment
says, so a stray variable cannot send a key to another host. Checks against the real API with a
real key (a real model list, a real run) are manual: a person runs them by hand, with a cheap
model, outside QA.

An agent cannot change the agent-protected paths (`WORKFLOW.md`, `symphony.yml`, `.agents/skills`, the
project `.claude` settings, hooks and skills, `mise.toml`, `.tool-versions`, `.github` (CI
workflows and actions, `CODEOWNERS`, dependabot), `config/settings_ui_exempt.yml`): its sandbox denies the
writes and the `protected-paths-check` CI job fails a PR whose own commits touch them. The executor hands
a criterion that only such a change can meet to a person, in a sub-issue or a follow-up ticket
named in a `note` on the ticket's record. The PR QA prompt lists these paths, and the agent marks such a handed-off
criterion `skipped` with the follow-up ticket's identifier instead of failing the PR on it. Without
a hand-off it is still `fail`, and a criterion a change elsewhere could meet (under `docs/`, in
`README.md`) is never skipped this way. The epic review still fails a missing change to these
paths, since it tests the merged result.

Every pass rewrites one `## Symphony QA Report` comment on the issue and records a run with `kind: "qa"`, its tokens and wall time in the
run store, which the dashboard's run history shows. The comment and its pictures are published beside the
ticket's move, which does not wait for them. The `QA` state applies the verdict; see
[`design/state-machine.md`](design/state-machine.md):

| Verdict | What it means | What happens |
| --- | --- | --- |
| `pass` | every step behaved as the ticket describes, at the QA target | `Merging` |
| `pass` with `scope: none` | the change has nothing on screen to judge: neither the diff nor the ticket names a walkthrough step or a screen, by the agent's answer or by the QA policy (below) | `Merging` with the reason in the report, but only when the pass started the app (a `ui_start_app` that succeeded; in a stepped pass, its build step passed and its launch step started the app and found it healthy), so the merge still waits on the app starting; without it it is `inconclusive` |
| `fail` | a step shows a defect in the change | `Rework` |
| `inconclusive` | the QA run itself fell short, such as a `scope: none` pass that never started the app or whose app did not check healthy | QA runs once more on the same change, then the ticket pauses in `QA` on a Needs Decision hold. Nothing in the environment is broken, so no fix ticket is filed. With the Conductor's `after_qa_blocked` junction on, its turn routes the pass first (below) |
| `blocked` | the pass could not test the change | retried once on the same change, then: the self-heal lane when the host raised the block itself (a fault of its UI adapter, a service, the host, or the project's app that built but did not start), when only a person can clear it (`needs_person`, an access hold), or when the agent named the open ticket that covers it (`covered_by`) or the project's missing dev server (`needs_dev_server`, unless the repository rules a dev server out: below); a block whose only open steps are `unprovable` (below) asks a person at once; any other block (the agent's own account, a crash, the token limit, a check that never finished) pauses the ticket in `QA` on a Needs Decision hold instead of filing a fix ticket for a problem nothing names; with the Conductor's `after_qa_blocked` junction on, such a block takes the Conductor's turn first (below) |

**Steps QA cannot prove here.** A step can need what no playbook of the pass gives: the running app
on a pass the diff did not select the app's playbook for (a server-only fix whose walkthrough
watches the Mac app), or the project's own server on a repository that rules a dev server out
(below). Such a step can neither pass nor be repaired, so the agent marks it `unprovable` with the
reason, and the report lists it as **unprovable** with that reason. The prompt names the enabled playbooks the
diff did not select, so the agent knows which steps fall there; a `qa:<kind>` label on the ticket
selects the playbook instead. Only a pass whose prompt offered the status (an enabled playbook the
diff did not select, or a server the repository rules out for this pass) reads it: on any other
pass an `unprovable` step is the agent's own block, reported `blocked` and retried as one. A step
Symphony marked itself before any session of a stepped pass (see
[Stepped QA passes](#stepped-qa-passes)) keeps `unprovable` on every pass. The pass
is then decided by the other steps, the steps a recorded test proves and CI:

| The other steps | The pass |
| --- | --- |
| one is `blocked`, or the block names its own cause (`needs_person`, `covered_by`, `needs_dev_server`, a QA tool's own failure, a pass a QA screen too small for the target window limited) | `blocked`, as before |
| one fails | `fail` → `Rework` |
| one passes, or a recorded test proves a step | `pass` → `Merging`, the report naming each unprovable step and its reason |
| none is left | `blocked` with no retry and no fix ticket: the ticket pauses in `QA` on the "QA could not finish" Needs Decision hold at once, with its three options and **Merge without a QA result** recommended |

A pass's retries count the passes in a row that reached no result on the ticket's current change:
since its last implementation or rework run ended, whatever head each judged, so a merge of the base
branch into the pull request starts no new count (a block on CI spends none).

Picking an option of that hold is all the person does; Symphony makes the move. **Run QA again**
clears the hold and QA runs once more on the same change. It is the recommended option until the
person picked it on the current change and QA ended the same way after it; from then on **Send it
back to Rework** is. **Send it back to Rework** moves the
ticket to `Rework`. **Merge without a QA result** records a `qa` verdict `skip` (skipped by
decision) on the change QA judged and moves the ticket to `Merging`, where it merges on its review
and CI alone. The move is made before the hold clears, so QA never starts again in between, and
no hand move is needed or kept.

The QA policy gives a pass `scope: none` up front when a `macos_app` pass is selected (by a
`qa:macos_app` label) although no changed path matches any selected playbook's `paths`, and the
ticket has no `## User walkthrough`: the agent is told that building and launching the app are the
whole check.

A groomed ticket's plan can spare the `macos_app` pass a path match started. When the plan says
nothing on screen changes (its layers hold neither `screen` nor `gallery`), holds no check QA
proves (a `qa_step` or `design_match` check, open or closed) and the pass is not asked live, a changed Swift
file alone does not start the pass: the decision is a skip, with the reason "the plan says nothing
on screen changes and has no QA or design check, so there is nothing for QA to judge". A
`qa:macos_app` label still runs it, a plan that says something is on screen still gets its pass,
and another selected playbook (`cli`, `android_app`, `web`) runs alone. A ticket with no plan is
decided by its paths, as before.

`playbooks` overrides playbooks per kind, and adds kinds of your own with `paths` and `prompt`:

```yaml
auto_review:
  playbooks:
    cli:
      paths: ["bin/**", "lib/my_app/cli.ex"]
    api:
      paths: ["api/**"]
      prompt: |
        ### Playbook: api
        Call the changed endpoints with curl and check the responses.
```

Set `enabled: false` on a kind to turn it off.

A QA pass starts no server from `verification.dev_server`: it runs on a host, where the runner
starts the app environment of the manifest's products (`products[].app`, with its `services`), so
a project's own server QA needs is described there. A `macos_app` pass counts as having the server
when the manifest's macOS product needs another product (`app.needs`). A playbook that still sets
`dev_server` or `live` is refused (see [Renamed keys are migrated](#renamed-keys-are-migrated)).

The repository's `.symphony/manifest.yml` says which app playbooks it has: `macos_app`, `android_app`
and `web`, each on when a part with an `app` (not a catalog) runs on that platform. Nothing in
`symphony.yml` turns one on for a repository whose manifest has no such app: a website never gets a
Mac app's instructions, and the `QA selection` log line says "the repository's manifest has no app on
macos". `enabled: false` still turns one off. Only a repository with no manifest is read from the
settings: `macos_app` needs `build` and `app`, `android_app` needs `build`, and `web` needs
`verification.enabled: true` and `verification.dev_server.start_cmd`; the log line names the one
missing. `verification.dev_server` also starts the server for each agent run on Symphony's host (see
[`verification`](#verification)).

The QA agent never stands in for the system under test: a stand-in it serves replaces only an
outside service (a paid AI service, real credentials, a third-party API). When the project's own
server cannot build or start, the steps that need it are `blocked`, never judged against a stub
the agent wrote. When they are blocked because the pass had no dev server at all, the agent says
so (`needs_dev_server`), and the self-heal fix ticket lands in the project's own repository, asking
it to add the server to the app product's `app.needs`.

A repository that sets `verification.dev_server` but keeps `verification.enabled: false` has ruled
that repair out: its server exists and
must not start on the Symphony host, where every agent run would start it inside its sandbox. On such a repository, a pass none of whose
playbooks runs the server (a server-only diff that selects only `cli`) files no fix ticket for a
`needs_dev_server` block and sets no hold: the steps it blocked become `unprovable` with the
repository's reason, and the
pass is decided by the rest, as above. A pass whose playbook runs the server itself (a `macos_app`
pass the plan marks live whose app the manifest gives a server, or `web`) has it: its prompt never calls the server unprovable, and its
`needs_dev_server` block gets the fix ticket as before. A repository without
`verification.dev_server`, or with verification on, still gets the fix
ticket.

A repository's `WORKFLOW.md` can set `auto_review.playbooks` too, for settings that differ per
repository, such as a build command or trigger paths. It is the only `auto_review` key allowed
there; any other one fails the repository's workflow with an error pointing at `symphony.yml`.
For that repository's QA passes (and epic reviews), each kind is merged over
`symphony.yml`'s `auto_review.playbooks` key by key, and the repository's value wins:

```yaml
# symphony.yml
auto_review:
  playbooks:
    macos_app:
      build: make -C macos app
      app: macos/build/App.app
```

```md
---
# the repository's WORKFLOW.md
auto_review:
  playbooks:
    macos_app:
      paths: ["macos/Sources/**"]
---
```

That repository's `macos_app` playbook builds with `make -C macos app` and triggers on
`macos/Sources/**`; other repositories keep the default paths. A kind only one repository sets
(`api` above, say) exists only for that repository.

Each QA pass re-reads the repository's `WORKFLOW.md` from its base branch first, after a
`git fetch origin` when `fetch_before_dispatch` is on, so a playbook merged since the last
dispatch applies to the next pass. Each QA decision, at Code Review's approve and again when the
QA state runs, logs its selection at info level in one line:

```text
QA selection issue_id=… issue_identifier=MOT-32 sha=… decision=run playbooks=android_app not_selected="cli: not triggered; macos_app: needs `auto_review.playbooks.macos_app.build`, `auto_review.playbooks.macos_app.app`; web: needs `verification.enabled`"
```

`not_selected` names each playbook that did not run: `not triggered` when none of its paths
changed, otherwise the setting it is missing or `enabled: false`.

#### The retired acceptance gate's escalation rules

The acceptance gate is retired, and `auto_review.acceptance_gate` is deprecated: every key in it
loads with a warning. Its agent settings (`runtime`, `command`, `model`, `effort`, `max_turns`,
`timeout_ms`, `max_concurrent`) and `escalate.inconclusive_limit` do nothing. `mode` only sets a repo's `manual_review` when the
repo sets none. Its `escalate` rules (and a `repositories[].acceptance_gate.escalate` override) are
still read, by Code Review, until the block is removed. Each rule's new home:

| Rule | Home |
| --- | --- |
| `labels` (an escalation label) | Needs Decision hold on an approved Code Review |
| `ticket_patterns` | Needs Decision hold on an approved Code Review |
| `paths` | informs the Code Review reviewer; asks a person on approval with `on_match.paths: ask` |
| `diff_patterns` | informs the Code Review reviewer, or asks (`on_match.diff_patterns`) |
| `dependencies` | informs the Code Review reviewer, or asks (`on_match.dependencies`) |
| `max_changed_lines` | informs the Code Review reviewer, or asks (`on_match.max_changed_lines`); `size_counts: added` leaves removed lines out |
| `busy_files` | informs the Code Review reviewer, or asks (`on_match.busy_files`) |
| `inconclusive_limit` | dropped: Code Review retries an inconclusive review twice, then asks a person |
| the gate's `settings_ui` rule | dropped: CI's `mix settings.ui_coverage` fails such a PR |

The built-in lists stay in force, and a configured list adds to them; only
`escalate.ticket_patterns_builtin: false` drops the built-in `ticket_patterns`. `escalate.on_match`
and `escalate.size_counts` are set in the global block only; Settings → Code Review in the macOS app
sets both. See
[`docs/acceptance_gate.md`](acceptance_gate.md) for the rules' syntax.

#### Web app QA

The built-in `web` playbook tests a web app in a headless browser on a host. It is on when the
repository's manifest has a part with an `app` on `web`, and runs when the change reaches that part
(force it with a `qa:web` label).

A picture of a page, an element or a component is taken at twice the page's pixels, as on a Retina
display, and its file says so (144 pixels an inch): a 1440x900 window's picture shows at 1440x900,
sharp. No setting and no call chooses it.

A `catalog` of kind `storybook` or `url` is a part with its own `app`. The runner starts it by itself
when `ui_catalog_list`, `ui_catalog_draw` or `ui_open` with a component asks for it: the site does not
have to run. `ui_catalog_list` answers the Storybook's components and states from its own index,
`ui_catalog_draw` takes a list of `entries` and answers each one's picture or its error, and an
address with `{appearance}` in its `url_template` is asked for it. On such an entry `ui_appearance` opens it
again at the address of the appearance asked for, in the same window, since switching the browser's colour
scheme does not change what its address says; an address without it is switched as any page is. A step about the catalog as the page it
is (its list, its toolbar, a story opened by hand) is walked in the catalog itself: `ui_start_app` starts it by
its name in the site's place, once the site is stopped, and a stepped pass does so for each step whose brief names it as its
`product`. The plan is told which catalogs there are.

A `web` pass runs on a host, never on the Mac. When the repository's `.symphony/manifest.yml`
declares the product's `app` (how to build, start and check it), QA goes to a host
(`SymphonyElixir.RemoteRuns.QaPass`): `ui_start_app` starts that app environment in the pass's
sandbox, the `web-playwright` adapter drives a browser on it, and the agent uses the `ui_*` tools
(`ui_open`, `ui_look`, `ui_find`, `ui_click`, `ui_type`, `ui_wait_for`, `ui_resize`,
`ui_appearance`, `ui_logs`, and for forms and pages that need them `ui_select`, `ui_upload`,
`ui_dialog`, `ui_tabs` and `ui_open` with `back`). The agent follows the ticket's `## User walkthrough` (or the changed
pages), keeps a `ui_look` picture per step and reports the console in a last `console output`
step. A console error from the changed page fails the step. `ui_logs` answers at most about 20 KB, the
errors and warnings first, then the newest entries of each source, and counts what it left out by level
and source; `level`, `source` and `text` narrow it, and `all: true` answers every entry
(`SymphonyElixir.Runner.UiLogs`).

A repository with no manifest holds the pass ("No manifest"). The old Playwright MCP server and the
`auto_review.playbooks.web.browser_mcp` setting are gone; a file that still sets `browser_mcp`
loads, and the key is ignored.

#### macOS app QA

The built-in `macos_app` playbook tests a macOS app by starting it and using it the way a user
would, on a macOS host: the manifest's product says how to build and start it (`app`, with
`prepare`, `start` and `builds`) and how to drive it (`ui.adapter: macos-appium`, Appium's Mac2
driver, and `ui.target.bundle_id`). On the host the agent's sandbox user cannot reach the desktop,
so the host agent runs the adapter as `symphony-desktop` in a desktop session, holding the host's
desktop lock for the whole pass (`host_agent/internal/desktop`); the runner talks to it through its
sandbox's socket. The agent drives the app through the `ui_*` tools (`ui_start_app` with the
`settings` the product's `ui.launch_settings` allows, `ui_look`, `ui_find`, `ui_click`, `ui_type`,
`ui_resize`, `ui_appearance`, `ui_menu_bar`, `ui_write_workspace_file`, `ui_install`, `ui_relaunch`,
`ui_update_feed` and the others), and the gallery's entries through `ui_catalog_list` and
`ui_catalog_draw` when the product declares a `catalog`. An entry is opened (`ui_open` with its
`component` and `state`) in the `window` and `appearance` the call names, and drawn at the `width` and
`appearance` it names, a size by the name the app declares or in px: none has a default, and a call
without one is refused with what there is to choose from. A component or a state may be written as the code
names it (`PageBand`, `WithLead`): when one listed entry has that name but for case, spaces, dashes and
underscores (`pageband`, `with-lead`), it is that entry, and the answer says the listed name. A catalog with `draw_args`, of an app with
its own `ui.target.build`, is listed and drawn by that build's program, with no app started and no window
opened. One whose `launch_args` hold `{request}` is a gallery that stays open: each entry is shown in the
gallery that runs, which is an app of its own and can be open beside the product's. A tool the adapter does not offer answers
`gap`, reported with the pass and never a finding.

Every size, frame and distance the tools take or answer is in px, the unit the app is laid out in (a
Mac's point, a browser's CSS px, Android's dp), so a design's value is compared as it is. Density is
apart: a picture keeps the screen's full resolution, its `frame` is in px, and `pixel_density` and
`picture_size` say what the file holds (a 1440×900 window on a screen of density 2 is a 2880×1800 file).
A crop too small to read is drawn magnified where the platform can (web): with enough pixels a px for its
longer side to reach about 400 pixels, at most 16 a px, which `pixel_density` says.

Whoever starts the app says at what size: `ui_start_app` requires `window`, the name of a size the
product declares (`ui.<platform>.window_sizes`) or `{width, height}` in px, for a macOS or web app, and
`settings.appearance` when the product declares one. There is no default: a call without is refused
before anything starts, with the declared sizes. An agent is told what a start takes before its first one:
`ui_places` answers it for each product with no app started (`start`: the window's sizes, the launch settings with
the values each takes, which of them must be named, and an example call), as the workspace's manifest has it then,
and a coding run's prompt lists the same for each web product. The answer's `window` is the size the window has, and
`window_asked` and `window_note` say so when it could not take the one asked.

A picture says what it shows, and there is no default: `ui_look` takes it in `target`, and an action
that answers the view it left in `look`. `window` is the app as a user sees it, `crop` one region
(`crop`: `x`, `y`, `width`, `height`), `screen` everything on the screen. A call that names none, or a
region that is none, is refused before anything is done, with the choices and a call that works. On
macOS a window's picture grows to hold the sheets, popovers and menus open on it, and the answer's
`not_shown` names what the app has open outside it. A platform that cannot tell the window from the
screen says so in its `capabilities.json` (`ui_look.window`, `ui_look.screen`).

A `ui_find` nothing matches is answered, not failed: `elements` is empty and `none` says so, with the names on
the screen most like the one asked for, so a check that something is gone reads as one. It fails when nothing was
searched: no app started, a refused argument, a `within` that names no element, or an adapter that failed. A
click on an element that is not there, and a wait for one that never shows, fail as they did.

A `text` is found in what an element says, as a part of it and in any case, the whole one first. When no element's
text has it, it is looked for in the names, the whole one first: `{"role": "row", "text": "licen"}` finds the row
named by its cells, which has no text of its own. A click and a wait take it the same.

The answer of a look, or of an action's `look`, brings its picture with it, so the agent sees it in the same
call: the adapter's `preview` (the same frame at one pixel a px), else the picture itself when its longer
side is at most 1568 pixels. A larger one with no preview is a path to read. The element tree holds what
the app shows, and of a crop what is inside its region.

The playbook is on when `symphony.yml` (or the repository's `WORKFLOW.md`) names `build` and
`app`:

```yaml
auto_review:
  playbooks:
    macos_app:
      build: make -C macos qa-app         # turns the playbook on; the manifest's product builds the app
      app: macos/build/Symphony.app
      # paths: ["macos/Sources/**"]       # optional, default: Swift, Info.plist, xib, storyboard, xcassets
```

| Key | Default | Does |
| --- | --- | --- |
| `build`, `app` | none (required) | turn the playbook on. The app a pass drives is the one the manifest's product builds and starts; neither command runs |
| `paths` | Swift, `Info.plist`, xib, storyboard, xcassets | the changed paths that select the playbook |

No setting holds the window's size or the appearance QA opens the app in, and neither has a default:
whoever opens the app names them. Each QA check of a plan carries its own (`setting.window`,
`setting.appearance`), from the `window_sizes` and the `appearance` launch setting the client declares in
`.symphony/manifest.yml`, and Symphony refuses a plan whose new check names none, listing what the app
declares. The pass's QA target, where Symphony opens the app when no check says, is its first check's, or
else the size the app itself opens at: its `minimum` when it declares one, else the first of its
`window_sizes`, in the order the manifest lists them. Nothing else is put in. When checks written before this
rule leave a size or an appearance the app has unnamed, QA takes no host: the pass ends `blocked` with the
checks and what the app declares, and the Conductor's turn after it writes the plan again and runs QA again,
once; a second time Symphony asks a person. A pass with no check to walk opens the app to see that it starts:
what no one names is left to the app, as when a person opens it, and the step's output says so. The Component
Gallery is then drawn in every appearance the app declares. It is drawn at the target's size when a check
names one; when none does, at the app's `minimum`, or, for an app that declares no `minimum` (a responsive
site with a `desktop` and a `phone`), at every size it declares, each picture carrying its size's name
(`button-default-phone-1.png`). An app that declares no size at all has the comparison refused, with what to
declare. `window_width`, `window_height` and `appearance` are removed from a file that still sets them.

A QA pass is told what its app can be opened in from the manifest alone. Its plan, each session that drives
the app and the single session's prompt list the launch settings the app declares
(`ui.<platform>.launch_settings`), each with its description and the values it takes, and the sizes its window
is made for (`window_sizes`), with the one it opens at when no check names a size. An app that declares no launch settings is said to have none: its briefs name
none, and it is started without `settings`. The fixtures in the checkout, whether the pass runs the live
server, and the check's `source` are said only of an app that has the choice: one that declares
`environment`, or a setting that takes a folder. A verdict's step names `fixture` or `live` as its `environment` for
such an app, and `host` for any other. The instructions the QA steps read (`priv/qa_steps/`) name no
product's settings.

A launch setting's value sets what its platform takes at launch: variables (`env`, macOS), launch arguments
(`arguments`, macOS and Android), the path the first page opens (`route`, web) and what the page's local storage
holds before it loads (`local_storage`, web: each key with its value). A manifest that gives a platform another's
is refused when it is read.

The `appearance` setting says how the app takes light and dark:

- `values: {light: {}, dark: {}}`: the app follows the system's. `ui_start_app` starts it with the system in the
  one asked for, and `ui_appearance` switches the system's under the running app (the desktop's, the browser's
  `prefers-color-scheme`, the device's night mode).
- values that set `local_storage` (web): the app keeps its own in its page's storage, whatever the system prefers.
  `ui_start_app` puts it there before the first page loads. `ui_appearance` stores what the value says, removes a
  key only the other value stores, and loads the page the tab is on again; its answer says so (`reloaded`), and
  comes once the page has drawn. The page is loaded in the other appearance too, and the two pictures of a freshly
  loaded page are compared: a page that does not read the declared key fails with `app_not_redrawn`, however far
  it was scrolled, and what it stored before is put back. The browser's `prefers-color-scheme` is left as it is.

```yaml
launch_settings:
  appearance:
    description: Light or dark, as the reader chose it; light by default, whatever the system prefers
    values:
      light: {}
      dark: {local_storage: {theme: dark}}
```

An app that declares no `appearance` is switched by the system's, and one that does not draw it again fails with
`app_not_redrawn`, which says that its manifest declares none. The entries of a catalog are drawn in the appearance
their address or the browser's `prefers-color-scheme` says, never by a stored one.

The Director's **Settings → Project server** shows the project's server as one group: a control for each
`verification.dev_server` key. A pass on a host starts the app with its product's `app.env` and the
chosen `launch_settings`; the playbook's `dev_server_port` and `launch_env` are removed from a file
that still sets them.
`requires` and `build_timeout_ms`, which only the retired Mac QA host read, and
`wide_pass_width` and `wide_pass_height`, the sizes of the separate wide pass QA ran before
TP-1595, are removed from a `symphony.yml` that still sets them (see
[Renamed keys are migrated](#renamed-keys-are-migrated)).

##### The QA-mode contract in agent prompts

A repository whose workflow enables the `macos_app` or `android_app` playbook gets one short
section in the managed context of its implementation, rework and CI-fix runs, and in its QA
prompt: "QA mode, what Symphony's driver gives the app". It names the QA-mode variables the app
reads (`SYMPHONY_BAR_QA_ROOT`, `SYMPHONY_BAR_QA_API_FIXTURES`) and that it must follow the system's light and
dark. The names come from `SymphonyElixir.QaModeContract`; `symphony
workflow preview --repo <key>` shows it.

##### Two environments: fixtures and a live server

An app whose manifest declares the choice can be judged in two environments. The **fixtures**: the app reads a state from
committed files (the Director's `api_fixtures`, its QA mode), the fast way to judge how it draws
that state. A **live server**: the project's own server, with seeded data, for a step whose point
is the round trip through it (press Decide and the Inbox row goes; pause a repository and its
tickets stop starting). On a host both are the manifest's: the server is a product with an `app`
of its own, the Mac app's `app.needs` starts it first, and the Mac app's `ui.launch_settings` names
the choice (`environment: fixture` or `live`, with the fixture set, appearance and start page),
which the agent passes to `ui_start_app`. The Conductor reads which folders of fixtures a client takes on the
map (`fixture_folders`, from its launch settings); a check of a client that lists none is set to `live`, its own server.
The map it reads also lists the tools QA has on each platform (`qa_tools`), so that a plan gives what none of them can do, such
as slowing the network, to a test and not to a QA check.

A pass is live when the ticket's plan has a QA check that QA still walks (not waived, and no
recorded test proves it) whose `setting` names the live server (`source: live`). No word in a step
and no changed path makes a pass live. A `qa:live` label makes it live, and a `qa:fixture` label
never does (it wins over `qa:live`). The same rule selects the `macos_app` playbook when no changed
path matches its own `paths`: a server-only change whose plan sets a QA check on the live server
gets a pass of the app. The QA report's header has an **App environments** line with its reason, so
a wrong choice can be corrected with a label. A step whose state no committed fixture has is a
finding, so a fixture is committed for the next pass.

Symphony's own repository declares both in `.symphony/manifest.yml`: the `Symphony server`
product starts `scripts/qa-server-start.sh` on port 8090 (seeded, with a fixed loopback control
token), and `Symphony.app` starts the OpenRouter stub and reads its fixtures from
`macos/Tests/Fixtures/director-app`, or the server with `environment: live`.

#### The seed and the fixtures are checked before QA

Before a ticket enters QA, Symphony checks that the pull request's head holds the state each QA
check of the plan is walked on. It reads the plan's data only: each QA check QA still walks, its
`walked_on` paths (each `present`, held already, or `added`, added by this change) and the
`fixture` directory of its `setting`, and it reads those paths with git on the head, under the QA
seed (`priv/qa_seed/`) and the committed fixtures (`macos/Tests/Fixtures/...`). A check's state is
missing when a path does not exist on the head, is an empty file or a directory of empty files, or
is marked `added`, the pull request does not change it against its merge base and the head does
not hold it. An `added` path the head already holds was named `added` by mistake: it is held,
Symphony writes the plan's next version with that entry `present` (a version of its own, which
never holds the merge as a rewrite would) and a note on the ticket's history, and the ticket goes
on to QA with no `Rework`. The check runs
where a Code Review approve would move the ticket into QA, and again when a QA pass would start on
a head it has not passed on, for a ticket that reached QA another way. It is recorded on the
ticket's history as a step (`qa_state`) bound to the head, with each check, each path and whether
the head holds it. When state is missing the ticket goes to `Rework` at once, with no host or
session taken, and a finding per check names the check and each missing path, which the rework run
reads with the open findings. A QA check with no `walked_on` and no `setting` (a plan written
before them) is not judged; a ticket with no plan, no QA check left to walk, or a change QA skips
gets no check; and a head that cannot be read goes on to QA, the step saying why. No setting turns
it on or off, and it adds no file to the repository.

#### The signed release pair

The QA app is signed ad hoc and embeds no update key, so it refuses every update. For steps about
what the app shows once an update installed, or once a failed one was rolled back, a product
declares the signed release pair among its `app.builds` and its updater's variables as
`ui.target.update` (`feed_url_env`, `relaunch_env`); the agent installs and relaunches it with
`ui_install`, `ui_relaunch` and `ui_update_feed`. That the install works is the `macos-ci` check's
to prove (XCUITest's update, restart and rollback test); QA only judges by sight what the app shows
afterwards.

#### The app's own reports

A macOS app with a QA mode that writes its own reports into a folder declares it as
`ui.target.qa_root`: the variable the app reads the folder from (`env`), its element report in it
(`element_report`, `{pid}` its process id) and its request logs (`request_logs`, one JSON line a
request). The adapter makes the folder and sets that variable at each start, and reads the report for
`ui_look`'s `app_report` and the logs for `ui_requests`. A product that declares none gets no such
variable, and those two answer that they are not available for it. Symphony.app declares
`SYMPHONY_BAR_QA_ROOT`, `elements/{pid}.json` and `api-requests.jsonl`, `api-reads.jsonl`.

QA needs `pull_requests.enabled: true` and `pull_requests.checks.enabled: true`: the `QA` run only
dispatches on the PR and CI watcher's decision ([rule R27](pr-ci-decisions.md)).

#### Android app QA

The built-in `android_app` playbook tests an Android app on an emulator in the run's sandbox:
the manifest's product names the app (`app`, its `builds`, and its package, `ui.android.app_id`) and the
`android-appium` adapter drives it through the `ui_*` tools. It starts the activity the launcher
opens; an app whose package declares several for the launcher (a debug build that carries
LeakCanary) names its own as `ui.android.target.app_activity`. A QA run of a manifest with an Android
product goes to a host whose sandboxes offer `android-emulator`: a Linux host VM with KVM on a
Windows PC's Hyper-V first, then one on OrbStack, then a macOS host with Hypervisor.framework
(`RepoManifest.placement/3`, from the pass's platform: a pass of another client on the same
repository goes where that client runs); with none the ticket's status says no host has what its run needs.
The playbook is on when a repository names `build`:

```md
---
# the app repository's WORKFLOW.md
auto_review:
  playbooks:
    android_app:
      build: ./gradlew :app:assembleDebug   # turns the playbook on
      # paths: ["app/src/main/**"]          # optional, default below
---
```

It triggers on `**/*.kt`, `**/*.java`, `**/AndroidManifest.xml`, `**/src/main/res/**`,
`**/*.gradle.kts` and `**/*.gradle`, and a `qa:android_app` label forces it. A change only under
`**/src/test/**` or `**/src/androidTest/**` counts as tests and is skipped.
`auto_review.playbooks.android_app.apk_path`, `apk_paths` and `application_ids`, and
`auto_review.android` (the Mac's emulator), are removed: the manifest's product names the app, and
Symphony drops them from the file when it starts.

### `issue_gate`

Optional pre-dispatch clarity gate.

```yaml
issue_gate:
  enabled: true
  provider: anthropic
  model: claude-haiku-4-5-20251001
  pass_threshold: 6
  clarification_floor: 4
  max_clarification_rounds: 2
  on_error: pass
```

The gate is disabled by default. `pass_threshold` replaces the old `min_score` spelling.

The model scores clarity, scope, ambiguity, and sandbox dependency. A user-facing issue without a
`## User walkthrough` section (numbered steps, each with the expected visible result) scores lower; see
[Writing tickets](../README.md#writing-tickets).

A score from `clarification_floor` up to `pass_threshold` holds the ticket for clarification, up to
`max_clarification_rounds` rounds. Each round asks the gate's questions as a Question in the
Director's Inbox and posts them as a comment on the ticket. Answer with Decide, in your own words
or by an option ("Start it as it is" lets the ticket through, "Move it to Backlog" parks it), or
reply under the comment in Linear. Either way the gate scores the ticket again with the answer, and
the ticket starts once it passes. A scoring that ends the round withdraws the open Question.

### `dashboard`

Live dashboard and status snapshot settings.

```yaml
dashboard:
  enabled: true
  host: 127.0.0.1
  port: 0
  refresh_ms: 1000
  render_interval_ms: 16
  snapshot_publish_ms: 500
  transcript_buffer_size: 200
```

CLI `--host` and `--port` override these listener settings.

`enabled` switches only the terminal dashboard Symphony draws on its own output. The HTTP API and the
control plane stay up when it is `false`. Symphony also skips the terminal dashboard when
its output isn't a terminal (a file or a pipe). `symphony dashboard [--url <control url>]` draws the same
view in another terminal by polling `GET /api/v1/state?format=terminal&columns=<n>` on the control plane.

Symphony serves no web dashboard: its UI is the Mac app, which reads the JSON API. The filtered
audit stream (NDJSON) is available from `/api/v1/audit`, and each day's chain verification from
`/api/v1/audit/verify?date=YYYY-MM-DD` (see SPEC §13.8.2). Per-issue transcripts are available in
the Mac app and as JSON at
`/api/v1/repos/<repo_key>/issues/<issue_identifier>/transcript` (or
`/api/v1/issues/<issue_identifier>/transcript` for the default repository), a finished ticket's too.

**Control plane.** CLI commands (`mix symphony.pause`, `symphony.resume`, `symphony.stop`,
`symphony.pr`) reach the running daemon over a loopback HTTP control plane on the dashboard port.
Discovery is automatic: on start the daemon writes `<state-root>/control_url` and a bearer token to
`<state-root>/control_token` (both `0600`). Override either with `SYMPHONY_CONTROL_URL` or
`SYMPHONY_CONTROL_TOKEN` for remote setups (e.g. when the daemon is reverse-proxied).

**Pause one repository** (`POST /api/v1/control/repos/<repo_key>/pause`, with an optional
`reason`) stops dispatch for that configured repository alone, and
`POST /api/v1/control/repos/<repo_key>/resume` starts it again on the next tick. Its tickets keep
their Linear states: each candidate is listed under `dispatch_skipped` as `the repository is paused
by you since <time>: <reason>`, and a ticket that is running finishes its run and is not dispatched
again until the resume. Other repositories dispatch as before. The pause is the Director's reason on
the repository's pause, kept in the run store, so it survives a restart; each call writes a
`repository_paused` or `repository_resumed` audit record, and a repository Symphony isn't configured
with answers 404. The PR watcher keeps watching a paused repository's pull requests: landing a pull
request that was already approved, with GitHub auto-merge, is not a dispatch. The state payload lists
every configured repository under `repositories` with its `pause` (null when not paused) and derives
`all_repositories_paused`, which is not Symphony's own `pause`; a ticket's payload carries
`repository_paused`.

**Pause one provider** (`POST /api/v1/control/providers/<provider>/pause`, no reason) stops new runs
on that provider (`anthropic`, `openai`, `openrouter`, `opencode-go`), and
`POST /api/v1/control/providers/<provider>/resume` starts them again at once. A run that works on the
provider is not stopped. A new run whose first choice is on the paused provider starts on its first
fallback (`runs.<kind>.fallbacks`) whose provider can take it, exactly as when a usage limit holds
the provider; a continuation stays on its own choice and waits. A ticket with no free fallback is
listed under `dispatch_skipped` with rule `provider_pause` and its `provider`, and reads "Waiting:
you paused Anthropic". Landing runs wait too, as under a reached usage limit,
and a PR run (`POST /api/v1/control/dispatch_pr`) on the paused provider is refused with 409
`provider_paused`, naming it. Resume sends the waiting runs on without waiting for a poll. The pause is kept in the run store, so
it survives a restart; each call writes a `provider_paused` or `provider_resumed` audit record and
answers the provider, its name and its `pause` (null once resumed); a provider no harness reaches
answers 404 `provider_not_found`.

**Stop** (`POST /api/v1/control/stop`, `mix symphony.stop`, the Director's Stop Run) ends one
ticket's run and leaves its Linear state as it is, but the ticket is not dispatched again: Symphony's
copy of it still reads the old state until a poll, so the stop pauses it on a reason that waits on
you, lists it under `dispatch_skipped` with the reason's text (`Stopped by you at <time>. Unblock runs
it again; Restart starts it over from main.`), and asks for a poll at once. The pause is in the run
store (it survives a restart); beside it the stop sets a `Blocked` hold of type `operator_stop`, its
Linear label, shown in the Inbox as "Stopped by you". A poll that finds the ticket closed or out of
the active states clears both; otherwise the ticket waits for a person: **Unblock** runs it again in
place, **Restart** starts it over from main, and moving it to another state on the board clears the
stop too. The stop frees the ticket's slot in the same call (the answer names it, `slot`), and a
ticket that holds a slot between its runs or while it waits is stopped the same way. The free slot
goes in the queue's order: first to the next sub-ticket of a ticket in progress, then to the first
ticket that can start. A stopped sub-ticket goes back to the head of its epic, and the epic to the
head of the queue. The open streams (`GET /api/v1/stream`) get a queue notice at once.

**Start** (`POST /api/v1/control/start` with `issue_identifier`, an optional `note` and an optional
`slot`) starts a ticket's run at once as a queue move: the run for the ticket's current phase is
dispatched in the same call — implementation for Todo (claimed to In Progress first) or In
Progress, the reviewer for Code Review, QA for QA, the CI fixer for CI Fix, the rework run for
Rework. The ticket goes to the head of the queue and takes a slot, never one over the slot count:
the slot `slot` names (a whole number from 1 to the slot count, 422 otherwise), else a free one,
else the one taken most recently. Slots have numbers that survive a restart. A slot that is held is
taken over: the runs working through it stop (the pull request stays open), and the ticket that held
it goes to the head of the queue, number 1, not paused, so it takes the next free slot. A ticket
that holds a slot already, or a sub-ticket whose epic's slot is idle, starts in it; a sub-ticket
started while a sibling works through its epic's slot swaps with it, and the sibling comes next. When
another ticket's run already works in the ticket's slot, the start is refused (409) with that ticket
and its run, and the ticket goes on by itself, in its turn, once that run ends. Naming a slot that a
sub-ticket holds as an extra one, while another slot is free, gives a free number instead. The
answer adds the slot's number (`slot`) and, when it took one over, the ticket that held it
(`displaced_issue_identifier`); the open streams get a queue notice at once.
It does not override what a person or Symphony chose to stop: it is refused while Symphony is
paused, while the ticket's repository is paused, while the ticket has an open Question, or while
a run is already working on it — the answer names which — and a ticket in Backlog is refused with
"move it first". The run works in the repository Symphony's record holds for the ticket (a read of
the ticket by identifier carries none), never the primary one: a ticket with no repository on its
record is refused with "The ticket has no repository; it can't be started.", and no run starts.
Each ticket of the state payload and each ticket payload carries
`start: {allowed, reason}` computed from the same refusals, so the Director's Start now button is
never clickable into a refusal; its tooltip shows the reason. The answer returns once the run has
started (`run_id`; its session id arrives with the run) or with the refusal, and the ticket's
timeline gets one `run.started_by_person` event with the note.

**Cancel** (`POST /api/v1/control/cancel` with `issue_identifier` and an optional `note`) drops an
open ticket for good. A ticket cancelled or removed in Linear by hand stays as Symphony's record
holds it, so this is the way to cancel one. The record's phase becomes the
team's canceled state first (`Canceled`, else `Cancelled`), then Linear follows; a running turn is
stopped as Stop stops it, without the stop's pause; the ticket's open pull request is closed with
the note as its comment; its open questions are withdrawn and every hold and pause reason is
cleared; its workspace goes on the usual cleanup of a closed ticket. The ticket's timeline gets one
`ticket.cancelled` event ("Cancelled from Backlog") with the note. Done or Canceled is refused
(409), and so is a team with no canceled state. **Undo** within 10 s puts the record and Linear back
to the phase before; the closed pull request, the stopped run and the withdrawn questions stay as
they are.

**Move** (`POST /api/v1/control/move` with `issue_identifier`, `to` and an optional `note`) puts any
ticket Symphony tracks in any phase the repo's workflow names, the `phases` `GET /api/v1/state`
lists: Backlog, the active states, Code Review, QA, Epic Review, CI Fix, the waiting
state and the closed states. Whoever set the ticket's phase, Symphony or Linear (a ticket a person
just created in Todo), the move makes it Symphony's. A move made in Linear by hand changes nothing in
Symphony, so this is the way to move one freely. The ticket keeps its workspace, branch and pull request; nothing is
reset. The record's phase is written first, then Linear, and a move Linear can't take now is made
all the same, for the reconciler to project. A phase that dispatches starts a cycle at once. The move
stops a running turn as Stop does, without the stop's pause, since that turn works on the phase the ticket left. A pause from a
dispatch loop or an idle run's pause lifts with the move (its question is answered "Run it
again"); every other pause reason stays. The ticket's timeline gets one `ticket.moved` event ("Moved
to In Progress from Backlog") with the note. A move to the phase the ticket is already in answers
200 with `moved: false`. A ticket in no configured repository, one Symphony has no record of
yet and a `to` the repo doesn't name are refused (409), each saying why. **Undo** within 10 s puts the record and Linear back
to the phase before.

### `watchdog`

Progress watchdog for stalled runs. A run waiting out a Linear rate limit or outage is not stalled:
its no-progress clock (and the first-turn `execution.timeouts.stall_ms` clock) starts again when the
wait ends.

```yaml
watchdog:
  enabled: true
  tick_interval_ms: 60000
  no_progress_threshold_ms: 600000
  stray_process_cpu_minutes: 10
  pending_tool_report_after_ms: 60000
  dispatch_loop_runs: 4
  dispatch_loop_window_ms: 600000
  dispatch_loop_long_runs: 8
  dispatch_loop_long_window_ms: 3600000
```

A run is restarted only on proven silence: the orchestrator has heard from its agent (a session id,
a transcript event or a Claude Code `tool_progress` heartbeat) and then nothing for the whole bound,
`no_progress_threshold_ms` (default `600000`, 10 minutes) or, before the first transcript event,
`execution.timeouts.stall_ms`, while the run's process lives. Every run kind reports the same way:
implementation, Code Review and QA runs all forward their streamed events to the orchestrator, so
each running entry, `/api/v1/state` and the ticket page show the run's session and its latest
activity. A run the orchestrator never heard from is unobserved, not silent: the watchdog logs
`watchdog.unobserved_run` once per run at warning level, with `issue_id=`, `issue_identifier=`,
`run_kind=` and `age_ms=`, and keeps it. Such a run ends through the exit path: the agent's own
`execution.timeouts` (`turn_ms`, `read_ms`), a hook's timeout, or its process exiting.

Before Code Review runs reported their events, every review longer than the bound was restarted
while it worked, and operators raised `execution.timeouts.stall_ms` (to 20 minutes) and
`watchdog.no_progress_threshold_ms` to cope. Those raised values are no longer needed: remove them
from your `symphony.yml` to go back to the defaults.

`pending_tool_report_after_ms` (default `60000`, one minute; a positive integer) is how long one of
Symphony's own MCP tool calls (`linear_*`, `github_*`, `qa_*`) must run before Symphony's state and
the dashboard show the run as waiting on it. Settings in the macOS app edits it as "Show a pending
tool call after", in minutes.

The `dispatch_loop_*` keys (positive integers; the two `runs` at most 50) bound how often one ticket is dispatched without
progress, whatever `enabled` says. Symphony records every run it starts in the ticket's store record
and, before the next one, counts the runs of the same kind since the ticket last made progress: a
state move, a new PR head, a recorded verdict, or a hold that lifted. A run stopped by a usage limit
or an unreachable model API isn't counted, nor an epic review that found CI still running on the
commit it reviews (that wait has its own one-hour bound, see the epic review). When those runs already reach `dispatch_loop_runs` within
`dispatch_loop_window_ms` (4 in 10 minutes by default) or `dispatch_loop_long_runs` within
`dispatch_loop_long_window_ms` (8 in an hour), Symphony starts no more. It puts the ticket on a
`Blocked` hold whose reason names the run kind, the count, the window and how the last runs ended
(exit, whether they left a new PR head, the handoff signal or its absence), logs one error line, and
lists the ticket in the Inbox and in `waiting_on_you` of `/api/v1/state`. Before the hold, Symphony
asks a question on the ticket ("<id> ran N times in M minutes without finishing": "Run it again",
"Start it over from main" or "Keep it paused"), and the hold is cleared with it. `Unblock` or
`Restart` lifts the hold, answering the question with its first or second option, and the count
starts again. A ticket whose last two runs ended without a handoff asks the same question and is
released the same way. Settings in the macOS app edits the limits in its
Dispatch loops section, as "Hold a ticket after" and "Or after", each a number of runs in minutes.

On every tick the watchdog also reads the host's process table and warns about stray processes.
A stray process runs in, or names on its command line, a folder under `workspaces.root`,
`/tmp/claude-<uid>/` or a Symphony temp folder (`symphony-*` under `$TMPDIR` or `/tmp`). It has
used more than `stray_process_cpu_minutes` of CPU time, and no agent run or QA pass is running in
its workspace or temp folder. Examples are a process a remote worker run or an interactive Claude session left
behind, or one that escaped the cleanup at the end of a run. The dashboard shows each one with
its pid, command, working folder and CPU time, and the log records it once. The warning clears on
the first tick after the process is gone. Symphony never signals these processes. While the
settings can't be read, the check keeps the interval it read last and the log says why it did not
check. Set `stray_process_cpu_minutes: null` to turn the check off. `enabled: false` only stops the
watchdog from restarting stuck runs.

### `dependency_audit`

Dependency policy used by the dependency audit gate.

```yaml
dependency_audit:
  allow_registries: []
  allow_git_sources: []
  allow_path_sources: []
```

### `verification`

Optional dev-server orchestration for verification runs.

```yaml
verification:
  enabled: true
  port_allocation:
    range: [4100, 4199]
  dev_server:
    build_cmd: "pnpm install"   # optional, runs before start_cmd
    start_cmd: "pnpm dev --port $SYMPHONY_VERIFICATION_PORT"
    health_check_url: "http://localhost:${SYMPHONY_VERIFICATION_PORT}/healthz"
    health_timeout_ms: 30000
    stop_signal: TERM
    stop_timeout_ms: 10000
```

`dev_server` is the one description of the project's own server, which runs on the Symphony host.
A QA pass on a host runs the project's server as a product of the manifest (see
[Two environments](#two-environments-fixtures-and-a-live-server)). A file that still sets
`dev_server.runs` loses it, and with `every_qa_pass` or `live_qa_pass` loses its
`verification.dev_server` too (see [Renamed keys are migrated](#renamed-keys-are-migrated)).

`WORKFLOW.md` can override `verification.dev_server` per repo while inheriting the operator-owned
port range.

`enabled: true` starts `dev_server` on the Symphony host before the
first turn of every agent run on the Mac (Code Review, landing, the epic review's agent) on a port
from `port_allocation.range`. A run on a host starts none: the
manifest's products' app environments stand in for it. With `enabled: false` no agent run starts a
dev server or takes a port.

`dev_server` set with `enabled: false` is a decision Symphony reads: the server must not start on
this host. QA's self-heal lane then never files the fix ticket that would turn `enabled` on for a
pass that has no server; a QA step that needed the server on such a pass is `unprovable` there, with
that reason, and the pass is decided by its other steps (see [QA passes](#qa-passes)).

The pool hands out the first port in `range` that no other run holds and nothing on the host already
listens on (on `127.0.0.1`), so a port another program took is skipped rather than failing the run.
The default range, `[4100, 4199]`, leaves out `4000`, Symphony's own API port. When every port is
taken the dispatch waits for one, logging `Verification port range exhausted`.

`start_cmd` gets `SYMPHONY_VERIFICATION_PORT`. On macOS it also gets `SYMPHONY_VERIFICATION_SOCKET`
and must listen on that unix socket instead of the port: the dev server's sandbox allows no TCP
listener there, since Seatbelt can't keep one off the network, and Symphony serves the socket on
`127.0.0.1:$SYMPHONY_VERIFICATION_PORT`, where `health_check_url` and the QA browser reach it (see
[security.md](security.md#macos-the-dev-server-listens-on-a-unix-socket)). Many servers take a
socket path (`uvicorn --uds`, `gunicorn --bind unix:`, Puma's `-b unix://`, Node's
`server.listen(path)`, Bandit's `ip: {:local, path}`, Symphony's own `--host unix:<path>`), so one
command can serve both ways:

```yaml
    start_cmd: >-
      if [ -n "${SYMPHONY_VERIFICATION_SOCKET:-}" ];
      then exec uvicorn app:app --uds "$SYMPHONY_VERIFICATION_SOCKET";
      else exec uvicorn app:app --host 127.0.0.1 --port "$SYMPHONY_VERIFICATION_PORT"; fi
```

A server that can only listen on a TCP port does not run on macOS: when its health check times out
with nothing at the socket, the run fails with `dev_server_not_on_socket`, and a QA
`web` pass is `blocked` with that reason. An Elixir dev server can't run Mix inside the sandbox at
all: every task that loads deps starts `Mix.PubSub` on an ephemeral `127.0.0.1` port, and Mix's
build lock takes one too, both refused by the no-TCP-listener profile. Build the escript or release
in `build_cmd` and point `start_cmd` at that prebuilt artifact, so the dev server's sandbox only
starts the artifact and never Mix.

The health check asks `health_check_url` every 250 ms and gives each request 250 ms, until one
answers 200 or `health_timeout_ms` passes. Point it at a route that answers at once, not a page the
server builds on each request: in the sandbox, on a shared runner, a page that takes 300 ms fails
every probe. Symphony's own API has `GET /api/v1/health` for this.

`build_cmd` (optional) runs with `sh -lc` in the same checkout before `start_cmd`, every time the
dev server starts: in an agent run before the first turn, and in a QA `web` pass in its
fresh worktree at the PR head, which has no `deps/`, `_build/` or build output yet. It gets the dev
server's environment (`SYMPHONY_VERIFICATION_PORT`, the agent cache folder, the egress proxy, its
own `$TMPDIR`; no `SYMPHONY_VERIFICATION_SOCKET`) and runs in the agent's confinement rather than
on the host: the dev server's sandbox, but allowed to listen on loopback as the agent's sandbox
is, so Mix can run (see
[security](security.md#the-build-command-runs-in-the-agents-confinement)). A build that exits
non-zero (`dev_server_build_failed`) or runs past 15 minutes (`dev_server_build_timeout`) keeps
the dev server from starting and releases its port: the agent run fails with
`verification_failed`, and a QA `web` pass is `blocked`.

The QA `web` playbook starts the same dev server, from a worktree at the PR head, for each web QA pass
(see [Web app QA](#web-app-qa)).

`start_cmd` runs the checkout's code, which the agent can change, so Symphony runs it with
`sh -lc` under macOS Seatbelt, or bubblewrap (`bwrap`) on Linux, with the agent's credential
read-deny list, writes limited to the
checkout, a temp folder of its own and the agent cache folder, the agent's environment, no
listener the network reaches (on macOS no TCP listener at all, only its unix socket), and
connections limited to loopback and, through a proxy Symphony sets as `HTTPS_PROXY`, the dependency
hosts on `execution.permissions.network`'s allowlist, an allowlist of mach services like the agent's
(no window server, no pasteboard), and no way to have launchd start a process outside the
sandbox (Apple Events, `open`, `launchctl submit`) (see
[security](security.md#verification-dev-server-runs-in-a-sandbox)). On Linux the network is a
namespace of its own, bridged by `socat` to the host's loopback for the server's port and the
proxy only, and the mach service and launchd limits don't apply. Without `bwrap` and `socat`, or
on another system, the dev server does not start.

### `workers`

Remote worker host settings. Runs whose provider is `openrouter` start on the local host only, so
`openrouter` is a config error while `ssh_hosts` is set.

```yaml
workers:
  ssh_hosts: []
  max_concurrent_agents_per_host: 2
```

### `github`

GitHub integration defaults. `failed_run_log_max_bytes` caps the characters of logs
`github_get_failed_run_log` answers with when it is under the 40,000 every CI log read holds.

```yaml
github:
  enterprise_hosts: []
  failed_run_log_max_bytes: 65536
  # When the agent opens a PR without specifying a draft state, open it as a
  # draft. A human reviewer marks it ready. Set to false to open PRs ready for
  # review by default. An explicit draft argument from the agent always wins.
  open_pull_requests_as_draft: true
  # GitHub webhooks, at Symphony's address or forwarded; they feed the PR and CI watcher, whose poll stays on.
  webhooks:
    enabled: false
    secret: $SYMPHONY_GITHUB_WEBHOOK_SECRET # unset: read <state-root>/github_webhook_secret
    events: [check_suite, check_run, workflow_run, pull_request, push, release, workflow_job]
    fallback_poll_interval_ms: 300000 # the safety-net poll while deliveries are healthy
    silence_alert_minutes: 10 # warn after this long without a delivery
```

`webhooks` lets GitHub tell Symphony at once that a pull request's checks finished, its head moved,
it closed, or its base branch moved, so a red head or a conflict reaches its CI Fix run within
seconds instead of up to one `pull_requests.poll_interval_ms`. Symphony listens on `127.0.0.1`, so
the deliveries reach `POST /api/v1/github/webhook` at Symphony's address (the public HTTPS name set
in the app's Settings › Symphony), or through `gh webhook forward` while it has none. Each
delivery patches the facts the PR and CI watcher keeps for the PRs it names (`watch.source` reads
`webhook`), and the watcher reads those PRs 3 seconds later, once a CI run's burst of deliveries
settled (a PR that closed by merging at once); only that read decides and acts, as the timed poll does, and only a read calls a head
green. A `push` to a base branch marks every open watched PR on it as of unknown mergeability and
reads them one by one, 1 second apart; a PR that closed by merging does the same for its base. A
`ping` (sent when a hook is created) reads every watched PR. A `release` published on
`tonypine/symphony`, the repository the macOS app updates from, records its newest release; the
watcher of the first repository also reads it on each timed tick, with one conditional
`gh api` request. `/api/v1/state` reports it to the macOS app under `app_update.latest_release`. Deliveries whose `X-Hub-Signature-256` does not verify get `401` and are logged
without their payload.

Polling stays on and catches up on anything a delivery drops while the Mac sleeps or Symphony
restarts. While deliveries are healthy (one arrived, and no read since found a change none
reported) the watcher's timed poll is only a safety net, every `fallback_poll_interval_ms`; a read
that finds a change no delivery reported marks them unhealthy, and the watcher polls every
`pull_requests.poll_interval_ms` again until the next delivery. Each repository's health (last
delivery, signature failures in the last 24 hours, deliveries missed) is kept across restarts. A
repository with no delivery for `silence_alert_minutes` is reported as silent. The dashboard's
GitHub webhooks card shows whether webhooks are on, when the last delivery arrived, and how many CI
results came through deliveries and how many by polling. Both intervals are in the app's Settings
window, under **GitHub updates**. See [github-webhooks.md](github-webhooks.md) for the setup on
macOS.

Symphony can set webhooks up itself (`GET /api/v1/setup` → `github_updates`, and
`POST /api/v1/setup/github_updates/<action>`): turning them on writes `enabled`, the secret step
writes `secret: $SYMPHONY_GITHUB_WEBHOOK_SECRET` (never the value), and the port step pins
`dashboard.port`; turning them off writes `enabled: false`. Nobody picks how deliveries arrive:
with an address, Symphony adds a hook to each repository at `<address>/api/v1/github/webhook` with
`gh api repos/:repo/hooks`, and moves the hooks when the address changes; without one, it runs one
`gh webhook forward` per connected repository and restarts it when it drops. Releases before
0.0.1.1256 had a `relay` key here; Symphony removes it from `symphony.yml` when it starts.
The app's Setup page drives it from its **GitHub updates** card: **Turn On Instant Updates…** and
**Turn Off…** (`enabled`), **Re-create Secret…** (`secret`), and the
events (`events`) listed under Details; the two intervals there are the same as in Settings.

### `linear`

Linear's workspace webhook, and how often the poll of Linear runs.

```yaml
linear:
  reconcile_interval_ms: 300000
  webhooks:
    enabled: false
    secret: $SYMPHONY_LINEAR_WEBHOOK_SECRET # the webhook's signing secret, or a literal
```

`webhooks` describes the one webhook the operator creates for the Linear workspace, so Linear can
tell Symphony of every ticket change the moment it happens, as GitHub's webhooks do for pull
requests. Symphony receives its deliveries at `POST /api/v1/linear/webhook` and counts them
(`linear_webhooks` in `/api/v1/state`). Linear is only for creating tickets: a delivery about a
ticket Symphony already holds changes nothing, whatever it carries (a state, labels, priority,
assignee or a removal). A ticket no repository has a record of yet (a new one) is filed at once under
the one repository whose poll would return it, decided from the delivery's team, project, labels and
assignee as that repository's poll filters them, from a by-id read of the ticket (a delivery does
not carry the identifier and title of the ticket's parent, which its record keeps). The new record runs a dispatch cycle, so a new Todo ticket starts within seconds
instead of at the next poll. A ticket two
repositories' polls would both return, or one whose scope its delivery can't settle (`assignee: me`
before a poll learned whose key it is, a team named by its id), is left to the poll.
`enabled` defaults to `false`. `secret` is the signing secret Linear shows when the webhook
is created, as a literal or an `$ENV` reference resolved like `github.webhooks.secret`; turning
`enabled` on without a `secret` is refused, naming `linear.webhooks.secret`. A reference to an unset
variable loads, and every delivery is then refused as having no secret. A delivery is Linear's when
its `Linear-Signature` header is the HMAC-SHA256 of the raw body with the secret, and its
`webhookTimestamp` is within sixty seconds of now. See [linear-webhooks.md](linear-webhooks.md).
Neither key has a control in the macOS app yet.

`reconcile_interval_ms` (default `300000`, five minutes) is how often each repository's poll of
Linear runs, in place of `issues.poll_interval_ms` (a failed poll is still tried again after
`issues.poll_interval_ms`). The poll only files the tickets Symphony has not seen and projects again
Symphony's own writes that failed. A whole number of at least `60000` (one minute); a lower value is
refused, naming `linear.reconcile_interval_ms`. See [`dispatch`](#dispatch). In the macOS app, Settings' Dispatch group holds its control.

### `dispatch`

The orchestrator, the PR and CI watcher and the two pollers read Symphony's ticket records: a filed
ticket's state lives in its record, and nothing reads it back from Linear.

```yaml
dispatch:
  shadow_window: 20
```

- `shadow_window` (default `20`): sized the window of a dispatch shadow report that no longer exists.
  It is still accepted, so every `symphony.yml` loads, and changes nothing.
- `source` is retired (TP-1713): it chose where the PR review poller, the CI poller and the PR and CI
  watcher read their tickets, and they read the records only now. A `symphony.yml` that still sets it
  (`poll` or `record`) loads with a warning that it has no effect.

In the macOS app, Settings' Dispatch group holds the shadow window's control.

**Dispatching from the record.** Each poll cycle builds its candidates from every repository's
ticket records: a record that says the ticket is in an
active state, assigned to the worker (the route's `assignee`, else `tracker.assignee`) and not
terminal is a candidate, rebuilt with the record's state, priority, labels, assignee, open blockers
and parent, and with its sub-issues derived from the records that name it as parent. The record keeps no comments, so a candidate the last poll also returned
takes its text from the poll, with its team, project, branch and the `updatedAt` they were read at:
the dispatch gates (holds, the review flow, the slots) and the quality gate
then run on it as on a polled ticket. Just before its run starts the ticket is checked against its
record instead of being read again from Linear: it starts only while its record is still observed,
assigned to the worker, not removed and in the phase it was chosen in, with a Linear `updatedAt` no
older than the candidate's, and its blockers and the other dispatch gates still let it through;
otherwise it is skipped as a stale dispatch, as a read from Linear would skip it. The run starts with
the record's fields over the candidate's text. With `quality_gate.enabled`, a candidate only the
record has waits for its repository's poll to read its text, which a change to its record asks for
at once, rather than being scored without a description. The polls keep running and file the
tickets Symphony has not seen; a ticket the record has and the last poll did not return is
dispatched, and one the poll returned whose record is gone is not. Nothing dispatches after a start
until every repository's first poll has answered, so a ticket filed while Symphony was down has its
record first. A repository whose records can't be read gives no candidates that cycle. A parent's
sub-issues are derived from its sub-tickets' records: the tickets whose record names it as parent
(in any repository), each in the phase its own record holds. Nothing about them is stored on the
parent's record, so a parent waiting on its sub-tickets is parked, closed and tended without a read
of the parent from Linear, and never from a copy that can go stale. A ticket a person files in
Linear under a parent gets its parent on its record from the read that files it.

A change to a record outside the poll cycle (a new ticket filed by a webhook delivery or the PR and
CI watcher, a move Symphony or the Director makes) asks for a cycle of the ticket's repository at
once, so a ticket the change frees starts within seconds instead of at the next timed poll.

**The poll cycle's own reads.** Each cycle also refreshes the tickets Symphony is running, watching
after a run and holding for an operator's stop. It takes them from their records in one store read,
never from Linear: a running ticket whose record left the active states stops its run and a stopped
ticket stays skipped while its record is a candidate. A record marked removed reads as a ticket that
is gone; a ticket with no observed record is not judged that cycle, as when a read fails. Each keeps
the text Symphony already holds for it (the poll's, else its run's). A retry, a new ticket's settle, the
parking and closing of a parent waiting on its sub-tickets, a Conductor turn on such a parent and the
usage-limit canary read their tickets from the records as well.

**The PR and CI watcher.** Each watcher's tick takes its watched tickets (those in
`In Progress`, the code-review state, the QA state, `Rework`, the CI-fix state and `Merging`) from
its repository's records, by the same filter as dispatch with the watched states in place of the
active ones: neither its tick nor the confirm read after a GitHub delivery makes a Linear request, and a ticket Symphony or the Director moved, which
writes the record first, is watched from the next tick. Its GitHub reads are unchanged. Each
watched ticket carries its record's description, team and project, and the decisions and rulings
Symphony recorded on it, read from its store: the question about a PR that changes protected files
([rule R18](pr-ci-decisions.md)) recommends allowing a change the ticket asked for, a person's Allow
lets the PR land, and a fix ticket the self-heal lane files goes to the ticket's own team and
project, with no Linear read. With `assignee: me`, the watcher waits for a poll to learn whose
tickets are the worker's: until then its tick fails and keeps what it watched.

**The PR review poller and the CI poller.** Each poll takes its tickets
(those in the code-review state, the QA state, `Rework` and, where it watches it, `Merging`) from
every repository's records, by the same filter as dispatch with its states in place of the active
ones: a poll makes no Linear request, and a record a webhook marked removed is never listed. A
ticket a poll needs outside those states (a merged PR's, say) is read from its record too. Review
comments and CI results still reach their tickets: the GitHub reads are unchanged. With
`assignee: me` the pollers, like the watcher, wait for a poll to learn whose tickets are the
worker's, and fail that poll until then. A merged PR moves its ticket at most once: a ticket whose
record is closed is never moved by it, and a later poll of the same merged PR moves nothing.

**Hand moves.** The phase Symphony owns is not read back from Linear. A ticket's
phase is Symphony's once Symphony or the Director moved it (a claim, a handoff, a verdict, a move
from the app, an agent's own move through its Linear tool, such as a CI Fix run sending its ticket
to Rework); each of those writes the record before
Linear is asked. A phase only an observation wrote, such as a new ticket's Todo, is Linear's. When a
read of Linear (the poll, a by-id read, the PR and CI watcher or a webhook delivery) finds a ticket
whose phase is Symphony's in another state, someone moved it by hand: the record keeps its phase,
the ticket's timeline records `drift.detected` with both states, Symphony moves the ticket back in
Linear to the record's phase and records `drift.reverted` ("Moved back to Code Review: it was moved
to Done in Linear by hand"), or `drift.revert_failed` with the error. The move back runs on its own,
after the read that found the drift, so a slow Linear never holds that read up (a webhook delivery
answers Linear at once) and the outcome is always recorded; a ticket has one move back under way at
a time. Nobody is asked: no question reaches the Inbox. A failed move back is tried again by the
next read that finds the same difference, never on a timer of its own, and each event is written
once for the same Linear change. A Linear state read before Symphony wrote the phase is an older
fact: the phase is kept and nothing is moved. The ticket's other facts (title, description, labels,
priority, assignee, blockers) are Linear's and apply as before. A ticket whose phase is Linear's
follows Linear: a new Todo ticket a person moves to Backlog stays there, and the record follows. A
ticket the Director cancelled (**Cancel**, above) is closed for good once Linear shows it Canceled:
a later Linear state is no drift on it and applies as Linear wrote it. Until Linear takes the cancel
(the move failed and the reconciler retries it), Linear's older state is drift and is moved back to
Canceled.
Startup keeps a phase Symphony owns too: a ticket moved by hand while Symphony was down is moved
back when Symphony starts, with the same events. Under `poll` every hand move applies, as before.
`/api/v1/state` counts the drift since Symphony started as `reconcile`: `detected`, `reverted`,
`revert_failed`, and `recent`, the last ten, newest first, each with `identifier`, `record_phase`,
`linear_phase`, `outcome` (`reverted` or `revert_failed`) and `at`.

**The poll becomes the reconciler.** Nothing waits on the repository poll any more:
webhooks and Symphony's own moves keep the records, dispatch and the watchers read them, and a
record change asks for its repository's cycle at once. So the poll runs every
`linear.reconcile_interval_ms` (five minutes by default) instead of `issues.poll_interval_ms`, one
Linear request per repository per run. Every repository is polled once at start, back to back, as
dispatch waits for every repository's first poll; each one's next poll then lands on its stagger
slot over `issues.poll_interval_ms`, and a poll that fails is tried again after
`issues.poll_interval_ms`. Each run:

- observes the repository's tickets as any poll does: a change made in Linear while a webhook was
  lost (Symphony was down, the webhook was off) or that Linear does not deliver is applied, a new
  ticket gets its record, and drift on a phase Symphony owns is moved back;
- makes again each write to Linear that failed: a move of Symphony's or the Director's whose Linear
  write failed leaves the record moved and marked (`pending_projection`), and so does a hold's label
  that could not be set or cleared, and the summary block or review brief a run wrote while Linear
  could not be reached; the run reads the record again just before the write, writes its
  phase, or sets or clears the label as it holds the hold, and drops that mark (a newer one, from a
  write that failed meanwhile, stays for the next run). A ticket the poll already shows as the record says
  is not written again; a mark whose phase is no longer Symphony's, or whose ticket was removed, is
  dropped; a write that fails again stays marked for the next run;
- reads by id, in one request, up to 50 of the repository's records no read of Linear observed yet
  and the poll did not return, and fills them. A record Linear does not return (its ticket was
  archived or deleted) is marked `not_found_at` and never read again, so once they are all read a run
  makes no request beyond the poll's.

The second and third steps run on their own after the poll, so the cycle never waits on them. The
reconciler never decides a phase: it only projects the record's own.

`/api/v1/state`'s `reconcile` also carries `last_run_at`, `interval_ms`, `applied` (changes made in
Linear its observations applied), `reapplied` (failed writes it made again) and
`unobserved_filled` (records it filled), counted since Symphony started.

### `notifications`

Notification channels.

```yaml
notifications:
  enabled: true
  redact_titles: false
  channels:
    - kind: slack
      webhook_url: $SLACK_WEBHOOK_URL
      events: [pr_opened, awaiting_review, run_failed]
```

### `human_actions`

Posts a Linear project update listing everything only a person can do in a project, with the steps
to do it, so the person finds out from Linear (on a phone too) rather than from scattered comments.
On by default with a Linear tracker.

```yaml
human_actions:
  enabled: true
  interval_ms: 300000
  min_update_interval_ms: 900000
```

- `enabled` (default `true`): `false` turns it off for every repository. A repository can turn it
  off for its own issues in its `WORKFLOW.md` front matter:

  ```md
  ---
  human_actions:
    enabled: false
  ---
  ```

  With it off, Symphony reads none of that repository's issues for human actions, and
  `linear_request_human_action` refuses with `human_actions_disabled` so the agent writes a plain
  blocker comment instead.
- `label` is retired: a request pauses the ticket in its phase on the **Needs Decision** hold,
  whose label Symphony sets itself, and `linear_request_human_action` adds no label of its own. A
  config that still sets `human_actions.label` fails to load as an unknown key.
- `interval_ms` (default `300000`): how often Symphony lists the open actions. It lists the open
  questions on Symphony's own ticket records, the same ones the Inbox lists, and reads nothing from
  Linear for them: a question answered in the Director drops from the next update. Its Linear
  requests are one per project the first time Symphony sees it (to read back its last update), plus
  one per update posted. They show as `human_actions` in the dashboard's Linear usage table.
- `min_update_interval_ms` (default `900000`): the least time between two updates to one project. A
  change inside that window is posted once the window has passed, with whatever is open by then.

### `reports`

The model a status report is written with. A report run reads a period's notable events (the
Journal's) and where each ticket they concern stands, and publishes one report on Symphony's reports
ledger, every sentence citing the events it rests on. It changes nothing else: its only tools publish
the report and ask the Director one question, which lands in the Inbox. Start one with
`symphony report --from <time> --to <time>` or `POST /api/v1/control/report`; `GET /api/v1/reports`
lists them, newest first. Reports also run on their own, at the cadence and on the triggers below,
each covering the time since the previous report. Each setting has a control in the Mac app's
Settings, under Reports. Until Phase 10, the Linear project update Symphony posts
(`human_actions`) is the newest report's text, each sentence followed by links to the issues it
cites; with no report yet it lists the open actions.

```yaml
reports:
  model: claude-haiku-5-5
  cadence: six_hours
  triggers:
    ticket_shipped: true
    epic_closed: false
    ci_fix_loop: false
    self_heal_filed: false
    release_installed: false
    paused_by_rule: true
```

- `model` (default `claude-haiku-5-5`, the cheapest capable model): the Anthropic model the report
  run calls, with the `ANTHROPIC_API_KEY` of Symphony's environment. Read on each run, so a change
  applies without a restart.
- `cadence` (default `six_hours`): `none`, `hourly`, `six_hours` or `daily`. Boundaries are on the
  UTC clock (every full hour; 00:00, 06:00, 12:00 and 18:00; midnight). A boundary that passed while
  Symphony was down runs at startup. Read at each full hour, so a change needs no restart.
- `triggers`: one switch per event that writes a report at once: `ticket_shipped` (a ticket entered
  Done), `epic_closed` (an epic entered Done from Epic Review), `ci_fix_loop` (a ticket entered CI
  Fix for the fourth time), `self_heal_filed` (self-heal filed a fix ticket), `release_installed`
  (the build an update waited on runs) and `paused_by_rule` (Symphony's pause was set by anything
  but the Director, a usage-limit hold among them). A trigger within a minute of a report's start
  writes none of its own; its event is in the next report. One report runs at a time, and a report
  waits for a usage-limit hold on its model like any run. A period with no notable event writes no
  report.

These keys are new: no existing `symphony.yml` key is renamed, so nothing migrates.

### `conductor`

The Conductor: a short, strong-model turn Symphony runs at fixed junctions of a ticket's life. Each
turn is a fresh session (run kind `conductor`, model from `runs.conductor`) that reads the ticket's
facts in one piece (`GET /api/v1/tickets/<identifier>/facts`, see `docs/control-api.md`) and writes
instructions for the next run, which its prompt carries as advice, and, when it is worth it, a short
update for the person, which the ticket's timeline shows as an entry titled Update. The update is
markdown in the Conductor's own first-person voice, at most 1,200 characters: its first paragraph is
the headline, a junction update's last paragraph starts with `Next:`, and a phrase may be wrapped in
a status tag (`{problem}...{/}`, `{done}...{/}`, `{you}...{/}`) to colour it by meaning. Every run's
prompt carries the newest instructions, but Code Review's, which judges the change on its own. A QA pass reads only the
instructions written for it, by the turn after the newest run before it started (never those
written for Code Review, a coding or rework run or an earlier pass), and a QA walk step reads none:
what a walk must know reaches it through the plan's brief. When the same class
of finding came back or the budget is going wrong, it may ask the person a question, through the
same validated decision path as any other: the ticket pauses on it, and the run the turn came before
does not start. A question is its last resort: the prompts tell it to decide what it can from the
facts, and to ask only for what needs a person's judgement or something only a person has. Each
setting has a control in the Mac app's Settings, under Conductor.

```yaml
conductor:
  enabled: false
  junctions: [grooming, after_coding, after_qa_fail, after_qa_blocked, after_rework, after_run_failed, before_merge, message, sub_ticket_ended, final_check, child_message]
  timeout_ms: 600000
  grooming_timeout_ms: 600000
  final_check_rounds: 3
  file_tickets: true
  max_filed_tickets: 2
  watch:
    enabled: false
    run_minutes: 30
    run_tokens: 30000000
    min_interval_minutes: 10
    max_turns_per_run: 3
    allow_stop: false
```

- `enabled` (default `false`): whether the Conductor runs at all. Off, nothing reads or writes
  anything, and prompts are unchanged.
- `junctions` (default every one): `grooming` (before the first run of a ticket with no plan;
  below), `after_coding` (an implementation run handed off, before Code
  Review or QA), `after_qa_fail` (before every rework run, whatever sent the ticket to Rework: QA
  failed, Code Review asked for changes, Symphony's own check before QA, a CI fix's substantive
  repair, a person's move), `after_qa_blocked` (a QA pass could
  not judge the change, before Symphony retries it or asks the person; below), `after_rework` (a
  rework run handed off, before Code Review or QA again), `after_run_failed` (the ticket's last run
  failed, before another one starts; below) and `before_merge` (QA passed or was
  skipped, before Merging). `after_coding`, `after_qa_fail`, `after_rework` and `after_run_failed` run in the next
  run's own task before its agent starts, and that run's start is recorded once the turn is done, so
  the turn sits between the two runs on the timeline; `after_qa_blocked` runs inside the QA run, once
  its verdict is recorded and its report published; `before_merge` runs as the QA or Code Review run
  that carried the ticket into Merging ends, on its own, with the ticket waiting for its end (R9b in
  `docs/pr-ci-decisions.md`), and inside a QA run that passed when the
  merge gate holds it on open checks of the plan, before any move to Rework: its answer may prove a
  check from the pass's own record (`prove`), and what it says is missing becomes the reason of the
  move to Rework, whose rework run then meets no second turn. Whenever the Conductor is on, a turn
  also runs before the idle park asks the person (`before_park`, not a configured junction): one
  that moves the ticket on, or has its stage run again with its instructions (`rerun`), keeps it from being
  paused, and the park asks only when the turn did not route it. `sub_ticket_ended` (a sub-ticket of a
  groomed ticket reached Done or Canceled while others are open) and `final_check` (the last one
  ended) run on the parent, on a poll, outside any dispatch (**The tree**, below). `message` (a
  person sent a message on a groomed ticket) runs as the message is written, outside any dispatch:
  the Conductor replies to it, and no run is given the message; `child_message` then shows a
  sub-ticket's message to its parent's Conductor (`docs/control-api.md`, **Messages**). A person's
  answer in their own words (no option picked) to the question a ticket is held on (a dispatch
  loop's, a park's, a spent budget's, a block report's) is such a message, naming
  the question: the ticket waits on the turn, which moves it, runs it again (`resume`), asks its own
  question, or replies and has the question asked again. The answer to a question a run asked
  (an option picked, or words) is such a message too: the ticket waits on the turn, which carries
  out what the answer promises (a waiver, the plan written again, a steer) before the run goes on
  with it, and the question is never asked again. With
  `message` off, a groomed ticket's messages are read by its next run, as before plans, and an
  own-words answer to a held question keeps the ticket held. The Conductor has the same powers at
  every junction: its answer's `move`, `route`, `hold`, `waive`, `prove`, `plan`, sub-ticket
  operations, `steer`, `stop` and question are read at each one, and what the ticket's state does
  not allow (a `steer` with no run working, a `rerun` with no QA pass waiting, a proof that rests on
  no QA event) is left out, said on the ticket in a status note and in the turn's update, and read
  by the next turn (`earlier_tries`). Its `instructions` are optional: null when the next run needs
  none. A `symphony.yml` that lists its junctions gets `after_qa_blocked`, `grooming` and the other
  new ones only when it adds them: a file that names no `junctions` runs every one.
- `timeout_ms` (default `600000`): how long one turn may take, long enough to write a plan again, which any turn may do. A turn that runs over, fails, answers
  outside its schema or whose provider is held with no free fallback is logged, records nothing for
  the person, and the next run starts as if the Conductor were off (but after a failed run and at
  Grooming, where the next run waits).
- `grooming_timeout_ms` (default `600000`): how long the Grooming turn may take, which may read
  the code.
- `final_check_rounds` (default `3`): how many rounds of sub-tickets a parent's final check may add
  before the person is asked (**The tree**, below).
- `file_tickets` (default `true`): whether the Conductor's answer may file a linked ticket for a
  problem that is not the current ticket's to solve (below).
- `max_filed_tickets` (default `2`): how many tickets one ticket may file over its whole life; `0`
  files none.

But for Grooming, the turn runs in an empty folder under the workspace root with read-only tools and
no ticket, so it can neither change nor read the repository; its only tools are Symphony's own, which read the ticket's record, without the harness's built-in tools or skills. Past Grooming it changes the ticket's plan only when a person's message, or the ticket's parent, changes what is asked (a new plan version, with its reason), and it moves the
ticket through Symphony only: with its `move` at any junction and with its route at
`after_qa_blocked` (below); a ticket it files that blocks this one
holds it, as a question does. Its own
run is recorded on the ticket (`run.started`, `run.ended` with its model, its time (`duration_ms`) and its tokens, those by kind in
`signal_details.usage`: `new_input_tokens`, `cached_input_tokens` and `output_tokens`, whose sum `tokens` is, also for a turn that was cut; `signal_details.cut_by`
is the limit that cut one: `time_limit` or `answer_length`, the model's for one answer; `counted: false`
so the dispatch-loop guard ignores it), and its tokens count toward the ticket under the phase it ran
in. A dispatch pause stops it as it stops any run. Read on each dispatch, so a change applies without
a restart. The prompt lives in `priv/conductor/prompt.md` (Grooming's in
`priv/conductor/grooming_prompt.md`, its reviewer's in `priv/conductor/plan_trace_prompt.md` and
`priv/conductor/earlier_gaps_prompt.md`). What gets an automated test is one list, in
`priv/playbook/what_gets_tested.md`: every prompt here that writes or traces a plan carries it, as
the coding runs' and Code Review's do.

**Grooming** (`grooming`). The Conductor's first turn on a ticket, before any run works on it: it
reads what was asked and writes the ticket's plan. It is due when a ticket's first run is about to
start (an implementation run), the
ticket has no plan, and no run other than the Conductor's ever started on it. A ticket that already
has a run or a plan is never groomed, so a ticket in flight when the junction is turned on goes on
exactly as before.

- Before the turn, Symphony records the ask: the ticket's description, word for word, without
  Symphony's own blocks (the summary, and a Decisions section an older description still carries), as an `ask.recorded` event
  (`source: linear`), once. A ticket with no description asks its title. The words are never cut:
  an ask longer than 100,000 characters is not recorded, and the ticket starts without a plan,
  with one status note that says so. An ask the store refuses stops the turn until it can be recorded.
- The turn differs from the others. It runs in the ticket's workspace, which Symphony creates as the
  run would and the run then reuses, with read-only tools: it can read and search the code and
  cannot change it. It can open the files attached to the ticket, and so can the plan's reviewer. It is
  not held to one model turn, and it may take `grooming_timeout_ms`. When
  the workspace cannot be made, or the run is on another host (`worker.ssh_hosts`), it runs in an
  empty folder and plans from the facts alone. Its prompt is `priv/conductor/grooming_prompt.md`.
- Before it plans, the turn traces the path the change lives on, from what feeds it to who sees the
  result, and writes under `Tests:` in the plan's `text` only the test gaps it found, each with the
  test to write or the existing one to extend.
- Its facts (`GET /api/v1/tickets/<identifier>/facts?junction=grooming`) are the asks that stand, the
  ticket's title, identifier, repo and labels, the person's decisions, notes and answers, the layer
  names a plan may use (`screen`, `gallery`, `api`, `logic`, `config`, `tests`, `tooling`, `docs`),
  the reason of each earlier try that wrote no plan, and, for a sub-ticket, the parent's current
  plan and tagged notes, the parts of its traced path this sub-ticket owns, and the tagged notes of
  its sibling tickets. They also hold the person's messages and, past the first draft, the last
  draft, its trace and the major gaps still open, and the protected paths (`protected_paths`): the ones no run
  may change without the person's permission, and the ones the person already allowed this ticket to
  change. A plan changes none while there is another way, and when there is none the turn asks the person to
  [allow it](security.md#allowing-a-change-to-a-protected-path) before it plans. The turn itself also reads every repository Symphony manages
  (its clone and the base ref to read it at) and what runs now: the hosts, the environments and Symphony's address.
- Its answer holds a `plan`: `shape` (`single` or `split`), `layers` (any of the names, or none:
  Symphony drops a name it does not know, so layers never refuse a plan), `summary`, `text`, `checks`,
  `size` (`tokens`, `runs`) and, for a split, `sub_tickets`. A plan holds at most 30 checks and 12
  sub-tickets: one with more is an answer Symphony refuses. Symphony names the checks `c1`, `c2`
  and so on (a later version's new check gets an id no version used), cuts a text that is too
  long, and records the plan as a draft, `plan.drafted`. A later draft may be given as a change of the
  last one (`plan_change`: words of its text to replace, and the checks and sub-tickets that change, are
  new or go). Symphony makes the whole plan of it, reads it as any plan and stores it whole, so what the
  change does not name stands word for word, its checks under the same ids. A split's draft may hold the
  `plan` of each new sub-ticket, in the same form without `shape` and `sub_tickets`, and with the `services` its
  runs start with: Symphony checks it as it checks any plan, against the map of that sub-ticket's repository. Once a
  limit cut a draft of the ticket (`cut_by`), the next ones are asked for without those plans (`leave_sub_ticket_plans_out` in the
  facts, and why in `earlier_tries`), so each sub-ticket is drafted by its own Grooming; the first cut does not count
  toward the two failed steps after which the person is asked. A draft is not the ticket's plan: no run
  reads it, it files no sub-ticket, and the person gets no update yet.
- **The trace.** Each draft is traced by a fresh session that has read none of the turn's reasoning,
  with the same read-only tools and the turn's time limit. Of Symphony's own it has those that read the
  code, its CI and its services, and none that reads the ticket's record or a pull request: it
  follows the path the result takes through the real parts, and lists its segments and its gaps
  (`plan.traced`). While it traces it is told of no gap found before. It reads the protected paths too: a plan that changes one
  without saying that the person must allow it has a major gap. When the trace before left major
  gaps, the same session is asked about them once its own trace is written, in the same turn, and marks each one
  closed, partly closed or open. An answer that holds no trace Symphony can read goes back to its session
  once, with why, in the same turn. The trace is stored as soon as it is read (`plan.trace_read`), so when the
  turn ends without the marks, the next step asks a fresh session for those alone; when an ask or a message comes first,
  the next draft reads what the stored trace found, and the trace after it marks those gaps too. A trace after a redraft that cuts the same slice of the map gets the segments
  read before and the passages the redraft changed: it reads again what those touch and what had a gap, and
  the other segments stand as they were read. The trace holds the commit it read the code at (`commit`), and a segment
  may name the `files` its evidence rests on. A draft with an open major gap is
  drafted again, reading the gaps and answering each; a gap only the person can settle is asked in one
  question. A segment that is not there and that nobody makes is always a major gap; one a limit of the plan
  covers, or that is the pipeline's own (the next run on `main`, a published build), needs no owner.
  A draft with none is published: it is recorded as `plan.written` (version 1, `by: grooming`) with
  the checks' ids it had, its update as a `conductor.update` (`junction: grooming`), and the run
  starts in the same dispatch.
- Each step (a draft, a trace, the publishing) is one dispatch, and the next dispatch starts at once:
  a simple ticket takes a draft, a trace and its publishing. An ask or a message that comes meanwhile is
  in the next draft, before anything is published. So is another run on `main` of the workflow a fix ticket was
  filed for (`main_runs` in the facts), which also settles an open question about the plan's gaps. While it goes on the ticket reads "Tracing the plan", with
  the round, and the ticket's `trace` (`docs/control-api.md`) holds the draft, the segments and the gaps.
- After 5 traces, or two in a row that left 2 or more major gaps and no fewer than the one before, the loop closes: the
  plan is drafted once more with the last trace's gaps and that draft is published with no trace. Its update says so,
  and Code Review traces the change again before anything merges. Only when an open major gap needs the person
  (`needs_director`) are they asked instead: go on with the plan as it stands, trace it again, or say what to change.
  An answer, a new ask or a message starts the count again.
- A `split` of a ticket that already has sub-tickets names every one that has not ended by its
  `identifier` (Symphony keeps it instead of creating a second one); a split that leaves one out
  is refused, a try that failed, and the reason names the ones left out. A draft refused only when it
  is published (a sub-ticket was filed meanwhile) is drafted again with the reason.
- A `split` is carried out once the plan is recorded, and the run does not start (**The tree**,
  below). Where the waiting state is off (`issues.states.waiting_on_sub_issues`), the plan is
  recorded as a `single` one, with a warning in the log, and the run starts.
- A ticket labelled `plan` or `breakdown` is groomed like any other. Once its
  plan is written Symphony takes the label off, in the tracker and on the ticket's record, says so
  in a status note, and the next dispatch starts its first coding run.
- A question (`ask_person`) holds the ticket as any other question does, and no plan is written;
  once it is answered, the ticket is groomed again with the answer in its facts. Its options take
  the actions `continue` and `cancel`.
- An answer Symphony refuses goes back to the same session with why (a plan's `text` over its 20,000 characters, and by
  how much), so the turn puts that right and keeps the rest; an answer that cannot be read goes back twice, inside the turn's time limit. A harness that
  cannot resume a session (Codex) gets the whole prompt again with the refused answer in it.
- A step that wrote nothing (no draft, no trace, no question) is counted, in a status note that says why: the
  turn ran past its time limit, failed, answered outside the schema, or wrote a plan Symphony refuses
  (two checks with one id, a QA check with no action). The run does not start, and the step is taken
  again at the next dispatch, which Symphony starts at once, with the note's
  reason in its facts (`earlier_tries`) so the turn does not repeat it. After two such steps in a row
  the person is asked: try again, or go on with the draft there is. No run starts without a plan
  because Grooming failed.
- What cannot run now is waited for, and is no try. While no provider of `runs.conductor` can take a
  run (a paused provider, a usage limit), the dispatch gate holds the ticket and says so, even when the
  run's own provider is free. A draft ready to be published is published all the same. A model API that cannot be reached is tried again later, as a failed
  run is.
- Every prompt (coding, CI fix, rework, Code Review, QA, the Conductor's) carries what is asked now,
  once. What a person wrote always stands: the ask as filed, and each message the Conductor read as a
  change to it. A parent's `rewrite` replaces the parent's earlier versions and nothing else; beside a
  person's words, each part opens with a line that says whose it is. One line counts the versions replaced, which `ticket_plan` still gives, marked `replaced`. Where a prompt
  also lists messages, one the ask holds only says so.
- Once a ticket has a plan, its description in Linear is Symphony's to write, and no run reads it:
  `## Ask` (every ask, word for word, oldest first), `## Plan` (the plan's summary) and `## Checks`
  (one line per check: `[open]`, `[proved]` or `[waived]`, its id and its statement), above
  Symphony's own blocks (the summary block, and a Decisions section an older description still
  carries), which stay. It is written again each time an ask, a plan version, a proof or a waiver
  is recorded, by the pause projector's description pass. Decisions live only on the ticket's
  record: no write puts one into the description, and none is read from it. Symphony never reads the description back from Linear: every write
  (this pass, and a run's summary block) starts from the description Symphony last wrote, kept on
  the ticket's record, else the one the record took when the ticket was filed. Text a person types
  into the description is overwritten at the next write: the ask changes through a message. The
  walkthrough's `Proved by:` block is not written there.

**The tree** (`sub_ticket_ended`, `final_check`). A groomed ticket and the sub-tickets under it.

- **Split.** For each entry of a split plan's `sub_tickets` Symphony creates a sub-ticket under the
  ticket: Urgent, in the ticket's team and project, assigned as the ticket is (an entry with a
  `repo` of its own goes to that repo's first routed team and project). The entry's `ask` is its
  description and its first `ask.recorded` (`source: parent`), and the `plan` the split wrote for it is its first
  `plan.drafted`, with the `run_id` of the turn that wrote it. Its own Grooming then starts with the trace, once
  the ticket is about to start: on the code the siblings it waited for merged. One with no `plan`, with an ask or a message newer
  than it, or whose plan is refused by then (a note on it says why) is drafted by its own Conductor first.
- **What a sub-ticket's first trace takes as read.** The segments of the parent's newest trace that the
  sub-ticket owns, with their evidence. One is read again when a gap was found on it, or when the code moved since the
  parent's trace (`commit`) and it names no `files`, or git lists one of them (or a file in a folder it names) as changed between
  that commit and the sub-ticket's workspace. All are read again when git cannot compare the two, as for a sub-ticket in another repository.
- **How a sub-ticket is filed.** Every sub-ticket is created in Symphony's record first, in `Todo`, with a Symphony identifier, its
  parent and its dependencies (one that waits `after` siblings depends on each from the start, and
  the dispatch gate holds it until they are done); its Linear issue is created from the record
  afterwards, so a Linear that is down or slow never stops a split. An entry that names the `identifier` of a
  sub-ticket the ticket already has (the Grooming facts list them under `sub_tickets`) adopts it
  instead. The identifiers are written back as a new version of the plan as they are made, so a
  split that stopped half way creates only what is missing when it runs again. Symphony's records
  take the sub-tickets at once, and the ticket then moves to the waiting state (`groomed_split`)
  and gets no run of its own. A first run about to start on a ticket whose plan is a split carries
  the split out again instead. A split that fails is retried at the next dispatch, and from the
  third failure on the person is asked ("Try again" or cancel).
- **Merged is not Done.** A blocked-by link to a groomed ticket stops blocking once that ticket's
  record says its pull request merged, whatever state it is in.
- **The close rule.** A groomed ticket in the waiting state closes when its own pull request merged
  or it never had one, no sub-ticket is left outside Done or Canceled (one in `Backlog` holds it),
  and its final check passed (`final_check`, below). A groomed ticket whose pull request merges
  waits there on every sub-ticket it has. A ticket with no plan keeps the rule it had (a `Backlog`
  sub-ticket does not hold it). Either close moves Symphony's record with Linear, under the
  ticket's repo key; a ticket read with no repo key is not moved and is tried again on the next
  poll.
  A ticket there with no sub-ticket at all and nothing merged delivered nothing, so it never closes
  by itself: its final check runs, and one that passes asks the person.
- **A split after Grooming.** Grooming does not run again on a ticket that has a plan, so any later
  turn may split one that has no sub-tickets and no pull request: a `plan` of shape `split` with one
  `add` in `tree` for each part. It is carried out in the turn as Grooming's split is, retries
  included. When the plan is already a split whose sub-tickets are not filed yet, the ones the
  answer gives are the whole split: one under the same `key` replaces the planned one, a planned one
  left out is dropped, and an answer that gives none keeps them as they are. A `split` that creates no sub-ticket, or a `single` plan that lists some, goes back to the
  Conductor. A ticket can't be moved to `Waiting on sub-tickets` while it has none, or while part of
  its split does not exist yet.
- **One form on every turn.** Every Conductor turn (a person's
  message, a message on a sub-ticket, a sub-ticket ending, the final check, a watch turn, any other
  junction; Grooming aside) is told the same form, in the same words
  (`priv/conductor/sub_tickets_form.md`), and its answer is read and carried out the same way. It
  may hold `tree` operations, at most 10, each with a `reason`: `add` (`title`, `ask`, `after`,
  `repo`, `before`: the sub-ticket it goes in front of in the queue, `key`: a name later operations
  may use for it), `cancel` (`ticket`; the Director's cancel move), `rewrite` (`ticket`, `ask`, and
  `stop: true` to stop its working run first; the new ask is an `ask.recorded` on the sub-ticket,
  `source: parent`, whatever it was asked before), `stop` (`ticket`), `reorder` (`ticket`, and
  `before` another sub-ticket or `to` `first` or `last`; the Director's queue move, which refuses an
  order that puts a sub-ticket above one it waits on) and `depend` (`ticket` and the complete list
  it waits `after`: the dependencies it lacks are stored, the ones on siblings it no longer lists are
  removed, and a cycle is refused). Only sub-tickets that have not ended change. Each one carried
  out records a `conductor.intervention` on the sub-ticket (`added`, `canceled`, `replanned`,
  `stopped`, `reordered`, `rewired`) and together they give the parent's plan a new version
  (`by: recalibration`). The answer may also write the parent's plan again (`plan`), recorded as its
  next version; it needs no `sub_tickets`, since the list is Symphony's and changes only through
  `tree`. A plan that lists them anyway is read as the same changes: an entry with an `identifier`
  keeps that sub-ticket (with a new `ask` when it gives one, and the `after` it gives), one without
  is a new sub-ticket and needs a `title` and an `ask`, and the order of the entries is the order
  wanted. An `add`, or such an entry, under the `key` of a sub-ticket the plan has filed is a
  `rewrite` of that one, and refuses the answer when that one ended; under the `key` of one not filed
  yet (a split that stopped half way) it replaces it, and the ones not filed that an answer with an
  `add` leaves out are dropped. The facts say of each sub-ticket of the plan whether it is `filed`,
  with the `ask` of one that is not. An operation Symphony can't read (it misses a field or its reason) refuses the whole
  answer, which goes back to the Conductor in the same turn naming each one, and nothing of it is
  carried out. One that can't be carried out is said on the ticket in a status note, named in the turn's reply, and read by the next
  turn in its facts (`earlier_tries`), as is the reason Symphony refused a whole answer.
- **`sub_ticket_ended`.** Each sub-ticket that ends while others are open owes the parent one turn.
  Its facts are the tree (the parent's plan and checks; each sub-ticket's state, plan summary,
  checks, tagged notes, asks and whether its pull request merged; the rounds), and its answer is
  the one form above. A sub-ticket that blocked its parent (one a run or the Conductor filed to split
  off from it, or one the parent holds a stored dependency on) owes the parent this turn too when it
  ends, whatever the parent's state, while a question is open on the parent, and when it was the
  last one open and the parent's own pull request has not merged. Until that turn runs no run starts
  on the parent. Its facts add `ended_sub_tickets` (each one the turn looks at: its state, whether it
  `blocked` the parent, the phase it was filed in and the stage the parent goes on to,
  `resumes_in`: the phase of QA's verdict when QA stopped on the fault, else the phase it was filed
  in) and `open_questions` (each with its `id`). Its answer may `settle` the questions what ended
  answered, each with a reason naming that ticket: the question is withdrawn as `settled` and holds
  the parent no more. With its `move` and `instructions` the parent goes on to the named stage on the
  same pull request, and its next run reads why.
- **`final_check`.** Once the last sub-ticket ended and the close rule holds, the parent owes the
  final check. Its operations other than `add` are carried out first. `done: true` with nothing to
  add moves the ticket to `Done` (`final_check_pass`). `add` operations are a round: the plan's new version has a `reason` that starts with
  `Final check`, and those versions are the count. After `final_check_rounds` rounds Symphony
  refuses one more and asks the person: "Allow one more round" lets one through, "Close it as it
  is" moves the ticket to `Done`. With the Conductor or the junction off the check cannot run at
  all, and only then does the ticket close on its sub-tickets alone. A check that ran and did not
  conclude never closes the ticket: Symphony asks the person, naming the checks still open ("Check
  again" or "Close it as it is"), and the ticket stays in the waiting state until they answer. That
  is so when the check answered `done: false` and carried nothing out, when none of the sub-tickets it
  wanted could be created, when the move to `Done` failed, and when the turn failed or could not be
  read 2 times in a row (each counted in a status note). A check that answered `done: false` with a
  `move` that sent the ticket on to another stage concluded, and nobody is asked: the ticket only
  waited on what ended, and goes on with its own work. When that move is refused and the check
  changed nothing else, Symphony asks. The check is also the look at each sub-ticket that ended, so
  no `sub_ticket_ended` turn follows it for them.
- **Waiting for the Conductor.** While no provider of `runs.conductor` can take a run (paused, or
  at its usage limit), a turn the ticket is owed waits, and the ticket says so in one status note
  per wait that names every provider of the list ("Waiting for the Conductor: Claude and OpenCode Go
  are at their usage limits; the earliest reset is 13:02 UTC-3." when each is held at its limit,
  "… are paused or at their usage limits" when a pause keeps one off). Symphony does not read the ticket from the tracker
  while it waits. A final check that has waited more than 30 minutes asks the person, once per
  wait: "Keep waiting" or "Close it on its sub-tickets".
- **A sub-ticket an older build left in Backlog.** Symphony now creates every sub-ticket in `Todo`
  with its dependencies. An older build created one in `Backlog` and moved it once its dependencies
  were stored; one whose link or move failed then is said on its parent in a status note. While the
  parent waits, each poll tries the link and the move again; after 3 failed tries in a row the
  person is asked ("Try again" or cancel). One a person keeps in `Backlog`, or moved out of it, is
  left alone.
- **The bounds.** They are fixed, not settings. A ticket gets at most 20 sub-tickets over its whole
  life, counted from every source (a split, a tree operation, a ticket a run's turn files), and a
  ticket 3 levels below its root gets none: its Grooming plan of shape `split` is recorded as
  `single`, with a status note. A sub-ticket Symphony refuses is said on the ticket in a status
  note, the Conductor's next turn reads it in its facts (`limits`: the count, the depth, the rule
  and what was refused), and the person is asked once per ticket ("Go on without it" or cancel).
  Every sub-ticket Symphony creates records where it came from (`ticket.filed_from`), so it files
  no ticket of its own from a run's turn, and is recorded on its parent as it is created
  (`ticket.filed`), so a split that stopped half way creates none of them twice.
- Both turns run on `priv/conductor/tree_prompt.md`. A question either one asks holds the ticket,
  and its operations are not carried out: the person decides first.

**After a failed run** (`after_run_failed`). Every ticket run that fails, of any kind and wherever it
fails (its host declined it, a setup step failed, the agent crashed, went silent or repeated a
failing tool, the verification server never started), is read by the Conductor before another run
starts. Its facts add `failed_runs`: the runs that failed in a row, each with its error, the work it left
in the ticket's workspace and the setup step it failed in. The next run starts when the turn lets it; a turn that asks the person, files a
ticket that blocks this one or moves the ticket keeps it from starting. While no provider can take the turn, or Symphony is about to restart, the next run
waits with it. The person is asked, with the failed run's error, when the turn failed or timed out
twice, when what it decided could not be carried out (a fix ticket it may not file, a refused move),
and when it would let the ticket try again after 5 failed runs in a row. A run cut off by a restart
of Symphony is no failure, nor is one a person or Symphony stopped, a hold, or a wait with a known end (a usage limit,
a model API or Linear out of reach, CI still running, a build to come). With the
junction off, Symphony answers a failure by itself: it retries the run with backoff, holds the ticket
of a run that repeated a failing tool, and gives a failed verification server to the self-heal lane.

**After a blocked QA** (`after_qa_blocked`). A QA pass that ended `blocked` or `inconclusive` on the
QA agent's own account (not a head CI rejects, not a block the self-heal lane takes, not one whose
steps no playbook of the pass can prove) takes the Conductor's turn on every such verdict, before
Symphony's retry or question: a turn costs far less than another QA pass. Its facts add `qa_passes`
(every QA verdict with its outcome, head and reason, and the steps of each pass that ended blocked,
with what QA expected and saw) and `routes`, the routes Symphony takes now. Its job is to get the
ticket a real QA result without the person, and its answer may hold a `route`:

- `{"to": "rework", "finding": "<at most 600 characters>"}`: what must change so QA can prove the
  step (a test seam, a fixture, a stand-in, a flag QA can set, or a named automated test for a step
  no QA tool can reach). Symphony records the finding in the QA run (`unclassified`, `unrated`) and
  moves the ticket to Rework under its own signal, `qa_blocked_rework`, so the timeline tells it from
  a fail; the rework run reads the finding and the turn's instructions, and meets no second turn
  before it starts. At most 2 per ticket.
- `{"to": "rerun"}`: QA runs once more on the same change, and every step of the pass reads the
  turn's instructions, stepped or not. Only while fewer than 3 passes in a row reached no result on
  the ticket's current change.

A route past its bound is dropped and logged, and so is a route given with a question: the person
decides. Then the pass goes on as without the Conductor (the retry, the self-heal lane or the "QA
could not finish" question). A question the turn asks holds the ticket, and Symphony then asks none
of its own. The route Symphony took is recorded on the turn's `conductor.instructions` (`route`).
The Conductor never routes a ticket past QA, and never narrows what QA checks. A turn that moved the
ticket itself (`move`, below) leaves it there: the pass moves nothing and asks nothing of its own.

**Moving its own ticket** (`move`). At every junction, the message turn and the watch included,
the answer may move the ticket to a stage, as a person's Move to... in the Director does:
`{"stage": "<a stage>", "reason": "<at most 1000 characters>"}`. Symphony makes it through the
person's free move (`SymphonyElixir.DirectorMoves`) with the same guards (a phase of the repo's
workflow, a ticket in a configured repository, the transition guard), once the turn's run has
ended, and asks nothing. The facts list the stages it may name (`stages`). The ticket's timeline
gets one `ticket.moved` whose actor is the Conductor's turn and whose note is its reason, and the
`director_move` audit record names it (`by: Conductor`). A move the path refuses is dropped and
logged, and the rest of the answer is kept; one to the stage the ticket is in moves nothing; one
given with a question is dropped, and a `rerun` or `rework` route given beside
a move is dropped, so the move decides. A `rework` route at any turn but the one after a blocked QA
pass, which follows it itself, records its finding as the turn's and moves the ticket to Rework, as
a person's "Send it to Rework" does. The prompts tell the Conductor not to move a ticket past a
review or QA it has not had; that is its guideline, and the move path's own guards are the limit. A turn before a run that moved the ticket keeps that run
from starting, and the ticket is dispatched again at once in its new stage; a move into Backlog or a
closed stage stops a running run, as a person's does. A malformed `move` refuses the answer.

**Filing a linked ticket** (`file_tickets`). At any turn the answer's `route` may be a ticket for a problem that is
not this ticket's to solve: it lives in another repo or in Symphony's own QA tooling, or solving it
here would add a separate piece of work to review and QA. The prompts tell the Conductor to prefer
it to Rework then, and to ask the person last.

```json
{"to": "ticket", "relation": "blocks", "repo": "symphony",
 "title": "...", "problem": "...", "wanted": "...",
 "acceptance": ["..."], "walkthrough": ["..."],
 "evidence": ["<event id>"], "existing": "<identifier, optional>"}
```

- `relation`: `blocks` links the new ticket as blocking this one and holds this ticket on it (the
  same `Waiting for <ticket> to finish` hold a self-heal fix ticket sets): a run the turn came before
  does not start, and a QA pass asks nothing of its own. When the new ticket is Done the hold lifts
  by itself (for a fix to Symphony's own repo, once the running build has it) and the ticket
  continues from the stage it was held in. `follow_up` links the two as related, and this ticket
  goes on at once. On a groomed ticket the new ticket is filed as a sub-ticket of this one, and the
  relation is `before` (this ticket is held on it, as `blocks` holds it) or `after` (this ticket
  goes on, and the sub-ticket depends on this ticket, so it starts once this ticket is done; it is
  created in `Todo` with that dependency stored with its record); its description is recorded on it
  as its ask. Every ticket the Conductor files is created in Symphony's record first, with a Symphony
  identifier, and its Linear issue is created from the record afterwards. A sub-ticket counts against what the ticket may get (**The
  bounds**, above). The facts name the relations
  a ticket takes (`filings.relations`).
- `repo`: any repo Symphony manages; a ticket of one repo may file against Symphony.
- Symphony writes the description in the house format: Problem (with the ticket it came from),
  Wanted behaviour, Acceptance criteria, User walkthrough, and the evidence lines of the events
  `evidence` names. It files it through the self-heal lane's filer, the one way Symphony creates a
  ticket: in Todo, Urgent, labelled `tech debt`, assigned to the owner the target repo polls for, in
  that repo's team and project. No question and no approval.
- Before filing, an open ticket the answer names (`existing`), an open one it already filed from
  this ticket in the same repo under the same title, or an open ticket already linked as blocking
  this one (by hand or by the self-heal lane) under the same title, is linked instead; that is not
  a filing. A ticket created whose hold could not be set is still recorded, so the limit counts it
  and no later turn files it again, and the turn keeps the route: its update names the ticket and
  says this ticket could not be held on it, and the ticket goes on.
- Bounds: at most `max_filed_tickets` per ticket over its whole life, and a ticket the Conductor
  filed files none of its own. A route past a bound, naming a repo Symphony does not manage,
  missing a section or a relation, or given with a question is dropped and logged; the turn's
  message is kept without it.
- Records: a `ticket.filed` on this ticket (`by: conductor`, `kind` `split_off` for `blocks` or
  `follow_up`, `repo`, `url`, `reason`, `existing`, and `failing_tests` when the route names the failing tests the
  ticket is for, which then owns them), a `ticket.filed_from` on the new one, and
  `route: ticket` on the turn's `conductor.instructions`. The turn's update gains a line naming the
  ticket, its relation and why, written even when the answer had no update. The facts' `filings`
  say whether the route is open (and why not), the tickets already filed and how many remain.
- The Conductor never edits this ticket's acceptance criteria or walkthrough, and never moves or
  cancels a ticket through this route.

**A question's options act.** Each option of a question the Conductor asks names what Symphony does
when the person picks it (`action`), from a closed list:

- `continue`: nothing moves; the answer clears the pause and the ticket goes on where it stopped.
- `rerun`: nothing moves; the answer clears the pause and the stage the ticket is in runs again.
- `rework` (with `finding`, at most 600 characters): the ticket moves to Rework, and the finding is
  recorded as the turn's (`unclassified`, `unrated`) for the rework run to read. Not from Rework.
- `back_to_review`: the ticket moves from Rework to Code Review with the pull request as it is:
  Symphony emits the handoff for the head the question was asked on and forgets the Rework's base,
  so no rework run starts and the reviewer reads that head. Only while it is in Rework.
- `accept_without_qa`: Symphony records the `qa` verdict `skip` on the head, reason `skipped by
  decision`, and moves the ticket to where a QA pass goes (Merging). Only while it is in QA.
- `cancel`: the ticket moves to Canceled.

Symphony keeps the move on the option, as it does for its own questions' options, and the pick
performs it through the one decision path: the Inbox's Decide and `POST /control/decide` alike. A
question with an option whose action is missing, not on the list, or not one the ticket's phase can
take is not asked: the turn records its instructions and update without it, and the log says which
option and why.

**One question about a stage.** A ticket waits on at most one open question about the stage it is
in: a question the Conductor asked, or QA's own "QA could not finish its check" (the one that offers
to merge with QA skipped). While one is open in the ticket's phase, QA asks none of its own and the
Conductor's question is not asked, and the ticket stays held on the one it has. When the person
answers one of them and a record an older build wrote holds another open in the same phase, that
other question is withdrawn (cause `superseded`) with a note naming the answer that replaced it, so
nothing keeps the ticket paused on a question nobody needs.

**Steps proved by a test.** The facts' `ticket.proved_steps` lists the walkthrough steps recorded as
proved by a test (`evidence` with `proof`): each step's number, its test and the event. Such a
step is proved as recorded, and QA does not walk it; both prompts say so, so
a rework that only recorded a proof is not read as missing QA's setup.

**Message blocks.** An answer may pick at most 3 `blocks` to draw under the update's body: `steps`
(`run_id`, optional), `evidence` (`refs`: 1 to 4 event ids of evidence or finding events that carry a
screenshot), `budget`, `path`, `attempts` (`step_id`, `run_id` optional), `compare` (`expected` and
`actual`, each `{"text": <at most 80 characters>}` or `{"ref": <evidence event id>}`), `findings` and
`epic`. The Conductor only picks and points; Symphony resolves each one from the ticket's records
(`SymphonyElixir.Conductor.Blocks`) and records the result as `blocks` on `conductor.update`, in the
Conductor's order, after the question block Symphony adds itself when the answer asked the person. A
block that cannot be resolved (no run, no screenshot, no epic, no findings...) is dropped and logged; an
unknown or malformed pick is dropped without failing the answer; with none left there is no `blocks`
key. The shapes are in `docs/control-api.md`. An inline code span holding exactly a ticket id or
`#<pull request number>` is drawn as a chip, and numbers in the update are written as digits.

**Watching running runs** (`conductor.watch`, off by default; `conductor.enabled` must be on too).
The Conductor looks at a running run when:

- the same step failed again after an agent's turn (two failures with no turn between are one);
- a step ended `failed` and nothing has decided what comes next, as in a QA pass. A coding run's
  failed step names the step the run goes on at (`returns_to`), so its first failure gets no turn: the
  run is already on its way to fix it. One that ends the run (`returns_to: end`, such as a second
  failure on the same inputs) gets none either: no turn is left to steer;
- a step of a stepped QA pass answered `plan_mismatch` or `blocked`;
- the ticket fixes a workflow that failed on `main`, and it failed there again after the ticket's plan
  was written: the plan may cover less than what fails. Each failure is looked at once, as it is
  recorded, and is not counted (`main_runs` in the facts holds them);
- the run passed `run_minutes` or `run_tokens`: once at the limit, then once each time it doubled
  (30, 60, 120 minutes).

It looks as the step's end is recorded, or as the turn under way ends, and only while the failure
stands: a step that passed since is no reason. `min_interval_minutes` holds only another look for the
same reason (the same step failing again and again); a different one is never held. `max_turns_per_run`
is how many looks at failures and QA answers a run gets, one turn at a time. A look at the run's minutes or tokens
is not counted: their doubling bounds them. A turn that no provider could take, or that its provider's
usage limit cut, or whose task was stopped from outside (its `run.ended` says how), is no look, and its reason is looked at again within 30 seconds. What was looked at is read from
the ticket's record (each turn's `run.started` holds it), so a restart of Symphony changes nothing. The Conductor also looks at once when the run asked to
waive a check of the plan (`waiver_requested`), which neither limit holds nor counts; one that came
during a turn is looked at as that turn ends, and one that waited over a restart after it. The turn reads the facts at the junction
`during_run` plus the live run (its kind and model, steps so far with results, the step it is on,
its newest lines, elapsed time and tokens, and `failed_step`, the newest step that ended `failed`
with its `step_id`, `title`, `reason` and `output`, the start and the end, 3,000 characters
in all, of its report, else of its `step_output` artifact) and may answer:

- `steer` with `when: next_turn`: the message waits on the run and goes to its agent with the answer
  of the next tool it calls (any tool on the Claude harness, one of Symphony's on another), or opens its next agent turn (the next step's prompt, a stepped
  QA pass's included, or the next continuation turn), whichever comes first, marked as guidance from
  the Conductor and wrapped as untrusted data. The call that ends the agent's step, or gives its
  verdict, never carries it, since the agent may stop there;
- `steer` with `when: now`: on the Claude harness, the agent turn the run is in ends and the same
  session resumes with the message as a new turn, which counts as no turn of its own and spends no
  retry. A run in a machine step, between turns, on another harness, or in a QA or Code Review turn is
  never interrupted: the message goes with its next tool answer or turn instead;
- `stop`, only with `allow_stop: true` and together with a question to the person (`ask_person`):
  the run ends through the run-stop path (the one behind `POST /api/v1/control/stop`, never the
  ticket cancel) and the ticket pauses on the question.

A ticket's coding run works on a host, so its steer goes down the host's command stream (a
`run.steer` command) to the run's runner, which hands it to the agent the same way: on a host,
`now` interrupts nothing either. A steer still waiting when the work would be checked or handed
off sends the run back to the step that writes the code. One that answers a failed step
(`failed_step` on the command: a turn that looked at that failure sent it, with no new version of the plan)
does not once that step passed: the walk goes on, and its next agent turn, at the latest the
handoff's, reads the steer and that the step passed since, and may still send the work back to the code.
A stepped QA pass's next step opens with it too. One that came after the last tool call of the run's last agent turn is
read by nobody, and a note on the ticket says so with its text as the run ends. The steer is stored as pending when it is sent, so a restart
does not lose it: it goes down the host's stream again at startup and whenever the host's agent
connects, until the agent answers it. It is recorded as delivered once the agent acks it. The agent
declines a steer no runner of the run will take (the run's ticket moved on to another run, or its
sandbox is not running), saying why, and a steer still pending when the run ends is not delivered
either: both are recorded without `delivered`, with the reason (`undelivered`). A steer for a run
on a host that has ended, or that no host holds yet, is not delivered. In each case the ticket says
so in a status note, which the Conductor's next turn reads (`earlier_tries`), and a plan the steer
carried counts as a rewrite of the code.

A QA step blocked for a cause earlier passes already reported gets no steer to try again: the watch
leaves it, and the turn after the pass (`after_qa_blocked`) routes the ticket.

Each steer is recorded as it reaches the run, a `conductor.steer` event under the run's `run_id` with
its text, `when`, `trigger` and how and when it was delivered. A steer to a coding run names the version of the ticket's
plan the run works from (`plan_version`), whatever made the turn, and carries that plan when the run was not told it yet
(its summary and checks, never cut, and its text when the steer stays within 5,500 characters; a longer one says that the text
is left out and that the run reads the whole plan with `ticket_plan` before it goes on):
a plan written while the run works is delivered whoever asked for it. One the run never reached is recorded
without `delivered` once the run ends, and with why (`undelivered`) for a run on a host. The Mac app shows it inside the run's group as "Conductor
steered" with the message. A watch turn's update is never empty: one plain sentence of at most 140
characters when it neither steers nor stops, a short markdown message when it does. Its
`conductor.update` event carries `watch`: `run_id` (the watched run), `trigger`, `steered`, `when`
(the steer's, else null) and `stopped`, so the Mac app draws it inside that run; a junction's update
has no `watch`. A watch turn that fails changes nothing for the run. Every key has a
control in the Mac app's Settings, under Conductor.

These keys are new: no existing `symphony.yml` key is renamed, so nothing migrates.

### `ledger`

The largest artifact file (a QA screenshot, a run transcript) the ticket ledger stores, and the
summary of a ticket's history that agents start from. Each has a control in the Mac app's Settings,
under Ledger. Symphony keeps every artifact file for good, so a ticket's history stays whole; a
file found missing from the store is answered as unavailable (the artifacts API's 410).

```yaml
ledger:
  artifact_max_bytes: 52428800
  prompt_brief_enabled: true
  prompt_brief_max_tokens: 50000
```

- `artifact_max_bytes` (default `52428800`, 50 MB): the largest file Symphony stores as an
  artifact; a larger one is refused, but for a run's agent session, which is kept whole in several
  artifacts (of at most 90% of it when the run's runner sent them). A picture of a whole 5120×2880 QA screen is 14 to 19 MB.

- `prompt_brief_enabled` (default `true`): every agent prompt that carries the ticket's state also
  carries a summary of the ticket's whole history, read from its ledger, after the ticket state:
  its phase and holds; every decision (each request with its answer or withdrawal, every open
  request, every ruling); every finding QA has not confirmed fixed, grouped by class with a count, each with
  where it stands (open, resolved awaiting QA with the head that fixes it, or reopened), its
  viewport, commit, when it was last seen and its whole description; every note, a person's shown
  as the Director's; one line per run, with the latest run's events in full; and every other event
  outside a run, newest first. What the ticket waited on from moment to moment and its past pauses
  are counted on a last line, not listed: the pauses that hold now are the first section's, and the
  `ticket_events` tool reads the rest when its `types` name them. A groomed ticket's ask, plan and
  checks are the prompt's plan text, so the summary names `ticket_plan` and does not write them
  again. No section is cut to fit a size, and the same ledger renders the same summary. The summary replaces the ticket state's "Recent signals" lines, and it is wrapped
  as untrusted input, since it carries agents' and people's text. `false` leaves the prompt as it
  was before the summary existed. `symphony workflow preview` shows it for a sample ticket.
- `prompt_brief_max_tokens` (default `50000`, about 200 decisions and open findings with their whole
  text): a guard against a summary that grew absurdly, not a budget. Nothing is ever left out of a
  summary to fit it. A ticket whose summary is over it (its size in tokens is its bytes / 4) starts
  no agent: Symphony asks the Director how it goes on, with what the summary holds and its size, and
  the ticket waits on that decision in its phase. **Go on with the whole summary** lets it continue,
  and every later run on it gets the whole summary whatever its size; **Cancel the ticket** moves it
  to `Canceled`; an answer in the Director's own words lets it continue, and its next run asks again
  while the summary is still over. The answer is read from the ticket's ledger. With
  `prompt_brief_enabled: false` the limit is never checked.

`prompt_brief_enabled` is `true` or `false`; the other two must each be a whole number above 0.
Symphony reads them on each run, each prompt and each stored file, so a change applies without a
restart. `artifact_retention_days` was removed: a `symphony.yml` that still sets it is refused, and
the fix is to delete the line.

**Waiting on you.** The list `/api/v1/state` returns as `waiting_on_you`, which the dashboard and
the menu bar app show, is the Mac app's Inbox (`GET /api/v1/inbox`) in short. Symphony builds it on
each read from its own records of the tickets, with no Linear request: each open
question, each pause a person may release, and the quality gate's holds and skips. An answer, an
Unblock or a Stop shows on the very next read, and the list is served while Linear is
unreachable. A ticket a run is working on lists nothing, but a run whose step paused on a question
is waiting, not working, so its question lists the moment the step pauses.
`polling.interval_ms` no longer paces it. Each entry has
`issue_identifier`, `repo_key`, `title`, `url`, `state`, `kind` (`action` for an open request;
`clarify` for a quality gate hold or
skip; `blocked` for a ticket an access hold pauses in place, with the reason the hold
recorded and what clears it), `decision` (true for a request with options, which the app calls a
Decision as the Inbox does; false for an older hand-written request with steps and every other
kind), `headline` (its one-line ask: the request's title, or what the quality gate asks), `waiting_since` and
`waiting_seconds`; `counts.waiting_on_you` is their number. A ticket the orchestrator sees running,
or watches, is dropped — unless a hold pauses it, which is what waits on the
Director. It doesn't depend on `human_actions.enabled`.
`inbox_read` is always true, since the list is read from the records on each request; it stays in
the payload for the Mac app, which waits for it before it remembers what already waits, so nothing
that was there notifies.

**Where actions come from.** On each read, in the scope each repository route polls, Symphony
lists:

- each open `## Decision needed:` comment. Agents post one with `linear_request_human_action`
  (`title`, `why`, a `decision` with one `question` and 2 to 4 `options`, each with a `label`
  and an `effect`, up to three `tradeoffs` and exactly one `recommended`, an optional
  `decision.recommendation_reason`, and optional `if_unanswered` and `unblocks`) when only a
  person can decide: a product call, a missing secret or permission (add it, or drop what needs
  it), an account to set up. Every field is written in the Director's words
  ([the decision writing standard](standards/decision-writing.md)): a request holding backticks,
  template syntax, a path or file name, a commit hash or an `auto/` or `origin/` branch is refused,
  with each token and its field named. A request without options is refused, and a person never gets a check
  to run: a check an agent can't run (launching the app, a host crash check, a check on a device)
  belongs to CI or a QA playbook. The update lists the question and the options, the recommended
  one marked. The tool leaves the issue in its phase and sets the **Needs Decision** hold; the hold
  ends the run shortly after, so the agent first pushes its committed work (and opens or updates
  the PR when the rest of the ticket is done) and records what a later run needs in a `note`. A request whose title
  matches one still open on the issue is not posted again. An agent that finds its request is not
  needed after all withdraws it with `linear_withdraw_human_action` (`reason`, optional `title`):
  Symphony replies `## Action withdrawn` with the reason under the request, which closes it. The
  Director's **Send Decision…** in the Inbox answers it and closes it too; a reply under the
  request in Linear, or a comment opening with `Decision:`, answers nothing. Once no open request is left on the issue, the hold clears and the ticket continues where
  it stopped;
- with `pull_requests.checks.enabled`, a GitHub Actions workflow on the repository's base branch
  (`repositories[].base_branch`, default `main`) that keeps failing on a missing secret: its two
  latest finished runs failed (cancelled and skipped runs aside), and the failed-step log of the
  latest names a secret as missing, as an empty `${{ secrets.X }}` or a message such as
  `secret X is not set`, `Missing secret: X` or `the X secret is empty`. Each secret named becomes
  one action, "Add the `X` secret", with the steps to add it in the repository's Settings → Secrets
  and variables → Actions, the failed run to re-run, and the workflow it unblocks. It belongs to no
  issue, so it is listed in the update of every project the repository routes (its `projects`, else
  `issues.linear.scope.project_slug`); a repository routed by team or label alone has no project to
  post to, and its workflow runs are not read. Only the secret's name is taken from the log, never a
  value.

  Each read costs one `gh run list` per repository, plus a read of the
  failed jobs and their logs per workflow whose latest run is newly red twice in a row: each attempt's
  log is read once, at the attempt the list gave the failure for. Finding the repository's projects costs one Linear request per repository, the
  first time one of its workflows fails this way. When GitHub or Linear cannot be read, the
  repository's last actions stay listed.

Only Symphony opens a decision request: an agent's `linear_request_human_action`, or one of
Symphony's own checks. Each records the **Needs Decision** hold in the run store first and adds the
label after it, and the Inbox finds held tickets through the store, never by label. A
`Needs Decision` label added by hand, with no hold in the store, is cleared on the next poll, and a
request comment posted by hand on a ticket with no hold is never read. The request comment Symphony
posts has this format:

```md
## Decision needed: Turn on the pre-push hook

**Question:** Turn on the pre-push hook on your laptop?
**Why:** Pushes from your laptop skip the format and lint checks without it.
**If unanswered:** CI keeps catching what the hook would, a few minutes later.
**Unblocks:** clean pushes from your laptop

**Options:**
1. **Turn it on** (recommended): pushes from your laptop run the checks first.
   - Good: A broken push never reaches CI.
   - Cost: Each push takes a few seconds longer.
2. **Leave it off**: CI keeps catching what the hook would.

**Why recommended:** It catches the mistake before anyone waits on CI.
```

Write it in the Director's words ([the decision writing standard](standards/decision-writing.md)).
`**If unanswered:**`, `**Why recommended:**` and an option's indented `- Good:`, `- Cost:` and
`- Risk:` lines are optional. The older `## Action needed: <title>` heading, with a `**Steps:**`
list, is still read, and so is an older `**Time:**` line, which is ignored. Only the heading is
required.

**When an action closes.** A request closes when a person replies under it (or answers it in the
Inbox), when the agent withdraws it, or when its issue reaches a terminal state. A blocked QA
cause closes when every issue blocked on it leaves its phase or its next QA report is not
`blocked`. A missing secret closes when the next run of
its workflow on the base branch is green. Closed actions drop out of the next update.

**When Symphony posts.** A project gets an update only when its set of open actions differs from
the set in the last update Symphony posted there, never just because a poll ran. When the last
action closes, one short "Nothing needs you" update says so, and nothing more is posted until a new
action opens. Each new action is also sent as a `human_action_needed` notification on the
configured `notifications` channels. After a restart Symphony reads the list id back from the
project's recent updates, so it does not post the same list again. A project whose every action
closed while Symphony was stopped keeps its last update until a new action opens.

**The update.** It is written to be read on a phone and acted on without opening anything else:

- one numbered heading per action, so the list scans on a narrow screen;
- under it, what it unblocks, so the reader can pick what to do first;
- the why and what waits until it is answered, then the steps as a numbered list, one instruction
  per line (no tables, which scroll sideways on a phone);
- a closing **Done when** line, saying how the action leaves the list;
- ordered by issue, so the list stays put between updates;
- a footer with the list id, which is how Symphony recognises its own last update.

The update sets the project health: `atRisk` while any action is open, `onTrack` when none is.
Symphony cannot judge the schedule beyond that, so it never sets `offTrack`; this replaces the
health set by the project's previous update. No secret value reaches an update:
`linear_request_human_action` refuses any field that holds a secret pattern, and the whole update
is redacted again before it is posted, which covers secrets pasted into an issue or comment by hand.

A rendered example, for a mix of a decision on release signing and an older hand-written
`## Action needed:` request with steps:

```md
**2 actions need you.**

### 1. Add the release signing secrets

Unblocks [MOT-24](https://linear.app/acme/issue/MOT-24): the Release workflow on main

**Why:** Every Release run on main fails at the signing step without them.

**If unanswered:** Every Release run on main keeps failing, so no build ships.

**Decide:** Add the signing secrets, or ship unsigned builds?

1. **Add the secrets** (recommended): you add the signing certificate and its password to the repository's Actions secrets; releases are signed again.
2. **Ship unsigned**: the agent drops the signing step; Gatekeeper warns on first launch.

**Done when:** you reply with your pick (or answer it in the Symphony Inbox), or the agent withdraws the request.

### 2. Turn on the pre-push hook on your laptop

Unblocks [MOT-31](https://linear.app/acme/issue/MOT-31): clean pushes from your laptop

1. Run `git config core.hooksPath .githooks` in your cycle checkout.

**Done when:** you reply to the request, or the agent withdraws the request.

---
_Symphony posts a new update when this list changes · list `b1712c40`_
```

### `phases`

The list of steps a run of each kind that is not a coding run follows. Each kind under `phases`
(`qa`, `code_review`, `landing`, `epic_review`; not `conductor`, which takes no step list) holds
one setting, its `steps` list (and `qa` its `stepped` switch, below). A kind the file doesn't set
follows its default list; a `symphony.yml` with no `phases` key follows every default.

The coding kinds (`implementation`, `rework`, `ci_fix`, `review_feedback`) are not under `phases`:
they follow Symphony's own step list, the same for every repository (`SymphonyElixir.StepList`,
below), walked by the runner on a host, and the repository supplies only the commands, through its
manifest. `phases.implementation`, `phases.rework`, `phases.ci_fix` and `phases.review_feedback`
are removed: Symphony drops them from the file when it starts (see
[Renamed keys are migrated](#renamed-keys-are-migrated)). `symphony workflow preview` prints the
list a run will follow above its prompt (`--kind` names the run kind, default `implementation`), so
a change to the list shows in the next preview. The step runner
(`SymphonyElixir.PhaseSteps`) drives a list that holds a machine step; any other list leaves the run
one agent session.

How each step ends:

- A `delegated` step is one agent turn that ends when the agent records `step.completed` for it
  with `ticket_record` (`passed`, `failed` with the step it returns to, `paused` on a question, or
  `skipped` with a reason). A turn that ends without it is retried once with a reminder; a second
  one ends the step `failed` back to itself, with a note on the ticket's history, and ends the run.
- An `orchestrated` step is one agent turn from its `prompt`. When it has an `answer`, the agent
  writes its answer as a JSON object to the file the prompt names, and Symphony checks it: an answer
  that is missing, not JSON or misses a field or a type is retried once, with the refused answer
  still in the file to correct (it is cleared only as the step starts), then the step ends `failed`. A good answer is a note on the ticket's history and goes into the prompts of the run's
  later turns.
- A `machine` step is Symphony's (below).
- Any step pauses on a Question: a delegated or orchestrated step whose agent asks one through the
  question tool, and a machine step at its no-result limit. The run stops its agent session and
  frees its slot; the ticket shows "paused on your answer" on the step and the question is in the
  Inbox. The answer resumes the run on the same step at once (once a slot is free and Symphony's
  pause, if any, lifts), with the question and the answer in the turn's prompt. A run that is gone
  by then (Symphony restarted) is resumed by the ticket's next run, at that step. For a machine
  step, "Go on past it" moves on to the next step, "Run it again" runs it again, and an answer in
  the person's own words goes to the agent step it returns to on failure. Cancel withdraws the
  question and ends the run; Stop works as for any run.

The Director edits the lists in Settings › Phases: pick a run kind, then reorder its steps (drag, or
the arrow buttons), add or remove one, set its title, id, kind, command or prompt, an orchestrated step's answer
fields (each a name and a type, written as its `answer`), timeout, the step it returns to on failure
and its no-result limit, or reset the kind to its default list (which
removes `phases.<kind>` from the file). A step the rules below refuse says why on its row and is not
saved. Under the list, a preview shows the list as `symphony workflow preview` prints it. Save checks
the file with `symphony check` first and rewrites only the kind's `steps:` block, as an indented
list; a block it can't read (an anchor, a folded `>` prompt) is reported with its line, to change by
hand.

**The coding runs' step list.** An Implementation run walks: `prepare` (the manifest's
toolchain `install` and `prepare` commands, in the run's runtimes), `code` (delegated), `fast_checks`
(the manifest's `format` and `lint` entries whose `cost` is `fast`, on the changed files), `plan_checks`, `types`
(the `types` box with the slow `format` and `lint` entries), `build` (the `generated` box), the
tests in four tiers (`tests_last_failures`, `tests_changed`, `tests_related`, `tests_wider`),
`e2e_tests` (only for a repository whose manifest has a scenario with a run line) and
`handoff` (delegated). Every machine step returns to `code` on failure. A Rework run reads the open
findings first (`findings`) and enters at `code`, as a Review Feedback run does, and skips `tests_related` and
`tests_wider`, as a CI Fix run does; a CI Fix run enters
at its own agent step (`fix`), runs again what failed on GitHub (`failed_check`) after
`tests_last_failures` and before `tests_changed`, skips `tests_related` and `tests_wider` (CI runs them
on the pushed head, and each step's reason says so), and hands off with no plan check. A CI Fix run sent for a
merge conflict skips only `tests_wider`: its `tests_related` runs for the files that conflicted, which the runner
reads from git by merging again the parents of each merge the branch made since the head the conflict was found
on (`git merge-tree`), and `tests_changed` takes in the test files among them. When they cannot be known (the
branch was rebased, git cannot make a merge again, or no merge conflicted in a file still there), `tests_related` runs for every file
the branch changes. A step bound to a box runs when an entry of that
box applies to the changed files; a box the manifest leaves empty keeps its step, which ends as
empty, never as passed or skipped. As the handoff starts the runner pushes the branch through Symphony;
its agent turn then opens the pull request.

**Two things are settled before the checks run.** On a host, as the agent's step ends and before the first check:

- **What the push would refuse.** The push refuses a branch that changes a protected path nobody allowed the ticket to
  change, adds a line that looks like a secret, or leaves a `.symphony/manifest.yml` Symphony does not take. The same
  check runs here first, so the agent settles it before minutes of checks run on work that could not be pushed. It is
  told the protected files, the file and line of a secret (never the value), or the manifest's problems. A protected
  path you already allowed is not refused; for one the work needs, the agent asks you, as after a refused push. A
  `note` on the ticket says what is refused. It counts as a refused push: a third one, or the same one with nothing
  changed, fails the run. The push keeps its own check.
- **Dependencies that changed.** When a package manager's file (`package.json`, `pnpm-lock.yaml`, `mix.exs`, `mix.lock`,
  `Package.resolved`, `go.mod` and the like, anywhere but in what the toolchain ignores) is not what it was as the run
  last installed, the manifest's `install` and `prepare` commands run again, shown as another "Install dependencies" step.
  Otherwise nothing is installed again. When it fails, the agent gets the end of its output before any check runs.

**A base branch that moved goes in before the checks, and again before the push.** As the checks of an agent's turn
start, in a run with something to push, the runner fetches the base branch, which Symphony reads from GitHub for it. One
that moved and merges cleanly is merged, so the checks run once, on what the push will hold. One that conflicts goes to the
run's agent at once, in the session it worked in, before any check runs. As the handoff starts the runner does the same
for what moved during the checks:

- It did not move, or the branch holds it: the branch is pushed as it is.
- It moved and merges cleanly: Symphony merges it, installs the dependencies again, and walks from the check
  steps. A step none of whose inputs the merge changed is skipped (below); `tests_last_failures` and
  `plan_checks` state no inputs, so they run. The push follows, and no agent turn is spent.
- It moved and conflicts: the run's agent resolves it in the session it worked in, told the files in conflict and
  what the base branch changed. The steps that read what changed run again and the push follows.

Each is a `note` on the ticket. A run's handoffs take the base branch in, or it asks about a conflict, at most twice, and it never asks
twice about the same one: after that the branch is pushed as it is. A base branch that moves after the push, or a
conflict the agent left, is the PR watcher's (rule R14: a fix run).

**A step that fails twice on the same inputs ends the run.** A machine step that failed goes back to
the agent, and runs again once the agent's step ends. When that step changed nothing the machine step
reads and it fails again, one more round would only say the same: the run on a host ends as failed,
`The "<step>" step failed twice on the same inputs: the "<agent step>" step changed nothing it reads`, with
how it failed and what the agent recorded, and the Conductor reads it as any failed run. That second failure's
`step.completed` says so (`returns_to: end`), so the Conductor's watch does not steer a run that is ending. The agent may
still try anything, a service or a tool outside the workspace included: the second try shows whether it helped.
Two kinds of step are not covered:

- The findings step and the plan's checks step: they read the ticket, which the agent settles by a record with
  no file changed, so unchanged files say nothing of them. Refused checks have their own limit, which asks you.
- An agent step that records `failed` and returns to an earlier step: that is the agent's own decision, not a
  machine's answer on some inputs, and nothing limits how often it does.

**Tests that fail after the base branch moved go to the agent at once.** When `tests_last_failures`,
`tests_related`, `tests_wider` or `e2e_tests` fails in a run on a host and the base branch moved since the run took it in,
Symphony merges the base branch in and hands the failure to the agent in the same turn, before any step runs
again: the failed step's output, that the merge came after the failure, the files it brought in, and to run
the failed test first, which tells in seconds whether the merge fixed it. A `note` on the ticket says so,
and a run that takes over before the agent's turn, after a restart, reads the merge from it and tells the agent the same. The
failure counts against the branch as the step ran on it, before the merge. A base branch that conflicts is left out,
and the agent is told the files in conflict.

**What the agent gets of a failed step.** Its prompt carries the output, up to 12,000 bytes: a longer one
keeps its start and its end, with a line that says how many lines were left out between. The whole output of a failed
test step, or of a command, without the run's secrets, is in a file the prompt names ("The whole output is
in <path>", `symphony-step-output-<step>.log` in the run's own folder), and is the step's `step_output` artifact
on the ticket, cut the same way only past 2 MB. A step that paused on a Question whose answer sends it back to the
code (**Send it back to the code**, or the person's own words) gives the agent the same beside the answer.

**A step that passed on its inputs is not run again.** After a `code` round, a machine step whose last
run in the same run, of the same commands, passed on an earlier head (from a clean workspace, as
it is now) is `skipped` when none of the files changed since that head is one it reads, with the
reason "passed on these inputs at <head>; nothing it reads changed since": the same inputs never pay
twice. The **related tests** that passed on a clean head of the ticket's branch, in this run or an earlier one, run again
only for the files changed since that head ("what changed since <head>, where the rest passed"), and are `skipped`
when no test relates to those. They run for every changed file again once the base branch was merged in, or when a file every step
reads changed. What a step reads comes from the manifest, never from its command text
(`SymphonyElixir.StepList.Inputs`): every step reads `.symphony/manifest.yml`, any lockfile and any
tool versions file (`mise.toml`, `.tool-versions`, `.xcode-version`, ...); a box step reads what its
entries name (`files`, `test_files`, `when`), every file directly in an entry's `dir` (not in a folder
of it: a tool reads its configuration where it runs, `.credo.exs`, `.formatter.exs`, `mix.exs`,
`Package.swift`, a `Makefile`, which the manifest does not name), and, for an entry whose scope the
manifest does not state (a test runner, a wider run, a check whose command is not given its `files`
through `{files}` or `{sources}`, such as `mix format --check-formatted` or `mix compile`, whose
`files` only trigger it, a generated step with no `when`), every file under its `dir` but an
end-to-end suite's own files (`scenarios[].test_files`). Files the toolchain ignores
(`toolchain.ignore`) are no step's inputs. The
`e2e_tests` step reads the paths of the products whose suites it runs. A step whose inputs no file
states always runs: `tests_last_failures` (its work is the last failures), and Symphony's own
`findings`, `plan_checks` and `failed_check`. A failure or a pause since the pass runs it again, so
a person's "Run it again" always runs it; so does another run, or a head git can't diff. An
end-to-end suite's own files are never a source of the related tests tier either, and `run_tests`
refuses them, naming `run_e2e_tests`: a round that changed only them runs no related test at all.

The `findings` step (`symphony:findings`) runs no shell command, while the run keeps its slot. It
keeps the open findings by class from the ticket's history as the step's output, with what Code
Review's change requests still ask for, which the `code` step's prompt carries too. When QA failed
the ticket on the same class in two QA runs (for a finding QA left `unclassified`, on the same step
at the same viewport), the last of those findings is still open and no answer to this question came
since, the step ends `paused` on a Question before any code is written: it lists both findings and
offers "Try another approach" or "Keep this approach". Every answer, an option or the person's own
words, goes to the `code` step, in its prompt. A later QA failure of the same class asks again.

The `plan_checks` step (`symphony:checks`) runs no shell command, while the run keeps its slot. It
guards the handoff of a ticket with a plan: it fails back to the step's `on_fail`, naming them,
while a check of the plan that the coding work proves (a `test` or `removed` check) is
open, and passes at once when none is, or when the ticket has no plan. A `removed` check is the step's own to prove: it searches the checkout for the check's `search`
text, as written, in tracked and untracked files, under the check's `path` when it names one,
records the check as proved when it finds nothing, and names the files that hold the text when it
finds some; a proved one whose text is found again is opened again. A check a run recorded as
proved by a test, or by an attached file of the repository, counts only while the checkout
(committed or not; on a host, the run's own) holds the test the proof names, or the attached file.
Whether anything ran that test, passed it or skipped it is not asked: a test that fails in a test
step sends the run back to the code, and one that fails on the pull request is a red check, which CI
Fix takes. A proof names one test or several (`tests`, each a `file` and its `name`), and all of them must be there. The call that records
it judges it the same way, so what this step would refuse is refused there first, with the same words. A test that names no file, a test that is not there and a file
that left the branch leave the check unproved: the step fails with the reason (`test not found`, the
file that is gone), and Symphony records a `check.reopened`, so the check reads open on the ticket
until it is proved anew. The failure says how each
check is proved, and that a check nothing can prove this way is the Conductor's to waive. The run
asks for it with `ticket_record`'s `check.waiver_requested` (`check_id`, `reason`), one for each
check. While every check still open has such a request of the run without an answer, the step waits:
it neither fails nor asks the person, and the ticket reads "Waiting on the Conductor to decide on a
check". The Conductor's watch looks at a request at once, whatever its interval and turn limit, and
its answer covers each: `waive` (recorded as `check.waived`; with nothing left open the step passes)
or `refuse_waiver` (`check.waiver_refused`; the step fails back to the code with the Conductor's
words). When the Conductor or its watch is off, or its turn on a request ended without an answer
twice (`check.waiver_unanswered`), the step asks the person the question below. With a check open
that the run asked nothing about, the step fails naming those. The Conductor's `waive` (each a
`check_id` and a `reason`) is read at every other turn too. Outcomes bind: Symphony refuses the
Conductor's waiver of a check of kind `outcome`, which only the person's own pick waives, and it
refuses a plan version that removes an outcome check or changes its statement unless the person
asked for something new since the version before it (an `ask.recorded`). So that a check nobody
proves or waives never sends a ticket around for good, each refusal is noted on the ticket, and
when two coding runs in a row were refused with no new plan version and no waiver in between,
Symphony asks the person: send it back for the checks, waive them and pass the ticket on to Code
Review (the pick records each `check.waived`, then moves it), or cancel it. The Implementation,
Rework and Review Feedback lists run it right after `fast_checks`: it reads the ticket's record and the
checkout, never whether a test ran, so a missing proof is said before the tests run, not after. The agent
hears of it sooner still: the answer to the `ticket_record` call that ends its `code` step names, in a `note`,
the `test` checks still open that it has not asked to waive. The note refuses nothing.

Whatever the step list holds, Symphony does not move such a ticket to Code Review while one of
those checks is open: the run ends with `checks_unproved` and a note on the ticket names them.

The `fast_checks` step runs the fast (`cost: fast`) `format` and `lint` checks the repository's
manifest has for the files the change touches that still exist, as the
[`run_checks` tool](#the-run_checks-tool) runs them; `types` runs the slower ones, changing no file.
Each runs from its entry's `dir`. When a check finds something and an entry has a `fix`, Symphony runs the fixes
(the format last), commits the files they rewrote on the run's branch (`style: apply the repository's format and
lint fixes`) and checks again, with no agent turn; the step names the files (`signal_details.formatted_files`)
and the steps after it run on that commit. Before the commit, a `note` (signal `fixes_written`) keeps each rewritten
file with the digest of what the fixes wrote, so a run cut off in between is resumed with a commit of exactly those
files; one changed since is left to whoever changed it. A file that already had uncommitted changes is fixed and left
uncommitted, as is every file when git cannot list the uncommitted ones. With no `fix` nothing is rewritten. What is left then, a finding no tool fixes or a file the formatter
cannot read, is the agent's: the step fails back to `code` with the findings as its output (per
box, the checks that ran and their `check: file:line: message` lines). A check that checked nothing
(the host lacks its tool, it timed out or could not start) is listed as not run, never as a finding:
with no finding, the step ends with no result instead of failing back to the code. An entry with
only a `fix` runs it here too, and the files it rewrote are committed the same way.

The `e2e_tests` step runs
the end-to-end scenarios the change reaches. Which exist is declared in one place, the repository
manifest (`.symphony/manifest.yml`): each scenario with a `run` line, `scenarios[]`, with its
`tool` (`xcuitest`, `playwright`, `cypress`, `espresso`, `maestro` or `other`), the `dir` it runs
from, and what it `needs` (`desktop`, `emulator`). A changed file reaches the part that owns it
(the longest matching path of the map) and every part that uses that one; the step runs every
scenario that covers a reached part or a connection with a reached end, or whose `test_files`
changed (a change to the manifest, Symphony's own file, reaches none); which of the suite's tests run is the
tool's business, never the step's. It is skipped, saying why, when the change reaches no scenario
with a run line, or only suites the run's host cannot run. A
suite that needs the desktop (Symphony.app's, XCUITest, `xcodebuild test -project
UITests/SymphonyE2ETests.xcodeproj -scheme SymphonyE2ETests` from `macos/`)
runs only as a desktop job on a macOS host: the host agent runs its `xcodebuild test` as the desktop user
`symphony-desktop`, one at a time under the host's desktop lock
([infrastructure](design/infrastructure.md)); a run on no such host leaves it to CI, which runs the scenarios a pull request
reaches, and the step says so. Any other suite runs in the run's workspace. Every suite's output is the step's output. A
failing suite sends the run back to `code` with its failing tests and their messages (the first and last lines
it printed when it names none), and the step's
result on the ticket names each failed suite in its reason and keeps that list. The manifest's
`prepare` commands run in the workspace before a desktop suite, and one that fails sends the run
back to `code`; an XCUITest suite that exits 0 but says it ran no test fails. A failing suite is the
ticket's: the step never runs it again on the commit the ticket branched from, whose CI already ran
it (a red base branch is Symphony's own watch, which files its fix ticket ahead of the repository's others,
naming the failed tests; one that a rerun of the same commit passes is retitled as flaky and moves
to the queue's end).
The step never
passes by default: when it could not run (the host refused the job, a suite that could not start), it pauses on a Question in the Inbox naming its cause, so the run stops
before Hand off and nothing is pushed; the answer runs it again, or sends the person's words to
`code`, and starts the run by itself (a step that ran out of time asks the same, with no way past
it): no separate Unblock is needed, whatever option the person
picks. A v5 manifest's end-to-end tests (`macos/Tests/window-tests.json`) are read once, when the
manifest is upgraded in memory: the tests that are on become one scenario covering the first macOS
frontend product. To check a fix to a failing XCUITest test without waiting for the whole step list,
the agent runs that test alone during its turn with the `run_e2e_tests` tool (below); the step's
failing output says so.

The `failed_check` step is the CI Fix run's (TP-1555):
it runs again, on the run's new commit, what failed on GitHub, so a fix is seen to pass before it is pushed.
When the repository's manifest names test runners for the check (`ci[].test_runners`, matched by the check's
name), it runs, with their `before` steps and services, as the test steps do, the test files the check's job names as failed.
It runs all their tests when the job names none, names a test without its file, or names a file that is gone or is not one of
theirs. CI runs the rest on the pushed head, and the Changed tests step does not run again what passed here on the same commit:

```yaml
ci:
  - name: gallery            # the check's name, as the pull request shows it
    boxes: [tests]
    test_runners: [gallery]  # the name of an entry of toolchain.tests
    workflow: .github/workflows/ci.yml
    job: gallery
    source: .github/workflows/ci.yml
```

A runner that reaches no result (its tool or a service is missing, the time ran out, no test of it runs on the
host) leaves the check to CI. The base branch's manifest decides, as for every check. For a check with no
`test_runners`, what failed comes from each red check's own result, as the CI log tool reads it (its
failed steps, annotations and log), for the checks the PR watcher found red on the head the run was
sent for, never from the agent's reading of them. For a red test job it runs the test files the
failure annotations name (else its log), those still in the workspace, in one `mix test`; for a red
coverage report, `mix cover.changed --file <lib file>` for each module it names below 100%; for any
other red job, each failed step it knows how to run outside GitHub (the format, lint, build and
audit jobs' steps, and the Mac checks' build, tests, gallery and script tests, all of them Symphony's own); a failed step that drives an app's window it
does not run, and leaves to CI. A
command that fails sends the run back to `fix` with the output; the run reaches Hand off only when
the step passes. A check, or one step of one, that only CI can prove is not run: the step says "can
only be proved by CI" with the check's name and why, and the push goes ahead. That list is declared
in Symphony (`Phases.ci_only_checks/0`), short, and shown in the Director's Settings › Phases with the
CI fix list: `dialyzer` (its full run), `protected-paths-check` and `pr-description-check` (they read the
pull request on GitHub), the `macos-ci` gate (it sums up the Mac checks), the `ui-adapters-ci` gate (it sums up the UI
adapters' conformance jobs), and the Mac checks' QA signing
identity and update tests (they change the machine they run on). A check that only adds up the
results of other jobs, as backend-ci's "Summarize gate results" does, is not run either: Symphony reads
the workspace's workflow files (`.github/workflows`), and a job that `needs` other jobs and whose
steps are all `run` lines, with no `uses` (nothing checks the repository out or runs an action),
reports on its `needs`. It counts as proved by them, and the step's output names them. The ones of
them that failed are failed checks of the run too and run again as above: one that fails again sends
the run back to `fix`. Any other check the step has no way to run, or can't read, is left to CI: the
step passes, says why in its output and its reason, and CI runs the check again on the push. A CI Fix run sent for a
merge conflict, with no failed check, skips the step. A CI Fix run that does not know which check failed
(its failure record is lost) leaves it to CI the same way.

Agents run none of the commands in these lists: the prompts name no check command, and a run with no
step list leaves them to CI, apart from the test it is fixing and the push check.

Under `phases`, only `qa` has default lists (its stepped passes, below); `code_review`, `landing`
and `epic_review` have none, and their run is one agent session. A kind set to `steps: []` follows
no list either.

Each step has:

- `id` (required): lowercase letters, digits and underscores, starting with a letter; unique in the
  list. It is what `on_fail` names and what the ticket's history records (`step.started`,
  `step.completed`).
- `title` (default: the `id`): the step's name in the Director's timeline and the preview.
- `mode` (required): `machine`, a shell command Symphony runs; `orchestrated`, an agent turn
  Symphony starts from the step's `prompt`; or `delegated`, work the agent does in its session and
  records itself (`ticket_record`).
- `command` (required for a `machine` step, refused on any other): one shell line, or a list of
  entries run in order, each a `run` line with an optional `when` (`always`, the default;
  `macos_changed`, when the change touches `macos/`; `elixir_changed`, when it touches Elixir
  files, `mix.lock` included; `elixir_source_changed`, when it touches an Elixir source or test
  file, `.ex` or `.exs`, and not for `mix.lock` alone). A step whose `when`, or every command's,
  does not hold is skipped with a plain reason that says what did not change ("no Elixir source or
  test file changed"). The step runner gives a machine step `SYMPHONY_CHANGED_ELIXIR_FILES`
  (the Elixir source files, `.ex` and `.exs`, the change touches that still exist; never a
  generated file such as `mix.lock`), `SYMPHONY_CHANGED_TEST_FILES` (the changed test files and the
  tests of the changed `lib/` files; either may be empty, and `mix cover.changed` then runs the
  tests it selects itself, never the whole suite) and `SYMPHONY_CHANGED_SWIFT_TEST_FILTER` (the Swift test
  targets of what changed under `macos/`, `.` for all), read against the merge-base with the
  repository's base branch, uncommitted and untracked files included. The command runs in the
  ticket's workspace in a login shell with the environment an agent gets (its allow-list; Symphony's
  own secrets are removed), with the agent's session closed and its slot free.
- `prompt` (required for an `orchestrated` step, refused on any other): the instructions of its
  agent turn.
- `answer` (an `orchestrated` step only; default none): the answer its agent gives, each field the
  JSON object must hold with its type, `string`, `number`, `boolean`, `list` or `object`
  (`answer: {layout: string, columns: number}`).
- `when` (a `machine` step only; default `always`): the step runs only when the change matches,
  with the same values as a command's `when`; otherwise it is skipped.
- `timeout_ms` (above 0; default 600000, ten minutes, for a machine step, and the agent's turn
  timeout for the others): how long the step may run before it ends with no result.
- `on_fail` (a step id in the list; none ends the run): the step a failure returns to, with the
  failed step's output.

When a command of a machine step fails, the tests its output names as failed are listed after it:
each test adapter reads its own framework's output (today the Swift package one: XCTest's and Swift
Testing's lines), and the list ends on one line that counts and names them. So the step's reason, the
last lines the next turn is given and the output the step keeps name what failed, even when the framework printed the failure early and
thousands of lines after it.

A machine step whose last run of the same commands passed on the commit the workspace holds now,
with nothing uncommitted then and now, is not run again: a run restarted on that commit (an app
update, say) records it `skipped`, naming the earlier pass, and goes on to the next step. A step
that failed since, passed on another commit or with uncommitted changes, or whose commands changed
runs as before; so does a step of Symphony's own commands (the findings, the plan's checks, the
failed check), which read the ticket rather than the commit.
- `no_result_limit` (above 0; default `2`, decision 3 of TP-1085): how many times in a row the step
  may end with no result (its timeout) before the run pauses on a Question carrying the output and
  the ways forward; it never runs again on its own past it.
- `model` (an agent step only; default the run's): the model the step's turn runs with, on the
  run's harness and provider: a model id, or `small` for the run's small model. A run that started
  on a fallback provider keeps its own model, and the step's `step.started` says so
  (`model_ignored`).
- `effort` (an agent step only; default the run's): `low`, `medium`, `high`, `xhigh` or `max`.
- `session` (an agent step only; default the run's one session): a name; the steps with the same
  name continue one agent session, resumed by its id (Claude resumes it; another harness starts a
  new one). `fresh` starts a session for that step alone.
- `repeat` (an agent step only): `walkthrough`, the step runs once per walkthrough step a QA pass
  walks (below), as `<id>_<n>`, or once per group of them the plan made, as `<id>_<n>_<m>…`.

`model`, `effort`, `session` and `repeat` are refused on a machine step. Today only a stepped QA
pass (below) acts on them; an implementation or rework run takes them and runs as before.

#### Stepped QA passes

`phases.qa` also holds `stepped` (default `false`) and `playbooks`, a step list per QA playbook:

```yaml
phases:
  qa:
    stepped: true
    playbooks:
      macos_app:
        steps: [...]     # replaces the default list below
      cli:
        steps: [...]     # cli, web, android_app or a custom kind
```

With `stepped: true`, a QA pass (not an epic review) that runs one playbook with a step list walks
it (`SymphonyElixir.QaAgent.Steps`) instead of giving one agent session the whole playbook. With
`stepped: false`, on a pass that runs two playbooks other than `cli`, or for a playbook with no
list, the pass is one agent session as before. The `cli` playbook may run beside the playbook whose
list the pass walks: the plan then gives each walkthrough step a `surface`, `app` or `cli`, and a
`cli` step's turn runs the brief's commands from a shell in the worktree, with the `cli` playbook's
rules and no app. It runs even when the app did not launch. `phases.qa.steps`, like every kind's `steps`, stays as it was; a file
that sets only `stepped` or `playbooks` under `phases.qa` needs no `steps`. A playbook's list is
checked as any list is, every load error naming its key (`phases.qa.playbooks.<kind>.steps…`), and
must have an orchestrated step `review`, which gives the verdict. Only a playbook's list may run the
QA pass's own commands (below). A playbook's orchestrated step that sets no `prompt` takes
Symphony's prompt for its id, when there is one: `priv/qa_steps/app/<id>.md` for `macos_app`, `web` and
`android_app`, `priv/qa_steps/<kind>/<id>.md` for another kind.

Each step is recorded on the ticket's history under the QA run's `run_id`, so the Director's
timeline shows the pass live. A step's answer rides on its own `step.completed` as structured fields
(`result`, `results`, `plan`, `recheck`, `verdict_summary`; a step whose answer Symphony could not take ends
`failed` with its `reason`), never as a `note`. A step answers `pass` only when every check in its
brief was seen and judged; a part that could not be reached, seen or judged makes it `blocked`.
Machine steps run without a
model, through the QA driver the pass holds. Every pass runs on a host, where the runner's driver
(`SymphonyElixir.Runner.QaStepDriver`) answers the steps' `qa_*` calls with the `ui_*` tools on the
pass's product: `qa_build` is a `ui_start_app` in the product's default launch settings (which
builds the change once per tree) then `ui_stop_app`, `qa_launch_app` a `ui_start_app` with the
launch settings the product declares (`environment`, `api_fixtures`, `appearance`, `page`,
`ticket`), `qa_check_app` a `ui_app_status`, `qa_quit_app` a
`ui_stop_app`, `qa_open_place` a `ui_open` of one of the app's places, `qa_check_places` the check of
the places the change reaches, and `qa_gallery` a `ui_catalog_list`, with no app started when the gallery's own program
answers; the gallery's pictures are drawn with the
product's catalog, on the change and on its base. A setting `qa_launch_app`
is asked for and the product does not declare is refused, and the step ends as an environment fault:

- `symphony:qa_pre_checks`: the steps a recorded test proves, proved as recorded (nothing is read from CI);
- `symphony:qa_places`: the app's named places (the manifest's `places`) the change reaches, by a
  place's own entry or the files of its screen, each opened from another one and proved, with no agent;
  with none reached it passes at once, and a failed one names each place that failed and why;
- `symphony:qa_build`: the app Symphony built for the commit (`qa_build`); a failed build fails
  the step;
- `symphony:qa_launch`: `qa_launch_app` on the data the app starts on by itself, at the QA target's window size and in
  its appearance (one no check names is left to the app, and the output says so), then `qa_check_app`; an app that is
  not healthy fails the step, and the agent steps between it and the quit are skipped. It always
  runs: a pass with nothing on screen to judge rests on the app building, starting and checking
  healthy. When the plan answered `needs_app: false` and no walkthrough step is walked, the agent
  steps between the launch and the quit (the design check) are skipped, saying the
  plan found nothing on screen to judge, and the review's `pass` is a `pass` with `scope: none`,
  accepted on the app check like any such pass. It is the pass's health check: every agent step
  that drives the app (a walk, a recheck, the design check) gets a launch of its own, below;
- `symphony:qa_gallery`: the Component Gallery pictures the change changed. The gallery of the
  change's app and the gallery of its base's app (the merge-base of the head with the base branch,
  built from a checkout of its own, as its own manifest says, once its toolchain's `install` and `prepare` ran there) each draw every entry and state that can differ, in one run of the gallery,
  each named its width, the QA target's, and its appearance, the QA target's (light and dark for `web` and
  `android_app`, and every one the app declares when no check names one), and the pictures are paired
  by file name and compared by their decoded pixels: a picture that differs, or that only the change has, is judged; one only the base has is listed as removed
  and not judged. An entry can't differ when both galleries say it is drawn from the same (its story, the components, styles, fonts and
  pictures its page loads, whatever the names its build gave them): it is left out, on both sides, and told as such. A web Storybook built by Vite says so. Of any other gallery, or when it can't be told, every entry is drawn. A change to what
  every page loads, a global style or the Storybook's own set-up, has every entry drawn too. Not seen: a file of the app whose path a story's code puts together as it
  runs. The base is drawn once at each width: Symphony keeps its pictures for the repository's later QA passes, of any
  ticket and on any host, the pictures of each width as a set of their own, under a key made of the base's git tree, the part, that width, each
  appearance, the run image and architecture, the adapters', the runner's and the runtimes' versions, the run's internet access and
  allowed hosts, its services' images, its secrets' values (hashed inside the run with all the rest, and never sent) and the day (and, for a part that is no web page or a host with no run
  image, the host and its system's version). A pass asks for each width it draws at, whatever other sizes the passes before it drew: one whose keys are all kept, with every picture it compares, checks out, prepares and draws nothing of the base. A set also holds the list of its gallery's
  entries, which says what to draw, and the pictures passes drew so far: one that lacks some has those alone drawn and added. At
  the widths with none kept, or damaged ones (which are removed), and at no other, it draws the base and keeps each set, 500 MB at most, sent in pieces of 95 MB at most and kept once every piece and the
  whole's SHA-256 are in. The change's own pictures are kept the same way, by the git tree of its commit, once drawn: a
  pull request squashed or merged while up to date with its base branch leaves that very tree on it, so the next ticket's pass finds its
  base drawn. One merged behind its base branch leaves another tree, which the next pass draws. They are not kept when the
  workspace holds changes that are not in the commit, or when the manifest the pass goes by (its toolchain, checks and secrets are the
  base branch's) is not the commit's own. The step's output says whether the base's pictures
  came from the store or were drawn, why, whether the change's were kept, and the seconds each side took; its end on the
  ticket says it in one line ("Change: 20 pictures drawn in 14 s, 1108 left out, drawn from the same as the base's. Base: 6 read from Symphony's store in 1 s. 6
  changed, 14 new, 0 removed."; with one size read and the other drawn, "Base: 572 read from Symphony's store in 3 s, 572 drawn in 70 s."; with some of one size's kept, the same), and ends with what
  the store was asked for and did not have ("Symphony's store was asked for base a7a8474b9200 at 390 px wide: none are kept drawn the same way today."). A repository keeps the twenty sets kept or read last (ten trees at two sizes), and none longer than two days
  after: the others are removed when the next ones are sent. A web gallery's entries are drawn as many at once as the run has cores, each
  in a browser context of its own, with a CSS animation or transition that ends drawn ended and one that never ends as it is before it starts, so a picture is the same
  whatever is drawn beside it. The two sides are drawn one after the other, since their galleries are served at the same address. The pictures to judge are copied into the pass's evidence folder, kept on the
  ticket, and named in the design check's prompt, which calls `qa_gallery` for
  none of them. A step that could not draw or compare (no width to name, no build of the base, entries that
  were not drawn, counted under each reason, a gallery that ended early, naming the entry it was on)
  fails with its reason and never hands the design check every entry. Each side's gallery is
  its own manifest's, drawn with its `draw_args` by its built program, with no window opened. A base whose
  manifest declares no gallery for the product, or names no `{list}` in them, is never run: every picture of the change is then new and judged, and the step, the plan and the design
  check are told there was no base to compare with, and why. A change whose own name no `{list}` fails
  the step before anything starts, told to merge the base branch when its manifest has it, else to
  change the manifest. It is skipped when the plan found nothing on screen to judge. When no picture changed
  and the plan names none of the app's screens (`screens`), the design check is skipped, saying so,
  and no session starts for it;
- `symphony:qa_quit`: `qa_quit_app` for every app the pass launched;
- `symphony:qa_attach`: the files in the pass's evidence folder (beside the clone, never in it),
  with those the steps named kept on the ticket, and any named but missing or that could not be kept, with why.
  The folder is removed when the pass ends.

Before each agent step that drives the app, Symphony readies the app for that session. An app that runs
on the same build in the launch settings the step needs (its environment, fixtures, page and ticket) is
handed on as it is, its window set to the step's size and the desktop switched to its appearance: neither
restarts an app. Any other is stopped and launched anew: another setting or build, an app that ended, or one a step
left rotated, at another font scale, in reduced motion or on one of its catalog's entries. One that names no
appearance is put back in the one it was launched in. An app that does not draw the appearance it is switched to
fails: the ticket and the review are told, and the step gets a fresh launch. The
session's prompt says when its app stayed open from the step before, and that it may not be on the page its
launch opened.

A step that does not pass on an app another step drove before runs once more on a fresh launch, and that
second run's answer counts; where the first answered `fail`, the review judges both. Both runs are on the
ticket: the first says it ran on an app that stayed open, the second that it ran again on a fresh launch. A step that passed, or that needs what the pass lacks
(`unprovable`), does not run again. A walk step whose plan check has a `setting` (a group: its first
step's) gets the app in it: `environment: live`, or `environment: fixture` with the fixture as
`api_fixtures`, its `window` size, its `appearance`, and where the walk starts. That is its `place`
when the app declares places (`{"name": "ticket", "params": {"id": "SHOP-410"}}`): Symphony opens it
and reads its proof on screen before the session starts. An app another step drove that does not get
there is started anew once; one that still does not ends the step as an environment fault with the
place, what is shown and a picture, with no session. What the review raises on such a step is a finding,
and fails the pass, only when the app failed to show the place (its proof did not
show, or the app said so, ended or hung as it was opened) and the change reaches it; else the pass is blocked and
the text is kept with the fault. The fixture goes in the directory setting that holds its folder, by the
name the app declares (`api_fixtures` is the Mac app's); one no setting holds is the same fault, and
an app that declares no directory setting is started as it is, its server seeding the data, and the session is told so. An app with no places starts on the check's `page`. The `page` is data the plan's check holds, never words: `{"view": "tickets"}` opens
that page of the window (`qa_launch_app`'s `page`), `{"ticket": "SHOP-410"}` that ticket's page
(`ticket`), and both the ticket's page over that page, so a check about a ticket's page starts on it
with no navigation. Grooming writes it that way, and an answer that gives free text is refused with
the field's path. A plan written before it, whose `page` is free text, is read into the same data
and never refused: a ticket identifier in the text is that ticket's page, a page's name or title
that page, and text that names neither leaves the page to the session, which the prompt says. Any other
session gets the default launch at the QA target. After `qa_check_app`, the session's prompt names
the app's PID only when the driver reports it running then, with the setting it is in; a launch
that failed, or an app no longer running, is said with why and no PID, so no session is handed the
PID of an app that quit.

A failed machine step goes to its `on_fail`, else the pass ends `blocked` with its output. An agent
step is a turn with the QA tool scope that ends with its answer file, checked against its `answer`;
one that misses it is asked once more, its refused answer still in the file, then fails on to its `on_fail`, else to the next step, so the
review sees it. Four steps are read by id: `design_check` is given the Gallery step's pictures and
skipped as above; `plan` must brief every walkthrough step the pass walks
(a `walk` entry whose `step` is its number), or it is refused and asked again; `review` records the
verdict with `qa_verdict` in today's contract (or writes it to its answer file), or asks for a
recheck, `{"recheck": [brief, ...]}`, at most three sessions of at most twelve briefs: each brief
runs as a fresh turn of the list's `repeat: walkthrough` step, or one fresh turn for the briefs that
share a `group`, between the launch and the quit and attach steps run again, then the review runs
again; a brief whose `step` Symphony marked `unprovable` is refused and asked again, so a marked
step gets no recheck session either. Past two rounds the pass is `inconclusive`. A walk-style answer's `status` is `pass`,
`fail`, `blocked`, `unprovable` or `plan_mismatch`: `unprovable` is a step that needs a QA tool
the pass does not have, or data or a server its app cannot be started on there, with what it needed; `blocked` is a step
that could not be judged for any other reason (a harness fault, an empty state).

Symphony checks the plan before any session walks a step, from data, never from a step's words. Before the
`plan` session, a walked step whose plan check's setting is the live server, on a pass that does not
run it, or a fixture directory the worktree does not hold, is marked `unprovable` with what it
needed; the plan is told so and briefs it no more. Each of the plan's briefs may name, in `needs`,
what its step needs that a pass may lack, in fixed shapes: `{"kind": "tool", "name": "qa_drag"}`,
and, which the plan is told of for an app started on data the pass picks,
`{"kind": "fixture_page", "fixture": "<directory>", "page": "<page>"}` or `{"kind": "server"}`. A
fixture is named by its path in the checkout (`macos/Tests/Fixtures/director-app/update-paused`) or
by its directory's name among the state fixtures (`update-paused`), and so is a plan check's fixture
setting: Symphony looks for either in the worktree. A `needs` in another shape is refused and asked again. Once the plan answers, Symphony checks each need
against the QA driver's tools, the live server and the worktree's fixtures, and marks the steps
with one the pass lacks before the first walk session. A marked step gets no walk session: a group
that loses every step starts none, and a pass whose steps are all marked walks none. The review is
given the marked steps as settled; Symphony puts each in the verdict itself, `unprovable` with
what it needed in its `details`, and drops any step the review wrote for the same walkthrough step
(under Symphony's name or one that opens with the step's number), so each marked step has one
entry. The QA report lists each one
with what it needed, and the ticket's record has its evidence event with that status and those
details. Such a step keeps `unprovable` on any pass, and is decided as the steps QA cannot prove
here are (see [QA passes](#qa-passes)): the pass is decided by its other steps and the steps a
recorded test proves, and with nothing left to prove, the person is asked at once.

On a ticket QA judged before, the pass is given what the earlier passes decided, read from the ticket's
record when Symphony builds the pass (`SymphonyElixir.QaAgent.EarlierPasses`): the last verdict's head, its
steps with their status and details, and the files changed since that head; the older verdicts' steps that
passed or failed, where they say something no newer verdict says; and the findings, with how a run
answered each. The plan puts each step's share in its brief (`earlier`), which is all a walk session gets of
it; the design check and the review read it whole. A difference an earlier verdict ruled not a failure stays
a remark while it measures the same, a finding a rework answered is rechecked first, and an earlier
ruling stands unless this pass measured something different or a file changed since touches it: the review
says which when it reverses one. A pass that is one agent session gets the same, and a ticket's first pass
gets none of it.

What an earlier pass approved is judged again only when something changed it. The plan reads what changed since the
head of the last verdict and lists in `stands`, with why, each walkthrough step that verdict passed and nothing
changed since. Symphony takes it only for such a step whose check is still proved, starts no walk session for it, and
puts it in the verdict as passed on that head, unless the review saw it fail. The plan's `screens` name only those with
an open finding, changed since or never judged. Of the Component Gallery, the design check is handed the pictures that
differ from the ones the last design check judged, which Symphony keeps; when they can't be read, it is handed every
one. A difference seen in something approved and unchanged is a remark, unless it keeps a person from doing what the
ticket asks.

The plan groups the walk. A walk session costs minutes before it checks anything (reading its
brief, finding the window, reaching the screen), so the plan gives the same `group` to the briefs
that sit on the same screen or need the same app state (the same `where`, `launch` and window size,
and no fresh app start between them). Once Symphony takes the plan it expands the
`repeat: walkthrough` step into one walk step per group, in the order of each group's first
walkthrough step, and one per brief with no `group`, as before. A `cli` brief is never grouped with
an app brief. A grouped walk reaches the place once and judges each step in turn, and answers
`results`, one object per walkthrough step (`step`, `status`, `expected`, `actual`, `why`, `details`,
`evidence`) in place of the single step's fields. An answer that misses a step, or gives one a status
other than the four above, is asked once more; a step still without a result is then not judged
(`blocked`), never passed, and the others keep theirs. A result that is not a pass says in `why`, in
one sentence, the defect or what was missing: it is what the step's line reads, where `actual` is the
whole account. One without it is asked once more, then taken as it is. So is an answer, of any step but the plan and the review,
with an `evidence` entry that names no file of the pass's evidence folder, none kept on the ticket and no URL (such as a path with a
caption after it): the agent is told which entries, in the same session, and what an entry is. The review reads one answer per walkthrough
step, the evidence step reads each step's `evidence`, and the step's `step.completed` holds
`results` (at most 20 `{step, status, expected, actual, why}`), which the Director's timeline lists one
line per walkthrough step.

The mechanical rules are the pass's as before: each turn's timeout (`auto_review.timeout_ms`) and
`execution.limits.tokens_per_issue` (counted across every turn of the pass). A stepped pass does not
count its turns against `auto_review.max_turns`: its list bounds them.

`macos_app` and `web` walk the default list below when
`stepped` is on and the file doesn't set `phases.qa.playbooks.<kind>` (its prompts are
`priv/qa_steps/app/*.md`, each with only the playbook rules its step needs; the plan alone reads the
playbook's screen rules). Each playbook's prompts are its platform's: what one platform alone needs
stands in the file between `{{for:<playbook>}}` and `{{end}}`, and a prompt that names a tool the
platform's adapter does not offer does not compile. `android_app` has no default list yet: no real
pass of it has been walked in steps, so it stays one agent session, which opens the app's places with
the same `ui_open` and `ui_places`. The list works for it as it is: give it under
`phases.qa.playbooks.android_app.steps` to walk its passes in steps. Once a real pass is proved, the
kind joins `@stepped_by_default` (`SymphonyElixir.Config.Schema.Phases`), and the Mac app's
`PhaseDefaults.steppedByDefault` with it. An app with no catalog of components skips the Gallery step. Each step
that names a place is put there by code before its session, on every platform alike. The design check
judges the QA target's appearance, and light and dark for `web` and `android_app`, as their playbooks ask. Those prompts and
the built-in playbooks that drive an app are built when Symphony compiles: their step statuses and the QA
tools they list come from one definition each, and a prompt that names a QA tool the driver does not
serve, a status outside the list or a window size by hand does not compile. The window size a session
is told comes from the QA target or its step's setting:

```yaml
phases:
  qa:
    playbooks:
      macos_app:
        steps:
          - {id: pre_checks, title: Pre-checks, mode: machine, command: "symphony:qa_pre_checks", timeout_ms: 60000}
          - {id: build, title: Build the app, mode: machine, command: "symphony:qa_build", timeout_ms: 1800000, on_fail: quit}
          - {id: places, title: Open the places the change reaches, mode: machine, command: "symphony:qa_places", timeout_ms: 1800000, on_fail: plan}
          - id: plan
            title: Plan the pass
            mode: orchestrated
            session: lead
            effort: high
            answer: {needs_app: boolean, walk: list, screens: list}
          - {id: launch, title: Launch the app, mode: machine, command: "symphony:qa_launch", timeout_ms: 300000, on_fail: quit}
          - id: walk
            title: Walk a step
            mode: orchestrated
            repeat: walkthrough
            session: fresh
            model: small
            answer: {status: string, expected: string, actual: string, details: string, evidence: list}
          - {id: gallery, title: "Draw the Gallery and compare it with the base's", mode: machine, command: "symphony:qa_gallery", timeout_ms: 3600000, on_fail: quit}
          - {id: design_check, title: Design check, mode: orchestrated, session: fresh, model: small, answer: {status: string, expected: string, actual: string, details: string, evidence: list}}
          - {id: quit, title: Quit the app, mode: machine, command: "symphony:qa_quit", timeout_ms: 60000}
          - {id: attach, title: Attach the evidence, mode: machine, command: "symphony:qa_attach", timeout_ms: 60000}
          - {id: review, title: Review and verdict, mode: orchestrated, session: lead, effort: high}
```

The plan names the app's own windows, sheets, panels and menus the design check judges
(`screens`), and no Gallery entry: the Gallery step finds those. A file that sets its own list keeps
loading: a list without the Gallery step gives the design check no Gallery pictures, and a plan
answer that still names `gallery` is read without it. Settings › Phases edits `stepped` and each playbook's list
(pick QA, then the list), and each agent step's `model`, `effort`, `session` and `repeat`.

A list is refused when `symphony.yml` loads, with the step named: an `on_fail` that names a step not
in the list, failures that can loop through steps none of which is delegated (`build` returning to
`tests` returning to `build` would run the same commands again on the same code), a machine step
with no command, an orchestrated step with no prompt, a `command`, `prompt`, `when` or `answer` on a
step of another mode, an `answer` field with a malformed name or an unknown type, two steps with one id, an unknown key, and an unknown kind. A running Symphony keeps
the list it last loaded until the edit is fixed (see `symphony check`).

**Upgrading.** A `symphony.yml` without `phases` loads as before and follows the default lists.
A file that sets a coding kind under `phases` is migrated: the key is dropped when Symphony starts.
A file that sets `phases`
is refused by a build older than this one (an unknown key), so set it only once Symphony runs a
build that has it. The same holds for a step's `answer`, which a build older than TP-1394 refuses.

## `WORKFLOW.md`

Repo workflows use Markdown with optional YAML front matter:

```md
---
hooks:
  after_create: |
    git status --short
prompts:
  pr: |
    You are working on PR {{ pr.url }}.
push_check:
  command: scripts/push-check
verification:
  dev_server:
    start_cmd: "pnpm dev --port $SYMPHONY_VERIFICATION_PORT"
    health_check_url: "http://localhost:${SYMPHONY_VERIFICATION_PORT}/healthz"
validation:
  - mix test
auto_review:
  playbooks:
    macos_app:
      paths: ["macos/Sources/**"]
---

You are working on {{ issue.identifier }}.
```

The front matter accepts only `hooks`, `prompts`, `push_check`, `verification`, `validation`,
`human_actions.enabled`, `playbook` and `auto_review.playbooks`; any other key fails the
repository's workflow, except a key the contract has since removed and still tolerates
(`SymphonyElixir.Config.RepoWorkflowSchema` lists them): it loads and is dropped, so a WORKFLOW.md
written for an earlier release keeps working. `hooks`, `verification`
and `auto_review.playbooks` are merged over `symphony.yml` key by key, with the repository's value
winning (see [`auto_review`](#auto_review) for playbooks).

The body is the repo-specific issue prompt template. `prompts.pr` is used for explicit PR runs.
Before either rendered template, Symphony injects a managed runtime context with workspace,
untrusted-input, scoped-tool, secret-handling, and final-response rules. `WORKFLOW.md`
should add repository commands, conventions, validation gates, and handoff policy rather than
duplicating those Symphony-owned rules. The repo workflow front matter is intentionally small;
operator/runtime settings belong in `symphony.yml`.

### Workspace hooks

`hooks` runs shell scripts in the workspace at four points: `after_create` (when the
workspace is new), `before_run` and `after_run` (around every run), and `before_remove` (before the
workspace is deleted). A failing `after_create` or `before_run` fails the run; `after_run` and
`before_remove` failures are logged and ignored.

```yaml
hooks:
  after_create: |
    mise exec -- mix deps.get
  timeout_ms: 60000                 # every hook; default 1 minute
  after_create_timeout_ms: 900000   # after_create only; optional
```

- `timeout_ms` bounds each hook run. It defaults to 60000 (1 minute).
- `after_create_timeout_ms` bounds `after_create`, which usually installs dependencies. When it is
  unset, `after_create` gets the larger of `timeout_ms` and 600000 (10 minutes).
- When a hook times out, Symphony logs its last 20 output lines (`output_tail=`), so a hang can be
  told apart from a slow install. A hook on this machine is stopped, with everything it started.
  For a hook on an SSH worker, Symphony closes the `ssh` session, but the hook can keep running on
  the worker.
- A timed-out `after_create` on this machine is run once more, in the same run and the same
  workspace, so it can pick up whatever the first try got done; the retry doesn't count as an agent
  attempt. Write `after_create` so it is safe to run twice. A second timeout fails the run.
- When `after_create` on this machine fails or times out, the workspace is kept, and the next run
  runs `after_create` again in it before the agent starts. Until it succeeds once, Symphony keeps
  an empty `.<issue>.after_create_pending` file beside the workspace.
- A timed-out `after_create` on an SSH worker is not retried, and the next run doesn't run it again
  either, since the first try may still be running there. The timeout fails the run.
- While `after_create` or `before_run` runs, the agent stall timeout (`execution.timeouts.stall_ms`, 5
  minutes) and the watchdog (`watchdog.no_progress_threshold_ms`) wait for the hook's own timeout,
  so a long install isn't ended as a stalled run. Their clocks start again when the hook ends.
- A run that is stopped while a hook runs on this machine stops the hook too.
- Hooks run outside the agent sandbox, so a worktree's `after_create`, on this machine or an SSH
  worker, runs on the base branch's tree: even when the worktree is created on a branch an agent
  already pushed to (a rework, a PR run, a workspace made again), Symphony detaches it at the base commit for the hook
  and checks the branch out again afterwards. The worktree's ignored files (`deps/`, `_build/`) are
  removed before the hook, which installs them again. A worktree with uncommitted changes skips the
  hook with a warning. `before_run`, `after_run` and `before_remove` run in the agent's checkout, so
  they should run nothing from it. See [security](security.md#workspace-hooks-run-outside-the-sandbox).
- `before_remove` gets the branch in `SYMPHONY_BRANCH`, its GitHub repo in `SYMPHONY_REPO`, and
  why the workspace goes in `SYMPHONY_REMOVE_REASON`: `terminal` when the ticket reached a
  terminal state, which `SYMPHONY_ISSUE_STATE` names; `cleanup` for the removal allow list's other
  reasons, a restart or the workspace lifecycle sweep, with `SYMPHONY_ISSUE_STATE` empty. A hook that
  closes the branch's pull requests should close them only for `terminal`. A stop of a run (Stop Run,
  `mix symphony.stop`) and a move to a state that isn't terminal, such as Backlog, remove no
  workspace, so they run no `before_remove` (see [workspace cleanup](#workspace-cleanup)).
- A hook on this machine runs Gradle without a daemon: Symphony appends `-Dorg.gradle.daemon=false`
  to the host's `GRADLE_OPTS`. Gradle then never hands the hook's build to a daemon an agent
  started inside its sandbox, and the hook leaves no daemon behind.

Each repository's `WORKFLOW.md` sets its own hooks and timeouts.

### Scoped GitHub tools

Agents reach GitHub only through Symphony's scoped `github_*` tools: `gh` itself is refused in the
agent sandbox. Each tool acts on the session's `origin` repository and refuses repo, remote, branch
and ref arguments. The read tools are given to every run kind, the reviewer and QA included; the
others to the implementation runs.

| Tool | What it does |
| --- | --- |
| `github_get_pull_request` | Reads the run's pull request (the current branch's; in QA, the one it judges): title, description, state, URL and branches. |
| `github_get_pr_checks` | Reads its checks: names, status and conclusions. |
| `github_list_pr_comments`, `github_list_pr_review_comments`, `github_list_pr_reviews` | Read its comments and reviews. |
| `github_get_failed_run_log` | The same read as `github_ci_log` for its latest failing run, so the run's id need not be known: the newest attempt that failed, or the one `attempt` names, and the answer says which. |
| `github_ci_log` | Reads a failed job's log: pass `run_id` (a run's failed jobs), `job_id` (one job) or `pr_number` (a pull request's failed checks). A run that was run again has several attempts: `attempt` names the one to read, else it is the newest that failed, and the answer names the others. Each job (at most 10) comes with its failed steps, its annotations, what Symphony knows of the runner when it is one of its own (`runner`: what the job shares with others, how full its Docker disk got, whether it failed for the runner) and its failed steps' log: whole up to 400 lines a job and 40,000 characters an answer, else its end, with how to read the rest (`job_id` and `from_line`). `failed_only` (default true) refuses a job that did not fail; `false` reads every job and step. A run or job of another repository is refused. |
| `github_ci_runs` | Reads the repository's workflow runs on any branch, `main` included, and changes nothing. Lists runs (`workflow`, `on_branch`, `commit`, `result`, `limit`), each with its number of attempts and what the earlier ones came to; `run_id` gives one run's attempts (or the one `attempt` names), their jobs and its artifacts; `artifact_id` (and `file`) an artifact's text files. |
| `github_fetch_origin`, `github_sync_base` | Fetch `origin`, and merge the base branch outside the sandbox. |
| `github_create_pull_request`, `github_update_pull_request_body`, `github_add_pr_comment`, `github_reply_to_review_comment` | Open the pull request and write on it. |
| `github_push_branch` | Pushes the branch (see [Push check](#push-check)). |
| `github_merge_pull_request` | Squash-merges it, only in `Merging` with every check green. |

A tool that fails answers a short `code` and a `message` in plain words. When a `gh` or git command
failed, the message is what GitHub or git said and how the command ended (`github_refused`,
`git_failed`), never the command or the text the agent sent. When GitHub refuses to open a pull
request, Symphony looks up why and says what to do: the branch is not on GitHub yet
(`branch_not_on_github`, with who pushes it: Symphony at the `handoff` step for a run on a host), its
pull request is already open (`pull_request_already_open`, with its `url`), it has no commits of its
own (`no_commits_for_pull_request`), or it is the base branch itself (`branch_is_base`). When Symphony's own code failed, the answer is `tool_failed`: it
names the tool, says the fault is Symphony's and gives a `reference`. The ticket's `tool.crashed` event with
that `reference` holds the error and its stacktrace, wherever the tool ran, as does the log line with the
same `reference=` of the machine that ran it. An argument of another shape than the tool takes (text where
a list goes) is `argument_shape`, with the argument and the shape wanted.

The epic review uses `github_ci_log` to name why CI failed on the commit it reviews (on a host,
where the sandbox has no GitHub tools, its prompt lists the CI runs Symphony read instead), and Symphony
quotes the same log (failed steps, annotations, the last 60 lines of each failed job) in the
follow-up it files for that CI. The CI Fix run gets the failed log in its prompt, as before.

### Ticket tools

Every run kind, the reviewer and QA included, gets these tools on the current ticket's own history
(its ledger of events), which take no ticket argument; the reviewer gets all but `ticket_events`:

| Tool | What it does |
| --- | --- |
| `ticket_events` | Reads the ticket's events, oldest first, each with its id, seq, time, type, actor, summary, payload, head and artifacts (`{id, kind, label, url}`). `types`, `since` (ISO 8601, exclusive), `run_id`, `open_findings` (the findings QA has not confirmed fixed: open, resolved awaiting QA, reopened; each finding's `finding.recorded` carries `finding`, its `state`, resolution, the head it was resolved on, the event that reopened it and the resolution that event superseded) and `limit` (at most 200) narrow the read. |
| `ticket_record` | Records one event: `finding.resolved`, a delegated step's `step.completed` (Symphony records its start, and a `step.started` of a step the run has open records nothing again; its `outcome`: `passed`, `failed` with the step it `returns_to`, `paused` with the `question_id` it waits on, `skipped` with a `reason`; Symphony records machine and orchestrated steps, and refuses them from an agent), `evidence` (with an optional `proof`: the walkthrough step and its `tests`; `measures`, each measured value as `name`, a number `value`, `unit` and an optional number `expected`; and for a QA step its `step` and its answer as `result`: `status` and optional `expected`, `actual` and `measures`), `checklist.answered`, `check.proved` (a check of the plan by its `check_id`, and how it was proved: `by` `test` with its `tests`, each a `file` and a `name`, or, in a QA run, `qa` or `design`; recorded once per check and head, refused as `unknown_check`, with the ids the plan holds, for any other id, and as `proved_another_way` when the plan has the check proved another way: a `test` check takes a `test`, and a check QA walks or judges against a design takes `qa` or `design` from a QA run) and `note` (with an optional `tag`: `discovery` or `base_fault`) in any run, `finding.recorded` in a QA run, and `brief.written` (the ticket's brief: `text` and `walkthrough`, prose with no backtick) in an implementation, rework or review-feedback run. Symphony fills the run, run kind, phase and head. `artifacts` are files under the workspace or the run's `$TMPDIR`, kept in the artifact store: a tool argument, never a payload field. In a run on a host the two folders are the sandbox's own (its clone, and the `$TMPDIR` the host sets: `/tmp` in a Linux sandbox, `/private/tmp/sy/<8 hex>` in a macOS one): the runner checks each path there, reads the file (at most 25 MB) and sends its name and bytes to Symphony with the call, which keeps them with the event under the same size and type checks; a refused path names the two folders. Nothing is accepted and then dropped: a payload field the type lacks (`artifacts` inside the payload included) or a value out of shape is refused. The tool's description lists every type's payload shape, generated from the event catalog. A refusal (`unknown_type`, `not_allowed` with the types the run may record, `invalid_payload` naming the fields, `unknown_finding`, `review_change` for a change Code Review asked for, which only the next review closes, `already_resolved` naming the resolution, `no_head` for a resolution with no head that fixes it, `unknown_parent`, `invalid_artifact`) returns the type's schema and its one-line shape and writes nothing. |
| `ticket_plan` | Reads what a groomed ticket works from, with no argument: `ask` (every `ask.recorded`, oldest first: `text`, `source`, `from`, `at`, `event_id`, and `replaced: true` on a parent's ask that its later one replaced), `plan` (the newest `plan.written` without its checks, with its `event_id` and `at`; `null` for a ticket with no plan), `checks` (the plan's checks, each with its `state`, `open`, `proved` or `waived`, the newest proof in `proved_by` and the waiver in `waived`; the app state a `qa` check needs is `needs`) and `notes` (the notes tagged `discovery` or `base_fault` of the ticket and of its parent, each saying which it is `on`). Each ask's `text`, the plan's `text` and each sub-ticket's `ask` are wrapped as untrusted text (`<linear_ticket_plan>`), as in the prompts. |
| `ticket_items` | Reads the items the run's kind must answer, with no argument: the points the Conductor recorded on the ticket (`item.recorded`, its answer's `items`), each with its `id` (`i1`, ...), `text`, the `junction` that asked, its `state` (`open` or `answered`) and the `answered` answer, and the `open` ids. A run answers each with `ticket_record`'s `item.answered` (`item_id`, `answer`, `evidence`), refused as `unknown_item`, `not_allowed` (another run kind's) or `already_answered`. The `review_verdict` and `qa_verdict` tools refuse any verdict while one of their run kind's items is open, naming the ids; `ticket_record` refuses an implementation or rework run's `step.completed` of `code` or `handoff` with `passed` the same way (`items_open`, with the `open` ids). It also refuses one of `handoff` while the ticket's branch has commits no pull request carries (`no_pull_request`): the run opens it with `github_create_pull_request` and ends the step again. A run with an open item is told in one line of its prompt to fetch them; their text is never in the prompt. |
| `ticket_repo` | Reads the repository the ticket belongs to, from its record, with no argument: `key`, `github_repository` (`owner/repo`, `null` when it has none), `base_branch` and `workflow` (the `WORKFLOW.md` Symphony reads: `file`, `source` `ref` or `local`, and `read_from`, the remote base branch or the file's path). A ticket whose record names no configured repository is the `no_repo` refusal, logged. An implementation or rework run's prompt carries the same attributes in its runtime context. |

### The `run_tests` tool

A coding run (not the reviewer, not QA) runs tests with `run_tests`, which takes `files`, the paths of
test files relative to the workspace, and `tests`, single tests, each a `file` and the `name`
`list_tests` gives it: at most 20 of both a call (`too_many_files`), since the full suite is the step
list's and CI's. A path that is no file from the workspace's root but is one in a folder exactly one part of
the manifest owns (`src/map.test.ts` in `apps/site`) is that file; in several, it is refused with each. They run in the run's workspace (one on an SSH worker is refused). It returns the counts (`passed`, `failed`, `skipped`,
`excluded`), the duration, at most 20 failures (each its `test`, `location` and the lines that say why, and, when
the results name the test for certain, the `file` and `name` that `tests` takes back; plus
`more_failures`) and, for a runner whose command broke or gave no result, `errors` with why, its
`exit_status` and 40 of its lines, the first and the last with how many were left out between. A runner whose results
Symphony cannot read (`tool: shell`, `other`) is one test, whose failure gives the first and last 8,000 bytes in all. On a host, the services a file's runner needs start
before it; one that does not start is such an error, which names it, and no test counts as failed. It records the result on the ticket as `tests.ran`, with the
files that ran.

For a new kind of test file, which no test runner of the manifest takes, the call may carry how to run it:
`runner`, one entry of `toolchain.tests` (`name`, `test_files`, `run`, `tool`, `source`, and any other field an
entry has). It is checked as the manifest is, and its problems are returned (`not_accepted`). The file runs with
it as with any other runner, without the secrets the entry names. Once a test passed or failed, Symphony writes
the entry to the workspace's `.symphony/manifest.yml`, so later calls and later runs have it; when the runner
gave no result (its command is not found, it broke before the tests or ran out of time), nothing is written. The
answer's `manifest` says which, with the entry as written. A runner whose tool Symphony has no reader for gives
its result by its exit status, so any failure but a missing tool counts as a failed test. `runner` is refused
when every file has a runner already (`runner_not_needed`), or when its name is taken.

A file or a test runs again whenever something its result rests on changed since its last run, with
no count: any file of the workspace git does not ignore, uncommitted and untracked ones included, or a
service the run started. A commit changes no file. With nothing changed it is refused
(`nothing_changed`) with the result it had, unless its command broke or gave no result then (a build error,
a failed `before` step, a timeout): what stopped it may lie outside the files git knows, as dependencies not
fetched do; a test is too when its whole file passed in that state and the run skipped nothing, or names the
tests it skipped and this one is not among them. A
call with something left to run runs it and names the rest in `not_run`. The state is kept on the
`tests.ran` as `workspace_state`, and runs are compared within a round of the run's `code` step, which
starts at the latest `step.started` of the step `code` the run recorded, else at its `run.started`. A
workspace git cannot read, or one with a submodule that has changes of its own, never refuses a rerun.

A command that did not pass is no pass of anything it was given, whatever its results say. One that
failed with no failing test (a build error, a crash, an exit status its results do not explain), or that
ran none of the tests it was given, counts as one failed test and fails every file and test of it. One
that gave no result (it ran out of time, its tool is missing) leaves them in `files_without_result` or
`tests_without_result`: they count as not passed for the step, and may run again as
they are. So is a file beside one whose tests failed: it passes only when the results show its tests ran
(JUnit reports, Jest's JSON and `go test -json`, by test or by file), or the command ended as a framework
ends when it ran everything (ExUnit's one summary and status 2, `unittest`'s one `Ran` line and status 1).
`mix cover.changed` names the files that ran whole itself (`ran: <file>`, or `ran: every test file`). It runs
the tests of every change, not only the files it is given: a failure in another test file is that file's,
which joins the call's `ran` and `failed_files`. A failure's file is always the failed test's own, by what the
results or the test's name say, never the helper's it failed in. When that cannot be told, every file the
command was given counts as failed, but one whose tests the results all name as passed. Such a failure
may then be of no file the call knows: it is in the answer, and holds no file.
Any other is not reached, as after a crash: the answer names it in `no_result`, with the command's exit
status and the first and last lines in `errors`. A single test beside one that failed is told the same way. A failure whose file the results do not tell fails every file of its command. `command_errors`
on the `tests.ran` keeps why, with the start and the end of what the command printed. The answer's `whole_output` names the
file that holds all the commands printed, passed or failed, which the agent reads when the lines do not say enough or to see what a test prints. A test step of the step list
that fails keeps its `failed_files` on its `step.completed`, which the next pass runs first. When the results name
every failed test for certain, it keeps them too (`signal_details.failed_tests`, each `file: name`, at most 100),
and the next pass runs only those of a file whose runner can run them alone, then the changed files whole as
always. A file runs whole when one of its tests is gone or its command finds none of them, and all do when more
than 5 files have failed tests.

A runner whose `coverage` is on leaves a coverage gap (`coverage_gap`) only when its output names one (`mix
cover.changed`'s uncovered lines, "coverage below", a "coverage threshold" not met) after every test of whole
files passed: an exit status alone may be a crash's. Such a run holds the `code` step. A
single test checks no coverage, so any non-zero exit of one is a failure.

A test that failed earlier in the round and is skipped now no longer holds the step, and is told: the answer
names it in `failed_then_skipped` and the `tests.ran` keeps it, which the ticket's timeline and the reviewer's
evidence say. It is named only when it is sure: its runner names it as skipped or excluded, or it ran alone and
nothing passed. A runner that only counts what it skips names nobody, and a later pass forgets the failure. A whole-file run records the failed
tests its results name for certain as `failed_tests` for this.

A new test file runs like any other before it is tracked. A file must be a file in the workspace, with
no `..`. A name the file does not hold is refused with the ones it does (`unknown_test`). A single test
runs with its framework's own filter: `mix test <file>:<line>` (also for a runner whose `run` is a
coverage wrapper such as `mix cover.changed`), `swift test --filter`, `go test -run`, Gradle's
`--tests`, `--testNamePattern` of Vitest and Jest, `-p` and `-k` of Python's `unittest discover`. One
its runner cannot run alone (a shell script, a Go benchmark, a title Vitest or Jest makes as it runs)
is refused with why (`no_single_tests`), and its whole file is the way.

Single tests are a `tests.ran` of their own, with `tests` and `failed_tests` (`<file>: <name>`) and no
`files`: a test that passes alone is never its file's pass, neither for a check's proof nor for the
step. The `code` step does not end `passed` while the last whole run of a file failed or left a coverage
gap, or the last run of a single test failed with no pass of its file since. A file or a test that no
call could run again holds nothing: a file that is gone, holds no test any more, is no runner's or may
not be built here, and a test its file no longer declares. One that failed four times in a row no longer does: the step list runs it.

`repeat` (2 to 50) runs the files and tests that many times, one after the other, to prove a flaky test fixed.
The repeats share the 20 minutes of one call, and the call stops at the first that fails. The answer
adds `repeat`, `repeats_passed` and, when one failed, `failed_repeat` (its number, from 1); when a
repeat reached no result (the time ran out) or skipped every test, the call stops and `repeats_message` says how far the call came. The call is
one `tests.ran` with the same three fields. It runs whatever it is given, changed or not. The counts are the last repeat's, so one that gave no
result passed nothing. The file of the whole output holds what every repeat printed. With files and single tests in one call, each event says how its own repeats went.

The agent's own shell refuses the repository's test commands, so its tests run where the ticket
records them. Refused are each `tests` entry's `run` and `related` commands, up to the words that make
them a test (`mix cover.changed`, `npx playwright test`, `python3 -m unittest`, `sh <script>`), and the
own commands of the entry's `tool` (`mix test` for `exunit`, `swift test` for `swift`). The agent reads
why and the ticket shows "Test command refused in the agent's shell" with the command. Every other call
of those programs runs as it is. A script or a Makefile the agent runs, and a git hook of its own
commit or push, meet the same refusal when they call a test command; Symphony's own commands do not.
`mise exec -- <command>` and `xcrun <command>` are refused as the command is, and so is a command a login
shell runs (`bash -lc`, `zsh -lc`, `sh -lc`). A program the manifest names by its path (`./gradlew`,
`scripts/launcher_test.sh`) is refused by that path, by the one from the workspace's root and by its
whole path. A call that runs nothing is not refused: `make -n`, `sh -n <script>`, `swift test list`,
`go test -list`, `pytest --collect-only`.

It stops a habit and is no security boundary. Not refused: a program by a path the manifest does not name
(`/usr/bin/swift test`); one by its path from `sh -c`, `exec` or `env`; a login shell started by its own
path (`/bin/sh -lc`); and an entry whose words do not tell a test from the program's other uses
(`node {files}`). It applies to a run on a host, whose agent is Claude Code.

The repository's manifest (`.symphony/manifest.yml`) names the test runners: a file must match the
`test_files` of one of its `tests` entries, else it is refused, and a file whose only runner runs on
another host (or none of whose runners has it under its `dir`) is refused as `no_test_runner`. The
files run as the manifest's `changed` tier: each runner that has some of them under its `dir` runs
its `run` once, from its `dir`, after its `before` steps, all within 20 minutes. A runner with none
of them never runs, even when its `when` matched: a whole suite runs only in the `wider` tier. A
runner the host lacks (exit status 127) or that ran out of time is an error, never a failed test. Symphony keeps only the readers of each framework's results, picked by the
entry's `tool`, and adds the arguments its reader needs (a report file) after the command:

| `tool` | Reads | Added to the command |
| --- | --- | --- |
| `exunit` | the text output | nothing |
| `gradle` | the JUnit XML of `<module>/build/test-results/<task>/` the run wrote; `{test_names}` are the classes of the files that hold tests, in Kotlin or Java | nothing |
| `swift` | the xUnit report; `{test_names}` are a filter for each XCTest class, Swift Testing suite and `@Test` function of the files (`^\w+\.ShiftTests/`) | `--parallel --xunit-output <report>` |
| `go` | the JSON event stream; `{test_names}` are the files' test functions, fuzz tests and checked examples | `-json` |
| `vitest` | the JUnit report; the `default` reporter prints what the tests print | `--reporter=default --reporter=junit --outputFile=<report>` |
| `jest` | the JSON report | `--json --outputFile=<report>`, and `--runTestsByPath` when it is given test files |
| `playwright` | the JSON report, its path given in `PLAYWRIGHT_JSON_OUTPUT_FILE` (and `PLAYWRIGHT_JSON_OUTPUT_NAME`, which older versions read); the exit status when the command wrote none | `--reporter=list,json` |
| `unittest` | the text output; no test by name in `{test_names}` | nothing |
| any other | the exit status: one passed or one failed test named after the runner | nothing |

A Playwright test is named as its report names it, `[desktop] › a11y/stories.spec.ts › states › opens`: its
project, its file, its describes and its title. Each failure has the message and the place Playwright gives,
which may be a helper's, so a step's reason names such a failure by its title. A failure's `name`,
`[desktop] › states › opens`, runs that one test; a title alone, as `list_tests` reads it in the file, runs
every test with it, in each project and describe, and a title with values in it (`${story.id} in ${theme}`)
every test it makes. Symphony runs them with the file and an exact `--grep`, not `file:line`, since every test
made in a loop has the same line. A test that failed and passed on Playwright's own second try (`retries`)
counts as passed: the answer of `run_tests` lists it in `flaky`, the step's reason names it, and with `repeat` it
fails the repeat. With Playwright's `failOnFlakyTests` it is a failure. The agent's shell still runs
`npx playwright test`.

Symphony picks the tests of the files it is given. A runner whose command
names `{files}` runs them by path. For one whose command names `{test_names}`, it reads the names in
the files themselves, whatever the files are called, with comments and strings left out:

- a file that is gone from the workspace is left out;
- a file with no test (a helper) is left to the runner's `related` command, or, for a runner with
  none, makes the command run without names;
- a class that may inherit tests is named too, so its file runs whole; a file no name is sure to
  cover (a test inside a function, a Go suite's methods, classes that only inherit their tests) makes
  the command run without names: every word of it that holds `{test_names}` is dropped, with
  the option before it, so the whole target runs;
- a file this machine does not build (a `_windows_test.go`, a `//go:build` line, a Swift file wholly
  inside `#if os(Linux)`) is not run on this host: its step says so, it is no failure, and it is not
  among the files that ran;
- a file whose tests are behind a build condition Symphony cannot tell (a build tag such as
  `//go:build integration`, Swift's `#if canImport(X)`) runs without names too, and is never among
  the files that ran: its step says "Not counted as run";
- a tier left with no file is skipped.

A command that exits 0 and runs no test passes when no test file was picked for it: its step is
`passed` with a `reason`, "Passed, no tests to run", or "No test results read" when its results could
not be read. When test files were picked for it, it is an error: the filter matched nothing. Tests
that were all skipped or excluded are no error. A failed test that passes when
the command runs it again alone fails nothing.

### The `list_tests` tool

A coding run lists the tests of test files with `list_tests`, which takes `files` (at most 50) and
runs nothing. For each file it answers its `tests`, each with its `name`, its `line` and `computed`
when the name is made as the tests run (given then as the file writes it), and `left_out`, the tests it
cannot tell for certain (the ones a class may inherit, a test inside a condition), never a guessed name.
A file with no list says why: `whole_file` when its runner has no tests by name (a shell script),
`unknown` when it could not be read. It reads every language a runner above has names for, and Elixir,
Vitest, Jest and Python's `unittest`, on any host. It is where the name of a test to run alone, or of a
proof, comes from.

### The `run_e2e_tests` tool

A coding run (not the reviewer, not QA) runs one or a few end-to-end (E2E) tests during its turn with
`run_e2e_tests`, which takes `scenario` (the id of a manifest scenario with a run line) and
`tests` (1 to 10, each `<Class>/<test>` or a whole `<Class>`; the `<Class>.<test>()` a failing suite
names is taken too). Only an XCUITest suite that needs the desktop (a scenario with
`tool: xcuitest` and `needs: [desktop]`) runs this way: the manifest has no generic way to pick some
tests of another tool's suite, so any other suite is refused (`not_xcuitest`) and runs whole in the
End-to-end tests step. Each test becomes `-only-testing:<scheme>/<Class>/<test>` after the suite's
`run` line, the target being the line's `-scheme` (a line with none is refused, `no_test_target`).
The manifest's `prepare` commands run in the workspace first, then the line runs as a desktop job of
the macOS host, as the step runs it, building incrementally in the sandbox's own folders, within 30
minutes. A run with no host desktop (on the Mac, or on a Linux host) is refused (`no_host_desktop`).

It returns the counts (`passed`, `failed`, `skipped`), the duration, the failing tests with their
messages (at most 20, plus `more_failures`) and `failed_tests`, the given tests whose run failed,
names the file that holds the whole output of a run that did not pass (`whole_output`), and records the result on the ticket as `tests.ran`, with the `scenario`, the
`tests` it was given and the `failed_tests`. A call that reached no result (a prepare or build that
failed, no test of those names, every test skipped, a timeout, a host that could not run the job) answers
why with its exit status and 40 lines, the first and the last, and is recorded too, with its tests in
`tests_without_result` and the reason and the first and last lines in `command_errors`. So is a test the output does not
show a pass of beside others that ran (`no_result`). None of those passed, and no limit counts them. Its limits are
by test, a count since each run holds the host's one desktop: a test whose last run passed runs once per round of the `code` step
(`passed_before`), and a failed one at most 3 more times (`not_run`, then refused). A run of a class
counts for every test of it, and a run of a test for its class, so the limit holds whichever form
names it; a class counts as passed only when it ran whole and passed.

### The `manifest_check` tool

Every run kind reads the repository manifest as Symphony does with `manifest_check`. It changes
nothing and has no call limit. In a run on a host the runner answers it in the sandbox.

With no argument (`show: "check"`) it reads `.symphony/manifest.yml` of the run's workspace, as it
is on disk, committed or not, with Symphony's own loader, and returns:

- `accepted`: whether Symphony takes the file.
- `errors`, for a file it refuses: each the place in the document (`at`, a JSON pointer such as
  `#/toolchain/tests/0`, `yaml` for text that does not parse, the path for a missing file) and the
  `problem` there, and the `rule`: what the format's schema says of that place, when it says
  something. A value outside an enum is answered with the allowed values, and a failed
  if/then rule of the schema with the rule itself. A command that runs without a shell and has a shell
  operator as a word (`&&`, `|`, `>`) is an error here too, though a run still starts on such a manifest.
- `derived`, for a file it takes: the `toolchain` (host, runtimes, what it requires, the names of
  its secrets, its network and ignored globs); `steps`, the steps of a coding run's step list the
  manifest gives commands, each with its `entries` as the manifest writes them (on any host,
  whatever changed) or why it is `empty`; `run_checks`, the fast `format`, `lint` and `types`
  entries that tool picks from, with their globs; `run_tests`, the test runners with their
  `test_files`; the map's `parts` (id, kind, platforms, paths), `connections` and `scenarios`; the
  `products` Symphony's QA reads from the parts (kind, platform, the app environment's commands,
  services, needs and builds, the UI adapter); and the `services`. In a git workspace the file is
  also checked against the files a push would carry (tracked and untracked, ignored ones left out).
- `upgraded_from`: the older version Symphony upgraded the file from in memory, else null; the map's
  rules apply once it is written as version 7, and `next` says so: an older one cannot say who owns a
  file outside its products, so a change to one runs every QA playbook.
- `in_use`: whether this run's steps and tools already use this manifest. They use the manifest the
  run started with, so a manifest the run changed takes effect for the runs that start after it is
  on the base branch. The test runners it adds are the exception, which `run_tests` and `list_tests`
  read at once, and its services, which `start_service` does.

`show: "format"` returns the sections of the manifest's reference
(`docs/design/repo-manifest/README.md`) that `sections` names; with none named, what the
manifest is and the names of its sections. Each definition of the JSON schema is a section too, named
after it (`tests-fields`, `service-fields`): the fields of one entry. `show: "schema"` returns the
whole JSON schema (`priv/manifest.schema.json`). Neither needs a workspace, so a run in any repository, and the Conductor, can read them.

When `run_checks` finds no entry for the changed files, or `run_tests` is given a file no runner
takes, the answer says what the tool looked for, what the manifest has (the fast entries or the
runners, with their globs), what entry would run, and names `manifest_check`.

### The `manifest_write_entry` tool

A coding run (not the reviewer, not QA) adds or replaces an entry of `.symphony/manifest.yml` with
`manifest_write_entry`, or edits the file by hand. It takes `section` (`toolchain.tests`,
`toolchain.runtimes` or `services`), the entry's `name` (a runtime's key) and `entry`, its fields as the
manifest has them. An entry of that name is replaced whole; a new one goes after the last.

Symphony changes only the lines of the entry: comments, order and layout stay. It reads the result with
its own loader before it writes it. A result it refuses is not written, and the answer lists the
problems (`errors`, as `manifest_check`'s); so is an entry whose command has a shell operator. A file it cannot edit without losing something (a comment
inside the lines to replace, an anchor, a link) is left as it was, and the answer says to edit it by hand.

The answer has the `entry` as written, says that the file is part of the ticket's change, and what the
entry means to this run (`in_this_run`): `run_tests` runs a new test runner's files from its next call, while
one the run started with stays as it was; `start_service` starts the service as declared; a runtime is
installed with `runtime_add`, or by the next command that needs it when it is on the allow list below.

### The `run_checks` tool

A coding run (not the reviewer, not QA) formats and checks its own change with `run_checks`. Its one
argument, `slow`, also runs the entries with `cost: slow` (a whole repository's type check, say), which
the step list otherwise runs after the code step. It works on the files the step list gives its own steps: what the workspace
changed against the merge-base with the repository's base branch, committed or not, the files nobody
tracks yet included and the deleted ones left out. It runs on Symphony's host in the run's workspace
(a workspace on an SSH worker is refused).

The repository's manifest (`.symphony/manifest.yml`) names the checks: the tool runs the fast
(`cost: fast`) entries of its `format`, `lint` and `types` boxes whose `files` (or `when`) match a
changed file, in fix mode (an entry's `fix`, else its `check`), each from its `dir`, all within 5
minutes. `{files}` is bound to the changed files in the entry's scope, `{sources}` to those that are
no runner's test files; an entry whose command takes them never runs with none under its `dir`. Symphony keeps only the readers of each tool's output, picked by the
entry's `tool` (`biome`, `eslint`, `credo`, `mix-format`, `mix-compile`, `dialyzer`, `prettier`,
`tsc`, else plain `file:line: message` lines), and adds the arguments its reader needs (`--reporter=json`,
`-f json`, `--format oneline`, `--pretty false`) after the command.

It returns `formatted`, the files a fix rewrote (the changed files whose contents differ afterwards,
and any other file `git status --porcelain` lists only afterwards), which the run must commit, and
`checks`: one per box, with the checks that ran (`ran`) and its `result`: `ok`, `findings` with its
findings as `check: file:line: message` lines read from what the tool printed (one finding
with its last 30 lines when nothing reads; a check that failed and printed nothing says so, with its exit status), `not_run` when its checks checked nothing, or `empty` when the manifest has
nothing in that box for the files, which is never a pass. A check that did not run (the host lacks
its tool, a timeout, a command that cannot start, a slow one the call did not ask for) is listed in
`not_run` with why, never as a finding.
At most 30 findings are returned over all the checks, plus `more_findings`; never the full output. A
run with no manifest is refused (`no_manifest`).

It may run as often as the agent needs. Each call that ran something records a `checks.ran` on the
ticket, with its `findings` and `formatted` counts. The step list runs the fast `format` and `lint` checks again after the
step ends (`fast_checks`), and applies the same fixes.

On a host, `run_tests` and `run_checks` run each command with the manifest's runtimes and the ones
added during the run (`runtime_add`'s, and the ones below), read at each command. A command whose
program is missing gets its runtime before it answers, when the program is on Symphony's allow
list: `python`, `python3`, `pip`, `pip3` (python), `node`, `npm`, `npx` (node), `go`, `deno` and
`bun`, runtimes a host fills its cache with by downloading a published build. The agent's shell has a
`python3` of its own, for the scripts it writes; it is on that shell's PATH alone, so a
repository whose commands need Python still gets the one it pins. The program the
command starts is looked for before it runs; one a script calls is found by the shell's "not found"
after it ran, and the command runs once more. The version is the one the repository pins (the
change's manifest, its `mise.toml` `[tools]`, `.tool-versions`, `.python-version`, `.nvmrc` or `.node-version`; a version
number, never an alias), else the latest, recorded as the version installed. The install takes the
command's time: what is left runs it, and an install that used it all leaves the command unrun, to
be tried at the next call. Each runtime is tried once in the run: one the host cannot install is
reported on the ticket (`runtime.not_added`, with why) and named in the answers
(`runtimes_not_installed`), and the command fails as before, as does a program off the list. While
the run has a runtime the change's `.symphony/manifest.yml` does not declare, both tools' answers say
so (`undeclared_runtimes` and its message), so the agent declares it.

### Push check

`github_push_branch` pushes through Symphony, outside the agent sandbox, with repo git hooks turned
off: Symphony never runs a script the agent can edit. `push_check` holds those pushes to the
repo's own checks instead. The agent runs `command` in its sandbox; the command writes
`<sha> pass`, or `<sha> fail` followed by one failure per line, to `result_file`. Symphony only
reads that file.

```yaml
push_check:
  command: .githooks/pre-push --head  # shown to the agent; Symphony never runs it
  result_file: tmp/push-check         # workspace-relative; default tmp/push-check
  paths: ["*.ex", "*.exs", "mix.lock"] # git pathspecs; default [] means any file
```

- A push changes the files between the branch's `origin/<branch>` ref, or else its merge-base with
  `origin/HEAD` (`origin/main`, `origin/master`), and the commit it pushes. When none of them
  matches `paths`, the push goes ahead without a result, after a couple of `git` reads.
- Otherwise the tool refuses the push until `result_file` records `pass` for the exact commit it
  pushes. The refusal says whether the result is missing, is for another commit, or failed, and
  passes on the recorded failures and the command to run again.
- `result_file` is read only when it is a regular file of at most 16 KiB; a symlink is not
  followed. Keep it out of git (for example under an ignored `tmp/`).
- The check is off while `command` is unset. It doesn't apply to `git push` from the agent's shell,
  where the repo's own `pre-push` hook can run.
