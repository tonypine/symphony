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
limit, `tickets.priorities`, the active states) runs a dispatch cycle at once, so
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
It reports a repo that runs the
`macos_app` playbook with no QA VM set, and a QA VM that is this Mac (see
[Running QA in a QA VM](#running-qa-in-a-qa-vm)). `POST /api/v1/setup/fixes` runs a Linear fix the last check proposed, and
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
  path inside a setting that holds a map, such as `auto_review.playbooks.macos_app.requires`, when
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

The project's own server is moved by a rewrite of its own too
(`SymphonyElixir.Config.Migration.DevServerMove`, TP-1663): it was described twice, in
`verification.dev_server` and in the `macos_app` playbook's `live` block, and is now described once,
in `verification.dev_server`, whose `runs` rule says when it runs (see
[`verification`](#verification)):

- A `macos_app` playbook with `live` gives its `build_cmd`, `start_cmd`, `health_check_url` (default
  `http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/api/v1/state`) and `health_timeout_ms` (default
  `600000`) to `verification.dev_server`, with `runs: live_qa_pass`. They replace the commands
  `verification.dev_server` held: a file with both recipes keeps the live one, and the comment names
  the start command it dropped.
- A `macos_app` playbook with `dev_server: true` gives `runs: every_qa_pass`.
- Every playbook's `dev_server` and `live` go. `dev_server_port` stays.

A `symphony.yml` is rewritten in place at `symphony start` and `symphony run` (and checked by
`symphony check --migrate`), with a comment naming TP-1663 where each key was and the file as it
was kept beside it. A repository's `WORKFLOW.md` is carried over the same way when it loads, in
memory, so every repository's file and every open ticket's branch keeps working with no edit. Once
loaded, a playbook that still sets `dev_server` or `live` is refused:
`` auto_review.playbooks.<kind>.<key> is gone: the project's server is described once, in verification.dev_server, and its runs rule says when it runs ``.

A ticket that renames or removes a key adds its row in the same pull request. CI's `build` job loads
the previous release's `symphony.yml` and `WORKFLOW.md` on the new build, with their migration applied
(`scripts/ci/previous-release-config-check.sh`).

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
    active: [Todo, In Progress]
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
- `states.active`: issue states eligible for dispatch.
- `states.terminal`: states that stop active runs and allow cleanup.
- `states.waiting_on_sub_issues`: the state a plan ticket (label `plan`, or `breakdown`, its older
  name) waits in while its sub-tickets are
  worked, default `Waiting on sub-tickets`; `null` turns it off. It counts as active without being
  listed in `states.active`, but an issue in it is dispatched only for the epic review, once it is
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
    fetched). The committed file is copied to `<state root>/workflows/<key>/`.
    A workflow whose body is `{% render "playbook" %}` takes its instruction files from the same
    ref, and the copy holds the expanded text (see [playbook](playbook.md#the-whole-playbook-in-one-line)). If the file is
    missing or invalid on the ref, Symphony logs an error and keeps the last good workflow, and
    `GET /api/v1/repos` reports the workflow as `missing` or `invalid` with that error until the
    ref loads again.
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
  with a deprecation warning and the key is dropped. Dispatch picks up `states.active` and the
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

`git_network_timeout_ms` (default `300000`, 5 minutes) is the wall-clock limit of each `git fetch`,
`pull`, `push` or `ls-remote` Symphony runs on this host. At the limit Symphony stops git and the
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
  daemons register in its own workspace (git ignores the folder, and the QA `qa_build`
  clean check skips it) rather than in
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
- `permissions.outer_sandbox`: optional outer sandbox wrapper, currently used for Codex SRT.

**Concurrency and turns:**

- `concurrency.max_total` is the number of slots: how many tickets Symphony works at once. A slot
  belongs to a ticket from its first run until it is done, through every phase (coding, review, QA,
  CI, a build, `Merging`), its machine steps, a question to you and any time with no run; it is
  given up only when the ticket is done, waits on another ticket or its sub-tickets, or you stop it,
  move it to Backlog or cancel it. A free slot goes first to a sub-ticket of a ticket that has
  started, then to the first ticket in the queue that can start (SPEC.md Section 8.3).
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
- `timeouts.command_ms` caps a single shell command. Set `0` to disable.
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
    tokens) each time the state is asked for, at start, and before a run starts on Anthropic, so a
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
    used and its reset. It reads each time the state is asked for, at start, before a run on
    OpenCode Go starts and when one ends; there is no poller, and it only reads.
    The windows show on OpenCode Go's Providers entry as Anthropic's do, and a window at or above
    `providers.opencode-go.reserve` holds it at its reserve the same way, a used-up window too. A
    read that fails (no key, a 401, a 403 for a key Go doesn't cover, no network) keeps the last
    windows, logs `Provider usage read failed; keeping the last windows provider=opencode-go
    reason=…` (no key only at debug level), and holds or fails no run.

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
- `checks.retry_failed_once` reruns the failed jobs of a red head once before a `CI Fix` run.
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
  - A red head first gets one rerun of its failed jobs, with auto-merge left on. A `CI Fix` run
    after that, or one for a merge conflict, turns auto-merge off before it starts: the fix goes
    back through review, and the ticket's return to `Merging` turns auto-merge back on. Auto-merge
    is never turned on while the PR conflicts. The audit log (`auto_merge_disabled`) and a ticket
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
    file one after another: PRs that conflict with the base branch after the ones that don't, then
    the ticket furthest along first (`Merging`, QA, Code Review, `Rework`; a ticket in `CI Fix`
    keeps the place of the state it returns to), then the one longest in its state. The others keep working, but get no conflict fix and no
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

The reviewer records its verdict with the `review_verdict` tool, whose input schema is the verdict
contract (`approve`, `request_changes` or `block`, and findings with file, line range, quoted
snippet, summary and suggested fix). A reviewer that ends its turn without calling it is read from
the JSON in its final message instead. Both are read leniently (`Approved`, `changes_requested`, a
line range `"12-15"`, a reversed pair), and a verdict Symphony still cannot read gets one repair
turn in the same session, with the error, before the review counts as inconclusive. A finding
whose quote cannot be found in the diff or the file is kept as a comment marked "could not be
placed" and the verdict stands; only a change request none of whose findings can be placed is
unverifiable.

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

The QA agent's settings: the agent the `QA` state runs on a green PR head (see
[`design/state-machine.md`](design/state-machine.md)), and its epic review runs on the base branch.
The block keeps its name from the retired `Auto Review` state, which bundled the CI wait, a QA pass
and the acceptance gate; that state and the gate are gone.

A repository whose manifest (`.symphony/manifest.yml`) has a product with an app environment
(`products[].app`) has its QA pass run on a host: Symphony runs the pass's guards on its own
clone of the repository at the pull request's head (no workspace, `before_run` hook or dev server
on the Mac), then sends it to a host the manifest's placement allows, and applies the verdict when
the run ends. A usage limit that ended the run's agent holds the ticket as on the Mac, never as a
block. These settings still shape the pass (its playbooks, its agent's turns). The products'
`app.services` (names of the manifest's `services`, such as `postgres` or `redis`) start as
containers beside the run's sandbox on a Linux host, each reachable at its name and port:
`postgres:5432` with no password, its image the service's `version` as a tag (`latest` when none).
The services share half the run's CPU and memory, evenly, and a process limit each, each at
least 0.1 CPU and 64 MB (a slot too small for them starts none); the sandbox keeps the other half
while they run and gets its whole slot back after, even when a service never started. A missing
image is pulled first (up to 10 minutes) and the run waits up to 3 minutes for each to run, to be
healthy when its image declares a healthcheck, and to answer on the port it listens on inside its
container: its image's own for a service Symphony names (`5432`, `6379`, ...), else the service's
`port` in the manifest, which is the container's port, not a host port mapping. A service past
either bound, or one that exits, is reported as an environment fault naming it (and the port that
did not answer). A macOS host starts none, so a product that needs
them is reported as an environment fault there. A pass that ends blocked on what the host could
not give it self-heals as on the Mac: an app that did not build or start files a `dev_server` fix
ticket in the repository, an adapter, service or host fault a `qa_environment` one in Symphony,
and a missing grant or secret (`app.secrets` the run holds no value for) asks a person once,
naming it.

```yaml
auto_review:
  max_turns: 20
  timeout_ms: 1800000
  skip_globs: []
  playbooks: {}
  # worker_host: qa@qa-vm.local   # required for macos_app: the QA VM it runs in
  # android:                      # optional: the emulator for Android QA
  #   avd: Pixel_3a_API_34
```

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
| only docs, tests or `skip_globs` paths changed | skipped |
| `## User walkthrough` in the ticket | `cli` playbook runs |
| web paths changed, `verification.enabled` on and `verification.dev_server` configured with `runs: symphony_host` | `web` playbook runs |
| Android paths changed, `android_app` configured and `auto_review.android.avd` set | `android_app` playbook runs |
| a playbook's trigger paths changed | that playbook runs |
| nothing else | skipped (internal changes rely on tests and Code Review) |

A ticket with a plan is never skipped while its plan holds an open check only QA proves (`proof:
qa` or `design`, of any kind): the plan asked for the pass, so a `qa:skip` label or a docs-only
change does not skip it, and every enabled playbook runs. QA walks each such check, a check that
is not of kind `qa` from its statement.

The built-in `cli` playbook triggers on `bin/**`, `lib/symphony_elixir/cli.ex` and
`lib/mix/tasks/**`. Symphony's own QA machinery (the playbooks' instructions, the host drivers) triggers no
playbook: the installed Symphony runs the pass, so it cannot show a change to itself. The `cli` playbook builds the CLI, runs the walkthrough commands with
throwaway config and state under `$TMPDIR`, and attaches a command transcript. A CLI pass
typically costs 1–4 minutes and 50–150k tokens.

The QA agent (`runs.qa`) runs in
a fresh worktree at the PR head under `<workspaces.root>/.qa/`, removed afterwards. Each pass
also gets a private temp folder, `/tmp/symphony-qa-<hash>` (Symphony's own temp folder when it
can't write to `/tmp`), passed to a Claude agent as `CLAUDE_CODE_TMPDIR` and to a Codex agent as
`TMPDIR`, and writable in its sandbox, so the agent's `$TMPDIR` is the pass's own and not the
`/tmp/claude-<uid>` every Claude session shares or Symphony's own temp folder. Before it removes the worktree and the temp folder, Symphony stops every process still
running in either or started from either (by working folder or a path on the command line),
including ones detached with `nohup` or `setsid`, such as a server the agent started from a copy
of the PR under `$TMPDIR`, and logs each one. It can read
the issue, its parent and the PR, and attach evidence files with `linear_attach_file`; it cannot
move the issue, comment, push or write to GitHub. The session stops at `timeout_ms`, `max_turns`,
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
`docs/design/design-system.md` and `docs/design/director-app-screens.md` in the worktree.

QA never runs the test suite, `make all`, coverage or Dialyzer: a pass starts only once CI is green
on the PR head, so the prompt and every built-in playbook tell the agent to rely on CI and to build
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
every walkthrough step and every plan check a test proves: the run executed the test when it wrote
it, a proof naming a test Symphony cannot find is refused when it is recorded (below), and CI runs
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
though the two sit on different lines, or as a Swift test's class plus method. A name found nowhere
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
code can drive and record each with `linear_record_walkthrough_proofs` before the code step ends, once its test passes,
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
`macos_app` QA driver starts one for each pass and launches every app with its URL; the app's SSH
session forwards a loopback port on the QA VM back to it (`ssh -R`,
so the QA host's `sshd` must allow TCP forwarding, as it does by default). The `cli` playbook starts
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
run store, which the dashboard's run history shows. The `QA` state applies the verdict; see
[`design/state-machine.md`](design/state-machine.md):

| Verdict | What it means | What happens |
| --- | --- | --- |
| `pass` | every step behaved as the ticket describes, at the QA target | `Merging` |
| `pass` with `scope: none` | the change has nothing on screen to judge: neither the diff nor the ticket names a walkthrough step or a screen, by the agent's answer or by the QA policy (below) | `Merging` with the reason in the report, but only when the pass ran `qa_build`, `qa_launch_app` and a `qa_check_app` that found the app healthy, so the merge still waits on the app starting; without them it is `inconclusive` |
| `fail` | a step shows a defect in the change | `Rework` |
| `inconclusive` | the QA run itself fell short: a `macos_app` pass that judged screens but never sized the window to the QA target, or a `scope: none` pass that never started the app | QA runs once more on the same change, then the ticket pauses in `QA` on a Needs Decision hold. Nothing in the environment is broken, so no fix ticket is filed. With the Conductor's `after_qa_blocked` junction on, its turn routes the pass first (below) |
| `blocked` | the pass could not test the change | retried once on the same change, then: the self-heal lane when the QA tools raised the block themselves (`qa_worker_*`, `qa_host_missing_tool`, `qa_host_tool_check_failed`, `qa_host_tunnel_failed`, `qa_dev_server_failed`), when only a person can clear it (`needs_person`, an access hold), or when the agent named the open ticket that covers it (`covered_by`) or the project's missing dev server (`needs_dev_server`, unless the repository rules a dev server out: below); a block whose only open steps are `unprovable` (below) asks a person at once; any other block (the agent's own account, a crash, the token limit, a check that never finished) pauses the ticket in `QA` on a Needs Decision hold instead of filing a fix ticket for a problem nothing names; with the Conductor's `after_qa_blocked` junction on, such a block takes the Conductor's turn first (below) |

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
proves (`proof: qa` or `design`, open or closed) and the pass is not asked live, a changed Swift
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

The project's own server is described once, in [`verification.dev_server`](#verification), and its
`runs` rule says which QA passes start it (TP-1663). Only the built-in playbooks run it: a kind of
your own takes no `dev_server` key, and a playbook that still sets `dev_server` or `live` is refused
(see [Renamed keys are migrated](#renamed-keys-are-migrated)). Symphony starts it from its own
worktree at the PR head, on a pooled port, outside the agent's sandbox, gives the agent its URL and
lets the agent's sandbox reach `localhost`; only a `web` pass also gets the `browser` MCP server.

| `verification.dev_server.runs` | The server runs for | Needs |
| --- | --- | --- |
| `symphony_host` (default) | agent runs and `web` passes, on the Symphony host | `verification.enabled: true` and `verification.dev_server.start_cmd` |
| `every_qa_pass` | every `macos_app` pass, on the QA VM beside the app (see [macOS app QA](#macos-app-qa)) | `verification.dev_server.start_cmd` only; `verification.enabled` may be `false` |
| `live_qa_pass` | a `macos_app` pass the ticket's plan marks live, on the QA VM beside the app (see [Two environments](#two-environments-fixtures-and-a-live-server)) | `verification.dev_server.start_cmd` only; `verification.enabled` may be `false` |

With `every_qa_pass` or `live_qa_pass` the server never starts on the Symphony host, even with
`verification.enabled: true`. With `symphony_host`, `verification.enabled` also starts it for every
agent run (see [`verification`](#verification)). Without what it needs the `web` playbook is off,
and the `QA selection` log line says which one is missing: `` needs `verification.dev_server` ``
without a start command, `` needs `verification.enabled` `` with verification off, and
`` needs `verification.dev_server.runs: symphony_host` `` with verification on and a rule that runs
it on the QA VM.

The QA agent's own sandbox cannot run a database such as Postgres: it lets a process create a
System V shared memory segment but not look it up again or remove it, so `initdb` fails with
`could not create shared memory segment: Operation not permitted`. The dev server's sandbox leaves
System V IPC alone. Start the database from the dev server's `start_cmd`, listening only on a unix
socket in the dev server's temp folder (`listen_addresses=''`, `unix_socket_directories` set to the
folder of `$SYMPHONY_VERIFICATION_SOCKET`), since on macOS that sandbox allows no TCP listener.

The QA agent never stands in for the system under test: a stand-in it serves replaces only an
outside service (a paid AI service, real credentials, a third-party API). When the project's own
server cannot build or start, the steps that need it are `blocked`, never judged against a stub
the agent wrote. When they are blocked because the pass had no dev server at all, the agent says
so (`needs_dev_server`), and the self-heal fix ticket lands in the project's own repository, asking
it to set `verification.dev_server` with the `runs` rule its passes need.

A repository that sets `verification.dev_server` but keeps `verification.enabled: false`, or whose
`runs` rule is `every_qa_pass` or `live_qa_pass`, has ruled that repair out: its server exists and
must not start on the Symphony host, where every agent run would start it inside its sandbox (a hub
whose server only runs beside its Mac app on the QA VM, say). On such a repository, a pass none of whose
playbooks runs the server (a server-only diff that selects only `cli`) files no fix ticket for a
`needs_dev_server` block and sets no hold: the steps it blocked become `unprovable` with the
repository's reason ("this repo runs its own server only beside the app on the QA host…"), and the
pass is decided by the rest, as above. A pass whose playbook runs the server itself (a `macos_app`
pass the rule runs it beside, or `web`) has it: its prompt never calls the server unprovable, and its
`needs_dev_server` block gets the fix ticket as before. A repository without
`verification.dev_server`, or with verification on and `runs: symphony_host`, still gets the fix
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

#### Android settings

`auto_review.android` holds the host-side settings for Android QA. They are host settings, so they
live only in `symphony.yml`; the build command and APK path go in a repository's playbook.

```yaml
auto_review:
  android:
    avd: Pixel_3a_API_34          # the emulator to boot; required for Android QA
    sdk_root: ~/Library/Android/sdk
    boot_timeout_ms: 180000
    idle_timeout_ms: 600000
```

| Key | Default | Meaning |
| --- | --- | --- |
| `avd` | none | Name of the Android Virtual Device to boot (letters, digits, `.`, `_`, `-`). |
| `sdk_root` | `$ANDROID_HOME`, then `$ANDROID_SDK_ROOT`, then `~/Library/Android/sdk` | Android SDK directory; `~` is expanded. |
| `boot_timeout_ms` | `180000` (3 minutes) | How long the emulator may take to boot. |
| `idle_timeout_ms` | `600000` (10 minutes) | How long an idle emulator stays up. |

A non-string `avd` or `sdk_root`, or a timeout that is not a positive integer, fails `symphony
check`.

See [Android app QA](#android-app-qa) for the playbook, the emulator Symphony runs and the
one-time host setup.

#### Web app QA

The built-in `web` playbook tests a web app in a headless browser against the project's dev
server. It is on when `verification.enabled` is true, `verification.dev_server.start_cmd` is set
and its `runs` rule is `symphony_host`, the default (see [`verification`](#verification)), and triggers on `lib/*_web/**`, `lib/*_web.ex`,
`priv/static/**`, `assets/**` and `.heex`, `.html`, `.css`, `.scss`, `.jsx`, `.tsx`, `.vue` and
`.svelte` files (override with `paths`, or force it with a `qa:web` label).

For a `web` pass Symphony:

1. takes a port from the verification port pool and, in a second worktree at the PR head (so its
   build output stays out of the agent's worktree), runs `dev_server.build_cmd` when it is set,
   then starts `dev_server.start_cmd` with `SYMPHONY_VERIFICATION_PORT` set (and on macOS
   `SYMPHONY_VERIFICATION_SOCKET`, see [`verification`](#verification)) and waits for
   `health_check_url`. A build that fails or times out, or a server that does not start or fails
   its health check within `health_timeout_ms`, makes the pass `blocked` ("the dev server did not
   start", "the dev server failed its health check"), not `fail`, and no agent runs;
2. gives the QA agent the server's address and a `browser` MCP server that only this QA session
   gets. By default that is [Playwright MCP](https://github.com/microsoft/playwright-mcp) with
   headless Chromium and an in-memory profile, limited with `--allowed-origins` to the dev server
   on `localhost` / `127.0.0.1`, and saving files into `qa-evidence/`. With
   `execution.permissions.network.mode: allowlist` the QA session's sandbox also allows `localhost` and
   `127.0.0.1`;
3. stops the dev server, releases the port and removes its worktree when the pass ends.

The agent follows the ticket's `## User walkthrough` (or the changed pages), takes a screenshot per
step, saves the browser console to `qa-evidence/console.md`, and attaches both to the issue, so
the QA report links each step's screenshot and the console output. A console error from the
changed page fails the step.

The default browser server runs on the Symphony host, outside the agent sandbox, so it is pinned
to `@playwright/mcp@0.0.83` and started with `npx --no`, which never downloads a package during a
pass. Install it and Chromium once on the host:

```bash
npx -y @playwright/mcp@0.0.83 --version
npx playwright install chromium
```

Before the agent starts, Symphony checks that `npx` is on its `PATH` and that the pinned package is
installed. When either is missing, the pass is `blocked` and the report says what to install. The
version is `@playwright_mcp_package` in `lib/symphony_elixir/qa_agent.ex`; to bump it, change it
there, check the flags above against that release, and update the install command here. The
origin allowlist keeps the browser
on the dev server; Playwright documents it as a guard rather than a security boundary. To use
another browser server, such as Glance, set `browser_mcp` to its MCP server definition (the shape
of an [`execution.mcp.servers`](#executionmcp) entry); Symphony then starts it as given:

```yaml
auto_review:
  playbooks:
    web:
      browser_mcp:
        command: glance-mcp      # stdio server; or transport: http with url: (claude harness only)
        args: ["--headless"]
```

An invalid `browser_mcp` makes the pass `blocked` with the error.

Symphony's own `WORKFLOW.md` no longer runs a `web` pass: its `verification.dev_server` is the
server a live `macos_app` pass runs beside the Director on the QA VM (`runs: live_qa_pass`, see
[Two environments](#two-environments-fixtures-and-a-live-server)), so it never starts on the
Symphony host.

#### macOS app QA

The built-in `macos_app` playbook tests a macOS app by building it, launching it and using it
through accessibility, the way a user would. It runs only in a QA VM, never on the Symphony Mac:
set one up first ([Running QA in a QA VM](#running-qa-in-a-qa-vm)). It is off until you name the
build command and the app bundle it produces:

```yaml
auto_review:
  playbooks:
    macos_app:
      build: make -C macos qa-app         # run in the QA worktree
      app: macos/build/Symphony.app       # relative to the repo root
      build_timeout_ms: 900000            # optional, default 15 minutes
      # requires: [go, pg_ctl]          # optional: tools the QA host must have (see below)
      # paths: ["macos/Sources/**"]       # optional, default: Swift, Info.plist, xib, storyboard, xcassets
      # dev_server_port: 8090             # optional, default 8090: the QA-host port of verification.dev_server
      # launch_env:                       # optional, default {}: extra variables for the app under test
      #   HUB_OWNER_TOKEN: qa-owner-token
```

The project's own server beside the app is `verification.dev_server`, with `runs: every_qa_pass`
(every pass) or `runs: live_qa_pass` (a live pass, below); see [`verification`](#verification).

| Key | Default | Does |
| --- | --- | --- |
| `build` | none (required) | the command that builds the app on the QA VM, in the kept checkout, ahead of QA ([The QA pre-build](#the-qa-pre-build)); a QA pass never runs it |
| `app` | none (required) | the `.app` bundle the build writes, relative to the repo root |
| `build_timeout_ms` | `900000` | how long the pre-build waits for `build`; a build that runs longer is killed on the QA host |
| `paths` | Swift, `Info.plist`, xib, storyboard, xcassets | the changed paths that select the playbook |
| `dev_server_port` | `8090` | the port `verification.dev_server` listens on on the QA host, as `SYMPHONY_VERIFICATION_PORT`, when its `runs` rule is `every_qa_pass` or `live_qa_pass` (see [Running QA in a QA VM](#running-qa-in-a-qa-vm)): without a `worker_host` no server starts and the `qa_*` tools say to set up the QA VM |
| `appearance` | `dark` | the QA target's appearance, `light` or `dark`: QA launches the app in it and judges every step, screenshot and design check in it, and another appearance only when the ticket is about it |
| `window_width`, `window_height` | `2560`, `1440` | the QA target's window size, in points (320 to 8192 each): QA sets the app's main window to it before the first walkthrough step and judges every step, screenshot and design check there, and another size only when the ticket is about it. A QA screen under it limits the pass, and Setup reports the QA VM |
| `launch_env` | `{}` | extra variables `qa_launch_app` sets on the app, after Symphony's own, with `$SYMPHONY_VERIFICATION_PORT` replaced by `dev_server_port`. Names match `^[A-Z][A-Z0-9_]*$`; the variables Symphony sets itself (`SYMPHONY_BAR_QA_ROOT`, `SYMPHONY_QA_OPENROUTER_URL`, `SYMPHONY_BAR_QA_API_FIXTURES` and the stand-ins below), `PATH`, `HOME` and `DYLD_*` fail the config check, naming the key |

`launch_env` values are written in plain text, in `symphony.yml` or a repository's `WORKFLOW.md`,
which is often public: put only documented QA values there (a QA owner token such as the Job
Search Hub's `HUB_OWNER_TOKEN`), never a secret. The Director's **Settings → macOS app QA** edits
`appearance`, `window_width`, `window_height` and `launch_env` in `symphony.yml`, and shows the
server as one **Project server** group: a control for each `verification.dev_server` key, its rule
(**When it runs**: On Symphony's host, Every QA pass or Live QA passes) and `dev_server_port`, the
QA-host port. There is no separate dev server switch and no live section. `wide_pass_width` and `wide_pass_height`, the sizes of the separate wide pass QA ran
before TP-1595, are removed from a `symphony.yml` that still sets them (see
[Renamed keys are migrated](#renamed-keys-are-migrated)).

##### The QA-mode contract in agent prompts

A repository whose workflow enables the `macos_app` or `android_app` playbook gets one short
section in the managed context of its implementation, rework and CI-fix runs, and in its QA
prompt: "QA mode, what Symphony's driver gives the app". It names `SYMPHONY_BAR_QA_ROOT` (the QA
root, where `qa_api_requests` reads `api-requests.jsonl` and every file the driver reads must go),
`SYMPHONY_BAR_QA_API_FIXTURES` (the read-only copy of the committed `api_fixtures` directory),
`SYMPHONY_BAR_QA_APPEARANCE`, and, when `verification.dev_server.runs` is `every_qa_pass`, the dev
server's port and the `launch_env` variables that carry its URL; for `android_app`, the emulator folder
`qa_android_put_file` writes. The names come from the drivers' own constants
(`SymphonyElixir.QaModeContract`), so the text follows the code; `symphony workflow preview
--repo <key>` shows it.

##### Two environments: fixtures and a live server

A `macos_app` pass has two environments for the app under test. The **fixtures** are always
there: the app reads a state from files (`api_fixtures`, the Director's QA mode), which is the fast
way to judge how it draws that state. A **live server** is the project's own server running on the
QA VM beside the app, with seeded data behind it, for a step whose point is the round trip through
the server: press Decide and the Inbox row goes, Undo brings it back; pause a repository and its
tickets stop starting. The fixtures stay the default; Symphony runs the live server only when the
ticket's plan asks for it.

That server is `verification.dev_server` with `runs: live_qa_pass`. Symphony starts it on the QA
VM, in the pass's own copy of the PR head, as the QA user, with `SYMPHONY_VERIFICATION_PORT` set to
`dev_server_port` and a fresh `HOME`: `build_cmd` first, then `start_cmd`, then `health_check_url`
polled until it answers 200 within `health_timeout_ms` before the agent starts. It never starts on
the Symphony host, even with `verification.enabled: true`. The `live` block the `macos_app` playbook
took before TP-1663, with its `paths` and `walkthrough_mentions`, is gone: a file that still has it
is [migrated](#renamed-keys-are-migrated) to this.

A pass is live when the ticket's plan has a QA check that QA still walks (not waived, and no
recorded test proves it) whose `setting` names the live server (`source: live`), whatever words
its text holds; the QA decision's reason names those checks. No word in a step and no changed path
makes a pass live. A plan written before QA checks carried a setting, and a ticket with no plan
(only a `## User walkthrough`), get a pass on fixtures only. A `qa:live` label makes it live, and a
`qa:fixture` label never does (it wins over `qa:live`). The same rule selects the `macos_app`
playbook when no changed path matches its own `paths`: a server-only change whose plan sets a QA
check on the live server gets a live pass of the app. A pass that is not live starts no server. The
QA plan step is given each walked step's setting (the fixture or the live server, the page, the
window size and the appearance) as facts, and its briefs use them as given. It is also handed the
app's facts, each read from its source as the prompt is built, so it never searches the code for
them: the fixture directories under `macos/Tests/Fixtures` in the pass's worktree with the files
each holds, the pages the app opens on at launch, the Component Gallery's entries and widths as the
built app's gallery lists them, and the element names (the `macos_app` playbook's "QA names").

A live pass runs the server through the same path as `runs: every_qa_pass`, with the same port lease
and stop: a server that does not build, exits or fails its health check makes the pass
`blocked` with its log. Each pass makes a control token of its own. The server gets it as
`SYMPHONY_QA_CONTROL_TOKEN`, and every `qa_launch_app` while the server runs gives the app the
server's URL and the token as `SYMPHONY_BAR_CONTROL_URL` and `SYMPHONY_BAR_CONTROL_TOKEN`, so the
app's state polls, live channel and moves reach it instead of `api_fixtures`
([QA mode](../macos/README.md#qa-mode)). `qa_launch_app`'s `environment` argument picks per launch: `live` (the
default then) or `fixture`, which launches the app without them. `live` on a pass without a live
server fails with `qa_live_server_missing`. Each step runs in the setting its plan QA check gives
(the fixture directory or the live server, the page, the window size and the appearance). Only for
a step whose check carries no setting does the agent pick one by what the step proves, and then on
fixtures: a step about how a state looks runs on a committed fixture, a step about what happens
after a move needs the live server. Each step's `details` starts with the one it
used, `fixture: <the fixture directory's name>` (such as `fixture: update-paused`) or `live: seed`.
A step whose state no committed fixture has is a finding, so a fixture is committed for the next
pass, and a step that needs the round trip on a pass with no live server is `unprovable`,
with that reason. The QA report's header has an **App environments** line: "fixtures and a live
server" or "fixtures only", each with its reason (the `qa:live` or `qa:fixture` label, or the plan's QA
checks set to the live server), so a wrong choice can be corrected with a label. Neither the
ticket's author nor its implementer names an environment: the walkthrough stays prose and the
proofs name tests. `launch_env` may not set the two control variables.

Symphony's own repository runs its server this way. Its `WORKFLOW.md` reads:

```yaml
verification:
  dev_server:
    build_cmd: scripts/qa-server-build.sh
    start_cmd: scripts/qa-server-start.sh
    health_check_url: "http://127.0.0.1:${SYMPHONY_VERIFICATION_PORT}/api/v1/state"
    health_timeout_ms: 600000
    runs: live_qa_pass
auto_review:
  playbooks:
    macos_app:
      requires: [mise]
```

The build command, the app bundle and the port stay in the operator's `symphony.yml`. A ticket
whose plan sets a QA check QA walks on the live server gets a live pass, and any other a
fixtures-only pass. `scripts/qa-server-build.sh` builds the
escript on the QA VM (Erlang and Elixir through mise), keeping the Hex, deps and build caches under
the QA user's home (`$SYMPHONY_QA_SERVER_CACHE`, default `~/Library/Caches/symphony-qa-server`), so
a second pass fetches and compiles only what changed. `scripts/qa-server-start.sh` starts it on
`127.0.0.1:$SYMPHONY_VERIFICATION_PORT` over the memory tracker, with its agents set to `false`,
webhooks off and the control API on, and loads the seed in `priv/qa_seed/symphony/` with
`--qa-seed` (`SymphonyElixir.QaSeed`). The seed holds tickets in each phase, a ticket on a
Needs Decision hold with an open question, one on an access hold, a paused repository, a
Symphony-wide pause, finished runs with transcripts, PRs whose checks are green, red and
pending, and a step history on QA-105: a run whose tests failed back to writing the code with
their output kept, whose build output is gone, and whose next attempt paused on a question. Two
tickets in QA hold a Conductor question whose options act when picked: QA-112's "Accept without
QA" records QA as skipped by decision and moves it to Merging, and QA-113's question stayed the
ticket's only one when a QA pass after it ended blocked; "Go on as it is" lets it continue. QA-114
is no plan and its PR's merge put it in Waiting on sub-tickets (`merged_waits`), waiting on its one
sub-ticket QA-115 (an issue's `"parentId"` names its parent), which is also blocked by it; QA-116 is
blocked by QA-114. Cancelling QA-115 lets the next poll move QA-114 to Done with no run. The seed is data, versioned with the fixtures. Nothing in that server reaches Linear or
GitHub: the tracker is the seed's file, no Linear or GitHub token reaches it, and the `gh` on its
PATH (`scripts/qa-server-gh.sh`) answers only for the seed's own pull requests. The tracker keeps
the moves, requests and replies Symphony writes in its copy of the seed's issues, and the Inbox
reads that copy every 3 seconds: the seeded question, the access hold and the plan in review are
Inbox rows, Decide takes the question's row away and Undo brings it back, and Rework, Restart and
Backlog move their tickets.

To look at it by hand on the QA VM: run `scripts/qa-server-build.sh`, then
`SYMPHONY_VERIFICATION_PORT=8090 scripts/qa-server-start.sh` (it prints the control token it
made), and open `http://127.0.0.1:8090/api/v1/state`.

For Symphony's own app, build with `make -C macos qa-app`, not `make -C macos app`. The app runs
`symphony check` on every Settings Save, and a plain `make` build has no Symphony to run it with,
so each Save would stop at the check. `qa-app` builds the PR head's Symphony from the same copy
(`mix deps.get`, then `mix escript.build`) and embeds it at
`Symphony.app/Contents/Resources/symphony`, where releases embed theirs, so the QA app checks with
the PR's code and never with an installed release. The embedded escript's first line points at
the build host's Erlang (`<code:root_dir()>/bin/escript`), so the app runs it without `mise` or
`PATH`. The build host needs `mix` and `erl` on the build's `PATH` (Erlang and Elixir as in
`mise.toml`; set `MIX=` and `ERL=` on the make line to use others) and network access for
`mix deps.get`. With `mise` shims on the QA VM, add `~/.symphony-qa` to the QA user's
`MISE_TRUSTED_CONFIG_PATHS`, since each pass copies the repository into a new directory there.
The QA app has no update key, so it never updates itself.

`symphony check` prints the build it runs first, on stderr: `Symphony <version> (<commit>)`. In QA
mode the app writes each check's exit status and output to its own stderr, which `qa_quit_app`
returns, so a QA report can quote the commit the check ran and compare it with the PR head. A
build in a checkout takes the commit from `git rev-parse HEAD`; the QA VM's copy has no `.git`, so
`git archive` writes it into `macos/source-commit` (an `export-subst` file).

The QA agent's sandbox cannot build Swift, open apps or read the screen, so Symphony runs these
tools for it on the QA VM, outside the sandbox, and checks every argument:

| Tool | Does | Refuses |
| --- | --- | --- |
| `qa_build` | builds nothing: it takes the app [the QA pre-build](#the-qa-pre-build) built for the worktree's `HEAD` and copies the stored bundle into a private directory (`prebuilt: true`). It waits for a build still queued or running, and asks for one when nobody did (the head moved after dispatch), telling the run it is working while it waits; a stored bundle gone from the QA host is built once more. A failed build is its result (`exit_status`, `output`) | a worktree with changes outside `qa-evidence/` and `.gradle-daemons/` (Symphony's own), gitignored files included: none may exist before the first `qa_build`, and none may appear or change after one; a build that could not run, or no build at all (`qa_build_unavailable`); a stored bundle that is not a usable `.app` |
| `qa_launch_app` | starts the private copy of the bundle with `SYMPHONY_BAR_QA_ROOT` set to a private directory ([QA mode](../macos/README.md#qa-mode)) and `SYMPHONY_QA_OPENROUTER_URL` set to the pass's [OpenRouter stub](#qa-passes), and returns its PID. With `api_fixtures`, a directory relative to the PR checkout (such as `macos/Tests/Fixtures/director-app/running`), it copies that directory's files into a fresh `api-fixtures-<n>/` in the pass's private directory (the run directory on the QA VM) and sets `SYMPHONY_BAR_QA_API_FIXTURES` to the copy, so the app reads Symphony's local API from those JSON files. Optional stand-ins: `gh_stub_port` sets `SYMPHONY_BAR_GH` to Symphony's own fake `gh` (written into the run directory's `bin/`) and `SYMPHONY_QA_GH_URL` to `http://localhost:<port>`; the fake POSTs each call's arguments there as form fields (`argc`, then one `arg` per argument, in order) and prints the answer, a 200 on stdout with exit status 0 and anything else on stderr with exit status 1. `linear_stub_port` sets `SYMPHONY_QA_LINEAR_URL` to `http://localhost:<port>/graphql`, where the Add Repo sheet sends its Linear queries. The QA agent serves both with the shared stubs, `python3 -B test/support/stubs/gh.py` and `python3 -B test/support/stubs/linear.py`, which answer from committed answers files, give an unknown call a clear error and log every request (see [`test/support/README.md`](../test/support/README.md#the-gh-and-linear-stubs)). `open_panel_dir` sets `SYMPHONY_BAR_QA_OPEN_PANEL_DIR`, the folder the Add Repo sheet's folder picker opens in. `update_feed_port` sets `SYMPHONY_BAR_UPDATE_URL` to `http://localhost:<port>/releases/latest`, the release feed the app's update checks read instead of GitHub's; the QA agent serves it there with the shared feed server, `python3 -B test/support/stubs/update_feed.py` (a made-up newer release, a release pair's feed, nothing newer or a 403, every request logged; see [`test/support/README.md`](../test/support/README.md#the-update-feed)). `update_check_interval_seconds` sets `SYMPHONY_BAR_UPDATE_CHECK_INTERVAL`, the seconds between the app's background update checks. `appearance`, `light` or `dark`, makes the app draw in that appearance whatever the QA host's: it sets `SYMPHONY_BAR_QA_APPEARANCE`, which Symphony's own app reads, and injects Symphony's appearance library (`priv/qa_driver/symphony-qa-appearance.m`, built with `clang` on the machine the app runs on, once per source under the state root or once per pass in the QA host's run directory) with `DYLD_INSERT_LIBRARIES`, which reads the same variable and sets any AppKit app's appearance as it finishes launching, printing `symphony-qa-appearance: <light|dark>` to the app's output. AppKit reads the system appearance from the global defaults only, so a launch argument such as `-AppleInterfaceStyle Dark` cannot do it; a light launch also passes `-NSRequiresAquaSystemAppearance YES`. An app built with the hardened runtime ignores the library. Without `appearance` the app follows the host. The host's own appearance is never switched: a pass that died would leave it switched for the next pass, and switching it needs Apple Events, which the QA host blocks. With `release_pair: true` it starts a fresh copy of the [signed release pair](#the-signed-release-pair)'s N instead of the `qa_build` bundle, with the pair's update feed beside it. Every launch of the pass shares one QA root, root 1 (`app-root/` in the run directory on the QA VM), so its settings carry from one launch to the next. `fresh_root: true` (default `false`) starts the app in a new, empty QA root instead, `qa-root-<n>/` beside the first and numbered from 2, with the same `api_fixtures`, stand-ins and `launch_env`, for a first-launch step, a step that resets the app, or a scenario that must not see earlier settings; `root: <n>` starts it in a root the pass already has (`root: 1` is the first). The result names the app's `root`; a release pair's app is relaunched in its root, and `qa_open_status_menu` writes into it. `page` opens Symphony.app's window on that page at launch, named by its name or title (`Home`, `Tickets`, `Audit`…; `SYMPHONY_BAR_QA_OPEN_VIEW`), and `ticket` on that ticket's page (`SYMPHONY_BAR_QA_OPEN_TICKET`), over the page when both are given; the result names them as `page` and `ticket` | a `page` the window lacks (`qa_unknown_page`, naming the pages it has), a `ticket` that is not an identifier; `fresh_root` that is not a boolean, or with `root`; a `root` the pass does not have (`qa_unknown_root`, naming the pass's roots); a fresh root that cannot be made; an executable that changed since the last `qa_build`, or a worktree `qa_build` would refuse; an `api_fixtures` path that is absolute or resolves (symlinks followed) outside the checkout or into its `.git`, or not a directory, a directory holding a symlink, a special file or a file with other hard links, over 5 MB or over 1000 files, and a file replaced while it is read; a stub port that is not one of `QA_HOST_PORTS`; an `open_panel_dir` that `qa_put_checkout` did not return in the pass; an `update_check_interval_seconds` that is not a positive integer; an `appearance` other than `light` or `dark`, or an appearance library that cannot be built (`qa_appearance_unavailable`); `release_pair` before a successful `qa_build_release_pair`, or with `update_feed_port` |
| `qa_quit_app` | quits a launched app and returns its recent output | a PID it did not launch |
| `qa_screenshot` | saves the app's on-screen windows to new files `qa-evidence/<name>.png` | a PID it did not launch, a window of another app, a name that already exists (file or symlink) |
| `qa_ax_tree` | reads the accessibility tree (role, title, value, frame; never a secure field's value), filtered by `role` or `text`, capped in depth, nodes and size | a PID it did not launch |
| `qa_ax_press`, `qa_ax_set_value` | press an element (or `AXRaise` a window) and set a field's value: a text field gets it typed in with key events sent to the app alone (brought to the front, focused, text selected, then Tab), so the app sees the edit; other controls get `AXValue` set | a PID it did not launch, a tab or line break for a single-line field |
| `qa_ax_select` | selects a table or outline row (an `AXRow`, or a cell inside one), which answers no `AXPress`: sets the table's `AXSelectedRows` to that row, or the row's `AXSelected`, checks the row reports itself selected, then brings the app forward and focuses the table so `qa_key` acts on the selection | a PID it did not launch, a `path` that is not a row or inside one |
| `qa_click` | clicks the centre of an element's frame (`path`) or a point on screen (`x`, `y`), `clicks: 2` for a double click, after bringing the app and the element's window forward and moving the pointer there; the click goes as a mouse sends it (button down, button up, through the HID tap, `via: "hid"`) once the app is the active app, since a click posted to the app's process never activates it and an inactive window takes it as the click that activates it. Returns the element under the pointer and whether the tree or windows changed, and when a single click on an element changed nothing and the element answers `AXPress`, presses it that way (`fallback: "AXPress"`), which QA files as a finding against the harness. SwiftUI buttons and links check where the pointer is when the mouse goes up, so a click away from it does nothing | a PID it did not launch, an element with no frame, off screen, or under another app's window (`covered`, naming the app), another app staying the active app (`not_frontmost`, naming it), both or neither of `path` and `x`/`y` |
| `qa_hover` | moves the pointer over an element's centre (`path`) or a point on screen (`x`, `y`) after the same checks, and waits up to 2 seconds for the app's accessibility tree to settle, so a hover state can be screenshotted; the pointer stays there. Returns the cursor the app reports it set there, from the cursor report a QA-mode app writes in its QA root (`cursor/<pid>.json`, read again for up to a second until it is for the point moved to): `cursor` (`pointing_hand`, `arrow`, `i_beam`, `open_hand`, `closed_hand`, `operation_not_allowed`, `resize_left_right`, `resize_up_down`, …), `cursor_element` (the named element that set it), `cursor_source` (`recorded`; `none`, the arrow no element set; `unrecorded`, a cursor the app holds that none of its recording places set there; `no_report` from a build without the report) and `cursor_note`. Never compares cursor images | what `qa_click` refuses, a point outside the app's windows, both or neither of `path` and `x`/`y` |
| `qa_context_menu` | right-clicks an element's centre or a point after the same checks and returns the menu that opened (each item's path, title, enabled state and shortcut) and its pop-up `window_id`, for rows and controls whose `AXShowMenu` is unsupported | what `qa_hover` refuses; no menu opening within 2 seconds (`no_menu`) |
| `qa_drag` | drags as a mouse does between `from` and `to` (each an element's centre, `path`, or a point, `x` and `y`) after the same checks at both ends: moves the pointer to the start, presses the left button, holds it `hold_ms` (150 by default), moves to the end in `steps` moves (30 by default) and lets go there, all through the HID tap; returns the element under the drop, whether the tree or windows `changed`, and whether it `settled` | a PID it did not launch; an end that is not the app's own window on screen (`not_on_screen`, `covered`); another app active (`not_frontmost`); `hold_ms` over 5000 or `steps` outside 2 to 200 |
| `qa_scroll` | scrolls the `AXScrollArea` at an element (`path`, the area or anything inside it) or a point (`x`, `y`) as a trackpad does, after the same checks: moves the pointer to the middle of the area and posts scroll-wheel events to the app alone, aimed at its window there (when those move nothing, posts them again where the pointer is, over the app's own window: `via: "hid"`). By `dx`/`dy` in `unit` `pixel` (default) or `line`, positive `dy` down, or to an `edge` (`top`, `bottom`, `left`, `right`): rounds of 3000 pt until two in a row move nothing (`at_edge`), so rows a page load adds at the end are reached too, for at most 40 seconds (a round takes seconds on a loaded runner, and the helper stops a command at 60). Returns the rows on screen (`visible`: `count`, `first`, `last`, and a table's `visible_rows`/`rows`), the `scroll_bars` values and, for a delta, how far the content `moved`. A SwiftUI `ScrollView` or `List` answers no scrolling key and its overlay scroll bar takes no `AXValue` | what `qa_hover` refuses, both or neither of `edge` and `dx`/`dy`, a zero delta, more than 20000 pt or 2000 lines; nothing scrolling there (`no_scroll_area`) |
| `qa_key` | presses a named key (`return`, `escape`, arrows, …) or one character key, with `command`, `shift`, `option` or `control`, in the app's focused window, with key events sent to the app alone; a `command` shortcut goes as a keyboard sends it (each modifier's key down, the key, the modifiers up, through the HID tap) once the app owns the keyboard, since AppKit's menus take key equivalents from no other route; returns the focused window and element, and `via` (`pid` or `hid`) | a PID it did not launch, a key or modifier outside that list, an app with no focused window, a `command` shortcut while another app owns the keyboard (`not_frontmost`) |
| `qa_resize_window` | sizes the app's main window (or the `AXWindow` at `path`): moves it to the top left of the screen and resizes it to `width`×`height` points, or the screen's usable area when that is smaller, with `AXSize` or else the window's zoom button. Without a size it sets the playbook's QA target window (2560×1440 by default). Returns the window frame it reached, the screen and its usable area, `target`, and for the target `limited` when the screen is under it | a PID it did not launch, a size under 320 or over 8192 pt, a `path` that is not a window |
| `qa_open_status_menu` | opens a launched app's status-bar menu on screen, as a click on its menu bar item would, and returns the menu's `window_id` and `frame` once it shows, for `qa_screenshot`; `qa_key` with `escape` closes it. It writes an empty `status-menu/open-<pid>` under the app's QA root on the QA VM, which the app takes in [QA mode](../macos/README.md#qa-mode) only, then waits up to 10 seconds for a pop-up menu window (layer 101) in the app's window list. It goes around Accessibility because `AXPress` on the status item blocks until the menu closes (AXError -25204) and a click on it is refused as covered | a PID it did not launch; a menu that does not show within 10 seconds (`qa_status_menu_not_opened`), after which it removes the request so the menu does not open later |
| `qa_check_app` | says whether a launched app still runs (also after it exited), answers an accessibility request within 10 seconds (else it is hung), and has written a new `~/Library/Logs/DiagnosticReports/<executable>*` crash report since launch (read on the QA VM), with each problem naming the `page` the agent passes and the window size `qa_resize_window` set, and names the app's QA `root` | a PID it did not launch |
| `qa_wait_check` | waits `seconds` (1 to 120) inside Symphony, then answers as `qa_check_app`, with `waited_seconds`, so no QA session sleeps in its shell. `qa_check_app` and `qa_wait_check` add `app_state`: the page shown (`page`, `page_title`), the `ticket` open and the `selected` and `focused` named elements, as the app reports them in its element report (`null` with `app_state_note` for an app that writes none) | a PID it did not launch (before waiting); `seconds` outside 1 to 120 |
| `qa_elements` | reads the element report a QA-mode app writes in its QA root (`elements/<pid>.json`, rewritten a moment after its screen changes; a release build writes none): the named elements on screen, each with its stable `name` (also its accessibility identifier), its `frame` in screen points from the main display's top left (as `qa_ax_tree` frames), `visible`, `fully_visible`, `shown` (the part that shows), `selected`, `focused` and its named `parts`' frames; the app's `state`, its `windows` and `names` (the naming scheme, `QAElementNames` in the app). `prefix` and `visible_only` narrow the list. It copies the report aside in the run directory on the QA VM and reads the copy | a PID it did not launch; an app with no report (`qa_elements_missing`) or one it cannot read (`qa_elements_unreadable`) |
| `qa_scroll_to` | brings a named element into view: scrolls as `qa_scroll` does (at the middle of the window, or of `at`, a shown element of the list) toward the element when the report has it, or a page at a time `direction` (down, then up) for a row a lazy list has not drawn, waiting 400 ms after each scroll for the app to report again, until the report shows all of it (toward the cut edge while only part shows); returns the element with `scrolls` and the app's `state`, with `partly_shown` for an element taller than its list | what `qa_scroll` refuses; a name that never shows within `max_scrolls` (20 by default, at most 50) or once the list stops moving (`qa_element_not_found`) |
| `qa_measure_elements` | measures between two named elements or parts (`name:part`) from the frames the app reported, not from a picture: each edge's and centre's `offsets` from `a` to `b`, the ones `aligned` within `within` points (0.5 by default), the `gap` on each axis (negative when they overlap), the `size` difference and the centres' `distance` | a name or part not in the report (`qa_element_not_found`); as `qa_elements` |
| `qa_crop` | cuts a rectangle (points from the picture's top-left) out of a picture in `qa-evidence/`, enlarges it `zoom` times (2 by default) and saves it as a new `qa-evidence/<name>.png`; Symphony decodes and writes the PNG itself, on its own host, with no tool | a path outside `qa-evidence/`, a symlink or a file with other hard links (`qa_picture_refused`); a missing picture (`qa_picture_missing`); a file it cannot read as a PNG (`qa_picture_unreadable`); a rectangle past the picture (`qa_picture_out_of_bounds`); a name that already exists |
| `qa_measure` | measures in points inside such a picture: the distance between two `points`, or each region's edge (`left`, `right`, `top`, `bottom`: its first or last pixel unlike the region's corner) and, for two or more on one axis, their `offset` and whether they are `aligned` within `within` points (1 by default). A picture's scale comes from its `pHYs` density (144 dpi is 2), else 1, unless the call names `scale` | as `qa_crop`; edges on both axes in one call; a region with no edge in it (`qa_measure_no_edge`) |
| `qa_sample` | samples a launched app's threads on the QA VM with `/usr/bin/sample <pid> <seconds> -mayDie -file <path>` for `seconds` (1 to 10, default 3), copies the report into `qa-evidence/<name>.txt` (by default `sample-<pid>-<time>`; a new file, never one replaced) and returns the main thread's heaviest path in the report's call graph as `stack`, outermost frame first, each with its sample count, with the thread's header line as `thread` and the `page` the agent passes. QA takes one when an accessibility, scroll or key call times out on an app `qa_check_app` calls healthy, or one it calls hung, and quotes the stack in the finding | a PID it did not launch, an app that exited or a process `sample` cannot find (`qa_no_app`); `seconds` outside 1 to 10; a name that exists (`qa_sample_exists`) |
| `qa_put_file` | puts a fixture file the agent wrote (a test `symphony.yml`, a `WORKFLOW.md`) where the app can open it and returns that path: a copy in the run directory's `files/` on the QA VM | a file that resolves outside the worktree and the pass's `$TMPDIR`, a symlink, a directory or other non-regular file, a file with other hard links, a file over 1 MB, and a file replaced while it is read |
| `qa_put_checkout` | puts a git checkout where the app can open it: clones a `git bundle` the agent made into `checkouts/<remote_name>` in the driver's directory (the run directory on the QA VM) with no hooks, sets its `origin` to `remote_url`, and returns its path. Nothing is fetched from GitHub | the bundle files `qa_put_file` refuses, a `remote_url` that is not `https://github.com/<owner>/<repo>`, a `remote_name` that is not a plain file name, a checkout name already taken in the pass |
| `qa_build_release_pair` | builds the [signed release pair](#the-signed-release-pair) (`make -C macos release-pair`) where the app runs, signed with the QA host's test signing identity, into the pass's private directory, and returns its `manifest.json` | a worktree `qa_build` would refuse; a QA host without the identity (`qa_signing_identity_missing`) or whose identity is not trusted for code signing (`qa_signing_identity_untrusted`), which the QA agent reports as `blocked`, unless a `worker_host` with passwordless `sudo` lets Symphony install it first (`signing_identity_installed: true`) |
| `qa_relaunched_app` | waits up to `wait_seconds` (default 60) for the update helper of a release pair's app to ask for the app to start again, after an install or a rollback, starts that bundle in QA mode with the launch's environment and returns its PID, `version` and `build` | a pass that launched no `release_pair` app; a bundle no `release_pair` launch made; no request in time (`qa_no_relaunch`) |
| `qa_update_feed` | returns the release pair's feed's `mode`, `url` and the app's `requests` to it (oldest first, at most 200), after switching it to `mode` when given: `publish` offers N+1, `none` nothing newer, `forbidden` answers 403 | a pass whose feed is not running; another `mode` |
| `qa_gallery` | for Symphony.app: runs the Component Gallery in the built bundle (`Contents/Helpers/SymphonyGallery`) on the QA VM. Without `entry` it returns the gallery's `entries` and `widths`. A stepped pass's design check calls it for none of the Gallery's pictures: its Gallery step draws and compares them (`symphony:qa_gallery`). With `entry` (and `variation`, `width`: `laptop`, `desktop` or a number of points) it draws that entry without a window and copies each picture into `qa-evidence/` under the gallery's file name; a component's `entry` alone draws all its variations on one board. A picture `qa-evidence/` already holds is kept and returned with `existing: true` | a pass with no successful `qa_build`; a bundle without the gallery (`qa_gallery_missing`); a name that is not letters, digits, `.`, `_` or `-`; a `variation` or `width` without an `entry`; a screen without a `variation`; a gallery that exits non-zero (`qa_gallery_failed`) |
| `qa_gallery_open` | for Symphony.app: launches the built app as `qa_launch_app` does, on the fixture folder `macos/Tests/Fixtures/gallery` in the `fixture` environment, with `--open <entry>` and the `variation`, `width` and `appearance` given as the app's arguments, so the app starts the Component Gallery's window in its place; returns what a launch returns | what `qa_gallery` and `qa_launch_app` refuse; a call without `entry` |
| `qa_api_requests` | returns the requests the apps of one QA root logged there, with `api_fixtures` or a live Symphony, that no call returned yet: each move (POST, DELETE) from `api-requests.jsonl` with its `at`, `method`, `path` and `body`, and each read (GET) from `api-reads.jsonl` with its `at`, `method`, `path`, `query` and `status`, oldest first. `method` and `path` narrow the list, and the requests they leave out stay for a later call; at most the last 500 that match, with `dropped` counting the rest. It takes the logs away so the next call returns only newer ones; it reads them on the QA VM. `root: <n>` names the root (a number `qa_launch_app` returned); without it, the root of the last launch. The result names the `root` it read | a `root` the pass does not have (`qa_unknown_root`), a log that cannot be read |

At most three launched apps run at once, and every app still running is quit when the pass ends.
Only QA agents see these tools; executor and reviewer sessions cannot list or call them.

The playbook judges a window only after it settles: it waits about 10 seconds after the window
opens (with `qa_wait_check`, never a sleep in the session's shell), changes focus once, and then checks the sizes of the content and scroll areas in the
accessibility tree, not just the window frame. A window that opens at full height and collapses
seconds later fails, with the AX tree quoted and a screenshot attached.

QA does three things, in this order, in every app playbook (`macos_app`, `web`, `android_app`):
the walkthrough steps marked `Proved by: QA`, a **Design check** of every UI deliverable, then the
playbook's other checks of the running app (on macOS a health check on every page the walkthrough
visits, below). The Design check judges each window, page, screen or menu the change adds or
changes by sight: screenshots of the real app, compared with the ticket's or the parent's Screens
and with `docs/design/design-system.md` (the design system alone when no Screens cover it) for
layout, spacing, alignment, truncation, contrast, symbols, wording and whether it looks finished.
The report has one `Design check: <deliverable>` step per UI deliverable, with its screenshots and
the design it compared with; a visible mismatch fails it, even when every structural check
passes. On macOS a status-bar menu is opened on screen with `qa_open_status_menu` and judged from
its screenshot. Android switches appearance with `qa_android_dark_mode`; the web playbook uses the
page's theme control or the browser's emulated `prefers-color-scheme`, and says when dark is not
applicable.

On macOS, QA judges the app at one **QA target**, settings of the `macos_app` playbook: its
`appearance` (dark by default) and its window size, `window_width`×`window_height` (2560×1440 pt by
default). `qa_launch_app` and the Component Gallery draw the app in the target's appearance when the
call names none, and the stepped pass's launch step sizes the main window to the target with
`qa_resize_window` and no size; the agent does the same after each launch it makes. Every
walkthrough step, screenshot and design check runs there, and the report names the size. The
Gallery saves a component's board in the target's appearance and a screen at the target window's
width. Another appearance or size is judged only when the ticket is about it: its ask or plan names
light mode (or the other appearance), a small window or a specific size, or the change is to how
the app adapts to its appearance or window size. The QA plan decides, and its briefs name the
other appearance or size. The app's own opening size and minimum (both 1440×900 for the Director)
do not count; a target narrower than the minimum cannot be reached.

Some layout crashes only happen in wide windows, so on every page the walkthrough visits, at the
target size, the agent calls `qa_check_app` with the page's name. The step fails when the app exits,
hangs (no accessibility answer for 10 seconds) or writes a new crash report, and the report names
the page and the window size. A QA screen under the target size (a VM with a 1920×1200 pt display,
or a 2560×1440 display in a Retina mode, which is 1280×720 pt) cannot hold the target window: the
resize says it was limited, and Symphony reports a `pass` from that screen as `blocked` for a person
instead of passing it, with a reason that names the screen's size and the size it needs. A `pass`
that never sized a window to the target is `inconclusive`, with the reason that the app was not
judged at the QA target: QA runs once more, then a person decides. A `pass` with `scope: none` owes
no target resize, since it has nothing on screen to judge. An epic review gets every enabled
playbook whatever the epic shipped, so it owes the target resize only when it launched an app: an
epic review of a backend-only epic that launched none keeps its `pass`, and one that launched an
app without it is `blocked`. Give the QA VM a display of the target size in points: stop it, run
`tart set symphony-qa --display 2560x1440pt` on the Mac that runs it, and start it again. Setup
measures the QA VM's screen in points (`system_profiler SPDisplaysDataType` over SSH, the size the
display looks like) and lists a screen under the target size as a problem, naming both sizes and
that command. The resize needs no grant beyond the helper's Accessibility.

The screenshot and accessibility tools run Symphony's Swift helper on the QA VM, under the Screen
Recording and Accessibility grants on its `sshd-keygen-wrapper` (step 4 below), so neither grant
is ever made on the Symphony Mac, to `Symphony.app` or to the terminal you run `symphony` from.
macOS passes an app's grants to every process it starts, and Symphony starts the coding agents,
which run with `--dangerously-skip-permissions`. Without a grant the tools return
`qa_permission_missing`. The QA agent marks the app steps `blocked`, still runs the steps of the
other playbooks offered (`cli`, `web`) and reports each as `pass` or `fail`, then answers
`blocked` with the missing permission as the reason, which the QA report records.

##### The seed and the fixtures are checked before QA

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
the head holds it. When state is missing the ticket goes to `Rework` at once, with no QA host or
session taken, and a finding per check names the check and each missing path, which the rework run
reads with the open findings. A QA check with no `walked_on` and no `setting` (a plan written
before them) is not judged; a ticket with no plan, no QA check left to walk, or a change QA skips
gets no check; and a head that cannot be read goes on to QA, the step saying why. No setting turns
it on or off, and it adds no file to the repository.

##### Running QA in a QA VM

`qa_build` runs the PR's build and app unsandboxed, as a person building the PR would. To keep
that away from your credentials, `macos_app` QA runs only in a dedicated macOS VM, which
`auto_review.worker_host` names:

```yaml
auto_review:
  worker_host: qa@qa-vm.local     # user@host or host:port, as in workers.ssh_hosts
```

Symphony never builds or runs the PR's app on its own Mac, as you or as another macOS user there:

- with no `worker_host`, a `macos_app` pass builds and launches nothing. Each `qa_*` tool fails
  with `qa_worker_missing`, naming this section, and the QA agent answers `blocked`;
- a `worker_host` that is this Mac under any name (`localhost`, `127.0.0.1`, `::1`, its `.local`
  name, a LAN address, any user) is refused at the start of each pass with
  `qa_worker_same_machine`, before anything runs there. Symphony compares the hardware: the
  `IOPlatformUUID` that `ioreg -rd1 -c IOPlatformExpertDevice` prints on the QA host over SSH, and
  here. A VM has its own. A QA host whose UUID can't be read is refused as unreachable.

Setup reports both: a repo whose playbooks include `macos_app` while no `worker_host` is set, and a
`worker_host` that is this Mac, each with a button that opens this section. It also reports a QA VM
whose screen, in points, is under the QA target window, with the `tart set` command that fixes it.

##### The QA pre-build

With `build`, `app` and a `worker_host` set, Symphony builds the app for a PR head itself, with no
agent, before QA starts. There is no setting for it: it is on exactly when the playbook is.

- **When.** The build of a head is asked for when its ticket enters `Code Review`, so it runs beside
  the review and CI, when the PR watcher records a new head for a ticket in `Code Review` or `QA`
  (branch upkeep, a CI Fix return, a person's push), and at QA dispatch for a head nobody asked for
  yet, always for a ticket that holds a slot: a ticket without one has its build asked for once it
  takes one. Builds left running when Symphony stopped are asked for again when it starts.
- **Which heads.** Only a head whose QA pass selects the `macos_app` playbook is built: the same
  selection the pass makes from the paths the head changes, the `qa:<kind>` labels and the
  walkthrough. A head whose pass selects only another playbook (an Android-only repository, a change
  outside the app's `paths`) gets no build and no hold, and a build that failed on it sends nothing
  to `Rework`, whatever held it before. The builder reads the paths a head changes once, with its
  tree, in its own task (fetching a commit or base branch the ticket's workspace does not hold), and
  stores them with the head; the QA dispatch gate decides from that stored answer and runs no git. A
  head the builder has not read yet is held while it reads, and released at once when its pass
  selects no `macos_app` playbook. A head whose changed paths still can't be read is stored so and
  not read again; it is not built ahead of QA, held or sent back: its pass reads the diff in its own
  worktree and asks for the build itself when it selects the app.
- **What is built.** A build is kept by the commit's tree (`git rev-parse <sha>^{tree}`), so a head
  whose content was already built, such as a merge of the base branch that changed nothing, is ready
  at once. A tree that built, or whose build failed, is never built again: its files did not change.
- **A head that moves.** When a ticket's head changes and no other ticket's head (and no waiting QA
  pass) needs the tree being built, that build is cancelled at once: Symphony kills its whole
  process group on the QA host (its pid is kept in `build.pid` in the repository's folder there while
  it runs), and only then starts the next build there. The cancelled tree keeps no record, as if it
  had never been asked for. Every build also kills a build still running in `work/` before it touches
  it, so one a restart of Symphony left behind never writes there beside the new one.
- **Where.** On the QA host, in `~/.symphony-qa/store/<repo key>/`. `work/` is one checkout of the
  repository that stays between builds: Symphony brings it to the commit by writing only the files
  whose content changed (`git archive`, then `rsync --checksum`) and removing the files the commit no
  longer has, so the compiler's own incremental state under it still holds and a build compiles
  only what changed. `build` runs there, one build at a time on a QA host, with the QA user's login
  environment and `build_timeout_ms` (a build that runs longer is killed on the QA host).
  `builds/<tree>/` holds the finished `.app`; the newest five
  trees are kept. The QA host passes the same checks as for a pass
  ([Running QA in a QA VM](#running-qa-in-a-qa-vm)).
- **`QA_HOST_PORTS`.** The pre-build runs outside any pass, so no host-port tunnel is open and
  `build` gets no `QA_HOST_PORTS`. A build that needs it (to write a stub's URL into the app) must
  work without it too; the stand-ins `qa_launch_app` sets at launch do not depend on it.
- **QA waits for it.** A QA ticket whose build is queued or running is not dispatched: it reads
  "Waiting for a build" until the build ends, and then dispatches at once. A QA pass never builds
  the app: `qa_build` takes the stored app as the pass's build and says so (`prebuilt: true`).
- **A failed build.** When `build` exits non-zero, or exits 0 without making a usable `.app` at
  `app` ("The build command finished, but it made no app at <app>"), the ticket goes to `Rework`
  without a QA run, each time it reaches QA on that tree (once per arrival). Its QA report carries
  the build command, its exit status and the end of its output, for the next run to fix.
- **A build that could not run** (no QA host it may use, the QA host refused or unreachable, the
  commit not copied, a timeout): the ticket stays in QA, held, reading "The QA build could not run:
  <reason>". Nothing tries again on a timer. The build is asked for again by a new head, by
  Symphony's start, by a person who lifts the hold with **Unblock** in the Director, and by each new
  QA pass the first time its `qa_build` asks for the commit, whoever started the pass ("Run QA
  again", the Conductor, the machine's own retry): the pass gets the outcome of that new attempt,
  never the old record. A build unavailable again fails that pass with the new reason, and the next
  pass tries once more.
- **A ticket with no workspace folder** (reclaimed, deleted by hand): the commit is read only in
  the ticket's workspace folder, so nothing reads it while the folder is missing, and no record is
  left. The QA ticket dispatches without a build ahead; its run makes the workspace first, and its
  pass's `qa_build` asks for the build there.

Symphony reaches the QA VM with the same SSH transport as `workers.ssh_hosts` (`SYMPHONY_SSH_CONFIG`
applies), non-interactively, so key authentication must already work. Do not list it in
`workers.ssh_hosts`: that list also receives coding runs. The QA agent still runs on the Symphony
host and the worktree checks still apply there. Then:

- `qa_build` copies the bundle [the QA pre-build](#the-qa-pre-build) stored for the worktree's
  `HEAD` into a `0700` run directory under `~/.symphony-qa/runs/` on the QA host, and builds
  nothing there;
- `qa_launch_app` starts that copy with only `SYMPHONY_BAR_QA_ROOT` and `SYMPHONY_QA_OPENROUTER_URL`
  set, plus `SYMPHONY_BAR_QA_API_FIXTURES` when the agent passes `api_fixtures` (the checked files
  go over SSH as a tar into a fresh `api-fixtures-<n>/` in the run directory) and the stand-ins the
  agent asks for, over an SSH session that forwards the URL's loopback port on the QA host back to the
  OpenRouter stub on the Symphony host;
- at the start of the pass Symphony picks three free loopback ports on the Symphony host and
  hands them to the QA agent as `QA_HOST_PORTS` (in the prompt and its environment); the app was
  built before the pass, without them ([the QA pre-build](#the-qa-pre-build)). It opens one
  SSH session to the QA host that forwards each of them from the QA host's loopback to the same
  port on the Symphony host (`ssh -o ExitOnForwardFailure=yes -R <port>:127.0.0.1:<port>`), and
  closes it when the pass ends. The agent serves the app's stubs and proxies on `127.0.0.1` at
  those ports, and the app uses `http://localhost:<port>`. Loopback works whatever address the QA
  VM has (a bridged VM cannot reach the NAT address `bridge100` still has) and needs no macOS
  Local Network permission, which an app connecting to a LAN address asks a person for. A port
  the QA host refuses is retried with fresh ports; a tunnel that still cannot open makes the pass
  `blocked` with the reason, and one that closes during the pass is reopened at the next
  `qa_launch_app`, which fails with `qa_host_tunnel_failed` when it cannot;
- the Swift helper is compiled there with `swiftc` on first use in each pass, into the run
  directory's `helper/`. Passes never share it: each PR's build runs as the QA user, and a helper
  it replaced could answer the permission, window and accessibility calls of later passes. It
  runs its commands directly over SSH, with the grant on `sshd-keygen-wrapper` (step 4 below);
- screenshots are captured there and copied back into `qa-evidence/` in the local QA worktree, so
  the agent attaches them as before;
- `qa_put_file` copies the fixture over SSH into the run directory's `files/` and returns that
  path, since the app cannot read files on the Symphony host;
- `qa_api_requests` moves the app's `api-requests.jsonl` and `api-reads.jsonl` aside in the run
  directory and copies them back over SSH;
- `qa_launch_app` with `fresh_root: true` makes the new QA root, `qa-root-<n>/`, in the run
  directory there with `mkdir` over SSH, and the app runs in it;
- with `verification.dev_server.start_cmd` set and its `runs` rule `every_qa_pass` (every
  `macos_app` pass) or `live_qa_pass` (a pass the ticket's plan marks live), whatever
  `verification.enabled` says (the server then never starts on the Symphony host), the project's
  dev server runs on the QA host, beside the app, which cannot reach a server on the
  Symphony host. When the pass starts, before the agent does, Symphony copies the worktree's `HEAD`
  into `dev-server/src/` in the run directory (a copy of its own, since each `qa_build` unpacks
  `src/` afresh), runs `verification.dev_server.build_cmd` and then `start_cmd` there as the QA user,
  unsandboxed like `qa_build`, with `SYMPHONY_VERIFICATION_PORT` set to the playbook's
  `dev_server_port` (default `8090`), `HOME` set to a fresh `dev-server/home/` (so the QA user's
  config files are never read) and `TMPDIR` to `dev-server/tmp/`. On macOS that home has a default
  keychain of its own (`Library/Keychains/symphony-qa.keychain-db`), unlocked with no lock timeout,
  so a server that keeps a secret in the Keychain runs its real code there and no system window
  asks for a keychain over the app; it goes with the run directory. `start_cmd` runs in a process
  group of its own and logs to `dev-server/server.log`. The QA host polls `health_check_url` with
  `curl` until it answers 200 or `health_timeout_ms` passes, and after each answer checks that
  `start_cmd` still runs, in the foreground as on the Symphony host: a 200 from another server on
  the port never counts. A build
  that fails, a server that exits (one that could not bind its port, say), or a health check that
  times out makes the pass `blocked` before the agent starts, with the reason
  `qa_dev_server_failed: …` and the log's last 20 lines; self-heal files its fix ticket, component
  `dev_server`, in the project's repository. The QA prompt names the server's URL. When the pass
  ends Symphony sends the group `stop_signal`, waits `stop_timeout_ms` and kills what is left,
  then removes the run directory. The Symphony host starts no dev server of its own for that
  playbook.

  One pass at a time runs a dev server on a QA host's port, since the app under test reads its
  hub URL from its own defaults and the port is fixed. Before it starts its server (so before any
  `qa_build`), a pass takes a lease on the `worker_host` and `dev_server_port`; a second pass
  waits for it, first come first served, and starts once the first pass stopped its own server
  at its end. While it waits, `GET /api/v1/state` lists it under `dispatch_skipped` with
  `waiting for the QA host's dev server port: 8090 on … is held by TP-…'s QA pass`. Passes
  without a QA-host dev server never wait. The lease lives in Symphony, so it covers the passes of
  one Symphony. Before `start_cmd`, a port something already listens on (a server another pass or
  a crashed Symphony left behind) makes the pass `blocked` with
  `qa_dev_server_port_busy: 8090 held by pid <n> (<ticket>)`: the listener's pid, from `lsof` on the
  QA host, and the ticket of the pass whose server it is, read from its run directory.

  The log lines are `QA dev server started issue_id=… issue_identifier=… worker_host=… port=…
  pid=… lease=<worker_host>:<port>` and `QA dev server stopped … outcome=…`; a pass that has to
  wait logs `QA dev server lease busy: <ticket> waits worker_host=… port=… held_by=<ticket>`, and
  the hand-over `QA dev server lease passed from <ticket> to <ticket> …`;
- `qa_launch_app` adds the playbook's `launch_env` after Symphony's own variables;
- the run directory is removed when the pass ends. A build that times out is stopped on the
  Symphony side; on the QA host it may run until it finishes.

At the start of each pass Symphony checks that the QA host cannot reach your credentials and
refuses it otherwise. The `qa_*` tools then fail with `qa_worker_unsafe` naming each problem, and
the QA agent answers `blocked`. The check fails when the QA host:

- can open your `~/.ssh`, or read your `~/.config/gh/hosts.yml` or login Keychain
  (`~/Library/Keychains/login.keychain-db`), at your home path;
- can read a file in Symphony's private state directory, which means it runs as you;
- has a private key in its own `~/.ssh`, GitHub CLI credentials in `~/.config/gh`, or a global git
  credential helper;
- has a forwarded SSH agent (`ForwardAgent yes` for that host in your SSH config).

An unreachable host gives `qa_worker_unreachable` and a `blocked` verdict.

Next, Symphony looks for each executable the playbook lists in `requires` with `command -v`, in
the shell and environment the build gets (a non-login shell over SSH on the QA VM):

```yaml
auto_review:
  playbooks:
    macos_app:
      requires: [go, pg_ctl, initdb]   # default none
```

A missing one makes the pass `blocked` before the agent starts, with the reason
`qa_host_missing_tool: <name>`. The fix belongs to the QA host, not to the project, so self-heal
files it under the `worker_host` component in Symphony's repo, where
[`scripts/qa-vm/provision.sh`](../scripts/qa-vm/provision.sh) installs the toolchain. A repo's
`WORKFLOW.md` may set its own list; the app's Settings edits the one in `symphony.yml`, under
**macOS app QA**.

One QA host keeps state across passes. Removing the run directory removes the pass's source,
bundles and helper, but anything a build or app leaves behind as the QA user stays on the host: a
build that timed out and is still running, a background process, or changes to that user's files,
caches and login environment. Any of these can tamper with a later pass. Symphony does not reset
the host between passes. For full isolation, reset the VM between passes by running QA from a
fresh throwaway clone of a clean image (see step 6 below).

**Setting up the QA VM.** With [tart](https://tart.run):

1. `tart clone ghcr.io/cirruslabs/macos-sequoia-xcode:latest symphony-qa` (an image with Xcode,
   so `swiftc` and your build tools are there), then `tart run symphony-qa`.
2. In the VM, sign in as its user (tart images use `admin`), turn on **System Settings → General →
   Sharing → Remote Login**. QA needs a logged-in desktop session to open windows: it is
   `symphony-desktop`'s, which `scripts/qa-vm/provision.sh` (step 5) makes the automatic login. A
   pass launches its app and driver in that session (`sudo launchctl asuser <uid> sudo -u
   symphony-desktop …` from the QA user's SSH, so the QA user's passwordless sudo is needed), in
   the QA user's `~/.symphony-qa`, which the script shares with `symphony-desktop`; the script also
   holds `symphony-desktop`'s network to the loopback with a pf anchor.
3. Do not sign in to an Apple Account, copy SSH keys, run `gh auth login` or store passwords in the
   VM. Add your public key to the VM user's `~/.ssh/authorized_keys` only.
4. Grant TCC once, in the VM: **Privacy & Security → Screen & System Audio Recording** and
   **Accessibility**, use **+**, press **⌘⇧G**, enter `/usr/libexec/sshd-keygen-wrapper` and turn it
   on. Commands started over SSH are attributed to it, so this covers `screencapture` and the
   helper. Restart the VM.
5. Install what `build` needs, then run the build once by hand over SSH to confirm it works. For
   Go, Postgres 18, jq and minisign, run `scripts/qa-vm/provision.sh admin@<vm>` from the Symphony Mac: it
   installs Go from go.dev (`--go-version`, default `1.26`) and Homebrew's `postgresql@18`, `jq`
   and `minisign` (which the signed release pair's build signs the update with), links them into `/usr/local/bin` and puts that first on the non-login SSH `PATH` in
   `~/.zshenv`, and prints each tool's version from a fresh SSH session. It never starts Postgres
   or creates a cluster, refuses a VM that holds push credentials, and installs nothing when run
   again. List the tools in the playbook's `requires` so a pass on a VM without them says so. The [signed release pair](#the-signed-release-pair)'s test
   signing identity needs nothing here: the tart image's `admin` has passwordless `sudo`, so QA
   installs it the first time a pass builds the pair, and again on a clone reset from an image
   without it.
6. Stop the VM and keep it as a clean image. To reset it between passes, delete the working copy
   and clone it again: `tart delete symphony-qa-run; tart clone symphony-qa symphony-qa-run;
   tart run --no-graphics symphony-qa-run`. Point `worker_host` at the clone (`tart ip
   symphony-qa-run` prints its address); it keeps the image's login and TCC grants.

To check a host by hand, run the same tests as the QA user:

```sh
ssh qa@qa-vm.local 'ls ~/.ssh; ls ~/.config/gh; git config --global credential.helper; echo "agent=$SSH_AUTH_SOCK";
  ls /Users/<you>/.ssh /Users/<you>/Library/Keychains 2>&1 | head'
```

Only `authorized_keys` (and `known_hosts`) should show, the next three should be empty, and the
last command should fail with `Permission denied` or `No such file or directory`.

##### The signed release pair

The `qa_build` app (`make -C macos qa-app`) embeds no update key and is signed ad hoc, so it refuses
every update (`UpdateInstaller.checkSigner`), and QA could never see what the app shows once an
update installed, or once a failed one was rolled back. For those steps QA builds the signed
release pair of the [shared test helpers](../test/support/README.md#the-release-pair): release N of
the app and its update N+1, signed with one code-signing identity. That the install works is the
`macos-ci` check's to prove, in its step
Test update, restart and rollback (QA does not re-walk the install);
QA only judges by sight what the app shows afterwards.

- `qa_build_release_pair` runs, on the QA VM, the
  checkout's `scripts/qa/install-test-signing-identity.sh --use`, which unlocks the QA host's test
  signing identity and names it, then `make -C macos release-pair` with
  `SYMPHONY_E2E_SIGNING_IDENTITY` and `SYMPHONY_E2E_KEYCHAIN` set to it and `RELEASE_PAIR_OUT` set
  to the pass's run directory. N+1 is signed with a throwaway minisign key the build makes. The
  pair builds in a clone of a `git bundle` of the worktree's `HEAD` and tags
  (`pair-src/` in the run directory), because its release notes and manifest read git history,
  which `git archive` leaves out. It takes several minutes; after 30 it fails with
  `qa_release_pair_timeout`.
- `qa_launch_app` with `release_pair: true` copies N afresh for each launch (`pair-launches/<n>/`)
  and starts the shared update feed (`test/support/stubs/update_feed.py`, copied from the checkout
  at build time) beside it, on a free loopback port of the same machine, serving the pair's `feed/`.
  The app gets `SYMPHONY_BAR_UPDATE_URL` pointing at it, so N finds, verifies and installs N+1 into
  its own copy, and `SYMPHONY_UPDATE_OPEN` pointing at Symphony's relaunch stand-in in the run
  directory's `bin/`.
- After the install (or a rollback) the app's update helper runs that stand-in instead of starting
  the app: it leaves the bundle's path under the app's QA root, and `qa_relaunched_app` starts the
  bundle as Symphony's own child, so the QA tools may drive it and it stops with the pass. An app
  the update helper started itself would run outside Symphony's process tree, which the QA helper
  app does not drive.
- `qa_update_feed` reads the feed's request log and switches its mode.
- Everything stays in the pass's run directory on the QA VM: the
  operator's installed `Symphony.app`, its settings and the real update feed are never touched.
  When the pass ends Symphony stops the feed and any process whose command line names the pass's
  directory, such as an update helper still waiting.

**One-time setup on the QA host.** A persistent test identity, installed and trusted once, rather
than a throwaway one trusted for each pass: a pass that died would leave its trust setting behind.

On a `worker_host` whose QA user has passwordless `sudo` (`sudo -n true` succeeds there, as for
the tart VM's `admin`), QA installs it itself: when `--use` finds no identity, or one that is not
trusted, `qa_build_release_pair` runs the installer below on the QA host, with `sudo -n` for the
trust step, then `--use` again, and builds the pair in the same call. It runs Symphony's own copy
of the script, built into the running Symphony, never the PR checkout's, which the PR under test
may change. Symphony logs the install with the issue's context, and the tool's result says
`signing_identity_installed: true`, so the QA report shows it. The next pass finds the identity
and installs nothing.

On a `worker_host` whose `sudo` asks for a password, run it by
hand as the QA user on the QA host (the clean image, for a VM you reset), from a checkout of this
repository:

```sh
scripts/qa/install-test-signing-identity.sh          # asks for sudo once, to trust the certificate
scripts/qa/install-test-signing-identity.sh --check  # says whether it is installed and trusted; no sudo
```

It creates a self-signed code-signing identity named `Symphony QA Test Signing`, never Symphony's
release certificate, in a keychain of its own,
`~/Library/Keychains/symphony-qa-signing.keychain-db`, whose password it keeps beside it in
`symphony-qa-signing.password`. It puts that keychain on the user's keychain search list (codesign
only finds an identity there) and trusts the certificate for code signing only
(`sudo security add-trusted-cert -d -r trustRoot -p codeSign`). Running it again changes nothing
once the identity is installed and trusted, and finishes an install that stopped half way. The
pair's build also needs `minisign` and `jq` (`scripts/qa-vm/provision.sh` installs both) and the
repository's toolchain for `make release`. Without the identity, where QA cannot install it,
`qa_build_release_pair` fails with `qa_signing_identity_missing` or
`qa_signing_identity_untrusted`, and the QA agent answers `blocked` with that message.

The build unlocks the identity's keychain (`--use`) and runs `make -C macos release-pair` in one
command on the QA host: on a QA VM a keychain unlocked over one SSH connection stays locked for the
next, so codesign would fail with `errSecInternalComponent`. Before it unlocks anything, the same
command checks the build's tools; one missing (`minisign`, `jq`, …) fails the tool with
`qa_host_missing_tool`, and the pass's `blocked` carries that cause, so the self-heal lane files the
QA host's fix ticket instead of asking a person to run QA again.

QA needs `pull_requests.enabled: true` and `pull_requests.checks.enabled: true`: the `QA` run only
dispatches on a head the PR and CI watcher reads as green ([rule R27](pr-ci-decisions.md)).

#### Android app QA

The built-in `android_app` playbook tests an Android app on an emulator: the QA agent builds the
APK in its own sandbox, Symphony installs it on an emulator it runs on the host, and the agent
uses the app through the screen's UI tree, the way a user would. It is off until a repository
names the build, the APK and the app's IDs, and `symphony.yml` names the emulator:

```md
---
# the app repository's WORKFLOW.md
auto_review:
  playbooks:
    android_app:
      build: ANDROID_HOME="$HOME/Library/Android/sdk" ./gradlew :app:assembleDebug
      apk_path: app/build/outputs/apk/debug/app-debug.apk   # relative to the repo root
      application_ids: ["com.example.app"]
      # paths: ["app/src/main/**"]   # optional, default below
---
```

A repository that ships more than one app, say the product and a design-system catalog, lists
every APK in `apk_paths` and every app in `application_ids`, and builds them all in one `build`:

```yaml
auto_review:
  playbooks:
    android_app:
      build: ANDROID_HOME="$HOME/Library/Android/sdk" ./gradlew --no-daemon :app:assembleDebug :app-catalog:assembleDebug
      apk_paths:
        - app/build/outputs/apk/debug/app-debug.apk
        - app-catalog/build/outputs/apk/debug/app-catalog-debug.apk
      application_ids: ["com.example.app", "com.example.app.catalog"]
```

`apk_path` is a one-item `apk_paths`; a playbook may set both, and `apk_path` comes first.

```yaml
# symphony.yml
auto_review:
  android:
    avd: Pixel_3a_API_34_extension_level_7_arm64-v8a   # the name `emulator -list-avds` prints
```

The playbook is on only when `build`, `apk_path` or a non-empty `apk_paths`, a non-empty `application_ids` and
`auto_review.android.avd` are all set (the [Android settings](#android-settings) hold the rest of
the host side). It then triggers on `**/*.kt`, `**/*.java`, `**/AndroidManifest.xml`,
`**/src/main/res/**`, `**/*.gradle.kts` and `**/*.gradle`, and a `qa:android_app` label forces
it. A change only under `**/src/test/**` or `**/src/androidTest/**` counts as tests and is
skipped. The QA prompt gives the agent the build command, every APK path and the application IDs.

`build` runs in the QA agent's sandbox with the agent's scrubbed environment, so name what it
needs in the command itself: `ANDROID_HOME` (or `ANDROID_SDK_ROOT`) and, when the JDK is not the
one `/usr/libexec/java_home` finds, `JAVA_HOME`. Add `~/.gradle` to
`permissions.filesystem.allow_write_paths` so the build can use Gradle's caches (see
[`execution`](#execution)); Maven Central, Google's Maven and the Gradle plugin portal are
in the built-in network allowlist. A fresh QA worktree has no `local.properties`.

The agent follows the ticket's `## User walkthrough` and acceptance criteria. It lets each screen
settle (a few seconds after every navigation) before it reads `qa_android_ui_tree`, and judges
the tree: the controls and text the ticket describes are there, their bounds have a real size,
nothing is clipped under the status bar, the navigation bar or the keyboard, and the app is still
in the foreground. It checks back, the keyboard action, rotation and dark mode where the walkthrough
touches them, takes a screenshot per judged step and after each action that changes the UI, and
attaches them to the issue. A missing or broken component, or a crash (`qa_app_exited`), fails the
step, with the tree excerpt and the screenshot.

A pass that runs the playbook takes the emulator when it starts and gets these tools. Symphony
runs them on the host and checks every argument. No `qa_android_*` tool runs the build, Gradle or
any other repository command on the host; they only call Symphony's adb.

| Tool | Does | Refuses |
| --- | --- | --- |
| `qa_android_install` | copies every APK in `apk_paths`, or only the one its optional `apk` argument names, into a private directory, uninstalls every `application_ids` app (which wipes its data) and every package installed since the pass's first install, runs `adb install -r` from each copy in turn and reports the application IDs each APK installed. Each install starts from no configured app, so a walkthrough that uses two apps installs both at once | an `apk` that is not one of the APK paths; a worktree with changes to tracked files outside `qa-evidence/`; an APK path that resolves (symlinks included) outside the worktree, is a symlink, is not a file or is over 512 MB, checked for every APK before the device changes; an APK that installs or replaces a package not in `application_ids`, which is uninstalled again, as is anything a failed install left behind |
| `qa_android_launch` | starts the app's launcher activity and waits until it is in the foreground; reports recent logcat when the app exits | an application ID not in `application_ids`, or not installed by `qa_android_install` in this pass |
| `qa_android_stop` | force-stops the app | an application ID not in `application_ids` |
| `qa_android_screenshot` | saves the screen to a new file `qa-evidence/<name>.png`, at most 50 per pass | a name that already exists (file or symlink) |
| `qa_android_ui_tree` | reads the screen with `uiautomator dump` through `adb exec-out` as a flat list of nodes: a path such as `0.2.1`, class, text, content-desc, resource-id, bounds and the clickable, focused, enabled, checked and scrollable flags; filters by `text`, `resource_id` and `class`; caps the depth (`max_depth`, default 30), the nodes (`max_nodes`, default 300) and the JSON (100 KB) and says when nodes were left out; reports the foreground package and warns when it is not one of `application_ids` | |
| `qa_android_tap` | taps the centre of a node `path` from the last tree, or a point `x`, `y` | a point off the display, a path not in the last tree's result |
| `qa_android_type` | types `text` (up to 500 characters) into the focused field; a newline presses Enter. Each part is single-quoted for the device's shell, so no character can run a command | anything but printable ASCII and newlines |
| `qa_android_key` | presses `back`, `enter`, `ime_action`, `tab`, `del`, `dpad_up`, `dpad_down`, `dpad_left`, `dpad_right` or `escape` | any other key |
| `qa_android_rotate` | turns off auto-rotate and locks `portrait` or `landscape` (`cmd window user-rotation lock`, or the `user_rotation` setting on Android 9 and older), then waits up to 5 s for the display to turn; fails with `qa_android_rotate_failed` when it does not, for example when the app locks its orientation | any other orientation |
| `qa_android_dark_mode` | turns the night theme `on` or `off` (`cmd uimode night`) | |
| `qa_android_font_scale` | sets the font scale to 0.85, 1.0, 1.15, 1.3, 1.5, 1.8 or 2.0 | any other scale |
| `qa_android_put_file` | puts a fixture file the agent wrote (a CSV to import, a malformed file) into the emulator's shared Downloads: copies the checked bytes into the private directory, runs `adb push` to `/sdcard/Download/<name>` and a media scan, so the system file picker lists it under Downloads. `dest` is `Download/<name>`, by default the file's own name. `qa_android_install` wipes app data, not Downloads, so the file survives a reinstall | a file that resolves outside the worktree and the pass's `$TMPDIR`, a symlink, a directory or other non-regular file, a file with other hard links, a file over 1 MB, a file replaced while it is read; a `dest` outside `Download/`, in a subfolder, or with a name other than letters, digits, `.`, `_` and `-` |

`qa_android_ui_tree` through `qa_android_font_scale` work only once `qa_android_install` installed
one of the `application_ids` in this pass.

When the pass ends, or crashes, Symphony resets what the pass changed (portrait with auto-rotate
off, dark mode off, font scale 1.0) and removes the files it put in Downloads, so the next pass
starts clean on the same emulator, then
uninstalls the `application_ids` apps and every package installed in the pass, gives the emulator back and removes the private directory. Only QA
agents see these tools; executor and reviewer sessions cannot list or call them.

When the emulator cannot start, every tool fails with `qa_android_unavailable`. The agent marks the
app steps `blocked`, still runs the steps of the other playbooks offered (`cli`, `web`) and reports
each as `pass` or `fail`, then answers `blocked` with the tool's message as the reason.

Every QA prompt tells the agent never to start an emulator, a simulator or a device tool itself
(`emulator`, `qemu-*`, `xcrun simctl boot`, `adb start-server`): its sandbox cannot run them, and
each attempt leaves crash reports on the host. In a pass without the `android_app` playbook, the
`qa_android_*` tools fail with `qa_android_driver_unavailable`, and the agent marks each step that
needs an Android device `blocked` with "no Android QA playbook configured for this repo".

##### The emulator

Symphony runs the emulator on the host, because the QA agent's sandbox cannot (it needs the
hypervisor, Mach ports, adb sockets and a lot of memory). The agent sandbox does not change.

- At most one emulator runs. A QA pass that needs it while another holds it waits its turn, and
  gives up with a clear error after 30 minutes.
- It boots `avd` with `-no-window -no-audio -no-boot-anim -read-only -no-snapshot-save`, so QA
  never changes the AVD, and waits up to `boot_timeout_ms` for it to finish booting. An unset
  `avd`, a missing `emulator/emulator` or `platform-tools/adb` under `sdk_root`, an AVD the
  emulator does not list and a boot timeout each fail with their own message.
- Symphony starts its own adb server on port `15037` and the emulator on console port `5600`
  (serial `emulator-5600`), and sends every adb call there. Your own adb server (port `5037`),
  emulators and phones are left alone, and your adb server does not see Symphony's emulator: it
  only scans console ports 5554 to 5584.
- It stops `idle_timeout_ms` after the last QA pass gives it back (or exits), and when Symphony
  stops. An emulator that crashes is booted again by the next QA pass.
- The emulator's and adb server's process ids are recorded in
  `<state root>/qa-android/emulator-processes.json`. If Symphony crashes, its next start stops
  those processes, only when they still run with the same start time.

##### One-time Android host setup

1. Install the emulator and platform tools, with a system image. From Android Studio, use
   **Settings → Languages & Frameworks → Android SDK → SDK Tools** and tick **Android Emulator**
   and **Android SDK Platform-Tools**. Without Android Studio, use the command-line tools:

   ```bash
   sdkmanager "emulator" "platform-tools" "system-images;android-34;google_apis;arm64-v8a"
   ```

   Symphony looks for `emulator/emulator` and `platform-tools/adb` under `sdk_root` (default
   `$ANDROID_HOME`, then `$ANDROID_SDK_ROOT`, then `~/Library/Android/sdk`).
2. Create or choose an AVD. List the ones you have with
   `~/Library/Android/sdk/emulator/emulator -list-avds` and put the exact name it prints in
   `auto_review.android.avd`. Prefer a small phone image with Google APIs but no Play Store. On the
   maintainer's Mac that is `Pixel_3a_API_34_extension_level_7_arm64-v8a` (API 34, 1.5 GB of guest
   RAM, 4.3 GB on disk), not `Pixel_9` (API 36.1 with the Play Store, 2 GB of guest RAM, 9.9 GB on
   disk). To create one:

   ```bash
   avdmanager create avd -n Pixel_3a_API_34 -d pixel_3a \
     -k "system-images;android-34;google_apis;arm64-v8a"
   ```

3. Cold-boot it once by hand to check that it works, then close it:

   ```bash
   ~/Library/Android/sdk/emulator/emulator -avd Pixel_3a_API_34_extension_level_7_arm64-v8a -no-snapshot-load
   ```

   It should reach the home screen within a few minutes. When it does not boot by hand, Symphony
   cannot boot it either; when it boots slowly, raise `boot_timeout_ms`. Close it before the first
   QA pass.
4. Plan the memory. While it runs, the emulator takes its guest RAM plus about 1 GB for itself
   (2.5 to 3 GB for the Pixel 3a AVD above), on top of the QA agent and the Gradle build. It stops
   `idle_timeout_ms` after the last pass; lower that on a Mac with little memory to spare.

> [!WARNING]
> Keep the emulator out of the agent sandbox. Do not add the Android SDK, `~/.android` (it holds
> the AVDs and the key adb uses) or Symphony's state root to
> `permissions.filesystem.allow_write_paths`, and do not give agents Mach-port or hypervisor
> allowances to run an emulator themselves. Symphony runs the emulator and adb outside the sandbox
> and checks every tool call; an agent that could write those paths could change the emulator or
> the tools Symphony runs.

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
`/api/v1/issues/<issue_identifier>/transcript` for the default repository).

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
started while a sibling works through its epic's slot swaps with it, and the sibling comes next. The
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
reset. The record's phase is written first, then Linear, and a move Linear refuses stands on the
record for the reconciler to project. A phase that dispatches starts a cycle at once; a move into
Backlog or a closed state stops a running turn as Stop does, without the stop's pause. A pause from a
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
the first tick after the process is gone. Symphony never signals these processes. Set
`stray_process_cpu_minutes: null` to turn the check off. `enabled: false` only stops the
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
    runs: symphony_host         # optional, default symphony_host: when the server runs (below)
```

`dev_server` is the one description of the project's own server, and `runs` says when it runs
(TP-1663):

| `runs` | The server runs |
| --- | --- |
| `symphony_host` (default) | on the Symphony host, for agent runs (before the first turn) and the `web` playbook's QA passes, while `enabled` is true |
| `every_qa_pass` | on the QA host (the QA VM, `auto_review.worker_host`), beside the app, for every `macos_app` QA pass. It needs only `dev_server.start_cmd`, not `enabled` |
| `live_qa_pass` | on the QA host, beside the app, only for a `macos_app` QA pass the ticket's plan marks live (see [Two environments](#two-environments-fixtures-and-a-live-server)). The server gets a fresh control token per pass as `SYMPHONY_QA_CONTROL_TOKEN`, and the app gets `SYMPHONY_BAR_CONTROL_URL` and `SYMPHONY_BAR_CONTROL_TOKEN` |

With `every_qa_pass` or `live_qa_pass` the server never starts on the Symphony host, even with
`enabled: true`. On the QA host it listens on `auto_review.playbooks.macos_app.dev_server_port`
(default `8090`). These replace the `macos_app` playbook's `dev_server: true` and its `live` block,
which a file that still has them is [migrated](#renamed-keys-are-migrated) from.

`WORKFLOW.md` can override `verification.dev_server` per repo while inheriting the operator-owned
port range.

With `runs: symphony_host`, `enabled: true` starts `dev_server` on the Symphony host before the
first turn of every agent run (implementation, review and fix runs alike) on a port from
`port_allocation.range`, and turns on the QA `web` playbook, whose server runs on this host too.
With `enabled: false` no agent run starts a dev server or takes a port. A `macos_app` QA pass
reads only `dev_server`, whatever `enabled` says: with `every_qa_pass` or `live_qa_pass` its server
runs on the QA VM, never on this host (see [macOS app QA](#macos-app-qa)).

`dev_server` set with `enabled: false`, or with `runs: every_qa_pass` or `live_qa_pass`, is a
decision Symphony reads: the server must not start on
this host. QA's self-heal lane then never files the fix ticket that would turn `enabled` on for a
pass that has no server; a QA step that needed the server on such a pass is `unprovable` there, with
that reason, and the pass is decided by its other steps (see [QA passes](#qa-passes)). A `macos_app`
pass whose `runs` rule starts the server runs it on the QA host and is judged as before.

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

GitHub integration defaults.

```yaml
github:
  enterprise_hosts: []
  failed_run_log_max_bytes: 65536
  # When the agent opens a PR without specifying a draft state, open it as a
  # draft. A human reviewer marks it ready. Set to false to open PRs ready for
  # review by default. An explicit draft argument from the agent always wins.
  open_pull_requests_as_draft: true
  # GitHub webhooks through a relay; they feed the PR and CI watcher, whose poll stays on.
  webhooks:
    enabled: false
    relay: smee # smee | cloudflare_tunnel | tailscale_funnel | gh_webhook_forward
    secret: $SYMPHONY_GITHUB_WEBHOOK_SECRET # unset: read <state-root>/github_webhook_secret
    events: [check_suite, check_run, workflow_run, pull_request, push, release]
    fallback_poll_interval_ms: 300000 # the safety-net poll while deliveries are healthy
    silence_alert_minutes: 10 # warn after this long without a delivery
```

`webhooks` lets GitHub tell Symphony at once that a pull request's checks finished, its head moved,
it closed, or its base branch moved, so a red head or a conflict reaches its CI Fix run within
seconds instead of up to one `pull_requests.poll_interval_ms`. Symphony listens on `127.0.0.1`, so
the deliveries come through a relay to `POST /api/v1/github/webhook` on the dashboard port. Each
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

Polling stays on and catches up on anything the relay drops while the Mac sleeps or Symphony
restarts. While deliveries are healthy (one arrived, and no read since found a change none
reported) the watcher's timed poll is only a safety net, every `fallback_poll_interval_ms`; a read
that finds a change no delivery reported marks them unhealthy, and the watcher polls every
`pull_requests.poll_interval_ms` again until the next delivery. Each repository's health (last
delivery, signature failures in the last 24 hours, deliveries missed) is kept across restarts. A
repository with no delivery for `silence_alert_minutes` is reported as silent. The dashboard's
GitHub webhooks card shows whether webhooks are on, when the last delivery arrived, and how many CI
results came through the relay and how many by polling. Both intervals are in the app's Settings
window, under **GitHub updates**. See [github-webhooks.md](github-webhooks.md) for relay setup on
macOS.

Symphony can set webhooks up itself (`GET /api/v1/setup` → `github_updates`, and
`POST /api/v1/setup/github_updates/<action>`): turning them on writes `enabled` and `relay`, the
secret step writes `secret: $SYMPHONY_GITHUB_WEBHOOK_SECRET` (never the value), and the port step
pins `dashboard.port`; turning them off writes `enabled: false`. With `relay: gh_webhook_forward`
Symphony runs one `gh webhook forward` per connected repository and restarts it when it drops; the
other relays need their public URL, and Symphony adds a hook to each repository with
`gh api repos/:repo/hooks`.
The app's Setup page drives it from its **GitHub updates** card: **Turn On Instant Updates…** and
**Turn Off…** (`enabled`), **Change Relay…** (`relay`), **Re-create Secret…** (`secret`), and the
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
  that could not be set or cleared; the run reads the record again just before the write, writes its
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
prompt carries the newest instructions, Code Review's reviewer included. A QA pass reads only the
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
  junctions: [grooming, after_coding, after_qa_fail, after_qa_blocked, after_rework, before_merge, message, sub_ticket_ended, final_check, child_message]
  timeout_ms: 180000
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
  rework run handed off, before Code Review or QA again) and `before_merge` (QA passed or was
  skipped, before Merging). `after_coding`, `after_qa_fail` and `after_rework` run in the next
  run's own task before its agent starts, and that run's start is recorded once the turn is done, so
  the turn sits between the two runs on the timeline; `after_qa_blocked` runs inside the QA run, once
  its verdict is recorded and its report published; `before_merge` runs as the QA or Code Review run
  that carried the ticket into Merging ends, on its own, and inside a QA run that passed when the
  merge gate holds it on open checks of the plan, before any move to Rework: its answer may prove a
  check from the pass's own record (`prove`), and what it says is missing becomes the reason of the
  move to Rework, whose rework run then meets no second turn. Whenever the Conductor is on, a turn
  also runs before the idle park asks the person (`before_park`, not a configured junction): one
  that moves the ticket on keeps it from being paused, and the park asks only when the turn did
  not route it. `sub_ticket_ended` (a sub-ticket of a
  groomed ticket reached Done or Canceled while others are open) and `final_check` (the last one
  ended) run on the parent, on a poll, outside any dispatch (**The tree**, below). `message` (a
  person sent a message on a groomed ticket) runs as the message is written, outside any dispatch:
  the Conductor replies to it, and no run is given the message; `child_message` then shows a
  sub-ticket's message to its parent's Conductor (`docs/control-api.md`, **Messages**). A person's
  answer in their own words (no option picked) to the question a ticket is held on (a dispatch
  loop's, a park's, a spent budget's, a block report's) is such a message, naming
  the question: the ticket waits on the turn, which moves it, runs it again (`resume`), asks its own
  question, or replies and has the question asked again. With
  `message` off, a groomed ticket's messages are read by its next run, as before plans, and an
  own-words answer to a held question keeps the ticket held. The Conductor has the same powers at
  every junction: its answer's `move`, `route`, `hold`, `waive`, `prove`, `plan`, sub-ticket
  operations, `steer`, `stop` and question are read at each one, and what the ticket's state does
  not allow (a `steer` with no run working, a `rerun` with no QA pass waiting, a proof that rests on
  no QA event) is left out, said on the ticket in a status note and in the turn's update, and read
  by the next turn (`earlier_tries`). Its `instructions` are optional: null when the next run needs
  none. A `symphony.yml` that lists its junctions gets `after_qa_blocked`, `grooming` and the other
  new ones only when it adds them: a file that names no `junctions` runs every one.
- `timeout_ms` (default `180000`): how long one turn may take. A turn that runs over, fails, answers
  outside its schema or whose provider is held with no free fallback is logged, records nothing for
  the person, and the next run starts as if the Conductor were off.
- `grooming_timeout_ms` (default `600000`): how long the Grooming turn may take. It is longer than
  `timeout_ms` because that turn may read the code.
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
run is recorded on the ticket (`run.started`, `run.ended` with its model and tokens, `counted: false`
so the dispatch-loop guard ignores it), and its tokens count toward the ticket under the phase it ran
in. A dispatch pause stops it as it stops any run. Read on each dispatch, so a change applies without
a restart. The prompt lives in `priv/conductor/prompt.md` (Grooming's in
`priv/conductor/grooming_prompt.md`).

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
  with one status note that says so. An ask the store refuses stops the turn: the try failed.
- The turn differs from the others. It runs in the ticket's workspace, which Symphony creates as the
  run would and the run then reuses, with read-only tools: it can read and search the code and
  cannot change it. It is not held to one model turn, and it may take `grooming_timeout_ms`. When
  the workspace cannot be made, or the run is on another host (`worker.ssh_hosts`), it runs in an
  empty folder and plans from the facts alone. Its prompt is `priv/conductor/grooming_prompt.md`.
- Its facts (`GET /api/v1/tickets/<identifier>/facts?junction=grooming`) are every ask, the
  ticket's title, identifier, repo and labels, the person's decisions, notes and answers, the layer
  names a plan may use (`screen`, `gallery`, `api`, `logic`, `config`, `tests`, `tooling`, `docs`),
  the reason of each earlier try that wrote no plan, and, for a sub-ticket, the parent's current
  plan and tagged notes and the tagged notes of its sibling tickets.
- Its answer holds a `plan`: `shape` (`single` or `split`), `layers` (any of the names, or none:
  Symphony drops a name it does not know, so layers never refuse a plan), `summary`, `text`, `checks`,
  `size` (`tokens`, `runs`) and, for a split, `sub_tickets`. A plan holds at most 30 checks and 12
  sub-tickets: one with more is an answer Symphony refuses. Symphony names the checks `c1`, `c2`
  and so on (a later version's new check gets an id no version used), cuts a text that is too
  long, and records the plan as `plan.written` (version 1, `by: grooming`) with the turn's update as a `conductor.update` (`junction: grooming`). The run
  then starts, in the same task.
- A `split` of a ticket that already has sub-tickets names every one that has not ended by its
  `identifier` (Symphony keeps it instead of creating a second one); a split that leaves one out
  is refused, a try that failed, and the reason names the ones left out.
- A `split` is carried out once the plan is recorded, and the run does not start (**The tree**,
  below). Where the waiting state is off (`issues.states.waiting_on_sub_issues`), the plan is
  recorded as a `single` one, with a warning in the log, and the run starts.
- A ticket labelled `plan` or `breakdown` is groomed like any other. Once its
  plan is written Symphony takes the label off, in the tracker and on the ticket's record, says so
  in a status note, and the next dispatch starts its first coding run.
- A question (`ask_person`) holds the ticket as any other question does, and no plan is written;
  once it is answered, the ticket is groomed again with the answer in its facts. Its options take
  the actions `continue` and `cancel`.
- A try that wrote neither a plan nor a question is counted, in a status note that says why: the
  turn ran past its time limit, failed, answered outside the schema, wrote a plan Symphony refuses
  (two checks with one id, a QA check with no action), or no provider of `runs.conductor` could
  take a run (a paused provider, a usage limit). After the first such try the run does not start
  and the ticket is groomed again at its next dispatch, which Symphony starts at once, with the note's
  reason in its facts (`earlier_tries`) so the turn does not repeat it. After the second the
  run starts without a plan, as it did before plans, and the note says so. A ticket never waits on
  Grooming.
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
  description and its first `ask.recorded` (`source: parent`), so its own Grooming plans from it.
  Every sub-ticket is created in Symphony's record first, in `Todo`, with a Symphony identifier, its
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
- **One form on every turn.** Every Conductor turn on a ticket with sub-tickets (a person's
  message, a message on a sub-ticket, a sub-ticket ending, the final check, a watch turn, any other
  junction such a ticket reaches; Grooming aside) is told the same form, in the same words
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
  wanted. An operation left out of the answer (it misses a field or its reason) or one that can't be
  carried out is said on the ticket in a status note, named in the turn's reply, and read by the next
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
  read 2 times in a row (each counted in a status note).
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
  `follow_up`, `repo`, `url`, `reason`, `existing`), a `ticket.filed_from` on the new one, and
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
The Conductor looks at a running run when one of its steps ended `failed`, the same step failed
twice, a step of a stepped QA pass answered `plan_mismatch` or `blocked`, or the run passed
`run_minutes` or `run_tokens`; never more often than `min_interval_minutes` per run, and at most
`max_turns_per_run` times per run, one turn at a time. The turn reads the facts at the junction
`during_run` plus the live run (its kind and model, steps so far with results, the step it is on,
its newest lines, elapsed time and tokens, and `failed_step`, the newest step that ended `failed`
with its `step_id`, `title`, `reason` and `output`, the last 40 lines of its `step_output` artifact
cut to 3,000 characters) and may answer:

- `steer` with `when: next_turn`: the message waits on the run and opens its next agent turn (the
  next step's prompt, a stepped QA pass's included, or the next continuation turn), marked as
  guidance from the Conductor and wrapped as untrusted data;
- `steer` with `when: now`: on the Claude harness, the agent turn the run is in ends and the same
  session resumes with the message as a new turn, which counts as no turn of its own and spends no
  retry. A run in a machine step, between turns, on another harness, or in a QA or Code Review turn is
  never interrupted: the message waits for its next turn instead;
- `stop`, only with `allow_stop: true` and together with a question to the person (`ask_person`):
  the run ends through the run-stop path (the one behind `POST /api/v1/control/stop`, never the
  ticket cancel) and the ticket pauses on the question.

A ticket's coding run works on a host, so its steer goes down the host's command stream (a
`run.steer` command) to the run's runner, which opens the agent's next turn with it: on a host,
`now` waits for the next turn as well. The steer is stored as pending when it is sent, so a restart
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
its text, `when`, `trigger` and how and when it was delivered; one the run never reached is recorded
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
  artifact_max_bytes: 26214400
  prompt_brief_enabled: true
  prompt_brief_max_tokens: 50000
```

- `artifact_max_bytes` (default `26214400`, 25 MB): the largest file Symphony stores as an
  artifact; a larger one is refused.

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

  Each read costs one `gh run list` per repository, plus one `gh run view --log-failed` per
  workflow whose latest run is newly red twice in a row: a run's log is read once, as the CI poller
  reads a PR's. Finding the repository's projects costs one Linear request per repository, the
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

The list of steps a run of each kind follows: for an implementation run, writing the code, building
it, checking it, testing it, running its end-to-end suites and handing it off; for a rework run, reading the open findings first; for a CI Fix run, fixing the failed check and running it again before the push. Each kind under `phases` (a run kind:
`implementation`, `rework`, `ci_fix`, `review_feedback`, `qa`, `code_review`, `landing`,
`epic_review`; not `conductor`, which takes no step list) holds one setting, its `steps` list. A kind the file doesn't set follows
its default list; a `symphony.yml` with no `phases` key follows every default. `symphony workflow
preview` prints the list a run will follow above its prompt (`--kind` names the run kind, default
`implementation`), so a change to the list shows in the next preview. The step runner
(`SymphonyElixir.PhaseSteps`) drives a list that holds a machine step; any other list leaves the run
one agent session.

How each step ends:

- A `delegated` step is one agent turn that ends when the agent records `step.completed` for it
  with `ticket_record` (`passed`, `failed` with the step it returns to, `paused` on a question, or
  `skipped` with a reason). A turn that ends without it is retried once with a reminder; a second
  one ends the step `failed` back to itself, with a note on the ticket's history, and ends the run.
- An `orchestrated` step is one agent turn from its `prompt`. When it has an `answer`, the agent
  writes its answer as a JSON object to the file the prompt names, and Symphony checks it: an answer
  that is missing, not JSON or misses a field or a type is retried once, then the step ends
  `failed`. A good answer is a note on the ticket's history and goes into the prompts of the run's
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

The default `implementation` list (decision 2 of TP-1085):

```yaml
phases:
  implementation:
    steps:
      - id: code
        title: Write the code
        mode: delegated
      - id: build
        title: Build
        mode: machine
        command:
          - {run: cd macos && make build, when: macos_changed}
          - {run: mix compile --warnings-as-errors, when: elixir_changed}
        timeout_ms: 900000
        on_fail: code
      - id: checks
        title: Format and static checks
        mode: machine
        command: symphony:static_checks
        timeout_ms: 600000
        on_fail: code
      - id: tests
        title: Tests and coverage
        mode: machine
        command:
          - {run: mix cover.changed $SYMPHONY_CHANGED_TEST_FILES, when: elixir_source_changed}
          - {run: cd macos && swift test --filter "$SYMPHONY_CHANGED_SWIFT_TEST_FILTER", when: macos_changed}
        timeout_ms: 1800000
        on_fail: code
      - id: e2e_tests
        title: End-to-end tests
        mode: machine
        command: symphony:e2e_tests
        timeout_ms: 7200000
        on_fail: code
      - id: plan_checks
        title: The plan's checks are proved
        mode: machine
        command: symphony:checks
        timeout_ms: 60000
        on_fail: code
      - id: handoff
        title: "Hand off: push and open the pull request"
        mode: delegated
```

The default `rework` list is the same steps with `findings` before them:

```yaml
phases:
  rework:
    steps:
      - id: findings
        title: Read the open findings
        mode: machine
        command: symphony:findings
        timeout_ms: 60000
        on_fail: code
      # code, build, checks, tests, e2e_tests, plan_checks and handoff, as in the implementation list
  ci_fix:
    steps:
      - id: fix
        title: Fix the failed check
        mode: delegated
      # build, checks and tests as in the implementation list, each with on_fail: fix
      - id: failed_check
        title: The failed check
        mode: machine
        command: symphony:failed_check
        timeout_ms: 3600000
        on_fail: fix
      # e2e_tests as in the implementation list, with on_fail: fix
      - id: handoff
        title: "Hand off: push the fix"
        mode: delegated
```

A list may instead end on a machine step with the id `handoff`, whose command pushes the branch. Once
it passes, or a person answers its question with "Go on past it", with the workspace HEAD on the
ticket's PR, Symphony records the handoff for that head and moves the ticket to `Code Review` in the
same run. Nothing moves when the PR doesn't show that head, the ticket got a hold or left its phase
while the step ran, a review comment, red check or conflict is pending, or a `Rework` head hasn't moved
past the one the `Rework` started from.

`symphony:findings` is a command Symphony runs itself, not in a shell, while the run keeps its slot.
It keeps the open findings by class from the ticket's history as the step's output. When QA failed
the ticket on the same class in two QA runs (for a finding QA left `unclassified`, on the same step
at the same viewport), the last of those findings is still open and no answer to this question came
since, the step ends `paused` on a Question before any code is written: it lists both findings and
offers "Try another approach" or "Keep this approach". Every answer, an option or the person's own
words, goes to the `code` step, in its prompt. A later QA failure of the same class asks again.

`symphony:checks` is a command Symphony runs itself, not in a shell, while the run keeps its slot.
It guards the handoff of a ticket with a plan: it fails back to the step's `on_fail`, naming them,
while a check of the plan that a test or an attachment proves (`proof: test`, `proof: attached`) is
open, and passes at once when none is, or when the ticket has no plan. The failure says how each
check is proved, and that a check nothing can prove this way is the Conductor's to waive: its
answer's `waive` (each a `check_id` and a `reason`) is read at every turn, a watch turn's too (a
`plan_checks` step that fails again wakes one, `step_failed_twice`), and recorded as `check.waived`. Outcomes bind: Symphony refuses the
Conductor's waiver of a check of kind `outcome`, which only the person's own pick waives, and it
refuses a plan version that removes an outcome check or changes its statement unless the person
asked for something new since the version before it (an `ask.recorded`). So that a check nobody
proves or waives never sends a ticket around for good, each refusal is noted on the ticket, and
when two coding runs in a row were refused with no new plan version and no waiver in between,
Symphony asks the person: send it back for the checks, waive them and pass the ticket on to Code
Review (the pick records each `check.waived`, then moves it), or cancel it. The
default `implementation` and `rework` lists run it as `plan_checks`, directly before `handoff`. A
`symphony.yml` that lists its own steps is not changed: add the step to it, before `handoff`:

```yaml
- {id: plan_checks, title: "The plan's checks are proved", mode: machine, command: "symphony:checks", timeout_ms: 60000, on_fail: code}
```

Whatever the step list holds, Symphony does not move such a ticket to Code Review while one of
those checks is open: the run ends with `checks_unproved` and a note on the ticket names them.

`symphony:static_checks` is the command of the default lists' `checks` step, which Symphony runs
itself: the fast (`cost: fast`) `format`, `lint` and `types` checks the repository's manifest
(`.symphony/manifest.yml`) has for the files the change touches that still exist, as the
[`run_checks` tool](#the-run_checks-tool) runs them, changing no file. Each runs from its entry's
`dir` through the step's runner, all within the step's timeout. The step fails back to its `on_fail`
with the findings as its output (per box, the checks that ran and their `check: file:line: message`
lines), and is skipped ("the repository's manifest has no fast format, lint or types check for the
changed files") when the manifest has none for them, the run has no manifest, or the workspace is on
an SSH worker, whose files Symphony cannot read. A check that checked nothing (the host lacks its
tool, it timed out or could not start, or the time ran out before it started) is listed as not run,
never as a finding: with no finding, the step ends with no result instead of failing back to the
code. An entry with only a `fix` runs it here too, and each file it rewrote is a finding. It is not `symphony:checks`, which guards the plan's checks. A
`symphony.yml` that lists its own steps is not changed: to use it, set the step's command:

```yaml
- {id: checks, title: Format and static checks, mode: machine, command: "symphony:static_checks", timeout_ms: 600000, on_fail: code}
```

`symphony:e2e_tests` is the End-to-end tests step's command, which Symphony runs itself: it runs
the end-to-end suite of each product the change touches. Which suites exist is declared in one
place, the repository manifest (`.symphony/manifest.yml`): each product may declare one suite,
`products[].e2e`, with its `tool` (`xcuitest`, `playwright`, `cypress`, `espresso`, `maestro` or
`other`), the `run` line that runs it from the product's `path`, and what it `needs` (`desktop`,
`emulator`). The step runs the whole suite of every product a changed file is under (every product
with one when the manifest itself changed); which of the suite's tests run is the tool's business,
never the step's. It is skipped, saying why, when the change touches no product with a suite. A
suite that needs the desktop (Symphony.app's, XCUITest, `xcodebuild test -project
UITests/SymphonyWindowTests.xcodeproj -scheme SymphonyWindowTests
-only-testing:SymphonyWindowTests/HomeDragTests` from `macos/`) runs only as a desktop job of a
remote run on a macOS host: the host agent runs its `xcodebuild test` as the desktop user
`symphony-desktop`, one at a time under the host's desktop lock
([infrastructure](design/infrastructure.md)); a run on no such host cannot run it, and the step says
so. Any other suite runs in the run's workspace. Every suite's output is the step's output. A
failing suite sends the run back to `code` with what each failing suite printed, and the step's
result on the ticket names each failed suite in its reason and keeps that list. The step never
passes by default: when it could not run (no macOS host's desktop, the host refused the job, a suite
that could not start), it pauses on a Question in the Inbox naming its cause, so the run stops
before Hand off and nothing is pushed; the answer runs it again, or sends the person's words to
`code`, and starts the run by itself: no separate Unblock is needed, whatever option the person
picks. A v5 manifest's window tests (`macos/Tests/window-tests.json`) are read once, when the
manifest is upgraded to v6 in memory: the tests that are on become one suite on the first macOS
frontend product.

`symphony:failed_check` is the CI Fix run's failed-check step, which Symphony runs itself (TP-1555):
it runs again, on the run's new commit, what failed on GitHub, so no run pushes a CI fix it has not
seen pass. What failed comes from each red check's own result, as the CI log tool reads it (its
failed steps, annotations and log), for the checks the PR watcher found red on the head the run was
sent for, never from the agent's reading of them. For a red test job it runs the test files the
failure annotations name (else its log), those still in the workspace, in one `mix test`; for a red
coverage report, `mix cover.changed --file <lib file>` for each module it names below 100%; for any
other red job, each failed step it knows how to run outside GitHub (the format, lint, build and
audit jobs' steps, and the Mac checks' build, tests, gallery and script tests); a failed step that drives an app's window it
does not run, and asks. A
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
the run back to `fix`, and one the step has no way to run still asks. Any other check the step has no way
to run, or can't read, stops the run on a Question before the push: the person lets CI prove it ("Go
on past it"), runs it again, or sends their words to `fix`. A CI Fix run sent for a merge conflict, with
no failed check, skips the step. A CI Fix run with neither a failed check nor a merge conflict (a
failure record lost, or a ticket moved into CI Fix by hand) stops on the same Question: the step
never passes without running what failed.

Agents run none of the commands in these lists: the prompts name no check command, and a run with no
step list leaves them to CI, apart from the test it is fixing and the push check.

Every kind but `implementation`, `rework` and `ci_fix` has no default list: its run is one agent session. A kind set to `steps: []`
follows no list either.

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
  test file changed"): the default list compiles a lock-only change and runs no
  `mix cover.changed` for it, nor for a change to docs or workflow files only. The tests step is
  one pass: `mix cover.changed` runs the changed test files, the tests of the changed `lib/` files
  and the tests that name a changed module once, in several processes at once, and that one run
  both proves they pass and gives the changed modules' coverage (`docs/development.md`). A
  repository whose change needs every Elixir test puts `mix cover.changed --all $SYMPHONY_CHANGED_TEST_FILES`
  in that step in place of a later step that runs the suite: one pass runs every test file and
  checks the changed modules' coverage, and no test runs twice. A
  dependency update is proved by CI's full suite; no step of the default list runs the whole suite. The step runner gives a machine step `SYMPHONY_CHANGED_ELIXIR_FILES`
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
last bytes the next turn is given and the output the step keeps (its last 512 KB, from the failed
command's own line) name what failed, even when the framework printed the failure early and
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
Symphony's prompt for its id, `priv/qa_steps/<kind>/<id>.md`, when there is one.

Each step is recorded on the ticket's history under the QA run's `run_id`, so the Director's
timeline shows the pass live. A step's answer rides on its own `step.completed` as structured fields
(`result`, `results`, `plan`, `recheck`, `verdict_summary`; a step whose answer Symphony could not take ends
`failed` with its `reason`), never as a `note`. A step answers `pass` only when every check in its
brief was seen and judged; a part that could not be reached, seen or judged makes it `blocked`.
Machine steps run without a
model, through the QA driver the pass holds:

- `symphony:qa_pre_checks`: the steps a recorded test proves, proved as recorded (nothing is read from CI);
- `symphony:qa_build`: the app Symphony built for the commit (`qa_build`); a failed build fails
  the step;
- `symphony:qa_launch`: `qa_launch_app` on the default fixtures, in the QA target's appearance, and
  `qa_resize_window` to its window size, then `qa_check_app`; an app that is
  not healthy fails the step, and the agent steps between it and the quit are skipped. It always
  runs: a pass with nothing on screen to judge rests on the app building, starting and checking
  healthy. When the plan answered `needs_app: false` and no walkthrough step is walked, the agent
  steps between the launch and the quit (the design check) are skipped, saying the
  plan found nothing on screen to judge, and the review's `pass` is a `pass` with `scope: none`,
  accepted on the app check like any such pass. It is the pass's health check: every agent step
  that drives the app (a walk, a recheck, the design check) gets a launch of its own, below;
- `symphony:qa_gallery`: the Component Gallery pictures the change changed. The gallery of the
  change's app and the gallery of its base's app (the merge-base of the head with the base branch,
  built and stored by Symphony as any head is) each draw every entry in one run
  (`SymphonyGallery --shot-all`), at the QA target's appearance and, for a screen, its window's
  width, and the pictures are paired by file name and compared by their decoded pixels: a picture
  that differs, or that only the change has, is judged; one only the base has is listed as removed
  and not judged. The pictures to judge are copied into `qa-evidence/`, put on the ticket's history
  as one `evidence` event, and named in the design check's prompt, which calls `qa_gallery` for
  none of them. A step that could not draw or compare (no build of the base, a base gallery from
  before `--shot-all`, a gallery that failed) fails with its reason and never hands the design check
  every entry. It is skipped when the plan found nothing on screen to judge. When no picture changed
  and the plan names none of the app's screens (`screens`), the design check is skipped, saying so,
  and no session starts for it;
- `symphony:qa_quit`: `qa_quit_app` for every app the pass launched;
- `symphony:qa_attach`: the evidence files the steps named and wrote under `qa-evidence/`, and any
  named but missing. The pass keeps them with its other files when it ends, as before.

Before each agent step that drives the app, Symphony quits every app the pass launched and launches
one for that session alone. A walk step whose plan check has a `setting` (a group: its first
step's) is launched in it: `environment: live`, or `environment: fixture` with the fixture as
`api_fixtures`, its `appearance`, and its `page`, where the walk starts, then `qa_resize_window` to
its window size. The `page` is data the plan's check holds, never words: `{"view": "tickets"}` opens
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
one that misses it is asked once more, then fails on to its `on_fail`, else to the next step, so the
review sees it. Four steps are read by id: `design_check` is given the Gallery step's pictures and
skipped as above; `plan` must brief every walkthrough step the pass walks
(a `walk` entry whose `step` is its number), or it is refused and asked again; `review` records the
verdict with `qa_verdict` in today's contract (or writes it to its answer file), or asks for a
recheck, `{"recheck": [brief, ...]}`, at most three sessions of at most twelve briefs: each brief
runs as a fresh turn of the list's `repeat: walkthrough` step, or one fresh turn for the briefs that
share a `group`, between the launch and the quit and attach steps run again, then the review runs
again; a brief whose `step` Symphony marked `unprovable` is refused and asked again, so a marked
step gets no recheck session either. Past two rounds the pass is `inconclusive`. A walk-style answer's `status` is `pass`,
`fail`, `blocked`, `unprovable` or `plan_mismatch`: `unprovable` is a step that needs a QA tool, a
fixture page or the live server the pass does not have, with what it needed; `blocked` is a step
that could not be judged for any other reason (a harness fault, an empty state).

Symphony checks the plan before any session walks a step, from data, never from a step's words. Before the
`plan` session, a walked step whose plan check's setting is the live server, on a pass that does not
run it, or a fixture directory the worktree does not hold, is marked `unprovable` with what it
needed; the plan is told so and briefs it no more. Each of the plan's briefs may name, in `needs`,
what its step needs that a pass may lack, in fixed shapes: `{"kind": "tool", "name": "qa_drag"}`,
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

The plan groups the walk. A walk session costs minutes before it checks anything (reading its
brief, finding the window, reaching the screen), so the plan gives the same `group` to the briefs
that sit on the same screen or need the same app state (the same `where`, `launch` and window size,
and no fresh app start between them). Once Symphony takes the plan it expands the
`repeat: walkthrough` step into one walk step per group, in the order of each group's first
walkthrough step, and one per brief with no `group`, as before. A `cli` brief is never grouped with
an app brief. A grouped walk reaches the place once and judges each step in turn, and answers
`results`, one object per walkthrough step (`step`, `status`, `expected`, `actual`, `details`,
`evidence`) in place of the single step's fields. An answer that misses a step, or gives one a status
other than the four above, is asked once more; a step still without a result is then not judged
(`blocked`), never passed, and the others keep theirs. The review reads one answer per walkthrough
step, the evidence step reads each step's `evidence`, and the step's `step.completed` holds
`results` (at most 20 `{step, status, expected, actual}`), which the Director's timeline lists one
line per walkthrough step.

The mechanical rules are the pass's as before: the QA target audit, the QA host and tunnel checks,
each turn's timeout (`auto_review.timeout_ms`), `execution.limits.tokens_per_issue` (counted across
every turn of the pass), and the cleanup of the worktree and its processes. A stepped pass does not
count its turns against `auto_review.max_turns`: its list bounds them.

The default `macos_app` list, used when `stepped` is on and the file doesn't set
`phases.qa.playbooks.macos_app` (its prompts are `priv/qa_steps/macos_app/*.md`, each with only the
playbook rules its step needs; the plan alone reads the playbook's screen rules). Those prompts and
the built-in `macos_app` playbook are built when Symphony compiles: their step statuses and the QA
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

**Upgrading.** The key is new and nothing is renamed or removed: a `symphony.yml` without `phases`
loads as before and follows the default lists, so no migration is needed; a rework run follows the
step list from the build that adds its default, and `phases: {rework: {steps: []}}` keeps it one
agent session. A file that sets `phases`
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
| `github_get_pull_request` | Reads the current branch's pull request. |
| `github_get_pr_checks` | Reads its checks: names, status and conclusions. |
| `github_list_pr_comments`, `github_list_pr_review_comments`, `github_list_pr_reviews` | Read its comments and reviews. |
| `github_get_failed_run_log` | Reads the failed log of its latest failing run, clamped to `github.failed_run_log_max_bytes`. |
| `github_ci_log` | Reads a failed job's log: pass `run_id` (a run's failed jobs), `job_id` (one job) or `pr_number` (a pull request's failed checks). Each job comes with its failed steps, its annotations and the last 400 lines of its failed steps' log, each line clipped, at most 10 jobs. `failed_only` (default true) refuses a job that did not fail; `false` reads every job and step. A run or job of another repository is refused. |
| `github_fetch_origin`, `github_sync_base` | Fetch `origin`, and merge the base branch outside the sandbox. |
| `github_create_pull_request`, `github_update_pull_request_body`, `github_add_pr_comment`, `github_reply_to_review_comment` | Open the pull request and write on it. |
| `github_push_branch` | Pushes the branch (see [Push check](#push-check)). |
| `github_merge_pull_request` | Squash-merges it, only in `Merging` with every check green. |

The epic review uses `github_ci_log` to name why CI failed on the commit it reviews, and Symphony
quotes the same log (failed steps, annotations, the last 60 lines of each failed job) in the
follow-up it files for that CI. The CI Fix run gets the failed log in its prompt, as before.

### Ticket tools

Every run kind, the reviewer and QA included, gets three tools on the current ticket's own history
(its ledger of events), which take no ticket argument:

| Tool | What it does |
| --- | --- |
| `ticket_events` | Reads the ticket's events, oldest first, each with its id, seq, time, type, actor, summary, payload, head and artifacts (`{id, kind, label, url}`). `types`, `since` (ISO 8601, exclusive), `run_id`, `open_findings` (the findings QA has not confirmed fixed: open, resolved awaiting QA, reopened; each finding's `finding.recorded` carries `finding`, its `state`, resolution, the head it was resolved on, the event that reopened it and the resolution that event superseded) and `limit` (at most 200) narrow the read. |
| `ticket_record` | Records one event: `finding.resolved`, a delegated step's `step.started` and `step.completed` (its `outcome`: `passed`, `failed` with the step it `returns_to`, `paused` with the `question_id` it waits on, `skipped` with a `reason`; Symphony records machine and orchestrated steps, and refuses them from an agent), `evidence` (with an optional `proof`: the walkthrough step and its test; `measures`, each measured value as `name`, a number `value`, `unit` and an optional number `expected`; and for a QA step its `step` and its answer as `result`: `status` and optional `expected`, `actual` and `measures`), `checklist.answered`, `check.proved` (a check of the plan by its `check_id`, and how it was proved: `by` `test` with the `test`, `qa`, `design`, or `attached`; recorded once per check and head, and refused as `unknown_check`, with the ids the plan holds, for any other id) and `note` (with an optional `tag`: `discovery` or `base_fault`) in any run, `finding.recorded` in a QA run, and `brief.written` (the ticket's brief: `text` and `walkthrough`, prose with no backtick) in an implementation, rework or review-feedback run. Symphony fills the run, run kind, phase and head. `artifacts` are files under the workspace or the run's `$TMPDIR`, kept in the artifact store: a tool argument, never a payload field. Nothing is accepted and then dropped: a payload field the type lacks (`artifacts` inside the payload included) or a value out of shape is refused. The tool's description lists every type's payload shape, generated from the event catalog. A refusal (`unknown_type`, `not_allowed` with the types the run may record, `invalid_payload` naming the fields, `unknown_finding`, `already_resolved` naming the resolution, `no_head` for a resolution with no head that fixes it, `unknown_parent`, `invalid_artifact`) returns the type's schema and its one-line shape and writes nothing. |
| `ticket_plan` | Reads what a groomed ticket works from, with no argument: `ask` (every `ask.recorded`, oldest first: `text`, `source`, `from`, `at`, `event_id`), `plan` (the newest `plan.written` without its checks, with its `event_id` and `at`; `null` for a ticket with no plan), `checks` (the plan's checks, each with its `state`, `open`, `proved` or `waived`, the newest proof in `proved_by` and the waiver in `waived`; the app state a `qa` check needs is `needs`) and `notes` (the notes tagged `discovery` or `base_fault` of the ticket and of its parent, each saying which it is `on`). Each ask's `text`, the plan's `text` and each sub-ticket's `ask` are wrapped as untrusted text (`<linear_ticket_plan>`), as in the prompts. |
| `ticket_repo` | Reads the repository the ticket belongs to, from its record, with no argument: `key`, `github_repository` (`owner/repo`, `null` when it has none), `base_branch` and `workflow` (the `WORKFLOW.md` Symphony reads: `file`, `source` `ref` or `local`, and `read_from`, the remote base branch or the file's path). A ticket whose record names no configured repository is the `no_repo` refusal, logged. An implementation or rework run's prompt carries the same attributes in its runtime context. |

### The `run_tests` tool

A coding run (not the reviewer, not QA) runs test files with `run_tests`, which takes `files`, the
paths of test files relative to the workspace, and runs them on Symphony's host in the run's workspace
(a workspace on an SSH worker is refused). It returns the counts (`passed`, `failed`, `skipped`,
`excluded`), the duration, at most 20 failures (each its `test`, `location` and the lines that say why,
plus `more_failures`) and, for a runner whose tests reached no result (a build error, a timeout), its
last 40 lines: never the full output. It records the result on the ticket as `tests.ran`, with the
files that ran.

A file whose last run passed runs once per round of the run's `code` step: a round starts at the latest
`step.started` of the step `code` the run recorded, else at its `run.started`, and a file a `tests.ran`
of the run named since then is refused. A file whose last run in the round failed (it has a failure of
its own, named in the `tests.ran` `failed_files`) may run again, at most 3 more times. A file must be a file in the workspace, with no `..`.

The repository's manifest (`.symphony/manifest.yml`) names the test runners: a file must match the
`test_files` of one of its `tests` entries, else it is refused, and a file whose only runner runs on
another host (or none of whose runners has it under its `dir`) is refused as `no_test_runner`. The
files run as the manifest's `changed` tier: each runner that has some of them under its `dir` runs
its `run` once, from its `dir`, after its `before` steps, all within 10 minutes. A runner with none
of them never runs, even when its `when` matched: a whole suite runs only in the `wider` tier. A
runner the host lacks (exit status 127) or that ran out of time is an error, never a failed test. Symphony keeps only the readers of each framework's results, picked by the
entry's `tool`, and adds the arguments its reader needs (a report file) after the command:

| `tool` | Reads | Added to the command |
| --- | --- | --- |
| `exunit` | the text output | nothing |
| `gradle` | the JUnit XML of `<module>/build/test-results/<task>/` the run wrote; `{test_names}` are the test classes | nothing |
| `swift` | the xUnit report; `{test_names}` are `<Target>.<File>` | `--parallel --xunit-output <report>` |
| `go` | the JSON event stream; `{test_names}` are the files' test functions | `-json` |
| `vitest` | the JUnit report | `--reporter=junit --outputFile=<report>` |
| `jest` | the JSON report | `--json --outputFile=<report>` |
| any other | the exit status: one passed or one failed test named after the runner | nothing |

### The `run_checks` tool

A coding run (not the reviewer, not QA) formats and checks its own change with `run_checks`, which
takes no argument. It works on the files the step list gives its own steps: what the workspace
changed against the merge-base with the repository's base branch, committed or not, the files nobody
tracks yet included and the deleted ones left out. It runs on Symphony's host in the run's workspace
(a workspace on an SSH worker is refused).

The repository's manifest (`.symphony/manifest.yml`) names the checks: the tool runs the fast
(`cost: fast`) entries of its `format`, `lint` and `types` boxes whose `files` (or `when`) match a
changed file, in fix mode (an entry's `fix`, else its `check`), each from its `dir`, all within 5
minutes. `{files}` is bound to the changed files in the entry's scope, `{sources}` to those that are
no runner's test files; an entry whose command takes them never runs with none under its `dir`. Symphony keeps only the readers of each tool's output, picked by the
entry's `tool` (`biome`, `eslint`, `credo`, `mix-format`, `mix-compile`, `prettier`, `tsc`, else
plain `file:line: message` lines), and adds the arguments its reader needs (`--reporter=json`,
`-f json`, `--format oneline`, `--pretty false`) after the command.

It returns `formatted`, the files a fix rewrote (the changed files whose contents differ afterwards,
and any other file `git status --porcelain` lists only afterwards), which the run must commit, and
`checks`: one per box, with the checks that ran (`ran`) and its `result`: `ok`, `findings` with its
findings as `check: file:line: message` lines read from what the tool printed (its last 30 lines
when nothing reads), `not_run` when its checks checked nothing, or `empty` when the manifest has
nothing in that box for the files, which is never a pass. A check that did not run (the host lacks
its tool, a timeout, a command that cannot start) is listed in `not_run` with why, never as a
finding.
At most 30 findings are returned over all the checks, plus `more_findings`; never the full output. A
run with no manifest is refused (`no_manifest`).

It runs at most 3 times per round of the run's `code` step (a round as `run_tests` counts it). Each
call that ran something records a `checks.ran` on the ticket, with its `findings` and `formatted`
counts, and the fourth call of a round is refused: the step list checks again after the step ends,
with the `checks` step (`symphony:static_checks`), which runs the same checks and changes no file.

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
