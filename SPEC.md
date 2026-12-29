# Symphony Service Reference

Status: Reference v1 for the current Elixir/OTP service

Purpose: Document the behavior, configuration, and operational boundaries of the current Symphony
service.

## Normative Language

The key words `MUST`, `MUST NOT`, `REQUIRED`, `SHOULD`, `SHOULD NOT`, `RECOMMENDED`, `MAY`, and
`OPTIONAL` in this document are to be interpreted as described in RFC 2119.

`Implementation-defined` is retained from the original specification language. In this repository,
it records behavior selected by the current Symphony service rather than inviting separate runtime
implementations.

## 1. Problem Statement

Symphony is a long-running automation service that continuously reads work from an issue tracker
(Linear in this specification version), accepts explicit operator requests for existing pull
requests, creates an isolated workspace for each run, and runs a coding agent session inside the
workspace.

The service solves four operational problems:

- It turns issue execution into a repeatable service workflow instead of manual scripts.
- It isolates agent execution in per-issue workspaces so agent commands run only inside per-issue
  workspace directories.
- It keeps operator-owned runtime settings in `symphony.yml` and repo-owned agent policy/prompt in
  each repo's `WORKFLOW.md`.
- It provides enough observability to operate and debug multiple concurrent agent runs.

This reference documents Symphony's trust and safety posture explicitly. The current service targets
operator-controlled, trusted environments and relies on the configured coding agent plus host or
container controls for the final approval and sandbox boundary.

Important boundary:

- Symphony is a scheduler/runner and tracker reader.
- Ticket writes (state transitions, comments, PR links) are typically performed by the coding agent
  using tools available in the workflow/runtime environment.
- A successful run can end at a workflow-defined handoff state (for example `Code Review`), not
  necessarily `Done`.

## 2. Goals and Non-Goals

### 2.1 Goals

- Poll the issue tracker on a fixed cadence and dispatch work with bounded concurrency.
- Accept explicit PR dispatch requests without going through tracker candidate polling.
- Maintain a single authoritative orchestrator state for dispatch, retries, and reconciliation.
- Create deterministic per-issue workspaces and preserve them across runs.
- Stop active runs when issue state changes make them ineligible.
- Recover from transient failures with exponential backoff.
- Load runtime behavior from `symphony.yml` plus repo-owned `WORKFLOW.md` contracts.
- Expose operator-visible observability (at minimum structured logs).
- Support tracker/filesystem-driven restart recovery without requiring a persistent database; exact
  in-memory scheduler state is not restored.

### 2.2 Non-Goals

- Rich web UI or multi-tenant control plane.
- Prescribing a specific dashboard or terminal UI implementation.
- General-purpose workflow engine or distributed job scheduler.
- Built-in business logic for how to edit tickets, PRs, or comments. (That logic lives in the
  workflow prompt and agent tooling.)
- Mandating strong sandbox controls beyond what the coding agent and host OS provide.
- Mandating a single default approval, sandbox, or operator-confirmation posture for all
  implementations.

## 3. System Overview

### 3.1 Main Components

1. `Workflow Loader`
   - Reads operator config from `symphony.yml`.
   - Reads repo-local `WORKFLOW.md` files.
   - Parses repo workflow YAML front matter and prompt body.
   - Returns `{config, prompt_template}` for each repo workflow.

2. `Config Layer`
   - Exposes typed getters for effective runtime config values.
   - Parses and validates `symphony.yml`.
   - Merges operator config with the selected repo workflow front matter for repo-scoped runtime
     settings.
   - Applies defaults and environment variable indirection.
   - Performs validation used by the orchestrator before dispatch.

3. `Issue Tracker Client`
   - Fetches candidate issues in active states.
   - Fetches current states for specific issue IDs (reconciliation).
   - Fetches terminal-state issues during startup cleanup.
   - Normalizes tracker payloads into a stable issue model.

4. `Orchestrator`
   - Owns the poll tick.
   - Owns the in-memory runtime state.
   - Decides which issues to dispatch, retry, stop, or release.
   - Dispatches explicit PR runs from PR metadata and bypasses tracker polling for those runs.
   - Tracks session metrics and retry queue state.

5. `Workspace Manager`
   - Maps issue identifiers to workspace paths.
   - Ensures per-issue workspace directories exist.
   - For PR runs using worktrees, creates the workspace from the PR head branch/ref.
   - Runs workspace lifecycle hooks.
   - Cleans workspaces for terminal issues.

6. `Agent Runner`
   - Sends a coding run (implementation, rework, CI fix, review feedback) to a host's sandbox and
     waits for its end (Section 10.0); no coding run runs on the Mac. The steps below are a run of
     another kind on the Mac (landing).
   - Creates workspace.
   - Builds prompt from issue + workflow template.
   - Launches the configured coding-agent adapter.
   - Streams agent updates back to the orchestrator.

7. `Status Surface` (OPTIONAL)
   - Presents human-readable runtime status (for example terminal output, dashboard, or other
     operator-facing view).

8. `Logging`
   - Emits structured runtime logs to one or more configured sinks.

### 3.2 Abstraction Levels

Symphony is easiest to port when kept in these layers:

1. `Policy Layer` (repo-defined)
   - `WORKFLOW.md` prompt body.
   - Team-specific rules for ticket handling, validation, and handoff.

2. `Configuration Layer` (typed getters)
   - Parses `symphony.yml` into typed operator/runtime settings.
   - Parses repo workflow front matter into repo-local settings.
   - Handles defaults, environment tokens, and path normalization.

3. `Coordination Layer` (orchestrator)
   - Polling loop, issue eligibility, concurrency, retries, reconciliation.

4. `Execution Layer` (workspace + agent subprocess)
   - Filesystem lifecycle, workspace preparation, coding-agent protocol.

5. `Integration Layer` (Linear adapter)
   - API calls and normalization for tracker data.

6. `Observability Layer` (logs + OPTIONAL status surface)
   - Operator visibility into orchestrator and agent behavior.

### 3.3 External Dependencies

- Issue tracker API (Linear for `issues.provider: linear` in this specification version).
- Local filesystem for workspaces and logs.
- OPTIONAL workspace population tooling (for example Git CLI, if used).
- A coding-agent executable for each harness a run kind resolves to (`runs.<kind>.harness`): the
  `claude` CLI, the `codex` app-server, or the `opencode` CLI in the Elixir implementation.
- Host environment authentication for the issue tracker and coding agent.

## 4. Core Domain Model

### 4.1 Entities

#### 4.1.1 Issue

Normalized issue record used by orchestration, prompt rendering, and observability output.

Fields:

- `id` (string)
  - Stable tracker-internal ID.
- `identifier` (string)
  - Human-readable ticket key (example: `ABC-123`).
- `title` (string)
- `description` (string or null)
- `priority` (integer or null)
  - Lower numbers are higher priority in dispatch sorting.
  - Priority means importance, not queue position: it only orders issues within a dispatch stage
    (Section 8.2) and never gets an issue a slot past a limit.
- `state` (string)
  - Current tracker state name.
- `team` (object or null)
  - Normalized tracker team metadata when available.
- `project` (object or null)
  - Normalized tracker project metadata when available.
- `branch_name` (string or null)
  - Tracker-provided branch metadata if available.
- `url` (string or null)
- `assignee_id` (string or null)
- `repo_key` (string or null)
  - Matched Symphony repo route name. Conflict rows use `null`.
- `conflict_repo_keys` (list of strings)
  - Repo route names that matched the same issue when routing was ambiguous.
- `labels` (list of strings)
  - Normalized to lowercase.
- `sub_issues` (list of sub-issue refs)
  - Direct children of the issue, each with `id`, `identifier`, and `state` (string or null). On an
    issue read from Symphony's records they are derived, never stored: the tickets whose record
    names the issue as `parent`, each in the phase its own record holds, oldest first (by creation
    time, then identifier). A ticket's record stores nothing about its sub-tickets.
- `parent` (map or null)
  - The issue it is a sub-issue of (`identifier`, `title`), from the read that files the ticket.
    A sub-ticket's record names its parent: the only place that says which ticket it is under.
- `created_at` (timestamp or null)
- `updated_at` (timestamp or null)
- `comments` (list)
  - Tracker comments a read carried. A run's prompt never carries them: a run works from Symphony's
    record of its ticket, not from its tracker comments.
- `linked_issues` (list)
  - Normalized linked issue refs a read carried.
- `assigned_to_worker` (boolean)
  - Implementation field used by quality/dispatch helpers.

#### 4.1.2 Workflow Definition

Parsed `WORKFLOW.md` payload:

- `config` (map)
  - YAML front matter root object.
- `prompt_template` (string)
  - Markdown body after front matter, trimmed.

#### 4.1.3 Service Config (Typed View)

Typed runtime values derived from `WorkflowDefinition.config` plus environment resolution.

Examples:

- poll interval
- workspace root
- active and terminal issue states
- concurrency limits
- optional per-issue and per-day token budget limits
- coding-agent executable/args/timeouts
- running-agent no-progress watchdog timing
- workspace hooks

#### 4.1.4 Workspace

Filesystem workspace assigned to one issue identifier.

Fields (logical):

- `path` (absolute workspace path)
- `workspace_key` (sanitized issue identifier)
- `created_now` (boolean, used to gate `after_create` hook)

#### 4.1.5 Run Attempt

One execution attempt for one issue.

Fields (logical):

- `issue_id`
- `repo_key`
- `issue_identifier`
- `attempt` (integer or null, `null` for first run, `>=1` for retries/continuation)
- `workspace_path`
- `started_at`
- `status`
- `error` (OPTIONAL)

#### 4.1.6 Live Session (Agent Session Metadata)

State tracked while a coding-agent subprocess is running.

Fields:

- `session_id` (string, `<thread_id>-<turn_id>`)
- `repo_key` (string)
- `thread_id` (string)
- `turn_id` (string)
- `codex_app_server_pid` (string or null)
- `last_codex_event` (string/enum or null)
- `last_codex_timestamp` (timestamp or null)
- `last_event_at` (timestamp or null)
  - Updated for every transcript event and initialized when runtime dispatch metadata is received.
  - Also updated when a workspace hook starts or ends, and when a call of one of Symphony's own
    MCP tools ends.
  - Used by no-progress watchdog detection.
- `workspace_hook` (object or null)
  - The `after_create` or `before_run` hook the worker is running: `name`, and `deadline`, when the
    hook's own timeout ends it. Null when no hook runs.
  - Used by stall detection and the watchdog (Section 8.5).
- `pending_tool_calls` (map)
  - The calls of Symphony's own MCP tools the run's agent is waiting on, each with `name`,
    `started_at`, and `deadline`, when the tool timeout stops it (null for QA tools).
  - Used by the watchdog (Section 8.5) and the runtime snapshot (Section 13.4).
- `last_codex_message` (summarized payload)
- `input_tokens` (integer, legacy total input bucket)
- `uncached_input_tokens` (integer)
- `cached_input_tokens` (integer)
- `cache_creation_input_tokens` (integer)
- `output_tokens` (integer)
- `total_tokens` (integer)
- `last_reported_uncached_input_tokens` (integer)
- `last_reported_cached_input_tokens` (integer)
- `last_reported_cache_creation_input_tokens` (integer)
- `last_reported_output_tokens` (integer)
- `last_reported_total_tokens` (integer)
- `usage_series` (integer or null)
  - The count the `last_reported_*` figures belong to. A report of the same count adds what it gained
    since them; a report of another count starts from zero.
  - The run's durable record MUST keep `usage_series` and the `last_reported_*` figures
    (`reported_tokens`) in the same write as the run's totals, and a run taken back after a restart
    MUST start from all of them, so the next report adds only what came since.
- `codex_*_tokens` compatibility aliases for older callers
- `turn_count` (integer)
  - Number of coding-agent turns started within the current worker lifetime.

#### 4.1.7 Retry Entry

Scheduled retry state for an issue.

Fields:

- `issue_id`
- `repo_key`
- `identifier` (best-effort human ID for status surfaces/logs)
- `attempt` (integer, 1-based for retry queue)
- `due_at_ms` (monotonic clock timestamp)
- `due_at` (wall-clock timestamp for durable persistence and restart hydration)
- `timer_handle` (runtime-specific timer reference)
- `error` (string or null)
- `worker_host` (string or null)
- `workspace_path` (string or null)
- `reason` (string/enum or null)
- `elapsed_ms` (integer or null)

#### 4.1.8 Orchestrator Runtime State

Single authoritative in-memory state owned by the orchestrator.

Fields:

- `poll_interval_ms` (current effective poll interval)
- `repo_key` (primary repo route name for default/fallback state)
- `max_concurrent_agents` (current effective global concurrency limit)
- `running` (map `issue_id -> running entry`)
- `claimed` (set of issue IDs reserved/running/retrying)
- `retry_attempts` (map `issue_id -> RetryEntry`)
- `completed` (set of issue IDs; bookkeeping only, not dispatch gating)
- `conflicts` (map `issue_id -> conflict issue`)
- `repo_poll_cache` (map `repo_key -> last candidate issues / cache status`)
- `repo_poll_due_at_ms` (map `repo_key -> next monotonic poll due time`)
- `codex_totals` (aggregate tokens + runtime seconds)
- `codex_rate_limits` (latest rate-limit snapshot from agent events)
- `budget_day_started_on` (UTC date used for daily token budget accounting)
- `budget_daily_used` (tokens counted toward the current UTC day budget)
- `budget_exhausted` (set of issue IDs stopped by per-issue budget enforcement whose question is
  not asked yet; once asked, the ticket's pause holds it)

#### 4.1.9 Durable Run Store

Implementations MAY persist orchestrator records outside the live GenServer state. When present,
the durable store SHOULD record:

- `repo_key` on partitioned records so colliding issue/run identifiers in different repos do not
  overwrite each other.
- per-run status (`running`, `success`, `failure`, `timeout`, `usage_limited`, or implementation-defined stopped
  states)
- issue ID, identifier, title, tracker state, attempt number, start/end time, error
- workspace path, worker host, session ID, transcript path when available
- per-run token totals and runtime seconds
- retry queue rows with issue ID, attempt, due time, error, reason/elapsed metadata, worker host,
  and workspace path
- aggregate token/runtime totals
- budget-exhausted run status for issues stopped without retry by token budget enforcement

Elixir implementation note: partitioned run-store writes require an explicit `repo_key`. Read APIs
are repo-scoped by default, with selected aggregate helpers for cross-repo accounting.

Live scheduler state still owns dispatch decisions. Durable records are used for restart recovery
and observability, not as a second concurrent scheduler.

A running run's record MAY be written on a bounded cadence rather than on every agent event. The
Elixir implementation writes it when the run's session, PR, workspace, worker host or turn changes,
and otherwise at most every 5 s; the run's completion writes the final record.

Each ticket also has a state record per `repo_key` and issue ID (`TicketState`). Linear is only for
creating tickets: a read of Linear files a ticket Symphony has not seen (the repo poll, the PR
watcher's read, a webhook delivery of a new ticket through a by-id read (Section 11), and the
by-id read that fills a record a move of Symphony's wrote before any read observed the ticket), and
nothing reads Linear for a ticket once it is filed. A ticket Symphony creates in Linear itself (a
sub-ticket the Conductor or an agent tool files, a fix ticket the self-heal lane files) is filed the
moment the create answers, from what Symphony sent and the create's answer, with `observed_from`
`filed`, with its parent on its own record when it has one, which makes it that ticket's sub-ticket at once; nothing reads it back from
Linear, and a webhook delivery of its creation finds it already filed. The read that files a ticket writes into its
record the ticket's Linear state as its `phase` (unless the record already holds one, which a move
of Symphony's wrote), its `issue_identifier` (see below: Symphony's own for a new ticket), `title`, description, team, project, `labels`,
`priority`, `assignee` (the assignee's ID), parent (the issue it is a sub-issue of, by identifier
and title, which the poll and the by-id read both ask for, so a ticket a person filed in Linear
under a parent names it from its first read; the parent is named by its ticket's own identifier
where Symphony holds it), `url`, creation time and Linear's
`updatedAt` as `source_updated_at`, with `observed_at` and `observed_from` (the read that filed
it), and its `linear` reference. Filing records no ledger event. Observing adds no request to Linear.

- A ticket holds a list of external references (`references`): the issues that stand for it in a
  tracker, each by its `system` (`linear` today; any name, so a second tracker needs no change to
  the ticket), that system's `id`, its `key` (`TP-1722`) and its `url`. A ticket may hold none, one
  or several. The read that files a ticket writes (or replaces) its `linear` reference from the
  issue's id, key and URL. A record
  stored before references existed reads back with one `linear` reference built from its id,
  identifier and URL; one stored with `linear_updated_at` reads it as `source_updated_at`. Nothing
  else in the record names a tracker.
- Every call to Linear about a ticket (reads, moves, comments, labels, links) addresses the issue by
  the id of the ticket's `linear` reference, never by the ticket's own id; the tracker boundary
  (`Tracker`) turns one into the other, from the ticket's id, its own identifier or an external key.
  A value no ticket holds names an issue Symphony has not filed yet and reaches Linear as it is. A ticket with no `linear` reference has no issue in Linear:
  a write about it does nothing and returns as done, and a read of it from Linear is skipped.
  Incoming Linear data (a poll, a by-id read, a webhook delivery) finds its ticket by the `linear`
  reference's id.
- An external key resolves to its ticket: every route and read that takes a ticket identifier finds
  the ticket by its id, else its own identifier, else the key of one of its references (a ticket's
  own identifier wins over another ticket's external key), and answers name the ticket by its own
  identifier.
- Each repository has an identifier prefix (`repositories[].prefix`, else a default derived from
  its key) and its own durable ticket sequence in Symphony's store. Symphony's issuer
  (`TicketIssuer`) issues, for a repository, a new internal ticket id of Symphony's own (a ULID,
  derived from no external system's id) and the next identifier, the prefix, a dash and the next
  number (`SY-1`, `SY-2`). A number is written before it is returned and never issued twice, under
  concurrent calls or across a restart. The sequence belongs to the repository: after a prefix
  change the numbers continue under the new prefix and identifiers already issued stay as issued. A
  prefix is never a key of the repository's Linear team, nor another repository's prefix.
- A Linear issue a read (the poll, a by-id read, a webhook delivery, the PR watcher's read) shows
  Symphony for the first time, with no record yet, is filed under an identity the issuer issues for
  its repository: the record's id is the new internal ticket id and its `issue_identifier` the next
  identifier (`SY-12`); Linear's id, key (`TP-1800`) and URL are held only in its `linear`
  reference. The find (by the `linear` reference) and the create are one durable step of the store,
  under one lock, so two reads of the same new issue at once file one ticket and issue one number.
  The same issue read again, by any read and after a restart, resolves to that ticket through its
  reference. A repository whose prefix is refused files nothing for the issue and logs why; the
  next read tries again.
- Existing tickets keep their id and identifier: a record that already exists when its issue is read
  (filed before, or written under Linear's id by a move of Symphony's before any read) is never
  renumbered, and a ticket whose own id is not its issue's keeps its own identifier whatever
  Linear's key. A ticket Symphony creates in Linear itself is still filed under Linear's id and key.
- A filed record names its parent and sub-issues by their tickets' own identifiers and ids where
  Symphony holds them, through their `linear` references, so links, dependencies and queue places
  hold between tickets named by a Linear key and tickets named by a Symphony identifier: a
  sub-ticket's entry on its parent replaces the one the parent's read named by Linear's id, and a
  parent filed after its sub-tickets is named by its own identifier on their records.
- A ticket can also start in Symphony: `POST /api/v1/control/tickets` (repo, title, ask, priority;
  optionally a parent, dependencies, a place in the queue and attached files) checks every field first, then writes,
  in one durable step of the store, the record under an issued id and identifier, its dependencies
  and its place, with phase `Todo`, the repo route's user as its assignee and `observed_at` set. Its
  ask is recorded (`ask.recorded`, source `control`) and the route answers with the identifier. A
  refusal (a missing field, an unknown repo, parent or dependency) writes nothing. The record holds a
  `linear` reference with the id Symphony chose for its Linear issue and no key, and a
  `:linear_issue` mark: its Linear copy is behind (`linear_behind` in the reads). The Linear issue is
  created from the record afterwards, under that id: titled with the identifier and the title, the
  ask as its description, the record's priority and phase, its parent's issue, the repo's team,
  first project and the assignee. Its key and URL are then stored in the reference, the mark is
  dropped and what the record changed meanwhile (its phase, the pause projection) is written. A read
  that reports the issue before then resolves to the ticket through the reference. While the copy is
  behind the ticket is dispatched and worked, Symphony writes nothing to Linear for it, and the
  repo poll's reconcile sends the create again, at each poll and after a restart, until it
  succeeds; a create whose answer was lost is read back by its id. Issues a person files in Linear
  are ingested as above.

- Once filed (`observed_at` is set), a ticket's record changes through Symphony only. A later read
  of Linear, whatever it says of the ticket's state, labels, priority, assignee, sub-issues, title,
  project or removal, writes nothing, records nothing, announces nothing and asks for no cycle.
- A sub-ticket's record names its parent and holds its own phase, and that is the only place either
  fact lives. A ticket's sub-tickets are derived when asked: the tickets whose record names it as
  parent, each in the phase its own record holds, in a stable order (creation time, then
  identifier). A sub-ticket never stops being one: a cancelled one, one a webhook marked removed
  and one Linear no longer finds stay listed and counted under their parent, and none holds it
  open. A removed or no-longer-found one reads as ended whatever phase it last held: that phase
  when it is one of the default terminal states, else `Canceled` (no state of its own exists for
  it; the derivation alone decides this). Nothing
  about its sub-tickets is stored on the parent's record and nothing is synced to it: the list of
  sub-issues a read of Linear carries is not kept. Every reader (dispatch, the ticket read, the
  Conductor's tree, the close of a parent, the situations, Home, the Initiatives, the connected
  tickets) derives them the same way, so a sub-ticket that moved is seen by the next read of its
  parent. A phase written on a sub-ticket, and a sub-ticket filed under a parent, announce the
  parent's record as changed, so dispatch considers the parent at once; nothing is written on it.
- The first start of the release that derives sub-tickets repairs the records once, before anything
  derives them: each sub-ticket a parent's record still listed (the copy an older release kept)
  whose own record names no parent gets the parent's identifier and title. The list holds Linear's
  ids and keys, so a listed sub-ticket is found by its `linear` reference as well as by its own id
  and identifier, and the parent is named by its own identifier. A listed sub-ticket
  Symphony holds no record of gets a record that names its parent, so the parent's sub-tickets and
  their count do not shrink: an open one is filed from a by-id read at the next poll; one the list
  says ended takes that state as its phase and counts as filed, so it is not read from Linear, is
  never dispatched and holds no place in the queue. The stored list is read by nothing after that.
- Symphony's own moves and the Director's write the record first: the move's target becomes the
  record's `phase` (and nothing else) before Linear is asked to move the ticket, with the
  `phase.entered` event the move records. Linear is the record's projection: a Linear write that
  fails leaves the record moved and is logged with the ticket's identifier and the target. A target
  the ticket's team doesn't have (Linear knows no state by that name) was never entered, so the
  record goes back to the phase it held; a move that tries the team's other spelling of the canceled
  state next leaves the record in the one the team has. Every Director move writes the record before
  its Linear state move; a move that posts its comment with the move (rework, restart, backlog)
  writes it before that comment, a restart after its reset, a Decide after its reply, and a plan's
  answers or changes after their comments. `undo` puts the record back as it puts Linear back. An
  agent's own move through its Linear tool writes the record first the same way, and puts it back
  when Linear does not make the move. Such a phase is Symphony's (`phase_owner: symphony`); the
  phase the filing read wrote, and a record from before the owner was kept, is `external`. Nothing
  reads Linear's state back, at startup or later: a move made in Linear by hand changes nothing in
  Symphony; the Director's free move (`POST /api/v1/control/move`) and cancel
  (`POST /api/v1/control/cancel`) are how a person moves a ticket.
- The repository poll runs every `linear.reconcile_interval_ms` (default five minutes, at least one
  minute). Each run files the repository's tickets Symphony has not seen, then, outside the cycle,
  writes to Linear again each projection the record marks as failed (`pending_projection`: a move
  whose Linear write failed, the pause's labels), from the record's phase or pause as they are just
  before the write, and drops that mark; and reads by id the repository's records no read observed
  yet, marking one Linear does not return (`not_found_at`) so it is not read again. It never decides
  a phase.
- A record written before these fields existed reads with them at their defaults (`nil`, or an empty
  list for `labels`); it needs no migration. A record an older build stored with `blockers` (the
  tracker's blocker links it observed then) loads without them, and they hold nothing; one an older
  build marked removed (`removed_at`) stays out of dispatch.

The Elixir implementation counts each observation's outcome (`updated`, `unchanged`, `errors`) since
startup (`TicketObservation.summary/0`).

#### 4.1.10 Ticket Pull Request Record

Symphony's own record of each ticket's pull request is the source of a ticket's PR. It lives in the
durable run store, one record per `repo_key` and issue ID, and survives a restart. Symphony writes
nothing to the tracker for it.

Fields:

- `pr_url` (string), `branch` (string or null)
- `state`: `open`, `closed` or `merged`
- `source`: `created` (Symphony opened the PR), `backfill` or `github_lookup`
- `recorded_at`, `updated_at` (timestamps)

Who writes it, and when it changes:

- The `github_create_pull_request` agent tool writes it `open` when it opens the PR, before it
  returns, beside the handoff signal, under the repository the ticket's record belongs to.
- Every agent tool that needs a repository resolves it through the run's ticket, from Symphony's
  record: run, then ticket, then repository. The tool session holds the run's identity (its
  ticket's issue ID) and nothing about the repository; a repo key on the ticket copy in the
  session, or in its options, is never read, and there is no default repository. A ticket whose
  record names no repository, or one Symphony has no configuration for, is the tool's error,
  logged. A new PR for a ticket replaces whatever PR the record held before (closed, merged or
  another URL).
- A record or a handoff the tool cannot store (no issue ID in the session, no configured
  repository on the ticket's record, a store failure) is logged and is the tool's error: the agent
  is told the PR is open on GitHub but not on the record, never that it succeeded.
- A GitHub `pull_request` `opened` delivery whose head branch is a ticket's Symphony branch
  (`auto/<identifier>`) writes the record of the ticket Symphony's records name by that identifier,
  through the same write as the tool, when the delivery arrives, whether or not a watcher runs. A
  ticket whose `open` record already holds that PR is left as it is, so the tool's record and the
  delivery never record it twice; any other head branch records nothing.
- Wherever Symphony already sees a PR finish, it marks the record holding that PR `closed` or
  `merged`: the CI poller's PR read and the PR review poller's PR read (the auto-merge lane). A
  webhook delivery only patches the PR and CI watcher's facts, whose next read acts on it. A record holding another PR is left alone.
- At startup, the backfill seeds a record, source `backfill`, for each ticket of each configured repo
  that has none, from the PR URLs Symphony already stores, first found wins: the CI poller's
  record, the PR review poller's record (unless the auto-merge lane saw that PR merge), then the
  newest `handoff` signal of the ticket's events that carries a `pr_url`. It makes no
  GitHub or tracker request and never overwrites a record, whatever its PR or state.
- The branch lookup finds a PR Symphony did not open (a person opened it by hand, or the backfill
  missed it). Once per repo per poll cycle, on the active tickets the poll just read, and off the
  poll so a slow GitHub read never holds it up:
  - When every one of those tickets has an `open` record, it does nothing: the steady state costs no
    GitHub request.
  - Otherwise it lists the repo's open PRs, each with its head branch, in one GitHub query (the 100
    most recently updated).
  - An `open` record whose PR is not in that list is re-checked with one PR read and marked
    `closed` or `merged`; one GitHub still reports open is left as it is.
  - Each ticket then left with no `open` record gets the open PR whose head branch is its Symphony
    branch (`auto/<identifier>`, the workspace branch) or the tracker's branch name for it
    (Linear's `branchName`), written `open` with source `github_lookup`.
  - A PR on a branch with any other name is not found. A GitHub failure is logged once and leaves
    every record as it is.
- A store failure while marking or seeding a record is logged and never fails the poll.

Reading it: consumers ask `SymphonyElixir.TicketPullRequest.current_url/1` (or `current_urls/1`
for the readers that walk every PR). It answers the `open` record's URL, and none once that PR
closed or merged: a closed or merged PR is not the ticket's in-flight PR. A PR run's issue answers
its own PR, from its PR context (`pr.url`). A lane that serves one repo passes its repo key (`current_url/2`), so an issue read
without its repo is looked up under that repo. The record is the only source of a ticket's PR: ticket
reads carry no tracker attachments (Section 11.2), so a ticket with no record has no PR.

The CI, review and merge lanes take a ticket's PR from this record:

- the CI poller and the PR review poller discover the PR to watch from it, and the PR review poller
  rebuilds a ticket it cannot read from its own record without a PR of its own;
- auto-merge owns a `Merging` ticket only while the record holds an open PR;
- the merge confirmation links the record's open PR, unless its caller names one;
- the Director's Restart closes the record's PR when GitHub still shows it open;
- the update hold asks what a finished blocker shipped, so it reads the recorded PR whatever its
  state (`recorded_urls/2`): a merged one is checked against the running build, and a closed one
  merged nothing.

Agent runs, the orchestrator and status reporting take a ticket's PR from this record; where this
spec says a run's or a ticket's "attached PR", it means the PR the record answers:

- The agent run: the renamed-team-key PR head the workspace syncs to, the PR known at dispatch, the
  landing run's CI wait, the checks that decide a coding run's end on a host (the quiet hand-off on
  the PR head, the CI wait on a pushed head, a `Rework` that is done) and the idle-park note. A
  run whose ticket had a PR at dispatch logs a warning naming the issue when the record no longer
  answers one.
- The orchestrator: running and completed run entries, the run records it persists, watching
  entries and the PR run's own PR. A PR URL the run itself
  reported stays on its entry; only the read off the ticket changes.
- `/api/v1/state`, the dashboard and the terminal status read those entries. Quality eval records,
  one-shot run records, issue notifications and the epic review's pull-request check carry the
  recorded PR.

#### 4.1.11 Ticket Event Ledger

Each ticket has one durable, typed, append-only event stream, kept in the durable run store per
`repo_key` and issue ID. It is Symphony's record of the ticket's history; the tracker is a projection
of it. A ticket's signals, verdicts and dispatched runs are only events: the state record keeps
no field for them, and its signals, verdicts and dispatches are views over the stream (the machine's
and people's events that carry a `signal`, with the `signal_details` it was recorded with; each
machine `verdict.recorded` that carries no `signal`, with its `details`; each `run.started` since the
ticket's last verdict or lifted pause reason, with how its `run.ended` says it ended, a run that
ended `counted: false` dropped). A signal recorded next to a pause or a question is a machine `note`
naming it. Every reader (the dispatch-loop guard, the CI wait, the reviews, the Director's
verdicts) reads those views.

The event:

- `id` (a ULID, so ids sort by time), `seq` (the ticket's own monotonic number, assigned on append),
  `at` (when it happened), `type`, `phase` (the ticket's phase then), `actor` (the machine, an agent
  with its run and run kind, or a person by name), `run_id`, `head_sha`, `parent` (a step nested
  under another event), `supersedes` (an earlier event a later fact replaces), `idempotency`,
  `payload`, `artifacts` and `summary`.
- `summary` (`title`, `detail`) is rendered by Symphony from the type and payload, never written by
  an agent: the title says what happened in at most 120 characters, and an agent's free text only
  ever lands in the one-line detail. Both are sentences a person would say: no rule numbers, no
  reason codes, no snake_case and no 40-character hashes (a commit is named by its 7-character short
  hash), and the model by its name ("Claude Opus 5.5").
- A second append with the idempotency key of an event the ticket already holds writes nothing and
  returns that event.

The catalog is closed. Each type names who may write it (machine, agent, person), which agent run
kinds may, its payload schema and its idempotency rule; a payload outside its schema, or a writer the
type does not allow, is refused. The types: `phase.entered`, `hold.set` and `hold.cleared` (kind
`blocked` only, legacy), `run.started` and `run.ended` (keyed by run id), `run.changed` (machine
only, keyed by run id: what a run that changed code changed, read from git alone when it ends, its
start and end heads, its commits on the first parent and the files that differ between its start
head and the working tree it left, untracked ones included, each with its status), `attempt.pushed`,
`verdict.recorded` (machine only: an agent never records a verdict; a code review's carries its
findings, each with its file and line range, its comments, unread files and `trace` (the path the
change lives on: its `segments`, the `gaps` on it, and `earlier`, what earlier reviews asked for,
each marked `closed`, `partly` or `open`), and QA's its summary,
steps and findings, all as typed fields, beside the open `details` of Symphony's own bookkeeping,
which a verdict stored before them still reads from), `decision.requested`,
`decision.recorded`, `decision.withdrawn` (legacy), `person.action` (`stop`, `move`, `unblock`,
`restart`; `force` is legacy), `ticket.cancelled` (the Director's cancel, with its note, the Conductor's of a sub-ticket of its ticket, or Symphony's own of a ticket it filed and no longer needs, with why), `ticket.moved` (the
Director's free move into any phase, with its note, or the Conductor's own move of its ticket made
through it, whose actor is the Conductor's turn and whose note is its reason), `step.started` and `step.completed` (the step
model below), `evidence`, `tests.ran` (a run's test result as data: how many `passed` and
`failed`, both required, and optionally `skipped`, `duration_ms`, the test `files` that ran, the `failed_files` among them and their `tests_not_run`, skipped or excluded, when the framework names them;
the `run_tests` tool records it, from its test framework's results, with the `workspace_state` they ran in, or with
single `tests` and the `failed_tests` among them in place of `files`, and the `run_e2e_tests` tool
with the `product`, the end-to-end `tests` it ran and the `failed_tests` among them, so each one is a test run
Symphony saw), `checks.ran` (one call of the
`run_checks` tool, which alone records it: how many `findings` its static checks returned and how
many files it `formatted`), `code.looked` (one lookup of a Conductor turn's `code_search` or
`code_read` tool, which alone records it, at most five per turn: the `tool`, the `ref` it read, the
`pattern` or `path`, the lines read and how much it `found`; bookkeeping, out of the timeline's
default view), `finding.recorded` (QA
runs), `finding.resolved`, `finding.confirmed` (machine only: a QA pass confirmed a resolution),
`checklist.answered`, `drift.detected`, `drift.reverted` and
`drift.revert_failed` (written by older builds only, still read), `pause.set`, `pause.reason_added`, `pause.reason_cleared`, `pause.cleared`,
`question.asked`, `question.answered`, `question.withdrawn`, `question.reopened`, `question.not_asked`
(machine only: a request refused at the run's limit of requests), `park.backfilled`
(machine only: an older park brought up to date at start-up, with what it was given),
`workspace.synced` (machine only: before a review, QA, landing or rework run, the heads the
newest-known-head rule compared, the one that won and what it did), `workspace.rebuilt` (machine
only: a workspace made again, why, the heads compared and the one it started on),
`workspace.removed` (machine only: Symphony removed a ticket's workspace, for a reason on the
removal allow list of Section 9.1: a terminal state, the age GC or another of the list's removals), `rule.action` (machine only: a rule of Symphony's acted on the
ticket, with the rule's name and what it did), `ticket.filed` (machine only: a ticket split off from
this one, or an epic review's follow-up; one the Conductor filed or linked through its `ticket` route
also carries `by: conductor`, `repo`, `url`, `reason`, `existing` and, for a ticket about failing tests, `failing_tests`), `ticket.filed_from` (machine
only: on a ticket the Conductor filed, the ticket it came from, so it files none of its own),
`note.read` (machine only: the first run whose prompt carried a
person's note, keyed by the note; history from before messages), `message.sent` (the person's message to
the ticket, its own event each time), `message.read` (machine only: the run that was given a message as
new, keyed by the message), `brief.written` (an implementation, rework or review-feedback run's
brief of the ticket: what it does and why and its walkthrough, in a person's words, with no backtick; the
newest one is the ticket read's `brief`), `conductor.update` and `conductor.instructions` (machine only:
what the Conductor's turn at a junction wrote, naming the junction: an update for the person, markdown in the Conductor's voice, at most
1,200 characters, with the ids of the events it rests on in `refs`, which the timeline shows as an
entry titled Update (a watch turn's update also carries `watch`: the watched `run_id`, `trigger`, `steered`,
`when` and `stopped`; the look itself, with its trigger and every reason that stood, is on the turn's
`run.started` under `signal_details.watch`, which the watch reads back, so a restart forgets no look), and the `blocks` the Conductor picked, resolved from the ticket's records
(`docs/control-api.md`); and advice for the next run, at most 3,000 characters, which the next run's
prompt carries as its own section, marked as advice and wrapped as untrusted data, and which
carries the `route` Symphony took on the turn's answer (`rerun` after a QA pass that could not judge
the change, `rework` at any turn), and at any turn `ticket`, a linked ticket
Symphony filed through the self-heal lane's filer for a problem that is not this ticket's to solve, which
holds the ticket when it `blocks` it, filed as its sub-ticket so it runs through its slot (at most `conductor.max_filed_tickets`, 2, per ticket, never from a
ticket the Conductor filed; `docs/configuration.md#conductor`); at any turn, Grooming included, it
may make its ticket wait for other open tickets, each a stored dependency, and a ticket that rests on
what they deliver MUST start by itself once they are done, with nobody asked; a
question the Conductor asks goes through the decision path, pauses the ticket and holds the run it
came before, and each of its options names the action a pick makes from a closed list (`continue`,
`rerun`, `rework` with a finding, `back_to_review`, which moves a ticket in Rework to Code Review
with its pull request as it is, `accept_without_qa`, which records the `qa` verdict `skip` and moves
to Merging, and `cancel`), which the decision path performs; a ticket waits on one open question
about its stage at a time, the Conductor's or QA's own "could not finish its check", and answering
one withdraws any other open in the same phase as `superseded`; `docs/configuration.md#conductor`;
a ticket run that failed, of any kind (its `run.ended` says `failed`), is read by the Conductor before
another run starts (the junction `after_run_failed`), and is retried, held, moved or asked about as the
turn decides; a turn that cannot run now is waited for, and one that wrote nothing twice, could not
carry out what it decided, or would try again after 5 failures in a row asks the person; only with that junction off does Symphony retry, hold or self-heal a failure by itself;
at every junction the answer may move the ticket to a stage (`move`, with its reason), which
Symphony makes through the Director's free move and its guards, asking nothing, and a turn before a
run that moved the ticket keeps that run from starting;
at `grooming`, before the first run of a ticket with no plan and no run of its own, the turn runs
in the ticket's workspace with read-only tools and its answer holds the ticket's plan, which
Symphony records as a draft (`plan.drafted`) after recording the ask as `ask.recorded`; a draft is
not a plan, and a loop of steps, one at each dispatch, makes it one: a fresh read-only session, with
Symphony's tools that read the code, its CI and its services and none that reads the ticket's record or its pull
request, traces the newest draft from end to end (`plan.traced`: the segments of its
path and its gaps, `major` or `minor`, with each major gap of the trace before marked closed, partly
closed or open by the same session in the same turn, told of them only once its own trace is written and
stored, `plan.trace_read`, so marks that fail are asked again alone, and a draft that an ask or a message has changed first is given what
that trace found; an answer that holds no trace
Symphony can read goes back once in the same turn), a draft with an open major gap is drafted again, and
one with none is written as
`plan.written`, asking no model (one Symphony refuses by then is a `plan.publish_refused`, which the
next draft reads). A segment that is not there is a major gap only when the trace names no owner for it;
one a limit of the plan covers, or that is the pipeline's own (a run on `main`, a published build), needs
none. An ask, a message, an answer in a person's own words or, on a red main's fix ticket, another run
of its workflow on `main` that comes after the newest
draft's turn began is drafted again before anything is published. When the repository has an
architecture map, Grooming's facts hold it (`map`) and the draft names the `parts` it touches,
which Symphony refuses when the map does not hold one, and each new `qa_step` check names the client
it drives (`part`, a client the parts reach) and its `platform`, so it names a QA pass the plan's
parts reach. Every plan the Conductor writes is checked the same way, at Grooming and at every later
turn, whose facts hold the map's parts: a version that leaves `parts` out keeps the ones before it,
and a stored plan written before plans named parts is read as written; the trace's facts hold the `slice`
the parts cut (`RepoManifest.Slice`: the parts and what reaches them, every connection touching them
in both directions, the scenarios crossing them and each part's delivery), which it walks one
segment per connection and part, and, when an earlier draft was traced on the same slice, that
trace's segments with their evidence (`earlier_round`, flagged where it found a gap, never the gap's
words) and what the redraft changed, down to the passages of the plan's text, so it re-checks only those
and names the other segments as standing (`plan.traced` holds every segment whole). A redraft may be
given as a change of the last draft (`plan_change`), of which Symphony makes the whole plan that
`plan.drafted` holds. An unproved gap closes only by a
proof in the ticket or a limit the plan states (`limits`), never by naming another ticket. Code
Review's prompt holds the slice its diff cuts. After 5 traces, or two in a row that
left 2 or more open major gaps and no fewer than the trace before, the draft written next with those
gaps is written as `plan.written` with no trace of its own, and its update says that Code Review checks
them; only when one of the open major gaps needs the person (`needs_director`) does Symphony ask them one
question instead (go on with the plan as it stands, trace it again, or their own words). An answer to the
loop, an ask, a message or another run of the red workflow starts the count of traces again. No step that stops before the
plan is written leaves a run behind, in the run history or on the ticket. A step that writes neither a
draft, a trace nor a question is counted in a status note that says why and taken again at the next
dispatch with that reason in its facts, and after 2 in a row Symphony asks the person; a provider at its
usage limit (which the dispatch gate reads), an unreachable model API, a record that cannot be read and a
Symphony about to restart are waited for and counted as nothing. Only an ask too long to record starts a
run without a plan; a plan of shape `split` is carried out
instead of a first run: its sub-tickets are created under the ticket, which then waits on them. The
draft of a split may hold each new sub-ticket's own `plan` (left out of `plan.written` and of what the parent's
trace reads), recorded on the sub-ticket as its first `plan.drafted` when it is created, so its loop starts with the
trace, at the dispatch it starts at; an ask or a message that comes after makes it drafted again as any
draft, and a sub-ticket with no plan, or whose plan is refused by then (said in a note on it), is drafted from
its ask. A draft turn that its time limit or the model's length limit cut (`signal_details.cut_by` of its
`run.ended`, from the run's own end or the harness's stop reason) is taken again asking for no sub-ticket's `plan`,
and the first such cut does not count toward the 2 failed steps. The first trace of a sub-ticket reads its parent's segments that it owns (`parent_segments`) as read:
one with no gap stands when the parent's trace read the code at the commit the sub-ticket's workspace is at, or when it
names its `files` and git lists none of them as changed since that commit; any other is marked
`read_again`, and a trace that says it stands is refused. On
such a ticket the junctions `sub_ticket_ended` and `final_check` run outside any dispatch (and
`sub_ticket_ended` on any ticket a sub-ticket that blocked it ended on, whatever its state and
while a question is open on it, which no run on the ticket precedes; its answer may `settle` the
open questions what ended answered), and
their answer's `tree` operations and `done` are carried out by Symphony; every turn on a ticket with
sub-tickets, whatever its junction, reads one form that adds, rewrites, cancels, stops, reorders
and sets the dependencies of the sub-tickets that have not ended and writes the parent's plan again
without listing them; on a ticket with no sub-tickets and no pull request the same form splits it, a
plan of shape `split` with one `add` for each part, which Symphony MUST carry out in the turn as it
does Grooming's; a sub-ticket given under the `key` of one the plan holds MUST NOT become a second
ticket: it replaces one not filed yet, and is a new ask for one that is filed; the sub-tickets not
filed yet that an answer giving new ones leaves out are dropped; an answer with an operation
Symphony can't read, or a `split` that creates no sub-ticket, MUST go back to the Conductor with no part of it carried out; a ticket MUST NOT be moved
to `Waiting on sub-tickets` while it has no sub-ticket or its split is half made, and one there with
no sub-ticket and nothing merged MUST NOT close by itself; what Symphony refused or did not carry out of an answer reaches the next
turn in its facts (`earlier_tries`): `docs/configuration.md`, The tree),
`conductor.steer` (machine only: guidance the Conductor's watch, or Symphony itself, gave a running run, under that run's
`run_id`, with its `text`, `when` it asked for it, `next_turn`, `now` or `stop`, the `trigger` that
made it look, the `plan_version` a coding run works from once it read it (a steer that tells a run a new version MUST
carry its summary and every check uncut, and its text whole or, when it is too long, the words that send the run to
`ticket_plan` for it) and how and when it was `delivered`, or why it never was, `undelivered`;
`conductor.watch` in `docs/configuration.md`),
`ask.recorded` (the machine's or a person's: what a person asked for, word for word and never
rewritten, with its `source`, `linear`, `message` or `parent`, and the parent ticket or message it
came `from`), `plan.written` (machine only: one version of a groomed ticket's plan, with its
`version`, the `reason` it was written and `by` what, its `shape`, `single` or `split`, the `layers`
it touches (none or more of `screen`, `gallery`, `api`, `logic`, `config`, `tests`, `tooling`,
`docs`; a name outside them is dropped and never refuses the plan), a `summary` for a person, the plan's `text` for agents, its `checks`, each with an `id`
that is its alone across versions (a new check gets an id no version used, and a check whose
statement or type a version changed counts only the proofs and waivers recorded after that version; a check
that keeps its id and `type` keeps every field a version leaves out of it, except that one whose
statement changed says again what proves it, its `action` and `expect` or its `search`; its `id` and
`type` alone keep it whole), a `kind`, `outcome` or `evidence` (`qa` in a plan written before checks had types), a `statement`, its `type`, `test`, `qa_step`, `design_match` or `removed`, and its
`proof`, which the type fixes (`test`, `qa`, `design`, `search`; `attached` in a plan written before types), and for a `qa_step` the map's client it drives (`part`) and its `platform`, its `size` and, for a split, its `sub_tickets`; the parts of the map it touches (`parts`, at most 30; asked for only against a map that places changes and Symphony can read: a refused manifest holds the repository's runs at the dispatch gate, never its plans) and its `limits`, what it states cannot be proved before its delivery and `because` of what, shown with the plan and waited on by nothing (a version that leaves either out keeps the ones before); the
newest one is the ticket's plan, and a ticket is groomed exactly when it holds one), `check.proved`
(any run's, or the machine's: a check of the current plan proved by one test or several (`tests`, each a `file` and a `name`, the first of them also as `test`), QA, the design,
something attached or, the machine's, a search that found nothing, recorded once per check and head and refused for an id the plan does not hold),
`check.reopened` (machine only: a proved check whose proof Symphony found not to hold, with the
`reason`, `test_not_found`, `attachment_removed`,
`nothing_attached` or `found_again` (`skipped`, `never_ran` and `failed` are still read in events from
before 2026-12-24), and its `text`; only the proofs recorded after it count, so the check is open
again until it is proved anew),
`check.waived` (machine only: a check nobody has to prove any more, and why; an `outcome` check is
waived only by the person's own decision, and a plan version may reword one only after a new ask
and remove one only after a new ask or when the Conductor writes it outside Grooming with a reason
of its own, for an outcome nothing inside the ticket's life can prove: on a ticket with sub-tickets
at any turn, and on one without at the turns that may waive a check),
`check.waiver_requested` (a coding run's: it asks the Conductor to waive an open check its own work
proves, and why), `check.waiver_refused` (machine only: the Conductor's refusal of the request
`request_id`, its `reason` what the run should do instead) and `check.waiver_unanswered` (machine
only: the Conductor gave the request no answer, its `cause` `turn_failed` or `watch_off`),
`conductor.intervention` (machine only: what the Conductor of another ticket did to this one,
`stopped`, `replanned`, `canceled`, `replaced` or `added`, and why),
`design.stored` (machine only: the design files attached to the ticket in Linear, its HTML screens
and images, kept in the artifact store when Symphony filed it, each with its title, extension and
artifact; the ticket's runs are given them among its attached files),
`files.attached` (a person's only: a file or folder attached to the ticket through the control API, its
`name`, what it is for (`about`) and its files, each with its `path`, artifact and size; the newest of a
name is the one the next run is given) and
`note` (which may carry a `tag` its writer gives it: `discovery`, something a run found that is not its
own to solve, or `base_fault`, a fault of the base branch). `GET /api/v1/events` reads every ticket's events, and
Symphony's own stream, newest first, with the notable rule set (`docs/control-api.md`).

The infrastructure module (`lib/symphony_elixir/infrastructure/README.md`) records each of its writes as
an `infrastructure.*` event (machine only: an account added or removed, an account's credential checked
by its driver with the result and the reason of a refusal, an enrolment token minted, a host
enrolled, an environment saved as a new revision, deployed, rolled back or removed, a secret put) on a stream of its own in the same store,
which belongs to no ticket and of which the Journal reads two types alone: the GitHub runners that keep failing on a host and a
GitHub job not run again. Their payloads carry ids and names, never
a secret's value.

A version of a repository without its images says why from what GitHub delivered of the workflow runs on it: of the workflow the
manifest's `deploy.workflow` names, or of every one when it names none.

Where a repository runs is an environment that module keeps: made from the `deploy` block of the repository's manifest,
on a host a person picks, with a memory limit for each service and an address for each of its web apps. A service that needs
`file-storage` is given an S3-compatible store of the environment's own: its address, region and bucket in plain variables, its keys in
files, never in the rendered project. Its size limit MAY grow and MUST NOT shrink below what the live version has, and a deploy or a move
that needs it MUST be refused, with why, for a host whose agent does not say it can hold it or has not the disk. Symphony MUST NOT
deploy, roll back or remove one by itself, and no agent has a tool for it. A secret the manifest names for a service is set by a
person for each environment, before a deploy; Symphony MUST NOT deploy while one is missing, MUST NOT answer or record its
value, and gives its name no meaning. What an environment was promised of its host's
memory is taken from the host's run slots from the moment the environment is saved.

Symphony's public address (where GitHub's and Linear's webhooks arrive and hosts enrol) is state the
infrastructure module keeps, never a `symphony.yml` key: Tailscale Funnel on the Mac, or a Cloudflare
named tunnel and proxied CNAME Symphony makes through the API and runs `cloudflared` for. A switch
brings the new address up and checks it from outside before it moves the webhooks and the hosts and
takes the old one down; a failed check moves nothing and says the cause it found. Enrolled hosts are
sent the new agent channel (`agent.address` on their command stream) and the old address stays up
until each has connected at the new name, and every remote run that reports to it has ended; a host
that doesn't move is named on it. A Funnel turned on by
hand before Symphony kept an address is adopted at start as the active one. Each step is an
`infrastructure.address_*` event. `GET /api/v1/infrastructure/address` reads it and
`POST /api/v1/control/infrastructure/address` switches it (the module's README, "Symphony's address").

Its secrets are kept in one encrypted file whose key is in the macOS Keychain on a Mac and in a 0600
file beside it on any other machine; `SYMPHONY_SECRETS_KEY_SOURCE` (`keychain` or `file`) overrides
the choice at boot. A key is made only while no secrets file exists: a file whose key is gone is never
given a new one, and every secret call answers that its key is missing. A refusal is always answered
with a plain sentence, never the reason term behind it.

A run's steps are `step.started` and `step.completed`, each naming the step (`step_id`, `title`)
and its `mode`: `machine` (a `command` Symphony runs), `orchestrated` (an agent turn Symphony drives
from a `prompt_ref`) or `delegated` (work the agent does and reports). Symphony records machine and
orchestrated steps; an agent records only delegated ones. `step.completed` carries the `outcome`:
`passed`; `failed`, which must name the step the run goes back to (`returns_to`, with its title in
`returns_to_title`); `paused`, which must name the Question it waits on (`question_id`), an open
Question this run asked (any other id is refused: ask first, then end the step with the id the
question tool returned); `skipped`,
which must say why (`reason`); and `duration_ms`. Each of those fields is refused on any other
outcome. A machine step's output is an artifact of kind `step_output` on its `step.completed`, served
like any other artifact. An agent step's `step.completed` carries the step's slice of the session
transcript as a `transcript` artifact (`.ndjson`, one line per entry: what the agent said, each tool
call with its arguments summarised and its tool and file as fields, each result's first lines with
its duration; a note is kept whole), cut at whole entries
so a session's slices concatenated are its whole transcript; an end the agent recorded mid-turn gets
it once the turn is over. While a run is live, the ticket read's `running` says the step it is on
(`current_step`) and the run's lines from the session stream (`recent_lines`, all the stream holds):
that step's while one is open, else the lines since the run's last step completed, or the whole
stream's for a run that walks no steps (a QA or Code Review run). There is no `step.skipped`: a skip is `step.completed` with `outcome:
skipped`. A `question.answered` naming the question a paused step waits on resumes that step.

A step is drawn with one word. A stepped QA pass's check step (a walk, a design check or
a recheck) records `outcome: passed` once it ran to an answer Symphony takes, and what it judged in
`result.status` (`pass`, `fail`, `blocked`); such a step is drawn, on the ticket page, in the
Conductor's `steps` and `attempts` blocks and in the Conductor's facts, with what it judged: `passed`,
`failed` or `blocked`. That it ran stays a fact of the event, not the word shown, and a judged
failure does not stop the run. Every other step (a machine step, a step without a result, one that
ended `failed`, `paused` or `skipped`) is drawn with its outcome. The word is read from the event as
recorded, so events written before it existed draw the same way without a migration. When the
review overrules a check's judgement, the check keeps what it judged and the verdict's summary says
which step was overruled and why. Each
outcome renders one line ("Build failed after 4 min: back to writing the code", "Tests passed in 2
min", "Paused on your answer", "Checks skipped: no Elixir changed"), and while a run is under way
its group's line names the step it is on.

Before a Code Review, QA or landing run, and a rework on a kept workspace, one rule
(`SymphonyElixir.WorkspaceSync`) stands the workspace on the newest known head of the ticket's PR. It
compares the workspace's `HEAD`, the PR's head on GitHub (`refs/pull/<number>/head`) and the
unpushed head the ticket's newest run recorded when it ended (`run.ended`'s `unpushed_head`); the
head every other one is an ancestor of wins. Equal heads change nothing; a newer PR head resets the
workspace to it; a newer workspace head is pushed to the PR's branch first; a newer recorded head
is restored and pushed. A workspace with uncommitted or untracked files, or whose heads diverge, is
never reset: a review, QA or landing run is blocked naming the work, and a rework falls back to the
base-ref reset that keeps it under `refs/symphony/orphaned/`.

A local worktree workspace made again (Symphony removed it, its folder was deleted by hand, the
ticket's last run was on another host) starts on the newest known head of the ticket's branch
(`SymphonyElixir.WorkspaceRebuild`), by the same ancestor rule: the open PR's head, the branch's
head on `origin`, the newest run's recorded unpushed head and the ticket's local branch in the
source repository, with the pushed one winning when they diverge. A local branch head the chosen
head doesn't hold is kept under `refs/symphony/orphaned/<sha>` before the worktree moves the branch.
The configured base branch is the start only when none exists; what came before the ticket's last
Restart never counts, and the first workspace after a Restart is no rebuild. Why is read from what
was recorded since the ticket's previous run started: a `workspace.removed` event, else a previous
run on another host, else a folder removed by hand. The choice is recorded as a
`workspace.rebuilt` event naming why, the heads compared and the one chosen.

The four pause types are machine-written, one per change of a ticket's pause (the one answer to why
a ticket is not moving; decided only by `SymphonyElixir.Pauses`): `pause.set` for its first reason
("Paused: waiting for your answer"), `pause.reason_added` for each further one ("Also paused:
waiting for TP-1194 to finish"), `pause.reason_cleared` for a reason cleared while others remain,
and `pause.cleared` ("Moving again") when none is left, naming the reasons it cleared. A reason event
carries the reason's kind (`question`, `ticket`, `build`, `person`, `environment`), its one line of
plain words (at most 300 characters) and what it waits on (a question's id, a ticket's identifier
such as `TP-1194`, a Symphony release's version such as `0.0.1.731` or a pull request, the
Director's `unblock` or `restart`, a named condition). The event is validated before the ticket's
record changes: a reason or a time the ledger would refuse leaves the pause as it was. Setting a
reason the pause already holds (same kind, same `waits_on`) records nothing. A pause is read,
changed and written in one store transaction that holds its lock, and a ticket's event is appended
in that same transaction: concurrent writers never lose each other's reasons, the pause never
changes without its event, and the events follow the order the changes were written in. The live
channel's notice of the event goes out once the transaction commits.
A repository's, a provider's or Symphony's own pause is kept in the store by subject; a
repository's and a provider's record no event.

A repository's pause stops dispatch for that repository alone. The Director's Pause of a repository
(`POST /api/v1/control/repos/<repo_key>/pause`) sets a `person` reason that waits on `unblock`, its
line the given reason cut to 300 characters (`You paused this repository` without one); its Resume
(`POST /api/v1/control/repos/<repo_key>/resume`) clears it and asks for a tick. While it holds,
every candidate of the repository is skipped, first of its gates, with `the repository is paused by
you since <time>: <reason>`, and a ticket whose run ends is not dispatched again: its claim is
released and the next poll lists it with that line. Its tickets keep their states, and the PR
watcher keeps watching its pull requests (landing an approved one is not a dispatch). The state
payload lists each configured repository under `repositories` with its pause, and a ticket's
payload carries `repository_paused`; every repository paused is not Symphony's pause, and the
payload's `all_repositories_paused` says it apart.

A provider's pause (subject `{:provider, <provider>}`, any provider some harness reaches) stops new
runs on that provider alone. The Director's Pause of a provider
(`POST /api/v1/control/providers/<provider>/pause`, no reason) sets a `person` reason that waits on
`unblock`, its line `You paused <name>` (`You paused Anthropic`); its Resume
(`POST /api/v1/control/providers/<provider>/resume`) clears it. An unknown provider is refused with
404 `provider_not_found`, naming it. While it holds, a paused provider is one more reason a run's
candidate cannot take a run, as a usage limit that holds the provider is: a new run starts on the
first fallback of its run kind whose provider can take it, and a continuation stays on its own
choice. A run with no such candidate waits, as under a reached usage limit (landing runs
included): a candidate is skipped with rule `provider_pause`, naming the `provider`
(`you paused Anthropic, and no fallback of its run can take it`), and a retry or continuation keeps
its claim and attempt with no timer. Its situation is `waiting_for_provider` ("Waiting: you paused
Anthropic"). A retry that waits for a slot keeps its attempt and claim the same way when its provider
is paused. An operator's PR run (`dispatch_pr`) on a paused provider is refused with
`{:provider_paused, provider}`, 409 `provider_paused` on the control API, as a usage limit refuses it.
A run that works on the provider goes on. Resume sends each retry the pause held on at
once and asks for a tick, so the waiting tickets start without waiting for a poll. The pause is kept
in the run store, so it survives a restart.

Symphony's own pause is the operator pause: the one answer to why Symphony is not dispatching. It
shows only at the app level (the state payload's `pause`), never on a ticket page; a candidate the
paused pass skips gives one line per reason that stops dispatch, worded by its kind from the same
reasons the payload's `pause` lists: `dispatch is paused: updating to v<version>` for an update's,
`dispatch is paused by the operator` (then `: <reason>` when the Director gave one) for theirs,
joined by `; `. The log line names the kind too (`Dispatch pause active kind=build reason=...`).

- The Director's Pause (`POST /api/v1/control/pause`) sets a `person` reason that waits on
  `unblock`, its line the given reason cut to 300 characters (`You paused Symphony` without one).
  The menu bar app's update pause (reason `updating to v<version>`) sets a `build` reason that waits
  on that version instead. Resume (`POST /api/v1/control/resume`) clears both. Either MUST refuse a call that
  names a ticket, a repository or a scope (`422`): it is for the whole of Symphony. A pause holding
  neither answers `409` `nothing_to_resume` with its reasons and lifts nothing. Resume with `kind`
  (`build` and its `version`, or `person`) lifts that one reason and keeps the others: after an
  update, a rollback or a failed launch the menu bar app lifts only its own update's `build` reason,
  so a pause the Director set meanwhile keeps dispatch paused.
- A Symphony that starts on the version a `build` reason waits on, or a later one, clears that
  reason, so the pause of a finished update lifts by itself.
- An update the menu bar app has ready (`POST /api/v1/control/update_ready` with its `version`,
  sent once the release is downloaded and verified) does not pause dispatch: Symphony keeps
  dispatching and picks the moment itself (`SymphonyElixir.UpdateWindow`). It checks when a run
  ends, before the freed slot is refilled, and at each poll. The first moment no agent run is active
  (a run between turns does not count, as for the drain), it sets the update's `build` reason itself
  (`set_by` Symphony); the app then stops Symphony and swaps, so the pause lasts only the restart.
  When runs never leave such a moment, after 15 minutes ready it holds dispatch so one forms, but
  only once no active run began less than 3 minutes earlier. A hold lasts at most 10 minutes: with
  runs still active it is lifted and the 15 minutes start again; with none left (the app never came
  for it) the update is called off, and the app arms it again. These numbers are fixed and do not
  depend on how many builds were published: a newer version ready while the update waits or holds
  replaces the one ready, keeps the time already waited, and moves the hold's reason to the new
  version, so several builds in a row cost one hold. The update ready is kept in memory and reported
  as the state payload's `update_window` (`version`, `phase` `waiting` or `holding`, `ready_at`,
  `holding_since`). Resume with `kind` `build` for its version calls it off; the Director's plain
  Resume during a hold sends it back to waiting. A Director's Pause still holds dispatch, and an
  update ready under it swaps as soon as no run is active.
- An update's `build` reason holds ticket runs alone: Conductor turns (replies to a person's
  messages, the turns on a ticket's sub-tickets and at the end of a review) keep starting and
  answering under it, in the update's hold as in its pause, and they never count as agent runs when
  Symphony looks for a moment with none active. Any other reason (the Director's Pause, a
  repository's) still holds them.
- Symphony is never stopped for an update or a restart while a Conductor turn is mid-run
  (`SymphonyElixir.ConductorGate`). Once dispatch is paused and no agent run is active, the menu
  bar app asks for the handover (`POST /api/v1/control/handover`) and stops Symphony only once it
  is given, in every update mode and for a plain Restart. The check and the close are one step of
  the gate, which every Conductor turn enters as it starts: with no turn running the handover is
  given and from then on no turn starts (one due waits, still owed, and runs first thing after the
  restart); with turns running the app is told how many (`409` `conductor_running`, and
  `conductor_runs` in the state payload and the drain) and asks again at its next poll. Turns keep
  starting for 2 minutes from the first ask that finds one; after that none starts, so the turns
  running end and a gap forms even when they overlap, and the wait is bounded by 2 minutes plus a
  turn's own time limit. A gate given the handover opens again when dispatch is resumed, and after
  5 minutes with Symphony still up; a wait no one asked about for 1 minute is dropped. Update Now
  Anyway stays the person's choice and stops Symphony at once.
- A run Symphony's restart stopped goes on after it from where it stopped
  (`SymphonyElixir.PhaseSteps.restart_point/2`), for an update's restart in every mode, a plain
  Restart and Update Now Anyway alike. Symphony's start ends each run still running with the
  restart's error (`SymphonyElixir.RunStore.restart_error/0`); the ticket's next run of the same
  phase reads the ticket's newest step event, with no move of the ticket since, and when it is that
  run's, goes on: at a step that started and did not end (an agent step in the interrupted turn's
  session, resumed by its id kept on the run's record, so its conversation goes on; a machine step
  runs again), or at the step after one that ended (the step a failed machine step fails to, with
  its kept output and the base branch merged in since the failure; the step a failed agent step returns to). The turn's prompt says Symphony
  restarted. What is kept: the workspace and its changes, every step that ended (none runs again),
  and the session's conversation when the agent can resume it (Claude, opencode); a session that
  can't be resumed is replaced, once, by a new session at the same step with the ticket's history.
  A turn stopped mid-way by Update Now Anyway goes on the same way from its last step event.
- A stepped QA pass (`SymphonyElixir.QaAgent.Steps`: Plan the pass, Walk a step N, Design check,
  Wide pass, Review and verdict, with machine steps between them) is active for an update only while
  a step is in flight. At each boundary between two steps it asks the orchestrator to begin the next
  one: while it waits there it counts as a run between turns, so an update waiting for its moment
  may take it, and it begins its next step at once unless an update's `build` reason holds dispatch
  (its pause, or the hold above); then the next step waits until that reason lifts, and Symphony
  restarts at the boundary. While the update still waits behind other runs, the pass goes on; a
  person's own Pause does not stop a pass between its steps. The age rule judges a pass by the start
  of its step in flight, not of the pass, so a long pass never keeps the hold from starting; the
  update waits behind a pass at most for the step in flight. A recheck round (the launch again, its
  rechecks, the quit and the evidence) is one piece, with a boundary before and after it.
- At each boundary the pass keeps where it stands in the run store: its list as walked so far, the
  step it goes on at, each finished step's result and answer (the plan, the walk results, the design
  check), its sessions and tokens; its evidence folder is the ticket's, so it stays. A new pass of
  the ticket on the same commit and list, whose last run Symphony's restart ended (an update's restart in every mode, a plain Restart, Update Now Anyway), goes on at that
  step with those results and evidence, and its findings ledger is the ticket's as before; no step
  that ended is walked again. The app under test was gone with its QA session, so when the next step
  drives it the build and launch steps run again first. A step a person interrupted mid-way with
  Update Now Anyway was not finished, so it alone runs again. A pass that ends forgets what it kept,
  and one that finds no such record starts its list from the top.
- Each usage-limit hold (Sections 8.4.1 and 8.4.2) is an `environment` reason waiting on condition
  `usage_limit:<provider>:<scope>`, its line the hold's (`Claude's 5-hour limit until 14:30 UTC-3`,
  its local time naming its zone): set with the hold, its line refreshed when the hold changes,
  cleared when the hold ends. It holds only the runs its hold covers; only a `person` or `build`
  reason stops all dispatch. Resume with the reason's `condition` is Try Now: a paused hold starts
  its canary at once, as at its resume time, and the provider's answer clears it or pauses it again
  on its latest reset (`Claude's 5-hour limit is still on, until …`).
- Every dispatch check reads the pause from the store, so it is in force across restarts. At start,
  before the first poll tick, the operator pause's old store row, which the release before wrote,
  is moved onto Symphony's pause (an `updating to v…` row as a `build` reason) and deleted, whether
  or not the pause backfill already ran.
- The pause stops dispatching runs and nothing else: polling, webhooks, the PR watcher's
  observations, reconciliation, the control API and runs already in flight go on. It is a known
  state, not a failure: a retry that comes due while a `person` or `build` reason holds is not
  dispatched and not rescheduled. It keeps its attempt, error and due time, its ticket is listed
  under `dispatch_skipped` with the pause's line instead of under `retrying`, and nothing is
  written. A retry already read again when the pause was set waits for a slot with its attempt.
  Once no such reason is left, Resume, or the first poll after the lift, sends every held retry
  on at once, dispatched in the usual slots with the attempt it had.

The four question types are machine-written, one per change of a question to a person on a ticket
(kept on the ticket's record; written only by `SymphonyElixir.Questions`), each naming the question
by `question_id`: `question.asked` ("Asked you: <title>") with the question as asked, its options
and who asked it; `question.answered` ("You answered: <option or first words>") with the answer as
given, the option it picked and its scope (`run`, `ticket` or `always`); `question.withdrawn`
("Question withdrawn: <reason>") with the reason; `question.reopened` ("You took back your answer:
<title>") when the Director's Undo takes an answer back, after which the question is open again,
pauses the ticket again, and its next answer is a new `question.answered`. A question is checked against the decision-writing
standard before anything is written. Asking pauses the ticket with a `question` reason naming the
question; answering or withdrawing clears that reason only. The question, that change to the
ticket's pause and the events of both are written in one store transaction that holds the record's
lock, so the ticket is paused on a question exactly while it is open. An open question with the
same title and text is not asked twice, and asking it again writes nothing. The `decision.*` types
stay for the writer that has not moved over.
Symphony withdraws an open question nobody needs any more, with the reason in plain words, once
what it belonged to ends: a Restart (every question), a move to `Backlog` (the questions a run
asked), a `run.ended` whose run asked it once the ticket is in another phase than the one the run
started in, a merge settled, a move into a terminal state (every question). A question Symphony, a
rule or a person asked (a merge confirmation, protected files) is about the ticket itself and
outlives any run, and so does a question that holds the ticket: one a request comment shows (a run's
`linear_request_human_action`, such as a protected-path authorization), or one the Director's
Unblock answers (a run's block report, a dispatch loop). The run ended
because it asked, so its ending never withdraws it. Each `question.withdrawn` records its `cause`:
`ticket_moved`, `restarted`, `hold_cleared`, `superseded`, `superseded_by_move` (the merge of a moved ticket's records), or `run_ended` for a question that holds
nothing. A question Unblock answers is decided by Unblock or Restart, unless the ticket merged or
reached a terminal state. Its request gets the `## Action withdrawn` reply, as
`linear_withdraw_human_action` makes it.
Nothing asks a question this way yet.

A question may also be asked on Symphony itself or on a repository, for a decision no ticket carries
(a release build of `main` cancelled a third time, or failed, with no held ticket waiting on it). It
is the same question with the same four events, recorded on that subject's own event stream (kept
apart from every ticket's), and the same pause binding: while open it puts a `question` reason on
Symphony's pause (which stops no dispatch) or the repository's (which holds that repository's
dispatch). No Linear comment or label shows it; the Inbox lists it with no ticket, and the
operator's `decide` answers it by its `question_id` alone.

A run that failed says why in one plain sentence of at most 140 characters, its `run.ended` exit
`failed (<sentence>)` and its run record's `error` the sentence itself
(`SymphonyElixir.ErrorSentence`): "The runner on symphony-host stopped before it reported, with
exit status 1." It holds no ids, no code terms and no JSON; a reason with no sentence of its own reads
as a generic one. The raw reason stays in the log, and a host run's full error on its
`run.finished`, whose `ended_because` and `runner_status` (Symphony's alone to write, but for `symphony_unreachable`, section 10.0.1) say why
Symphony ended a run its runner could not end and how that runner ended. Every other error Symphony
stores or shows (a retry's, a check's, a poller's, a Director move's or an API error's message)
reads the same way: what failed, then why, each a plain sentence ("Symphony could not start the
run. A GitHub command failed."). The Director's run badge reads the exit's outcome alone
("Failed"), and the run's meta line its sentence.

A `run.ended` names the run's transcript: a copy kept in the artifact store (Section 4.1.12) as
kind `transcript`, its id both in the event's `artifacts` and in `payload.transcript`. The
transcript is the path the run reported, when it reported one; otherwise, for a Claude Code run on
the local host, `~/.claude/projects/<the run's working directory, every character other than a
letter or a digit as "-">/<session id>.jsonl`, when that file exists, else the one
`<session id>.jsonl` any folder there holds: a QA pass runs its session in a worktree of its own.
A Code Review or QA run, which starts its agent itself, has one when its run profile's harness is
`claude`. That folder is a sensitive
path, so only a `.jsonl` file under it is ingested; a reported path anywhere else is ignored and
logged. A Codex run, a run on an SSH worker and a run with no session id have none. The copy is
made in a task the orchestrator does not wait for, and the event keeps the time the run ended. A
transcript over the size cap is kept in several artifacts, cut between entries, all in the event's
`artifacts` in order and the first in `payload.transcript`; an entry too large for one by itself, or that
is no text, is replaced by an entry that says its size and why. A transcript the store refuses all the same
(not JSON lines, gone) leaves the event without one, logged once, and a note on the ticket says why; the run
still records exactly one `run.ended`.

A run on a host has the same, whatever its kind and however it ended: its runner sends each session the run
was in, whole, before it reports the run's end, as an `agent.event` of kind `transcript` whose artifact is the
session file (`data`: `session_id`, `run_ids`, `part`, `parts`), the run's secrets taken out of it as out of
any report. Symphony puts those artifacts on the `run.ended` of the runs the event names that reported
that session themselves, whichever of the two is written first; `payload.transcript` stays empty for them. A
session over 90% of the size cap goes in several artifacts, cut between entries; an entry too large for one
by itself is replaced by an entry that says its size and why it is left out. A session that cannot be sent is a
note on the ticket with why. A walk that crashed, or that its runner killed as it did not stop in time, has its
sessions sent by the runner before the run's end. The sessions of a run whose runner was gone before it could
send them are kept from wherever they are:

- from the run's saved work, which Symphony holds: as the run's end is applied, and before a save is removed (by a
  newer one, the ticket's end or Start over), a session file in it that Symphony was not sent whole goes on the ticket in
  the same parts and events, without the values of the repository's secrets Symphony keeps. A save whose session
  can't be put there stays, and is tried again at the next of those moments;
- from the sandbox that holds them, by the ticket's next run there, or by a run that saves its work
  (`unsent_sessions` of the run spec's context). When the ticket ended, a sandbox its host lists that may hold one is
  sent such a run first, and is removed at that run's end; while the host has no place for it, each report of the host
  asks again.

A session that a removed sandbox held all the same (that run did not find it, Start over, a VM a person deleted) MUST be
named by a note on the ticket.

On a host a pass works in the ticket's own clone, and writes nothing there. Every file of it (the
pictures and reports of the QA tools, the Gallery pictures to judge, what its agents write, the files
the app is given to open) goes to the pass's evidence folder, one per ticket, beside the clone in the
sandbox user's home, where the sandbox user, the agent's own tools and, on a macOS host, the desktop
user's app reach it. The prompts name the folder by a placeholder the runner fills. A pass starts with
it empty; only a pass that goes on after a lost or restarted run keeps it. The folder MUST be removed
when the pass ended, once its files are on the ticket; a run that was stopped or lost, or that a usage
limit ended, leaves it for the pass that goes on. What an app prints is written beside that folder, not
in it, since an app may print its secrets, and is removed however the pass ended.

Nothing a run on a host sends Symphony may carry the value of a secret its manifest names. The values
MUST be taken out of every request to the Run API in the one place that sends them, whatever the
request: reports with their artifacts, a tool's arguments with the files it attaches, questions. Only the
identifiers Symphony matches (ids, enums, the names of files, tests, steps and commits) go as they are.
A text MUST NOT be cut inside a value. The start or end of one that another cut left (a tool's own), of
16 bytes or more, MUST be taken out at the text's ends and beside an ellipsis. What stands in a value's place
MUST NOT be longer than the value, so a text at its limit stays within it. Each line of a value of several lines is looked for on its own. A file that
is not text and holds a value MUST be refused, with why on the ticket, never rewritten. A secret whose
value is under 6 bytes is not looked for: the run MUST name it on the ticket before it starts anything.
A value that was encoded, compressed or drawn in a picture is not found, and what the run pushes to the
repository is not searched. The end of the runner's own output, which its host reports when it ends, MUST have
the values taken out by the host's agent.

A QA pass keeps its files and records what it found. The picture, tree and report of each QA tool are
put in the artifact store as they are made, and every file an answer or the verdict names as evidence
before the folder goes, with each file it uploaded with `linear_attach_file` (the upload's URL kept as
the artifact's `linear_url` projection) and, for a Claude Code session, its transcript, located as for
a `run.ended` with the clone as the working directory. A file that could not be kept (gone, a symlink,
one over the size cap, one that did not come back from the host) is named on the ticket with why. A
step's or finding's evidence entry names an artifact when it is the path the pass kept a file under
(by its path in the folder; a pass of an earlier build named it by a `qa-evidence/` path) or a Linear
URL of a file it uploaded; any other entry (a CI run's URL) names none and stays as written.
Before the pass's `verdict.recorded`, whatever its outcome, the QA run (`agent`, run kind `qa`)
writes one `evidence` per step that cites evidence, captioned `<step>: <status>` with the artifacts
its entries name and the step's answer as its `result` (its `status` and, as `actual`, what QA saw), and one for the transcript, captioned "QA session transcript", keyed
`evidence:<run_id>:<n>`; and, for a `fail`, one `finding.recorded` per finding (the failing steps
when it gives none), keyed `finding:<run_id>:<n>`: class `unclassified` and severity `unrated` until
findings are classified, the finding's line as `description` (at most 2,000 characters), its `step`,
`viewport` and `evidence` as given, and as `artifacts` the files its evidence names, or those of the
step it names when it cites none. A finding whose `step` and `viewport` (and class) match a resolved
finding's is recorded with `supersedes` naming that finding's resolution, which reopens it, one
report finding per resolution at most. For a `pass`, the machine writes one `finding.confirmed` per
finding resolved and awaiting QA, naming the finding, its resolution and the head the pass judged,
keyed by the resolution. Handling the same outcome again writes none of them twice. Keeping
the files or writing the events never changes the verdict or the ticket's next state; a failure is
logged.

A decision a person must make has one representation, whoever asks it: a Question,
`question.asked`, ended by `question.answered` or `question.withdrawn` naming its `question_id`
since its last `question.reopened`. The `decision.*` types are legacy: a ticket's history still
reads them (an older `decision.requested`, ended by the `decision.recorded` or `decision.withdrawn`
naming it), and no live writer records them. The `Needs Decision` label and the request comment are
the pause projector's projections of an open Question, never an event of their own; a write Linear
refuses is marked pending and applied again by the reconciler. A query with `open_decisions`
lists the requests no answer or withdrawal names; `open_findings` the findings QA has not confirmed
fixed. A finding is open once recorded; a `finding.resolved` naming it, with the head that fixes it,
resolves it, awaiting QA; a `finding.confirmed` naming that resolution confirms it, and a later event
whose `supersedes` names the resolution (QA's next `finding.recorded` on the same step) reopens it,
as the same finding seen again. A resolution of a finding the ticket does not hold, of one already
resolved, or with no head is refused with the reason.

At startup the ledger's backfill converts each ticket's history from before the stream existed,
once, in a task the startup does not wait for (a failure is logged). For every ticket record of
every repo it converts the snapshot's signals (through the same mapping as the live writes),
verdicts and dispatches, and the last 14 days of `run_stopped` and `director_move` audit records,
older than the ticket's first live event, into events keyed `backfill:<source>:<hash>` at their
original time, so the views above read what the snapshot held. A signal live writes record next to
a pause or a question (a held block, a dispatch loop or CI wait, an unblock, a decision request) is
a machine `note` naming it, as live; the pause backfill below records the pauses and questions. A
record from before the stream keeps the snapshot's fields (as its `legacy_history`) only until its
ticket is converted, and then drops them, so a store from before the stream upgraded straight to a
release whose record has no such fields still backfills first.
A record converted by an earlier release can still carry the fields after the marker, with events
the views can't read as the fields did: that release wrote a signal's note with no `signal`, a
signal a pause or a question mirrored as no event, every other signal with no `signal_details` and
a verdict with no `details`. On every start, such a record is reconciled before its fields are
dropped: each entry claims the event closest in time that says it, and the fields that event lacks
are added to its payload in place, the one write that touches a stored event, so no signal or
verdict reads twice. An entry no event says is appended at its own time, keyed
`backfill:reconciled:<source>:<hash>`: a signal as a machine `note` naming it, a verdict as its
`verdict.recorded`. A second handoff of one head stays the one attempt. A record whose reconcile
fails keeps its fields for the next start.
Each recorded decision becomes `decision.recorded` under its key, so an answer already recorded is
not recorded twice and the ticket's history shows every decision with its answer. Each
ticket's events are appended oldest first in one transaction and end with one note saying until when
the history was backfilled. A run store marker (`ticket_events_backfill_v1`) means a later start
converts nothing; it only reconciles a record still carrying the fields.

In the same task, right after it (and never before its marker is set), the pause backfill fills
each record's pause and questions once from the record alone, never Linear, reading the holds a
record stored before they were retired (the record's `holds` field is no longer read otherwise, and
dropped from a record as it is read). A Blocked hold becomes a pause reason by what it waits on: a dependency, a fix ticket or a
landing race waits on a `ticket` (one reason per identifier), an operator stop on a `person`, an
access need or a CI wait on the `environment` (named from the hold's reason), and a dispatch loop
or a missing handoff becomes a question Symphony asks ("Run it again", "Start it over from main",
"Keep it paused"). A Needs Decision hold's request becomes an open question with its `question`
reason, and each stored decision an answered question naming its `decision.recorded` event
(`legacy_event`). Each created pause reason and question records one event with
`source: "backfill"`. A converted record is marked (`pause_backfilled_at`); the operator's pause of
all dispatch becomes a pause on Symphony once (marker `pause_backfill_symphony_v1`; the start-up
move of the old row, above, sets the marker first, so this step finds it set). The last run's
summary (records read and converted, pauses and questions created, what it skipped and why) is in
`GET /api/v1/state` under `pause_backfill`.

A ticket has one record, keyed by its id alone; its repository is a field on the record, not part
of its key, and so are its events, which are keyed by the ticket. Every reader takes the ticket.
A writer that passes a repository (the route a new record opens under) writes the ticket's one
record, and a repository that disagrees with the record's is logged, never a second record. The
repo poll that returns a ticket is its route: a ticket that moved to another Linear project is
re-routed by that repo's poll, the same record moving with its questions, pause and events, and
every other read (a delivery, a by-id read) keeps the repository the record has.

A store moves off the old (repository, ticket) key once, on the first start of a release that
reads by ticket alone, from whichever release wrote it, so an upgrade needs no release in between.
The records a ticket was left with under more than one repository are merged into its one record
(`records_merged_v1` marker; an open question only another repository's record held is withdrawn
with the cause `superseded_by_move`, and the reconciler makes Linear follow; a store Symphony
0.0.1.792 already merged keeps that merge); the report (`records.merged`: when it ran, the tickets
checked and merged, each merge's ticket and the repositories folded into it) stays with the marker
and is shown in `GET /api/v1/state` under `records_merged`. A ticket whose only record is still on
the old key is written under its id, the events move onto the ticket (the record's repository's
copy of an event first, each event once, a straggler numbered after the last), the old table is
deleted and the step's marker (`ticket_pair_key_dropped_v1`) set, with the key's version marker
`ticket_index_v2`. A record from before the event stream keeps its signals, verdicts and dispatches
through this move for the ledger's backfill to convert.

The stream is read through `GET /api/v1/repos/<repo_key>/tickets/<issue_identifier>/events`
(Section 13.8.2). Each event a write adds (not a backfilled one, an idempotent no-op or a refused
write) is also announced, best-effort, on the live channel `GET /api/v1/stream` (Section 13.8.2), so
a reader learns at once that a ticket has something new; a failed announcement never fails the
write.

#### 4.1.12 Ticket Artifacts

The files an event points at (its `artifacts`: a QA pass's screenshots, a run's transcript) are
kept in a content-addressed store Symphony owns, `<state_root>/artifacts`, so they outlive the
worktree or session folder they were written in. An artifact's `id` is the lowercase hex sha256 of
its bytes; its file sits at `artifacts/<id[0,2]>/<id>` and is written under a temporary name in the
same folder and renamed, so no reader sees a partial file. One metadata row per id lives in the
durable run store:

- `id`, `mime`, `bytes` (the size), `label`, `kind` (`screenshot`, `transcript`, `log`, `report`,
  `diff`, `file` or `step_output`, a machine step's output), `repo_key`, `issue_id`, `run_id` and
  `captured_at`: the first ingest's.
- `references` (how many ingests) and `tickets` (every repo and issue that ingested the bytes).
- `projections` (where the file was published: `linear_url`), `expired` and `expired_at`.

An ingest names a source file and the ticket, run, label and kind. The source must be a regular
file, not a symlink, whose resolved path is under one of the folders an agent writes (by default
the repo's workspace root and the agent temp folders); anything else is refused before a byte is
read, because an agent chooses the source and Symphony runs outside the agent sandbox. A file over
the size cap (`ledger.artifact_max_bytes`, 50 MiB by default, read on each ingest) is refused. The mime comes from the bytes: PNG and JPEG by their magic bytes;
a UTF-8 `.jsonl` file whose first line is a JSON object is `application/x-ndjson`; UTF-8 `.md` is
`text/markdown`; UTF-8 `.txt` and `.log` are `text/plain`; anything else is
`application/octet-stream`. A `screenshot` that is not PNG or JPEG, or a `transcript` that is not
JSON lines, is refused.

The same bytes ingested again are the same file and row: `references` grows and `tickets` gains a
new ticket. Nothing removes an artifact's bytes: a ticket's history is immutable, so every
screenshot and transcript is kept for good. Asking for the path of an artifact whose file is gone
from the store anyway (a damaged disk, a hand edit) answers that it expired and marks the row so,
keeping the row and the events that name the id; the artifacts API answers 410 with the metadata.
Ingesting the same bytes again writes the file back and clears `expired`. An ingest and that check
of one id hold the row's lock while they touch its file, so they never interleave.

### 4.2 Stable Identifiers and Normalization Rules

- `Issue ID`
  - Use for tracker lookups and internal map keys.
- `Issue Identifier`
  - Use for human-readable logs and workspace naming.
- `Workspace Key`
  - Derive from `issue.identifier` by replacing any character not in `[A-Za-z0-9._-]` with `_`.
  - Use the sanitized value for the issue workspace directory name.
- `Repo Workspace Key`
  - Derive from `repo_key` with the same sanitization.
  - The Elixir implementation nests issue workspaces under `workspaces.root/<repo_key>/<issue_key>`.
- `Normalized Issue State`
  - Compare states after `lowercase`.
- `Session ID`
  - Compose from coding-agent `thread_id` and `turn_id` as `<thread_id>-<turn_id>`.

## 5. Configuration and Workflow Specification

The current Elixir implementation splits service configuration across two files:

- `symphony.yml` is the operator config. It is plain YAML and owns issue-source settings, polling,
  global workspace root/lifecycle settings, per-repo workspace population settings, how runs are
  executed (`execution`) and what each kind of run starts with (`runs`), dashboard settings, pull-request pollers, notification settings, gates,
  and the supervised `repositories:` list.
- `WORKFLOW.md` is repo-local policy. It is Markdown with optional YAML front matter and owns the
  issue prompt body plus optional mode-specific prompt branches in repo-local front matter.

### 5.1 File Discovery and Path Resolution

Operator config path precedence:

1. Explicit application/runtime setting (set by CLI `--config`).
2. Default: `symphony.yml` in the current process working directory.

Repo workflow path precedence:

1. The CLI does not accept a workflow path. The orchestrator resolves repo workflows from
   `symphony.yml` once it loads.
2. After `symphony.yml` loads, each repo workflow path is resolved from its `repositories:` entry.

Loader behavior:

- If `symphony.yml` cannot be read, return `missing_symphony_file`.
- If a repo workflow cannot be read, return `missing_workflow_file`.
- `repositories[].workflow` defaults to `WORKFLOW.md`. Absolute workflow paths are used directly.
  Relative workflow paths are resolved relative to the directory containing `symphony.yml`.
- `repositories[].workflow_source` selects what is read at that path. With `ref` (the default) and
  a workflow path inside a git checkout, the workflow is the file committed at that path on
  `origin/<base_branch>` (`origin/HEAD`, `origin/main`, then `origin/master` when no base branch
  is set), not the checkout's working tree. With `local`, or a path outside any git checkout, the
  file is read from disk. With `ref`, the file is also read from disk, with a warning, until the
  ref has been read once (for example a checkout with no `origin` remote or no resolvable base
  branch ref).
- The instruction files a workflow's `{% render "playbook" %}` line pulls in (Section 5.5) are read
  from the same place as the workflow: from the same ref with `ref`, and from disk next to the
  workflow file otherwise. With `ref`, the snapshot of the workflow holds the expanded text, so a
  change to an instruction file applies once it is on the ref, like a change to `WORKFLOW.md`.
- For a repo with `workspace.source`, `workflow` is a path inside the repository and is always read
  from the fetched ref of Symphony's own clone, which has no working tree.
- The application selects a primary repo as the one marked `default: true`, otherwise the first
  repo in `repositories:`.

Runtime selection:

- `Config.settings()` and no-repo fallback behavior use the primary repo.
- A routed issue MUST use its matched `repo_key` to select the repo workflow for prompt rendering
  and repo-local settings such as `hooks` and `verification`.
- Non-primary repo workflows are supervised and reloadable independently.

### 5.2 `symphony.yml` File Format

`symphony.yml` is plain YAML and MUST decode to a map/object. Empty files decode to an empty map,
but startup validation will fail unless required fields such as `repositories:` are supplied.

Top-level keys accepted by the Elixir implementation:

- `issues`
- `tickets`
- `repositories`
- `workspaces`
- `workers`
- `github`
- `execution`
- `runs`
- `code_review`
- `auto_review`
- `pull_requests`
- `verification`
- `dashboard`
- `issue_gate`
- `watchdog`
- `dependency_audit`
- `notifications`

Unknown top-level keys in `symphony.yml` are rejected. Pre-release aliases such as `tracker`,
`repos`, `workspace`, `pr_review`, `ci`, `quality_gate`, `review_agent`, `dependencies`,
`observability`, and `server` are also rejected with migration guidance. `agent`, the section
that `execution` and `runs` replaced, is rejected as an unknown key (`` unknown symphony.yml key
`agent` ``); a file that still has it is rewritten at start (Section 5.4.8d).

### 5.3 Repo `WORKFLOW.md` File Format

`WORKFLOW.md` is a Markdown file with OPTIONAL YAML front matter.

Parsing rules:

- If file starts with `---`, parse lines until the next `---` as YAML front matter.
- Remaining lines become the prompt body.
- If front matter is absent, treat the entire file as prompt body and use an empty config map.
- YAML front matter MUST decode to a map/object; non-map YAML is an error.
- Prompt body is trimmed before use.

Returned workflow object:

- `config`: normalized repo-local front matter map.
- `prompt_template`: trimmed Markdown body used for issue runs.

Allowed repo-local front matter keys:

- `hooks`
- `prompts`
- `push_check`
- `verification`
- `validation`
- `auto_review`, with only its `playbooks` key
- `human_actions`, with only its `enabled` key
- `playbook`, with `instructions`, `lockfile` and `partials` (Section 5.5). It shapes the prompt
  only and is not part of the returned `config`.

Unknown repo workflow keys, and `auto_review` keys other than `playbooks`, are rejected with an
error that directs the operator to move operator-owned configuration to `symphony.yml`. A key the
contract has removed and still tolerates MUST load without error and be dropped, so it never
reaches the runtime config: a front matter written for an earlier release keeps loading.

### 5.4 Config Schema

Unless explicitly called out as repo-local, fields in this section live in `symphony.yml` and become
part of the merged runtime config. Repo-local front matter contributes `hooks`, `push_check`,
`verification`, `auto_review.playbooks` and `human_actions.enabled` values to the runtime settings for that repo. Nested
repo-local maps are merged over the operator config so repos can override only their dev-server
command while inheriting process-wide verification defaults such as port allocation, or only one
playbook's settings while inheriting the operator's other playbooks.

#### 5.4.1 `repositories` (list)

Each entry under `repositories:` declares a repository supervised by this Symphony process. At least
one entry is required.

Fields:

- `key` (string)
  - REQUIRED.
  - Unique repo route name.
  - Surfaced as `repo_key` in run-store records, dashboard/API payloads, transcript URLs, and
    workspace paths.
- `workflow` (path string)
  - Default: `WORKFLOW.md`.
  - Resolved relative to the directory containing `symphony.yml`, unless absolute.
  - With `workspace.source`, it is a relative path inside the repository instead.
- `workflow_source` (string)
  - Default: `ref`. Allowed: `ref`, `local`.
  - `ref` reads the committed workflow from the fetched remote base branch; `local` reads the
    file from disk (workflow development override). See Section 5.1.
- `workspace` (object)
  - OPTIONAL per-repo workspace population settings.
  - `strategy` MAY be `clone` or `worktree`.
  - `repo` is REQUIRED when the effective strategy is `worktree`; it points at that repo's primary
    clone used for `git worktree add`.
  - `fetch_before_dispatch` controls whether the primary clone fetches `origin` before worktree
    creation.
  - Symphony runs one `git fetch` per repo at a time, keyed by the repo's git common dir so a
    worktree and its source checkout share the lock. That covers the full `git fetch origin`
    (worktree source, managed clone, or workflow checkout) and the targeted fetches of one branch
    or commit inside a worktree (a QA pass, the epic review, the `github_fetch_origin` agent
    tool). A full fetch asked for while another full fetch of the same
    repo runs or waits joins it and reuses its result; a targeted fetch waits its turn. A fetch
    that fails with `cannot lock ref` is retried once after a short delay. On a remote worker the
    dispatch script's `git fetch origin` is not locked, only retried once.
  - A host-side `git worktree add` for a dispatch takes the same per-repo lock, so the
    dispatches of one repo add their worktrees one at a time. A new branch made from a base ref
    is added with `--no-track`: no upstream config goes into the shared `.git/config`, whose
    lock parallel adds would otherwise race for (the loser exits 255, its branch made but no
    worktree). A failed add logs git's output. A host-side `git worktree remove` takes the lock
    too, whether it removes an issue workspace (with the branch delete after it) or the
    throwaway worktree of a QA pass. So does the `git worktree add --detach` of each throwaway
    worktree: a QA pass's checkouts of the PR head.
  - On a remote worker the dispatch script's `git worktree add` takes a per-repo lock on the
    worker host, in the repo's git common dir, so parallel dispatches to one remote repo add
    their worktrees one at a time. On a host with util-linux `flock` it is a kernel lock on the
    `symphony-worktree-add.flock` file, which the kernel drops when its holder exits however it
    dies. On a host without it (macOS) it is a `symphony-worktree-add.lock` directory holding
    the script's pid, and a lock whose holder process is gone is taken over. The script waits
    up to half the hook timeout (at least 1 second) for it, then fails with status 47 and
    `workspace_worktree_lock_timeout: <lock>`. It drops the lock after the add and on any exit
    or hangup.
  - Every git call Symphony makes runs SSH with keepalives, so a connection that stops answering
    is dropped after about a minute. A host-side `clone`, `fetch`, `pull`, `push` or `ls-remote` also has
    a wall-clock limit (`workspaces.git_network_timeout_ms`, 5 minutes by default; unset, the
    `:git_network_timeout_ms` application env applies first): at
    the limit Symphony stops git and the `ssh` it started, logs an error naming the repo and
    command, and the call fails with status 124, so the fetch lock passes to the next call. Each
    such call logs its status and duration.
  - `source` (string) OPTIONAL: a GitHub repository, as `owner/repo` or a github.com URL, that
    Symphony clones and manages itself instead of using a local checkout.
    - The clone lives at `<workspaces.clones_root>/<owner>/<repo>` and is made without a working
      tree. It MUST be readable and writable from the agent sandbox, because an agent worktree's
      `.git` points into it; the default root is outside every sandbox deny list.
    - Symphony clones over SSH (`git@github.com:<owner>/<repo>.git`) whatever URL form is given.
    - The clone is made at startup when missing (and again on the next dispatch if it disappears)
      and fetched before every dispatch when `fetch_before_dispatch` is on. Clone and fetch are
      serialized per clone, so concurrent dispatches for the same repo never race.
    - Agent worktrees and their `auto/<issue>` branches are created from the clone, as with
      `strategy: worktree`. Without `base_branch`, a fresh worktree branches off the fetched
      `origin/HEAD`.
    - The workflow is read from the clone's fetched ref (Section 5.1).
    - A clone or fetch failure fails that dispatch with an error naming the repo key; other repos
      are unaffected. A clone that cannot be made at the first startup stops startup, since the
      repo has no workflow to read yet.
    - The engineer's own checkout of the repo is never read or written.
- `route` (object)
  - OPTIONAL Linear selectors for this repo route.
  - `team`: Linear team key or team ID.
  - `projects`: Linear project names, slugs, or IDs.
  - `labels`: Linear label names. Per-repo route labels use AND semantics.
  - `assignee`: Linear user ID, email/name value supported by the implementation, or `me`.
- `default` (boolean)
  - Default: `false`.
  - At most one repo can be default.
  - The default repo acts as an explicit catch-all for otherwise unscoped routing and is also the
    primary repo when computing runtime settings.

Validation:

- Repo names MUST be unique, including after workspace path sanitization.
- `repositories:` MUST contain at least one entry.
- At most one repo may set `default: true`.
- With multiple repos, unscoped non-default repos are rejected.
- Identical match rules across repos are rejected.
- Ambiguous team catch-all routing is rejected unless the catch-all route is explicitly marked
  `default: true`.
- More than one default repo for the same team is rejected.
- With multiple repos, a global `workspaces.strategy: worktree` is invalid unless every repo
  provides an explicit `repositories[].workspace.strategy` override.
- `workspace.source` MUST be `owner/repo` or a github.com URL. It is rejected together with
  `workspace.repo`, `workspace.strategy: clone`, `workflow_source: local`, a `workflow` path outside
  the repository, or `workers.ssh_hosts`.

#### 5.4.2 `issues` (object)

Fields:

- `provider` (string)
  - REQUIRED for dispatch.
  - Current supported values: `linear`, `memory`
- `poll_interval_ms` (integer)
  - Default: `30000`
  - Changes SHOULD be re-applied at runtime and affect future tick scheduling without restart.
- `linear.endpoint` (string)
  - Default for `provider == "linear"`: `https://api.linear.app/graphql`
- `linear.api_key` (string)
  - MAY be a literal token or `$VAR_NAME`.
  - Canonical environment variable for `provider == "linear"`: `LINEAR_API_KEY`.
  - If `$VAR_NAME` resolves to an empty string, treat the key as missing.
- `linear.scope.project_slug` (string)
  - OPTIONAL when `provider == "linear"`.
- `linear.scope.team` (string)
  - OPTIONAL Linear team key or team ID.
- `linear.scope.labels` (list of strings)
  - OPTIONAL Linear label names. Candidate issue polling treats multiple labels
    with OR semantics.
- `linear.assignee` (string)
  - OPTIONAL Linear user ID, user match value, or `me` to resolve the current API viewer.
- `states.terminal` (list of strings)
  - Default: `Closed`, `Cancelled`, `Canceled`, `Duplicate`, `Done`

The active states, where a ticket gets runs, are not a setting: they are Symphony's flow, the same
for every install. They are `Todo`, `In Progress`, `Rework` and `Merging`, the waiting state
(`states.waiting_on_sub_issues`) and the phase states (`states.code_review`, `states.qa`,
`states.epic_review`, `states.ci_fix`). A `states.active` a previous release's config still sets is
removed from the file at load, with a note.

For Linear, at least one of `linear.scope.project_slug`, `linear.scope.team`, non-empty
`linear.scope.labels`, or repo-level route selectors is REQUIRED for dispatch.

Elixir implementation note: when `repositories` is configured, Linear candidate polling is performed per
repo with one server-side issue filter per repo. The service does not widen this into a team-union
query. Duplicate issue IDs across repo result sets are classified as conflicts and excluded from
dispatch. Repo-level route selectors are optional; a single unscoped repo, or an explicit default
repo, can rely on the issue-level Linear scope. At start every repo is polled once, back to back,
in configured order: startup is a trigger, not a timer. After that, repo polls are staggered across
the configured `issues.poll_interval_ms`, so the scheduler ticks roughly every
`interval_ms / repo_count` while each healthy repo is still polled once per full interval. Dispatch
stays empty until every repo cache has warmed once; after three consecutive cold failures for a repo,
that repo is treated as warmed with an empty result so healthy repos can keep dispatching.

#### 5.4.3 `workspaces` (object)

Fields:

- `root` (path string or `$VAR`)
  - Default: `<system-temp>/symphony_workspaces`
  - `~` is expanded.
  - Relative paths are expanded according to the host runtime's path rules; in the Elixir
    implementation this is relative to the current process working directory.
  - Workspace containment checks normalize paths to absolute paths before use.
  - For SSH workers, `root` SHOULD be an absolute path on the remote host; orchestrator-side remote
    path validation MUST reject relative and `~` roots because their expansion would occur on a
    different host.
- `clones_root` (path string)
  - Default: `~/.local/share/symphony/repos`.
  - Where Symphony keeps its clones of `repositories[].workspace.source` repos. It MUST stay outside
    the agent sandbox's denied paths (for example not under `~/Library/Application Support`).
- `strategy`, `repo`, `fetch_before_dispatch`
  - Defaults for `repositories[].workspace`.
  - Multi-repo configs SHOULD set worktree population under each repo instead of globally.
  - `strategy` defaults to `clone`; `fetch_before_dispatch` defaults to `true`.
- `git_network_timeout_ms` (positive integer)
  - Default: `300000`.
  - The wall-clock limit of each host-side git `clone`, `fetch`, `pull`, `push` or `ls-remote`.
- `cleanup` (object)
  - Optional workspace lifecycle guardrails.
  - `enabled` defaults to `true`.
  - `max_age_days` defaults to `14`; a local workspace older than this MAY be reclaimed only when
    its ticket has ended or no longer exists (the removal allow list, Section 9.1). An open
    ticket's workspace is kept however old it is, and so is one whose ticket could not be read.
  - `interval_ms` defaults to `3600000` and controls how often the running service scans for
    stale workspaces.
  - `min_free_bytes` is unset by default. When set to a positive integer, new dispatch SHOULD pause
    while `workspaces.root` free space is below that threshold or cannot be checked.
  - `orphan_action` defaults to `log`; supported values are `log`, `delete`, and `trash`.
  - `trash_dir` defaults to `.trash` and is interpreted under `workspaces.root`.
- `attachments.allowed_hosts` (list of hostnames)
  - Default: `["github.com"]`.
  - Used by scoped Linear attachment URL tools to allow exact HTTP(S) attachment hosts.
  - Hosts are trimmed, lowercased, deduplicated, and reset to the default when the normalized list is
    empty.
- `attachments.public_upload_extensions` (list of file extensions)
  - Default: `[".png", ".jpg", ".jpeg", ".gif", ".webp", ".svg", ".pdf"]`.
  - Used by scoped Linear file-upload tools when an explicit public upload is requested.
  - Extensions are trimmed, lowercased, normalized to include a leading `.`, deduplicated, and
    rejected if they contain path separators or control characters.
  - Elixir evidence: `lib/symphony_elixir/config/schema.ex` and
    `test/symphony_elixir/config_settings_test.exs`.

#### 5.4.4 `execution.permissions.filesystem.allow_read_paths` (list)

Fields:

- `allow_read_paths` (list of strings)
  - Default: `[]`.
  - Advanced escape hatch for exact sandbox path entries that should be subtracted from the shared
    default read-deny list when the implementation renders agent sandbox settings.
  - Empty, blank, duplicate, and non-string entries are normalized away by the Elixir implementation.
  - This MUST NOT override the Codex auth/config read denies for `~/.codex/auth.json`,
    `~/.codex/config.toml`, and `~/.codex/AGENTS.md`.
  - Elixir evidence: `lib/symphony_elixir/config/schema.ex`,
    `lib/symphony_elixir/agent_sandbox_config.ex`, and
    `test/symphony_elixir/agent_sandbox_config_test.exs`.

#### 5.4.5 `verification` (object)

Opt-in orchestration for UI verification runs that need a per-issue dev-server port.

Fields:

- `enabled` (boolean)
  - Default: `false`.
  - When false or omitted, no verification port allocation or dev-server supervision is active,
    and no agent run starts a dev server.
  
- `port_allocation.range` (two-integer list)
  - Default: `[4100, 4199]`, which leaves out Symphony's own API port.
  - The implementation allocates the first free port in the inclusive range for each dispatched
    issue: one no other allocation holds and nothing on the host already listens on.
  - The range is global to the Symphony process across all worker hosts. Operators using SSH worker
    pools should size the range for total verification-enabled concurrency, not per-host
    concurrency.
- `dev_server.build_cmd` (string, OPTIONAL)
  - Shell command run to completion in the same checkout before every `start_cmd`, to build what
    the dev server serves (for example an Elixir escript, since Mix can't run in the dev server's
    macOS sandbox). It receives the dev server's environment, without
    `SYMPHONY_VERIFICATION_SOCKET`.
  - It runs the checkout's build config, which the agent can change, so the implementation MUST
    run it in a sandbox no weaker than the agent's, never on the host: the dev server's sandbox,
    which MAY additionally allow TCP listeners on loopback as the agent's sandbox does.
  - A build that exits non-zero, or outlasts the implementation's build timeout, keeps the dev
    server from starting; the run fails with `verification_failed` and the port is released.
- `dev_server.start_cmd` (string, OPTIONAL)
  - Long-lived shell command run in the issue workspace after `hooks.before_run` and before the
    first agent turn.
  - The command receives `SYMPHONY_VERIFICATION_PORT` in its environment.
  - The implementation MUST NOT auto-set `PORT`; operators explicitly wire the Symphony port into
    their tool, for example `PORT=$SYMPHONY_VERIFICATION_PORT pnpm dev` or
    `pnpm dev --port $SYMPHONY_VERIFICATION_PORT`.
  - The supervised process-group launcher requires `python3` or `python` so the child command can
    be started via `setsid()`; if no Python executable is available, the run fails with
    `verification_failed` before the first agent turn.
  - The command runs the workspace's code, which the agent can change, so the implementation MUST
    run it in an OS sandbox no weaker than the agent's: the agent's credential read-deny list,
    writes limited to the workspace and folders of its own, the agent's environment without host
    secrets, network limited to loopback plus an egress proxy that only reaches allowlisted
    dependency hosts, and no way to have the OS start a process outside the sandbox. Where no such sandbox is available, the run fails with `verification_failed`
    instead of starting the command unsandboxed.
  - The sandbox MUST keep the command from accepting connections from other hosts. Where it can't
    limit a TCP listener to loopback (macOS Seatbelt), it allows the command no TCP listener; the
    command then also receives `SYMPHONY_VERIFICATION_SOCKET`, a unix socket path it listens on
    instead, and the implementation serves that socket on `127.0.0.1:$SYMPHONY_VERIFICATION_PORT`
    from outside the sandbox.
- `dev_server.health_check_url` (string, REQUIRED when `start_cmd` is set)
  - Supports `$SYMPHONY_VERIFICATION_PORT` and `${SYMPHONY_VERIFICATION_PORT}` substitution.
  - The dev server is considered healthy only on HTTP `200`.
- `dev_server.health_timeout_ms` (integer)
  - Default: `30000`.
- `dev_server.stop_signal` (string)
  - Default: `TERM`.
- `dev_server.stop_timeout_ms` (integer)
  - Default: `10000`.
- `dev_server` runs on the Symphony host, for the agent runs on it (before the first turn), while
  `enabled` is true; it also turns on the `web` playbook.
  - A QA pass runs the project's server as a product of its manifest. A `macos_app` pass the
    ticket's plan marks live (a QA check QA walks whose setting is the live server, a `qa:live` or
    `qa:fixture` label overriding) counts as running it, for the unprovable rule, when the
    manifest's macOS client connects to another part with an app environment (`connections`). Nothing else decides a live pass
    or a server start: no word in a ticket or walkthrough and no changed path.
  - A file that sets the retired `dev_server.runs` is migrated: the key is removed, and with
    `every_qa_pass` or `live_qa_pass` so is `verification.dev_server`, since that server never ran
    on the Symphony host.

Allocation records are durable run-store data so restart reconciliation can preserve ports while a
previously started dev-server process is still alive and reclaim them once that process is verified
gone.

#### 5.4.6 `pull_requests` (object)

Fields:

- `enabled` (boolean)
  - Default: `false`.
  - `false` preserves tracker-state-driven review behavior.
  - `true` starts a PR review poller alongside the orchestrator.
- `poll_interval_ms` (integer)
  - Default: falls back to `issues.poll_interval_ms`.
  - Shared by PR review polling and CI polling when checks are enabled.
- `auto_merge` (boolean)
  - Default: `true`. Applies only when `enabled` is `true`.
  - Lands `Merging` issues with GitHub auto-merge instead of a landing agent (see
    "Landing with GitHub auto-merge" below). `false` keeps the landing agent for every `Merging`
    issue.
- `review_comments.rework_delay_minutes` (integer)
  - Polling-mode default: `10`.
  - Applies only in `polling` mode before moving an issue back to an active state for requested changes.
- `review_comments.stale_after_days` (integer)
  - Polling-mode default: `7`.
  - Applies only in `polling` mode before reclaiming idle tracked PR workspaces.
- `review_comments.ignored_reviewers` (list of strings)
  - Polling-mode default: `[]`.
  - Extra GitHub accounts whose comments are skipped entirely — they trigger neither
    PR review rework dispatch nor an auto-reply. Use it to silence bots that post
    automated, non-actionable status (e.g. `github-actions[bot]`, `jp-launch-control[bot]`).
    Do not list review bots such as `copilot-pull-request-reviewer[bot]`, whose comments
    are actionable reviews.
  - Comments from the Linear GitHub integration (`linear-code`, `linear-code[bot]`,
    `linear[bot]`) and any comment whose body starts with `<!-- linear-linkback -->` are always
    skipped, on top of this list.
  - The PR author returned by `gh pr view` and the auto-detected current `gh` user (when
    `gh api user` succeeds) are Symphony's own account, which on a solo setup is also the
    human reviewer. Their comments count as reviewer feedback unless they are blank or
    Symphony posted them. Every PR comment and reply Symphony posts ends with the hidden
    marker `<!-- symphony:agent -->`; comments opening with `Symphony AI` or `Automated note
    from Symphony AI` (replies from before the marker) are also treated as Symphony's.
    Do not list your own account here, or your review comments stop triggering rework.
- `review_comments.reply_after_addressing` (boolean)
  - Polling-mode default: `false`.
  - When enabled, the rework agent may mark clearly non-actionable bot comments (author
    ending in `[bot]`) as skip by writing their ids to `.symphony-skip-comments.json` at
    the workspace root; the poller suppresses the auto-reply for those ids (bot authors
    only) and removes the file. The file is git-excluded so it is never committed.
- `review_comments.request_review_after_push` (boolean)
  - Polling-mode default: `false`.
- `checks.enabled` (boolean)
  - Default: `false`.
- `checks.log_excerpt_lines` (integer)
  - Default: `200`.
- `checks.retry_failed_once` (boolean)
  - Default: `true`.
- `checks.max_fix_attempts` (integer)
  - Default: `3`.
- `checks.escalate_to_state` (string)
  - Deprecated, no effect: loads with a warning. CI the fix runs could not make green pauses the
    issue on a `Needs Decision` hold.
- `checks.landing_wait_timeout_ms` (integer)
  - Default: `1800000` (30 minutes).
  - How long a `Merging` issue whose landing run ended on pending checks stays held before the
    landing agent is dispatched again anyway.
  - With `auto_merge`, also how long a PR may stay `BLOCKED` with auto-merge on and a green head
    before the issue falls back to the landing agent.

Review-comment options are ignored when `enabled` is not `true`. CI failure dispatch is driven only
by failed status checks and ignores comment authorship; the ignored reviewer set above does not
affect CI escalation. A head whose only failed check is `protected-paths-check` is not red: it gets no
flaky re-run, no CI-fix run and no escalation, and uses no fix attempt, and it reads as its other
checks, so QA runs once they passed. Only a person clears that check, by a decision
that allows the change (an option whose `unlocks` grants the protected paths the PR changes; a
grant on a folder reached under several names, such as the shared skills in `.agents/skills` and
their `.claude/skills` and `.codex/skills` links, covers it under every name), and
the issue is asked about it once it reaches `Merging`, where it waits until such a decision covers
it. When another check fails beside it, the head is red and the CI-fix run's prompt names
`protected-paths-check` as not the agent's to fix. A red head on an issue parked for a person, outside the active states
with `needs-human` or another `escalate.labels` label, gets the
same: no re-run, CI-fix run, escalation or state move, and no fix attempt used. So does a red head on
an issue in none of the active states
(`Backlog`, say), which waits for a person to promote it, label or not. The normal flow
resumes once a person moves the issue on or removes the label, or the head turns green.

#### 5.4.7 `github` (object)

Fields:

- `enterprise_hosts` (list of strings)
  - Default: `[]`.
  - Exact host allowlist for GitHub Enterprise PR and repository URLs.
  - `github.com` and `www.github.com` are always accepted.
- `open_pull_requests_as_draft` (boolean)
  - Default: `true`.
  - Draft state applied when the PR-creation tool is called without an explicit
    draft argument. An explicit argument from the agent always takes precedence.
  - Keeps PR review-state independent of whether the first-turn prompt carried a
    draft directive (which a compacted bootstrap prompt would not).
- `webhooks` (object)
  - `enabled` (boolean, default `false`): accept GitHub deliveries at `POST /api/v1/github/webhook`.
  - Where GitHub delivers is not a setting: Symphony's address (`Address.public_url/0`, section
    on Symphony's address below) when set, with hooks at `<address>/api/v1/github/webhook`; else a
    URL pasted in an earlier release; else `gh webhook forward`, which Symphony runs itself once its
    setup connected a repository. Releases before 0.0.1.1256 had `relay`; the migration removes it.
  - `secret` (string, `$VAR` allowed): the hook's shared secret. When unset, Symphony reads
    `<state-root>/github_webhook_secret`. A delivery whose `X-Hub-Signature-256` does not verify
    gets `401` and is logged without its payload.
  - `events` (list, default `[check_suite, check_run, workflow_run, pull_request, push, release, workflow_job]`):
    the event types acted on. `workflow_job` is acted on whatever the list says: the check of a job that was
    queued, started or ended reads so at once on the pull request the watcher follows, and a queued job that asks for
    `symphony-linux` gets a runner on a Linux VM that takes GitHub jobs, in a container of its own beside
    the VM's tickets. One that asks for `symphony-macos` gets a runner on a Mac, in the job VM of its
    repository that the Mac's own agent makes (`SymphonyElixir.Infrastructure.JobVmSettings`); a Mac
    holds one job VM at a time, and placement tries first the Mac that has the repository's, with a
    runner in it or kept idle for a job that waits. No runner starts on a host that waits for an update
    of its agent, which Symphony asks for only when the agent it serves is another program (its SHA-256),
    not at each release. A job that waits names each host that could have taken it and why it did not. The job
    VM is the wall between repositories and between a job and the Mac; the jobs of one repository
    trust each other, as they run as one administrator user in it, side by side and one after the
    other while it lives: what one leaves running as root, or writes to the repository's cache
    disk, stays for the next. A fork's code is kept off the runners by GitHub's approval: no
    runner starts for a repository whose outside contributors' workflows run without a person's
    approval on GitHub, and a job a person approved on GitHub runs as the repository's own. On
    top of that, a queued job whose code is not known to be the repository's own gets no runner,
    and the free runners with its labels are taken away from GitHub. A fork's job that a runner
    took all the same, found still running with its runner not ended, has that runner stopped as
    untrusted, after the repository's free runners on the same host were taken away from GitHub:
    a Mac then gives that job VM no new runner, stops its runners that took no job, and deletes
    it with the repository's cache disk once none of its runners is left. One that ended before
    Symphony read whose code it ran gets no such stop, and its job VM and cache disk stay in use.
    A macOS VM takes tickets only (`SymphonyElixir.Infrastructure.VmLimits`).
  - `fallback_poll_interval_ms` (integer, default `300000`): the PR and CI watcher's timed poll
    while deliveries are healthy.
  - `silence_alert_minutes` (integer, default `10`): a repository with no delivery for this long is
    reported as silent.
  - A `pull_request` delivery is acted on for the `opened`, `synchronize`, `closed` and `reopened`
    actions. An `opened` one on a ticket's branch records that ticket's PR (section 4.1.10).
  - A delivery patches the PR and CI watcher's facts for the PRs it names and the watcher reads
    them 3 seconds later (a PR that closed by merging at once); only that read decides, through the same decision table as the timed
    poll, and only a read writes a green head. A `push` to a base branch re-reads every open
    watched PR on it, 1 second apart; a `ping` reads every watched PR. A published `release` of the
    app's repository records its newest release, which the timed poll also reads and
    `/api/v1/state` reports to the app under `app_update.latest_release`. Polling stays
    on: every `fallback_poll_interval_ms` while deliveries are healthy, and every
    `pull_requests.poll_interval_ms` once a read finds a change no delivery reported.

#### 5.4.8 `hooks` (object)

Fields:

- `after_create` (multiline shell script string, OPTIONAL)
  - Runs when a workspace directory is newly created, and again when a later run reuses a
    workspace whose `after_create` never succeeded.
  - Failure aborts workspace creation.
  - A timeout of a local hook is retried once, in the same workspace and the same attempt, before
    it aborts workspace creation, so the script should be safe to run again. A timeout on an SSH
    worker is not retried.
- `before_run` (multiline shell script string, OPTIONAL)
  - Runs before each agent attempt after workspace preparation and before launching the coding
    agent.
  - Failure aborts the current attempt.
- `after_run` (multiline shell script string, OPTIONAL)
  - Runs after each agent attempt (success, failure, timeout, or cancellation) once the workspace
    exists.
  - Failure is logged but ignored.
- `before_remove` (multiline shell script string, OPTIONAL)
  - Runs before workspace deletion if the directory exists.
  - Receives `SYMPHONY_REMOVE_REASON`: `terminal` when the issue reached a terminal state (named in
    `SYMPHONY_ISSUE_STATE`), `stop` when the operator stopped its run, `cleanup` otherwise
    (`SYMPHONY_ISSUE_STATE` is then empty). A hook that closes the branch's pull requests closes
    them only for `terminal`.
  - Failure is logged but ignored; cleanup still proceeds.
- `timeout_ms` (integer, OPTIONAL)
  - Default: `60000`
  - Applies to all workspace hooks except `after_create` when `after_create_timeout_ms` is set.
  - Invalid values fail configuration validation.
  - Changes SHOULD be re-applied at runtime for future hook executions.
- `after_create_timeout_ms` (integer or null, OPTIONAL)
  - Default: `null`, which gives `after_create` the larger of `timeout_ms` and `600000` (10
    minutes), since it usually installs dependencies.
  - Applies to `after_create` only, and to each try.
  - Invalid values fail configuration validation.

#### 5.4.8a `push_check` (object, repo-local)

Holds pushes made through the scoped `github_push_branch` tool, which runs outside the agent sandbox
with repo git hooks disabled, to the repository's own checks. The implementation MUST NOT run
`command` or any other workspace file; the agent runs it inside its sandbox.

Fields:

- `command` (string, OPTIONAL)
  - Default: `null`, which turns the check off.
  - The command the agent runs to check what the branch would push. Shown in refusals.
- `result_file` (workspace-relative path, OPTIONAL)
  - Default: `tmp/push-check`. Absolute paths and `..` fail configuration validation.
  - The command writes `<sha> pass`, or `<sha> fail` followed by one failure per line.
- `paths` (list of git pathspecs, OPTIONAL)
  - Default: `[]`, which matches every file.

Behavior:

- The pushed range starts at `refs/remotes/origin/<branch>` when it exists, else at the merge-base
  with `origin/HEAD`, `origin/main` or `origin/master`; without either, every push is checked.
- A push whose range changes no file matching `paths` proceeds without a result.
- Otherwise the tool refuses the push unless `result_file` is a regular file (not a symlink, at most
  16 KiB) whose first line is the pushed commit's SHA followed by `pass`. A `fail` result for that
  commit is refused with the recorded failure lines; a missing result, a result for another commit
  or an unreadable file is refused with the command to run.

#### 5.4.8 `execution` (object)

How every run is executed. What each kind of run starts with is `runs` (Section 5.4.8c).

A harness is the agent program that runs a session. The Elixir implementation has three: `claude`,
`codex` and `opencode`. `claude` is the primary harness.

Fields:

- `harnesses` (map `harness id -> object`)
  - Keys MUST be `claude`, `codex` or `opencode`; another key fails validation with
    `execution.harnesses.<id> is not a harness`.
  - `command` (string shell command): the command that starts the harness for every run on it,
    unless the run kind's own entry sets `command` (Section 5.4.8c).
    - For `claude`, the command is parsed as a CLI invocation and the adapter appends Claude Code
      stream-json arguments for each turn.
    - For `codex`, the command is expected to launch a compatible app-server over stdio.
    - For `opencode`, the adapter starts one `opencode run --format json` process per turn.
    - The command MUST NOT pass `--model` or `--effort`: the run's entry sets both. Such a command
      fails validation with `execution.harnesses.<id>.command must not pass --model`.
    - Launch semantics are adapter-specific; see Section 10.1.
  - `small_model` (map `provider -> model id`): the model the harness calls in the background,
    for runs served by that provider. Only `claude` and `opencode` make such calls. Each key MUST
    be a provider the harness reaches.
  - A harness needs an entry only when some run resolves to it.
- `concurrency.max_total` (integer)
  - Default: `10`
  - The number of slots: how many tickets Symphony works at once (Section 8.3). A slot belongs to a
    ticket until it is done, not to one agent turn.
  - Changes SHOULD be re-applied at runtime and affect subsequent dispatch decisions.
- `limits.max_turns` (positive integer)
  - Default: `20`
  - Limits the number of coding-agent turns within one worker session.
  - Invalid values fail configuration validation.
- `limits.retry_backoff_max_ms` (integer)
  - Default: `300000` (5 minutes)
  - Changes SHOULD be re-applied at runtime and affect future retry scheduling.
- `limits.max_consecutive_identical_tool_failures` (integer)
  - Default: `5`.
  - `0` disables consecutive identical tool failure detection.
  - Codex app-server turns SHOULD abort when the same command execution or dynamic tool call fails
    this many times consecutively within one turn. The signature MUST include execution kind,
    command/tool name, and a stable hash of arguments. Any successful execution or different
    execution signature resets the count.
- Implementations MAY offer an operator control that starts a ticket's run at once (this one has
  `POST /api/v1/control/start` with `issue_identifier`, an optional `note` and an optional `slot`).
  Such a control dispatches the run for the ticket's current phase in the same call as a queue move:
  the ticket goes to the head of the queue and takes a slot, never one over the slot count
  (Section 8.3). It MUST NOT override what a person
  or Symphony chose to stop: it refuses while the ticket has an unmet stored dependency ("TP-977
  depends on TP-976 and can't start before it is done.", or "… released."), while dispatch is
  paused, while the ticket's repository is paused, while the ticket has an open question, or while
  a run is already working on it, and the answer names which; a ticket in the backlog is refused with "move it first". A ticket in
  the todo state is claimed (in progress) first. The run works in the repository the ticket's
  record holds, never a default one; a ticket with no repository on its record is refused. The
  run a person starts this way records one
  `run.started_by_person` event on the ticket, by the person with their note.
- Implementations MAY carry each operator move on the ticket read with whether it is allowed now and
  why not (this one has `moves`, `docs/control-api.md`). The read and the control call MUST judge the
  ticket's state with one guard, so a move the read allows is not refused for that state and the
  call's refusal is the read's reason, word for word.
- Implementations MAY carry the ticket's pull request and its checks on the ticket read (this one has
  `pull_request`, `docs/control-api.md`). That read MUST come from what the PR watcher already read,
  and MUST NOT add a read of GitHub.
- `limits.tokens_per_issue` (integer or null)
  - Default: `500000`.
  - Explicit `null` disables the per-issue cap.
- `limits.tokens_per_day` (integer or null)
  - Default: `5000000`.
  - Explicit `null` disables the daily cap.
- `usage_limit.auto_pause` (boolean)
  - Default: `true`.
  - When a run ends on a provider usage limit, hold that provider's runs until the limit resets
    (Section 8.4.1). `false` fails the run and retries it with the normal backoff.
- `usage_limit.resume_margin_seconds` (integer `>= 0`)
  - Default: `120`. Added to the reported reset time before runs resume.
- `usage_limit.unknown_reset_retry_seconds` (integer `>= 60`)
  - Default: `900`. How long the hold lasts when no reset time is known.
- `usage_limit.sign_in_ask_after_seconds` (integer `>= 60`)
  - Default: `1800`. How long a hold on an agent that cannot sign in lasts before a person is asked
    (Section 8.4.1).
- `providers.<provider>.reserve` (number in `(0, 1]` or null)
  - Default: `null` (no reserve). Where new runs on the provider stop, as a share of any of its
    usage windows: a window at or above it puts the provider at its reserve, a headroom hold on its
    new runs until the window resets (Section 8.4.2). Only a provider whose usage Symphony reads
    takes one (`anthropic`, `opencode-go`); the config is refused for any other, with a message
    naming the key.
- `prompts.include_project_guides` (boolean)
  - Default: `true`.
  - When enabled, implementations MAY append a `## Project conventions` section to the rendered
    workflow prompt using workspace-local prose guide files.
- `prompts.project_guide_files` (list of relative paths or null)
  - Default: `null`, meaning adapter defaults apply.
  - Elixir adapter defaults: `["CLAUDE.md"]` for Claude, `[]` for Codex.
  - Entries MUST be relative workspace paths, MUST NOT contain parent directory segments, and
    missing files are skipped.
  - Implementations that resolve `@path` import lines MUST reject absolute, home-relative, and
    workspace-escaping imports and enforce bounded size/depth/file-count limits.

#### 5.4.8c `runs` (object)

What each kind of run starts with. Entries are `default` and the run kinds: `implementation`,
`rework`, `landing`, `code_review`, `epic_review`, `ci_fix`, `review_feedback`, `qa` and
`conductor`. Another entry name fails validation with `runs.<name> is not a run kind`. A
`breakdown` entry, the retired run kind's, is removed at load, as is `phases.breakdown`.
`conductor` is never classified from a ticket: it is the Conductor's turn at a junction of a ticket's
life (`conductor` in `symphony.yml`, `docs/configuration.md`), and it takes no step list under
`phases`.

Entry fields:

- `harness` (string)
  - `claude`, `codex` or `opencode`.
- `provider` (string)
  - The provider that serves the run's model: `anthropic`, `openai`, `openrouter` or
    `opencode-go`. The harness MUST reach it:
    - `claude`: `anthropic`, `openrouter`, `opencode-go`.
    - `codex`: `openai`, `opencode-go`.
    - `opencode`: `opencode-go`.
  - `openrouter` reads its key from `OPENROUTER_API_KEY` and `opencode-go` from
    `OPENCODE_API_KEY`, both in the environment of the Symphony process. A provider that needs a
    key from Symphony MUST NOT be used with `workers.ssh_hosts`: its runs start on the local host
    only.
- `model` (string)
  - The model id, as the provider names it.
- `effort` (string)
  - OPTIONAL. `low`, `medium`, `high`, `xhigh` or `max`.
- `small_model` (string)
  - OPTIONAL. The model for the harness's background calls on this entry's runs. It wins over
    `execution.harnesses.<harness>.small_model.<provider>`.
- `command` (string shell command)
  - OPTIONAL. A run kind's own command, used in place of its harness's. It is read from the run
    kind's entries only, never from a `default`: `default` MUST NOT set it. It MUST NOT pass
    `--model` or `--effort`.
- `fallbacks` (list of objects)
  - OPTIONAL. Alternatives, in order. Each may set `harness`, `provider`, `model`, `effort` and
    `small_model`, and takes the entry's resolved choice for what it leaves unset. One that
    changes the harness or the provider MUST set `model`.

Resolution:

- Each field resolves on its own, first match wins: `repositories[].runs.<kind>`,
  `repositories[].runs.default`, `runs.<kind>`, `runs.default`. A repository's block applies to
  issues routed to that repository. Repo workflow front matter is not a source.
- Nothing is built in. `harness`, `provider` and `model` MUST resolve for every run kind, for the
  operator's block and for each repository's. `effort` MAY resolve to nothing.
- The command is the run kind's own `command` (the repository's entry for the kind, then
  `runs.<kind>`), else `execution.harnesses.<harness>.command`.
- For a harness that calls a small model (`claude`, `opencode`), the small model is the resolved
  `small_model`, else `execution.harnesses.<harness>.small_model.<provider>`. One MUST resolve.
- `fallbacks` is taken whole from the first entry in the same order that sets a list. Every
  fallback MUST resolve like a run: a harness that reaches its provider, a command, and a small
  model when its harness calls one. A fallback that keeps the entry's harness keeps the run
  kind's own command.
- The run kind and what it starts with are resolved once per dispatch from the current config and
  kept for every continuation turn of that run.

Fallback selection:

- A new run starts on the entry's own choice when no usage-limit hold (Section 8.4.1) covers its
  provider for that run. Otherwise it starts on the first fallback whose provider is free.
- When every candidate is held, the run waits on the entry's own choice.
- A continuation of a run in progress stays on the run kind's own choice.

Validation errors name the key to edit, and `symphony.yml` does not load. Elixir messages:

- `runs.<kind> resolves no harness; set `harness` there or in runs.default` (the same for
  `provider` and `model`).
- `runs.<kind> runs the <harness> harness on <provider>, which it cannot reach; <harness> runs
  on: <providers>`.
- `runs.<kind> runs the <harness> harness, which has no command; set
  execution.harnesses.<harness>.command`.
- `runs.<kind> runs the <harness> harness on <provider> with no small model for its background
  calls; set execution.harnesses.<harness>.small_model.<provider>`.
- `runs.<kind>.fallbacks[<n>] changes the harness or the provider, so it must set `model``.
- `runs.default.command is a run kind's own; a harness's command for every run is
  execution.harnesses.<harness>.command`.
- An unknown key in an entry, an unknown harness, provider or effort, and a blank value each name
  their key (for example `runs.default has unknown key `runtime``).
- A repository's block reports the same errors under `repositories[<key>].runs`.
- An `execution` setting a run kind's harness cannot honour names the setting and the entry, for
  example `execution.mcp.inherit="all" is not supported on the claude harness; declare MCP
  servers explicitly (runs.implementation runs the claude harness)`.

Example:

```yaml
execution:
  harnesses:
    claude:
      command: claude --dangerously-skip-permissions --verbose
      small_model:
        anthropic: claude-haiku-4-5
        openrouter: deepseek/deepseek-flash
    codex:
      command: codex app-server

runs:
  default: { harness: claude, provider: anthropic, model: claude-opus-5-5, effort: medium }
  ci_fix: { provider: openrouter, model: deepseek/deepseek-flash }
  qa: { harness: codex, provider: openai, model: gpt-5.5 }
  landing:
    model: claude-sonnet-5-5
    effort: low
    fallbacks:
      - { provider: openrouter, model: deepseek/deepseek-flash }
```

Elixir evidence: `lib/symphony_elixir/config/runs.ex`, `lib/symphony_elixir/harnesses.ex`,
`lib/symphony_elixir/agent_providers.ex`, `test/symphony_elixir/config/runs_test.exs` and
`test/symphony_elixir/runs_config_test.exs`.

#### 5.4.8d Migration of the `agent` section

`execution` and `runs` replaced the `agent` section, `repositories[].agent`, and the `runtime`,
`command`, `model` and `effort` keys of `code_review` and `auto_review`. A file that still has an
`agent` section, or a repository's `agent` block, MUST be rewritten on `symphony start` and
`symphony run`. `symphony check --migrate` checks a migrated copy and leaves the file alone.

The rewrite:

- Renames `agent:` to `execution:` where it stands, so the keys that stay (`concurrency`,
  `limits`, `timeouts`, `prompts`, `permissions`, `mcp`, `usage_limit`) keep their lines and
  comments.
- Removes the lines of the keys that move, writes `harnesses:` under `execution:`, and writes
  `runs:` after the `execution` block. A comment on a removed line goes with it.
- Renames `permissions.outer_sandbox.runtime` to `kind`, and each MCP server's `runtimes` to
  `harnesses`.
- Replaces each repository's `agent` block with a `runs` block.
- Keeps the file as it was beside the new one, and leaves one comment naming it.

What the new file holds:

- `runs.default.harness` is `agent.runtime`. Its command, without any model or effort flag, is
  `execution.harnesses.<harness>.command`.
- `runs.default.provider` is `agent.provider`, else `anthropic` for claude and `openai` for codex.
- `runs.default.model` is `agent.model`, else the model the command passed (claude's `--model`,
  or codex's `model=` override), which is removed from the command. A claude command's `--effort`
  moves the same way when `agent.effort` is unset. Codex's `model_reasoning_effort` stays in its
  command.
- Each `agent.run_profiles.<kind>` becomes `runs.<kind>`. Entries for names that are not run
  kinds are dropped.
- The run keys of `code_review` and `auto_review` become `runs.code_review` and `runs.qa`. A
  section that named a harness other than the default one MUST name a model.
- A claude run on `anthropic` gets Anthropic's small model under
  `execution.harnesses.claude.small_model.anthropic`. A claude run on another provider gets
  `small_model` set to `agent.small_model`, else to the run's own model.

A file that cannot be moved is not written, and the start stops with a message that names the key
to set: `agent.runtime` that is not `claude` or `codex`, no `agent.command`, or no model anywhere
(`no model is set for the runs; set `agent.model`, which becomes `runs.default.model``). An
`agent` section or a repository's `agent` block that is not written as an indented block cannot be
rewritten either; the error names the key and its line.

Elixir evidence: `lib/symphony_elixir/config/migration.ex`,
`lib/symphony_elixir/config/migration/runs_move.ex`,
`lib/symphony_elixir/config/migration/runs_rewrite.ex` and
`test/symphony_elixir/config/migration/runs_move_test.exs`.

#### 5.4.9 Agent Protocol Fields

These fields live under `execution.permissions`. For Codex-owned config values such as
`approval_policy`, `filesystem.sandbox`, and `filesystem.turn_policy`, supported values are defined by the targeted Codex
app-server version. Implementors SHOULD treat them as pass-through Codex config values rather than
relying on a hand-maintained enum in this spec. To inspect the installed Codex schema, run
`codex app-server generate-json-schema --out <dir>` and inspect the relevant definitions referenced
by `v2/ThreadStartParams.json` and `v2/TurnStartParams.json`. Implementations MAY validate these
fields locally if they want stricter startup checks.

- `approval_policy` (Codex `AskForApproval` value)
  - Default for Codex is an implementation-owned reject-map policy.
  - Default for Claude is `never`.
  - Elixir Codex default:
    `{"reject":{"sandbox_approval":true,"rules":true,"mcp_elicitations":true}}`.
  - Elixir accepts Codex string/object values supported by the targeted app-server, except
    `execution.permissions.approval_policy="never"` is rejected for Codex. Use `auto_approve_all` for unattended
    auto-approval.
  - Elixir evidence: `lib/symphony_elixir/config/schema.ex` and
    `test/symphony_elixir/config_settings_test.exs`.
- `filesystem.sandbox` (Codex `SandboxMode` value)
  - Default: `workspace-write`.
- `filesystem.turn_policy` (Codex `SandboxPolicy` value)
  - Default: implementation-defined.
  - Runtime note: when the policy type is `workspaceWrite`, implementations MUST ensure the
    current issue workspace remains writable (when a workspace path is available) even when callers
    add extra `writableRoots` for linked worktree Git metadata or similar adjunct paths.
  - Implementations MUST include the minimal Git metadata roots needed for branch, fetch,
    commit, and push operations: always the issue workspace `.git` path (when a workspace path
    is available), plus the workspace's actual Git metadata roots when discoverable from Git
    itself (for example `git rev-parse --git-dir --git-common-dir`). For linked worktree workspace
    strategies where those roots are not discoverable at runtime, implementations MUST include the
    primary clone `.git` metadata root as a fallback.
- `network` (object)
  - Default `mode`: `allowlist`.
  - `mode`: one of `allowlist`, `open`, or `block`.
    - `allowlist`: network is denied by default and implementations MUST pass the effective
      allowed-domain list through the targeted Codex app-server domain-level network mechanism.
    - `open`: unrestricted outbound network, matching legacy `networkAccess: true` behavior.
    - `block`: no outbound network, matching legacy `networkAccess: false` behavior.
  - `allowed_domains`: additional domains appended to the implementation's built-in allowlist.
  - `denied_domains`: domains removed from both the built-in allowlist and `allowed_domains`.
  - Effective allowlist: `built_in_allowed_domains + allowed_domains - denied_domains`.
  - `denied_domains` MUST take precedence over both built-in and user-provided domains.
  - The Elixir Claude adapter writes equivalent sandbox/network settings to `.claude/settings.json`
    in the issue workspace for the duration of a session.
- `outer_sandbox` (object, Codex-only)
  - Default `kind`: `none`.
  - `kind`: one of `none` or `srt`.
    - `none`: no outer sandbox wrapper.
    - `srt`: wrap local Codex launch with Anthropic Sandbox Runtime (`srt`) using a temporary
      settings file generated from the effective network policy and shared filesystem deny lists.
  - `command`: shell-like command string used to invoke SRT, default `srt`.
  - `enable_weaker_network_isolation`: boolean, default `false`, passed through to SRT settings.
  - Implementations MAY emit SRT compatibility settings required by the targeted SRT version,
    such as enabling weaker nested sandbox compatibility for Linux/Docker paths.
  - When SRT owns command sandboxing, implementations SHOULD use the targeted Codex
    `externalSandbox` turn policy or equivalent to avoid nesting platform sandboxes.
  - SRT settings SHOULD allow Codex to write its own state directory
    while deny-writing static or sensitive Codex config files such as auth, config, and global
    instructions.
  - SRT wraps the whole Codex process tree and therefore SHOULD be documented as an additional OS
    guardrail rather than a complete credential isolation boundary for Codex itself.
  - Implementations MUST reject `kind: srt` with `network.mode: open` unless the targeted
    SRT version provides a valid unrestricted-network representation.
  - Implementations MUST reject `kind: srt` for non-Codex adapters and MAY reject it for remote
    worker launch modes that cannot access the generated temporary settings file.
  - With `kind: none`, implementations MAY continue using the targeted Codex app-server's native
    thread and turn sandbox fields for compatibility. Known Codex app-server versions fail shell
    execution when Symphony relies only on injected managed permission profiles, while native
    thread/turn sandbox fields can cause Codex to drop or bypass those injected profile deny rules.
    Treat native Codex profile deny-listing as best-effort unless the targeted version is verified
    to preserve it while running shell commands.
  - Use `kind: srt` when the implementation needs the shared sensitive filesystem deny list to be
    enforced outside Codex while keeping shell command execution available.
  - Elixir evidence: `lib/symphony_elixir/config/schema.ex`,
    `lib/symphony_elixir/agent_sandbox_config.ex`,
    `test/symphony_elixir/config_settings_test.exs`, and
    `test/symphony_elixir/agent_sandbox_config_test.exs`.
- `turn_timeout_ms` (integer)
  - Default: `3600000` (1 hour)
- `read_timeout_ms` (integer)
  - Default: `30000`
- `stall_timeout_ms` (integer)
  - Default: `300000` (5 minutes)
  - If `<= 0`, stall detection is disabled.
- `command_timeout_ms` (integer)
  - Default: `600000` (10 minutes)

#### 5.4.10 `watchdog` (object)

Fields:

- `enabled` (boolean)
  - Default: `true`
  - When `false`, watchdog ticks still run but do not terminate sessions.
- `tick_interval_ms` (positive integer)
  - Default: `60000` (1 minute)
  - Controls how often the orchestrator evaluates running-agent no-progress state.
- `no_progress_threshold_ms` (positive integer)
  - Default: `600000` (10 minutes)
  - If a running agent has not emitted a transcript event since this threshold, terminate the
    agent session, run `after_run`, record the run as timed out, emit a `run_stuck` semantic event,
    and schedule retry through the normal retry queue/backoff.
- `stray_process_cpu_minutes` (positive integer or `null`)
  - Default: `10`
  - CPU time a process under a workspace or Symphony temp folder may use with no run attached
    before the dashboard warns about it (Section 8.5, Part D). `null` turns the check off.
- `pending_tool_report_after_ms` (positive integer)
  - Default: `60000` (1 minute)
  - How long one of Symphony's own MCP tool calls must run before the runtime snapshot reports
    the run's oldest pending call (`pending_tool`).
- `dispatch_loop_runs` (positive integer, at most `50`) and `dispatch_loop_window_ms` (positive integer)
  - Default: `4` runs within `600000` (10 minutes)
- `dispatch_loop_long_runs` (positive integer, at most `50`) and `dispatch_loop_long_window_ms` (positive integer)
  - Default: `8` runs within `3600000` (1 hour)
  - The dispatch-loop guard's two limits: how many runs of one kind a ticket may get since its last
    progress within each window. The run past either limit is not dispatched; the ticket is held
    `Blocked` instead (see the `Dispatch-loop guard` rule in the state machine section). These limits
    apply whether or not `enabled` is set.

#### 5.4.11 `workers` (object)

Fields:

- `ssh_hosts` (list of strings)
  - Default: `[]`.
  - Empty list means local execution.
- `max_concurrent_agents_per_host` (positive integer, OPTIONAL)
  - Shared per-host cap for configured SSH hosts.

#### 5.4.12 `dashboard` (object)

Fields:

- `enabled` (boolean)
  - Default: `true`.
- `refresh_ms` (positive integer)
  - Default: `1000`.
- `render_interval_ms` (positive integer)
  - Default: `16`.
- `snapshot_publish_ms` (positive integer)
  - Default: `500`.
- `transcript_buffer_size` (non-negative integer)
  - Default: `200`.
  - Bounds a live run's in-memory transcript buffer. A run's persisted record keeps only its newest
    20 events, and records stored with more are trimmed when the run store starts.
    The run store waits up to 120 s for its tables to load at startup, logging progress every 10 s.

Listener fields also live under `dashboard`:

Fields:

- `port` (non-negative integer, OPTIONAL)
  - `0` requests an OS-assigned port.
- `host` (string)
  - Default: `127.0.0.1`.

#### 5.4.13 `pull_requests.checks` (object)

Fields:

- `enabled` (boolean)
  - Default: `false`.
- `log_excerpt_lines` (positive integer)
  - Default: `200`.
- `retry_failed_once` (boolean)
  - Default: `true`.
- `max_fix_attempts` (non-negative integer)
  - Default: `3`.
- `escalate_to_state` (string)
  - Deprecated, no effect (see `pull_requests.checks.escalate_to_state`).

#### 5.4.14 `issue_gate` (object)

Fields:

- `enabled` (boolean)
  - Default: `false`.
- `provider` (`anthropic` or `openai`)
  - Default: `anthropic`.
- `model` (string)
  - Default: `claude-haiku-4-5-20251001`.
- `pass_threshold` (integer 1..10)
  - Default: `6`.
- `clarification_floor` (integer 1..10, OPTIONAL)
  - When set, it MUST be lower than the effective pass threshold.
- `max_clarification_rounds` (positive integer)
  - Default: `2`.
  - Each clarification round SHOULD be asked as a Question on the ticket (the same entity a run's
    decision request raises), answerable in the person's own words or by an option. The next scoring
    MUST read the answers, and a scoring that ends the round SHOULD withdraw the open Question. A
    reply under the gate's comment in the tracker MAY also count as an answer.
- `on_error` (`pass` or `skip`)
  - Default: `pass`.

#### 5.4.15 `pull_requests.learnings` (object)

Fields:

- `enabled` (boolean)
  - Default: `false`.
- `provider` (`anthropic` or `openai`)
  - Default: `anthropic`.
- `model` (string)
  - Default: `claude-haiku-4-5-20251001`.
- `max_total_per_repo` (positive integer)
  - Default: `500`.
- `max_per_run` (integer 0..3)
  - Default: `3`.

#### 5.4.16 `code_review` (object)

Code Review's reviewer: the read-only agent the `Code Review` state runs on the pull request's diff
(`SymphonyElixir.CodeReview`, `SymphonyElixir.ReviewAgent`).

Fields:

- `enabled` (boolean)
  - Default: `false`. With `enabled: false` there is no reviewer, so Symphony MUST park the repo's
    `Code Review` tickets with `code_review_reviewer_disabled` recorded and never approve one
    without a reviewer.

`enabled` is the section's only key. The reviewer's harness, provider, model, effort and command
are the `code_review` run kind's (`runs.code_review`, Section 5.4.8c).

An implementation run writes its code, runs its checks and pushes, with no reviewer pass before
the push.

The reviewer SHOULD receive the issue context, the pull request's title and description (read once
when the review starts; the prompt says so when the ticket has no open pull request, its description
is empty or GitHub could not be read) plus what the pull request changes, and the
validation evidence the ticket's runs recorded on Symphony's record (its `evidence`, `tests.ran` and
`step.completed` events), not a Linear comment, SHOULD judge
code quality and bugs (correctness, tests for new branches, error handling, the repository's code
rules) and the change against the ticket's acceptance criteria, scope and intent, and MUST return a
structured verdict of `approve`, `request_changes`, or `block`. The prompt SHOULD write
the ticket once, and SHOULD name every changed file with its stat and give the command and base commit
that read the committed diff, rather than carry part of the diff. Reviewer
sessions MUST be read-only and SHOULD expose only read-only scoped Linear/GitHub tools, plus the `review_verdict` tool
through which the reviewer records its verdict: its input schema is the verdict contract (a
`verdict` enum, `findings` with `file`, `line_range`, `quoted_snippet`, `summary` and
`suggested_fix`, `comments` notes as text, a `reason`, and `checks`: each check of the ticket's plan, by
its id, stated `proved` or not with its `evidence`, and a `trace`: the path the change lives on and
the gaps on it), it MUST refuse an `approve` with no `trace` or whose trace leaves a major gap open,
it MUST refuse an `approve` while a check of
the plan is unstated or stated unproved, naming those checks (the checks a review answers for are
the plan's checks but the ones a person waived and the ones QA proves, `qa_step` and
`design_match`; a change request that Symphony turns into an approval because its findings were all
against recorded decisions meets the same rules), it answers a verdict it cannot read with the
parser's error so the reviewer can call it again in the same turn, and the last verdict a turn
recorded wins over the turn's text, even when the turn then failed. A verdict scraped as JSON from
the reviewer's final message is the fallback for a turn that recorded none. Both are read leniently
where a slip has one reading: a verdict word in another case or a synonym (`approved`,
`changes_requested`, `request-changes`, `blocked`), and a line range given as one line (`12`,
`"12"`), a span (`"12-15"`), a reversed pair or a `{"start", "end"}` object. A turn whose verdict
Symphony cannot read SHOULD get one repair turn in the same session, carrying the parser's error
and the contract, before the review counts as inconclusive. A finding that contradicts a decision a
person recorded on the ticket SHOULD be kept as a note rather than a change request.
`request_changes` and `block` verdicts SHOULD include evidence-backed findings with file,
line range, quoted snippet, summary, and suggested fix. A finding whose quote cannot be located in
the reviewer diff/context SHOULD be kept as an unanchored comment marked as one that could not be
placed, with the verdict standing; Symphony SHOULD treat a verdict as unverifiable only when it is a
`request_changes` none of whose findings can be placed. Symphony SHOULD run one bounded
self-check turn before accepting blocking findings. A finding SHOULD be grounded against every
evidence source for the cited file (the diff, the full file contents and the adjacent windows): the
cited range first, then the nearest place in the changed file the quote appears (within 10 lines of
the cited range before anywhere else), moving the finding's line range to where the quote was found.
When no finding of a `request_changes` can be grounded, Symphony SHOULD give the same reviewer session one re-quote turn
that shows the text actually at the cited lines. The reviewer prompt SHOULD tell the reviewer to
review the diff by reading it and not to run the test suite, coverage or static analysis, which CI
runs. It SHOULD tell the reviewer to trace the path the change lives on, from what feeds it to who
sees the result, and to request changes for each gap on it (something the change breaks, or needs
and does not have) that the diff and its tests leave uncovered. It SHOULD tell the reviewer to read the whole change before giving a verdict and to list
every finding it would block on, each with its file and line range, in one verdict, with the most
important one as its `reason`. A reviewer that runs out of time or turns before reading every
changed file SHOULD name them in the verdict's `unread_files`; Symphony SHOULD treat such a verdict
as inconclusive (`review_incomplete`, with the unread files on the recorded verdict) rather than
approve or request changes on a part of the change. A `request_changes` verdict SHOULD record its
count of findings (`findings_count`) on the ticket's history. On a pull request reviewed before,
Symphony SHOULD compare each finding's lines with the last reviewed head (the newest other head with
an `approve`, `request_changes` or `block` verdict): a finding on lines that did not change since is
marked "missed earlier" in the findings comment and counted on the verdict (`previous_head`,
`missed_earlier`, `missed_findings`), and the verdict's summary shows both counts.

A review MUST judge the change before it is shown what earlier reviews found: its first turn is
given neither the Conductor's instructions nor an earlier review's findings, and its tools read
neither the ticket's events nor the pull request's comments. The ask, the plan and the path the plan
traced, its checks, the Director's decisions and messages, the pull request's text and the diff are
given. While a change request stands (no approval, QA verdict or Restart came since), a second turn of the
same session is given what the standing change requests asked for, their findings and major gaps less
the ones a later review marked closed, and marks each one in its trace's `earlier`; the second turn's
verdict is the review's, and the first's is never recorded. One left unmarked is asked about once
more and then counts as open, and an open one keeps the verdict from being an approve. Every turn
after a session's first goes on with the same conversation.

A gap outside the diff lives in the trace only, never in `findings`. A major gap, the review's own or
an earlier one still open, makes the verdict a change request even with no finding; Symphony says it
in the comment it posts. A rework run's `findings` step prints what the standing change requests
still ask for, and its coding turn's prompt carries it; a run on a host gets those verdicts in the
ticket context sent at dispatch.

Reviewer outcome handling MUST distinguish a `block` from an inconclusive review. Reviewer parse
failures, turn-budget failures, self-check turns that retract every finding, and a change request
whose findings stay unverifiable after the re-quote turn and that names no major gap SHOULD be classified as
`review_agent_inconclusive`, with a cause (`ReviewAgent.inconclusive_cause/1`) recorded on the
verdict and on the run. How Code Review routes each verdict, and retries and then escalates an
inconclusive review, is in Section 7.6.

#### 5.4.17 `auto_review` (object)

The QA settings. The `Auto Review` state that once bundled the CI wait, a QA pass and the
acceptance gate is retired (`docs/design/state-machine.md` §Retired): QA runs in the `QA`
state (`SymphonyElixir.QaVerification`, Section 7.6) and its epic review, both with the
settings below, which kept their keys.

Every QA pass goes to a host (`SymphonyElixir.RemoteRuns.QaPass`); a repository with no manifest
(`.symphony/manifest.yml`) holds it ("No manifest"), and one whose manifest on the base branch
Symphony's loader refuses holds it and its coding runs ("Invalid manifest", with the loader's
problems) until a push to the base branch changes the manifest; a branch's push that changes the
manifest into one the loader refuses is refused with the same problems, so no pull request
carries one. The loader reads the manifest as an architecture map (version 7): `parts` (dash-case
ids, closed kinds and platforms, the paths each owns), `connections`, `scenarios` and `shared`
paths; it upgrades an older version in memory, and refuses a map whose references do not resolve,
whose ids repeat or whose kinds and platforms do not fit, naming the place and the part. A push,
and `manifest_check` in a git workspace, also check the map against the tree: every tracked file
has one owner (the longest matching path; scenarios may share a test file, and a change to it
reaches each), every workflow is mapped, and no claimed path matches nothing; a push is refused
only for the problems its branch adds, compared file by file with the tree it forked from (its
merge-base with the base branch). A command the service runs without a shell and that has a shell
operator (`&&`, `|`, `>`) as a word MUST NOT make the loader refuse the manifest; `manifest_check` MUST report it, a push
MUST be refused when its branch adds it, and the step that would run it MUST NOT start it and MUST fail saying why. Its guards run in Symphony first, on
Symphony's clone of the repository at the PR
head, fetched from the PR's branch, or from the PR's own head (`refs/pull/<number>/head`) when its
branch is not known (`QaVerification.run_on_host/2`): the PR and CI checks, a carried pass, the
skip policy, the empty-change check, the QA seed and fixtures gate and the pre-checks. No
workspace, `before_run` hook or verification dev server is built on the Mac for it, and no
workspace is re-synced: a local "nothing to verify" GitHub's diff disagrees with fetches the
clone's origin once, reads the head again and decides again, and one that still disagrees pauses
the ticket. A head the clone cannot fetch is the run's error, retried as a failed run. A guard that ends the pass
records its outcome and dispatches nothing. A pass
that goes is placed by the platforms of its passes, the clients the change reaches
(`RepoManifest.placement/3`: an Android pass the emulator, a macOS app's pass a Mac's desktop, a
command line or web pass Linux), a coding run by the parts its change and its plan's `parts`
reach, the end-to-end scenarios that will run and, for a rework, the hosts of the QA passes that
failed (a backend-only change goes to Linux; a branch with no change, plan parts or failed pass
takes the repository's placement, `placement/2`): no host of the first place's kind holds
it ("no enrolled host takes linux runs"), hosts whose free places are all kept for GitHub jobs hold it as
"Room kept for GitHub jobs" and hosts with too little free memory for one more place as "Host low on memory"
(`SymphonyElixir.Infrastructure.VmLimits`, the limits a person set on each host), one that lacks a capability its products need holds it as "No host
with <capability>". Its spec carries the head its verdict binds to (kept in Symphony's clone on
the run's branch `qa/<identifier>`), the products' UI adapters, the agent steps of `phases.qa`
(one `qa_pass` step when it has none) and the pass's context. Its agent drives the products
through the runner's `ui_*` tools and ends with one `qa_verdict` call, which the runner holds.
A pass whose playbook has a step list to walk (`phases.qa.stepped`, `QaAgent.Steps.list/2`)
carries the pass instead (`qa.stepped`, `SymphonyElixir.RemoteRuns.SteppedQa`): its job marked
on a host, its steps with Symphony's host prompts (`priv/qa_steps/<kind>_host/`, which name the
`ui_*` tools) and the text only Symphony's record holds (each part of the QA prompt, the design
checks). The runner walks Symphony's QA steps on it as `QaAgent.Steps` walks them on the Mac
(`SymphonyElixir.Runner.QaSteps`): the build, launch, restart in a step's launch settings,
resize, health check and quit are answered with the `ui_*` tools (`ui_start_app`, `ui_stop_app`,
`ui_resize`, `ui_app_status`; `SymphonyElixir.Runner.QaStepDriver`); a step's page is the
product's `page` launch setting; the Gallery's comparison draws, of each catalog, the entries
that aren't drawn from the same on both sides (an adapter MAY tell it, `sources_sha256` in `catalog_list`; every entry when it doesn't) in one
run of its gallery (`UiSessions.draw_entries/2`), with no app started when the gallery's built program draws
it, the base's in a second pass of sessions on a checkout of the merge-base, by its own manifest, unless a pass of any
ticket already drew the same base, whose pictures and list of entries Symphony keeps, a set for each width, by the base's git tree and all else they are drawn from
(`SymphonyElixir.Runner.GalleryBasePictures`), and compares the
pictures as the Mac does, keeping the changed and new ones as evidence; where the pass stands is
kept in a file beside the workspace, so a restarted run goes on from it. `run.finished`'s
`qa.stepped` carries the pass's result in the `qa_verdict` tool's own shape, with what Symphony adds to
it (a marked step's `needs`, the design check's judgment), which Symphony reads back with the
verdict's own reader (`QaAgent.Verdict.from_record/1`), every field kept, and applies as a
stepped pass on the Mac (a pass that could not end is a block naming why). The
products' `app.services` run as containers beside the sandbox, on its network, each reachable at
its name, started before the walk and removed after it. The run's spec names their images
(`app_service_images`), and the host agent starts no other image for them, whatever the sandbox
asks for: the host's daemon pulls with the host's own internet access. In a code run no service
starts unasked but what its apps and tests need: the manifest's `services` are the catalogue of what the repository knows.
Before `ui_start_app`, or a call that builds the app again, starts an app environment in any run (coding, rework or QA), the
`app.services` of the product and of the products it connects to that do not run yet MUST be started, as the manifest of the
checkout the run works in says them at that moment (`RunServices.start_for_app/5`), so a service the branch's own change needs
runs without the agent asking. Every command of the apps MUST have the variables of all the services the run has. One that
could not start MUST be answered with its name and its own error, and nothing of the app starts then; the next start tries it
again, but for one a QA run could not start before its walk. An app that exits before it is ready, or is not ready in time, MUST be
answered with the end of what its own command printed, never with what its build printed before it. Before a test
runner runs (`run_tests`, or a tests step), the services it needs and that do not run yet MUST be started, within that run's time limit:
those its entry names in `services` (none for an empty list), with those the branch's own entry of the runner adds, else every service `required_by` the stage `tests` (one that names
`parts` only for test files of theirs, or for a run of everything). Their variables MUST be in the environment of the runner's
`before` steps and its command, under the manifest's own `env`, and they stay for the run (`service.started`, `by` `manifest`).
The tests MUST NOT read or write what the run's app, its seed or the agent's own commands store: on a server that has places, a test
runner's variables name the tests' own (the database `tests` of `postgres`, `mysql`, `mariadb` and `mongodb`, the database 1 of
`redis` and `valkey`, the bucket `tests` of `file-storage`), for every service the run has. A service that
could not start MUST be told as that, with its name and its own error, and as no result, never as a failed test; nothing of the runner runs then.
The run's agent also reads the catalogue and starts what its work needs with two tools the runner answers
(`SymphonyElixir.Runner.RunServices`). `services` answers, for every service or the one named,
whether the manifest declares it, whether it runs for this run, and its host, port and the
variables its clients read, with those that differ for the tests (`tests_env`) (`REDIS_URL`, `DATABASE_URL`, `MONGODB_URL`, `AMQP_URL`, `NATS_URL`, and for
`file-storage` the five a deploy gives: `FILE_STORAGE_ENDPOINT`, `FILE_STORAGE_REGION`, `FILE_STORAGE_BUCKET`,
`FILE_STORAGE_ACCESS_KEY_ID_FILE`, `FILE_STORAGE_SECRET_ACCESS_KEY_FILE`). The files of its keys and its buckets MUST
exist before an app or a test uses it; when they cannot be made, the service did not start, and the answer names it
with the server's own words. Its keys in a run are fixed, public test values.
`start_service` starts one (a name the manifest declares, as declared; a name the schema knows;
or a Docker Hub image) beside the ones that run, which keep running with their data (a request
with `add`), and answers the same details; one that runs already is left as it is. A service
added this way is an image the spec names or one of Docker Hub: the host agent refuses a name on
another registry (`422`, as for an image it could not pull), and a macOS host starts none (`501`).
The variables of the running services are in the environment of the run's later commands (the
agent's shell, machine steps, `run_tests`, `run_checks`), each start is recorded on the ticket
(`service.started`: the service, its image, and `by`: `manifest`, `conductor` or `agent`), every
service ends with its run, and each run starts with a list of its own. The Conductor attaches the
services a ticket's plan needs at planning: at any turn its answer may hold `services`, the whole
list of names the ticket's runs start with (at most 8; an empty list attaches none; left out, it
changes nothing), recorded as `services.attached`, the newest one counting
(`SymphonyElixir.TicketServices`). Every later run of the ticket on a host carries them resolved in
its spec (`services`, their images named in `app_service_images`), and the runner starts them
before the walk, so the agent finds them running. A service that does not start before the walk, attached
or a QA pass's own, keeps no other from starting and ends nothing: a `note` on the ticket names it with
why, and only an app that needs it is refused, naming it. The Conductor reads a ticket's services with a
tool of its own scope, `services`, from the manifest a run of the ticket would go by, its branch's own where it has one
(`RemoteRuns.Dispatcher.manifest_for/1`): for all or the one named, the same details and whether each is
`attached`; `running` there means started in the ticket's newest run on a host that has not ended. A missing image is pulled first, within
10 minutes. Each service holds half a CPU and 512 MB of the run's slot (`--cpus`, `--memory`, and
`--pids-limit`); too many for that share half the slot evenly, each at least 0.1 CPU and 64 MB (a
slot too small for its services starts none, naming why). The sandbox is held to what they leave,
at least half the slot, while they run. Once
they are removed, and whenever the host agent finds a sandbox it made before whose runner is not
running, the sandbox gets its whole slot back, even when no service ever ran; removing a sandbox
removes its services and changes no limits. The walk waits, within 3 minutes, until each is
running, healthy where its image declares a healthcheck, and answering a TCP connect from the
sandbox on the port it listens on inside its container (for a service the schema names, its
image's own: `5432` for `postgres`, `6379` for `redis`, ...; for any other image, the manifest
entry's `port`, never read as a host mapping). A pull or a service past its bound (naming the
service and the port that did not answer), a sandbox that cannot run the probe (named at once), a
service that exits, and a host that cannot start them (a macOS host) leave the products that need
them an environment fault naming the service. The run's `run.finished` carries `qa`: the verdict, the gaps
(`tool`, `adapter`, `reason`: tools an adapter does not offer, never findings), the evidence,
whether an app started, and the faults: what the host could not give a product, each of a `kind`
(`build`, the change's own code did not build: a `prepare` step or an `app.builds` entry exited
non-zero, with the `command`, its `exit_status` and the end of its `output`; `app`, its app built
but did not start, with its log; `secret`, the run holds no value for
secrets its app names, listed; `grant`, naming it; `adapter`, `services`, `host`; `not_closed`, an app the pass started still runs), every kind a
product met. A pass MUST close its apps and ask its host whether what they left is gone before its
result is sent, however it ended (its result, a stop in the middle of a tool call, a crash), its base's apps
with it, and MUST say one of three things, as they are then: closed and checked; still running, naming the app, a fault
beside the verdict, which it does not change; or not checked, with why (a host agent that restarted or is older, a
desktop account that is a person's, an Android device that does not answer, a look that ran out of time, a process whose
environment the system hides and that nothing tells is another's, named), a note on the ticket that is no fault and no block's cause. It MUST NOT
say an app is closed when no one looked. An app still running MUST keep the host's desktop from the next pass and from a desktop
job until it is gone, one that starts again under another pid each time it is ended included; meanwhile the host MUST NOT
offer its desktop to placement. A launchd job of the desktop user that was not loaded when the pass took the desktop MUST be
unloaded at its end, and no other: one that was loaded then, or whose take is not known, is left wherever it is from. What an adapter started MUST be found by a mark of its session in its environment, never by its name; an
app in an emulator, which stays, is ended and asked for on its device. The desktop's appearance a pass changed MUST be put back and
checked at the pass's end and at the agent's start, and one that is not MUST be said and keep the desktop as an app does. A pass whose runner is gone before it asked (a
cancelled run, a runner that crashed) MUST be ended and checked the same way by its host, of either kind, which reports what
still runs, was not checked or is gone since (`unclosed_passes`), by the pass's name after its agent started again too. It MUST look again after
a look that failed, and say what that one found. What holds the desktop MUST be reported with the pass that left it from
the moment it holds it, before the host knows whether the runner is gone: Symphony
notes each on the ticket of the pass's run, says gone only when the host does, and the host's `status` reads `Desktop held: …`
while something holds its desktop. A person MAY hold a macOS host's desktop from its Watch window (Control it yourself,
confirmed); while they do, a pass or desktop job that asks for the desktop MUST wait, and the window MUST say a run is waiting.
One person holds a desktop at a time. Control MUST end when the person gives it back, closes the window or loses its connection. Each take and release is noted on
the ticket of the run the window was opened from. A pass's app step that ran while a person held the desktop MUST run once
more on a fresh launch, and that run counts. The host MUST
look for what is left when its agent starts and whenever a pass or a desktop job takes the desktop. The evidence is found by the path the tool answered and by its artifact id, never by
a file name alone. Symphony applies it: pass, fail, blocked and inconclusive move the ticket; a run that ended without a verdict is a block naming why. A
`build` fault MUST fail the pass to `Rework` with the build's command, status and output, whatever verdict the agent recorded (a `fail` keeps its own
findings beside the build's), and MUST NOT become a fix ticket. A block
the agent gave no cause of takes the run's fault as its cause, for the self-heal lane: an app that built but did not start files a `dev_server` fix ticket in
the project's repository, with its log, and holds the ticket on it; an adapter, service or host
fault, or an app still running on the host (`not_closed`), files a `qa_environment` fix ticket in Symphony; a missing grant or secret takes the access
hold at once, its pause line naming the grant or the secrets, and files nothing. A block the agent
gave without a cause keeps its own words beside the fault's. A run
whose agent turn a provider's usage limit ended, or whose agent could not reach or sign in to the
model API, carries it in `run.finished` as `usage_limit` and is held (Section 8.4.1): no verdict, no report, the ticket's state untouched, never a block and never a
blocked attempt. The QA report lists the gaps under `### Gaps (not failures)`. The pass's prompt
ends with the products it drives: each product with an app environment, the UI adapter that drives
it (its `ui.adapter`, else its platform's default), the tools that adapter declares `limited` or
`unsupported` in its `capabilities.json` with the limit or reason, and its catalog, if any, listed
with `ui_catalog_list` and opened with `ui_open` `{component, state, window, appearance}`.

The epic review's pass goes to a host the same way (`QaPass.review_epic/3`): at the head of the base branch, which Symphony's clone keeps, with the
epic review's prompt in its host form. That form names the run's sandbox checkout, not a worktree,
lists the CI runs Symphony read on the commit before the pass (workflow, status, conclusion, URL, or
that they could not be read) in place of `gh` and `github_ci_log`, which the sandbox lacks, and asks
for the paths the `ui_*` tools answered as evidence. Its run's end is not applied as a ticket's QA verdict: it is handed back to
the epic review that waits on it, which judges it (verdict, gaps, evidence, a
host fault as the block's cause), and recorded as decided. A run that could not start or did not
end as a pass is the review's error: no verdict is recorded and the epic stays in `Epic Review`
to run again; a usage limit is held.

Fields:

- `max_turns` (positive integer, default `20`), `timeout_ms` (positive integer, default
  `1800000`)
  - The QA agent session. Its harness, provider, model, effort and command are the `qa` run
    kind's (`runs.qa`, Section 5.4.8c).
- `skip_globs` (list of strings, default `[]`): extra paths that count for nothing in QA's
  reach, as docs and tests do.
- `playbooks` (map, default `{}`): per-kind overrides. A built-in kind takes `enabled` (its
  `paths` are ignored: the repository's map decides what it drives); a new kind needs `paths` and
  `prompt`, and runs when a changed file matches them. The built-in `macos_app` kind also takes
  `build` and `app`; the app a pass drives is the one its
  manifest product builds and starts, so neither command runs. The built-in `macos_app`, `android_app`
  and `web` kinds are on when a part of the repository's manifest that is no catalog has an `app` on
  that platform, and off otherwise, whatever the settings hold. In a repository with no manifest
  `macos_app` is off unless `build` and `app` are both set. No playbook
  holds the window's size or the appearance the app opens in: whoever opens the app names them. Its
  `window_width`, `window_height`, `appearance`, `dev_server_port` and `launch_env` are removed from a
  file that still sets them. No kind takes `dev_server` or `live`: a playbook that sets
  either fails validation ("auto_review.playbooks.<kind>.<key> is gone: the server a QA pass starts
  is a product of the repo manifest (app.needs)"), and a file
  that still has them is migrated (both go, and with the `macos_app` playbook's `live` or
  `dev_server: true` so does `verification.dev_server`). In a repository with no manifest the built-in `web` kind is off unless
  `verification.enabled` is true and `verification.dev_server.start_cmd` is set. The built-in `android_app` kind also takes `build`, and with no manifest is off unless it is
  set; its app is the manifest product's. The `macos_app` kind's `requires` and
  `build_timeout_ms`, which only the retired Mac QA host read, are removed from a `symphony.yml`
  that still sets them (migrated, with a note); a `WORKFLOW.md` that still sets them loads, and
  nothing reads them. A repository's
  `WORKFLOW.md` MAY set `auto_review.playbooks` too; for that repository's QA passes each kind is
  merged over this map key by key, the repository's value winning.

Deprecated keys. These load during the deprecation window, each with one warning per loaded
config naming what replaced it, and have no effect: `enabled`, `state`, `max_concurrent`,
`max_fix_attempts` and `run_on`. They are removed from the schema once the window closes.

The `acceptance_gate` block is deprecated the same way. Its agent settings (`runtime`, `command`,
`model`, `effort`, `max_turns`, `timeout_ms`, `max_concurrent`) and `escalate.inconclusive_limit`
have no effect; `mode` only derives a repo's `manual_review`
when that is unset (`repositories[].manual_review`). Its `escalate` rules (and a
`repositories[].acceptance_gate.escalate` override) are still read, by Code Review (Section 7.6,
**Escalation rules**), until the block is removed and the rules move with it.

The QA agent:

- **A ticket with a plan.** A run of a ticket whose history holds a `plan.written` reads its ask,
  its plan and its checks where a run of any other ticket reads the description: the implementation,
  rework, review and QA prompts carry `## Ask`, `## Plan` and `## Checks`; QA walks the plan's `qa`
  checks, and every other check the plan proves by QA or against a design, and judges nothing
  else, and QA MUST NOT be skipped while one of those is open; before the merge the Conductor's
  facts name every check still open; the `outcome` checks are the acceptance criteria; a
  `check.proved` with `by: test` is complete when recorded (**Walkthrough proofs** below), and QA records a
  `check.proved` (`by: qa` or `design`) for each check it saw pass. The ticket MUST NOT be handed
  off to Code Review while a check a test or a search proves is open. A proof by a test or by
  an attached file of the repository is a run's claim, and the `plan_checks` step MUST judge it
  before the handoff against the run's checkout, never from what a run wrote: a proof by a test
  counts while the checkout holds the test file and the test it names. Whether a step, a tool or CI
  ran that test, passed it or skipped it MUST NOT be asked: a failing test step returns the run to
  the code, and a red check on the pull request goes to CI Fix. A proof by tests names one or
  several, each by its file and, unless the whole file is the proof, its name as the file writes it,
  and counts while the checkout holds all of them; one that names no file, or that
  the checkout does not hold, is not found. The call that records a proof MUST judge it as this step does and refuse, with
  the same words and nothing recorded, one the step would refuse; in a run on a host the runner looks for
  the tests in its checkout before it sends the call. A proof by
  an attachment counts when its `evidence` is an event of the ticket, or a file the checkout still
  holds. A proof that does not hold MUST fail the step with its reason and MUST be recorded as a
  `check.reopened`, so the check reads open. While every check still open has a request of the run to
  waive it (`check.waiver_requested`) without an answer, the step MUST wait for the Conductor's
  answer: it does not fail, return to the code or ask the person. The Conductor MUST look at a
  request at once, whatever its watch's limits, and answer each check: waived, or refused with what
  the run should do instead, on which the step fails with those words. The person is asked only when
  the Conductor or its watch is off, or its turn on the request ended without an answer twice (a turn its provider did not take is none). A
  request still waiting after a restart is looked at then. A plan whose layers
  hold `screen` or `gallery` MUST NOT be scoped to "nothing on screen". A path match alone MUST NOT start the `macos_app` QA pass of a groomed ticket whose plan says nothing on screen changes, holds no check QA proves (`proof: qa` or `design`) and is not asked live; a `qa:macos_app` label still runs it. A prompt MUST
  carry what is asked now, whole and once: what a person wrote (`linear`, `control`, `message`)
  always stands, and a `parent` ask replaces only the parent's earlier ones. The Linear description of
  such a ticket is a projection Symphony writes and no run reads: `## Ask` (every ask, word for
  word, oldest first), `## Plan` (the plan's summary) and `## Checks` (one line per check with its
  state), above Symphony's own blocks, written again when an ask, a plan version, a proof or a
  waiver is recorded, in the pause projector's description pass; the walkthrough's `Proved by:`
  block below is not written there. A ticket with no plan keeps the behaviour below. No write of
  Symphony's to a filed ticket's description reads it back from Linear: each starts from the text
  Symphony last wrote, kept on the ticket's record, else the description the record took at filing.
- **Walkthrough proofs.** The person writing a ticket describes the user's flow in plain steps and
  names no test and no check. The implementer, who writes the tests, ends each step a test of its PR
  covers with `Proved by: <test>` through `linear_record_walkthrough_proofs`, which records each
  proof as an `evidence` event on the ticket's history, naming only tests in the PR and never a check;
  a proof naming a test Symphony cannot find in the checkout MUST be refused when it is recorded. A
  step ending in `Proved by: <test>` is proved by that test; the older `Proved by: <check> › <test>`
  MUST still be read as proved by the test, its check name changing nothing; `Proved by: QA`, or no
  line, is a QA step. A `Proved by:` inside inline code is a quotation in the step's prose, not its
  proof, and MUST NOT be read as one. **A test proof is complete when it is recorded, and CI gates
  the merge**: this holds for a walkthrough step and for a plan check a test proves. CI runs the test
  on the pull request, and a red check blocks the merge. A QA pass MUST NOT read or wait for the pull
  request's CI on a proof's account: the proved steps reach the QA agent as proved, named with their
  tests, and QA does not walk them.
- QA selection is deterministic and runs before any agent: a `qa:skip` label skips; a
  `qa:<kind>` label selects that playbook; otherwise QA covers every client the change reaches on
  the repository's map (`.symphony/manifest.yml`, `RepoManifest.Reach`), one pass per client and
  platform, never a default and never a guess. Each changed file goes to its owning part (the
  longest matching path); the change reaches every part that uses, runs in or catalogs a reached
  one, and every part with a connection to one (an API change reaches its clients). A test file, a
  `shared` entry reaching nothing (docs) and a `skip_globs` path reach no part. A built-in playbook
  runs for the passes on its platform (`cli`: a client on no platform; `macos_app`: `macos`;
  `android_app`: `android`; `web`: `web`); the catalogs that show a reached part of the pass's
  client on its platform are the pass's instrument, every one, and a catalog is never a pass's
  subject: a change reaching only a catalog gets machine checks only. The `cli` playbook also runs
  for a `## User walkthrough` section in the issue. A change reaching no client is skipped. With no
  map, or a map that owns none of a changed file, every enabled playbook runs, the reason saying
  why, and walks every QA check of the plan, in each pass when labels pick several: no check is
  routed by client or listed as not covered, since nothing placed the change. The reach (parts, passes and catalogs) is recorded on the ticket (`reach.traced`). A change
  reaching several clients or platforms gets one QA run per pass, one after another, each placed by
  its platform with its own playbook and catalogs, and the playbooks no pass names in one run more;
  each pass's verdict is recorded (`qa_pass.judged`). The ticket's verdict combines them: a pass
  whose change did not build sends it to `Rework`; else the worst verdict (fail, blocked,
  inconclusive) is the ticket's, naming its pass, and all passed is a pass. A pass that does not
  end (held, or its run failed) ends the QA run there; the next QA run runs every pass again, since
  verdicts bind to the head. A plan's QA check that names its client and platform (`part`,
  `platform`) is walked by that pass alone, one that names none by every pass; one whose client and
  platform no pass of the change drives is walked by none, listed on the verdict as not covered,
  and stays open, so the ticket does not merge until a pass proves it or the plan changes.
- Every QA pass MUST run on a host, never on the Symphony host, where PR code would run with the
  operator's access. Its agent drives each product through the `ui_*` tools the runner serves,
  each through the product's UI adapter: `web-playwright` (a browser on the product's `app`),
  `macos-appium` (Appium's Mac2 driver, on a macOS host's desktop) and `android-appium` (an
  emulator in the sandbox). The Symphony host MUST NOT start a dev server, a browser, an
  emulator or an app for a QA pass. A tool an adapter does not offer answers `gap`, reported with
  the pass and never a finding; a tool that answers `environment_fault` names what the host lacks.
- The QA agent MUST NOT judge a step against a stand-in it wrote for the system under test (the
  project's own server, API or CLI, or the database it stores in); a stand-in replaces only an
  outside service. When the project's server cannot build or start, the steps that need it are
  `blocked`.
- On a macOS host the sandbox's user MUST NOT reach the desktop: the host agent runs a pass's UI
  adapter as the desktop user (`symphony-desktop`), in a desktop session that holds the host's
  desktop lock for the whole pass (`host_agent/internal/desktop`), so one pass or desktop job at a
  time drives the screen, in the order they asked; the host reports who has the desktop and who waits (`desktop`). Screen Recording and Accessibility are granted to that user on the host
  only, never to Symphony or the agents it spawns on the Symphony host.
- A pass opens the app for each QA check at the window size and in the appearance the check names,
  and anywhere no check says at its QA target: its first check's, else the size the app itself opens at,
  its `minimum` when it declares one, else the first size its manifest lists. With no size named by a check,
  the catalog is drawn at that `minimum`, else at every size the app declares, each picture named by its size;
  an app that declares none has its catalog's comparison refused, saying what to declare. Symphony MUST NOT put in a size or an appearance neither a check nor the app names. In a
  pass with no check to walk, what no one names is left to the app when Symphony opens it to see that it
  starts, the start's record says so, and the catalog is drawn in every appearance the app declares. It MUST judge another appearance or size only when the ticket is about it (its ask or plan names
  that appearance, a small window or a specific size, or the change is to how the app adapts to
  them), or, for the design, when the app's playbook asks for it: a `web` and an `android_app` design
  check MUST judge light and dark. The design a screen is judged against is, in order, the Screens and files
  attached to the ticket or its parent, then the documents the repository's manifest declares
  (`design_documents`, each a `path` in the repository and what it `covers`). A document the pass's
  checkout does not hold MUST NOT be named. For a repository that declares none, the prompt MUST say so and
  name what stands in: the app's existing screens and, when the map has a catalog, its changed stories.
  `ui_start_app` MUST start the app only in the settings the product's `ui.launch_settings`
  allows, and `ui_resize` sizes its window. For an app whose `appearance` setting says what its page's local
  storage holds in each appearance, `ui_start_app` MUST store exactly that before the first page loads, and
  `ui_appearance` MUST store it in the running app and load its page again, saying so; neither switches the
  system's light and dark for it. Whether the page drew the switch MUST be told from two pictures of it freshly
  loaded, one in each appearance, never from what a load alone changes.
- A part's `ui` MAY name the app's places (`places`): each with its params, the launch settings it
  cannot open without, the test data that holds its params' examples, one way to open it (`url`,
  `deep_link`, `request` or `steps`) and a proof. Opening one MUST be the same on every platform:
  Symphony's shared code opens it through the adapter's methods and answers the place only once its
  proof is read on screen (an app's own answer to a request is never the proof), else an error of the
  closed list with what was expected and what is shown. It MUST NOT start the app again unless the place
  names launch settings the app does not run in, and then it says so. A place's proof MUST use each of its
  params, so one record's page never passes for another's. An app that takes requests opens what one asks
  for as its first launch would (no filter, search, selection or sheet of before), and takes each once.
- A `ui_find` nothing matches MUST answer a result, never a failed call: an empty list of elements, with
  words that say so and the names on the screen most like the one asked for. It MUST stay a failed call when
  nothing was searched (no app started, a refused argument, a `within` that names no element, an adapter's
  failure). An action whose target nothing matches, and a wait whose element never shows, MUST fail.
- A `text` no element's text contains MUST be looked for in the elements' names, the whole name before a part
  of one, on every platform and in a find, a target and a wait alike: a row, a field or a dialog has a name
  and no text. It MUST NOT be when a `name` is given too, nor for a place's proof or steps.
- An action's answer MUST say the screen changed, or did not, only where the adapter knows it, and
  otherwise leave it out.
- A plan's new check on a client that declares places MUST name one (`setting.place`), and a place, a
  param or a fixture folder that does not exist (nor is added by the change) MUST be refused when
  the plan is written, naming the ones there are; so MUST a check set on other data, another appearance
  or another page than the launch settings its place opens in, and neither silently wins over the other.
- A check's fixture MUST reach the app in the directory setting of its `ui.launch_settings` that holds
  the folder, whatever the app names it. A fixture no one of them holds, or a setting the app does not
  declare, MUST end the step as an environment fault: the app MUST NOT be started without it. An app
  with no directory setting MUST be started as it is, on a check with a fixture too: its data is held
  another way (its server seeds it), and the plan and the walk MUST be told no fixture was applied.
- In a stepped pass Symphony MUST put the app on a check's place, at its window size and in its
  appearance, and read the proof, before the step's session starts. An app another step drove that does
  not get there is started anew once; one that still does not ends the step as an environment fault with
  what is shown and its picture, with no session. When the app failed to show the place (its
  proof did not show, or the app said so, ended or hung as it was opened) and the change reaches it (as `symphony:qa_places` reads it), what the review raises on it stays a finding and the pass
  fails, with the fault and its picture on the step. Otherwise (a place the change does not reach, or any other
  cause, which Symphony MUST NOT say the change may have had a part in) it is no finding about the change: the pass is `blocked`, and the review's text MUST be kept on the ticket
  with the fault.
- The stepped pass's `symphony:qa_places` step opens, with no agent, every place the change reaches (its
  entry, or a file of its screen; every place, for a change to the code that opens them,
  `places_opened_by`), each from another one, and proves it: a proof that also
  holds elsewhere fails. It names each place that failed and why.
- A plan's new check whose `setting` names no window size, for a client with a window of its own, or no
  appearance, for one that declares any, MUST be refused when the plan is written, naming the ones the
  client declares. A stored check that names no size runs at the size the app itself opens at,
  when it declares any. When a pass's checks leave a size or an appearance the app has unnamed, the pass MUST end
  `blocked` before a host is taken, its reason naming each check and what the app declares, and the
  Conductor's `after_qa_blocked` turn names them in a new version of the plan, once per change; a second
  such pass asks the person.
- Sizes, frames and distances MUST reach and leave an agent in the px the app is laid out in, on every
  platform; a picture keeps the screen's full resolution and MUST state its density and size apart.
- `ui_start_app` MUST be told the window's size, for a product with a window of its own, and the
  appearance, for one that declares it. It MUST refuse a call that names none before anything
  starts, naming the sizes the product declares, and MUST answer the size the window has. An agent MUST be
  told what a start takes before its first one, in any run that has the tools: `ui_places` answers, with no
  app started, each product's window sizes, its launch settings with the values each takes, which of them
  must be named, and an example call, and the prompt of a coding run with a web product says the same.
- A picture MUST name what it shows: the app's `window`, a `crop` or the whole `screen`. A call that
  names none MUST be refused before anything is done, in words that name the choices; a window's
  picture MUST say what the app has open that it leaves out.
- A `pass` with `scope: none` (the change has nothing on screen to judge, by the agent's answer or
  because the QA policy found no changed path matching any selected playbook's `paths` and no
  `## User walkthrough`) MUST be recorded `pass` only when the pass started the app (a
  `ui_start_app` that succeeded; in a stepped pass, a build step that passed and a launch step that
  started the app and found it healthy); otherwise it is `inconclusive`, saying which is missing. An `inconclusive` pass is the QA
  run's omission, never an environment fault: it MUST be rerun once on the same change and then
  pause the ticket on a Needs Decision hold, and MUST NOT reach the self-heal lane. With the
  Conductor's `after_qa_blocked` junction on, its turn runs first and its route or question takes
  the place of the rerun and the hold.
- The QA agent MUST run in the ticket's sandbox on a host, on the runner's clone at the PR head SHA
  (the run's branch `qa/<identifier>`), with a tool scope limited to read-only Linear/GitHub tools,
  the `ui_*` tools and the `qa_verdict` tool, offered to QA sessions only, through which the
  agent records its verdict as its last act: `verdict` (`pass`, `fail` or `blocked`), `summary`,
  `steps` (`name`, `status`, `details`, `evidence`), `findings` (each with `step`, `viewport`,
  `expected`, `actual`, `evidence`, rendered to one report line), `reason`, `needs_person`,
  `needs_dev_server`, `covered_by` and `scope`. The tool answers a verdict it cannot read with the
  error so the agent can call it again, and the last verdict the session recorded is the pass's
  verdict the moment it arrives: it wins over the turn's text, even when the turn then ended
  empty, failed or hit the token limit, and the QA report is rendered from it. The same object as
  JSON in the agent's final message is the fallback for one release. Both are read leniently: a
  verdict or step status in any case or a synonym (`PASS`, `failed`, `block`), `findings` and
  `steps` as a list or a single object, and `needs_person`/`needs_dev_server` as `true` or
  `"true"`. A turn that ends without a verdict SHOULD get one follow-up turn in the same session
  asking for the `qa_verdict` call. A follow-up that comes back empty (the agent process exited, or
  its turn was finalised with no answer) MUST NOT spend one of the pass's attempts: the pass runs
  again once in the same run, logged as `qa_verdict_missing`, with its tokens added to the run's.
  A run error or an answer still unreadable after that counts as `blocked`. The session stops at
  `execution.limits.tokens_per_issue`.
- The QA prompt and the built-in playbooks MUST tell the agent not to run the test suite, `make all`,
  coverage or static analysis such as Dialyzer: CI runs them on the PR head beside the pass and gates
  the merge, and the epic review judges a criterion that only asks for tests or CI to pass by CI's runs on the
  base branch head. QA exercises the change the way a user would.
- The epic review MUST NOT start its agent while a workflow run on the base branch head it reviews
  is still unfinished: it records no verdict, leaves the parent in `Epic Review`, and starts again
  after a fixed wait without counting a retry attempt, a dispatch-loop run or reaching the self-heal
  lane. A run still unfinished two hours after it was created, or runs that cannot be read, are not
  waited on. The wait on one commit MUST be bounded: once it has lasted an hour (from the first wait
  on that commit, recorded in the ticket-state record), the review is not started again and the
  ticket is held `Blocked` with `waits_on.type` `ci_wait` and a reason naming the commit and the
  workflows still running, which a person lifts with `Unblock`; the next wait starts from zero.
  The hold MUST also lift by itself once CI on that commit completes, success or failure: a
  `workflow_run` or `check_suite` delivery that completed on the commit, or the release-build
  watch's read of a finished run on it, whichever comes first, clears it and the review is
  dispatched at once, never on a timer. A completion on another commit changes nothing.
- The epic review MUST NOT judge a failed workflow run on the base branch head it reviews before it
  reran it once: once every run on the commit finished, it reruns the failed jobs of each failed run
  (`gh run rerun <id> --failed`) and waits for the rerun as for an unfinished run, the wait on that
  commit starting from zero again. The rerun MUST be made at most once per commit: it is recorded
  on the ticket (a `ci_rerun` signal bound to the commit, carrying the failed jobs' and tests' names
  read before the rerun) before it is made, and a review that cannot record it MUST NOT rerun. A run
  green on its rerun MUST be recorded as a `ci_flake` signal on the epic (the commit, the runs, the
  job and test names), once per commit, and files no follow-up; a run red again is judged and filed
  as any red run. The review's report SHOULD name what the rerun found.
- The PR QA prompt MUST list the agent-protected paths (`WORKFLOW.md`, `.agents/skills`, the project
  `.claude` settings and the rest an agent's sandbox denies writes to) and tell the agent to mark a
  criterion that only a change to one of them can meet `skipped`, naming the follow-up ticket, when
  a sub-issue or a `note` on the ticket's record hands it to a person. A criterion a change elsewhere could meet, such as
  under `docs/`, MUST NOT be skipped this way.
- Each pass rewrites one `## Symphony QA Report` issue comment (written by
  Symphony only) and records a run with `kind: "qa"`, tokens and
  runtime in the run store. The verdict's move MUST NOT wait for that comment
  or for the files uploaded with it.

#### 5.4.18 `notifications` (object)

Fields:

- `enabled` (boolean)
  - Default: `false`.
- `redact_titles` (boolean)
  - Default: `false`.
- `channels` (list)
  - Each channel requires `kind`.
  - Supported `kind` values: `slack`, `webhook`.
  - Slack channels require `webhook_url` when notifications are enabled.
  - Webhook channels require `url` when notifications are enabled.
  - `events` is an OPTIONAL list drawn from: `pr_opened`, `awaiting_review`, `run_failed`,
    `issue_completed`, `budget_exceeded`, `reviewer_commented`, `rework_pushed`, `ci_failed`,
    `ci_escalated`, `qa_passed`, `qa_failed`, `usage_limit_paused`, `usage_limit_headroom`,
    `usage_limit_resumed`.
  - `headers` is an OPTIONAL map of webhook headers.

### 5.5 Prompt Template Contract

The Markdown body of `WORKFLOW.md` is the per-issue prompt template. Repo-local front matter MAY
also define `prompts.pr` as a PR-mode prompt template for explicit PR runs.

Rendering requirements:

- Use a strict template engine (Liquid-compatible semantics are sufficient).
- Unknown variables MUST fail rendering.
- Unknown filters MUST fail rendering.
- A template names one of Symphony's tools with the `tool_name` filter (`{{ "run_tests" | tool_name }}`)
  and a family of them with `tool_family` (`{{ "github_" | tool_family }}`). The rendered prompt
  MUST print the name the run's own harness calls the tool by (Claude Code: `mcp__symphony__run_tests`;
  Codex: `run_tests`), and a name that is no tool of Symphony's MUST fail rendering. Text Symphony
  adds to a prompt in code names tools the same way. A name written without the filter is printed
  as written. A prompt that is no Liquid template (a QA playbook, a QA step's prompt, the
  Conductor's prompt files) names a tool with the marker `{{tool:run_tests}}` and a family with
  `{{tool_family:github_}}`, filled the same way when the prompt is given to its agent. A tool's
  description and a tool's answer that name another tool MUST name it the same way: by the name
  the harness of the session that serves the tool calls it.
- Before the rendered issue template or PR template, prepend a managed Symphony runtime context.
  That context MUST cover workspace-only execution, untrusted Linear/GitHub/CI/tool-output
  handling, scoped Linear/GitHub tool preference, obvious secret paths, never
  launching an app or window on the host (UI screenshots come from offscreen rendering or the QA
  pass), and final response expectations. Repo `WORKFLOW.md` templates SHOULD NOT be required to restate these
  Symphony-owned rules.

Playbook line:

- A body line that is exactly `{% render "playbook" %}`, apart from surrounding whitespace, MUST be
  expanded when the workflow is loaded, before the template is parsed. It becomes Symphony's
  playbook partials, each as a `{% render %}` line on its slot (continuation_context 10,
  issue_context 20, default_posture 30, scoped_tools 40, status_map 50, ticket_types 52,
  pr_feedback_sweep 60, ci_triage 70, escape_hatches 80, review_brief 95,
  completion_bar 100, guardrails 110, out_of_scope_backlog 120, dependency_guardrail 130, ci_conventions 140), merged with the repo's instruction files, ordered by number. Sections are
  joined with a blank line. `ticket_types` renders with a left-trimming tag (`{%- render %}`), so it
  adds nothing, not even a blank line, for an untyped ticket.
- The expansion MUST put the sections that read no ticket first, in slot order, then a line
  holding the `{{ ticket_marker }}` variable, then the sections that read the ticket, in slot order:
  a partial whose `vars` name `issue` or `attempt`, and an instruction file that names `issue`,
  `attempt`, `pr`, `reviewer_comments`, `ci_failure` or `pr_conflict` in a Liquid tag. What stands
  before the marker is the same text for every ticket of a repo and run kind.
- A prompt built from such a workflow has two parts: the managed context, the ticket tools and the
  sections before the marker; then what the run's kind records, the ticket's sections and
  everything appended for the ticket. The marker renders as a value no ticket's text can hold,
  and the built prompt carries the line `<!-- symphony:ticket -->` between the parts. A marker
  written in a ticket's own text MUST be removed. A harness that caches its system prompt SHOULD
  send the first part as one; any other harness MUST get the two parts as one text.
- Instruction files are the files named `<digits>-<name>.md` in the directory
  `playbook.instructions` names, relative to the workflow file (default `.symphony/instructions`).
  A file's number is its slot; on a tie the partial comes first, and files with the same number
  sort by name. Other files are ignored, and only regular files count: a symlink or directory with
  such a name is skipped, on a git ref as on disk. Each file's trimmed text goes in as written, so
  it renders with the same variables as the rest of the body. A file holding the playbook line is
  an error, as is a directory or file that cannot be read; a missing directory has no files.
- A partial's render line passes each variable its header's `vars` list names under the same name,
  except `lockfile`, which takes the string `playbook.lockfile`. Without `playbook.lockfile`, a
  partial taking `lockfile` (`dependency_guardrail`) is left out.
- `playbook.partials` maps a partial name to a slot number, to move a listed partial or add another
  shipped one, or to `false`, to drop it. An unknown partial name, a slot that is not a
  non-negative integer or `false`, an absolute `instructions` path or one with `..`, and a
  `lockfile` with quotes or braces are configuration errors.
- A body without the line MUST render unchanged, and the front matter is never changed by the
  expansion.
- The config MUST come from the workflow file's own front matter, split off before the expansion;
  no instruction file text may reach it. Expanded text kept for a later load (the `ref` snapshot)
  MUST start with that front matter, or an empty `---`/`---` block when the file has none, so that
  instruction text opening with `---` stays in the body.
- Instruction files are not agent-protected (Section 9.6). They reach a run only from the
  workflow's source (`workflow_source`, Section 5.1): with `ref`, the fetched base branch, so a
  run's own branch or checkout never changes its prompt. `symphony workflow preview` renders the
  expansion with the files next to the workflow it previews.

Template input variables:

- `issue` (object)
  - Includes all normalized issue fields, including labels.
- `pr` (object)
  - Present for PR-mode runs.
  - Includes normalized PR fields such as `number`, `url`, `title`, `body`, `state`, `base_ref`,
    `head_ref`, and operator `intent`.
- `attempt` (integer or null)
  - `null`/absent on first attempt.
  - Integer on retry or continuation run.
- `agent` (object)
  - `kind`: the run's harness (`codex` or `claude`).
  - `display_name`: human-facing agent name (`Codex` or `Claude`).
  - `update_label`: dashboard/update label such as `Codex update` or `Claude update`.
- `repo_key` (string or null)
  - Matched repo route name when known.
- `reviewer_comments` (list)
  - Normalized reviewer comment context injected by PR review polling when available.
- `ci_failure` (object or null)
  - CI failure context injected by CI polling when available.

Fallback prompt behavior:

- If the workflow prompt body is empty, the runtime MAY use a minimal default prompt
  (`You are working on an issue from Linear.`), still preceded by the managed runtime context.
- If a PR run is dispatched and `prompts.pr` is absent or blank, the runtime MAY use a built-in PR
  prompt that treats PR fields as untrusted data and instructs the agent to push to the PR head
  branch without creating a new PR, still preceded by the managed PR runtime context.
- Workflow file read/parse failures are configuration/validation errors and SHOULD NOT silently fall
  back to a prompt.
- If project guides are enabled and at least one configured guide is present, the runtime MAY append
  a `## Project conventions` section after the rendered workflow prompt. If no configured guide is
  present, the section SHOULD be omitted rather than rendering an empty heading. A prompt whose last
  section is a structured-output contract (such as the reviewer's JSON verdict) SHOULD get the section
  inserted before that contract, so the contract stays the last thing the model reads.
- When settings are known, the runtime SHOULD append a poller-aware PR-feedback/CI posture derived
  from config so repo `WORKFLOW.md` templates need not restate it. When the PR-review poller is
  active (`pr_review.mode == "polling"`), the agent is told PR review feedback arrives via Symphony
  re-activation (continuation prompt) and to wait rather than poll `github_*` itself; otherwise the
  agent is told to gather review feedback itself. The CI half follows the CI poller's enablement
  (`pr_review.mode == "polling"` and `ci.enabled`) independently. When settings are unavailable the
  section SHOULD be omitted.

### 5.6 Workflow Validation and Error Surface

Error classes:

- `missing_symphony_file`
- `symphony_parse_error`
- `symphony_file_not_a_map`
- `invalid_symphony_config`
- `missing_workflow_file`
- `workflow_parse_error`
- `workflow_front_matter_not_a_map`
- `invalid_repo_workflow_config`
- `template_parse_error` (during prompt rendering)
- `template_render_error` (unknown variable/filter, invalid interpolation)

Dispatch gating behavior:

- Workflow file read/YAML errors block new dispatches until fixed.
- Template errors fail only the affected run attempt.

## 6. Configuration Specification

### 6.1 Configuration Resolution Pipeline

Configuration is resolved in this order:

1. Select and load `symphony.yml` (explicit runtime setting, otherwise cwd default).
2. Parse YAML into a raw operator config map.
3. Coerce and validate the operator config with the system schema, including `repositories:` routing
   validation.
4. Select the repo for this settings lookup:
   - explicit `repo_key` for routed issue work;
   - primary repo (`default: true`, otherwise first repo) for no-repo fallback.
5. Load the selected repo's `WORKFLOW.md` from its workflow source (Section 5.1).
6. Parse repo workflow front matter into a repo-local config map and prompt template.
7. Merge system config with the selected repo-local config.
8. Apply built-in defaults for missing OPTIONAL fields.
9. Resolve `$VAR_NAME` indirection only for config values that explicitly contain `$VAR_NAME`.
10. Coerce and validate typed values and semantic requirements.

Environment variables do not globally override YAML values. They are used only when a config value
explicitly references them.

Value coercion semantics:

- Path/command fields support:
  - `~` home expansion
  - `$VAR` expansion for env-backed path values
  - Apply expansion only to values intended to be local filesystem paths; do not rewrite URIs or
    arbitrary shell command strings.
- Relative local paths are expanded by the implementation's path expansion rules, which in the
  Elixir runtime means relative to the current process working directory.

### 6.2 Dynamic Reload Semantics

Dynamic reload behavior:

- The Elixir implementation polls repo `WORKFLOW.md` files and keeps each `WorkflowStore` on the
  last known good workflow when reload fails. A workflow read from disk with a playbook line
  (Section 5.5) also reloads when one of its instruction files is added, removed or changed.
- For `workflow_source: ref`, the workflow is re-read from the remote base branch at startup,
  on every dispatch after the pre-dispatch fetch, and when a push to the base branch (or a pull
  request merged into it) is delivered by the GitHub webhook, after fetching the base, so a change
  pushed to the base branch applies to the next dispatch without restart or poll. A missing or invalid workflow on the ref is logged and the
  last known good workflow is kept. A workflow whose prompts do not render (Section 5.5) MUST count
  as invalid: when it reads the ref, Symphony renders each prompt for a sample ticket, strictly and
  with the variables a run gets, as a first run and as each other coding kind's with everything a run
  can have pending, with the step list on and off, and the error names each unknown variable, filter
  or partial. One that does not render because the running build is behind its base branch
  (Section 8.2's instructions hold) MUST be taken as it is, with no error. A first workflow that does
  not render, with no good one to keep, is taken with its error. Until the ref has been read once, the local file is read
  with a warning, and readers switch to the ref without restart once it resolves.
- `symphony.yml` is re-read through the config layer during runtime operations such as dispatch,
  watchdog handling, and snapshots. The Elixir implementation validates an edited `symphony.yml`
  (schema and routing rules) before it replaces the running config: an edit with an unknown or
  removed key or an invalid value is rejected, the last good config keeps running, the rejected
  file is not read again until it changes, and `GET /api/v1/setup` reports it as a problem until
  the file loads.
- Changes to `symphony.yml` values that affect OTP child topology, including the `repositories:` list,
  primary repo selection, PR/CI poller enablement, verification supervisors, and HTTP listener
  binding, require restart unless the implementation explicitly supports live rebind/re-supervision.
- The orchestrator refreshes selected live state from config, including polling cadence and global
  concurrency limit.
- A reload that changes what dispatch reads (the configured repositories, a
  repository's active and terminal states, labels, assignee and ticket priorities, the agent slot
  limits and token budgets) SHOULD run a dispatch cycle at once, coalesced with one in flight, so a
  ticket the change frees does not wait for the next poll. A reload that leaves them as they were
  runs no extra cycle.
- Other settings are read at point of use by their owning modules and apply to future dispatch,
  retry scheduling, reconciliation decisions, hook execution, and agent launches where applicable.
- Implementations are not REQUIRED to restart in-flight agent sessions automatically when config
  changes.
- Extensions that manage their own listeners/resources (for example an HTTP server port change) MAY
  require restart unless the implementation explicitly supports live rebind.
- Implementations SHOULD also re-validate/reload defensively during runtime operations (for example
  before dispatch) in case filesystem watch events are missed.
- Invalid reloads MUST NOT crash the service; keep operating with the last known good effective
  configuration and emit an operator-visible error.

### 6.3 Dispatch Preflight Validation

This validation is a scheduler preflight run before attempting to dispatch new work. It validates
the workflow/config needed to poll and launch workers, not a full audit of all possible workflow
behavior.

Startup validation:

- Validate configuration before starting the scheduling loop.
- If startup validation fails, fail startup and emit an operator-visible error.

Per-tick dispatch validation:

- Re-validate before each dispatch cycle.
- If validation fails, skip dispatch for that tick, keep reconciliation active, and emit an
  operator-visible error.

Validation checks:

- `symphony.yml` can be loaded and parsed.
- The primary repo workflow file can be loaded and parsed.
- For routed dispatch, the matched repo workflow file can be loaded and parsed.
- Repo routing rules are valid.
- `issues.provider` is present and supported.
- Every run kind resolves a harness, a provider and a model, for the operator's `runs` block and
  for each repository's (Section 5.4.8c). Every `runs` entry name is `default` or a run kind.
- Every resolved harness reaches its provider, has a command, and, when it calls a small model,
  has one for that provider.
- Every `effort` is a known effort value.
- A provider that needs a key from Symphony (`openrouter`, `opencode-go`) is not used with
  `workers.ssh_hosts`.
- No harness command and no run kind's own command passes `--model` or `--effort`.
- Every `fallbacks` entry resolves, and one that changes the harness or the provider sets `model`.
- Every `repositories[].runs` block passes the same checks, and its errors name
  `repositories[<key>].runs...`.
- `issues.linear.api_key` is present after `$` resolution when `issues.provider == "linear"`.
- At least one Linear scoping filter is present when `issues.provider == "linear"`. Core scope comes
  from `issues.linear.scope.project_slug`, `issues.linear.scope.team`, or non-empty
  `issues.linear.scope.labels`; implementations with per-repo polling MAY also count repo-level
  route selectors.
- Blank issue-level scope entries do not count as configured Linear scoping filters.
- `execution.permissions.approval_policy="never"` is invalid when any run kind resolves to the
  `codex` harness; use `auto_approve_all` for unattended auto-approval.
- `execution.permissions.outer_sandbox.kind == "srt"` is valid only when every run kind resolves
  to the `codex` harness and `execution.permissions.network.mode != "open"`.
- `execution.mcp.inherit == "all"` is invalid when any run kind resolves to the `claude` harness.
- `workspaces.attachments.public_upload_extensions` entries must be plain file extensions.

### 6.4 Core Config Fields Summary (Cheat Sheet)

This section is intentionally redundant so a coding agent can implement the config layer quickly.
Extension fields are documented in the extension section that defines them. Core conformance does
not require recognizing or validating extension fields unless that extension is implemented.

- `repositories`: non-empty list of repo route entries, REQUIRED
- `repositories[].key`: unique string, REQUIRED
- `repositories[].workflow`: path string, default `WORKFLOW.md`
- `repositories[].workflow_source`: optional `ref` (default) or `local`
- `repositories[].workspace.strategy`: optional `clone` or `worktree`
- `repositories[].workspace.repo`: optional path string, required when the effective strategy is
  `worktree`
- `repositories[].workspace.fetch_before_dispatch`: optional boolean
- `repositories[].route.team`: optional Linear team key or team ID
- `repositories[].route.projects`: optional list of Linear project names/slugs/IDs
- `repositories[].route.labels`: optional list of Linear label names with route-level AND semantics
- `repositories[].route.assignee`: optional Linear assignee selector
- `repositories[].default`: boolean, default `false`
- `repositories[].runs`: optional map of `default` and run kinds, with the same entry fields as
  `runs`, applied to issues routed to that repository (see `runs`)
- `issues.provider`: string, REQUIRED, currently `linear` or `memory`
- `issues.linear.endpoint`: string, default `https://api.linear.app/graphql` when provider is linear
- `issues.linear.api_key`: string or `$VAR`, canonical env `LINEAR_API_KEY` when provider is linear
- `issues.linear.scope.project_slug`: string, OPTIONAL when provider is linear
- `issues.linear.scope.team`: optional Linear team key or team ID
- `issues.linear.scope.labels`: optional list of Linear label names
- At least one issue-level or repository route selector is REQUIRED when provider is linear.
- `issues.memory.issues_file`: optional path, relative to `symphony.yml`, of a JSON list of issues
  the memory provider reads on every fetch; entries with `"kind": "project"` or `"kind": "team"`
  are its projects and teams. State moves, labels, comments and replies are written back into it,
  and the Inbox reads it instead of Linear
- `issues.linear.assignee`: optional string or `$VAR`, canonical env `LINEAR_ASSIGNEE`;
  `"me"` resolves the current Linear viewer
- `issues.states.active`: removed; the active states are Symphony's flow (`Todo`, `In Progress`,
  `Rework`, `Merging`, the waiting state and the phase states). A config that still sets it is
  migrated at load, and the key is dropped
- `issues.states.terminal`: list of strings, default `["Closed", "Cancelled", "Canceled", "Duplicate", "Done"]`
- `issues.states.waiting_on_sub_issues`: string or null, default `Waiting on sub-tickets`; an active
  state when set
- `issues.states.human_review`: retired with the `Human Review` state; a config that still sets it
  MUST load with a deprecation warning, and the key is dropped
- `issues.states.plan_review`: retired with the `Plan Review` state; a config that still sets it
  is migrated at load, and the key is dropped
- `issues.states.code_review`, `issues.states.qa`, `issues.states.epic_review`,
  `issues.states.ci_fix`: the machine-owned phase states, string or null, defaulting to
  `Code Review`, `QA`, `Epic Review` and `CI Fix`. Two of them
  MUST NOT share a name. At startup Symphony MUST find each configured name in the configured teams
  (the `issues` team and each repository's teams: its `route.team`, else the teams of the projects
  its route names, else the teams of the issues its polls returned) and create it when it is missing, logging what it created; a missing one MUST be reported with its
  exact name and the `issues.states.*` key to point at the new name before it is created. The
  machine (see 7.6) dispatches from and moves into them.
- `tickets.priorities`: list of Linear priority names (`urgent`, `high`, `medium`, `low`, `none`),
  the numbers `0`..`4`, or `no priority`, default `[]`; empty means every priority is
  dispatch-eligible. See 8.2 Candidate Selection Rules.
- `issues.poll_interval_ms`: integer, default `30000`
- `poller.backoff_base_ms`: positive integer or null; null uses the effective poll interval
- `poller.max_backoff_ms`: positive integer, default `300000`
- `poller.degraded_threshold`: positive integer, default `3`
- `workspaces.root`: path resolved to absolute, default `<system-temp>/symphony_workspaces`
- `repositories[].workspace.strategy`: `clone` or `worktree`, defaulting through global
  `workspaces.strategy`
  or `clone`
- `repositories[].workspace.repo`: path to that repo's primary clone when the effective strategy is
  `worktree`
- `repositories[].workspace.fetch_before_dispatch`: boolean, defaulting through global
  `workspaces.fetch_before_dispatch` or `true`
- `verification.enabled`: boolean, default `false`
- `verification.port_allocation.range`: two-integer inclusive range, default `[4100, 4199]`
- `verification.dev_server.build_cmd`: shell command or null
- `verification.dev_server.start_cmd`: shell command or null
- `verification.dev_server.health_check_url`: URL template or null
- `verification.dev_server.health_timeout_ms`: integer, default `30000`
- `verification.dev_server.stop_signal`: signal name, default `TERM`
- `verification.dev_server.stop_timeout_ms`: integer, default `10000`
- `hooks.after_create`: shell script or null
- `hooks.before_run`: shell script or null
- `hooks.after_run`: shell script or null
- `hooks.before_remove`: shell script or null
- `hooks.timeout_ms`: integer, default `60000`
- `hooks.after_create_timeout_ms`: integer or null, default `null` (the larger of `hooks.timeout_ms`
  and `600000`)
- `execution.concurrency.max_total`: integer, default `10`
- `execution.limits.max_turns`: integer, default `20`
- `execution.limits.retry_backoff_max_ms`: integer, default `300000` (5m)
- `execution.limits.max_consecutive_identical_tool_failures`: integer, default `5`; `0` disables
- `execution.limits.tokens_per_issue`: integer or null, default `500000`; explicit null disables the cap
- `execution.limits.tokens_per_day`: integer or null, default `5000000`; explicit null disables the cap
- `execution.usage_limit.auto_pause`: boolean, default `true`
- `execution.usage_limit.resume_margin_seconds`: integer `>= 0`, default `120`
- `execution.usage_limit.unknown_reset_retry_seconds`: integer `>= 60`, default `900`
- `execution.usage_limit.sign_in_ask_after_seconds`: integer `>= 60`, default `1800`
- `execution.providers.<provider>.reserve`: number in `(0, 1]` or null, default `null`; only for a
  provider whose usage Symphony reads (`anthropic`, `opencode-go`). It replaces
  `execution.usage_limit.headroom_utilization`, which a start migrates to
  `execution.providers.anthropic.reserve`.
- `execution.harnesses`: map of harness (`claude`, `codex`, `opencode`) to `{command,
  small_model}`. `command` is a shell command string, REQUIRED for every harness a run kind
  resolves to. `small_model` is a map of provider to model id, REQUIRED for the provider of every
  run on `claude` or `opencode` unless the run's entry sets `small_model`.
- `runs`: map of `default` and run kinds to `{harness, provider, model, effort, small_model,
  command, fallbacks}`. Run kinds: `implementation`, `rework`, `landing`,
  `code_review`, `epic_review`, `ci_fix`, `review_feedback`, `qa`. `harness`, `provider` and
  `model` are REQUIRED after resolution; nothing is built in. Each field resolves, for the issue's
  routed repository, to `repositories[].runs.<kind>`, else `repositories[].runs.default`, else
  `runs.<kind>`, else `runs.default`. Repo workflow front matter is not a source. See Section
  5.4.8c.
- `runs.<entry>.harness`: `claude`, `codex` or `opencode`
- `runs.<entry>.provider`: `anthropic`, `openai`, `openrouter` or `opencode-go`. `claude` reaches
  `anthropic`, `openrouter` and `opencode-go`; `codex` reaches `openai` and `opencode-go`;
  `opencode` reaches `opencode-go`.
- `runs.<entry>.model`: model id string
- `runs.<entry>.effort`: `low`, `medium`, `high`, `xhigh`, `max`, or unset
- `runs.<entry>.small_model`: model id string or unset
- `runs.<kind>.command`: shell command string or unset; not allowed in `default`
- `runs.<entry>.fallbacks`: list of `{harness, provider, model, effort, small_model}`, default
  none
- How a resolved run reaches its harness:
  - The `claude` harness appends `--model <model>` and `--effort <effort>` to its argv, and sets
    `ANTHROPIC_DEFAULT_HAIKU_MODEL` and `ANTHROPIC_SMALL_FAST_MODEL` to the run's small model.
  - The `codex` harness splices the run's provider and model into its command as `--config`
    overrides before the `app-server` subcommand (an `opencode-go` run also defines the provider
    table that points codex at Console's OpenAI-compatible Go endpoint) and logs a warning for a
    set effort, which has no mapping onto `model_reasoning_effort`.
  - The `opencode` harness passes `--model <provider>/<model>` and sets the provider's key
    variable in the process env.
  - Every `claude` run starts with `CLAUDE_CODE_FORK_SUBAGENT=0`, on this host and on a worker: a
    run never forks itself (a fork copies the session's whole context and reads it again on each
    call).
  - Every `claude` run of every kind (implementation, review, QA, Conductor, plan trace) starts
    with none of the operator's personal Claude context: `--setting-sources ""` (no user, project
    or local settings, nor the CLAUDE.md files they bring) and `CLAUDE_CODE_DISABLE_AUTO_MEMORY=1`
    (no auto-memory), on this host and on a worker. The project's instructions reach it in its
    prompt (`prompts.include_project_guides`).
  - A `claude` run whose provider is `openrouter` also starts with
    `ANTHROPIC_BASE_URL=https://openrouter.ai/api`, `ANTHROPIC_AUTH_TOKEN` set from the
    `OPENROUTER_API_KEY` environment variable of the Symphony process, an empty
    `ANTHROPIC_API_KEY`, and `CLAUDE_CODE_SUBAGENT_MODEL`, `ANTHROPIC_DEFAULT_SONNET_MODEL` and
    `ANTHROPIC_DEFAULT_OPUS_MODEL` set to `<model>`. A `claude` run whose provider is
    `opencode-go` starts with the same env shape on
    `ANTHROPIC_BASE_URL=https://opencode.ai/inference/go/anthropic` and `ANTHROPIC_AUTH_TOKEN`
    from `OPENCODE_API_KEY`. A `claude` run on `anthropic` starts with `ANTHROPIC_BASE_URL` set to
    `execution.providers.anthropic.base_url` when one is set, and no other change: it signs in as
    it always does. A run on a host carries it in its spec's `agent.base_url`, and the runner starts
    Claude Code with it the same way.
  - If the provider's key variable is unset or blank, the run fails before the agent starts with
    an error naming the run kind and the variable. The key MUST NOT be written to config, logs,
    the audit log, the run store, or transcripts.
  - Before an OpenRouter run starts, the implementation looks the model up in OpenRouter's models
    catalog (`GET https://openrouter.ai/api/v1/models`, cached in process with a TTL). A model
    whose `supported_parameters` lacks `tools` fails the run before the agent starts, with an
    error naming the model, the run kind, and the missing capability. A model without `reasoning`
    starts without `--effort`, with a warning logged once per model. If the catalog cannot be
    read, or does not list the model, the run starts and a warning is logged. When the catalog
    can be read, `symphony check` reports a small model it does not list as an error naming the
    key that set it (the entry's `small_model`, else
    `execution.harnesses.<harness>.small_model.openrouter`).
  - QA tests these flows against a local stub OpenRouter: `SYMPHONY_QA_OPENROUTER_URL` replaces
    `https://openrouter.ai/api` (for runs and the catalog) only while `SYMPHONY_BAR_QA_ROOT` is
    set and only with an `http(s)` URL on a loopback host; anywhere else the implementation MUST
    use `https://openrouter.ai/api`.
- `execution.prompts.include_project_guides`: boolean, default `true`
- `execution.prompts.project_guide_files`: list of relative paths or null, default `null`
- `execution.permissions.approval_policy`: agent approval policy, default depends on the run's harness
- `execution.permissions.filesystem.sandbox`: Codex `SandboxMode` value, default `workspace-write`
- `execution.permissions.filesystem.turn_policy`: Codex `SandboxPolicy` value, default implementation-defined
- `execution.permissions.network.mode`: `allowlist`, `open`, or `block`, default `allowlist`
- `execution.permissions.network.allowed_domains`: list of additional allowed domains, default `[]`
- `execution.permissions.network.denied_domains`: list of domains removed from the effective allowlist, default `[]`
- `execution.permissions.outer_sandbox.kind`: `none` or `srt`, default `none`
- `execution.permissions.outer_sandbox.command`: SRT command string, default `srt`
- `execution.timeouts.turn_ms`: integer, default `3600000`
- `execution.timeouts.read_ms`: integer, default `30000`
- `execution.timeouts.stall_ms`: integer, default `300000`
- `execution.timeouts.command_ms`: integer, default `600000`
- `execution.timeouts.mcp_tool_ms`: positive integer, default `600000`
- `watchdog.enabled`: boolean, default `true`
- `watchdog.tick_interval_ms`: integer, default `60000`
- `watchdog.no_progress_threshold_ms`: integer, default `600000`
- `watchdog.stray_process_cpu_minutes`: integer or `null`, default `10`
- `watchdog.pending_tool_report_after_ms`: positive integer, default `60000`
- `watchdog.dispatch_loop_runs`: positive integer up to `50`, default `4`
- `watchdog.dispatch_loop_window_ms`: positive integer, default `600000`
- `watchdog.dispatch_loop_long_runs`: positive integer up to `50`, default `8`
- `watchdog.dispatch_loop_long_window_ms`: positive integer, default `3600000`
- `workers.ssh_hosts`: list of strings, default `[]`
- `workers.max_concurrent_agents_per_host`: positive integer or null
- `dashboard.enabled`: boolean, default `true`; turns the terminal dashboard on or off. It does not stop
  the HTTP server or control API. The terminal dashboard is drawn only when standard output is a terminal.
- `dashboard.refresh_ms`: integer, default `1000`
- `dashboard.render_interval_ms`: integer, default `16`
- `dashboard.snapshot_publish_ms`: integer, default `500`
- `dashboard.transcript_buffer_size`: integer, default `200`
- `pull_requests.enabled`: boolean, default `false`
- `pull_requests.poll_interval_ms`: positive integer or null; falls back to `issues.poll_interval_ms`
- `pull_requests.review_comments.rework_delay_minutes`: polling-mode integer, default `10`
- `pull_requests.review_comments.stale_after_days`: polling-mode integer, default `7`
- `pull_requests.review_comments.ignored_reviewers`: polling-mode list of strings, default `[]`, on top of
  the always-skipped Linear integration linkback; comments from the auto-detected current `gh` user
  and PR author are skipped only when Symphony posted them
- `pull_requests.review_comments.reply_after_addressing`: polling-mode boolean, default `false`
- `pull_requests.review_comments.request_review_after_push`: polling-mode boolean, default `false`
- `pull_requests.checks.enabled`: boolean, default `false`
- `pull_requests.checks.log_excerpt_lines`: integer, default `200`
- `pull_requests.checks.retry_failed_once`: boolean, default `true`
- `pull_requests.checks.max_fix_attempts`: integer, default `10`
- `dashboard.port`: non-negative integer or null
- `dashboard.host`: string, default `127.0.0.1`
- `issue_gate.enabled`: boolean, default `false`
- `issue_gate.provider`: `anthropic` or `openai`, default `anthropic`
- `issue_gate.model`: string, default `claude-haiku-4-5-20251001`
- `issue_gate.pass_threshold`: integer, default `6`
- `issue_gate.clarification_floor`: integer or null
- `issue_gate.max_clarification_rounds`: integer, default `2`
- `issue_gate.on_error`: `pass` or `skip`, default `pass`
- `pull_requests.learnings.enabled`: boolean, default `false`
- `pull_requests.learnings.provider`: `anthropic` or `openai`, default `anthropic`
- `pull_requests.learnings.model`: string, default `claude-haiku-4-5-20251001`
- `pull_requests.learnings.max_total_per_repo`: integer, default `500`
- `pull_requests.learnings.max_per_run`: integer, default `3`
- `code_review.enabled`: boolean, default `false`
- `auto_review.max_turns`: integer, default `20`
- `auto_review.timeout_ms`: integer, default `1800000`
- `auto_review.skip_globs`: list of strings, default `[]`
- `auto_review.playbooks`: map, default `{}` (built-in kinds `cli`, `macos_app`, `android_app`,
  `web`); a repository's `WORKFLOW.md` may override it per kind
- Deprecated, loaded with one warning per key and per config, no effect: `auto_review.enabled`,
  `auto_review.state`, `auto_review.max_concurrent`, `auto_review.max_fix_attempts`,
  `auto_review.run_on`, `auto_review.acceptance_gate.runtime` / `.command` / `.model` / `.effort` /
  `.max_turns` / `.timeout_ms` / `.max_concurrent`, `auto_review.acceptance_gate.escalate.inconclusive_limit`
  and `pull_requests.checks.escalate_to_state`
- `auto_review.acceptance_gate.mode`: `off`, `shadow` or `enforce`, default `off`; deprecated — it
  maps onto the per-repo `manual_review` setting (`shadow` → `on`; `off`, `enforce` and `decide` →
  `off`), with a warning logged once per config
- `auto_review.acceptance_gate.escalate`: deprecated, still read by Code Review (7.6, **Escalation
  rules**): `labels`, `ticket_patterns`, `paths`, `diff_patterns` (lists added to built-in defaults
  that can't be removed, except the `ticket_patterns` that `ticket_patterns_builtin: false`, default
  `true`, drops), `dependencies` (`off`, `major` or `any`, default `major`),
  `max_changed_lines` (default `1500`), `busy_files` (`top` `10`, `window_days` `14`, `max_lines`
  `300`)
- `repositories[].acceptance_gate`: `mode` and `escalate` for that repository (`max_turns` and
  `timeout_ms` are deprecated with the gate); scalars replace the global values, lists add to them
- `repositories[].state_machine`: retired; every repo runs the one machine of 7.6. A config that
  still sets it MUST load with a deprecation warning, and the key is dropped.
- `repositories[].manual_review`: `off` (default) or `on`, who decides that a verified ticket
  merges. `on` pauses the step into `Merging` on a **Needs Decision** hold carrying the summary;
  confirming continues into `Merging`, a redirect directs a move. It is a per-repo setting with no
  global key: a repo that sets none takes the answer of the deprecated acceptance gate mode above.
- `repositories[].internet_access`: `strict` (default) or `open`, what the sandboxes of the repo's
  runs on a host reach through the host agent's egress proxy. `strict` reaches the run's allow
  list only; `open` reaches any public host besides, and the proxy MUST refuse a host outside the
  allow list that resolves to an address that is not public (loopback, private, link-local, the
  tailnet's). The run spec carries it (`internet_access`); it applies to every run kind on both
  host kinds. The allow list includes the repo's
  `execution.permissions.network.allowed_domains`, less its `denied_domains`, which the run spec
  carries as `egress`.
- `repositories[].browser_downloads`: `on` (default) or `off`, whether a coding run on a web product
  may download the browsers of the Playwright versions its repository installs. With `on`, `egress`
  includes `cdn.playwright.dev`. The runner gets each version's headless Chromium after the
  repository's installs, and again before its tests run when the version changed. Tests whose browser
  could not be had are left to CI, with a note that says why.
- A host keeps the packages its sandboxes install from the public npm and Hex registries, and the
  browsers they download from Playwright's, and serves them at its egress proxy. A sandbox MUST NOT
  be able to write to it, and gets only the packages of a registry its allow list has. No credential
  or cookie of a sandbox MUST reach it or a registry through it. A stored file MUST be checked
  against its SHA-256 before it is served. Only the manifest's `install` commands and the
  browser downloads above use it. A cache that is empty, damaged or missing MUST NOT make an install
  fail, and an install through it MUST leave the lockfiles as an install without it would.
- `notifications.enabled`: boolean, default `false`
- `notifications.redact_titles`: boolean, default `false`
- `notifications.channels`: list of Slack/webhook channel configs, default `[]`

## 7. Orchestration State Machine

The orchestrator is the only component that mutates scheduling state. All worker outcomes are
reported back to it and converted into explicit state transitions.

### 7.1 Issue Orchestration States

This is not the same as tracker states (`Todo`, `In Progress`, etc.). This is the service's internal
claim state.

1. `Unclaimed`
   - Issue is not running and has no retry scheduled.

2. `Claimed`
   - Orchestrator has reserved the issue to prevent duplicate dispatch.
   - In practice, claimed issues are either `Running` or `RetryQueued` (or a retry whose async
     dispatch checks are in flight). A dispatch that starts nothing, such as a retry whose refresh
     finds the issue no longer active, MUST release the claim. At the end of each poll cycle the
     orchestrator releases, and logs, any claim with no running agent, retry, slot wait or in-flight
     retry check, so a dropped claim cannot keep an issue from being dispatched until a restart.

3. `Running`
   - Worker task exists and the issue is tracked in `running` map.

4. `RetryQueued`
   - Worker is not running, but a retry timer exists in `retry_attempts`.

5. `Released`
   - Claim removed because issue is terminal, non-active, missing, or retry path completed without
     re-dispatch.

Important nuance:

- A successful worker exit does not mean the issue is done forever.
- The worker MAY continue through multiple back-to-back coding-agent turns before it exits.
- After each normal turn completion, the worker reads its ticket's state from Symphony's record of
  it (its phase and sub-tickets), never from the tracker. It keeps the issue it was started with
  (its repo key, description and pull request) and takes only those from the record. A ticket with
  no record (a pull request's run) ends the run after its turn. A run also starts from the issue it
  was dispatched with: it reads no description, comments, parent or linked tickets from the tracker.
- If the issue is still in an active state, the worker SHOULD start another turn on the same live
  coding-agent thread in the same workspace, up to `execution.limits.max_turns`.
- An issue in `Rework` whose attached PR's head is the workspace `HEAD`, with no pending review,
  CI, QA or conflict signal, MUST end the run and move to the post-PR state (`Code Review`) once
  that `HEAD` differs from the head the `Rework` started
  from. That start head MUST be recorded by the first run dispatched in `Rework` and kept across
  re-dispatched runs until the issue leaves `Rework`, so rework an earlier run pushed counts and a
  fresh `Rework` on an unchanged PR does not, except for the CI-caused repair below. Nothing else
  moves it out of `Rework`. A `Rework` dispatched for a CI failure whose attached PR's head is the
  workspace `HEAD`, with no pending reviewer comments and checks still running or all passed, MUST
  end after its unchanged turns and move to the post-PR state even when that `HEAD` never moved:
  the repair was already unnecessary, so another run would have nothing to fix. A `Rework` whose
  ticket has at least one finding and none left open or reopened in its events, whose workspace
  `HEAD` is still the head the `Rework` started from with no uncommitted change, is the attached
  PR's head, that QA failed after Code Review approved it (the newest QA verdict a fail on that head,
  newer than Code Review's newest verdict, an approve on that head) or that Symphony's own check of
  the QA state sent back before QA (a `qa_state` finding on that head after Code Review's approve,
  with no newer QA verdict), with no pending reviewer
  comment, CI failure or conflict and no open plan check a test proves, MUST instead end the run and move to the QA state on that head, even when the run pushed
  it: with no new commit there is nothing for Code Review to read, so it is neither handed to Code
  Review nor parked as idle. A `Rework` the merge gate entered after a QA pass because checks of the
  plan were open (its newest entry into `Rework` is QA's `merge_held` move), with the same unchanged,
  clean `HEAD` on the attached PR, nothing pending, no finding open or reopened, no check the move
  into `Merging` waits on still open and no manual review to confirm, MUST end the run and move to
  `Merging` through the guard: the checks it was held on are proved, so it is neither handed to Code
  Review nor parked as idle.
  An idle run about to be parked MUST first give the Conductor, when it is on, one turn on that head
  (`before_park`): a turn that moved the ticket, asked the person itself, or has the stage run again with its
  instructions (`rerun`), ends the run with no park and no second question; otherwise the park asks as below.
  A `Rework` that a person answered a question in (a `question.answered` event after the ticket's
  newest entry into `Rework`), whose run reaches the idle park with the workspace `HEAD` still the
  head the `Rework` started from, no uncommitted change, that `HEAD` the attached PR's head and no
  pending reviewer comment, CI failure or conflict, MUST instead hand that head off to the configured
  Code Review state with the answer as the move's reason: the answer is why nothing changed, so it is
  neither parked as idle nor asked a second question. An answer to a hold's own question (the idle
  park's "Run it again", a dispatch loop's, a block report's) says nothing about the work and does
  not count: such a run parks again. The rule above, back to QA, wins over it.

  `Rework` continues the current attempt. Its run MUST NOT close the pull request, cut a branch
  from scratch: those belong to `Restart` (below). The post-PR state is
  the configured Code Review state, so the new head is
  reviewed again — the review or QA verdict that sent the issue to `Rework` bound to the head it
  judged and does not carry over to a new one.
- `Restart` is a person's move, made from the Director app's Inbox through the control API, and
  never by an agent. It performs the full reset in this order: close every open pull request of the
  issue; remove the issue's workspaces, which deletes the worktree and its branch, so the next
  dispatch creates the branch again from the repo's configured base branch; then move the issue to
  `In Progress`. The ticket's record keeps the events of the attempt, and no Linear comment is
  rewritten. Each step is idempotent, so a second `Restart` with nothing left to do still
  succeeds, and the move is made only after the reset has succeeded — a reset that GitHub or the
  workspace removal refuses leaves the issue where it is and reports which step failed. The guard refuses an agent's
  request to enter `In Progress` from `Rework`, the Code Review state, the QA state or `Merging`: on
  those phases the request can only mean a full reset, which is not the agent's to make.
- Outside `Rework` and `Merging`, an issue whose attached PR's head is the workspace `HEAD`, where
  that `HEAD` differs from the one the run started on and has checks that are still running or
  have all passed, MUST end the run and move to the post-PR state, even while the review, CI, QA
  or conflict signal that started the run is still pending. Such a signal is only cleared once the
  run ends, so without this a fix run on an open PR never ends on its own. The PR and CI watcher
  then owns that head (Section 7.5.1): QA beside its checks, a re-run or a CI-fix run on a failure. A head with no checks reported yet
  or a failed check does not end the run this way.
- A run on an active issue with an attached PR and no pending review, CI, QA or conflict signal
  (outside `Rework`, `Merging` and `CI Fix`) MUST end after a turn only once its work is on the PR: the
  workspace `HEAD` is the PR head. Otherwise it MUST log why and continue, so the agent pushes.
  When the workspace `HEAD` or the PR head cannot be read, the run ends as before and the post-PR
  transition's workspace check applies.
- A run whose ticket waits on a hold (a `Needs Decision` hold from its decision request, a
  `Blocked` hold from a block report), or that posted a decision request itself, MUST end after
  that turn, without the idle park below and without a handoff: the hold, not another turn, says
  when the ticket continues.
- When the workspace `HEAD` is readable, two consecutive turns with no new commit, no change to the
  workspace's uncommitted files (a turn that edits files without committing them made progress), no
  issue state change and no newly attached PR MUST end the run, hold the issue in the phase it is in
  and post a comment saying why. The issue MUST NOT leave its phase for `Backlog`, so the PR and CI
  watcher keeps watching it. This does not apply in `Merging`. Nor does it apply to
  a `Rework` run while the attached PR's head is the workspace `HEAD`, that `HEAD` differs from the
  one the run started on or from the head the `Rework` started from, and its checks are still
  running or have all passed. The run pushed that head and is waiting on its CI, so it MUST end and
  move to the post-PR state instead. This includes a `Rework` run whose CI failure stays pending
  until the run ends. A CI-caused `Rework` with no pending reviewer comments takes the same exit on
  an unchanged head whose checks are running or green. Nor does the park apply while the attached
  PR's head is the workspace `HEAD` and that head has checks still pending; such a reviewer-driven
  `Rework` (one that started on that head) keeps turning up to `execution.limits.max_turns`, while a
  CI-caused one follows the exception above. In `CI Fix`, the first idle turn with checks pending
  on that head MUST end the run in a wait on CI (`{:ci_pending, info}`), which counts towards no
  dispatch loop, and while the watcher's decision waits on those checks or reruns one, or was made
  under a pause that has since ended, no CI Fix run MAY start. So MUST the first idle turn of a `CI Fix` run whose `HEAD` moved past the one it started
  on only by merging the base branch in, with nothing left uncommitted, whatever GitHub lists on that
  head yet: its head is pushed first, and the watcher reads the checks on it. Nor does it apply, outside `Rework`, to a run started by
  a CI failure once the PR head is the workspace `HEAD` and all its checks have passed: the red
  check was a flake, so green CI is that run's outcome. Such a run MUST end and move the issue back
  to `Merging` (with a comment saying why, and the CI-fix auto-merge hold dropped so auto-merge
  turns on again) when the CI failure came from `Merging` and the PR head is still the commit that
  failed, and to the post-PR state otherwise. A head that is still red, or has no checks, is held as before.
  The same holds for a run started by a merge conflict once GitHub reports the PR `MERGEABLE` and
  its head green: it moves back to `Merging` (with the conflict's auto-merge state dropped) when the
  conflict was found in `Merging` and the PR head is still the one that conflicted, and to the
  post-PR state otherwise. A PR that still conflicts, or whose mergeability GitHub has not computed
  yet, is held as before, even when a CI failure is pending too.
  Nor does it apply while the branch on `origin` is at the workspace `HEAD` and the attached PR
  still shows an older head: GitHub has not attached the push yet, which is progress the PR can't
  show. The run waits for GitHub instead (up to two minutes per idle turn), nudges the PR with a
  no-op base update once it has lagged for a minute, records each step as a `note` event on the
  ticket ("waiting for GitHub to pick up <sha>", "nudged it", "picked up"), and then judges the new
  head as above.
  Nor does it apply to a run that walks a step list with steps still after the current one while
  the workspace `HEAD` is a commit no remote-tracking branch has: the work is committed and only
  the list's handoff, which pushes it, is left. The run MUST log why it is not parked and go on as
  the current step's outcome says, so a run started again on an earlier run's unpushed commit,
  whose code step has nothing to add, reaches its handoff instead of being parked again. The step's
  own retry and `execution.limits.max_turns` still bound it. A run on its last step, with no step
  list, with a pushed `HEAD` or on an SSH worker (whose unpushed commits are not read) is parked as
  above.
  Nor does a turn count toward the two when the agent ended its message while a background command
  it started was still running and the turn waited for that command to end: the agent was waiting,
  not idle. A Claude turn whose `result` arrives while a background command of its own runs (a
  `task_started` of type `local_bash` with no `task_notification` yet) MUST NOT be finished by the
  post-result grace window and MUST NOT have its process tree killed: the turn keeps reading, sends
  a `tool_progress` heartbeat so the no-progress watchdog sees it active, and goes on with the
  conversation the CLI continues once the command ends, at that moment. The wait has its own bound
  of 30 minutes per turn, separate from the turn and command timeouts (`claude -p`'s own ceiling is
  set a minute past it): a command still running at the bound MUST be stopped with the turn's
  process tree, a `note` event on the ticket MUST say so, and that turn is judged by the rule above.
- Before the park, the workspace's uncommitted changes MUST be committed on its branch
  (`git add -A`, a `WIP: parked by Symphony` commit that skips the repo's hooks), then commits in
  the workspace that no remote has MUST be pushed to the workspace's branch on `origin` (only when every push URL of the workspace's `origin` is the source repo's),
  so a parked ticket's work is never only in its workspace; a push that fails is logged and the
  park goes on. The park MUST write the hold before Linear: a pause reason the Director may release,
  which says why and keeps the PR's head and CI as the watcher last read them, then its question
  through the one decision path ("Run it again", recommended; "Start it over from main"; "Keep it
  paused"), then the comment, which names the commit the park made and the branch it pushed, or says
  nothing was committed or pushed. The park MUST finish even when the run is stopped partway
  through. The silent-wait report MUST list the held ticket with the reason and since when it is
  held, including a ticket the watcher does not watch, such as a plan parent with no PR, until it is
  terminal. A watcher read that shows a new PR head, or checks that reported green or red where they had
  not, MUST lift the hold: its question is withdrawn and its reason cleared, and the ticket continues
  in its phase, a green CI Fix ticket returning to its origin. Unblock, or the answer "Run it again",
  MUST lift the pause (which empties the counted runs) and dispatch it at once; "Start it over from
  main" is Restart. A ticket parked in `Backlog` by an earlier version keeps its way back: when its
  newest move signal is the park's, Unblock moves it to the phase it was parked from, with its
  workspace and branch as they are.
- Once per start-up, in a task startup does not wait on, every ticket whose record Symphony put in
  `Backlog` (`phase_owner` Symphony) with the park's move signal as its newest, and whose pause holds
  no open question and no reason the Director may release, MUST be brought into the shape a park
  gives today: its workspace's commits that origin lacks pushed to its branch (a push that fails is
  logged), the park's question asked (or, when the store refuses it, a releasable reason set), and one
  `park.backfilled` event naming what it was given (`question`, `releasable_reason`, `push`). A
  ticket already in that shape is left alone, so a second start-up changes nothing.
- The first turn SHOULD use the full rendered task prompt. Implementations MAY use a compact
  bootstrap prompt when the target agent transport cannot safely carry the full rendered prompt as a
  single startup message, provided the compact prompt preserves hard security rules and directs the
  agent to load scoped issue details through trusted tools.
- A compact bootstrap prompt MUST also preserve the dispatch context that triggered the run
  (reviewer comments, CI failure details, or PR conflict metadata), truncating bulky payloads such
  as CI log excerpts instead of dropping them.
- Continuation turns SHOULD send only continuation guidance to the existing thread, not resend the
  original task prompt that is already present in thread history.
- Once the worker exits normally, the orchestrator still schedules a short continuation retry
  (about 1 second) so it can re-check whether the issue remains active and needs another worker
  session.
- A worker that exits normally while its ticket is held (a pause, a decision request, a wait for a
  build) was stopped by that hold: the orchestrator schedules no continuation retry, releases the
  claim, and records the run's end as not counted towards the dispatch-loop guard. The ticket is
  dispatched again only once the hold lifts, as any held ticket is.

### 7.2 Run Attempt Lifecycle

A run attempt transitions through these phases:

1. `PreparingWorkspace`
2. `BuildingPrompt`
3. `LaunchingAgentProcess`
4. `InitializingSession`
5. `StreamingTurn`
6. `Finishing`
7. `Succeeded`
8. `Failed`
9. `TimedOut`
10. `Stalled`
11. `CanceledByReconciliation`

Distinct terminal reasons are important because retry logic and logs differ.

A run of a kind with a step list (`phases.<kind>.steps` in `symphony.yml`, else the kind's
default list; `docs/configuration.md#phases`) follows its steps in order: `machine` steps are
commands Symphony runs, `orchestrated` steps agent turns Symphony starts from a prompt, and
`delegated` steps work the agent does in its session and records itself. A failed step returns the
run to the step its `on_fail` names, with its output; a step that ends with no result
`no_result_limit` times in a row (default 2) pauses the run on a Question. The implementation
default is `code` (delegated), `build`, `checks`, `tests`, `e2e_tests` and `plan_checks` (machine, each
returning to `code` on failure) and `handoff` (delegated). `checks` (`symphony:static_checks`) runs,
changing no file, the fast `format`, `lint` and `types` checks the repository's manifest has for the
changed files, the ones the `run_checks` tool runs, and is skipped when it has none for them. `plan_checks` (`symphony:checks`) runs no
shell: it fails, naming them, while a check of the ticket's plan that a test or an attachment proves
is open, and passes at once for a ticket with no plan; the second coding run in a row it (or the
handoff itself) refuses, with no new plan version and no waiver in between, pauses the ticket on a
question to the person (send it back, waive the checks and pass it on, cancel). `e2e_tests`
(End-to-end tests) runs the whole suite of every end-to-end scenario with a `run` line
(`scenarios[]` in the repository's manifest) that the change reaches: one covering a part that owns
a changed file or uses one that does, or a connection with such a part at an end, or whose own test
files changed, and none otherwise (the manifest is Symphony's own file: a change to it reaches none); a suite that needs the desktop runs only as a desktop job of a
macOS host, and a run on no such host leaves it to CI, saying so (skipped when it is the only one), after the manifest's `prepare` commands ran in the workspace. A failing suite returns the
run to `code`, naming its failing tests; an `xcuitest` suite that says it ran no test fails. A failing
suite is the ticket's: the step never runs it again on the commit the ticket branched from, whose
CI already ran it (a red base branch is Symphony's own watch, which files its fix ticket); its failing output
points the agent at `run_e2e_tests` to check its fix to an XCUITest test in the turn. A step out of time offers no way past it, and a step that could not run (the host refused a suite, a suite that could not start) pauses on a Question, so it never
passes by default and nothing is pushed. The rework default puts `findings` (machine) before them: it
keeps the open findings by class as its output and, when the same class failed QA in two QA runs,
ends `paused` on a Question listing both findings before any code is written. The `ci_fix` default
(TP-1555) is Symphony's own list (section 10.0.2): its `failed_check` step runs again, on the run's new
commit, what failed on GitHub. A check on the
declared list only CI can prove is not run, the step says so with its name, and the push goes ahead;
any other check it cannot run is left to CI the same way. Every other kind has none and its run
is one agent session.
The list is validated at load: an `on_fail` must name a step in the list, a loop of failures must
pass through a delegated step, and a machine step must have a command. `symphony workflow preview`
prints the list a run kind follows above its prompt.

The step runner (`SymphonyElixir.PhaseSteps`) walks the list for a run whose list holds a machine
step. A delegated or orchestrated step is an agent turn, whose `step.started` Symphony records as the
turn starts. A delegated step ends with the agent's own `step.completed` for it (`ticket_record`),
read from the ledger once the turn ends: `passed` or `skipped` go to the next step, `failed` to the
step it `returns_to`. A turn that ends without one is retried once in the same session with a
reminder; a second one ends the step `failed` back to itself with a `note`, and the run ends: a step
is never passed on Symphony's guess. An orchestrated step's prompt is its `prompt` and, when it has
an `answer` schema, the file its agent writes its answer to as a JSON object; Symphony checks the
answer against the schema, retries a miss once with the reason and with the refused answer left in its
file for the agent to correct (the file is cleared only as a step starts), then ends the step `failed` (to its
`on_fail`, else itself) with a `note`. A good answer is recorded as a `note` and carried into the
prompts of the run's later turns. A machine step runs each command whose `when` holds in the ticket's workspace, through
the workspace hook runner, with the step's `timeout_ms` and the agent allow-list environment plus
the changed files, and records `step.started` and `step.completed` with its output as a
`step_output` artifact. `passed` goes to the next step; `failed` to its `on_fail`, the next turn's
prompt carrying the output. An output too long for the prompt MUST be cut to its start and its end, saying
how many lines were left out between, never to its end alone. When the step ran tests or a command of the repository's, the
whole output, without the run's secrets, MUST be in a file the agent can read, which the prompt names, and
in the step's artifact (which MAY be cut the same way past 2 MB). No result runs it again, up to `no_result_limit` in a row, then ends it
`paused` on a Question (go on past it, run it again, or the person's own words) that pauses the
ticket, and an answer that sends it to its `on_fail` step gives that turn the output as a failure does; a `when` that doesn't match the change skips it with the reason. A machine step whose last
run of the same commands passed on the workspace's current head, with nothing uncommitted then and
now, MUST NOT run again: it is `skipped`, naming that pass, and the walk goes on (a restarted run on
the same head). A step of Symphony's own commands, which read the ticket, always runs.

In a run on a host with something to push, the runner MUST merge a base branch that moved into the branch before the
checks that follow an agent's turn, and again before the push for what moved during them; one that conflicts goes to the
run's agent, with the files named.

When a step that runs tests the change did not write (`tests_last_failures`, `tests_related`,
`tests_wider`, `e2e_tests`) fails in a run on a host and the base branch moved since the run took it in,
the runner MUST merge the base branch in and MUST hand the failure to the agent in that same turn, before
any step runs again: the step's output, that the base branch was merged in after the failure, the files the
merge brought in, and that the failed test is to be run first. The failure counts against the inputs the step
ran on, the branch before the merge. A base branch that conflicts is left out, and the agent is told the files.
The merge MUST be on the ticket's record before anything else runs, with the step it followed and the files it
brought in, and a run that takes over before the agent's turn MUST tell the agent the same.

An agent step MAY set what its turn runs with (`model`, `effort`), the session it continues
(`session`: steps with one name continue one session; `fresh` starts one for that step alone) and
`repeat: walkthrough`; a machine step MUST NOT. Today only a stepped QA pass acts on them.

A QA pass walks a step list instead of being one agent session when `phases.qa.stepped` is on and
the pass (not an epic review) runs one playbook with a list, alone or beside the `cli` playbook, whose
walkthrough steps the plan MAY give to the command line (`surface: "cli"`) (`phases.qa.playbooks.<kind>.steps`, or
the `macos_app` default, one list any app kind (`web`, `android_app`) MAY be given there: pre-checks, build, plan, launch, one walk per walkthrough step, design
check, quit, attach, review; a list that still names the retired `wide_pass` step with no prompt of
its own loads without it). Off, it MUST run as one agent session as before
(`SymphonyElixir.QaAgent.Steps`, `docs/configuration.md#stepped-qa-passes`). Every step MUST be
recorded under the QA run's `run_id`. Its machine steps run the QA pass's own commands
(`symphony:qa_pre_checks`, `symphony:qa_build`, `symphony:qa_launch`, `symphony:qa_quit`,
`symphony:qa_attach`) through the pass's QA driver, with no model; on a host the runner's driver
(`SymphonyElixir.Runner.QaStepDriver`) answers them with the `ui_*` tools; only a QA playbook's list may run
them. Its agent steps are turns with the QA tool scope, each ending with its answer file. Each
agent step that drives the app MUST get an app in its walkthrough step's plan setting when it has one:
the one that runs when it is on the same build in the same launch settings (its window's size and its
appearance are changed as it runs) and no step changed what neither sets again (rotation, font scale, reduced
motion, a catalog entry opened in it), else a launch of its own. An app that does not draw the appearance it
is switched to as it runs MUST be recorded as a failure, on the ticket and for the review, whatever its fresh launch shows. A step that does not pass on an app an earlier
step drove MUST run once more on a fresh launch, and both runs MUST be on the ticket. The second run's answer
counts, but where the first answered `fail` the review judges both.
Its prompt MUST name only the PID of an app running when it starts. The plan
MUST brief every walkthrough step the pass walks, else it is refused and asked again. A step's answer whose
`evidence` holds an entry that is neither the path of a file the pass has nor a URL MUST be refused once, naming the entry, then taken as it is. The `review`
step, which every QA playbook's list MUST have, gives the verdict in the `qa_verdict` contract, or
asks for at most three rechecks, each a fresh walk turn between the launch and the quit run again;
past two rounds the pass is `inconclusive`. Turn timeouts and `tokens_per_issue` (across every turn of the pass) stay the
pass's.

When a machine step will run a command, the agent's session ends first and the ticket keeps its
slot (Section 8.3): the orchestrator marks its running entry on the step (`session_id: nil`), and no
other ticket takes the slot meanwhile. The machine step's own timeout replaces the stall and
no-progress clocks while it runs. Once the list reaches an agent step again, the run asks the
orchestrator for a turn and waits; the orchestrator gives it the turn at once, since its ticket holds
its slot, and starts its new session with the whole prompt. While Symphony is paused (dispatch only), a run between steps still runs its machine steps,
and its next agent turn waits for the pause to lift (decision 1 of TP-1085). A run held by an update's pause records an `update_wait` signal on its ticket, with the
version and the step. A drain waits for no run between turns (`between_turns` in Section 13.4's
state): the pause holds its next turn, so the wait would never end, and it has no session to lose.
Symphony stops with it there. After the restart the ticket's next run starts the list again in the
same workspace, or resumes on the answer of a Question its step paused on. `run.started` and `run.ended` frame the whole list, and `turn_count` counts agent
turns. Past the last step the run goes on turn by turn in the same session, as a run with no list
does.

Any step may pause on a Question. A delegated or orchestrated step whose agent asked one through the
question tool during its turn (an open Question a run asked since the step started) ends `paused`
with the Question's id before any other rule reads the turn (an agent that records the paused end
itself names a Question its own run asked, open or answered since; an answered one resumes the step
at once); so does a machine step at its
no-result limit. The run waits on the Questions it knows it asked in the turn (the question tool's
own results), never on an id the agent typed, and resumes once every one is answered, the resumed
turn reading each Question with the option picked and the words written. A turn that ends `paused`
having asked nothing fails the step with that cause. On a host, the answer carries the ticket's
grants of protected paths (as the run spec does), a withdrawn Question ends the runner's wait with
`question.ended` (stored and sent again at each connect of the host until its agent acks it; a
Question that lapsed with a Cancel, a Backlog move or a Restart is not sent, since the run's stop ends
the run as stopped), an answer given again after Undo is delivered again, and the ticket reads
"Waiting on the run to pick up your answer" until the run takes it (`question.answer_delivered`, its
walk going on from it) and while no Undo took it back. A run that is gone leaves the next run of the
ticket every Question it asked in the paused step's last pause: it resumes once all are answered,
waiting for the ones still open (their answers go to it). An answer changed while the run waited on
another Question of the same pause is taken as it stands. An answer changed after the walk went on
from it opens the run's next agent turn as a correction, recorded on the ticket
(`question.answer_corrected`) once that turn's session started with it; a run that ended before
taking it leaves it to the ticket's next run of the same kind (the coding kinds are one), whose first
turn opens with it unless it resumes on that answer. An answer the walk went on from that Undo takes
back, with none given yet, is told the same way: the run's next agent turn opens saying the answer
was taken back (stop the work that depends on it), and the step then pauses again on the reopened
Question until the new answer resumes it, which opens with what to redo. On a host the notice goes
down as an answer delivery (`<question>:<N>:back`, ordered between the answer it takes back and the
next one, so a late one is dropped; sent again at each connect until acked), and the notice is no
answer the run took. An answer taken back while the step waited on another Question of the same
pause is waited on again, as is one a run's spec resumes with: the step resumes only on answers as
they stand. The grant of a protected
path the taken-back answer gave is withdrawn at once: the ticket's grants and the push gate leave it
out while its Question is open again, until a new answer gives it; a session already running keeps
the settings it started with, and is told at its next turn, which reads the grants as it starts (a
turn an answer resumes reads them, and the corrections owed to it, before the run records it took
the answer, so an Undo once Symphony heard it reaches the turn after it). The ticket reads
"Waiting on the run to pick up your answer" only once every Question of the pause is answered, and
says the run got it once it took each. On this Mac the same holds,
through the same record; a Question names the run that asked it on both. The run stops its agent session and tells the orchestrator, which marks its running
entry on the step waiting for the `answer` (`question_id`), with no session, and with neither
watchdog's clock; the ticket keeps its slot, since it waits on the person. The ticket's pause is the Question's own `question` reason, so the
Director shows it waiting on the person and the Inbox lists the Question. The answer is the
trigger: the change of the ticket's pause it makes reaches the orchestrator at once, which gives the
run its next turn (Symphony's pause still holds it back). Before resuming, the run
reads the ticket's record, never Linear: the Question answered, the record's phase still the run's,
and no other pause reason; otherwise the run ends. An agent step resumes on the same step in a new
session, resuming the paused turn's conversation when the agent can (Claude's `--resume`), with the
whole prompt and the question and the answer verbatim in it; its steps stay under the same run. A
machine step goes on past the step ("Go on past it"), runs it again ("Run it again"), or hands an
answer in the person's own words to the agent step its `on_fail` names. A Question withdrawn while
the run waits (Cancel withdraws every open Question of a ticket it cancels, and stops the run) ends
the run; Stop ends it as any run. A run that is gone when the answer comes (Symphony restarted)
leaves the step to the ticket's next run: one whose ticket's last step event is a `step.completed`
paused on a Question now answered starts at that step, with the question and the answer in its
prompt. A Question a step paused on is not withdrawn when the run that asked ends: the agent's
question tool asks it as a request (`request: true`), and a machine step's is asked by Symphony.

### 7.3 Transition Triggers

- `Poll Tick`
  - Reconcile active runs.
  - Validate config.
  - Fetch candidate issues.
  - Dispatch until slots are exhausted.

- `Worker Exit (normal)`
  - Remove running entry.
  - Update aggregate runtime totals.
  - Schedule continuation retry (attempt `1`) after the worker exhausts or finishes its in-process
    turn loop, unless the ticket is held: then release the claim instead.

- `Worker Exit (abnormal)`
  - Remove running entry.
  - Update aggregate runtime totals.
  - Schedule exponential-backoff retry.

- `Agent Update Event`
  - Update live session fields, token counters, and rate limits.

- `Retry Timer Fired`
  - Re-fetch active candidates and attempt re-dispatch, or release claim if no longer eligible.

- `Reconciliation State Refresh`
  - Stop runs whose issue states are terminal or no longer active.

- `First-Turn Stall Timeout`
  - Kill a worker that has not emitted its first coding-agent event and schedule retry.

- `Watchdog Tick`
  - Detect running agents with no transcript event for the configured no-progress threshold.
  - Stop the wedged agent session, run `after_run`, emit `run_stuck`, and schedule retry.

- `Post-PR Transition` (the explicit handoff signal, Section 7.6)
  - An active issue whose completed run opened a PR and has no rework signal hands off to the Code
    Review state.
  - It is a state move, not an agent run: it MUST count a PR attached to the issue when the
    continuation retry refetches it (the run that opens the PR was dispatched without one), and
    MUST NOT wait for an agent slot. An issue already waiting for a slot whose PR shows up later
    MUST be moved by the next poll instead of dispatched.
  - It MUST NOT apply to an issue in `Merging`: that state is a human's merge approval, so Symphony
    MUST keep the issue in `Merging` and leave it with the landing agent.
  - It MUST NOT apply while the workspace of the run that last worked on the issue has commits no
    remote-tracking branch has: the PR is still on its old head. Symphony MUST log it, keep the
    issue in its active state and dispatch it again, so the next run reviews and pushes those
    commits. A workspace it cannot read (an SSH worker, no git checkout) does not block the
    transition.

### 7.4 Idempotency and Recovery Rules

- The orchestrator serializes state mutations through one authority to avoid duplicate dispatch.
- `claimed` and `running` checks are REQUIRED before launching any worker.
- Tracker calls the orchestrator waits on (a retry's issue refresh, the post-PR and blocked-state
  moves, plan-parent parking, reviews and closes) SHOULD run outside the
  orchestrator's message loop, with the result delivered back as a message. A claimed issue's claim
  stays held until the result is handled, so no poll dispatches it meanwhile. The pre-dispatch
  refresh of the issues a dispatch pass may start is read the same way, in the task that checks
  dispatch readiness, and the pass decides with that answer. The read that orders a usage-limit
  hold's held retries to pick its canary runs the same way, and the hold stays until it answers.
- Reconciliation runs before dispatch on every tick.
- Restart recovery is tracker-driven and filesystem-driven (without a durable orchestrator DB).
- Startup terminal cleanup removes stale workspaces for issues already in terminal states.

### 7.5 PR Review Poller

When `pull_requests.enabled` is `false`, Symphony uses only the tracker-state review loop. When
`pull_requests.enabled` is `true`, the application additionally starts a `PrReviewPoller`
GenServer. In multi-repository configurations, one poller process may serve all repositories, but
each poll cycle MUST process every configured repository route with repo-scoped run-store reads and
writes.

The poller:

- discovers issues in the Code Review, QA and `Rework` states (and `Merging` with auto-merge on)
  with a PR, read from Symphony's ticket pull request record (Section 4.1.10), so a PR the agent
  just opened is seen on the next poll; a `closed` or `merged` record, or none, means the ticket has
  no PR to watch, so a reopened issue whose PR was closed runs the normal pre-PR flow. An issue the
  CI poller watches a PR for logs a warning naming the issue when Symphony's record holds no open PR
  for it, and an agent run whose issue had a PR at dispatch logs one when the record no longer shows
  an open PR;
- records each PR URL, issue id, and workspace path in the durable run store;
- polls GitHub for review decisions and PR closure;
- waits `pull_requests.review_comments.rework_delay_minutes` after requested-change activity before the issue
  goes back to `In Progress` for orchestrator-owned rework handling: the PR and CI watcher's rule R13
  moves an issue in Code Review, QA or Merging (with auto-merge on) from the comments this poller
  keeps on the PR's current head, and this poller moves one in any other phase;
- records the PR head observed when review comments enter pending rework, and only marks those
  comments addressed after the remote PR head advances past that recorded head;
- tracks the last addressed reviewer comment by id; if that comment is later deleted (its id is no
  longer present), falls back to the recorded addressed-at timestamp so already-addressed comments
  are not re-surfaced as fresh rework, and retains a bounded ledger of replied comment ids so an
  already-answered comment is not replied to twice;
- leaves a PR that conflicts with its base branch, a red head, auto-merge and the landing to the PR
  and CI watcher (Section 7.5.1): it decides and acts on none of them;
- drops durable review records when PRs merge or close, removing the tracked workspace only when
  the ticket has ended (Section 9.1: a PR closed while its ticket is open keeps it), and moves a
  merged PR's ticket outside `Merging` with started sub-issues open to the waiting state (a
  `Merging` ticket is the watcher's to close out); while the run store still reports a
  `running` agent run for the issue, it defers that cleanup to a later poll so a live turn (for
  example the agent merging its own PR) keeps its workspace until the run ends.
- when `pull_requests.checks.enabled` is true, polls CI status for tracked PRs in every configured
  repository route, of issues in the Code Review, QA, `Rework` and `Merging` states, and keeps the
  head it last observed, its conclusion, its failed checks and whether it may land, for a held
  landing run (below). It decides nothing: the PR and CI watcher reruns a red head, sends it to
  `CI Fix` and files the red backstop's fix ticket.
- reads a PR head as green only once its CI has finished, not merely when every reported check
  passed: a GitHub Actions workflow run that reported a check for the head and has not completed
  (a rerun's new attempt, whose failed checks leave the rollup until it queues them, or a job with
  `needs:` not created yet) reads as pending, and so does a head the poller asked to rerun until
  every check it reran reports again. This holds for every reader of the head's CI: the poller's
  QA start, the agent run's pushed-head handoff, the `Merging` wait and the merge tool.
- reads a GitHub Actions check that still reports queued or in progress as finished, with its
  workflow run's conclusion, once that run has completed `SUCCESS`, `NEUTRAL` or `SKIPPED`: GitHub
  sometimes never closes a job's check run, and such a stale check must not hold the head pending
  forever. It logs `Ignoring stale check <name> in completed run <id>`. A check in a run that
  completed with any other conclusion stays as reported. To see this, a head whose rollup has no
  failed check and only GitHub Actions checks left unfinished also reads the head's workflow runs.
- keeps only the newest attempt of each GitHub Actions workflow run: a rerun keeps the run's id and
  adds an attempt, and the rollup can hold the earlier attempt's checks beside the new one's. A
  check of an older attempt (a lower attempt number where its details URL names one, or for the
  same check name a lower job id) is left out, and it logs `Ignoring <n> check(s) of earlier
  attempts of run(s) <ids>`. A run with a check still queued or in progress is pending, and its
  cancelled checks are left out while it is: a rerun waiting for a runner reads as pending, not as
  cancelled, so the watcher waits on it rather than rerunning it again (which would cancel the
  queued attempt). It logs `Ignoring the cancelled checks of run(s) <ids>: an attempt of the run
  is queued or running`.
- keeps only the newest run of each GitHub Actions workflow among the checks on a head, ordered by
  run id (GitHub numbers runs as it creates them and the numbers grow), and leaves out the checks
  of every other run of that workflow: the head reads as the check list GitHub shows. That covers
  a duplicate run a concurrency group cancelled (one whose every check on the head was cancelled
  while another run of the same workflow reported a check that wasn't) and a completed run left
  beside a newer run of the same workflow (a re-run on the same head, such as for an edited pull
  request body); neither starts a rerun or a CI-fix run. It logs `Ignoring the checks of superseded
  run(s) <ids>: only the newest run of their workflow counts`. When every run of the workflow was
  cancelled, or a cancelled job sits beside finished ones in its own run's newest attempt, the
  cancelled checks still read as a failure.
- reads a landing's head (the `Merging` wait, the release of a held landing run, and the merge
  tool) against the checks its base branch requires: a head still waiting on a check, with none
  failed, also reads the required status checks of the base branch's rulesets
  (`GET repos/{owner}/{repo}/rules/branches/{branch}`) and branch protection
  (`GET repos/{owner}/{repo}/branches/{branch}`, unless its enforcement is `off`). Once every
  required check reported and passed, the head is ready to land while checks the branch doesn't
  require are still queued or running, so a check that must hold the merge (an
  end-to-end workflow a pull request runs, `scenarios[].workflow`) is required on the branch; the
  workflow runs on every pull request and skips its end-to-end job, which a gate job reads as passed,
  when `mix manifest.reached_scenarios` says the change reaches none of what the scenario covers. One
  that runs only at a release (`macos-e2e`) reports nothing on a pull request and is never required. A failed check still holds it, required or not. When the
  branch requires no check, or the read fails (logged as `Could not read the required checks of
  <branch>; waiting on every check`), the landing waits on every check as above. The poller
  records the head it last saw ready to land for each `Merging` issue, and the orchestrator
  releases a held landing run on it as on a green head.

#### 7.5.1 PR and CI watcher

The watcher is the one place a PR's situation turns into an action. Its rules:

- **Sources only write facts.** The timed poll, GitHub's webhook deliveries (Section 5.4.7,
  `github.webhooks`) and Check Now record what they learned about a PR on the ticket's state
  record, and the agent's PR tool, the CI poller and the PR review poller record only that the
  ticket has a PR and how it ended (Section 4.1.10) or the review comments still to address; none
  of them decides a CI, conflict or landing case. A delivery patches the facts and asks for a read;
  only that read decides.
- **One pure decision.** `PrDecision.decide/1` maps the facts to exactly one action by the first
  matching row of one table (`docs/pr-ci-decisions.md`, generated from `PrDecision.rules/0` by
  `mix pr_decision.table`); a fact set no row matches is a defect, logged, never a silent default.
  Every decision that changes logs one `pr_watch.decision` line.
- **Every wait has an owner.** A decision that leaves the ticket where it is names who acts next
  (`agent`, `ci`, `github`, `person` or `symphony`) and what ends the wait. A conflict and a check
  that keeps failing never ask a person: they wait on the competing PRs, a fix ticket, or go to
  `Rework`.
- **Silent waits are reported.** A ticket waiting with no owner, or past its bound, is listed and
  logged (below), so nothing parks unnoticed.

With `pull_requests.enabled`, one `PrWatch.Repo` per repository reads, every poll interval, every
ticket of the repository in the Code Review, QA, `Rework`, `CI Fix` or `Merging` state, and in
`In Progress` once it has a PR, with its PR in one GitHub query. For each it first applies the
branch upkeep the facts call for (`PrDecision.upkeep/1`), then decides the one flow action its phase
and PR facts call for (`PrDecision.decide/1`, the table in `docs/pr-ci-decisions.md`) from the same
facts and applies it on the same read; upkeep never changes that decision. Both go through
`PrDecision.Apply`, the only writer: Linear moves go through the transition guard, holds through
the Needs Decision hold and the self-heal lane, GitHub calls through `AutoMerge`.

- The watcher acts only for a ticket that holds a slot (Section 8.3, `Slots.held?/1` on its
  record). A ticket without one has its PR read and its facts, decision and CI label written as for
  any other, and nothing done on it: no branch upkeep (U1, U2), no rerun of a failed or cancelled
  check, no move to `CI Fix` (a red head, a conflict) or back from it, no fix ticket, no question,
  no wait on its competitors, no landing step and no QA build; and no hold an idle or stalled run
  set is lifted by its reads. When `main` moves, its PR is read again and left as it is. The step
  held back is recorded as a `wait` on `symphony` until "the ticket takes a slot", naming the rule
  and what it would do (`args.withheld`); the orchestrator's dispatch gate holds a Code Review, QA,
  `CI Fix` or landing run back on it, and the silent-wait detector reads it as a wait with an owner,
  never a stall. A hold's wait (R4) stays the decision, since the hold is what the ticket waits on.
  What a person did on GitHub still applies: a merge closes the ticket out (R2) and a close sends it
  to `Rework` (R8). A run's dispatch outside QA is the orchestrator's and takes a slot as it starts;
  a QA run waits for the slot, since its app is built for its head first. The landing wait on
  competing PRs still ends when they land or leave the race: nothing else would clear it, and it
  clears only its own landing reasons, never a blocker's or a person's
  hold. A person's answers, moves and cancels
  go through the control API and apply as for any ticket; the app repository's release read is no
  ticket and is not gated.
- Branch upkeep runs in every watched phase, for a ticket that holds a slot, whatever
  `pull_requests.auto_merge` says and whatever the flow decides (a hold, a question, a CI or
  competitor wait), and only while no run is active on the ticket: an upkeep due during a run is deferred, and the orchestrator asks the watcher to
  read when a run ends, so it fires at once. U1: a `BEHIND` PR with no PR ahead of it in the
  landing order sharing its files, on a head not red on a failure or a cancelled run, gets one
  update-branch per head (`PUT .../update-branch` with `expected_head_sha`), and the CI runs left
  on the head it replaced are cancelled; a conflict GitHub reports goes to the conflict rules on
  the next read. U2: a head red only because every run of a workflow was cancelled gets that run
  rerun once per cancellation, at most twice per head, with no attempt spent. Each upkeep applied
  or failed logs one `pr_watch.upkeep` line.
- A head held because its check was red on the base branch too (R23) is marked on the attempts.
  Once the base is green and the same head reads as a plain failure, R20a updates its branch from
  the base (the same update-branch call, no agent run) instead of rerunning the check (R22) or
  sending it to `CI Fix` (R21); the next rules read the new head, so only a head still red after the
  update goes to `CI Fix`. A head GitHub can't update loses the mark, MUST be read
  again at once, and follows R22 and R21.
- A check that failed for Symphony's own runner, not for the code (the runner or its VM broke, or the job
  filled a disk of the runner's, as the runner's record says), MUST NOT count as a failed check: no rerun
  (R22), no `CI Fix` run (R21), no attempt spent. While Symphony's own rerun of the job is to report, or
  the VM has yet to say how the runner ended (two minutes at most from the job's end), the check reads as
  one still to report, and the decision's reason says why it waits. A job that is not run again leaves
  the head red (`red_kind: runner_failure`) without a `CI Fix` run, and R19c MUST ask a person whether to run it
  again, naming the check, the pull request and the cause. Asked to, Symphony has GitHub rerun the job as it does its own
  reruns, whatever the attempt; else it runs nothing again and the ticket waits on the person. An open question
  is withdrawn once the head no longer waits on the job. A check of
  the same workflow run that only sums it up counts with it. What reads a pull request's checks for a run (its CI wait,
  its landing, its tools) MUST NOT report such a check as failed either.
- A failed job MUST be read once it ended, from GitHub's delivery of its end, without waiting for its workflow run. When its log names
  the tests that failed, each for the first time on the pull request, none known to fail now and then, and the check is not red on the base
  branch too, the ticket goes to `CI Fix` at once with no rerun (R21). Every other failure not rerun yet waits for the workflow run
  to finish (R19b), since GitHub refuses a rerun before that, and is rerun once (R22). A `CI Fix` run started with no rerun
  that changes nothing MUST NOT be parked: the check is rerun once on the same head next, so a test that passes is remembered as a flake.
  No `CI Fix` run starts on a decision older than the end of the run that decision was for.
- A failed test MUST be remembered per repository by the name GitHub's annotations or its test runner give it: the pull requests it
  fails on and what is under way there, each commit it failed and then passed on (a flake, counted once per commit and recorded
  on the ticket as a `ci_flake` signal), the open ticket that owns it, and the pull request's commit that changed its
  file and after which its job passed. A flake not seen for 14 days is forgotten, and at once when the ticket
  that owns the test or the one that fixed it is done. When every test that failed on a head is known to fail now and then from elsewhere than the
  ticket's own pull request, the check is rerun once, whatever `flaky_retry` or the base branch says (R22); red
  again, it goes to `CI Fix` as any failure does (R21) and spends an attempt, and when no open ticket owns the test one is filed for it, which
  the pull request's ticket MUST NOT wait on. A `CI Fix` run MUST be told of the ticket that owns a failed test and MAY fix it; the owning ticket's Conductor
  facts then name the commit that did (`failing_tests`). A ticket Symphony filed so that has not started is cancelled by Symphony, with
  why, once a merged pull request fixed its tests; one a person or a Conductor filed is only told.
- An action is applied at most once per head and rule in a stay in the phase (the phase a move of
  the watcher put the ticket in starts a new stay), so a repeated poll never repeats a move, a
  rerun, an update-branch or a fix-ticket filing. An action that fails is not recorded, and the
  next poll decides again from fresh facts.
- The ticket's state record keeps the facts, the decision (rule, kind, reason, who a wait is on and
  what ends it), the actions applied in the stay, the attempts and what a `CI Fix` run's prompt
  reads (the red head's failure, the conflict), with the CI failure of a head QA is on or failed, which
  the rework run of a QA fail is told. A failure the watcher learns of while a rework run works on that
  head MUST be sent to the run (`conductor.steer`, `trigger` `ci_failed`), once per head and set of failed
  checks. `/api/v1/state` lists them under each watched
  issue's `watch`. The ticket's CI label follows the facts.
- Each poll also flags a silent wait: a watched ticket with no active run, no hold, no action the
  watcher applied on that poll, no decided run whose situation names a wait (a slot, a provider's
  reserve, a build, CI, a dependency, sub-tickets, a pause) and no decision
  from the last two polls that names who it waits on and what ends the wait, on two polls at least
  a poll interval apart (an extra poll inside an interval counts for none), or a wait on CI past
  `ci.merging_wait_timeout_ms` or on GitHub's rate limit one poll past its reset. An upkeep GitHub
  refused on the head (kept on the record as `upkeep_failure`) makes the ticket quiet whatever its
  decision waits on, so an update-branch refused on every poll is listed after two polls. So does
  R28 waiting on the update U1 made on the same head on an earlier poll (GitHub took it, or found
  a conflict, and the head never moved). `/api/v1/state` lists it under `silent_waits`, and it logs one `pr_watch.silent_wait`
  line. `POST /api/v1/issues/<identifier>/watch/check` makes the watcher read and decide on the
  ticket at once and returns its `watch` (`docs/pr-ci-decisions.md#silent-waits`).
- A CI Fix run sent for a red head spends a red attempt, held against
  `pull_requests.checks.max_fix_attempts` (default 10); one sent for a conflict spends a conflict
  attempt, against a fixed 3. Both reset only when the PR is green and conflict-free. The red
  backstop also fires after 3 CI Fix runs in a row met the same failure (the same check and first
  error line), whatever the count. At the backstop the watcher turns auto-merge off and the
  self-heal lane files or reuses one fix ticket for the failing check (component `ci:<check>`) in
  the repo whose CI fails and holds the ticket on it in place (no Linear blocker link), logging
  `pr_watch.ci_fix_ticket`; no person is asked, and the count restarts when that hold clears. A
  conflict back after 3 fix runs waits on the open PRs that share its files (below), or goes to
  `Rework` when none does.
- In `Merging`, with `pull_requests.auto_merge` on: a CLEAN, green PR is squash-merged at once; a
  PR with checks running or branch protection holding it gets GitHub auto-merge (squash, the PR
  title as `<title> (#<number>)` and its body, `expectedHeadOid` the read head) once per head; a
  `BEHIND` PR waits for the upkeep's update-branch (above); a PR `BLOCKED` on a green head past
  `checks.landing_wait_timeout_ms` goes to the landing agent, with a comment; a merged PR moves
  the ticket to `Done`, or to the waiting state with started sub-issues open. Auto-merge goes off
  before a `CI Fix` run, a fix-ticket hold, a conflict wait or a person's question, and whenever the
  ticket is outside `Merging`. A head a person pushed in `Merging` sends the ticket back to the
  Code Review state. A `protected-paths-check` check that only a person clears asks a person once per
  stay in `Merging`, unless the ticket's `PathUnlock` grants cover every protected path the PR
  changes, in which case the head reads as green. The question offers "Allow the
  change", whose `unlocks` carry the protected paths the PR changes (recommended when the ticket's
  description or a person's ruling names one), and "Drop the change in Rework"; it names each file
  by its plain description, never its path, and no option asks for a label. Each
  turn-off writes an `auto_merge_disabled` audit event and a ticket comment.
- The orchestrator starts a Code Review or QA run only on the watcher's decision `dispatch`, and,
  with auto-merge on, a `Merging` landing agent only on `land_agent` (or when the ticket has no
  PR). `/api/v1/state` lists the `Merging` PRs under `auto_merge`.

Landing order of PRs that change the same files:

- On each poll of a repository with two or more watched PRs, or one whose PR conflicts or waits on
  its competitors, the watcher reads the repository's open PRs and the paths each changes in one GraphQL query (the 100 most recently updated, the
  first 100 paths of each), so the files follow every head. When the read fails it logs it and
  keeps the paths and wait each record last had. A ticket's record keeps its overlap data under
  `landing`: the paths, the head they were read at, the state the ticket was read in and since
  when, when its state or head last moved, and the PR it waits for and since when.
- Two watched PRs overlap when they share a path; the weight of the overlap is the number of paths
  they share. Watched PRs land in this order: the ticket furthest along first (`Merging`, then the
  QA state, then the Code Review state, then `Rework`, then any other state; a ticket in `CI Fix`
  ranks by the state its stay returns to), then, of those equally far, a PR that conflicts with the
  base branch after the ones that don't (it can't land before a fix run), then the one longest in
  its state, then the lower PR number.
- A PR waits for the first PR above it in that order that shares a path with it and leads: a PR
  on a hold (any kind) or whose state and head haven't moved for two hours doesn't lead, and a
  PR that waits counts as moving on every poll it waits. The order is
  total, so a group of overlapping PRs never deadlocks.
- A waiting PR keeps working (review, QA, rework); only its sync with the base branch waits: no
  conflict-fix run and no update-branch.
- A PR that conflicts while one ahead of it shares a path (R14a), or whose conflict came back after
  its 3 fix runs while other open PRs share its paths (R15), waits on them as a visible dependency:
  a `Blocked` hold whose `waits_on` type is `landing`, in place, in any watched phase ("Waiting on
  MT-1 and MT-2 to land: they change the same files (a.ex, b.md)"; auto-merge off in `Merging`).
  Symphony writes no Linear blocker link for it. A competing PR with no ticket (a person's) is named
  by number and title. The record keeps the competitors under `pr_watch.links` (`linked` says an
  earlier release added a Linear link for one; none is added now).
  `competing` (R15) is every open PR sharing a path, in any landing order, with its ticket when the
  watcher watches it, except one on a hold or idle two hours, and the wait at R15 steps behind them
  all: the ticket ranks after each, so none of them waits for it.
- No wait closes a cycle: neither `ahead` nor `competing` names a ticket already blocked, directly
  or through others, by the waiting one (its stored dependencies and the waits the watcher
  recorded).
- The watcher judges the hold on every read: a competitor that lands (its ticket terminal, its PR
  merged) stays recorded, as history; one that leaves the race (PR closed, on a hold, idle two
  hours, no longer sharing a path) is dropped. The hold clears once no competitor is left, and the
  same read decides on the conflict; the R15 wait restarts the conflict count. A person's `Unblock`
  clears the hold and stops the wait on those PRs while they stay open. A ticket the watcher stops watching ends its
  wait the same way.
- `/api/v1/state` lists every waiting PR under `landing_waits`: `issue_id`, `issue_identifier`,
  `pull_request_url`, `state`, `waits_for` (`issue_id`, `issue_identifier`, `pull_request_url`,
  `state`; for a landing hold whose competitors the order doesn't name, its first competitor),
  `shared_files` (the count), `files` (the first 10 shared paths), `reason` (the landing hold's,
  else the watcher's, `Lands after MT-1: they change the same files (lib/a.ex)`) and `since`.
- The agent's first-turn prompt lists the other open PRs the watcher holds, with their state, URL
  and paths: the ones that share paths with the ticket's own PR (and the one it waits for), or,
  for a ticket with no PR in the map yet, every one, so the agent can stack its branch on one
  instead of meeting the conflict after it lands. The paths are GitHub's, so they are sanitized and
  marked untrusted.

When a landing run (issue in `Merging` with an attached PR) finishes a turn while the PR head's
checks are pending, the agent runner MUST end the run instead of starting another continuation
turn, and the orchestrator MUST hold the issue in `Merging` without a continuation retry and
without dispatching it. The hold ends, and the landing agent is dispatched again through the normal
poll, when the CI poller has observed that same head SHA with green checks, or when
`pull_requests.checks.landing_wait_timeout_ms` has passed. The hold is dropped without a landing
dispatch when the issue leaves `Merging` (for example the CI-failure dispatch moves it to
`CI Fix`). Holds live in orchestrator memory; after a restart the landing agent runs again and
re-establishes the hold if checks are still pending.

The orchestrator continues to own active-state dispatch, retry, run-store run records, and
dashboard-visible agent execution. The PR review poller owns review-comment polling, its rework
transitions and tracked PR cleanup, and settles a merged PR once: it reads the ticket from its
record, never moves one whose record is closed, and a later poll of the same merged PR moves nothing.
The PR and CI watcher owns every CI and merge decision. Pending
review-comment, merge-conflict, and CI-failure prompt context lookups use the issue's repository
scope when one is known, and otherwise search the configured repositories.

#### 7.5.2 Workflows on main

Symphony reads every workflow's finished runs on `main` of a configured repo from GitHub's
`workflow_run` delivery, with no polling of its own (`SymphonyElixir.MainWorkflows`): whatever
started the run (a merge, a schedule, a person), unless a pull request did. The workflow's name comes
from the delivery; no list of workflow names is kept. The `release` workflow is read by the release
build watch (`SymphonyElixir.ReleaseBuild`), which hands it a failure of its release gate's job and
every published build.

- A failed run (`failure`, `timed_out`) whose jobs ran a step files one Urgent fix ticket for its
  workflow under the configured repo whose GitHub repository sent the delivery, through Symphony's
  record, in Todo, at the top of the dispatch queue. It carries what GitHub's jobs API says of the
  failed attempt (never the run's latest attempt): the run and attempt links, the commit, its pull
  request and what it changed, the workflow, and for each job that caused the failure (a job that
  started only after another failed job completed is one only when its own failed step names a
  failed test or prints an error line of its own; a gate that only sums up the others is not) its page, its failed step with a link to the step's log, the tests the step's own lines name
  as failed (read by the test runners' readers: ExUnit, `go test -json`, `xcodebuild`) with their
  `file:line`, assertion or message and code line, the totals, and the commands that run those tests
  again (`mix test <file:line>`, `go test -run`, and for an XCUITest test the `run` line of the
  manifest's scenario whose suite's `-scheme` is the test's target with `-only-testing`, as
  `run_e2e_tests` runs it, or a line saying no scenario's suite has that target); for a step that names no failed test, its
  own lines, or the last 60 with how many there are, and the first that reads like an error. The lines
  before that one MUST NOT be dropped: the one that names the cause need not read like an error. The
  ticket and its kept fix hold the run's id, the attempt and the failed job's id, as `github_ci_log`
  takes them. A failed job whose log GitHub does not give MUST be named with its failed step and
  GitHub's words, and so MUST a run whose jobs it does not give. When more jobs failed than the ticket
  quotes, it MUST say how many failed in all and name the others with their job ids. Then what done
  means. A run whose
  jobs ran no step (no machine took it), a cancelled run, and a run of a repository no repo is
  configured for file nothing. A job that failed for its Symphony runner (the runner or its VM broke, or
  the job filled a disk of the runner's, as the runner's record says it, never a log) MUST be left out, and so MUST a job that only sums it up: the
  ticket is filed for the other failed jobs, and none is when nothing else failed. When the runner of a
  failed job has not ended yet, its end is waited for, two minutes at most.
- One fix ticket is open per repo and workflow. While it is, the workflow's next failure adds its
  evidence to it as a comment and leaves it where it is in the queue; a redelivery of the run and attempt already added adds nothing. A failure
  after the ticket is terminal files a new one.
- Once the ticket has the failure of a run's first attempt, GitHub MUST be asked to run the failed jobs
  again, once: nothing else runs the workflow on `main` before the next merge, and a pull request red on
  the same check waits for `main` (R23), so each would wait for the other. A rerun GitHub refuses MUST be
  said on the ticket's history. A later attempt that fails is not run again. The `release` workflow has
  its own rule, next.
- The release build watch names the gate's failed job and step from the same jobs API, with the
  jobs' times, so a job that only waited on a failed one is not the one named. A gate's job that failed
  for its Symphony runner MUST be left out in the same way: when nothing else failed, no fix ticket is
  filed and the run is rerun once, unless a newer one replaced it. A person is asked when the second
  attempt fails so too, when GitHub refuses the rerun, or when the job is past the gate. A release run cancelled
  while a newer one exists on `main` was replaced by it, whether or not a job had started: it files
  nothing, asks nothing and is not run again, and the tickets held for it wait for the newer build.
- A fix ticket MUST NOT hold any other ticket at dispatch: it is filed right before the
  first queued ticket of its own repository, never ahead of another repository's, and the rest is
  dispatched as usual. No update hold waits on it (Section 8.2).
- A run of the workflow on a later commit that passes on `main` while its fix ticket is open adds a
  comment saying so and what the ticket still asks for (a check that fails at random is a defect in
  the check); the ticket is neither closed nor moved.
- A rerun of the failed run on the same commit, with no change, that passes shows a flaky check.
  The ticket stays open (a flaky check is a defect to fix at its cause) but is no longer red: its
  title becomes `Flaky in CI: <the flaky tests>` (the failed step when no test was named), in
  Symphony's record and its Linear copy (a Linear write that fails is written again by the reconcile
  until Linear holds the record's title), a comment says the rerun passed with its link and names the failed attempt's job, whose log holds the cause, and it moves
  to the end of the queue, where a new ticket goes. The workflow's next failure adds its evidence to
  the same ticket, gives it back the failure's title and moves it ahead of its repository's tickets.
- The workflow is red from its failure until a later run, or a rerun, passes or its fix ticket is
  terminal; the state payload lists the red ones under `red_workflows`. A pass delivered while the
  failure's evidence is still read counts: a failure recorded after a pass of a later run, or of a
  later attempt of its own run, is green at once.

### 7.6 Ticket State Machine

Every repo runs the one machine below; the per-repo `repositories[].state_machine` switch and the
legacy machine are retired with the `In Review` and `Human Review` states. The `Auto Review` and
`Plan Review` states and the acceptance gate are retired too (see **Retired states** below). The design of
record is [`docs/design/state-machine.md`](docs/design/state-machine.md); this section states what
the implementation enforces.

States and owners:

| State | Owner | Entered by | Left by |
|---|---|---|---|
| `Backlog` | Person | A person's deprioritize | A person's triage to `Todo` |
| `Todo` | Machine | Triage | The claim → `In Progress` |
| `In Progress` | Agent | The claim; `Restart`; PR review comments (addressed on the same PR) | The handoff → `Code Review` |
| `Code Review` | Agent (reviewer) | The handoff (from `In Progress` or `Rework`); a `CI Fix` return | Approve → `QA`, or `Merging` when QA is skipped; an approve whose head misses the QA seed or fixture state a QA check of the plan is walked on → `Rework`; rework → `Rework`; block → `Needs Decision` hold; an approve on a failed head, or a conflict → `CI Fix` |
| `QA` | Agent (QA) | A Code Review approve; a `Rework` that answered every finding without a code change (after a QA fail, or a blocked QA pass the Conductor routed to `Rework`), which is never parked for no progress | Pass → `Merging`; fail → `Rework`; missing QA seed or fixture state on the head → `Rework` with no QA session; a head that failed before the pass started, or a conflict → `CI Fix` |
| `Merging` | Machine | QA pass, or an approve that skipped QA (with manual review on, after its confirmation), never while a check of the plan the merge waits on is open | Merged → `Done`, or `Waiting on sub-tickets` while started sub-tickets are open; red head or conflict → `CI Fix`; the plan holds the merge → `Rework` |
| `Rework` | Agent | A rework verdict; a QA fail; a substantive CI Fix; a plan change | The handoff → `Code Review`; every finding of a QA fail answered on the unchanged head → `QA` |
| `CI Fix` | Agent (mechanical lane) | A red head or a conflict in `Code Review`, `QA`, `Merging` or `Rework` | A green head → the recorded origin, approvals carried (from `Merging` with a new head under a QA pass: → `QA`, which keeps the pass or walks the head again; none once a plan version was written after the code: → `Rework`); substantive → `Rework`; access needed → `Needs Decision` hold |
| `Waiting on sub-tickets` | Machine | A split; a merge with started sub-tickets open; a move of a ticket that has sub-tickets | Every sub-ticket terminal → `Epic Review` (a non-plan ticket → `Done`) |
| `Epic Review` | Machine + QA agent | Every sub-ticket terminal | Resolves the checks of the epic's plan on the record; pass → `Done`; gaps → follow-ups filed in `Todo`, parent → `Waiting on sub-tickets` |
| `Done` | — | A merge; an epic review pass | — |

Rules:

- **One writer.** Every move is a named signal performed through `TransitionGuard` and its one
  edge table. Agents and people request
  moves; the guard validates and performs them. An agent's request to enter `Code Review`, `QA`,
  `Epic Review` or `Waiting on sub-tickets` MUST be refused. A request for
  `In Progress` from `Rework`, `Code Review`, `QA` or `Merging` MUST be refused as a `Restart`.
- **The plan holds the merge.** A move into `Merging`, and a move to `Done` that closes a ticket on
  its own pull request (a merge, a person's move), MUST be refused while a check of the ticket's
  current plan is open and unwaived. A plan version written after the
  newest implementation or rework run started cancels every approval of the code: from `Code Review`,
  `QA`, `CI Fix` and `Merging` the ticket goes to `Rework` and no approval carries it on. So does a
  Conductor turn's `hold`, at any turn. The PR and CI watcher turns
  GitHub auto-merge off before such a move (R9a in `docs/pr-ci-decisions.md`). While a Conductor turn
  works on a ticket in `Merging`, its look before the merge included, Symphony MUST NOT merge its pull
  request, arm auto-merge, or start a CI Fix on it (R9b): the turn may ask the person, hold the merge
  or say how a red CI is repaired. A pull request merged
  by hand meanwhile leaves the ticket out of `Done` until the person waives the open checks.
- **Explicit handoff.** `In Progress` and `Rework` advance to `Code Review` only on the handoff
  signal the push and pull-request tool hooks record against the pushed head. A run that stops
  quiet with its open PR already on its workspace HEAD has nothing to push, a finished Rework run
  may have pushed past the hooks, an unchanged CI-caused Rework has no push to hook, and a step
  list's machine `handoff` step pushes with its own command, so in each the runner, on seeing the PR
  on that HEAD, records the signal for that head and hands off in the same run. A machine `handoff`
  step does so only on the ticket as it stands when the
  step ends: not on a hold, still in the phase the run works, and nothing pending. A `Rework` run hands
  off once its head moved past the one the `Rework` started from, or, for a fix that needs no commit
  (a walkthrough proof recorded again, a description field), once the run itself called the push or
  pull-request tool for its unchanged head, or its machine `handoff` step pushed it, with no review,
  CI or conflict signal pending; a `Rework` run that only goes quiet on that head stays in `Rework`.
  A run that ends without it MUST record `handoff_missing` and leave the ticket where it is; the
  run's end then waits on GitHub or on the ticket's next run (Section 10.0). Recording a
  decision also lifts a `handoff_missing` hold on the same ticket, so the ticket resumes with no
  other hold to clear.
- **Dispatch-loop guard.** Every run dispatched for a ticket is recorded in its ticket-state record
  with its run kind and the state and PR head it started on: the head the branch is on, which is the
  ticket's last recorded push until the watcher reads a commit that reached the branch after it, and
  never a head read before that push. The guard reads the next run's head the same way. Before the next dispatch, the runs of
  the same kind since the ticket's last progress are counted against `watchdog.dispatch_loop_runs`
  within `watchdog.dispatch_loop_window_ms` and `watchdog.dispatch_loop_long_runs` within
  `watchdog.dispatch_loop_long_window_ms`. Progress is a state move or a new PR head (a run started on
  another state or head is not counted), a recorded verdict, or a hold that lifts; a run a usage
  limit or an unreachable model API stopped is not counted either, nor an epic review that found CI
  still running on its commit (that wait has its own bound, below). Past either limit the run MUST
  NOT be dispatched: the ticket is held `Blocked` with `waits_on.type` `dispatch_loop` and a reason
  naming the run kind, the count, the window and the last runs' outcomes (exit, whether they left a
  new PR head, the handoff signal or its absence), one error line is logged, and the Inbox (and so
  `waiting_on_you` in `/api/v1/state`) lists the ticket. Before the hold, Symphony asks a question
  through the Question service ("<id> ran N times in M minutes without finishing", options "Run it
  again", "Start it over from main" and "Keep it paused"), which pauses the ticket on a `question`
  reason; the hold names it (`waits_on.question_id`) and is cleared with it. A person lifts it with
  `Unblock` or `Restart`, which answer the question with the first or the second option, or answers
  the question, whose option does the same (the third leaves it paused), and the count starts
  again.
- **CI gates the merge.** CI state (`running` / `green` / `red`) is an attribute per PR head, not a
  state. A failed check only a person clears (`protected-paths-check`) does not make a head red: with no
  other failure, the head is green once its other checks passed. A green CI gates the merge, not the
  review or QA: the reviewer run MUST dispatch on a conflict-free PR whatever CI says, and a CI failure
  during it MUST NOT interrupt it. Its verdict applies CI's state: an approve on a head the PR
  watcher reads as red on a failure of its own MUST stay in `Code Review` with the approval recorded, go through the
  watcher's rerun and `CI Fix`, and carry on after it with no second review; a rework verdict goes
  to `Rework` whatever CI says. The QA run MUST dispatch on a conflict-free PR while its checks run, and
  on any red but a failure of the head's own: that one is rerun or goes to `CI Fix` first, since QA would
  walk code about to change. A CI failure that arrives during the pass MUST NOT interrupt it nor start a
  `CI Fix` run before it ends. This holds whether the poll, a
  retry or the continuation of an earlier run (the reviewer's approve moving the ticket into `QA`)
  dispatches it; a run the watcher holds back records `code_review_head_not_green` or `qa_head_not_green`, with
  the PR watcher's reason, once per head and reason. A change that does not build on the QA pass's host fails the pass to
`Rework` with the build's command, status and output (Section 5.4.17). A
  QA `fail` goes to `Rework` whatever CI says, but for a head that conflicts with its base; when CI
  failed on that head too, its rework run MUST be told both and no `CI Fix` run starts beside it. A block
  or an inconclusive pass on a head red on a failure of its own, and any of the three on a conflicting
  one, is recorded `blocked` with the component `ci` and leaves the ticket in `QA` for the watcher to
  route; it MUST NOT go to `Rework`. A red head in `Code Review` once approved, in
  `QA`, `Merging` or `Rework`, or a PR that conflicts with its base, MUST enter `CI Fix` with its
  origin recorded, whether or not the PR also conflicts, once its ticket holds a slot: a ticket
  without one MUST NOT have its branch updated, its checks rerun or a conflict fixed, and MUST keep every hold it has; it does all of that when it takes a slot
  (Section 8.3). The exception is a `Rework` head Code
  Review's changes verdict or a QA `fail` stands on, or whose merge the ticket's plan holds: its code is about to change, so the watcher MUST NOT rerun its
  checks, update its branch or send it to `CI Fix` for a red check, and the rework run goes ahead
  whatever CI says. An approval held in `Code Review`, or through `CI Fix` back to it, MUST be carried
  to the head an update of the branch made, with no second review. A `Code Review` or `QA` ticket back from
  `CI Fix` on the same red head or the same conflict (a repair that pushed nothing) MUST enter
  `CI Fix` again, until the fix attempts run out. Then neither asks a person: a red head gets a
  fix ticket for its failing check and a `Blocked` hold on it, and a conflict waits on the PRs
  that share its files, or goes to `Rework` when none does (Section 7.5.1). Reviewer comments left on a PR in `Code Review` or `QA` are not a
  rework in flight and MUST NOT hold a red head back. A repo with the reviewer off parks its
  `Code Review` tickets with `code_review_reviewer_disabled` recorded and never approves without a
  reviewer.
- **Verdicts bind to a head.** Code Review and QA verdicts are recorded against the head SHA they
  judged. A mechanical `CI Fix` re-binds Code Review's approval to the repaired head; `Rework`
  invalidates it, so the new head is reviewed again. A QA pass that is the ticket's newest QA verdict
  MUST be kept, with its proofs, on a later head whose pushes since reach no client QA walks (a test or
  a CI file, say), read by the same decision that skips QA on the pushes' own paths, without the base
  branch's changes merged in between; QA walks the head again when they do reach one, when they cannot
  be read, or when the plan has an open check only QA proves. The `QA` state decides it with no session,
  so a `CI Fix` that left `Merging` and pushed a new head returns to `QA` when a pass is on record. A
  merge a person confirmed under the kept pass is not asked again.
- **QA skip.** Code Review's approve carries a recorded run-or-skip decision: a diff that reaches
  no client on the repository's map (docs, tests, `auto_review.skip_globs`, a part no client
  reaches) skips QA; any other diff runs it. A diff with no
  changed path is no change at all and MUST NOT skip QA: the Code Review approve and the QA run pause
  the ticket on a `Needs Decision` hold instead, with no verdict and no move.
- **No run without the pull request.** A ticket in `Code Review`, `QA`, `CI Fix`, `Rework` or
  `Merging` whose recorded pull request is closed (a `Backlog` move closes it, and moving the ticket
  back does not reopen it) MUST NOT start a run: it pauses on a `Needs Decision` hold asking to
  reopen the pull request, restart or cancel the ticket. The QA run holds the same way for a ticket
  with no open pull request recorded.
- **Holds overlay, never relocate.** `Blocked` and `Needs Decision` are holds persisted in the
  ticket-state store and projected as machine-owned labels, which only the machine writes. A held
  ticket MUST NOT dispatch and MUST NOT move because of the hold. `Blocked` is set by an agent's
  request to park in `Backlog` from `In Progress` or `Rework` (its block report), a self-heal fix ticket (including the PR and CI
  watcher's fix ticket for a check that keeps failing), or the watcher's wait on competing PRs (its
  `landing` kind), and clears by itself when
  what it waits on goes terminal (an access hold clears on a person's `Unblock`). The tracker's
  blocker links set no hold: Symphony does not read them, and a ticket's stored dependencies hold it
  through the dispatch gate alone (Section 8.2). A block report from a ticket with open stored
  dependencies MUST record a dependency hold on them, which clears by itself once each is met (or
  removed), in whatever phase the ticket is, and the ticket dispatches again in that phase; outside
  `Todo`, a dependency whose fix merged into Symphony itself also waits until the running app
  includes its merge commit. A block report with no open dependency records an access hold. Beside a dependency or fix-ticket hold, the ticket's pause has one `ticket`
  reason per ticket the hold waits on ("Waiting for TP-12 to finish"), set by the same writer
  whoever paused it. A reason clears the moment the ticket it waits on no longer holds it: the write
  of that ticket's phase (a cancel, a merge, a move to Done) lifts the reasons that wait on it in the
  same call, and a write of a ticket's stored dependencies (one removed) lifts its own, each through
  the pause's one writer with its event; the poll also clears, for every paused ticket of the repo
  whether the poll read it or not, any reason a failed write left, so the pause clears with the
  last. A fix ticket that ended other than Done (Canceled, Duplicate) merged nothing: its reason
  clears at once, never waiting for an app update. The Director MAY release a fix-ticket reason with
  `Unblock` from the ticket page; it is not listed in the Inbox, which lists only what needs a
  person. A person's `Start now` clears the holds it overrides before the run starts (a fix-ticket
  or dependency reason, and any reason `Unblock` releases), each with its event; a wait on competing
  PRs stays. A block report's dependency hold names its blockers until the last is
  terminal, but its pause drops each blocker's reason as soon as that one is terminal (keeping the
  ones the hold waits on for an app update), and a reason self-heal or a block report set that no
  hold names any more is cleared on the next poll, as is any reason the retired hold on the
  tracker's blocker links (the rule "Blocked-by links") left behind. A block report with no open
  dependency asks a question through the
  Question service ("The run on <id> cannot continue on its own": "Unblock and run again" or "Keep it
  paused"), which the access hold names; `Unblock` answers it with the first option, and answering
  it with that option unblocks the ticket. Beside a landing hold, the pause has one reason per
  competing pull request ("Waiting for TP-1 to land: it changes the same files", or "Waiting for
  PR #12 (Title) to land: …" for a person's pull request with no ticket); the PR watcher clears each
  as its competitor lands or leaves the race, and `Unblock` clears every one of them and no other
  reason. Beside a CI-wait hold, the pause waits on an `environment` reason ("Waiting for CI on
  <commit> to finish"), which clears when CI on that commit completes or the epic review finds CI
  settled on its commit. An epic review is not dispatched while a workflow run on the head of its
  base branch is unfinished: the epic is paused on an `environment` reason of the same condition
  ("Waiting for CI on <branch> at <commit>: <workflows> still running"), which clears once no
  workflow run on that commit is unfinished, on the completion delivery of its last run or at boot,
  and the dispatch that follows reads the base branch again; beside
  self-heal's access hold, on one naming the broken QA component ("The QA machine is not
  reachable"), which clears when a QA pass or an epic review reaches a pass or fail verdict. `Unblock`
  clears both. A ticket stopped, held back by its stored dependencies or on a hold is listed under
  `dispatch_skipped` with its pause's text, every reason's line joined by `; ` whatever its kind; a
  ticket with no pause keeps the gate's own words.
  `Needs Decision` is set by an
  agent's `linear_request_human_action`, a Code Review escalation, a stuck self-heal, a manual
  review confirmation, or a ticket whose pull request is closed or whose diff is empty, and clears when the decision is recorded (the
  Inbox's Decide, or a withdrawal; a Linear comment answers nothing); the ticket continues where it stopped unless the decision
  directs a move.
- **Decisions are scope.** A person's answer to a decision request (the Director's Decide in the
  Inbox; no Linear comment is read as an answer) MUST be recorded in the ticket's store record, and
  there only: one entry per answered request, keyed by the request so a repeat records nothing,
  numbered `D1`, `D2`… with the date, the question, the answer and what it means for scope
  (deferred to a named ticket, out of scope, in scope, or as answered). Symphony MUST NOT write a
  decision into the ticket's Linear description, and MUST NOT read one from it. A Decisions section
  an older description still carries, between `<!-- symphony:decisions:start -->` and
  `<!-- symphony:decisions:end -->`, MUST be left byte for byte as it is by every description write,
  and MUST be kept out of every prompt and of the recorded ask; it is never a decision and grants
  nothing.
  The implementation, reviewer and QA prompts MUST render the decisions from the store record, with
  no Linear read, the reviewer and QA prompts with the rule that a finding contradicting a
  recorded decision is not a finding; a reviewer finding that names a recorded decision
  (`"decision": "D1"`) MUST be kept as a note, and a change request left with no other finding is an
  approval. A plain comment that opens with `Decision:` or `Ruling:` MUST NOT be read as a
  decision; a ruling recorded before (keyed `ruling-<id>`) stays on the record. The agents' comment
  tools MUST still refuse a body that opens that way.
- **A check has a type.** A check of a plan the Conductor writes MUST name its `type`, one of
  `test`, `qa_step`, `design_match` and `removed`, and an answer whose check names another type, or
  none, MUST be refused. The type fixes how the check is proved, inside the ticket's own runs: a
  `test` check by a test of the pull request the coding run names; a `qa_step` check by QA walking
  its `action` and what to `expect`; a `design_match` check by QA comparing the screen with its
  design; a `removed` check by Symphony's own search of the run's checkout for the check's `search`
  text, a literal line, under its `path` when it names one. The `plan_checks` step MUST run that
  search itself, record the check as proved (`by: search`) when it finds nothing, and fail naming
  the files that hold the text when it finds some; a proved `removed` check whose text the search
  finds again MUST be reopened (`found_again`). A plan written before types MUST still read: each
  check's type is derived from its stored `kind` and `proof` when the plan is read (`test`,
  `design` and `qa` to `test`, `design_match` and `qa_step`), and a stored check that derives to
  none of the types (one proved by something `attached`, or by the pull request's CI) is not a
  check: it MUST be left out when the plan is read, so it is not listed, not owed by any step or
  gate, and nobody is asked about it.
- **A pick that ends the run that asked.** An option of a question a run asks, on this machine or on
  a host, MAY carry `pause`, which pauses the ticket, or `back_to_review`, which sends its pull
  request back to Code Review as it is. Symphony MUST refuse `back_to_review` on a ticket outside
  Rework. Once the person picks such an option, Symphony MUST carry it out itself: it stops the run
  that asked, which is not handed the answer.
- **Waiving a check by a pick.** An option of a question a run or the Conductor asks MAY carry
  `waives`, the ids of checks of the ticket's plan picking it waives. Symphony MUST refuse the
  question when an id is not an open check of the current plan, naming the open ones, and the
  person's pick of that option MUST record each check as waived by the person, an outcome included,
  whichever way the question is answered. When the Conductor's answer waives an outcome, Symphony
  MUST record the waiver as the person's only when an answer the person gave on the ticket picked an
  option that waives that check; otherwise it MUST refuse it.
- **Pausing the ticket by a pick.** An option of a question a run asks MAY carry `pause`. The
  person's pick of it MUST stop the run that asked as the Director's Stop does (its workspace kept,
  the ticket paused until their Unblock); the run MUST NOT be handed that answer, and the next run
  of the ticket MUST NOT resume at the paused step with it. A run cannot close, cancel or end its
  ticket or itself, so its question offers no such option.
- **An answer Symphony refuses goes back to the Conductor.** When Symphony refuses a Conductor
  turn's answer (it cannot be read, its plan is refused, or it waives an outcome that is the
  person's to waive), it MUST ask the same turn again, with the reason, before anything of the
  answer is recorded or sent: once for each kind of refusal, and twice for an answer that cannot be
  read, which includes a text over its limit (the refusal says by how much, and nothing is cut). It
  MUST ask in the session that wrote the answer when the harness can resume it; otherwise the prompt
  MUST hold the refused answer. A refusal MUST name
  everything of its kind that is wrong. When a later answer still waives such an outcome, the waiver MUST
  be left out and the answer's update, instructions and steer MUST open by saying that the check is
  not waived, so none tells the person or a run of a waiver that did not happen.
- **Unlocking a protected path for the ticket.** The Conductor's facts and those of a plan's reviewer
  MUST hold the agent-protected paths and the ones the ticket's grants lift (`protected_paths`), and a
  coding run's prompt MUST list the protected paths and say to ask before it edits one, so none learns
  of them from a refused push. A decision request's option MAY carry `unlocks`, the
  agent-protected paths picking it grants; `linear_request_human_action` and the Conductor's
  `ask_person` MUST refuse a path outside
  the protected list, naming the list, and MUST keep refusing file names in labels, the question
  and the Why, which names each file by its plain description. The request comment carries the
  paths in a hidden line per option, never in the option's text. A pick of that option in the Inbox MUST record the paths with the decision (its
  `unlocks` on the ticket's store record) and grant each one for that ticket; an answer that picks no option, or more than
  one, grants nothing. The grant MUST be read from the ticket's store record only: its answered
  Question (the option its answer picked) and its recorded decisions, so a Question answered by its
  id, by its request comment or in the Inbox grants the same paths, and a description grants none. A recorded decision that says
  `Unlock <path> for <ticket>` MUST unlock that path only when the path is one of the workspace's
  agent-protected paths and the ticket is the one the decision is on. Each
  implementation run of the ticket MUST claim its grants in the ticket's store record before its
  session starts, and every run of the ticket keeps them: the run's sandbox write-deny lists (Claude `denyWrite` and
  `Edit` rules, Codex filesystem permissions, SRT `denyWrite`) MUST leave the path out, its prompt
  MUST name the path and the decision, and its `github_sync_base` and `github_push_branch` MUST
  accept the branch's change to it. Every other ticket MUST keep the protection. A store that cannot record the claim MUST unlock nothing. The agents' comment and
  sub-issue tools MUST refuse text that reads as such a grant or carries an option's hidden paths,
  and a reply under a request whose options unlock a path.
- **Escalation rules.** Code Review checks the repo's escalation rules (`EscalationRules`, the
  retired acceptance gate's deterministic rules, read from `auto_review.acceptance_gate.escalate`
  during its deprecation window) on the diff the reviewer judges, before the reviewer starts. The
  reviewer MUST run once per head: no rule starts a second pass. A risk rule — a changed path
  outside docs and tests matching `escalate.paths`, an added line matching `escalate.diff_patterns`,
  a dependency manifest change per `escalate.dependencies`, more than `escalate.max_changed_lines`
  lines outside docs and tests (every added, changed and removed line, or only the added and changed
  ones with `escalate.size_counts: added`), or more than `escalate.busy_files.max_lines` lines in
  one of the base branch's busiest files — MUST put its finding in plain words in the reviewer's
  instructions, and in the verdict's summary; with no match the instructions say nothing about
  rules. A change's size is three numbers outside docs and tests: added, changed (a line both
  removed and added, `min(additions, deletions)` per file) and removed lines. On an approval, a
  person rule — an `escalate.labels` label, or a title or
  description matching `escalate.ticket_patterns` — and a risk rule whose `escalate.on_match` key
  is `ask` (the default is `inform`) MUST pause the ticket in `Code Review` on a `Needs Decision`
  hold recommending QA; otherwise the approval routes at once. A deepened verdict an earlier version
  recorded (a second pass with no move) on a head no move has routed since MUST be routed once by
  the next dispatch, without reviewing again. A reviewer `block`, an inconclusive review that ran out of retries, and the
  fifth change request since the last approval, decision of the Director or Restart MUST pause the ticket on a
  `Needs Decision` hold recommending `Rework`. After that fifth one, only a pick of the confirmation may
  carry the head into QA unreviewed; any other answer that leaves the ticket in `Code Review` gets it a new review. Every escalation hold's confirmation continues into
  the QA state; its redirect sends the ticket to `Rework`. The Code Review reviewer judges the code
  and the change against the ticket's acceptance criteria, scope and intent; no reviewer runs
  before the push.
- **Retired states.** No move may enter `Auto Review`, `In Review`, `Human Review` or `Plan Review`
  (`TransitionGuard.retired_states/0`): `TransitionGuard.perform/4` and an agent's request both
  refuse it with `{:retired_state, name}`. A ticket still sitting in one is reported at startup with
  an error log line naming it and the move that frees it (`RetiredStates.report/1`), and listed in
  the dashboard's Drain report; nothing dispatches or moves it.
- **Manual review.** With `repositories[].manual_review: on`, the step into `Merging` waits on a
  `Needs Decision` hold carrying the recommendation, the review reasons, the QA result and the PR;
  confirming continues into `Merging`. Rework verdicts never wait on a person.
- **Self-heal.** A QA or epic review blocked by tooling or environment retries boundedly, then files
  (or reuses) one fix ticket per broken component and sets a `Blocked` hold on the affected ticket
  waiting on it. A new fix ticket is filed as the affected ticket's sub-ticket, so it runs through
  the slot the affected ticket keeps while it waits (Section 8.3). The PR and CI watcher's red backstop is such a block: a check still failing after
  `pull_requests.checks.max_fix_attempts` CI Fix runs, or after 3 in a row with the same failure,
  names the component `ci:<check>` (one fix ticket per failing check per repository, filed in the
  repository whose CI fails), and the affected ticket waits on it in place instead of asking. From the `QA` state only these blocks reach it: the ones the host raises itself (a fault of the pass's UI adapter, a service or the host, or an
app that built but did not start), the `needs_person` access cases, and the QA
  answer's `covered_by` and `needs_dev_server`. Any other blocked QA pass (the agent's own account
  of the block, a crashed or token-limited run, a check that never finished) names nothing broken,
  so it MUST pause on a Needs Decision hold after its retries instead of filing a fix ticket. The
  retries count the blocked passes in a row on the ticket's current change (since its last
  implementation or rework run ended, on any head; a block on CI spends none), so a merge of the
  base branch into the pull request starts no new count. That hold recommends running QA again
  until the person picked that option on the current change and QA ended the same way after it;
  from then on it recommends sending the ticket back to Rework. With the Conductor's
  `after_qa_blocked` junction on, such a pass (and an `inconclusive` one) first takes the
  Conductor's turn, after its verdict and report: the turn's `route` sends the ticket to Rework with
  its finding (at most 2 times per ticket) or to one more pass (while fewer than 3 passes in a row
  reached no result), and a question it asks holds the ticket in place of Symphony's own. A turn
  that is off, fails or routes nothing leaves the retry and the hold as they are.
  A run that fails in its own setup before the agent's first turn (any
  `verification_failed`: the dev server's build, start, health check or the bridge to its port) is a
  setup block. With the Conductor's `after_run_failed` junction on, the Conductor reads it before the
  next run, as every failed run. With it off: nothing changes between attempts, so it is not retried as a crash and goes to the
  same lane straight away, with its hold reason giving the cause in words (`verification.dev_server
  build failed with exit 127: a command it runs is not on the sandbox PATH`), its log line
  `Setup block for <ticket>: <component> — <cause>; self-heal holds it on <fix ticket>`, and the
  ticket listed under `/api/v1/state`'s `blocked` (kind `hold`) while the hold lasts. A lane that
  asks for another attempt, or cannot record the block, falls back to the crash retry. Each blocked QA attempt logs, and records on its `blocked` verdict, the block's
  reason, whether it needs a person, the model the run used and the playbooks it ran. A new fix ticket takes the affected ticket's priority when that is more urgent than
  High (an Urgent ticket's fix is Urgent, so `tickets.priorities` dispatches it), else High; a
  reused one keeps its priority. A new fix ticket is assigned to the user the fix's repo polls for
  (its route's `assignee`, else `issues.linear.assignee`), so Symphony dispatches it; with none
  configured, or one that cannot be resolved, it takes the affected ticket's assignee. A fix ticket
  is reused only while it is open and was filed for the same failure (the same normalized cause); a
  terminal one, or one for another failure of the same component, gets a new fix ticket instead. A
  QA answer may name an open ticket that already tracks the missing QA tool (`covered_by`); the
  hold then waits on that ticket, linked as blocked-by, and nothing is filed. A QA answer that says
  a step needs the project's own server and the pass had no dev server (`needs_dev_server`) names
  the `dev_server` component, whose fix ticket lands in the project's repository. A block whose fix
  belongs to another repository than the last recorded one is a new break, filed there rather than
  compared with the old failure. A missing host tool or capability is never `needs_person`: only a secret,
  an account or a device the host lacks is. The hold lifts when the fix ticket is terminal, except
  for a fix merged into the repository the running build comes from: like the app-update hold on a
  `Todo` ticket, it stays, its reason saying so, until the running build includes the fix's merge
  commit. Only the same failure recurring with no new information escalates to a
  `Needs Decision` hold.
- **Epic path.** Once every sub-ticket is terminal the machine enters `Epic Review` and runs the QA agent against the default branch; it files follow-ups
  in `Todo` under the epic, never in `Backlog`, each with the epic's priority so
  `tickets.priorities` dispatches them like the epic. Each follow-up must be checkable on its own
  PR before it merges: a gap whose check needs another unmerged ticket, or the change running in
  Symphony, is filed as two follow-ups, the second blocked by the first (a gap names its blocker,
  another gap of the same answer or a sub-ticket of the epic; any other blocker is logged and left
  out). The review files one follow-up per defect, not per failing step: each failing step names
  the defect it rests on, steps that fail for one cause (a plan-level step that fails only because
  a design check failed, and that check) name the same defect, and their follow-up lists every one
  of those steps with its evidence and makes each an acceptance criterion. A failing step that names
  no defect is a follow-up of its own. No `Final verification:` ticket or close-out run is created.
  The epic's definition of done is the checks of its current plan in Symphony's record
  (`SymphonyElixir.TicketChecks`), as for any ticket: the review MUST NOT read rows of the epic's
  Linear description for it. The agent is given each check's id and statement, and each step of its
  answer names the check it resolves. A check the review found met (every step naming it passed) is
  proved on the epic, a `check.proved` with `by: qa` on the commit reviewed, once per check and
  commit, so the ticket page shows it as any proved check; a check not met stays open and its gap
  is a follow-up. A `pass` that resolved none of the checks, or left more than half of them
  unresolved, is `blocked`. A waived check is not resolved, and an epic that holds no plan has no
  checks and is judged from its ask, plan documents and journeys. A change to what an epic must
  deliver arrives as a message (the control API's, or the Conductor's own powers) and changes its
  plan and checks; nothing tells an agent or a person to edit the epic's Linear description.
- **Prompt.** The rendered prompt MUST NOT name Auto Review, `In Review`, the Human Review state,
  supervisor checks or `Final verification:` tickets. Prompt assembly still passes `state_machine`,
  always `designed`, so an instruction file that branches on it keeps rendering.

## 8. Polling, Scheduling, and Reconciliation

### 8.1 Poll Loop

At startup, the service validates config, performs startup cleanup, schedules an immediate tick, and
then repeats every `issues.poll_interval_ms`.

The effective poll interval SHOULD be updated when config changes are re-applied.

Tick sequence:

1. Reconcile running issues.
2. Run workspace lifecycle preflight, including throttled age GC and free-space quota checks.
3. Run dispatch preflight validation.
4. Fetch candidate issues from tracker using active states.
5. Sort issues by dispatch priority.
6. Dispatch eligible issues while slots remain.
7. Notify observability/status consumers of state changes.

If per-tick validation fails, dispatch is skipped for that tick, but reconciliation still happens
first.

### 8.2 Candidate Selection Rules

An issue is dispatch-eligible only if all are true:

- It has `id`, `identifier`, `title`, and `state`.
- Its state is in `active_states` and not in `terminal_states`.
- It is not already in `running`.
- It is not already in `claimed`.
- Its priority is among `tickets.priorities` when that key is set, unless it is a retry waiting
  for a slot (see 5.4).
- It holds a slot, or a slot is free (Section 8.3).
- Dependency rule passes, in every active phase (the stored dependencies, below; the tracker's
  blocker links are not read and hold nothing):
  - In any active state (`Todo`, `In Progress`, `Rework`, `CI Fix`, `Code Review`, `QA`, `Merging`
    and the other states dispatch picks work up from), do not dispatch while a stored dependency is
    not met. The gate decides from the records on every pass and writes no pause; the first pass
    that finds every dependency met dispatches the ticket again in its phase, with no state move.
  - A `done` dependency is met once the other issue's record says `Done`. `Merging`, `Code Review`,
    `QA` and `Rework` still hold, since its change is not on the default branch yet. One exception:
    a non-plan issue its PR's merge put in the waiting state (default `Waiting on sub-tickets`)
    meets it, since its change is on the default branch; a sub-ticket that depends on its own merged
    parent would otherwise deadlock with it. A plan parent in the waiting state still holds. A
    groomed issue (one that holds a `plan.written`) meets it once its record says its pull request
    merged, whatever its state. An issue Symphony holds no record of meets none.
  - A dependency added while a run is under way never stops the worker once its agent session
    started: the turn in flight finishes, the run starts no further turn, and the next dispatch is
    held. One that reaches the ticket's record while the run is still starting (dispatched, no
    agent session yet) stops that start, and the gate holds the ticket.
  - A new ticket's stored dependencies may reach its record a moment after it is filed. The first
    dispatch of a ticket Linear created less than a few seconds ago (`Config.dispatch_settle_ms/0`,
    five seconds) waits: one timer is set for the end of that settle, and the ticket is settled when
    it fires or at the ticket's next record change, whichever comes first, and judged from its
    record; nothing is read from Linear. The candidate is listed
    under `dispatch_skipped` meanwhile ("waiting for its relations: Linear created it a moment
    ago"). An older ticket, or one with no creation time, dispatches at once.
  - The status snapshot lists each held candidate with its open stored dependencies (`blocked` in
    `/api/v1/state`, for example "MT-12 waiting on MT-15 (In Progress)"), and the dashboard shows
    them under "Waiting on blockers".
  - A fix to Symphony itself takes effect when the running app is updated, not when it merges.
    When the running build knows its commit and repository (`SYMPHONY_BUILD_SHA` and
    `SYMPHONY_BUILD_REPO`, set by the release workflow), a `Todo` issue whose `done` dependencies
    are all met stays held while a dependency's merged pull request (read from that issue's record
    and Symphony's record of its pull request, never from the tracker's links) is in that repository
    and its merge commit is not in the running build (GitHub compares `<merge sha>...<build sha>` as neither
    `ahead` nor `identical`). The wait lives on the issue's pause: one `build` reason per such
    blocker ("Waiting for a Symphony update that includes MT-15's fix", `waits_on:
    {pull_request: 132}`), written by the poll and kept across a restart, and cleared on the first
    poll after the running build includes the merge commit, the issue leaves `Todo`, gains an open
    dependency or the `skip-update-hold` label, loses the dependency, or the build has no sha. A
    `released` dependency is the dependency gate's own wait for the build. Its `blocked` entry, read from
    the pause, has `kind: "app_update"` and the reason's line as its `reason`, the dispatch gate
    gives the same line, and `app_update.unblocks` counts these issues. While the release build of
    the fix's merge commit isn't published, the `reason` and the gate's line say what it is at
    ("Waiting for the v0.0.1.750 build with MT-15's fix: queued on GitHub for 23 min"), and
    `app_update.build_line` gives that line without the fix (null otherwise). Every merge to `main`
    of Symphony's own repository is watched the same way, held issue or not: the newest `release`
    push run on `main`, read at most once a minute by the poll and at once on its `workflow_run`
    delivery, is rerun when GitHub cancelled it for lack of a machine (twice at most). Starvation is
    decided by whether a job started, not by the run's conclusion: a completed run whose conclusion
    is `failure` or `cancelled` and whose jobs ran no step was cancelled for lack of a machine and is
    rerun; a run with a job that ran at least one step, whatever its conclusion, is a failure, and
    its question says which job and step failed, taken from the run (never "a step failed" when no
    step is known to have failed). With no held
    issue to ask, a third cancellation or a failure is logged with the commit and the run and asked
    as a question on Symphony itself ("Rerun the build" or "Wait for a fix"), which stops no
    dispatch and is withdrawn once the build starts again, is published or a newer merge is watched. `app_update.latest_build` reports that newest merge's build (`sha`, `version`, `state`,
    `since`, `reruns`, `url`, `line`; null until one is watched), and with no issue held
    `app_update.build_line` is its line ("The v0.0.1.785 build: queued on GitHub for 12 min", null
    once published). `app_update.latest_release` reports the newest
    published release of the repository the app updates from (`repo`, `tag`, `published_at`,
    `source`: `webhook` or `poll`; null until Symphony knows one), so the app checks for that release,
    by its tag, at once instead of waiting for its own timer. Dependencies merged in another repository, a build from a
    checkout (no sha), and the `skip-update-hold` label on the held issue or on the dependency release
    the issue at once. A lookup that fails holds no new issue, and leaves a reason already set
    until the lookup answers.
  - Every polled issue of the running build's own repository, in any active phase and whatever
    its labels (`skip-update-hold` included), is not dispatched while the build is behind the
    repo's base branch on a file the prompt rendering must agree with (the prompt builder, the
    workflow loader, the instruction assembly): the instructions are read from the base branch, the
    renderer and its variables come from the build. The poll compares the build's commit with the
    base branch on GitHub and puts a `:build` reason on each issue's pause (`waits_on: {commit:
    <the base branch's head>}`, set by the rule "Instructions update hold"): "Holding for the
    v0.0.1.839 build: the instructions on main need it" once that commit's release run is known,
    "Holding for the build of 1a2b3c4: ..." before. Its `blocked` entry has `kind: "app_update"`,
    and the gate gives the same line. The first poll on a build that is not behind clears it, and
    the issue dispatches in that poll. A compare that fails changes nothing. A run whose first
    prompt fails to render while the build is behind ends in that hold, with no retry and no failed
    attempt.
  - A run whose first prompt does not render on a build that is not behind (or when the compare
    fails) MUST end in a hold of its ticket, with no retry, no failed attempt and no count toward the
    dispatch-loop guard: neither the workflow nor the build changes by trying again. The ticket's
    pause gets an `:environment` reason (`waits_on: {condition: "workflow_render:<digest>"}`, set by the
    rule "WORKFLOW.md hold"): "The WORKFLOW.md of web can't be rendered: unknown variable
    `run.phase`". The digest is of the workflow runs read and of the running build. The reason is
    cleared, and the ticket dispatched, when a changed workflow is read from the ref, or in the first
    cycle that finds another workflow or build, as after an update; never on a timer. It asks
    nothing of a person, and holds the ticket's runs only, not what the PR watcher does to its pull
    request. Its situation reads "Invalid WORKFLOW.md". A run on a pull request has no ticket to hold,
    so it fails.
  - Neither hold waits on a fix ticket of a workflow that failed on `main` (Section 7.5.2): the
    build it would wait for cannot publish until its own fix lands. A reason it already holds is
    cleared.
- Parent rule passes:
  - A plan parent is an issue with the `plan` label, or `breakdown`, the label's older name
    (case-insensitive); both are accepted.
  - If the issue is a plan parent, do not dispatch while any
    sub-issue is non-terminal (a sub-issue with an unknown state counts as non-terminal). The parent waits while its sub-issues are worked and moves to `Epic Review` once
    every sub-issue is terminal. The same rule ends a running parent's
    continuation turns and its retries.
- Waiting rule passes:
  - An issue in the `issues.states.waiting_on_sub_issues` state is never dispatched from it: a plan
    parent with at least one sub-issue, every one terminal, moves to `Epic Review`, where the epic
    review runs. Any other issue in that state is never dispatched, and waits for a human unless the
    merge of its pull request put it there (below).
  - A groomed issue (one that holds a `plan.written`) follows its own rule there, whatever its
    labels: it is never dispatched, and it closes once its own pull request merged or it never had
    one and none of its sub-issues is outside `terminal_states` (one in `Backlog` holds it), after
    the Conductor's final check when that junction is on. The final check judges whether the plan
    was delivered, from the issue's own work (its sub-issues, their checks and merges), and closes
    the issue without asking whether it may. An outcome no sub-issue delivered and nothing explains
    is the Conductor's to settle within the plan (a new sub-issue, or the plan written again without
    it, with the reason), never a question to the person. A final check whose answer concludes nothing (not done,
    nothing to add or change, no question) is given back to the Conductor once in the same turn,
    with that reason, and the service acts on the second answer. A final check that ran and did not
    conclude MUST NOT close the issue: the service asks the person and the issue stays in the
    waiting state until they answer. A final check that is not done and whose own move sent the issue on to
    another state has concluded: the service MUST NOT ask the person. It asks when that move was
    refused and the check changed nothing else. The last sub-issue's end owes one Conductor turn: a
    final check that ran is the look at every sub-issue that ended. A groomed issue whose pull request merges
    waits there on every sub-issue it has. The move that closes it updates Symphony's record of the
    issue with Linear, for a groomed issue and any other, under the issue's repo key; an issue read
    with no repo key MUST NOT be moved, and its close is tried again on the next poll.
  - When a pull request of an issue that is not a plan parent merges while the issue has a
    sub-issue that is neither terminal nor in `Backlog`, the service moves the issue to the waiting
    state instead of `Done`, whoever merged it and even when Linear's GitHub integration or a
    landing run already moved it to `Done`, and comments on it. It never promotes a sub-issue on
    merge: a `Backlog` sub-issue waits for a person and does not hold the issue, so with only those
    open the merge closes it as if it had none. The service records
    durably that the merge put the issue there. On each poll, such a recorded issue in the waiting
    state with at least one sub-issue, every one terminal or in `Backlog`, and not running or claimed, is read again
    and, if that still holds, moved to `Done` with a comment listing each sub-issue's state; no run
    starts. An issue a person moved to the waiting state is not recorded, so it is not closed this
    way. A sub-issue added while it waits counts in that check, and a
    canceled one counts as finished.
  - At startup the service checks the configured teams have the waiting state. When it is
    missing, it logs a warning and stops moving parents there until restart; parents then wait in
    `In Progress` as before. When the check itself fails, the state stays on.
- Waiting on a person:
  - A person is asked through the `Needs Decision` hold (Section 7.6), never a state; Symphony
    adds the hold's label itself. A config that still sets the retired `human_actions.label` MUST
    fail to load as an unknown key.
  - The state API reports `waiting_on_you`, the Inbox's items (`GET /api/v1/inbox`) in short:
    oldest first, each with its identifier, repo, title, URL, kind (`action`, `clarify` or
    `blocked`), `decision` (true for a request with options, so a client names it a decision as
    the Inbox does), its one-line ask as `headline` and how long it has waited, and
    `counts.waiting_on_you` is their number. It MUST drop an issue the orchestrator sees running or
    watches, unless a hold pauses it. `inbox_read` is always true: the list
    is built from Symphony's records on each read.

Dispatch order: the stored queue. The open top-level issues form one queue across all repositories,
and each issue's sub-issues are ordered among themselves inside its place. The order is stored on
each issue's record as a fractional sort key (`sort_key`, kept across a restart) and is never
computed at a pass. No position number is stored: the 1, 2, 3 a read shows are counted from the walk.

1. Keys are the reference fractional indexing algorithm's: a 62-character alphabet (`0-9A-Za-z`),
   compared as plain bytes, an integer part whose head counts its length followed by a fraction, and
   a key between two neighbours taken at their midpoint.
2. Nesting means "part of", and only that. An issue with a parent is ordered by its key among the
   issues of the same parent (its scope), and the parent holds the place in the queue. The parent
   link is permanent: a done sub-issue keeps it, so finished work traces back to its epic. A
   sub-issue whose parent holds no place (out of the queue, or unknown) is ordered at the top level
   by its own key. The queue is rebuilt at any moment from the open issues, their parent and their
   key.
3. A new issue joins at the end of its scope: the first time its record is written open, or when its
   parent changes, it takes a key after the last one of its scope. Issues one read shows for the
   first time join oldest `created_at` first, then by `identifier`.
4. An issue keeps its key until it leaves the queue: a terminal state, or a removal. Reopened, it
   joins at the end of its scope again.
5. A move puts an issue at the top or the end of its scope, or between two neighbours next to each
   other in it, by writing that one issue's key. When the new key would pass the length limit, only
   a window of issues around the spot is rewritten, with evenly spaced keys in the same order; the
   window grows only while its keys are still too long, and the rest of the queue keeps its keys.
6. `priority` decides no place. A change of priority moves no issue; `tickets.priorities` stays a
   gate on which issues may start.
7. The dispatch pass walks its candidates by place alone: the top-level issues in key order, each
   parent's sub-issues in their own key order right after it (Section 8.3 says how sub-issues run
   through their parent's slot): a free slot goes to the first one that can start. An issue a gate holds (a
   blocker, `Backlog`, the priority filter, a pause...) keeps its place and is skipped. A candidate
   with no record yet goes last, by `created_at`, then `identifier`.
8. The first start of the release that stored the queue places the issues already there once, in the
   order the pass computed before: the issues already started (past `Todo`, or with a started run in
   their ledger) in front, then the rest; inside each group stage (`Merging`, `Rework`, other active
   states, then `Todo` and `Backlog`), then `priority` ascending (null last), then `created_at`
   oldest first, then `identifier`. A later start keeps every place.
9. The first start of the release that stored sort keys turns the integer places stored before into
   keys once, in the same order: the top-level issues evenly spaced, and each parent's sub-issues
   among their siblings in their previous relative order. A later start changes no key.

Stored dependencies: an issue's record holds the issues it depends on (`depends_on`). They are the
only dependencies Symphony knows: it reads no blocker link of the tracker's, imports none, and a
link a person adds in the tracker affects nothing. Each entry names the other issue (its id, and
its identifier for the lines that show it) and what this one needs of it: `done` (merged: the
other record's phase is `Done`, or its pull request merged and it waits on its own sub-issues, or
it is groomed and its pull request merged) or `released` (done, and the running build includes its merge,
as the app-update hold knows it; merged in another repository, opted out with `skip-update-hold`,
or with a running build that has no sha, it is released at `Done`).

1. Only the engine's add and remove operations write the field; no read of the tracker, and no other
   write of the record, fills, changes or clears it. Adding the same pair again replaces its kind; a
   dependency of an issue on itself, one that closes a cycle, or one of a sub-issue on an issue it is
   under (its parent, or any above it) is refused, with the reason: a parent waits for its sub-issues
   to end, so neither could ever end. The one dependency on a parent there is belongs to a sub-issue
   the Conductor filed to do after its parent, stored as it is created: the parent's own pull request
   merging ends it, so it is refused when the parent's plan is a split, which has none. A write that
   puts an issue under one it depends on removes that dependency. Removing one not stored is fine.
2. A dependency points upward in the queue: added on an issue that sits lower, it moves the
   depending issue to just below it, where their scopes meet (the depending issue's ancestor and
   the other's that share a parent, or are both top-level), in the same transaction. On an issue
   already above, on its own parent or sub-issue, or on an issue out of the queue, no place changes.
   A remove changes no place.
3. A candidate with an unmet dependency is not dispatched: the gate (`depends_on`) is decided on every
   pass from the stored records alone, with no read of the tracker and no pause written, and names
   each issue waited on. An issue with no record, or cancelled, meets no dependency. The first pass
   that finds every dependency met lets the issue start. An issue the gate holds reads, in its
   situation (the Home and dispatch order reads), as `blocked_by_ticket` exactly as one paused on a
   block report's dependency does:
   "Blocked by MT-1", `waits_on: {ticket: "MT-1"}`, naming the first dependency whose issue is not
   `Done`, else the first `released` one, whose cause says it waits for a Symphony update that
   includes it. Its situation says so only while it is true: once every issue it depends on is `Done`
   (and none is a `released` one) it reads what holds it now, a slot say, before any pass goes by it
   again; an issue that ended reads its end, whatever it depended on.
4. Symphony writes its own order as stored dependencies (`done`), never as a tracker blocker link:
   a split's sub-issue that waits `after` siblings depends on each (it is created in `Todo` with
   those dependencies stored in the same transaction as its record); a sub-issue a run files to do
   after its issue depends on that issue; the Director's add and remove of a dependency
   (`POST /api/v1/control/dependency`, with its kind), of a blocker on the ticket page
   (`POST /api/v1/control/blocker`, a `done` dependency, whose
   `GET /api/v1/tickets/:issue_identifier/blockers` lists the stored dependencies) and the agent
   tools' `blocked_by` write and remove them. No code path writes
   or removes a tracker blocker link; a competing PR's landing hold and a fix ticket's hold wait
   through the issue's pause.
5. No operator control breaks a dependency, and each refusal names the issues: a manual start of an
   issue with an unmet dependency ("TP-977 depends on TP-976 and can't start before it is done.",
   or "… released." for a `released` one, judged as the gate judges it, whatever slot it names; the
   ticket reads' Start entry judges it with the same build and the update hold's cache the
   orchestrator publishes in its snapshot, so the read never offers a Start the call refuses), a
   queue move whose order would put an issue above one it depends on, compared where their scopes
   meet ("TP-978 depends on TP-977 and must stay below it.", decided under the queue's lock; nothing
   moves), and a cancel of an issue that open issues (not ended) depend on ("TP-976 can't be
   cancelled: TP-977 and TP-978 depend on it. Remove those dependencies first.") until those
   dependencies are removed. A move refuses only an order it turns upside down: a dependency already
   upside down before it doesn't. The same holds inside an epic that holds a slot: its sub-tickets
   still to come (Home's `open_sub_tickets`) move among themselves and start as an epic's in the
   queue do, with the same refusals, and a Start of one swaps it with the sub-ticket in work
   (Section 8.3).
6. The first start of the release that writes them turns the order Symphony recorded for open
   sub-issues into stored dependencies, once: each plan entry's `after` (on each sibling it names)
   and each sub-issue the Conductor filed from a run to do after its issue (on that issue), read from
   Symphony's events and records, never from the tracker.

An issue in `Merging` gets no precedence and no allowance of its own: it keeps the slot it took at
its first run, and a ticket in `Merging` without one waits for a free slot like any other.

Priority: `priority` means importance; it orders nothing in the queue and only gates through
`tickets.priorities`. Raising it never moves an issue in the queue, nor gets it past `max_total`.
These transitions stay with a person:

| Transition | Who |
| --- | --- |
| `Backlog` -> `Todo` | a person promotes the issue |
| a `Needs Decision` hold | a person records the decision |
| any state -> `Restart` | a person resets the approach |

The Code Review and QA verdicts are required for every issue.

### 8.3 Concurrency Control

Slots:

- `max_concurrent_agents` (`concurrency.max_total`) is the number of slots: 1 slot means one
  ticket is worked at a time, 2 slots two tickets.
- A slot belongs to a ticket, never to one agent turn. A ticket takes a slot when its first run is
  dispatched and holds it until it is done, whatever its phase: coding, review, QA, CI, a build,
  `Merging`. It holds it on a machine step, between its agent turns, between its runs, in retry
  backoff, while it waits for CI or a build with no live run, while it waits on the person (a
  Question, a decision), and while it waits on another ticket (its own
  sub-tickets, a stored dependency of either kind, a block report's dependency, a fix ticket, a
  competing pull request, an app update that carries a dependency's fix).
- A ticket that holds a slot is in progress; that is the only meaning of in progress. The dispatch
  order read and the Home read (Section 13.4) say which ticket holds each slot, how many are free,
  and carry `in_progress` on each ticket, true exactly when it holds a slot. For a slot an epic
  holds, the Home read also lists the epic's done sub-tickets and its open ones, and each queue row
  lists all its stored dependencies with whether each is met.
- The holders are stored on the ticket records (`slot_held_since`), so a restart keeps them. Each
  slot has a number from 1, stored with its holder (`slot_number`), so a restart keeps it: a new
  holder gets the lowest number no holder uses, and a sub-ticket running through its ancestor's slot
  shares its number while no other sub-ticket works on that number: the one that starts after the
  sub-ticket sharing it is done takes it, whichever siblings still work on slots of their own, so a
  parent and two sub-tickets read as two slots. A holder that runs through a slot lent to it (below) has the lender's issue id
  stored with it (`slot_lent_by`), so a restart keeps the loan.
- A person's Start takes a slot: the one it names, else a free one, else the one taken most
  recently. A slot that is held is taken over: the runs working through it stop (the pull request
  stays open), and its holder gives it up and goes to the head of the queue, not paused. A ticket
  that holds a slot, or runs through its ancestor's slot at no cost, starts in it; a sub-ticket whose
  ancestor's slot another sub-ticket works through swaps with it, which becomes the next to come. A
  Start never puts two runs in one slot: when another ticket's run works side by side in the slot the
  ticket would start in (below), it is refused, and the answer names that ticket and its run and says
  that the ticket goes on by itself once the run ends. A started ticket never shares a number with a
  ticket it does not run through: a named slot whose number a sub-ticket on an extra slot holds,
  while another slot is free, gives the lowest number no holder uses.
- A person's Stop frees the ticket's slot in the same call. A stopped sub-ticket goes back to the
  head of its epic, and the epic to the head of the queue. A Start or a Stop that changes a slot or
  the order sends the queue notice (`order`, `slots`) on the stream at once.
- A ticket in a slot that reaches a terminal state, with a live run or between its runs, ends in its
  slot in that same handling, with no poll: a done one is noted done first, so a Home read made
  right after gives it first in `recently_done`; it gives its slot up and a dispatch cycle runs at
  once. A sub-ticket's epic keeps the slot, and the epic's next sub-ticket that can start takes it
  in that cycle (none starts when none can; the epic waits in its slot). An ordinary ticket's slot
  is free and goes down the queue in the stored order. The reads are walked again and published,
  and the stream gets a `slots` notice for the end (`by: done`, `ended` for another terminal state)
  and one for each slot the dispatch then gives (`by: pass` for an epic's next sub-ticket, `by:
  take` for a free slot).
- A ticket's sub-tickets run through its slot, whether or not it has work of its own: a split
  epic's sub-tickets, and a fix ticket filed for a ticket in the middle of its work, which is filed
  as its sub-ticket (the self-heal lane's fix tickets and the Conductor's blocking tickets). A
  sub-ticket runs through the slot of its nearest ancestor in progress. The ancestor and its first
  sub-ticket in progress count as one slot; each further sub-ticket in progress at the same time
  counts as one extra slot, returned when that sub-ticket is done. The ancestor keeps exactly one
  slot between its sub-tickets and through its waits; between two sub-tickets the slot idles.
- A ticket that holds a slot lends it to a ticket it waits on outside its own tree, so that ticket
  runs through the holder's slot as a sub-ticket does: the ticket its pause waits on (a run's block
  report naming another ticket, a fix ticket reused from another affected ticket, a Conductor
  blocker that already existed, a competing pull request) and each of its open stored dependencies
  (one added mid-work). The waited-on ticket borrows only when it has no ancestor in progress, or
  runs through the same ancestor as the holder (a sibling under one epic, since the holder already
  counts as that epic's sub-ticket in progress), and is not in progress on its own slot; the
  holder's own ancestor borrows nothing. It keeps the loan while the holder waits on it. So a holder
  never waits on a ticket no slot is free for: with one slot, the blocker runs on the holder's slot,
  and the two count as one used slot. The loan is written on the borrower's record as it takes the
  slot, and cleared when the holder no longer waits on it or either gives its slot up. A borrower
  stored with no lender keeps the loan when it has the slot number of the holder that waits on it and
  took it later; the lender is then written on its record.
- Two tickets never work one slot side by side. When the slots taken pass the count and two holders,
  neither running through the other, have the same slot number (a loan that ended while the borrower
  still worked, or one lost by an older build's restart), no run is stopped: neither starts a run
  while the other has one, and of the two that run through the same ticket (or through none) the one
  that took the number later gives it up, with the tickets working through it, once none of them has
  a run. It keeps its place in the queue.
- `available_slots = max(max_concurrent_agents - taken, 0)`, where `taken` counts the tickets in
  progress (those that hold a slot and every other run under way: a PR run with no ticket takes a
  slot while it runs) less, for each ticket in progress that a sub-ticket (or a ticket it lends its
  slot to) in progress runs through, that ticket's own slot. The reads' `used` is that count.
- A ticket that holds a slot starts its next run whatever the slots taken (the worker hosts' own
  capacity and the rule above on one slot worked side by side still apply), and so does a sub-ticket whose nearest ancestor in progress has no other sub-ticket in
  progress. Any other ticket starts only when a slot is free, and takes it at dispatch. No agent
  turn and no machine step runs for a ticket that holds no slot; its Grooming turn runs inside its
  first dispatched run, after it took the slot. A QA build is asked for only for a ticket that holds
  a slot.
- The pull request upkeep acts only for a ticket that holds a slot (Section 10, the PR and CI
  watcher): for a ticket without one the watcher reads and records its PR (its checks, its
  conflicts, a merge or a close by a person) and takes no action on it. Whether a ticket holds a
  slot is read from its record (`Slots.held?/1`), the one answer every caller outside the
  orchestrator uses. A step the watcher holds back is recorded as a wait for a slot; when a slot is
  free, such a ticket takes it in its place in the dispatch walk with no run (only the watcher's gate
  may hold it back, none of the gates a fresh pick passes), and the orchestrator asks the watcher to
  read its PR at once, so the ticket catches up with its base then: its branch is updated, its
  conflict fixed, its checks rerun and its QA build asked for, and its run starts once the watcher
  lets it.
- When the pass finds no free slot it still runs while a holder has no run, so that ticket's next run
  starts.
- Lowering the slot count below the holders evicts nobody: no new ticket starts until fewer hold a
  slot.

Giving a slot up:

- Besides the slot worked side by side above, a ticket gives up its slot only when it is done (a
  terminal state), when it leaves the active states (a person moved it to `Backlog`, it was removed, or unassigned from this worker), or when
  a person stops it. A stop that comes with a Question waits on the person and keeps the slot.
  Every wait on another ticket keeps it, and the ticket it waits on runs through it (above). One
  exception: a ticket that has not started (still in `Todo`) and gets a stored dependency on a
  ticket that is not done and not in progress gives back the slot it was given, in the cycle the
  dependency's write asks for, so the dependency starts through that slot. It keeps its place in
  the queue and starts in its order once the dependency is done.
- A ticket with no live run is judged on every cycle against the cycle's candidates and its closed
  dispatch gate; one with a live run gives it up when the run is ended for a terminal or inactive
  state. The cycle that frees a slot asks for another at once, so the next ticket takes it without
  waiting for a poll.

Which ticket a free slot goes to:

- In the stored queue order alone (Section 8.2), to the first ticket that can start: for the
  parent at the top that holds a slot, its next sub-ticket whose dependencies are met, so
  sub-tickets with no dependency between them run at the same time; when it has none ready, the next
  ticket down. A sub-ticket never jumps ahead of a ticket placed above its parent.
- The first ticket of the queue (the first candidate in progress, free to start, or held only by a
  wait on a stored dependency or on its sub-tickets), when it holds no slot and waits on a stored
  dependency or its sub-tickets, takes the free slot with no run and waits there; its run starts
  once the wait is over. With one slot nothing below it starts meanwhile. A ticket that has not
  started waits there on a dependency only when the dependency runs on a slot of its own or is done
  and waits for its release; one whose dependency needs a slot is not the first of the queue, so the
  dependency (its own or a sibling under the same epic) goes first through that slot. With nothing
  running and a ticket that can start in the queue, the free slot goes to it. Any other ticket that
  cannot start takes no slot.
  A ticket held only until its hosts have room (every host full, low on memory, updating, or its
  runner still building) keeps its turn: a ticket below it that waits on a dependency takes no slot.
  A ticket whose next step is its plan (Grooming, the plan's trace, or a split carried out) is not held for that room:
  the Conductor plans on Symphony's own machine, in the slot the ticket takes, and only its run waits for a host.
- Nothing a ticket waited before gives it precedence. A retry that comes due (or is sent on when a
  pause lifts) on a ticket that holds no slot starts at once only when no candidate of the last
  cycle is ahead of it in the queue; otherwise it waits for a slot with its attempt and asks for a
  cycle at once, whose pass gives the slot in queue order. A wait for a slot kept through a pause
  keeps its attempt and its `since`, not a place: the pass walks it in its queue place. A ticket that
  holds a slot, or runs through its ancestor's, starts its next run as before.
- A candidate the pass walks past while a ticket lower in the queue takes a free slot is listed
  under `dispatch_skipped` with its gate's reason, and has the same reason on its own record: a
  `passed_over` signal naming the ticket that took the slot, written once per reason.
- A ticket's situation says "next and a slot is free" only when the dispatch order would start it;
  one the order leaves waiting says its place in line and the ticket just ahead of it, and a slot
  held with no run is not free. One the last walk did not have, with a slot free, says it has no
  place in line yet.
- The dispatch order read numbers the tickets in line in the order the slots go to them. While every
  slot in use stays with a ticket that something in line works through, the holder's own next run and
  its sub-tickets, the deepest under it first, come before a ticket that needs a slot of its own, one
  at the top of the queue included; otherwise the line is in queue order. A sub-ticket held only on
  `done` dependencies that go before it in the same slot is in line, since the slot passes to it as
  they end.

Nothing else limits the slots: landing has no allowance of its own, no phase has a limit of its
own, and no slot is reserved for epics. `/api/v1/state` keeps `finishing`, `epic_lanes` and
`concurrency.finishing_max` with empty values for the clients that read them.

### 8.4 Retry and Backoff

Retry entry creation:

- Cancel any existing retry timer for the same issue.
- Store `attempt`, `identifier`, `error`, `due_at_ms`, and new timer handle.

Backoff formula:

- Normal continuation retries after a clean worker exit use a short fixed delay of `1000` ms.
- Failure-driven retries use `delay = min(10000 * 2^(attempt - 1), execution.limits.retry_backoff_max_ms)`.
  A setup block (a `verification_failed` before the agent's first turn) is not a failure-driven
  retry while the Conductor's `after_run_failed` junction is off: it goes to the self-heal lane (§ Self-heal). An unreachable worker host and a failed
  workspace hook still retry, since a retry may pick another host or find the hook's cause gone.
- Power is capped by the configured max retry backoff (default `300000` / 5m).

Retry handling behavior:

1. Fetch active candidate issues (not all issues).
2. Find the specific issue by `issue_id`.
3. If not found, release claim.
4. If found but no longer assigned to this worker (`assigned_to_worker=false`), drop the retry and
   release the claim, with a log line saying why. A continuation retry is dropped the same way, and
   the sticky revalidation right before dispatch refuses it too. The issue is eligible again on the
   next poll once it is reassigned.
5. If found and still candidate-eligible:
   - Dispatch if slots are available.
   - Otherwise release the claim and record the issue as waiting for a slot, keeping its
     `attempt`. Waiting for a slot is not a failure: no backoff applies. The poll dispatches the
     issue in the Section 8.2 order as soon as a slot is free, and a run ending triggers an
     immediate poll tick while anything waits. A retry deferred because a dispatch readiness task
     is already in flight waits the same way.
6. If found but no longer active, release claim.

Note:

- Terminal-state workspace cleanup is handled by startup cleanup and active-run reconciliation
  (including terminal transitions for currently running issues).
- The orchestrator does not wait for a workspace removal (the `before_remove` hook, then
  `git worktree remove` and the branch delete, which can take minutes): it hands the removal to a
  cleanup worker that runs it outside the orchestrator and logs its failures, and releases the
  issue's claim at once. A run of the same issue waits for a removal still in flight before it
  creates or reuses the workspace.
- Retry handling mainly operates on active candidates and releases claims when the issue is absent,
  rather than performing terminal cleanup itself.

#### 8.4.1 Provider Usage-Limit Holds

When `execution.usage_limit.auto_pause` is on and a run ends because the provider's usage limit is
reached (for Claude, a used-up five-hour or weekly window; for Codex, an error with
`codexErrorInfo: usageLimitExceeded`, timed from the rate-limit window at 100% or more):

- Create or refresh a hold keyed by `{provider, scope}`. Scope is the whole plan, or a model family
  for a model-specific window (`seven_day_opus` holds only runs whose model is Opus). A hold
  records `reason`, `window`, `since`, `resets_at`, `resume_at`, `source` and `phase`, and is
  persisted on its own record and restored on startup. It is also an `environment` reason on
  Symphony's own pause (Section 4.1.11), set with the hold and cleared when it ends;
  the hold's record keeps its headroom and canary details.
- `resume_at` is `resets_at + usage_limit.resume_margin_seconds`. With no reset time, use the last
  reset time the provider reported for that window, else `now + usage_limit.unknown_reset_retry_seconds`.
- Record the run as `usage_limited`, emit no `run_failed` event, keep the workspace, and hold the
  retry with the same attempt and no backoff. Its delay is the larger of the time left on the hold
  and any Linear rate-limit pause.
- Runs of the same provider already in flight are left alone; each one is handled the same way if
  it hits the limit.
- A limit for a provider other than the run's own records or refreshes the hold for that provider,
  so its runs pause, but does not hold the run itself: an OpenRouter run on the `claude` harness
  can see the Claude subscription's window, and it retries with the normal backoff instead of
  waiting for the Claude reset. That run is recorded as `failure` and emits the usual `run_failed`.
  Only the `claude` harness's `rate_limit_event` is the Claude subscription's own signal: a limit read
  from a run's result text belongs to the provider the run was on, since the harness talks to that
  provider's endpoint. A fallback such as OpenCode Go answers `OpenCode Go usage limit reached
  (weekly, resets in 15h 11m)`: its window (`weekly` is `seven_day`) and its reset (now plus the time
  left) are read from that text, and its hold is named for it (`OpenCode Go weekly limit`), never
  Claude's, and never timed from Claude's remembered windows.
- A run held by its own provider's limit whose list (the run kind's own choice and its fallbacks)
  still has a provider no hold and no pause keeps off is not held until the reset: it waits for a
  slot with its attempt and no backoff, and its next run starts on that provider. When every provider
  of the list is held, the held retry and the dispatch skip read one line naming each held provider
  and the earliest `resume_at` among them (`Claude and OpenCode Go are at their usage limits; the
  earliest reset is 13:02 UTC-3`).
- A Conductor turn that ends on a usage limit records the hold for its provider the same way
  (`Orchestrator.usage_limit_seen/2`), so the next Conductor turn takes a fallback of
  `runs.conductor` or waits for the reset.
- A QA run (the `QA` state's, or an epic review's) whose agent hits the limit creates or refreshes
  the hold the same way. It records no verdict, writes no QA report and leaves the issue's state
  alone; it is held and retried as its run.
- While a hold covers a candidate's resolved run (its `provider`, and its `model` for a model
  scope, Section 5.4.8c), a new run starts on the first of the entry's `fallbacks` whose provider
  no hold covers. With no such fallback, every dispatch path skips the candidate: the poll,
  retries and operator PR runs. A continuation of a run in progress is judged on the run kind's
  own choice only. Other providers keep dispatching. Epic lanes stay reserved.
- At `resume_at` the hold moves to `phase: canary` and exactly one held retry, the first in the
  queue order, is released as the canary; an immediate poll tick runs. The hold keeps covering
  every other run of that provider, so slots freed by held runs are not filled with other work on
  it. With nothing held, the hold is cleared and no canary runs. The held issues are read from the
  tracker to order them; until that read answers the hold stays as it was, and a held retry that
  comes due meanwhile stays held. A read that fails orders them by issue id.
- When the canary's first `rate_limit_event` is `allowed` or `allowed_warning`, or the canary ends
  any way other than this limit (success, another failure, which follows the normal failure path),
  the hold is cleared and the other held retries return to normal candidate selection with their
  attempt, as a retry waiting for a slot does.
- When the canary ends on the same usage limit, the hold goes back to `phase: paused` with the new
  `resume_at` (as above) and the canary's retry is held with its attempt. It is the same episode:
  `since` is kept and no second pause is reported.
- A canary that leaves the active states before it runs is replaced by the next held retry. A
  canary hold restored on startup starts over from `phase: paused`.
- Resuming clears only the hold's own `environment` reason on Symphony's pause, never the Director's
  or an update's reason; the daily budget, workspace quota and Linear rate-limit gates still apply.
- Emit one `usage_limit_paused` notification when a hold is created (not when a held run refreshes
  it or a canary re-pauses it) and one `usage_limit_resumed` when it clears, which for a canary is
  when the canary clears the hold, not when it starts. A hold restored on startup emits nothing.
- Show each hold in the status surfaces (Section 13), for example
  `Paused: Claude 5-hour limit, resumes ~14:05` in local time.

#### 8.4.2 Usage-Limit Headroom Holds (a Provider at Its Reserve)

When `execution.providers.anthropic.reserve` is set and a running Claude agent reports a
`rate_limit_event` still allowed (`allowed` or `allowed_warning`) whose `utilization` is at or above
it, for a window whose `resetsAt` is still ahead, Symphony leaves the rest of the limit to the
operator's own sessions: the provider is at its reserve.

- Create a hold as in Section 8.4.1, keyed by `{provider, scope}` for that window, with
  `reason: "claude_usage_headroom"`, `phase: headroom`, the `reserve` it was set at, the reported
  `utilization`, and
  `resume_at = resetsAt + usage_limit.resume_margin_seconds`. A later warning for a window that
  resets later moves `resume_at` out; a higher warning for the same window raises the held
  `utilization`; an earlier window changes nothing. A `paused` or `canary` hold
  already in place is left as it is, and a usage-limited run turns a headroom hold into a pause
  (reported as a new pause).
- The hold skips new dispatches on every path, as a pause does, and holds a retry that comes due
  with its attempt. It does not hold runs in flight, their continuation turns, the continuation
  run scheduled when a run ends with the issue still active, or landing runs (`kind: landing`).
  `dispatch_state.active?` stays true while landing runs can still dispatch.
- The provider is unavailable for new runs the way a paused one is: a new run resolves to the first
  fallback of its run kind whose provider is neither paused nor held. A ticket whose run has no
  such fallback is skipped with `rule: usage_limit`, naming the `provider` and its `reserve`, and its
  situation is `waiting_for_provider`, "Waiting: Anthropic is at its 90% reserve", never another
  situation's words.
- At `resume_at` the hold clears without a canary, and held retries return to normal candidate
  selection. It is persisted and restored on startup as a headroom hold.
- A config reload that changes a provider's `reserve` (raised, lowered or removed) decides that
  provider's holds again in the handling of the reload itself, with the usage last read; no timer,
  schedule or poll is involved. A headroom hold whose window is now under the reserve (or with no
  reserve left) clears and its held retries dispatch at once; one still at or above it stays and
  takes the new `reserve`, so its reason names the reserve in force. A paused hold from the
  provider's refusal is checked at once as Try Now does; a canary already out is left to decide. A
  reserve lowered below a window last read places the hold.
- A person may lift a headroom hold (`POST /api/v1/control/resume` with its condition): it clears
  at once without a canary and its held retries dispatch. The lift is persisted with the window's
  `resets_at`, and no headroom hold is placed again on that key until the window resets, the
  provider's reserve changes, or the provider refuses a run.
- Log `Usage limit headroom hold provider=… utilization=… reserve=…` when the hold is created,
  moved out or raised. Emit one `usage_limit_headroom` notification when it is created and one
  `usage_limit_resumed` when it clears.

Symphony also reads each provider's usage from the provider itself (TP-1642, TP-1735), never on a
timer:
- Anthropic: the Claude Code CLI's `get_usage` control request (no model turn, no tokens), whose
  `five_hour`, `seven_day`, `seven_day_opus` and `seven_day_sonnet` windows give `utilization` as a
  percentage; each per-model weekly limit in its `rate_limits.limits` (`kind: weekly_scoped` with a
  `scope.model`) is the window `seven_day_<family>` of that model's family, keeping the higher
  utilization when a named window of the family is there too. A `seven_day_<family>` window holds
  only that family's runs. In QA mode the read is answered locally, with no Claude process.
- OpenCode Go: its usage API, `GET https://opencode.ai/inference/go/v1/usage` with the provider's
  key, whose `rolling`, `weekly` and `monthly` meters (`status` `ok` or `rate-limited`, `percent`,
  `resetsAt`) become the windows `five_hour`, `seven_day` and `monthly` (`utilization = percent /
  100`). It only reads.
- A read is made at startup, when a run on the provider ends, and before a run starts on a provider
  that has a reserve. Building the state MUST NOT start one: it shows the latest reading, so usage
  from outside Symphony shows at the next read. Asks that arrive while a read of the same provider
  is in flight share it. The read runs apart from the orchestrator, which never waits on
  it: a run about to start waits in its place (keeping the slot it would take) until the read
  answers, then starts or is held by the hold the read placed. A read that fails, or does not answer
  within a minute, holds nothing by itself.
- With `execution.providers.<provider>.reserve` set, a window read at or above it creates the
  headroom hold above under that provider, counting a used-up window too. A run's own
  `rate_limit_event` still counts as a reading at its time. When a read fails, the latest reading
  from either path is shown; a provider read and reported by no run shows no window.
- Show it in the status surfaces as `Holding new runs: Anthropic at its 90% reserve, resets ~14:05`,
  and as a blocker line `Anthropic at its 90% reserve: holding new runs`.
- The Claude CLI only reports utilization once it passes its own warning threshold (seen at
  `0.75`), so a lower reserve behaves as if set at that point.

#### 8.4.3 Unreachable Model API Holds

When the Claude CLI cannot reach the model API at all (a DNS failure, a refused or dropped
connection), it still ends the turn with a `result` event: its text starts `API Error:` and names
the failure (`Can't reach the API server … (ENOTFOUND)`, `Connection error`, `ECONNREFUSED`, …),
and it is marked `is_error` or used nothing. The Codex app-server reports the same outage, once it
stops retrying (`willRetry` not `true`), on an `error` or `codex/event/error` notification or a
failed `turn/completed` or `turn/failed`: its `codexErrorInfo` is `httpConnectionFailed` or
`responseStreamConnectionFailed`, or its message names the transport error (`error sending
request`, a DNS lookup, a refused or reset connection, a connect timeout), and it carries no HTTP
status; the hold is on the `openai` provider. An error the API returned (a 400, a 429, a 5xx) is
not an outage and keeps its normal path.

- The turn fails with `{:model_api_unreachable, info}` (`source: api_unreachable`, `error` the code
  it named); it is never a completed turn, so it never counts toward the idle-turn park limit.
- The run and a QA run both hold the provider as in Section 8.4.1, whatever
  `usage_limit.auto_pause` says, with `reason: "model_api_unreachable"`. A Code Review reviewer turn
  (review, self-check or re-quote) that cannot reach the API is unavailable, never inconclusive: it
  records no verdict. QA records no verdict and runs again once the hold clears.
- The first probe (the canary) goes out 60 seconds after the outage is found. Each canary that
  still cannot reach the API doubles the wait, up to `usage_limit.unknown_reset_retry_seconds`,
  keeping `since`. A run that finds the outage while a hold is already `paused` leaves it as it is,
  so a usage-limit pause is not shortened.
- A hold with no run held on it (only QA, gate or PR runs found the outage) has no canary: at
  `resume_at` it is released so the next run probes the API, and remembered for
  `usage_limit.unknown_reset_retry_seconds` (at least 10 minutes). A run that finds the outage
  again within that time continues it as a failed canary would: same `since`, doubled wait, no new
  `usage_limit_paused` event. The outage ends, with one `usage_limit_resumed` event, when no run
  has found it again for that time, or as soon as the API answers with a usage limit.
- Log `Model API unreachable (ENOTFOUND); holding dispatch provider=… probe_at=…` once per outage
  and `Model API still unreachable (…) … next_probe_at=…` per failed probe. Show the hold in the
  status surfaces as `Paused: Claude API unreachable (ENOTFOUND), retries ~14:05`, and in
  `/api/v1/state` `usage_limits` with its `reason` and `error`.
- An agent that could not sign in to the model API (the Claude CLI's error result naming a refused
  authentication: `Failed to authenticate`, a 401 or 403, an invalid key or an expired token, with
  nothing used) is the same outage for a second cause: `reason: "model_api_sign_in_failed"`, its
  `error` the provider's message. It is never read as the agent's answer: no QA verdict follow-up,
  no counted attempt. The ticket's situation reads `Waiting: the agent can't sign in to Claude`
  with the message and since when, and Home lists the hold once. Once the hold has lasted
  `usage_limit.sign_in_ask_after_seconds`, Symphony asks once on Symphony itself (one Inbox row,
  no ticket), recommending "I signed in again", which checks the hold at once as Try Now does; the
  question is withdrawn when the hold lifts.

### 8.5 Active Run Reconciliation

Reconciliation runs every poll tick and has two reconciliation parts plus an independent watchdog
tick.

Part A: First-turn stall detection

- For each running issue that has not emitted any coding-agent event, compute `elapsed_ms` since
  the latest of `started_at`, the end of its last workspace hook (`after_create`, `before_run`), and
  the end of the run's latest wait on Linear.
- While a workspace hook runs, compute `elapsed_ms` since the hook's deadline instead. The hook is
  bounded by its own timeout (Section 9.4), which can be longer than `stall_timeout_ms`.
- If `elapsed_ms > execution.timeouts.stall_ms` and the run is observed (see below), terminate the
  worker and queue a retry. An unobserved run past the bound is logged, not terminated.
- If `stall_timeout_ms <= 0`, skip stall detection entirely.

Observed and unobserved runs (Parts A and C):

- Every run kind (implementation, Code Review, QA, epic review) forwards each event its agent
  streams to the orchestrator through the same path, so its running entry records the session id
  and the time of its latest event.
- A run is observed once the orchestrator has its session id, a transcript event or a
  `tool_progress` heartbeat. Only an observed run's silence is proven, so only an observed run is
  terminated by stall detection or the watchdog.
- A run with no session id and no event is unobserved: when it passes either bound, the
  orchestrator logs `watchdog.unobserved_run` with its run kind and age once per run and keeps it.
  It ends through the exit path (the agent's own turn and read timeouts, a hook's timeout, or its
  process exiting).

Part B: Tracker state refresh

- Fetch current issue states for all running issue IDs.
- For each running issue:
  - If tracker state is terminal: terminate worker and clean workspace.
    - Exception: when the worker was last seen in `Merging` (landing its own PR), an
      integration such as "PR merged -> Done" can make the issue terminal before the agent
      ends its last turn. Implementations SHOULD let that worker keep running for
      a bounded grace period (5 minutes in this implementation) and only then terminate and
      clean up. A worker that exits on its own during the grace follows the normal exit path,
      whose continuation check sees the terminal state and cleans the workspace.
  - If tracker state is still active: update the in-memory issue snapshot.
  - If tracker state is neither active nor terminal: terminate worker without workspace cleanup.
- If state refresh fails, keep workers running and try again on the next tick.

Part C: No-progress watchdog

- Independently of the poll tick, a watchdog tick runs every `watchdog.tick_interval_ms`.
- If `watchdog.enabled == false`, the tick performs no session termination.
- For each running issue, compute `elapsed_ms` since `last_event_at`, where a workspace hook's start
  and end count as events, and so does each Claude Code `tool_progress` heartbeat its agent sends
  while a tool runs (kept out of the transcript), or since the end of the run's latest wait on
  Linear when that is later.
  While a workspace hook runs, compute it since the hook's deadline, as in Part A. While the run's
  agent waits on a call of one of Symphony's own MCP tools, compute it since the latest deadline of
  its pending calls when that is later; a call without a deadline (a QA tool) does not hold it.
- If `elapsed_ms >= watchdog.no_progress_threshold_ms` and the run is observed, terminate the agent session, run
  `after_run`, record the run as `timeout`, emit `run_stuck`, and queue a retry through the normal
  retry helper/backoff path. The log line names the run's oldest pending tool call and its age,
  when there is one.

Part D: Stray processes

- On the same tick, unless `watchdog.stray_process_cpu_minutes` is `null`, read the host's process
  table. Flag each process whose working folder or command line is under `workspace.root`,
  `/tmp/claude-<uid>/` or a Symphony temp folder, whose CPU time exceeds the threshold, and that
  is outside the workspace, temp folder, QA worktree, QA temp folder and Claude Code task folder of
  every running agent or QA pass. Never flag the service itself or a process it still runs.
- Show the flagged processes (pid, command, working folder, CPU time) on the dashboard and log
  each one when it is first flagged and again when it is gone. Never signal them.
- If the process table or the running workspaces can't be read, keep the previous warnings.

### 8.6 Startup Terminal Workspace Cleanup

When the service starts:

1. Query tracker for issues in terminal states.
2. For each returned issue identifier, remove the corresponding workspace directory.
3. Query tracked active/terminal issues plus durable run/retry records and scan `workspaces.root`
   for local orphan directories.
4. For each orphan directory whose ticket has ended or no longer exists, log the selected action
   and then log, delete, or move it to `workspaces.cleanup.trash_dir` according to
   `workspaces.cleanup.orphan_action`. An open ticket's directory (one in Backlog, say) is no orphan
   and stays, and so does one whose ticket could not be read.
5. Run age-based GC for local workspaces older than `workspaces.cleanup.max_age_days` whose ticket
   has ended or no longer exists.
6. If any tracker, run-store, or filesystem read required for startup cleanup fails, log a warning
   and continue startup without deleting workspaces whose ownership could not be determined.

This prevents stale terminal workspaces from accumulating after restarts.

## 9. Workspace Management and Safety

### 9.1 Workspace Layout

Workspace root:

- `workspaces.root` (normalized absolute path)

Per-issue workspace path:

- `<workspaces.root>/<repo_key>/<sanitized_issue_identifier>`, the identifier being the ticket's own
  (Symphony's for a ticket filed under an issued identity, never its Linear key), as is the branch
  `auto/<issue_identifier>`

Workspace persistence:

- Workspaces are reused across runs for the same issue.
- Removing a workspace is an allow list, not a deny list. A workspace is removed only for one of
  these reasons, and in every other case it stays as it is, uncommitted changes included:
  1. The ticket ended: it reached a terminal state (reconciliation of a running issue, a retry that
     finds the issue terminal, startup terminal cleanup, a Director Cancel whether a run was working
     or not, or the PR review poller after a merged or closed PR whose ticket ended; a merged PR's
     record waits for a later poll that reads its ticket ended, and a PR closed while its ticket is
     open drops the record and keeps the workspace). This is the one reason whose `before_remove` hook gets
     `SYMPHONY_REMOVE_REASON=terminal`, the reason a hook that closes the ticket's pull request acts on.
  2. A person asked for it: Start over (`restart`) removes it so the ticket starts again from its
     base branch.
  3. The age collector: the age-based GC removes a workspace older than
     `workspaces.cleanup.max_age_days`, and the startup sweep acts on an orphan directory as
     `workspaces.cleanup.orphan_action` says, only when the workspace's ticket has ended or no
     longer exists. An open ticket keeps its workspace however old it is; so does a ticket whose
     state could not be read, an issue with a running agent or a retry due.
- A person's Stop of a run, a run displaced by a Start, a run that succeeds, fails, times out, is
  refused or is interrupted by an app update, a stop because the issue moved, and a move between
  the active and watched states never remove the workspace: the issue's next run continues in it,
  brought to the right head as Section 4.1.11 says without throwing away uncommitted work Symphony
  did not make. One place decides every removal (`SymphonyElixir.WorkspaceRemoval`) and refuses a
  reason outside the list, removing nothing and recording nothing.
- With effective workspace strategy `worktree`, cleanup removes the registered worktree with
  `git worktree remove --force` and deletes Symphony's `auto/<issue.identifier>` branch.
  Forced worktree removal also deletes the working directory on disk, including any
  uncommitted changes inside that worktree.
  A directory at the workspace path that git no longer lists as a worktree (what a removal leaves
  when something kept writing in it) is deleted with the branch; when git cannot list the
  worktrees at all, the directory is kept and the removal reports it.
- A removal never runs while an agent process group tracked in the workspace is alive: it first
  waits for the stopped run's agent to exit, and skips the removal (logged) when it outlives the
  wait. A Restart of a ticket with a live run ends that run first, as the operator's Stop does
  (no pull request is closed by the stop), waits for its agent to exit and for any removal already
  queued, then performs the reset.

### 9.2 Workspace Creation and Reuse

Input: `issue.identifier`

Algorithm summary:

1. Sanitize identifier to `workspace_key`.
2. Compute workspace path under workspace root.
3. Resolve the issue's repo route and effective `repositories[].workspace` settings.
4. If the effective workspace strategy is `clone`, ensure the workspace path exists as a directory.
5. If the effective workspace strategy is `worktree`:
   - Validate that repo route's primary clone is configured for the current host.
   - Fetch `origin` in that primary clone when `fetch_before_dispatch == true`.
   - Ensure the workspace is a registered git worktree for branch `auto/<issue.identifier>`,
     creating it with `git worktree add` when absent.
   - When the issue's attached PR is open, same-repo, and its head branch is the issue's own
     branch under an earlier team key (`auto/TON-218` for `TP-218`, after a Linear team-key
     rename), use that PR head branch instead and sync the worktree to `origin/<head>`, so the
     existing PR stays reachable from the workspace's current branch. A PR on any other head
     (Linear also links a sub-ticket's PR to a parent its body names) is ignored and logged.
   - If that branch is still checked out in a sibling workspace under the same repo workspace
     directory (the issue's pre-rename workspace) that no other running or retrying issue owns,
     whose issue is terminal, unknown to the tracker, or this same issue, and that has no
     uncommitted or unpushed work, detach the sibling's HEAD to release the branch; otherwise
     refuse with a branch-collision error. An open issue whose agent is not running (held by the
     usage limit, waiting, in review) keeps its branch.
6. Mark `created_now=true` only if the directory or worktree was created during this call; otherwise
   `created_now=false`.
7. If `created_now=true`, run `hooks.after_create` if configured. Also run it for a reused
   workspace whose `after_create` has not yet succeeded (it failed or timed out), so the agent does
   not start in a half-prepared workspace. This applies to SSH worker workspaces too.
   Hooks run outside the agent sandbox, so a `worktree` workspace, local or on an SSH worker, runs
   `after_create` detached at the base commit and is checked out on its branch again afterwards. The worktree's ignored files are removed before the hook; one with uncommitted
   changes, or no base commit, skips the hook with a warning and keeps its pending marker.

Notes:

- `before_run`, `after_run`, and `before_remove` use the same top-level `hooks` configuration
  as `after_create`.
- The `clone` strategy does not assume any specific repository/VCS workflow.
- The `worktree` strategy owns branches named `auto/<issue.identifier>` and removes those branches
  during workspace cleanup.
- Workspace preparation beyond directory creation (for example dependency bootstrap, checkout/sync,
  code generation) is implementation-defined and is typically handled via hooks.

### 9.3 OPTIONAL Workspace Population (Implementation-Defined)

The spec does not require any built-in VCS or repository bootstrap behavior.

Implementations MAY populate or synchronize the workspace using implementation-defined logic and/or
hooks (for example `after_create` and/or `before_run`).

Failure handling:

- Workspace population/synchronization failures return an error for the current attempt.
- If failure happens while creating a brand-new workspace, implementations MAY remove the partially
  prepared directory.
- Reused workspaces SHOULD NOT be destructively reset on population failure unless that policy is
  explicitly chosen and documented.
- A workspace whose `after_create` failed or timed out is kept, and recorded as not set up: a
  pending marker, `.<workspace_key>.after_create_pending`, sits beside it in the repo's workspace
  directory. It is written before `after_create` starts and removed once the hook succeeds. It lives
  outside the workspace so a hook that clones into the empty workspace still can. The next run that
  reuses a workspace with a marker runs `after_create` again before `before_run`.
- Removing or trashing a workspace removes its marker too. The workspace sweep lists directories
  only, so it never takes a marker for a workspace.
- On an SSH worker the prepare step writes the marker, empty, in the same command that creates the
  workspace, so a hook that never starts (its connection fails, or the run stops first) is still
  run on the next run. The hook then keeps the marker itself and writes its shell's process id into
  it. When
  the marker names a process still alive (a hook an earlier run timed out on, still running on the
  worker), workspace preparation fails (`workspace_after_create_still_running`) without touching
  the workspace, and a later retry finds the hook finished. A marker naming a process that is gone
  means the hook died before it succeeded, and the next run runs it again.

### 9.4 Workspace Hooks

Supported hooks:

- `hooks.after_create`
- `hooks.before_run`
- `hooks.after_run`
- `hooks.before_remove`

Execution contract:

- Execute in a local shell context appropriate to the host OS, with the workspace directory as
  `cwd`.
- On POSIX systems, `sh -lc <script>` (or a stricter equivalent such as `bash -lc <script>`) is a
  conforming default.
- When verification is enabled for the run, `hooks.before_run` and `hooks.after_run` receive
  `SYMPHONY_VERIFICATION_PORT` in their environment. If a project starts its dev server from a hook
  instead of `verification.dev_server.start_cmd`, it is responsible for backgrounding and cleanup.
- Hook timeout uses `hooks.timeout_ms`; default: `60000 ms`. `after_create` uses
  `hooks.after_create_timeout_ms`, or the larger of `hooks.timeout_ms` and `600000 ms` when unset.
- On a timeout of a local hook, stop the hook's process and what it started, at once, so the hook
  cannot start its next command. For a hook on an SSH worker, close the SSH session; the hook may
  keep running on the worker.
- Log hook start, failures, and timeouts. A timeout log includes the hook's last output lines, so a
  hang can be told apart from a slow hook.
- The worker reports each `after_create` and `before_run` run to the orchestrator as it starts, with
  the deadline its timeout sets, and as it ends, so stall detection and the watchdog (Section 8.5)
  wait for the hook's own timeout.
- When the run that started a local hook is stopped, stop the hook and what it started, as on a
  timeout.

Failure semantics:

- `after_create` failure is fatal to workspace creation. A local hook's timeout is retried once in
  the workspace as the first try left it, within the same run attempt; a second timeout is fatal to
  workspace creation. An SSH worker hook's timeout is fatal at once, since the first try may still
  be running on the worker. A failed `after_create`, local or on an SSH worker, leaves the
  workspace in place, and the next run that reuses it runs `after_create` again before the agent
  starts (Section 9.3). On an SSH worker, preparing the workspace fails while a timed-out hook is
  still running there.
- `before_run` failure or timeout is fatal to the current run attempt.
- `after_run` failure or timeout is logged and ignored.
- `before_remove` failure or timeout is logged and ignored.

### 9.5 Safety Invariants

This is the most important portability constraint.

Invariant 1: Run the coding agent only in the per-issue workspace path.

- Before launching the coding-agent subprocess, validate:
  - `cwd == workspace_path`

Invariant 2: Workspace path MUST stay inside workspace root.

- Normalize both paths to absolute.
- Require `workspace_path` to have `workspace_root` as a prefix directory.
- Reject any path outside the workspace root.

Invariant 3: Workspace key is sanitized.

- Only `[A-Za-z0-9._-]` allowed in workspace directory names.
- Replace all other characters with `_`.

### 9.6 Agent Sandbox and Sensitive Path Safety

Implementations that render filesystem policy for coding agents SHOULD use one shared policy source
for all supported adapters so hardening does not drift by runtime.

Current Elixir sandbox behavior:

- Shared read denies cover mounted volumes and common credential/config stores, including
  `/Volumes`, `~/.ssh`, `~/.config/gh`, `~/.claude/.credentials.json`, `~/.claude/projects`,
  `~/.claude/file-history`, `/etc/sudoers`, `/private/etc/sudoers`, `/var/root`, `~/.aws`,
  `~/.gnupg`, `~/Library/Application Support`, `~/Library/Keychains`,
  `~/Library/Preferences`, `~/.docker`, `~/.netrc`, `~/.git-credentials`, `~/.npmrc`,
  `~/.cargo/credentials`, `~/.config/op`, `~/.config/gcloud`, `~/.azure`, `~/.kube`, shell
  startup files, and shell or REPL history files. They also cover the cloud-synced folders
  `~/Library/CloudStorage` (Google Drive, Dropbox, OneDrive) and `~/Library/Mobile Documents`
  (iCloud Drive), which Claude's file tools are denied with `Read(<path>)` rules as well, so an
  agent never makes macOS ask the operator to let Symphony access them.
- Every file and folder of Symphony's own state that holds a credential is read-denied, from one list
  (`SymphonyElixir.StateSecrets`): `control_token`, `erlang_cookie`, `secret_key_base`,
  `github_webhook_secret`, `operator-ssh`, `hosts-tls`, `infrastructure` and `machine-agent/state` under
  the state root in use, the default one and the packaged release's (an engine on one must not open
  another's), and the macOS app's `secrets.json`. Each is denied by its configured and its
  real path, in the Claude, SRT and Codex settings and in the sandbox of dev servers, tests and OpenCode
  turns. Claude's file tools are
  denied them with `Read(<path>)` and `Edit(<path>)` rules as well. Operator `allow_read_paths`
  entries cannot re-allow them: one that is or is in such a path is ignored, and SRT also ignores one
  that holds such a path. Each is logged once, with why.
- Shared write denies protect workflow and runtime guardrail files such as `WORKFLOW.md`,
  `symphony.yml`, `symphony.local.yml`, `.claude/settings.json`, `.git`, `mise.toml`,
  `.tool-versions`, `.github` (CI workflows, actions, `CODEOWNERS`, dependabot),
  `config/settings_ui_exempt.yml`, shell startup files, `~/.gitconfig`, and macOS launch agent
  roots. A person's grant MAY name one path inside `.github` (`.github/workflows/backend-ci.yml`),
  which unlocks that path alone: the rest of `.github` stays protected in the run's sandbox, the
  push tools and the merge gate.
- The instruction files a `WORKFLOW.md` playbook line pulls in (`.symphony/instructions/` by
  default, Section 5.5) are not write-protected: they are read only from the workflow's source,
  so an agent's edit reaches a run only through a merged pull request. Their placement and the
  playbook partials (`playbook` in the front matter) stay in the protected `WORKFLOW.md`, with the
  hooks and the push check.
- Rendered Claude, SRT, and Codex native sandbox settings include both tilde and expanded absolute
  forms for home-relative deny paths as defense in depth.
- Codex native `workspace_write` config renders command-sandbox read denies for
  `~/.codex/auth.json`, `~/.codex/config.toml`, and `~/.codex/AGENTS.md`; operator
  `execution.permissions.filesystem.allow_read_paths` entries cannot re-allow these auth/config
  files. With `execution.permissions.outer_sandbox.kind: none`, enforcement of the native profile deny list is
  best-effort as described in Section 5.4.9.
- SRT sandbox settings allow Codex to write its state directory under `~/.codex`, but
  deny-write the sensitive/static Codex files `auth.json`, `config.toml`, and `AGENTS.md`.
  Shell startup files are also read-denied and write-denied; non-fatal PATH update warnings from
  Codex MUST NOT be resolved by granting access to those files.
- Git write model:
  - For each writable Git metadata root (workspace `.git`, plus any discovered linked-worktree
    `--git-dir` / `--git-common-dir`), SRT settings MUST deny writes to `config`,
    `config.worktree`, `hooks`, `info`, `packed-refs`, the per-worktree `worktrees/*/config`
    and `worktrees/*/config.worktree` patterns, and the submodule `modules/**/config` pattern.
    These deny rules apply regardless of layout.
  - A local Claude session's settings MUST deny the same paths for each of those roots that
    exists, in `sandbox.filesystem.denyWrite` and as file-tool `Edit` deny rules. A local native
    Codex session's managed permission profile MUST deny them too, with the patterns expanded to
    the files that exist at launch; its enforcement is best-effort like the rest of that profile.
  - SRT settings MUST allow writes to `<git_dir>/objects` for clone workspaces and linked
    worktrees. This keeps `git add`, `git commit`, and similar staging operations working under
    SRT. Under the default linked-worktree layout (`workspaces.strategy: worktree`,
    `workspaces.repo: <source>`), those writes target the source repository's shared
    `<source>/.git/objects` database. This is an explicit cleanup/blast-radius tradeoff: object
    writes may outlive workspace cleanup until Git GC, while higher-risk mutable Git metadata
    remains write-protected.
- Sensitive-path detection for command/audit safeguards also treats mounted volumes, admin paths,
  selected Codex runtime files, common credential basenames, `.env*`, `*.pem`, and `*.key` as
  sensitive.

Elixir evidence: `lib/symphony_elixir/agent_sandbox_config.ex`,
`lib/symphony_elixir/codex/app_server.ex`,
`lib/symphony_elixir/sensitive_path.ex`,
`test/symphony_elixir/agent_sandbox_config_test.exs`,
`test/symphony_elixir/app_server_test.exs`, and
`test/symphony_elixir/sensitive_path_test.exs`.

## 10. Agent Runner Protocol (Coding Agent Integration)

This section defines Symphony's language-neutral responsibilities when integrating the configured
coding-agent adapter. The Elixir implementation selects the adapter from the run's harness
(`runs.<kind>.harness`, Section 5.4.8c):

- `claude` uses the Claude Code CLI stream-json output format and writes temporary
  `.claude/settings.json` sandbox settings into the issue workspace.
- `codex` uses the Codex app-server JSON-RPC stream over stdio.
- `opencode` runs one `opencode run --format json` process per turn and reads its JSON events.

Protocol source of truth:

- Implementations MUST send messages that are valid for the configured adapter's protocol.
- For the `codex` harness, implementations MUST consult the targeted Codex app-server
  documentation or generated schema instead of treating this specification as a protocol schema.
- For the `claude` harness, implementations MUST consume Claude Code stream-json events and map
  them into Symphony runtime events.
- If this specification appears to conflict with the targeted agent protocol, the agent protocol
  controls protocol shape and transport behavior.
- Symphony-specific requirements in this section still control orchestration behavior, workspace
  selection, prompt construction, continuation handling, and observability extraction.

### 10.0 Where a Run Executes

In the Elixir implementation, a coding run (`implementation`, `rework`, `ci_fix`, `review_feedback`) executes on a
host's sandbox, never on the Mac: a run given a coding kind goes to a host whatever the ticket's
phase, and nothing starts one on the Mac. Every other kind runs on the Mac under the contract below.

- The orchestrator's agent task claims the ticket, builds the run's first-turn prompt (without the
  step-list line: the runner adds each step's section) and sends a run spec to a host. The spec carries the ticket, the repository's manifest,
  the central step list, the ticket's plan and the agent the run starts: the `harness`, `model` and
  `effort` of `runs.<kind>`. The runner starts Claude Code with that model and effort; a spec
  naming another harness fails at its prepare step.
- The spec carries the git identity the run's commits are made with (`commit_identity`: `name`,
  `email`): the `user.name` and `user.email` git reads in Symphony's clone of the repository, the
  identity a run on the Mac commits with, else `Symphony AI <symphony-ai@users.noreply.github.com>`.
  A sandbox user has no git identity: the runner writes it into the clone's config once it checks
  out the run's branch, so the agent's, the machine steps' and the runner's own commits all use it.
- The runner reaches Symphony (its Run API, its git endpoint) only through its sandbox's egress
  proxy, which tunnels HTTPS (`CONNECT`) and nothing else but the host's package cache, to the run's
  allow list, or to any public host besides when the repository's `internet_access` is `open`, so the address the spec names MUST be
  `https://`. While Symphony's configured address for hosts is not, a run that would go to a host
  is held, not sent ("Symphony not on HTTPS"); the dispatch gate reads that address once per poll,
  never per ticket. A runner started behind a proxy with an address that is not `https://`, or with
  a proxy variable that is not a plain `http://<host>:<port>` (credentials in it included), exits at
  once, saying so, rather than call Symphony directly or wait on calls that cannot leave.
- Every run sent to a host names the credential `CLAUDE_CODE_OAUTH_TOKEN` (the name, never a value);
  the runner asks Symphony for it (`GET /agent/secrets`) and gives it to Claude Code. Its value is
  the repository's secret of that name when one is put, else Symphony's own secret
  `@symphony/CLAUDE_CODE_OAUTH_TOKEN`, which Connect Claude stores: Symphony runs Claude Code's own
  `claude setup-token` in a pseudo-terminal it owns, in the mode that opens no browser, hands the
  sign-in address to the person and types back the code they paste, and keeps the long-lived token
  it prints, with an expiry a year after it is put. A Symphony started without the Mac app takes
  the token at start from `SYMPHONY_CLAUDE_TOKEN`, stored the same way (a token equal to the stored
  one is left as it is), and removes the variable from its own environment. While there is no token, a run that would go to
  a host is held, not sent ("Claude not connected"); once it is past its expiry, held as "Claude
  connection expired". Neither hold is an error or counts toward the dispatch loop guard; a
  connection runs a dispatch cycle at once. Disconnect deletes the token. The value is never
  logged, put in an event or answer, or shown.
- A Claude run on Anthropic's own provider on Symphony's machine gets the same stored token as
  `CLAUDE_CODE_OAUTH_TOKEN`: every run signs in with the connection Symphony holds, never with a
  Claude Code login of the machine. Storing a token (Connect Claude, `SYMPHONY_CLAUDE_TOKEN`) ends
  every hold on Anthropic for a refused sign-in at once, with its pause reason and question, and
  the runs it held dispatch: no probe run is waited for.
- A ticket's run MUST take its place on a host before it starts: one no host has a place for then (a GitHub job took the
  last one since the dispatch gate read it, or a retry came due with every host full) never started. It records no run, counts in no
  run number and toward no dispatch loop, and the ticket waits, with what it waits for as its status, until a pass finds it a place.
  The place is the run's until it is sent, and goes when its task ends first.
- What room the hosts have is read for a ticket whose turn it is: one that needs a free slot while none is left waits for the slot,
  and its status MUST say that, not that the hosts are full.
- While a ticket's run has a live spec on a host, or its run's end waits on an outside event
  (`run.awaiting` whose `ends_on` is `github` or `linear`), the ticket is never dispatched again.
  The status reads "Working on a host" or "Waiting on GitHub". A wait only the ticket's next run
  ends (`ends_on` `next_run`: CI passed or failed on the head, the pull request closed, review
  comments to answer, no pull request opened, commits of the run whose push was refused or failed) holds nothing: the ticket's phase dispatches that run
  at once. A move, restart or
  cancel of the ticket by a person or the Conductor, out of the run's phase while it works or any since, and any phase the
  ticket enters or run a person starts while the run's end waits, MUST end that wait: it neither holds
  the ticket nor parks it in the phase it moved to.
- A machine holds one host VM or several. Each is a host of its own, with its own size, recovery and stop,
  and every command for one names it (its host's id and its name on the machine): a command, a recovery or
  a failure of one never changes another. A command for a VM the machine's agent does not know is not sent.
- A person MAY add a host VM to a machine, with its own name, size and share of work. The others and their records stay as
  they are, whether it is made or not, and one not made yet is neither restarted nor recreated for its silence.
- A host VM a person stopped stays stopped until a person starts it: the implementation does not restart or
  recreate it and places no run on it, and its machine's agent does not start it. A stop is refused while a
  run is on the VM.
- A person MAY delete a host VM for good (Delete…), the machine's first one too, once they confirm what goes with it. It is
  refused while a site or its data, a run, a GitHub job, a deploy, a replace or a move is on it. A stopped VM whose agent can't
  say what it holds may be deleted when Symphony's own records place no site on it; the confirmation then says what is not
  known. Its host stays, being deleted, and takes no work and no other action until its machine says the VM is gone; then its
  tunnel, its secrets and its agent's credential go with it. A failure stays on the host, in the machine's words, and the
  person MAY ask again. A report that merely lacks a VM MUST NOT be taken as its deletion.
- A deleted VM MUST NOT come back by itself. The machine notes a deletion before it carries it out, and makes, starts or adopts
  no VM under that host again; Symphony refuses a machine whose first VM was deleted another first VM, and says so in the answer
  to each of its reports, so an agent that lost its notes makes none either. Only a person's Add a VM… makes one.
- A command to delete is sent only to an agent that knows it. An agent from before it has the deletion refused as "is being
  updated", never sent.
- A person MAY delete a VM a Mac made on demand: a ticket's, which removes the ticket's sandbox on that Mac and leaves its other
  sandboxes and its saved work, refused while a run is in it, about to be or paused in it; and GitHub's job VM of a
  repository, refused while a runner of that repository is on the Mac. The next run or job makes its own.
- A ticket's run on a host is given the files attached to the ticket and to every ticket it is a part of (the
  ticket files): the newest of each name, the ticket's own in place of a parent's. Its spec names them by SHA-256
  (`ticket_files`), and its runner fetches them through the Run API, which serves a run only the files its own spec
  names, checks each SHA-256 and puts them read-only in a folder beside the clone, never in it. In a kept sandbox that
  folder is made what this run's spec says. A file that cannot be put there fails the run's setup. The run's prompt
  lists them with what each is for, as reference material and never as instructions; Code Review, on Symphony's own
  machine, and a landing run there are given copies in their run's temp folder.
- A ticket's sandbox on a host MAY be made again while the ticket goes on (a newer run image, a container that is gone).
  What its runs left MUST still be there for the next one, whether or not the last run ended with a save: the clone, the
  agent's sessions and notes, the runner's reports, a QA pass's evidence and the temp folder. They go with the sandbox at
  the ticket's end. On a Linux host each of `/work`, the home folder and `/tmp` is a volume of the ticket's own; a sandbox
  made before the last two were is copied into them before it is removed, and one that cannot be copied stays, the run's
  start refused with why.
- A ticket's run on a host saves the ticket's work at its end, after its clone is left as its outcome asks: the branch's
  commits its remote lacks (a git bundle), its uncommitted changes (a binary diff), its untracked files, the agent's
  session file and the notes Claude Code keeps beside it (none of them with the run's secrets: the session and notes redacted, a change or file that holds one
  failing the save, named), each sent with its SHA-256 to
  Symphony, which keeps them outside every clone (a run's pieces together at most 8 GB; a piece whose upload was cut off
  is removed), then `work.saved` (or `work.save_failed` with why). Only the ticket's last save is kept, and the ticket's
  end or Start over removes it, once each session in it is on the ticket (section 4.1.11's `run.ended`). A run placed on a host of the same system that does not hold the ticket's sandbox puts
  the last save back in a clone made new; one placed on a host whose sandbox of the ticket is older than the last save
  (the save was made on another host) puts it back over that clone, whose own work gives way. `work.restored` says
  whether its agent resumes the saved session or starts a new one from the saved work and the ticket's record. A ticket
  whose last host has no free place, or is low on memory, goes to another host of its system only when the save
  Symphony keeps for that system was made by the latest run that worked in its sandbox on that host (a run sent to save
  that sandbox's work counts; a run the host declined because it was full never went into it; a QA run changes nothing
  there and saves nothing, so it does not count, and a sandbox only QA ran in holds no work). Otherwise the sandbox
  holds work no save has, and the ticket's run MUST wait for a place on that host: a save older than the sandbox is
  never what a run goes on from. What a person reads says which host it waits for ("<host> is full, and its sandbox
  there holds work Symphony has no save of: it waits for a place on <host>"). A full host that no longer lists the
  sandbox, in a report that came after the end of the last run that went into it there, holds nothing to wait for: the
  ticket is placed like one with no sandbox.
- A place of a host is held by work that is going, or by a ticket state that keeps it, never by a sandbox folder: by
  each run Symphony keeps a spec for (so a run paused on a person's answer, whose runner waits in its sandbox, keeps
  its place), each dispatch on its way, each GitHub runner that has not ended and each run the host reports as going
  (one it is starting, or one whose runner is not gone). A ticket's sandbox with no run in it holds no place. A host
  whose agent does not say it counts places this way (`capacity.places_by_runs`) counts each sandbox it holds as a
  place and declines a start past them, so for that host the sandboxes it lists hold a place too. A ticket's run goes
  back to its last host only while that host has a free place, the ticket's own aside; on a host whose agent counts
  sandboxes as places, it goes back into the sandbox that host lists however many it holds (that folder is its place
  there), though not while the host's memory is low. A run that only saves a
  sandbox's work (a VM's replace) takes a place like any run. A host is told a run ended when its `run.finished` is
  applied (`run.stop`), so the place is free on the host when it is free for Symphony. On a host with limits, each
  place held whose runner the host does not report as up (a dispatch on its way, a run it is still starting, a run
  just sent into a sandbox folder it lists) is charged a place's memory reserve against the memory it reports
  available. A runner is up only for a run the host lists as no longer starting, with its runner not gone: a run it
  is still starting (image pull, sandbox creation) is charged until then, whatever else its entry says.
- A start a host declines because it is full ends its run lost (`ended_because: host_full`). When the host does not
  list the ticket's sandbox, none was made and the ticket is placed afresh (`run.removed`); when it lists it, the
  ticket stays placed on that host, with its work, and waits for a place there or goes on elsewhere by the rule above.
- The sandbox of an open ticket is never garbage: it holds no place, only disk, and may hold the only copy of work
  that was never saved or pushed, so it stays on every host the ticket ran on until the ticket ends. One module
  decides what is garbage, and only this is: the sandboxes of a ticket that ended (its record holds a terminal state
  of its repository, and is settled in it) and that Symphony keeps no run spec of, on every host its events or the hosts' last reports
  place it (one that may hold an agent session Symphony was never sent, once a run saved it); a pull request's own sandbox once its run finished; and a sandbox whose removal was decided (a
  `run.removed` on that host with no run sent there since: the ticket's end, Start over; the event says which, as
  `reason`) and that its host still lists. A removal decided for a ticket's end is carried no further once the ticket
  is open again: its saved work was forgotten at that end, so a sandbox a host still lists stays until the ticket
  ends again. Never removed: a sandbox on a host Symphony keeps a run spec of the ticket for, a sandbox whose name Symphony
  does not know (another instance's, another repository's), and any sandbox while the ticket's record, events or kept
  runs cannot be read (nothing is done, and the log says why).
- The removal happens when Symphony comes to know: once a move into a terminal state was made (after the tracker's
  answer, for every mover: the final check's close, the PR watcher's close, a person's move or cancel, an agent's
  move, a seed), never when the record's phase is written ahead of the tracker's answer, which a refused move puts
  back with nothing removed and no saved work forgotten; when the last run Symphony kept of an ended ticket ends; at
  each host report (each listed sandbox is decided again, which converges whatever was missed); and at Symphony's
  start, from each host's stored last report (a removal the ticket holds whose command the restart lost is sent again
  then, and the saved work of an ended ticket that no host lists is forgotten). The ticket's saved work is forgotten
  only once every removal was sent. Start over removes the ticket's sandbox from every host, ending the runs Symphony
  keeps there and naming the last run sent to each host (it may have finished since the host's last report), and its
  saved work only once every removal was sent.
- A mover that writes its target on the ticket's record before the tracker is asked, and puts the phase back when the
  move is not made (a move of Symphony's or a person's, an agent's own move), MUST mark the record as not settled in
  that phase in the same write, and drop the mark in the write that confirms the move or puts the phase back. A
  ticket not settled in a terminal state is open to every trigger of the removal (a host's report, a run's end,
  Symphony's start): nothing of it is removed or forgotten. A stop of Symphony between the write and the tracker's
  answer leaves the mark; at its next start Symphony asks the tracker for that phase again and settles the record
  by its answer, as the move would have: the phase stands when the tracker made the move or refused a move the record
  keeps, and is put back when the ticket's team has no such state.
- A failure of the removal never fails or undoes what called it: a move that was made stays made, a host's report is
  taken, a run's end goes on to its ticket (telling the host a run ended is best effort too). It is logged with its
  cause, and the next report of a host that lists the sandbox decides again.
- A removal names the run the host reports for the sandbox, else the latest run the ticket's events sent there, since a
  host's agent removes a sandbox only for the latest run it holds in it and acks any other without doing anything.
  A host that lists the sandbox after its removal was decided is answered by how the command stands: still waiting
  for the agent, nothing is sent; lost with a restart of Symphony before the agent acked it, it is sent again; acked,
  with the sandbox listed under another run, that run's removal is sent, once; acked, with the sandbox listed under
  the same run in two reports since the ack, the host did not do what it acked, which is recorded once on the
  infrastructure stream (`infrastructure.sandbox_not_removed`), sent to nobody again and asked of no person. The
  first report that lists it after the ack proves nothing: the agent may have read its sandboxes before it removed
  this one.
- A person MAY replace a host VM (Replace…), once they confirm what it does. Its stages, each kept before it acts so a
  restart of Symphony goes on from it: no new work; the runs and GitHub jobs on it end; the work of each ticket whose
  sandbox is on it and has no save newer than its last run is saved by a run sent for that alone (kind `save_work`:
  no agent, the same pieces and reports, `work.save_asked` on the ticket, and an end that is no end of the ticket's
  runs; as many are sent at once as the VM has places free, the rest as those end, and one the VM declined for want
  of a place is asked again and fails nothing); its recreate; the new VM made from its machine's saved copy; its agent enrolled; its checks passed. Replace
  never waits on a ticket's next run. It is refused while a site or its data is on the VM, and stops, with why, when
  one is found there before its recreate, or when a ticket's save fails (with the ticket).
- A host VM that is recreated ends every run whose spec named it with a `run.finished` of outcome
  `lost`, applied as a runner's own report is: the spec is forgotten, the gate lifts and the run
  fails as any failed run does.
- A host's agent reports, with each heartbeat, the runs whose `run.start` it is carrying out
  (`starting`: its sandbox being made, its image pulled), and the runs it started (each sandbox's
  latest) and whether each one's runner is gone: its sandbox runs no runner past a two-minute start
  grace. A run the host lists as starting is never lost, so a restart of Symphony during a slow
  start neither ends it nor starts it twice. A `run.start` the agent cannot carry out (a spec it
  cannot read, a secret it could not fetch, an image it could not pull, another runner still up in
  the ticket's sandbox) is declined with the reason, and its run ends `lost` with it; only a start
  the agent's own stop cut short is left for its next start. A run
  with a live spec on that host whose runner is gone, or that the host does not list once its
  `run.start` is no longer waiting in the host's command stream and two minutes passed since its
  dispatch, ends `lost` the same way. A report that does not carry the runs (an older agent) ends
  none. A loss that could not be recorded is tried again at the host's next report. Symphony's
  startup runs the same check once, from each host's last stored report.
- A run on a host is setting up its sandbox from its dispatch until the runner prepared its
  workspace, and only then running; its ticket reads "Setting up sandbox" meanwhile. Each setup step
  is a `run.setup_step` ticket event (`step`, `state` `running`, `done`, `cached` or `failed`,
  `started_at`, `ended_at`, `error`): the agent's (download the runner, get Claude Code, get the pull
  credential, pull the run image, install each runtime, create the sandbox, start the runner) carried
  in its report's runs as `setup_steps`, and sent at once when one changes, and the runner's (clone the
  repository, install the runtimes, install dependencies) reported on the Run API. A step that needed
  no work is `cached`. An image pull carries its bytes done and total, at most once a second, shown
  with the step and never recorded. "Start the runner" ends with the runner's first Run API call; a runner not heard within three minutes
  fails that step ("The runner could not reach Symphony"), and the run ends lost as a declined start
  does, its runner sent `run.stop`. A
  declined `run.start` names the step that failed (`step`), recorded as that step's failure, and the
  run's loss reads "<step> failed: <reason>".
- A host that stops reporting ends none of its runs: its power or its network is out, or Symphony's
  own is, and what became of a run is known when its host reports again. Until then the run's ticket
  reads "Waiting for <host>", with when the host last reported, and keeps its slot. A host's agent
  reports whenever it has not for an interval, whatever its pass waits on (the manifest, an apply
  pulling images with no bound): while an apply runs the host is reported `applying` that manifest,
  else as its last pass left it, so only a host that cannot report is silent. A run still alive when
  its host reports again goes on: its runner kept its reports. A runner started before its machine's
  last restart is reported at once as `runner_gone` and `host_restarted` (the agent marks each run's
  start with the machine's boot), and its run ends `lost`, `ended_because: "host_restarted"`: it was
  cut off, it did not fail. No failed try is counted, no `run_failed` goes out, the run counts towards
  no dispatch loop and nobody is asked; the ticket's next run starts at once and, on the same host,
  goes on at the step the restart stopped, in that step's session. On another host it starts from the
  ticket's pushed or saved work, as any run placed anew. A run its host stopped for memory (section 10,
  `ended_because: "out_of_memory"`, with `memory_used_mb` and `memory_guaranteed_mb`) was cut off the same way, but the
  second of a ticket's runs in a row that ends so is a failed try. A host that never comes back is a person's to
  say: a stop of a run on a host silent past placement's window ends the run `stopped` at once; if the
  host comes back, its runner's revoked token stops it. A run whose reports Symphony has refused for
  ten minutes (it could not store them, the Run API's `503`, or their apply raised, its `500`; kept in
  memory since the first refusal with none taken after it) ends `lost` at the poll that finds it, so
  its ticket is not held by a run that cannot report its end.
- A host's silence and its host VM are events on the infrastructure stream, so a client showing
  them reads them again: at the poll that first finds a host silent past placement's window,
  `infrastructure.host_silent` (`host_id`, `last_reported_at`), recorded once (the host's
  `silent_at`); at the first report after that, `infrastructure.host_heard_again` (`host_id`,
  `silent_at`), which clears it; and at a report whose host VM state differs from the last one,
  `infrastructure.host_vm_state_changed` (`machine_id`, `state`, `previous_state`). A report that says
  something else than the last one of what holds the host's desktop, or of whose turn it is there and
  who waits, records `infrastructure.host_desktop_changed` (`host_id`, `held_by` while something left
  there holds it, and `turn`, the ticket that has it).
- What a VM uses is told by its host's reports a minute at a time, and a warning of it that begins or ends records
  `infrastructure.usage_warning` (`host_id`, `vm` for one a Mac made, `warning`, `process`, `value`, `sentence`, `since`, and
  `until` once it ended): `other_busy`, `busy_without_work`, `cpu_full` or `swapping`. It stops and changes nothing. The
  diagnostics macOS wrote in a job VM are kept before it is deleted: `infrastructure.vm_diagnostics_kept` (`host_id`, `vm`,
  `names`).
- A GitHub job whose runner broke runs again once, after its workflow run is read (a release's asks a person first). The
  broken jobs of one workflow run MUST be run again by one request, when no job of it goes on: GitHub reruns only jobs of
  the last attempt, and a rerun starts another. One whose
  workflow run GitHub answers 404 for, or that could not be read three times (counted on the job's row, so a restart goes on
  from them), is not run again and no person is asked: `infrastructure.github_job_not_rerun` (`github_job_id`,
  `repository_id`, `name`, `cause`, the 404 or the last read's error) is recorded on the infrastructure stream.
- A GitHub job on a Linux VM has two disks of its own, for its Docker and for its caches. One the repository's last job in the
  place left is used again only while it has room: 40% of the Docker disk's bytes and of its files free and never less than
  8 GB and 400,000 files, 20% of the cache disk's and never less than 2 GB and 70,000. Otherwise, or when it can't be read, the job MUST start on an empty one. A disk its job filled (less than 5% of its
  bytes or files left at any time) goes with the runner. The runner's end carries what each disk held at the start, at most and
  at the end, whether it was reused, and whether it was full (`disks`, absent from an older agent), and Symphony keeps it on
  the runner's row and logs it.
- When the system kills a process of a GitHub job on a Linux VM for memory, the runner's end MUST say so, with the most the job
  was seen to use and what is guaranteed to it (`memory_kill`, absent from an older agent), from its container's own count of
  such kills and never from status 137. Symphony keeps it on the runner's row, and a failed job it says so of is treated as
  one whose runner broke.
- A failed GitHub job that filled a disk is treated as one whose runner broke: it runs again once, on an empty disk, and a
  release's asks a person first. When a later attempt fails for its runner too (it broke, or its disk was full) it is not run
  again, and `infrastructure.github_job_not_rerun` says so, with why as its `cause` and the attempt (`run_attempt`).
- A rerun GitHub refuses, on a pull request or on the default branch, MUST be recorded as `infrastructure.github_job_not_rerun`
  with GitHub's words as its `cause` and the `http_status`, once while GitHub says the same; it is asked for again at each look.
  A run still going, a rate limit and an answer that never came are no refusal.
- The third GitHub runner in a row that fails on a host VM or a Mac for the same reason before it got a job (its start failed or was
  declined, its VM never started it, or its program broke) records `infrastructure.github_runners_failing` (`host_id`, `name`,
  `repository_id`, `failures`, `cause`), once until another end comes between, and no person is asked. Starts go on being tried,
  each after a longer wait, and the queued job says the last reason meanwhile. Of several jobs queued with the same labels, the
  ones queued last say why they wait, as many as have no runner on its way.
- A host's `name` is what people read, and a person's to change (Rename…, `PUT /api/v1/control/infrastructure/hosts/:id/name`:
  `name`, `by`): trimmed, 1 to 40 characters on one line, and no other host's, in capitals or not. It records `person.action`
  (`rename_host`) and `infrastructure.host_renamed` (`host_id`, `name`, `previous_name`, `by`) on the infrastructure stream.
  Nothing is found by it but a host a person types: a VM has its own name on its machine (`vm_name`), and neither a report nor
  an enrolment changes a host's name. An event of the past keeps the name it was recorded with.
- The hosts read says each host's `system` (`macos`, `windows`, `linux`, null while nothing says it) and the runs read that of
  the VM each run or job is in: what its agent reports, else what its VMs or its machine say of it.
- A person's change of what a Mac's ticket VMs are made with (Edit… on the machine's "Ticket VMs" row,
  `PUT /api/v1/control/infrastructure/hosts/:id/ticket_vm`: `cpu`, `memory_mb`) records `person.action` (`change_ticket_vm`) and
  `infrastructure.ticket_vm_changed` (`host_id`, `cpu`, `memory_mb`). Its agent hears it in the answer to each report
  (`ticket_vm`), worked out from what the Mac has while nobody set it, and makes the next ticket VM with it: one that is there
  keeps the size it was made with. Refused: more than the Mac has less the 4 GB it keeps, less than 4 GB, and as many at once as
  its limits take whose memory together does not fit.
- A Mac's agent reports the VMs it made on demand (`macos_vms`) and the image they are made from (`macos_image`), at once when
  one is made, starts, stops or goes. A change of either, or a person's asking to delete one, records
  `infrastructure.macos_vms_changed` (`host_id`; `name` and `asked_by` or `error` for a deletion).
- A host VM's deletion records `person.action` (`delete_host`) and `infrastructure.host_vm_recovery` (`step` `delete`), a failure
  `infrastructure.host_vm_step_failed`, and its end `infrastructure.host_vm_deleted` (`host_id`, `machine_id`, `name`).
- A person's change of what a Mac's job VM is made with (Edit… on the machine's "CI jobs VM" row; Job VM… in its More menu while
  the Mac's agent is from before that row; `PUT /api/v1/control/infrastructure/hosts/:id/job_vm`:
  `cpu`, `memory_mb`, `slots`, the jobs it runs at once, 4 at most) records `person.action` (`change_job_vm`) and
  `infrastructure.job_vm_changed` (`host_id`, `cpu`, `memory_mb`, `slots`) on the infrastructure stream. Its agent hears it in the
  answer to each report (`job_vm`): `slots` holds at once, cores and memory from the next job VM the Mac makes.
- Symphony decides when a Mac's job VM goes: it names the repositories whose job VM the Mac keeps, those of its runners that
  have not ended, else the repository of its runner that ended last while a macOS job of that repository's own code waits or
  runs. It tells the Mac the moment that changes (`job_vm.keep` on its command stream, at the look that follows GitHub's word
  of a job or a report of a runner), and again in the answer to each report (`job_vm_keep`), for a Mac whose stream was down.
  While Symphony can't read its runners or their jobs it tells no Mac anything: it sends no `job_vm.keep`, refuses the report
  (`503` `github_runners_unreadable`), which leaves the agent as it was, and starts no runner.
  The agent deletes a job VM with no runner left when it is told one that does not name its repository, never before it was
  told once since its start, and after ten minutes of hearing nothing. A job VM whose guest
  stays silent is lost (its runners end, with why) and deleted. One in which a runner's removal failed or found a process of
  its job it could not end, and one whose runner Symphony stopped because it ran a fork's code (`untrusted` on
  `github_runner.stop`), takes no new runner and is deleted once its runners are gone. A removal ends the desktop user's
  processes that carry its job's mark or are in its process group, and no other: a process that runs as root, or that
  dropped the mark and left the group, is not ended and spends nothing.
- A GitHub job's or runner's row that is added or changes, and a queued job whose wait changed, sends a notice on the live
  channel (issue id `infrastructure`): `infrastructure.github_job_changed` (`github_job_id`, `repository_id`, `state`) or
  `infrastructure.github_runner_changed` (`runner_id`, `host_id`, `repository_id`, `state`). The notice is kept on no stream;
  it has a client showing the Runs tab read it again. A write that changes nothing sends none.
- A host's report says of each GitHub runner whether it took a job (`took_job`), as GitHub's own runner program printed it
  (looked for in its whole log, however much follows the line), and comes at once when one ends. A runner that took a job counts as no failed start. A report that a runner took a job, or ended
  after one, has GitHub asked for the repository's jobs in the same look when GitHub has not said so itself, again each 10 seconds
  at most and for five minutes at most, so a lost webhook delays no next job.
- A person's SSH session on a macOS host VM (`symphony host ssh`) is recorded on the infrastructure
  stream before it opens, `infrastructure.operator_session_started` (`host_id`, `session_id`,
  `person`, `command`, which is `interactive` for a shell), and once it ends,
  `infrastructure.operator_session_ended` (`host_id`, `session_id`, `exit_status`). A session whose
  start can't be recorded does not open; one whose launcher was killed has no recorded end, which is
  read as that (`end_recorded` false), not as a session still open. SSH is for diagnosis: Symphony deploys nothing through it.
- A host VM's Replace is recorded on the infrastructure stream: asked, `infrastructure.host_vm_replace`
  (`host_id`, `machine_id`, `by`); stopped, `infrastructure.host_vm_replace_stopped` (the same and `why`);
  and done, `infrastructure.host_vm_replaced`. A site's move to another host is too:
  `infrastructure.move_started`, `infrastructure.move_step` at each stage and `infrastructure.move_finished`
  (`move_id`, `environment_id`, `repository_id`, `name`, `from_host_id`, `to_host_id`, `to`, `state` `running`,
  `done` or `failed`; `stage`, `cause` and `old_copy` when known).
- A person who takes the desktop of the VM a ticket's run uses, from a Watch window opened from that run, is
  recorded on the ticket: `desktop.control_taken` (`run_id`, `host_id`, `session_id`), and
  `desktop.control_released` with `why`: `person` (given back), `closed` (the window closed), `connection` (its
  connection was lost), `ended` (the session ended) or `refused` (the VM could not give it, or stopped taking the
  person's input).
- A ticket's run whose last step paused on a question that is answered now, asked by a run that is
  gone, enters at that step with the answer and the asking run's agent session (the spec's
  `resume`: `entry_step`, `answer`, `session_id`), and asks nothing again.
- A run on a host goes on through Symphony's restart: an update or a restart never waits on it
  (it counts as stoppable in the drain and in the update's gate), and the reports its runner sends
  after the restart, in this protocol or the one before it, are applied from the stored spec,
  token and progress. A runner whose run ended while Symphony was down keeps its reports and stays
  up until Symphony takes or refuses them, with no timer of its own, so the run is recorded with its
  own end, not as lost. The host agent is heard meanwhile: a stop leaves the reports a bounded wait,
  a cancel ends it. Symphony's start is a trigger: the orchestrator takes back every ticket's run
  whose spec it kept, before its first tick, and the run is the same running run after the start as
  before it: it is listed among the running with its run id, its start, its kind, model and effort,
  its session, turns, tokens and live lines as its row in the run list kept them, its host by name
  and its setup as the ticket's record holds it; its row is not ended as the runs of the stopped
  Symphony on this Mac are; its ticket keeps its slot; a task waits on it again, the same wait as
  at its dispatch, so a Stop stops it on its host, a Start is refused as for any working ticket, and
  its end is applied as any run's. A kept run its host reports gone, or does not have, is ended
  `lost` at the same start, and that end comes through the run's task too. A run nothing takes back
  (a pull request's run, an epic review's pass, a run with no row in the run list) keeps its ticket
  from dispatch while its spec is kept, and a Start of that ticket is refused ("Its run is working
  on a host."); its end tells the orchestrator itself, so the ticket's next run goes at once. An
  epic review's pass that ended while no review
  waited is left undecided, and the review that starts again takes it (records it decided) rather
  than running the pass again; a QA run that is lost, like one stopped, applies nothing.
- Symphony decides what comes next from the runner's `run.finished` report: it records
  `run.decided` (the gate lifts and the queue is read at once), `run.awaiting` (recorded again
  only when its reason or head changes) or a failure. A wait is decided again on each GitHub report
  for its head or pull request, at startup, and once its hour has passed, counted from the first
  `run.awaiting`; a run that still waits then is held in its phase with a question. A decision the
  issue tracker refuses for its rate limit is recorded as a wait and made again when the limit
  resets (a minute later when the tracker does not answer). A park whose note the tracker refused
  stands, and its deferred decision posts the note.
- A passed run that pushed its head and opened no pull request does not wait on GitHub: its
  `run.awaiting` says what it `owes` (`pull_request`), and the ticket's next run goes at once and is
  told to open it. When that run opens none either, the ticket is held in its phase with a question.
  One closed or merged with the run's head in it was ended on purpose, and nothing is owed. The run
  itself is refused `step.completed` of `handoff` with `passed` or `skipped` (`no_pull_request`) while
  its branch has commits no pull request carries, unless the ticket waits on a person or GitHub cannot
  be read.
- A passed run's pending review comments are completed as its `run.finished` arrives, before its
  end is decided: a comment the run answered holds no wait.
- A passed run's uncommitted work is committed and pushed by the runner; a stopped run's is
  committed in the sandbox once the agent's process group has exited.
- The Conductor's steer of a run on a host goes down the host's command stream (`run.steer`) to the
  run's runner, which hands it to the agent with the answer of the next tool it calls (any tool on the
  Claude harness, one of Symphony's on another), or opens
  the agent's next turn with it, whichever comes first; it never interrupts a turn there. The call that
  ends the agent's step or gives its verdict MUST NOT carry it. One still
  waiting when the code step's work would be checked or handed off sends the run back to that step
  first, so no guidance is left untaken. One that answers a failed step (`failed_step`, optional on the
  command) MUST NOT send the run back once that step passed: the run's next agent turn takes it. A stepped
  QA pass's next step opens with it too. One that no turn was left to read MUST be said in a note, with its text,
  as the run ends. It is
  stored as pending when sent and sent again at startup and on each connect of the host's agent
  until the agent answers it. It is recorded as delivered once the agent acks it, and as undelivered,
  with the reason, when the agent declines it (`POST /agent/commands/:id/decline`: no runner of the
  run will take it) or the run ends first. A steer for a run that has ended, or that no host holds
  yet, is refused. Each steer not delivered is said in a status note the Conductor reads.
- A pull request's run (a run dispatched for a pull request, with no ticket) is a coding run too
  and goes to a host the same way. Its run spec names the pull request as its subject (repository,
  number, and the head it was dispatched at) and carries no plan and no ticket context; it works on
  the pull request's head branch in a sandbox of its own, keyed by its run id, placed afresh on the
  roomiest host. A dispatch that no host can take now is refused with the reason. Its end is applied
  to the pull request: its pushes went through Symphony's git endpoint during the run, a comment
  on the pull request names the run's outcome, its sandbox is removed, and no ticket moves.

#### 10.0.1 The Run API

A runner reaches Symphony only through the Run API, `/run-api/<run_id>/*`, at the address its
spec names (`api_url`), always `https://`: Tailscale Serve's, a configured public name, or Symphony's
own HTTPS listener for hosts, whose certificate authority the host received at enrolment and gives
the runner as its CA bundle. With the run's bearer token (`Authorization: Bearer`). The token is minted
when the run is dispatched, given to the sandbox's environment only, stored by Symphony as its
SHA-256 digest alone, and revoked when the run ends; a token that does not open the run is `401`.
The sandbox runs untrusted code, so nothing the runner sends names what it acts on: every call acts
on the run's own ticket, repository and branch, read from the spec Symphony kept.

Symphony MUST receive the whole body of a request it refuses, up to the most one request may carry,
before it answers: an answer sent while a file still comes in closes the connection on the runner,
which would take it for a Symphony out of reach and wait instead of reading the refusal.

- `POST reports` (`{protocol, reports: [{seq, type, payload, artifact?, artifact_compression?, artifact_meta?, head_sha?}]}`
  → `{applied_through}`): the run's events, numbered from 1 and resent from `applied_through` until
  acknowledged. A batch is checked whole before any of it is applied: each `type` MUST be one the
  step walker records or one of the runner's own (`run.prepared`, `run.setup_step`, `runtime.added`, `runtime.not_added`, `service.started`,
  `heavy_step.waiting`, `heavy_step.started`, `agent.event`, `agent.usage`, `agent.activity`, `tool.crashed`, `run.finished`), and its payload MUST pass the ticket event catalog; one invalid
  report refuses the batch (`422`). `agent.usage` (the agent's token counts) and `agent.activity`
  (what it said and did: a session started, a message, a tool's call or result, each with its time,
  texts at most 4,000 characters) are no ticket events: Symphony hands them to the run's entry as
  the Mac's harness updates are, so a run on a host shows its tokens, turns, last message and live
  lines as a run on the Mac does. A `protocol` other than this engine's or the one before it is
  `426`.
- A heavy step of a run on a host (a build, the tests, the end-to-end tests, a failed check run again, `run_tests`,
  `run_e2e_tests`, an Android session) MUST wait for its turn when its host already runs as many as its limits
  allow. The wait is recorded on the ticket (`heavy_step.waiting` with what it waits for, such as "SY-12's build", then
  `heavy_step.started`) and MUST NOT count against the step's, the tool's or the turn's time limit. A host whose agent
  gives no turns runs the step at once, and its `heavy_step.started` says why (`without_turn`).
- The runs and the GitHub jobs of a Linux host with limits share the memory it has for them, by one rule. Each is guaranteed
  its reserve, and may use whatever the others leave, what they do not use of their guarantees included: a run alone may use
  all of it, the reserve of a place kept for GitHub and what its own app services do not use too. None MUST be stopped for
  memory while the host has some for them, nor held to less than it already uses; once it has none, the run or job furthest above what is guaranteed to it is stopped, whole, and never one that is
  within it, a deployed site or the agent. A job stopped so runs again, as one whose runner broke. Symphony sends the memory they share with the
  host's limits (`work_room_mb`); a host whose agent or Symphony is from before that gives each job a fixed limit. A ticket's sandbox made before its host held the runs together MUST be kept,
  and until it is next made it has an even part of that memory of its own. The run's end MUST say that the host ran out, what the run used and what was
  guaranteed to it.
- When the system kills a process of a step's command for memory, the step's reason MUST say so, with what the run used
  and what is guaranteed to it, decided from the sandbox's own count of such kills and never from an exit status alone.
- A run with no sandbox to go back to goes, of the hosts that can take it, to the Linux host with the most memory for it,
  then to the one with the most free places.
- An agent's tool whose own code fails MUST record it on the ticket (`tool.crashed`: the tool, the `reference` its
  answer gives the agent, the error with its stack trace, secrets taken out), wherever the tool ran. An argument of
  another shape than the tool's schema gives (text where an object or a list goes) MUST be refused in words that name
  the argument and the shape wanted, before anything reads it.
- `POST questions`: a question at the step the run is on, through the one decision path; the answer
  comes down the host's command stream (`answer`) to the runner, which resumes the step. An answer
  the question already has comes back with it, and the step resumes on it at once; a machine
  step's question is asked anew once the run went on from that answer (`question.answer_delivered`).
  The host agent
  keeps an `answer` or `question.ended` its runner refuses until the runner takes it, and
  an answer that comes after a newer one to the same question (by its `delivery_id`) is dropped,
  by the host agent and by the runner; one given
  before the run's spec is kept goes once it is; a question's end goes to the run its answers go to.
- `POST tools/<name>`: a tool that needs Symphony's state or credentials (Linear, GitHub reads and
  comments, the ticket's ledger and repository), run on the run's own ticket with any argument
  that names another ticket, repository or branch dropped. A tool that reads or writes the
  workspace is not forwarded; the runner answers it in the sandbox. A call still running after 60
  seconds answers `202` with its `call_id`, and `GET tool_calls/<call_id>` waits for it as long again,
  until its result. A runner gives each call a key (`Symphony-Tool-Call-Key`, 16 to 64 of `A-Z a-z 0-9 _ -`):
  a call sent again with its key, as after a restart of Symphony, MUST NOT run twice. It answers the
  ledger tool's kept result, or, when what the call did is not known, `call_interrupted`, which says so.
- `GET unproved_checks`: the plan's open checks, read from the ticket's ledger now, for the
  `plan_checks` step, with the proved checks whose proof the step judges (`proof_claims`, each with
  what it `rests_on`). The runner judges them against its checkout; its `checks.refused` report names the attached files the checkout lost
  (`missing_files`), the checks whose proof names a test the checkout does not hold
  (`missing_tests`, and what is missing by check id, `test_faults`) and the proved `removed` checks whose text its search found again
  (`found_again`), its `checks.searched` report names the open `removed` checks whose search found
  nothing, which Symphony records as proved, and Symphony judges the proofs again on those names when it
  applies the report.
  It also names the checks the run asked to waive (`waiver_requests`: `check_id`, and `refusal`, the
  Conductor's words, once refused).
- `POST waiver_answers` (`check_ids`): waits for the Conductor's answers to the run's requests to
  waive those checks, as a tool's call is waited for (`202` with a `call_id`, then
  `GET tool_calls/<call_id>`): `refused`, each with the Conductor's words, and `unanswered`. The wait
  ends as the answer is recorded, never by reading the ticket again on a timer; a runner whose call a
  restart lost sends it again. `409` once the run ended.
- `GET path_unlocks`: the ticket's grants of protected paths now, read by the runner as each agent
  turn starts, so a grant any decision made since the run started reaches the next turn's session
  and prompt; Symphony unreachable leaves the grants the run has.
- When `tests_last_failures`, `tests_related`, `tests_wider` or `e2e_tests` fails and the base branch
  moved on GitHub since the run took it in, the runner MUST merge the base into the branch, install the
  dependencies again and give the failure to the agent with the files the merge brought in, before any step
  runs again, with a note on the ticket. A base that conflicts is left out, and the agent is told the files with the
  failure. A failure on a base that did not move goes to the agent.
- Before a step that checks the agent's work runs, the runner MUST settle two things, before any check:
  - What the push would refuse of the branch MUST go back to the agent at once, with a note on the ticket: a
    protected path the ticket has no grant to change, a line that looks like a secret (named by its file and
    number, never by what it holds), or a manifest Symphony's loader does not take, with the loader's problems. It
    is the push's own reading (`SymphonyElixir.AgentTools.PushContents`), and the push still makes it. A change to
    a protected path MUST be judged by the ticket's grants as they are at that moment, and one the work cannot do
    without is asked for as after a refused push: the agent's question, an option whose `unlocks` names the path.
    It counts as a refused push does: a third refusal, or the same one of the same head, ends the run failed.
  - The dependencies MUST be installed again when a file the install reads (a package manager's manifest or
    lockfile, but those the toolchain ignores) is not what it was as the run's last install ran, committed or not,
    and not otherwise (a merge of the base installs by itself, above). It is the setup step "Install dependencies" again. A failure goes to the agent with the
    end of its output, and the install is not tried again on the same files.
- `GET|POST git/*`: a smart-HTTP git server over Symphony's clone of the repository, so a sandbox
  holds no GitHub credential. Only the ref advertisement, a fetch and a push are served; a push MUST
  update only `refs/heads/<the spec's branch>`, never delete it, and MUST be a fast-forward. Symphony
  pushes the branch on to GitHub and opens the pull request. A push too large for one request goes in
  parts first, each to `refs/symphony/parts/<branch, hex>/<commit>` (made once, kept in Symphony's
  clone alone, deleted once the branch reaches GitHub, at the run's end and when the next run on the
  branch starts). A fetch first brings the branch in Symphony's clone, and the base branch, up to GitHub's. Before its push
  the runner settles the branch: files left uncommitted, and a conflict with GitHub's side of the
  branch, go back to the agent, named; GitHub's commits that merge cleanly are merged in; and a head
  the run's own check steps did not pass at (or have nothing to run at) goes through them again. A
  base branch that moved is merged in too, before a push that has something to push: only the steps
  whose inputs the merge changed run again, and a conflict goes to the run's agent in the same session,
  with the files named. After two of these the branch is pushed as it is. A
  push GitHub refuses carries GitHub's reason, and the same refusal of the same head twice ends the
  run failed.

Symphony being out of reach (its app restarts for an update, its tunnel or network is down) is never
the run's failure. An app update does not wait for runs on hosts: they go on through it, and
Symphony takes them back at its start, never beside a second run. Reports are resent until taken. Any
other call that gets no answer, or a gateway's (`502` to `599` with no error code of Symphony's, or its own
`503` `unavailable`), MUST be sent again, with a pause that grows to 30 seconds, for up to five minutes
(`RunApiClient.unreachable_wait_ms/0`), and a clone, fetch or push that failed meanwhile runs again
once Symphony answers. Past the five minutes:

- a turn that recorded no end is not counted as one that recorded none: the step's turn runs again once
  Symphony answers, and its prompt says why;
- when Symphony still does not answer, as a turn or the run's own steps end, or a step failed meanwhile, the run ends interrupted, never
  `failed`: its work is committed in its clone and saved once Symphony is back, and `run.finished` is
  `stopped` with `ended_because: "symphony_unreachable"` (the one cause a runner itself writes) and an
  `error` that says Symphony could not be reached and the agent did not fail. It counts as a run its
  host's restart cut off does (section 10.0): no failed try, no dispatch loop, and the next run starts at once
  and goes on at that step, in that session, on the same host;
- a passed run whose last save Symphony missed stays passed, and saves once Symphony is back.

A run a person or its host stops waits for none of this. While Symphony cannot read a run's token it answers
`503` `unavailable`, never `401`.

Every transfer between a host and Symphony stays under what Cloudflare passes, whatever the address:
a request body under 100 MB (reports carry an artifact of at most about 69 MB; the ledger tool's
files and each push at most 95 MB) and an answer that starts within 100 seconds (a forwarded tool
answers `202` after 60 s, a push sends git's empty side-band keep-alive every 20 s while GitHub takes
it, a fetch git's own every 5 s, the command stream an event every 15 s). The list is kept in
`SymphonyElixir.RemoteRuns.TransferLimits`.

#### 10.0.2 The coding runs' step list

A coding run follows Symphony's own step list (`SymphonyElixir.StepList`), the same for every
repository; no repository and no `symphony.yml` changes it (`phases` takes no coding kind). The
repository supplies only the commands, through its manifest's toolchain boxes. Implementation:
`prepare`, `code` (delegated), `fast_checks`, `plan_checks`, `types`, `build`, `tests_last_failures`,
`tests_changed`, `tests_related`, `tests_wider`, `e2e_tests` (only when a scenario has a run
line), `handoff` (delegated); every machine step returns to `code` on failure.
Rework reads the open findings first (`findings`) and enters at `code`, as Review Feedback does;
CI Fix enters at `fix`, runs `failed_check` before `tests_changed` and hands off with no plan check. The
`tests_related` and `tests_wider` of a Rework and of a CI Fix MUST end skipped, with the reason: CI runs them on
the pushed head. In a CI Fix sent for a merge conflict `tests_related` MUST run instead, for the files that conflicted: the ones that conflict
when git merges again the parents of each merge the branch made since the head the conflict was found on. When
they cannot be known (the branch was rebased, git cannot make a merge again, or no merge conflicted in a file still there), it MUST run
for every file the branch changes.
`failed_check` runs the test runners the manifest names for the failed check
(`ci[].test_runners`, read from the base branch's manifest): the test files the check's result names as failed, when it names
the file of every one and the workspace has them all, else all the tests of those runners; `tests_changed` MUST NOT run again
what passed there on the same commit. With no test runner named, it runs what the check's own
result names. A check it has no way to run, or whose test runner reaches no result, is left to CI: the step
passes with the reason and the push goes ahead. A run sent for a merge conflict, with no failed check, skips it.
A step bound to a box runs when an entry of that box applies to the changed files; a box the
manifest leaves empty ends its step as empty, never as passed or skipped. The runner walks the list
with the same walker as the Mac's kinds (`SymphonyElixir.PhaseSteps`), recording through the Run
API, and starts where the ticket's last run stopped or at a step a gone run's answered question
names.

A machine step that fails goes back to its agent step. When that step then changes nothing the machine
step reads (the same files, uncommitted ones included, and the same services started; or, from one clean
head to the next, no file among its inputs) and it fails again, the run MUST end `failed` there, its error
naming the step, how it failed and the reason the agent recorded, and the ticket goes where a failed run
goes. A person's answer starts the count again. Two kinds of step are not held to this. The findings step and
the plan's checks step read the ticket, not files: the agent settles them with a record (a finding resolved, a check
proved or its waiver asked for) and no file changed, so unchanged files say nothing of them; refused checks have a
limit of their own, which asks the person. An agent step that records `failed` and returns to an earlier step
(`returns_to`) is that agent's own decision, read no inputs, and has no limit.

`fast_checks` MUST apply what the manifest's own fixes (`fix`) can settle before it fails: when a check finds something it
runs them, commits the files they rewrote on the run's branch, names those files on its `step.completed`
(`signal_details.formatted_files`) and checks again. The steps after it MUST run on that commit. A file that had
uncommitted changes before, or any file when those cannot be read, MUST NOT be committed. What the fixes rewrote MUST be on
the ticket's record, each file with a digest, before the commit, and a resumed step MUST commit exactly the recorded files that
still hold it. Only what is left goes back to the agent step.

The answer to an agent's `step.completed` that ends `code` as `passed` or `skipped` MUST name the plan's `test` checks that are
open with no waiver asked for, in the words the plan's checks step uses, and MUST NOT be refused for them.

A command of a static check that ends non-zero MUST fail its step, also when it printed nothing: its finding then
says "`<name>` ended with status <n> and printed nothing". One that printed lines no reader finds a finding in is one
finding holding those lines, never one per line.

The related tests step whose newest pass on the ticket's branch, by the same commands and on a clean head, is of an earlier head
MUST run only for the files changed since that head, and MUST be `skipped` when no test relates to them, unless the
branch stands on another commit of the base branch since or an input every step reads changed: then it runs for every changed file.

A machine step whose last run in the same run, of the same commands, passed on an earlier clean
head MUST NOT run again when none of the files changed since that head is one of its inputs: it is
`skipped`, with a reason naming the pass ("passed on these inputs at <head>; nothing it reads changed
since"). Its inputs come from the manifest (`SymphonyElixir.StepList.Inputs`): the manifest, any
lockfile and any tool versions file for every step; for a box step, the files its entries' globs
name (`files`, `test_files`, `when`), every file directly in an entry's `dir` (its configuration,
which a tool reads where it runs) and, for an entry whose scope the manifest does not state (a
check's `files` state it only when its command is given them, `{files}` or `{sources}`), every
file under its `dir` but an end-to-end suite's own files (`scenarios[].test_files`); no file
the toolchain ignores; for
`e2e_tests`, the dirs of the scenarios whose suites it runs. A step whose inputs no file states
(`tests_last_failures`, Symphony's own steps) always runs, as does a step whose last end since is a
failure or a pause (a person's "Run it again"). An end-to-end suite's own files are no source of
the related tests tier.

### 10.1 Launch Contract

Subprocess launch parameters:

- Command: the run's resolved command (the run kind's own `command`, else
  `execution.harnesses.<harness>.command`)
- Working directory: workspace path
- Transport/framing: the protocol transport required by the configured adapter

A local agent subprocess SHOULD start at a lower CPU scheduling priority than Symphony (the Elixir
implementation launches it through `nice -n 10`), so that it and everything it starts, which
inherit that priority, cannot starve Symphony, QA passes or other runs on a shared host. When the OS
refuses to lower the priority, the implementation SHOULD start the agent unchanged and log it. Each
launch is logged with the agent's pid, command and run id.

An agent subprocess MUST NOT outlive its session or the Symphony process. When the subprocess's
transport closes, or Symphony stops (for example on SIGTERM), the implementation SHOULD send SIGTERM
to the subprocess's process group and SIGKILL after a short grace period. Closing stdin alone is not
enough: an agent may ignore EOF.

A SIGKILL or crash of Symphony skips that cleanup, so the implementation SHOULD record each agent's
process group id, its leader's start time, and its workspace durably. On startup, before
dispatching, it SHOULD stop recorded groups whose leader still has the recorded start time, MUST NOT
signal a pid whose start time differs (the pid was reused), and SHOULD NOT dispatch issues in the
workspace of a group it cannot confirm stopped until that group is gone, logging why.

Each run on the local host SHOULD get a private temp folder of its own, named so that concurrent
runs never share one (the Elixir implementation uses `/tmp/symphony-run-<hash of the workspace>`),
passed to a Claude agent as `CLAUDE_CODE_TMPDIR` and to a Codex agent as `TMPDIR` and writable in
its sandbox. It SHOULD be removed when the run succeeds and MAY be kept for debugging when it fails.

A process an agent detaches (`&` with `nohup`, `setsid`, a double fork) leaves that group. When a
run on the local host ends, after the `after_run` hook, the implementation SHOULD stop every process
whose working directory, or a path on its command line, is under the run's workspace, its temp
folder or the agent's temporary task directory (Claude Code: `/tmp/claude-<uid>/<workspace path, non-alphanumerics as
->`), SIGTERM then SIGKILL, and log each one with its pid, command and CPU time. It MUST NOT signal
itself or a process it started and still runs.

Notes:

- The Elixir implementation requires a harness and a command for every run kind; nothing is
  built in (Section 5.4.8c).
- Codex local launch invokes `bash -lc <command>` in the workspace. When
  `execution.permissions.outer_sandbox.kind: srt`, the local command is wrapped as
  `<srt command> --settings <temporary-settings.json> sh -c <prelude-and-command>` and
  launched with `bash --noprofile --norc -c` so operator shell startup files are not read under SRT.
  The SRT prelude rewrites localhost HTTP(S) proxy environment values to `127.0.0.1` and sets
  `SSL_CERT_FILE=/etc/ssl/cert.pem` only when the variable is unset. Codex remote launch runs the
  configured command after `cd <workspace>` over SSH stdio.
- Codex local SRT launch prefers the managed Unix socket for Symphony's implicit MCP server and
  writes that per-session socket directory into SRT `network.allowUnixSockets`. The MCP server
  remains token-authenticated.
- Codex local launch prefers a managed Unix socket for Symphony's implicit MCP server. If the OS
  denies managed Unix socket binding with `EPERM`, the implementation falls back to a random
  `127.0.0.1` TCP listener. Explicit Unix socket paths remain strict and surface the bind error.
- Managed MCP socket dirs are created under `SYMPHONY_MCP_SOCKET_ROOT` when set, otherwise under
  `/tmp` when it is writable, otherwise under the system temp dir (`TMPDIR`). A socket path that
  would exceed the 104-byte `sun_path` limit uses a short hash of the session ID as its dir name.
- The implicit MCP server logs transport/framing failures with method, tool, request ID, payload
  byte size, MCP session ID, and transport when available. Malformed newline-delimited JSON returns
  a structured JSON-RPC parse error when the request ID can be recovered, and response-send failures
  are logged instead of silently closing the connection.
- A connection serves one request at a time. A call of one of Symphony's own tools (`linear_*`,
  `github_*`) that runs longer than `execution.timeouts.mcp_tool_ms` (10 minutes by default; unset, the
  `:mcp_tool_timeout_ms` application env applies first) is
  stopped and answered with a `tool_timeout` tool error, so later calls on the connection are not
  held behind it. QA tools keep their drivers' own timeouts. While a tool runs, the server still
  reads the connection: a `notifications/cancelled` for the call stops the tool at once and leaves
  the call unanswered, and a closed connection stops the tool too. A cancel for a call that already
  finished changes nothing, and other requests sent meanwhile are answered after the call.
- The implicit MCP server tells the orchestrator as each tool call starts (tool name, start time,
  and the deadline its timeout sets) and ends, so the run's `pending_tool_calls` stay current.
- Codex launch preserves the configured command while injecting `--config` overrides for
  `default_permissions="workspace_write"` and the generated `permissions.workspace_write.*`
  profile. Runtime launch paths render workspace-local filesystem entries with the validated
  workspace path so current Codex versions do not have to rely on the legacy `:project_roots`
  placeholder key, which current Codex CLI versions silently ignore.
  Existing user-provided Codex args before `app-server`, such as `model_reasoning_effort`, remain
  present.
- Claude local launch parses the command with shell-like word splitting and runs Claude with
  `--verbose --output-format stream-json --print`, feeding prompt input over stdin from a private
  temporary file. Claude remote launch streams the prompt over SSH stdin into a remote `0600`
  temporary file before running the equivalent escaped shell command.
- Claude local launch passes `--exclude-dynamic-system-prompt-sections`, and, for a prompt in two
  parts (Section 5.5), writes the first part to a `0600` file beside the prompt file and passes it
  with `--append-system-prompt-file`; only the second part goes to stdin. Only the file's path is
  in argv, and the file is removed after the turn with the prompt file. A resumed conversation
  keeps the system prompt its first turn recorded. Claude remote launch sends the two parts as one
  text on stdin.
- A Conductor turn's prompt is in two parts too: its instructions, then the facts. Every Conductor
  turn but Grooming starts Claude with `--tools "" --disable-slash-commands` and no plugin, so it
  carries no listing of built-in tools or skills; it keeps Symphony's own read-only tools (the MCP
  config), which read the ticket's record. Grooming keeps Claude's read-only tools, to read the code.
- Claude prompt text MUST NOT be embedded in local process argv or remote SSH argv. The Elixir
  adapter writes a local prompt file with directory mode `0700` and file mode `0600`, redirects it
  to stdin, and removes it after the turn; remote launch uses stdin to create a remote `0600`
  prompt file and cleans it up with a trap.
- OpenCode launch appends `run --standalone --archived --auto --format json`, `--model
  <provider>/<model>` and, for a turn after the first, `--session <id>` to the command, and feeds
  the prompt over stdin from a file in the session's folder.
- OpenCode has no sandbox of its own, so every turn MUST run inside Symphony's: the confinement
  the verification dev server's build uses (Seatbelt on macOS, bwrap on Linux). The turn can write
  the workspace and the session's own folder only, cannot read the host's credential stores, and
  reaches the network only through a loopback egress proxy that tunnels to the allowed hosts:
  OpenCode's own, Symphony's built-in dependency hosts and
  `execution.permissions.network.allowed_domains`, less `denied_domains`.
- An OpenCode session has a home of its own (config, data, state and cache under the session
  folder), so the operator's OpenCode config, sign-ins and MCP servers never reach a run. Its
  config holds Symphony's tools as an MCP server and the servers `execution.mcp` declares for this
  harness. The provider's key is read from Symphony's environment at each launch and reaches the
  process through its env only.
- OpenCode runs start on the local host only; a run given a remote worker fails to start.
- Approval policy, sandbox policy, cwd, prompt input, and OPTIONAL tool declarations are supplied
  using fields supported by the configured adapter.
- The Codex adapter opts out of `turn/diff/updated`,
  `item/commandExecution/outputDelta`, and `item/fileChange/outputDelta` notifications during
  initialize so broad aggregated diffs and streaming command/file output do not overload the
  app-server stdio stream. Executor sessions also opt out of `item/agentMessage/delta`; read-only
  reviewer sessions keep those deltas enabled because Codex reviewer JSON may only be available
  through streamed text. Codex launches also receive `tool_output_token_limit=4096` so completed
  command lifecycle payloads do not echo broad command output back into the app-server stream.
  Terminal `item/completed` notifications remain enabled for command tracking, but known noisy
  string fields are compacted before forwarding to Symphony's transcript/audit pipeline. Linear
  comment create/update dynamic tools return compact acknowledgements instead of echoing full
  comment bodies back into the Codex app-server stream.

Elixir evidence: `lib/symphony_elixir/codex/app_server.ex`,
`lib/symphony_elixir/claude_code/app_server.ex`,
`test/symphony_elixir/app_server_test.exs`,
`test/symphony_elixir/core_test.exs`,
`test/symphony_elixir/claude_code/app_server_test.exs`, and
`test/symphony_elixir/ssh_test.exs`.

RECOMMENDED additional process settings:

- Max line size: 10 MB (for safe buffering)

### 10.2 Session Startup Responsibilities

Codex reference: https://developers.openai.com/codex/app-server/

Startup MUST follow the configured adapter contract. Symphony additionally requires the client to:

- Start the agent process in the per-issue workspace.
- Initialize the agent session using the configured adapter protocol when that adapter has a
  separate session startup phase.
- Create or resume a coding-agent thread according to the targeted protocol when the adapter
  supports persistent threads.
- Supply the absolute per-issue workspace path as the thread/turn working directory wherever the
  targeted protocol accepts cwd.
- Start the first turn with the rendered issue prompt.
- If the rendered first-turn prompt exceeds an implementation-defined safe transport size, the
  implementation MAY send a compact bootstrap prompt that preserves hard security instructions,
  references the current issue identifier, and instructs the agent to fetch issue description and
  comments through scoped tracker tools before planning. The compact prompt MUST keep the dispatch
  context that triggered the run (reviewer comments, CI failure details, or PR conflict metadata),
  truncating bulky payloads such as CI log excerpts instead of dropping them.
- Before the first issue-mode turn, the runtime MUST perform deterministic tracker bootstrap outside
  the model turn: move `Todo` issues to `In Progress`. The runtime MUST NOT create, read or rewrite a
  progress comment on the issue: the ticket's record is where a run's steps,
  proofs and notes live.
- Start later in-worker continuation turns on the same live thread when the configured adapter
  exposes persistent thread/session context. Adapters without persistent continuation support SHOULD
  send continuation guidance and rely on workspace state, the ticket's record and tracker state instead of assuming
  model-thread history is available.
- Supply the implementation's documented approval and sandbox policy using fields supported by the
  targeted protocol.
- Include issue-identifying metadata, such as `<issue.identifier>: <issue.title>`, when the targeted
  protocol supports turn or session titles.
- Advertise implemented client-side tools using the targeted protocol.

Session identifiers:

- Codex: extract `thread_id` from the thread identity and `turn_id` from each turn identity, then
  emit `session_id = "<thread_id>-<turn_id>"`.
- Claude: extract `session_id` from the stream-json `system` event when present.
- Reuse persistent thread/session context for continuation turns when the adapter supports it.

Current Elixir adapter behavior:

- Codex starts one app-server thread per worker run and reuses that thread for continuation turns
  until the worker run ends.
- Claude Code is launched as a CLI stream-json `--print` turn with prompt input on stdin. The current
  adapter does not pass a Symphony-managed resume/thread id between continuation turns, so
  continuation quality depends on workspace state, the ticket's record, tracker state, and the
  continuation prompt.

### 10.3 Streaming Turn Processing

The client processes agent updates according to the configured adapter protocol until the active
turn terminates.

Completion conditions:

- Targeted-protocol turn completion signal -> success
- Targeted-protocol turn failure signal -> failure
- Targeted-protocol turn cancellation signal -> failure
- turn timeout (`turn_timeout_ms`) -> failure
- repeated identical failed Codex tool/command execution threshold -> terminal human-attention block
- subprocess exit -> failure

Continuation processing:

- If the worker decides to continue after a successful turn, it SHOULD start another turn using the
  configured adapter.
- Adapters with persistent app-server sessions SHOULD keep the subprocess alive across continuation
  turns and stop it only when the worker run is ending.

Transport handling requirements:

- Follow the transport and framing rules of the configured adapter.
- For stdio-based transports, keep protocol stdout draining separate from event processing, and
  keep both separate from diagnostic stderr handling unless the targeted protocol specifies
  otherwise.

### 10.4 Emitted Runtime Events (Upstream to Orchestrator)

The agent adapter emits structured events to the orchestrator callback. Each event SHOULD
include:

- `event` (enum/string)
- `timestamp` (UTC timestamp)
- `codex_app_server_pid` (if available)
- OPTIONAL `usage` map (token counts)
- payload fields as needed

Important emitted events include, for example:

- `session_started`
- `startup_failed`
- `turn_completed`
- `turn_failed`
- `turn_cancelled`
- `turn_ended_with_error`
- `turn_input_required`
- `approval_auto_approved`
- `unsupported_tool_call`
- `notification`
- `other_message`
- `malformed`

### 10.5 Approval, Tool Calls, and User Input Policy

Approval, sandbox, and user-input behavior is implementation-defined.

Policy requirements:

- Each implementation MUST document its chosen approval, sandbox, and operator-confirmation
  posture.
- Approval requests and user-input-required events MUST NOT leave a run stalled indefinitely. An
  implementation MAY either satisfy them, surface them to an operator, auto-resolve them, or
  fail the run according to its documented policy.

Example high-trust behavior:

- Auto-approve command execution approvals for the session.
- Auto-approve file-change approvals for the session.
- Treat user-input-required turns as hard failure.

Unsupported dynamic tool calls:

- Supported dynamic tool calls that are explicitly implemented and advertised by the runtime SHOULD
  be handled according to their extension contract.
- If the agent requests a dynamic tool call that is not supported, return a tool failure response
  using the targeted protocol and continue the session.
- This prevents the session from stalling on unsupported tool execution paths.

Optional client-side tool extension:

- An implementation MAY expose a limited set of client-side tools to the agent session.
- Current standardized optional tools: scoped Linear tools whose protocol-facing names match
  `^[a-zA-Z0-9_-]+$`, such as `linear_update_state`, `linear_add_comment`, and
  `linear_create_subissue`, and scoped GitHub tools such as `github_get_pull_request`,
  `github_fetch_origin`, `github_sync_base`, `github_push_branch`, `github_merge_pull_request`,
  `github_ci_log` and `github_ci_runs`.
- If implemented, supported tools SHOULD be advertised to the agent session during startup using the
  protocol mechanism supported by the configured adapter.
- Unsupported tool names SHOULD still return a failure result using the targeted protocol and
  continue the session.

Scoped Linear tool extension contract:

- Purpose: expose narrow, current-issue Linear writes, and reads of what Symphony's record does not
  hold (the documents a ticket's runs created), using Symphony's configured tracker auth for the
  current session. What the record holds (the ticket's state, phase, ask, plan, checks, comments,
  sub-tickets, dependencies, decisions and pull request) an agent reads through Symphony's own
  tools (`ticket_plan`, `ticket_events`, `ticket_repo`).
- Availability: only meaningful when `issues.provider == "linear"` and valid Linear auth is configured.
- Tool names MUST be safe for the targeted protocol's tool-name schema; dotted names such as
  `linear.update_state` MUST NOT be advertised to Codex Responses API sessions.
- Tools MUST be scoped server-side to the current issue; prompt-supplied issue id arguments MUST be
  rejected.
- Suggested baseline tools: `linear_update_state`, `linear_add_comment`, `linear_update_comment`, `linear_delete_comment`,
  `linear_write_review_brief`,
  `linear_attach_url`, `linear_attach_file`, `linear_create_subissue`,
  `linear_add_blocked_by`, `linear_create_project_update`, `linear_create_document`,
  `linear_update_document`, `linear_get_document`, `linear_update_issue_summary`,
  `linear_record_walkthrough_proofs`, `linear_request_human_action`, and
  `linear_withdraw_human_action`.
- `linear_add_comment` MAY take a `parent_id` naming a comment on the current issue; the comment is
  then posted as a reply under it.
- `linear_write_review_brief` MUST accept only a non-blank `body`. The first call for a ticket creates
  its review brief comment; every later call, from any run of the ticket, MUST edit that comment in
  place. Which comment it is MUST come from Symphony's record of the ticket, where the comment's id is
  stored before the comment is created, never from Linear's text or the agent; a stored comment
  Linear no longer has is replaced by a new one. The body MUST pass the same checks as a comment's.
  The tool also points the summary block's review brief link at the comment, and returns the
  comment's `url` and whether it was `created` or `edited`.
- What `linear_write_review_brief` and `linear_update_issue_summary` write MUST NOT be lost while Linear
  can't be reached, or while the ticket's Linear issue is not created yet: the record keeps the text
  with a mark (`pending_projection`), the tool answers `result: kept`, and the repository poll writes
  it once Linear answers. What Linear refuses is an error the agent reads.
- No Linear tool an agent is given MUST return or change the title or description of a filed
  ticket, at any depth of a response. A run reads its ticket's ask and plan from Symphony's record (`ticket_plan`).
  `linear_create_subissue` is the one tool taking a ticket title and description, for the ticket it
  creates; `linear_update_issue_summary` writes only Symphony's summary block and returns no
  description text.
- Reads whose text reaches the agent (`linear_get_document`) SHOULD ask Linear for pre-signed
  upload URLs with the `public-file-urls-expire-in` header, so the agent can download attached
  images and files from `uploads.linear.app` without a Linear credential. The Elixir
  implementation signs for six hours, re-signs on every read, and lists `uploads.linear.app` in the
  built-in network allowlist. Polls and writes stay unsigned, so Symphony never writes a signed URL
  back into Linear.
- `linear_update_state` MUST refuse `Merging` as a target, whether given by name or by state id,
  with an error saying a human has to approve. Moving an issue to `Merging` is how a human approves
  a merge (see `github_merge_pull_request`), so an agent cannot approve its own merge. Humans keep
  setting `Merging` from Linear. Other transitions are unaffected.
- `linear_create_subissue` MUST only create a child of the current issue: same team and project,
  parent set to the current issue, and the current issue's assignee, all resolved server-side. It
  MUST accept only `title`, `description`, an optional `priority`, and an optional `blocked_by`
  list of issue identifiers, and MUST reject team, project, parent, assignee, and state arguments.
  Each `blocked_by` identifier MUST name a sub-issue of the current issue (an existing child, or
  one the run created earlier); otherwise the call MUST fail with an explicit error before the
  issue is created. The new issue MUST be created in Symphony's record first, through the same
  creation path as the control API's ticket creation, with a Symphony identifier, the current issue
  as its parent and the accepted identifiers as stored `done` dependencies written in the same
  store transaction; its tracker issue is created from the record afterwards, so a tracker that
  fails or is slow never fails the call, and no tracker link is written. Without a `priority`, the
  new issue MUST inherit the current issue's priority. It MUST start in `Todo` whatever the current
  issue is, a plan parent (the `plan` or `breakdown` label) included: no filed issue starts in
  `Backlog`, and the dependency gate holds it until its `blocked_by` siblings are done. When the
  current issue is not a plan parent, the current issue MUST get a stored `done` dependency on the
  new one, so the split-off work lands first and the current issue continues once it is done, with
  no person promoting or linking anything; a dependency the store refuses MUST fail with an explicit
  error naming the created issue, so the run can add it with `linear_add_blocked_by`. Title and
  description MUST pass the same secret scan as comments before anything is created. Creation MUST NOT be capped per run; a title matching
  (ignoring case and spacing) one the run already filed under the same parent MUST be refused with an
  explicit error naming the earlier sub-issue's identifier, and creation MUST be refused when the
  run has no state to check against.
  The read-only reviewer scope MUST NOT advertise or execute it.
- `linear_add_blocked_by` MUST only add dependencies to the current issue: it accepts only a
  non-empty `blocked_by` list of issue identifiers and stores one `done` dependency of the current
  issue on each; it writes no tracker link. Every identifier MUST be looked up among the issues
  Symphony tracks before any dependency is stored; an unknown identifier or the current issue itself
  MUST fail with an explicit error and store nothing, and an issue the current one is a sub-issue of
  MUST be refused with the reason. A final
  verification uses it to wait on its gaps in `Todo`. The read-only reviewer scope MUST NOT
  advertise or execute it.
- `linear_create_project_update` MUST only post to the current issue's project, resolved
  server-side, and MUST accept only `body` and an optional `health` (`onTrack`, `atRisk`,
  `offTrack`). It MUST fail with an explicit error when the current issue has no project. The body
  MUST pass the same secret scan as comments before any Linear call. Posting MUST be capped per run
  (the Elixir cap is 1) and refused when the run has no state to count against. The read-only
  reviewer scope MUST NOT advertise or execute it.
- `linear_create_document` MUST only create a document in the current issue's project, resolved
  server-side, and MUST accept only `title` and `content`. The document's title MUST be
  `<identifier> · <title>`, and its URL MUST be attached to the current issue with an attachment
  that marks it as created for the issue (the Elixir implementation puts the document id in the
  attachment's `metadata.symphonyDocumentId`, which a person cannot set from Linear's UI). It MUST
  fail with an explicit error naming the gap when the current issue has no project. Title and
  content MUST pass the same secret scan as comments before any Linear call. Creation MUST be
  capped per run (the Elixir cap is 10) and refused when the run has no state to count against.
  When the attachment fails after the document exists, the error MUST name the document so it can
  be attached by hand.
- `linear_update_document` and `linear_get_document` MUST only act on documents the current
  issue's runs created: one the run created, or one an attachment on the current issue marks as
  created for it. Any other document id MUST fail with an explicit error before the document is
  read or written. `linear_update_document` accepts `document_id`, the whole new `content` and an
  optional `title` (which keeps the identifier prefix); content and title MUST pass the same secret
  scan as comments, and content carrying Symphony's truncation marker MUST be refused.
  `linear_get_document` without `document_id` lists the issue's documents (id, title, url); with
  one it returns the document with its content secret-redacted and wrapped in prompt-safety
  boundary tags like comments. `linear_get_document` is read-only and available to the read-only
  reviewer and QA scopes; the read-only reviewer scope MUST NOT advertise or execute the other two.
  In the QA scope alone (a QA pass and an epic review), `linear_get_document` MUST also list and
  read the documents the parent issue's runs created (marked by the parent's attachments, listed
  apart from the issue's own); `linear_update_document` still MUST refuse them.
- `linear_update_issue_summary` is the only tool that writes the current issue's description.
  On a ticket with a plan, `linear_record_walkthrough_proofs` takes the id of a check of the plan as
  each proof's `step`, reads nothing from Linear, and MUST record one `check.proved` (`by: test`) per
  proof; it MUST refuse a check the plan lacks or proves by QA (a `qa_step` or `design_match` check) or by Symphony's own search (a `removed` check).
  Otherwise `linear_record_walkthrough_proofs` accepts only `proofs`, a list of a step number and its `tests` (each a `file` and a `name`) or one `test` as a text; it
  MUST read the description, check each proof against its `## User walkthrough`, and record one
  `evidence` event per step on the ticket's history with `proof` (the step and its tests), leaving the
  description unchanged. It MUST refuse, with nothing recorded, a `test` holding a ` › ` or ` > `
  separator (a check name), `QA`, a step the walkthrough lacks, a step its author ended with
  `Proved by: QA`, and a test that fails the comments' secret scan; the read-only reviewer and QA
  scopes MUST NOT advertise or execute it. The QA journey, the proved steps a QA pass hands on and
  the QA selection MUST read a step's proof from the recorded `evidence` events only, the latest
  event of a step winning, and never from the description.
  The description's `Proved by:` lines MUST be a projection of those events, rendered between
  `<!-- symphony:proofs:start -->` and `<!-- symphony:proofs:end -->` at the end of the walkthrough in
  the pause projector's description pass, the walkthrough ending at the next heading or at a line
  opening with a Symphony marker, and never inside another Symphony block. A run's `step.*` events MUST NOT be
  projected into a Linear comment; the summary block's changelog
  MUST carry a line per `attempt.pushed` and `verdict.recorded` event, written when the event is
  recorded. `linear_update_issue_summary`
  MUST only write the Symphony summary block between `<!-- symphony:summary:start -->` and
  `<!-- symphony:summary:end -->`. It accepts only a one-line `status`, an optional `links` object
  (`artifacts`, a list of `label` and `url`; URLs MUST be http(s)) and a one-line `changelog_entry`; every field MUST pass the same
  secret scan as comments before any Linear call. It MUST read the description right before
  writing and leave every byte outside the block unchanged, appending the block at the end when the
  description has none; a start marker without an end marker MUST be refused with nothing written.
  The block renders a `Symphony summary` heading with the status, the link to the review brief the
  ticket's record holds, the
  artifacts and a changelog of dated entries, newest first: each call replaces the status and links
  and prepends one entry dated with the UTC date, and the changelog MUST be capped (the Elixir cap
  is 20, older entries trimmed). Every reader of an issue description that reaches an agent (the
  issue context in the prompt, the review and QA
  prompts, and the acceptance criteria and walkthrough parsers) MUST strip the block, so an agent
  never reads its own summary as requirements. The read-only reviewer and QA scopes MUST NOT
  advertise or execute it.
- `linear_request_human_action` MUST only act on the current issue and MUST accept only `title`,
  `why`, a `decision`, an optional `unblocks` and an optional `if_unanswered` (what waits or
  repeats until someone answers). The `decision` holds one non-blank `question`, 2 to 4 `options`,
  each with a non-blank `label` and `effect` and up to three `tradeoffs` (`kind` `good`, `cost` or
  `risk`, and a non-blank `text`), exactly one of them `recommended`, and an optional
  `recommendation_reason`; a request without it, or with fewer than 2 options, MUST be
  refused with an error that says so. A person only gets decisions: a check an agent can't run
  belongs to CI or a QA playbook instead. Every field MUST pass the
  same secret scan as comments before any Linear call, and MUST be refused when it holds code the
  Director doesn't read (`docs/standards/decision-writing.md`): backticks, `{%` or `%}`, a path or a
  file name with an extension, a 7 to 40 character hex run with a digit and a letter, or an
  `auto/` or `origin/` branch. The error names each token and its field; ticket identifiers and PR
  numbers (`PR #448`) pass. It posts a
  `## Decision needed: <title>` comment (the question, the why, `**If unanswered:**`, then the
  numbered options with the recommended one marked and each option's trade-offs indented under it
  as `- Good:`, `- Cost:` or `- Risk:` lines, then `**Why recommended:**`, and no steps) that Symphony's human-action project updates list, and
  those updates still read a hand-written `## Action needed: <title>` comment. It MUST NOT move the
  current issue: it sets the `Needs Decision` hold, which pauses the issue in its phase, and adds
  no label of its own. The request stays open until a person answers it (a reply under it, or the
  Inbox's Decide) or it is withdrawn. A request with the same title still open on the issue MUST
  NOT be posted again. A request whose title or question a person already answered (the Decisions
  section, or an answered request under the issue) MUST NOT be posted: the result carries the
  recorded answer, which the run applies. Requests
  MUST be capped per run (the Elixir cap is 5) and refused when the run has no state to count
  against, or when the issue's repository turned human actions off. A request refused for the cap is
  recorded on the ticket as `question.not_asked` with its title and question, asks nothing and pauses
  nothing. The read-only reviewer scope
  MUST NOT advertise or execute it.
- `linear_withdraw_human_action` MUST only act on the current issue and MUST accept only a
  non-blank `reason` and an optional `title`. The reason MUST pass the same secret scan as comments
  before any Linear call. It replies `## Action withdrawn` with the reason under each open request
  on the issue (only the one whose title matches, when `title` is given). Once no open request is
  left, the `Needs Decision` hold clears, so the issue continues where it stopped. A request with such a reply MUST NOT be listed in a human-action project update, and MUST NOT block a new request with the same title. With no
  open request to withdraw it MUST change nothing. The read-only reviewer scope MUST NOT advertise
  or execute it.
- The standardized Linear tool surface does not include an assignee mutation tool. Implementations
  MUST NOT advertise removed legacy names such as `linear_set_assignee`.
- Linear read tools SHOULD wrap issue/comment fields in prompt-safety boundary tags before
  returning them to the agent. Comment bodies SHOULD be scanned for high-confidence secret patterns
  and redacted before wrapping.
- `linear_attach_file` uploads MUST be private by default. A prompt-facing public upload option, if
  exposed, MUST be explicit and documented as producing a world-readable CDN URL.
- Public `linear_attach_file` uploads MUST be restricted to configured safe extensions; the Elixir
  default is `.png`, `.jpg`, `.jpeg`, `.gif`, `.webp`, `.svg`, and `.pdf`.
- `linear_attach_file` MUST only read regular files inside the current workspace, reject
  secret-bearing file contents/titles before upload, and reject sensitive basenames such as `.env*`,
  `*.pem`, and `*.key` even for private uploads.
- `linear_attach_url` MUST restrict attachment URLs to configured exact HTTP(S) hosts; the Elixir
  default host allowlist is `github.com`.
- Reuse the configured Linear endpoint and auth from the active Symphony workflow/runtime config.
- Tool result semantics:
  - successful operation -> `success=true`
  - invalid input, missing auth, or transport failure -> `success=false` with an error payload
- Return the operation response or error payload as structured tool output that the model can inspect
  in-session.

Elixir evidence: `lib/symphony_elixir/agent_tools/linear.ex`,
`lib/symphony_elixir/mcp_server.ex`,
`test/symphony_elixir/agent_tools_linear_test.exs`, and
`test/symphony_elixir/mcp_server_test.exs`.

Scoped GitHub tool extension contract:

- Purpose: expose narrow, current-workspace GitHub and Git operations without
  giving the agent direct access to host GitHub or SSH credential files.
- Tools MUST derive repository, branch, remote, and PR scope server-side from
  the Symphony session context; prompt-supplied repo, branch, remote, ref, or
  refspec arguments MUST be rejected.
- `github_fetch_origin`, if exposed, MUST fetch only the verified `origin`
  remote for the current workspace and MUST NOT accept prompt-supplied refspecs
  or remote names.
- `github_sync_base`, if exposed, MUST fetch the verified `origin`, then merge
  only the repository's base branch (the configured `base_branch`, else the
  remote's `HEAD` branch) into the checked-out workspace branch, after
  fast-forwarding to that branch's `origin` copy when it is ahead. It runs
  outside the agent sandbox so the merge can update write-protected workspace
  paths; it MUST run with repo hooks off, MUST NOT create the merge commit (the
  agent commits or resolves conflicts in its sandbox), and MUST refuse a branch
  whose own changes since the merge-base touch a write-protected path.
- `github_push_branch`, if exposed, MUST refuse a push whose branch changes a
  write-protected workspace path itself, except files identical to the
  branch's `origin` copy.
  It MUST also refuse a push whose branch adds a line matching a secret pattern
  since it left the base branch, and name each such line by its file and number,
  never by what it holds. A remote run's push through Symphony's git
  endpoint passes the same guards before Symphony pushes it to GitHub, except
  that its push check is proved from the run's recorded check steps
  (`fast_checks`, and `types` when the run has it, passed at the pushed head),
  never from a file in the clone; a refused one is undone in Symphony's clone
  and refused to the run's git client with the reason. The endpoint serves
  fetches at git protocol v0 or v1 only.
- For both, a write-protected path includes the files a symlink inside one
  points at (`.agents/skills/pull -> ../../priv/skills/pull` protects
  `priv/skills/pull`). Both MUST read the base and branch heads from the remote
  (`git ls-remote`), not from local remote-tracking refs, which the agent can
  rewrite.
- These checks bind only the scoped tools. A `git push` from the agent's shell
  skips them, and what it pushed then counts as the branch's `origin` copy.
  CI SHOULD therefore fail a pull request from a Symphony branch whose own
  commits since the merge-base with the base branch change a write-protected
  path (Symphony's `protected-paths-check` workflow runs
  `mix protected_paths.check`), unless a person with write access other than
  the pull request's author waives it.
- A tool that fails MUST answer a named `code` and a `message` in plain words, never a term of the
  implementation, the command it ran or the text the agent sent. For a failed `gh` or git command the
  message MUST carry what GitHub or git said and how the command ended.
- A tool whose own code failed MUST answer that Symphony failed, with the tool's name and a reference
  that the log line holding the error also carries.
- When GitHub refuses to open a pull request, `github_create_pull_request`, if exposed, MUST say so with
  its own code when, read from GitHub, the branch's pull request is already open (with its URL,
  recording no handoff), the branch is not on GitHub, or the branch has no commits its base lacks; for
  these two it MUST name how the run's branch is pushed. It MUST also say so when the branch is the base
  branch itself.
- `github_merge_pull_request`, if exposed, MUST merge only the current
  workspace branch's pull request, MUST refuse unless the current issue is in
  the human-approved `Merging` state, MUST refuse while any check is failing or
  pending (only the checks the base branch requires, when it requires any; see the CI poller's
  landing read), and MUST pin the merge to the head commit whose checks were read.
- `github_ci_log`, if exposed, MUST read only the session's `origin` repository: it takes one of a
  workflow run id (and `attempt`), a job id (and `from_line`) or a pull request number (and
  `failed_only`, default true), MUST refuse
  a run or job whose URL is not that repository's, and with `failed_only` MUST refuse a job that did
  not fail. It MUST read a job's log by the job's id from the jobs API, since a job belongs to one
  attempt of its run and `gh run view --job` reads the latest attempt's. A run with several attempts
  is read at the one asked for, else with `failed_only` at the newest that failed, else at the latest,
  and the answer MUST name that attempt and the others with their conclusions. It returns each job's
  failed steps, its check annotations, for a job that ran on one of Symphony's own runners what Symphony knows
  of that runner (`runner`: what the job shares with others, how full its Docker disk got, whether the job
  failed for its runner), and its log, bounded: at most 400 lines per job, each line
  clipped, 40,000 characters of logs in an answer and at most 10 jobs, counting the rest. A longer log
  is its end, or the lines from `from_line` on, and MUST say which lines those are and how to read
  the others. A read GitHub refuses MUST carry how `gh` ended and what GitHub said, never a status alone.
  `github_get_failed_run_log`, if exposed, MUST be this read for the latest failing run among the
  session's pull request's checks, never one that picks the attempt another way. Symphony's own reads
  of a failed log (a red pull request's for its CI Fix run and the same-failure streak, its base's to
  compare them, a base branch workflow's for a missing secret) MUST be this read too, by the job id of
  the failed check, or by the run's id and the attempt that was seen red. With
  `failed_only`, the log MUST be the failed steps' own
  lines, cut out by the steps' start and end times, even when later
  steps of the job printed more; when they cannot be told apart, the job MUST say so and name the
  steps, and its log MUST be labelled the whole job's. It is a read tool, so every run kind has it, the reviewer
  and QA included; it gives no other `gh` access.
- `github_ci_runs`, if exposed, MUST read only the session's `origin` repository, or its ticket's when the
  session has no checkout (as `github_ci_log` does), and MUST change nothing: it lists the workflow runs of any branch (filtered by workflow, `on_branch`, commit and
  result), each with how many attempts it has and its earlier ones, or returns one run's attempts (or
  the one `attempt` names), their jobs and its artifacts (`run_id`), or an artifact's text files (`artifact_id`, `file`). It MUST be bounded: at
  most 20 runs, 5 attempts of a run, and an artifact of at most 20 MB that unpacks to at most 50 MB, in
  memory, of which an answer holds at most 60,000 characters and names the files it left out. It is a read tool, so every run kind has it, the reviewer of a plan's draft included.
- `run_tests`, if exposed, MUST be a coding run's tool only (never the reviewer's or QA's). It MUST take
  test files relative to the workspace (a path with `..`, a folder or a path that is not a file is
  refused; a path that is a file only in a folder a part of the manifest owns MAY be taken as that file,
  and MUST be refused, naming each, when it is one in several) and single tests, each a file and a name the service itself lists for it: another name MUST be
  refused with the ones the file holds, and a test its runner cannot run alone with why. It MUST bound
  the files and tests of a call (20) and say so. It MUST find each file's test framework from the
  repository's manifest and MUST return the counts and the failures, bounded, and name a file the agent can read
  that holds all a command with a failure printed. A runner whose results the service cannot read gives the start and the end of its output. Each failure comes with the file and name the tool takes back when the results name the test for certain; a
  name the results give (a project, a title made as the tests run) MUST be taken as one the service lists. A test
  that failed and passed when its framework itself ran it again counts as passed, MUST be named in the answer and
  MUST fail a repeat.
  A file or a test MUST run again when a file of the workspace (uncommitted and untracked ones included,
  ignored ones not) or the run's services changed since its last run in the round of the run's `code`
  step (from the latest `step.started` of `code`, else the run's `run.started`), and an identical rerun
  MUST be refused with the result it had when its tests really ran (one whose command broke or gave no
  result MAY run again as it is): the service compares the state it records on each `tests.ran`,
  never what the agent says. It records the result on the ticket as `tests.ran`, whole files as `files`
  and, in an event of their own with no `files`, single tests as `tests`: a single test's pass MUST NOT
  count as its file's, for a proof or for the step. The `code` step MUST NOT end `passed` while the last
  run of a file still in the workspace, or of a single test of one, failed; after four failures in a row it
  MAY. A file or a test that no call could run again and so clear MUST NOT hold it. A command that failed
  with no failing test, or ran none of the tests it was given, MUST count as a failure of every file and
  test it was given, and one that gave no result, in any repeat, as no pass of them: for the counts, the
  rerun rule, the `code` step and a proof alike. The answer MUST carry the command's exit status and the
  start and the end of its output, and the record why it failed (`command_errors`, `files_without_result`,
  `tests_without_result`). A non-zero exit with every test passed MUST count as a coverage gap only for whole
  files of a runner whose `coverage` is on and whose output names the gap; such a run MUST NOT prove a check.
  A failure whose file the results do not tell MUST fail every file of its
  command. A file or a test beside a failed one MUST count as passed only when the results show its tests
  ran or the command's end says the whole run completed; any other MUST be named as with no result. A test that failed earlier in the round and that a
  later run is known to have skipped, with no pass between, MUST be named in that run's answer and record (`failed_then_skipped`), for
  the reviewer. A test MUST NOT be refused as passed with its file when that run may have skipped it. The tool MUST run the whole target when it cannot name all of a file's tests, and MUST NOT count a
  file the host does not build, or may not build, as run.
  With `repeat` (2 to 50) it MUST run them that many times within the time of one call, changed or not,
  MUST stop at the first repeat that fails and name it, or that passed nothing (every test skipped, no
  result), which MUST NOT count as passed, and MUST record `repeat`, `repeats_passed` and
  `failed_repeat`.
  It MAY take, with files no test runner takes, the runner to run them with (an entry of the manifest's
  `toolchain.tests`), which MUST be valid as the manifest's and MUST NOT read a secret of its own. It MUST
  write that entry to the workspace's manifest once a test of those files passed or failed, MUST write nothing
  when none reached a result, and MUST say which.
- On a host, `run_tests` and `run_checks` MUST run each command with the manifest's runtimes and every
  runtime added during the run (`runtime_add`'s included), read at each command. A command whose missing
  program is on the service's allow list MUST get that runtime before it answers (at the version the
  repository pins, else the latest), looked for before the command runs and, when its shell says a
  program it called is not found, once after, with one rerun; a program off the list MUST fail as before.
  An install MUST take the command's time, and a runtime MUST be tried once in the run; one not
  installed MUST be recorded on the ticket (`runtime.not_added`) and named in the answers with why. A
  runtime added during the run MUST be a runtime's name and version before it reaches a command line.
  While the run has a runtime the change's manifest does not declare, both answers MUST name it and ask
  that it be declared.
- The shell of an agent that has `run_tests` on a host MUST refuse the repository's test commands: the
  `run` and `related` commands of its manifest's `toolchain.tests` and the own commands of the tools
  they name. A refusal MUST say why and name `run_tests`, and MUST be recorded on the ticket as an
  `agent.event` of kind `test_command_refused` whose text is the command. Any other call of those
  programs MUST reach the real program unchanged. A command whose words do not say what makes it a
  test MUST be left alone, and so MUST a call that runs none (`make -n`, `sh -n`). The service's own commands (`run_tests`, `run_checks`, `run_e2e_tests`, the
  step list, the manifest's setup) and a QA run's shell MUST NOT be affected. When the refusals cannot
  be set up, the turn runs without them and the ticket MUST say so (`test_commands_not_wrapped`).
- `run_e2e_tests`, if exposed, MUST be a coding run's tool only (never the reviewer's or QA's), MUST
  take a scenario of the repository's manifest and 1 to 10 XCUITest tests (`<Class>/<test>` or
  `<Class>`, nothing that is not a Swift name), MUST run only an XCUITest suite that needs the
  desktop, as `-only-testing:<scheme>/<test>` after the suite's own line, after the manifest's
  `prepare` commands and as a desktop job of the macOS host, the way the End-to-end tests step runs
  it, and MUST refuse, saying why, a run with no host desktop or any other suite (the manifest gives
  no generic way to pick some tests of one). It MUST run a test whose last run passed at most once per
  round of the `code` step and one whose last run failed at most 3 more times, a class run counting for
  each of its tests and a test run for its class whatever form names them, read from the
  `tests.ran` it records with the product, the tests and the failed ones, and MUST return the counts
  and the failing tests with their messages, bounded, and name the file that holds the whole output of a run that did not pass. A call with no result MUST be recorded too, with
  its tests as `tests_without_result` and why, the exit status and the start and the end of the output as
  `command_errors`; it MUST NOT count for those limits, and a test the output does not show a pass of MUST
  NOT count as passed.
- `list_tests`, if exposed, MUST only read: the tests each given test file declares, by name and
  line, as the service itself picks them, saying which of a file it cannot tell for certain, and why when it
  lists none. It MUST NOT guess a name.
- A test step whose command passes MUST pass when it was given no test file, saying when no test ran
  or no result was read, and MUST fail when it was given test files and ran none of their tests.
- `run_checks`, if exposed, MUST be a coding run's tool only (never the reviewer's or QA's) and MUST
  take no argument but `slow`, which also runs the slow checks; without it, its answer MUST name the
  slow checks that apply and did not run. It works on the files the workspace changed against its base, the ones the step
  list gives its own steps, deleted ones left out. It MUST find what to run from the workspace (the
  nearest project marker at or above each file) and MUST NOT run a formatter or a check the project
  does not declare. It runs the formatters in write mode, then the static checks, and MUST return
  the files it formatted and the findings only, bounded, never the full output; a tool the host
  does not have is unavailable, not a failure. It has no limit of calls, and records a `checks.ran` on
  the ticket for each. The step list's own format and lint step MUST use the same definition, fixes included.
- `manifest_check`, if exposed, MUST only read, so every run kind MAY have it. With no argument it
  MUST validate the repository manifest of the session's workspace, as the file is on disk, with
  the loader Symphony reads a manifest with, and return whether it is accepted, each error with its
  place in the document, and for an accepted manifest what Symphony derives from it (the toolchain,
  the entries of each step of the coding step list, the map's parts, connections and scenarios,
  the products and their services), checking the map against the workspace's tree when git can list it. It MUST be
  able to return the manifest's format reference, by section, and schema with no workspace. A `run_checks` or
  `run_tests` answer that ran nothing because no manifest entry applies MUST say what it looked for
  and SHOULD name this tool.
- `manifest_write_entry`, if exposed, MUST be a coding run's tool only (never the reviewer's or QA's). It adds
  or replaces one test runner, runtime or service of the workspace's manifest, MUST keep the rest of the
  file's text, comments included, and MUST leave the file as it was when the service would refuse the result
  or cannot edit the text safely, saying why. An agent MAY edit the file by hand instead.
- A file a run on a host attaches with `ticket_record` (`artifacts`) MUST be checked where the file
  is: the runner accepts a regular file under the run's workspace or the sandbox's temp folder, and
  its bytes, never its path, travel to Symphony with the call. Symphony MUST keep them under the
  size and type checks of any artifact and MUST NOT read a path the sandbox names.
- `ticket_events`, `ticket_record`, `ticket_plan`, `ticket_items` and `ticket_repo`, if exposed, MUST act only on the session's current ticket
  and take no ticket argument; every run kind gets them. `ticket_items` MUST only read the items
  (`item.recorded`) the session's run kind must answer, each with its state (`open`, or `answered`
  with the answer and its evidence). A point the Conductor wants a later run to check and answer
  MUST be recorded as an item, never only as text in that run's prompt; the run's prompt MUST say
  only to fetch its items. `ticket_record` MUST refuse an `item.answered` naming no item of the
  ticket, another run kind's item, or one answered already. A Code Review or QA verdict MUST be
  refused while one of its run kind's items is open, naming the open ids, on the Mac and on a
  host (the runner reads the items from Symphony's record before it keeps a QA verdict, and
  Symphony takes a verdict let through with an item open as blocked), and so MUST an
  implementation or rework run's hand-off (its `code` or `handoff` step ending `passed` or
  `skipped`). A ticket's items MUST be recorded one recording at a time, and a
  retry of the same run's recording MUST record nothing new. `ticket_repo` MUST read the repository
  through the ticket's record (run, then ticket, then repo) and take no repository argument: its key,
  GitHub repository, base branch and workflow source, or an error when the record names no
  configured repository. `ticket_plan` MUST only read: every ask (a parent's that its later one replaced marked `replaced`), the
  current plan, its checks with the state of each and the tagged notes of the ticket and its parent,
  and for a ticket with no plan a null plan and no checks. `ticket_record` MUST take only the types the
  event catalog allows the run's kind (`finding.recorded` in a QA run; `finding.resolved`, `step.*`,
  `evidence`, `checklist.answered`, `check.proved`, `item.answered` and `note` in any run; `brief.written` in an implementation, rework
  or review-feedback run), MUST refuse a `check.proved` naming no check of the current plan, naming
  the ids the plan holds, and one that proves a check another way than the plan asks for now (a
  `test` check takes a test, and a `qa_step` or `design_match` check only QA's proof), MUST fill the event's actor, run, phase
  and head itself, MUST take artifacts only from regular files under the workspace or the run's
  temp folder, and MUST write nothing when it refuses a call, returning the reason and the type's
  schema and shape. It MUST NOT accept a field and then drop it: every payload field it takes is
  stored on the event, and a field the type lacks (such as `artifacts`, a tool argument, given
  inside the payload) or a value out of shape is refused. Its description MUST list the payload
  shape of every type a run may record, generated from the event catalog. A measured value has one
  shape (`name`, a number `value`, `unit`, an optional number `expected`), as `measures` on an
  `evidence`, and a QA step's answer one shape (`status`, optional `expected`, `actual` and
  `measures`), the `result` of a stepped pass's `step.completed` and of a QA step's `evidence`.
  Events stored before keep reading in their earlier shapes: only writes are checked.
- The epic review SHOULD read the failed jobs of CI on the commit it reviewed itself when it files a
  follow-up about CI (a failing step or finding that names CI or a workflow run), and quote their
  failed steps, annotations and log tail in the follow-up's description, so the run that takes it
  starts from the cause rather than from the job's name.
- GitHub read-only review sessions SHOULD hide GitHub tools that mutate local
  workspace Git metadata or remote GitHub state.

Elixir evidence: `lib/symphony_elixir/agent_tools/github.ex`,
`lib/symphony_elixir/codex/dynamic_tool.ex`, `lib/symphony_elixir/github/ci_log.ex`,
`test/symphony_elixir/agent_tools_github_test.exs`,
`test/symphony_elixir/dynamic_tool_test.exs`, `test/symphony_elixir/github/ci_log_test.exs`, and
`test/symphony_elixir/epic_review_test.exs`.

User-input-required policy:

- Implementations MUST document how targeted-protocol user-input-required signals are handled.
- A run MUST NOT stall indefinitely waiting for user input.
- A conforming implementation MAY fail the run, surface the request to an operator, satisfy it
  through an approved operator channel, or auto-resolve it according to its documented policy.
- The example high-trust behavior above fails user-input-required turns immediately.

### 10.6 Timeouts and Error Mapping

Timeouts:

- `execution.timeouts.read_ms`: request/response timeout during startup and sync requests
- `execution.timeouts.turn_ms`: total turn stream timeout
- `execution.timeouts.stall_ms`: enforced by orchestrator for runs that have not emitted a first event
- `execution.timeouts.command_ms`: Claude command/tool-use timeout after a streamed tool-use event. A
  tool of Symphony's that ends its own commands at a limit (`run_tests`, `run_e2e_tests`,
  `run_checks`) has at least that limit, and the failure names the call that had not ended
- `watchdog.no_progress_threshold_ms`: enforced by orchestrator based on last transcript event time

Codex app-server implementations SHOULD classify repeated consecutive identical failed
`commandExecution` completions and dynamic tool results as a terminal human-attention block rather
than a retryable run failure when `execution.limits.max_consecutive_identical_tool_failures` is greater
than zero.

Error mapping (RECOMMENDED normalized categories):

- `agent_command_not_found`
- `bash_not_found`
- `codex_not_found`
- `command_timeout`
- `empty_agent_command`
- `invalid_workspace_cwd`
- `invalid_agent_command`
- `no_result_event`
- `response_timeout`
- `turn_timeout`
- `port_exit`
  - A process that ends while it is written to MUST end the session with this error, never the process
    that runs the session; it carries `epipe` in place of the exit status, which is then unknown.
  - Local Codex launch/stream exits SHOULD include a bounded tail of redirected stderr when available
    before temporary runtime-home cleanup removes the log.
  - Remote Codex launch/stream exits SHOULD include a bounded tail fetched from redirected stderr on
    the worker host when available before remote runtime-home cleanup removes the log.
- `exit_status`
  - Claude Code launch exits before a terminal stream-json result SHOULD include a bounded tail of
    non-protocol output lines when available.
- `response_error`
- `turn_failed`
- `turn_cancelled`
- `turn_input_required`

### 10.7 Agent Runner Contract

The `Agent Runner` wraps workspace + prompt + configured agent adapter.

Behavior:

1. Create/reuse workspace for issue.
2. Build prompt from workflow template.
3. Start agent session.
4. Forward agent events to orchestrator.
5. On any error, fail the worker attempt (the orchestrator will retry).

Note:

- Workspaces are intentionally preserved after successful runs.

## 11. Issue Tracker Integration Contract (Linear-Compatible)

### 11.1 REQUIRED Operations

An implementation MUST support these tracker adapter operations:

1. `fetch_candidate_issues_for_repo(repo)`
   - Return a repository's issues in the configured active states, which the poll files into the
     service's records.

2. `fetch_issue_states_by_ids(issue_ids)`
   - Used to file a ticket the service has no record of yet.

Once a ticket is filed, nothing reads it from the tracker: the startup terminal cleanup, a start by
identifier, the pollers and the gates read the service's own record of it.

An implementation also supports:

3. `create_comment_with_id(issue_id, body)`
   - Post `body` on the issue and return the id the tracker gave the new comment, so a later reply
     goes under it without reading the comments back.
4. `create_reply(issue_id, comment_id, body)`
   - Post `body` on the issue as a reply under `comment_id`.

### 11.2 Query Semantics (Linear)

Linear-specific requirements for `issues.provider == "linear"`:

- `issues.provider == "linear"`
- GraphQL endpoint (default `https://api.linear.app/graphql`)
- Auth token sent in `Authorization` header
- `issues.linear.scope.project_slug` maps to Linear project `slugId` when set
- `issues.linear.scope.team` maps to Linear team `key` or `id`, chosen by whether the value
  has canonical UUID shape, case-insensitively
- `issues.linear.scope.labels` maps to `labels: { some: { name: { in: [...] } } }`
- Candidate issue queries build one GraphQL `IssueFilter` variable dynamically,
  omitting unconfigured keys instead of sending null operands.
- If `issues.linear.assignee` is set, `fetch_candidate_issues_for_repo(repo)` returns only issues whose Linear
  assignee matches the configured value by adding `assignee: { id: { in: [...] } }`
  to the server-side candidate filter. The special value `"me"` resolves the current viewer ID.
- Issue-state refresh still uses the by-id query without an assignee filter and returns requested
  issues that no longer match `issues.linear.assignee`, with normalized `assigned_to_worker=false`, so
  reassignment can stop active workers.
- Issue-state refresh query uses GraphQL issue IDs with variable type `[ID!]`
- Ticket reads (the candidate poll, the refresh by id and the read by identifier) MUST NOT request
  the issue's `attachments`, and no follow-up query pages through them: a ticket's PR comes only from
  Symphony's ticket pull request record (Section 4.1.10). Linear's own GitHub integration keeps
  showing the PR to people. The Inbox, its references, the agent's Linear tools and the pull request
  page read attachments for their own purposes; they are not ticket reads.
- Pagination REQUIRED for candidate issues
- Page size default: `50`
- Network timeout: `30000 ms`

Important:

- Linear GraphQL schema details can drift. Keep query construction isolated and test the exact query
  fields/types REQUIRED by this specification.

A non-Linear implementation MAY change transport details, but the normalized outputs MUST match the
domain model in Section 4.

### 11.3 Normalization Rules

Candidate issue normalization SHOULD produce fields listed in Section 4.1.1.

Additional normalization details:

- `labels` -> lowercase strings
- `blocked_by` -> derived from inverse relations where relation type is `blocks`
- `sub_issues` -> derived from the issue's `children` connection (bounded page); not written to
  the ticket's record
- `parent` -> the issue's `parent` (`identifier`, `title`), null when it has none
- `priority` -> integer only (non-integers become null)
- `created_at` and `updated_at` -> parse ISO-8601 timestamps

### 11.4 Error Handling Contract

RECOMMENDED error categories:

- `unsupported_tracker_kind`
- `missing_tracker_api_key`
- `missing_linear_scoping_filter`
- `linear_api_request` (transport failures)
- `linear_api_status` (non-200 HTTP)
- `linear_rate_limited` (Linear answered `RATELIMITED` or HTTP 429; carries the time the next probe is due)
- `linear_graphql_errors`
- `linear_unknown_payload`
- `linear_missing_end_cursor` (pagination integrity error)

Orchestrator behavior on tracker errors:

- Candidate fetch failure: log and skip dispatch for this tick.
- Running-state refresh failure: log and keep active workers running.
- Startup terminal cleanup failure: log warning and continue startup.
- Rate limit: once Linear answers `RATELIMITED` (or HTTP 429), pause all Linear requests
  process-wide for a short backoff (one minute, doubling on each consecutive rate limit up to five
  minutes). When the pause ends, let exactly one request through as a probe: if Linear accepts it,
  resume and reset the backoff; if it is rate-limited again, start the next pause. Linear's limit is
  a rolling hour, so the `x-ratelimit-*-reset` headers are shown but do not set the pause length.
  While paused, skip poll cycles, defer retries to the probe without counting an attempt, refuse
  tracker calls locally, and surface the pause in the status snapshot.
- Soft brake: record `x-ratelimit-requests-remaining` from every response and stretch the issue-poll
  interval 2x below 10% of `x-ratelimit-requests-limit` (4x below 5%) until the budget recovers.
- Linear out of reach: once two requests in a row got no answer, refuse tracker calls locally with that
  error instead of letting each wait out its connect timeout, and let one request through every 30
  seconds; the first answer of any kind opens the way again.
- Transient errors (a rate limit, a transport error such as a timeout or refused connection, or an
  HTTP 429/5xx answer) on a Linear call a run makes do not fail the run: the call waits for Linear
  (until the pause ends, or 5 s doubling up to 60 s) and retries in the same run and session, for at
  most five minutes. This covers the dependency-approval pause and the notes a run's end posts (the idle
  park's, a return to Merging).
  A move waits for nothing: Symphony's record takes it, and one Linear could not take is made all the
  same, answered as made to whoever asked for it (a run's claim or end, a review's or QA's verdict, a
  person's move) and projected to Linear again by the reconciler. Only a move the guard refuses, or one
  to a state the ticket's team does not have, is an error. The run tells the orchestrator how long each wait lasts,
  and the first-turn stall check and the no-progress watchdog do not restart it before that wait
  ends. A run that still fails on one once the wait runs out keeps its attempt and is retried after
  5 s (or when the pause ends) instead of the failure backoff, as are
  a retry's issue refresh and a retry's dispatch refresh that hit one. A retry whose
  dispatch refresh fails for any reason is scheduled again rather than dropped.
- Usage by caller: count every Linear request against its caller (orchestrator, CI poller, PR review
  poller, post-PR transition, `agent:<identifier>` for an agent run and its tools) over
  a rolling hour, and by query (the GraphQL operation name, `unnamed` without one), and show the
  counts in the status snapshot (`linear_usage` in `/api/v1/state`). These counts are in memory, for
  the rate limit; the record of every request is the audit stream's `linear_request` records
  (§13.3), which survive a restart.
- Webhook deliveries: with `linear.webhooks.enabled`, accept Linear's workspace webhook at
  `POST /api/v1/linear/webhook` (`404` while off, `401` when the `Linear-Signature` check fails,
  `200` otherwise, as Linear requires) and count each delivery by `type` and `action`, in memory,
  in the status snapshot (`linear_webhooks` in `/api/v1/state`). An `Issue` create or update about
  a ticket Symphony already holds is `unchanged` and writes nothing, whatever it carries. A ticket
  no repo has a record of yet is filed, from a by-id read of it, under the one repo whose poll scope
  takes the delivery's fields; one no scope or several take, or whose scope the delivery can't
  settle, is unrouted and the next poll files it. An `Issue` remove changes nothing. The work runs
  within the request and bounded in time; a failure is logged and counted and the answer stays
  `200`.
- Request budget: the CI and PR review pollers read their watched tickets from Symphony's ticket
  records, once per poll for every repository together, and make no Linear request; the PR review
  poller takes an issue it needs outside those from its record. With `assignee: me`, the viewer
  behind the API key is looked up once and reused.

### 11.5 Tracker Writes (Important Boundary)

Symphony does not require first-class tracker write APIs in the orchestrator.

- Ticket mutations (state transitions, comments, PR metadata) are typically handled by the coding
  agent using tools defined by the workflow prompt.
- The service remains a scheduler/runner and tracker reader.
- Workflow-specific success often means "reached the next handoff state" (for example
  `Code Review`) rather than tracker terminal state `Done`.
- If scoped Linear client-side tool extensions are implemented, they are still part of the agent
  toolchain rather than orchestrator business logic.

## 12. Prompt Construction and Context Assembly

### 12.1 Inputs

Inputs to prompt rendering:

- `workflow.prompt_template`
- normalized `issue` object
- OPTIONAL `attempt` integer (retry/continuation metadata)

### 12.2 Rendering Rules

- Render with strict variable checking.
- Render with strict filter checking.
- Convert issue object keys to strings for template compatibility.
- Preserve nested arrays/maps (labels, blockers) so templates can iterate.

### 12.3 Retry/Continuation Semantics

`attempt` SHOULD be passed to the template because the workflow prompt can provide different
instructions for:

- first run (`attempt` null or absent)
- continuation run after a successful prior session
- retry after error/timeout/stall

### 12.4 Failure Semantics

If prompt rendering fails:

- Fail the run attempt immediately.
- When the template is at fault, hold the ticket for the build or for the workflow it needs, with no
  retry (Section 8.2, the instructions hold and the `WORKFLOW.md` hold).
- Let the orchestrator treat any other error like any other worker failure and decide retry behavior.

## 13. Logging, Status, and Observability

### 13.1 Logging Conventions

REQUIRED context fields for issue-related logs:

- `issue_id`
- `issue_identifier`

REQUIRED context for coding-agent session lifecycle logs:

- `session_id`

Message formatting requirements:

- Use stable `key=value` phrasing.
- Include action outcome (`completed`, `failed`, `retrying`, etc.).
- Include concise failure reason when present.
- Avoid logging large raw payloads unless necessary.

### 13.2 Logging Outputs and Sinks

The spec does not prescribe where logs are written (stderr, file, remote sink, etc.).

Requirements:

- Operators MUST be able to see startup/validation/dispatch failures without attaching a debugger.
- Implementations MAY write to one or more sinks.
- If a configured log sink fails, the service SHOULD continue running when possible and emit an
  operator-visible warning through any remaining sink.

### 13.3 Audit Trail

Implementations SHOULD keep a separate append-only audit stream for side effects caused on behalf
of an issue. This stream is distinct from human-readable application logs and SHOULD allow
operators to query by issue ID and date range.

Audit records SHOULD include:

- `issue_id`
- `run_id`
- `timestamp`
- `event_type`
- event-specific details for prompts, tool calls, file changes, PR actions, tracker state/comment
  actions, and token usage when available

Every request sent to the tracker MUST also be written to the audit stream once, durably, so the
operator can measure what still reads or writes the tracker. In Symphony a `linear_request` record
(`SymphonyElixir.Linear.Audit`) is written by the one place each kind of Linear request goes
through: the GraphQL client (`SymphonyElixir.Linear.Client.graphql/3`), file uploads to and
downloads from Linear's storage (`SymphonyElixir.Linear.Client.storage/2`), and the macOS app's own
requests, which it reports (`POST /api/v1/control/audit/linear`). It holds `timestamp`,
`operation` (the GraphQL operation name; `anonymous:<field>` for an unnamed document, `fileUpload`,
`fileDownload`), `access` (`read` or `write`), `transport` (`graphql`, `upload`, `download`),
`caller` (`orchestrator`, `ci_poller`, `pr_review_poller`, `human_actions`,
`conductor`, `agent:<identifier>`, `mac_app`, `pause_projector`, `setup`, `pr_watcher`,
`linear_webhook`, `other`; `other` only for code that names no caller), `tool` (the agent tool,
when one made it),
`issue_id` and `issue_identifier` (the ticket the request concerns), `repo_key`,
`run_id` and `run_kind` (when a run made it), `filed` (whether Symphony held a record of the ticket
when it was sent: a touch of a filed ticket, else ingest), `outcome` (`ok`, `error`,
`rate_limited`), `status` (the HTTP status), `sent` (false when nothing left Symphony: the local
rate-limit gate refused it, or no key) and `duration_ms`. It MUST NOT hold the variables, a body, a
URL, a header or a token: names and ids only. A retry is a new request and a new record.

The ticket a request concerns is the one its `issueId` variable names; else the one its caller
names when it sends it, whatever the document calls it (`$id`): a read by id or by identifier, the lookup of a ticket's id, a relation made
from a ticket; else the run's ticket. Nothing else of the variables is read. The ticket is resolved
against Symphony's record by id or by identifier, which gives the record's id, identifier and repo
and decides `filed`; a ticket with no record keeps the id or the identifier it was named by. A
request about several tickets (the read by ids) is still one record: it names them all in
`issue_ids` (with no `issue_id`) and the ones Symphony held a record of in `filed_issue_ids`, and
it is `filed` when one of them is.

A request names the caller that knows it made it, whatever process runs it: the pause projector's labels, description
and comments are `pause_projector` and name their ticket; the setup checks' team, label and project
reads are `setup`; the PR watcher's moves are `pr_watcher`; the observation of a webhook delivery is
`linear_webhook`. Each keeps the caller of the run or process that asked for it when that one names
its own (an agent's tool call stays `agent:<identifier>`). An agent tool's call made through the
tool server a run's harness reaches carries the tool, the run's ticket, repo, run id and run kind.

Every Linear webhook delivery received is written as a `linear_webhook_delivery` record:
`webhook_type`, `action`, `issue_id`, `issue_identifier` (an `Issue` delivery's own; for another
type, such as a `Comment`, the issue it belongs to), `filed` (whether Symphony held a record of
that ticket before the delivery was observed, read from that record for every delivery type; false
for a delivery with no ticket or a rejected one), `outcome` (`acted_on` when the
observation filed the ticket, `unchanged` when it failed, `dropped` for a ticket already held, one
no repo takes, or a delivery not observed, `rejected` for a delivery refused with `401` or `404`)
and `detail` (the observation, or the reason it was rejected). A rejected delivery's payload is
unverified, so its record holds the reason only.

Prompt audit records MUST NOT store full prompt bodies. They SHOULD store a prompt hash and a
short redacted preview. Configured secrets and secret environment values MUST be scrubbed before
records are written.

### 13.4 Runtime Snapshot / Monitoring Interface (OPTIONAL but RECOMMENDED)

If the implementation exposes a synchronous runtime snapshot (for dashboards or monitoring), it
SHOULD return:

- `running` (list of running session rows)
- each running row SHOULD include `turn_count`
- each running row SHOULD include `repo_key`
- each running row SHOULD include `linear_wait_until`: while the run waits out a Linear rate limit
  or outage (Section 8.5), when that wait ends, otherwise null; dashboards show such a run as
  waiting for Linear
- each running row SHOULD include `pending_tool`: the oldest call of one of Symphony's own MCP tools
  the run's agent has waited on for more than a minute (`name`, `started_at`, `age_ms`), otherwise
  null; dashboards show such a run as waiting on that tool
- each running row SHOULD include `step`: the step a run walking its step list is on (`id`,
  `title`, `mode`, `started_at` of a machine step, and `waiting`: `answer` while its step is paused
  on the Question `question_id` names, `slot` or `pause` while its next agent turn waits for a slot
  or for Symphony's pause to lift, `ended` once the Question it waited on was withdrawn), otherwise
  null; a run on a machine step or paused on a Question has `session_id: null`, and its
  `last_message` names the step or the wait
- each running row SHOULD include `between_turns`: true while `step.waiting` is `slot`, `pause` or
  `answer`, when the run has no agent session and nothing of it is running; `counts.between_turns`
  counts those rows, so a drain waits for `counts.running` less `counts.between_turns` runs. A run on
  a machine step, or one ending, is not between turns: it finishes by itself
- `watching` (list of recently completed issues now in non-active, non-terminal states)
- each watching row SHOULD include issue identifier, current state, issue URL, last-run time, and
  final transcript replay metadata while the watch remains open
- `retrying` (list of retry queue rows)
- each retry row SHOULD include `repo_key`
- `sessions`: every live session, of any kind, in one list: the agent runs (`kind` is the run's
  profile kind, such as `implementation` or `code_review`);
  each row has `kind`,
  `issue_id`, `issue_identifier`, `repo_key` and `started_at`. Landing runs are agent runs. Every
  surface that says what runs (the terminal dashboard, the macOS app and its menu bar)
  SHOULD read it from this list, so a session that isn't an agent run is never missed
- `repos` (list of repo keys observed in current snapshot rows)
- `conflicts` (list of issues that matched multiple repo routes and are excluded from dispatch)
- `awaiting_clarification` and `skipped` quality-gate rows when quality gating is enabled
- `run_history` (recent durable run records, if a durable store is enabled)
- each run-history row SHOULD include `repo_key`
- `codex_totals`
  - `input_tokens` (legacy total input bucket)
  - `uncached_input_tokens`
  - `cached_input_tokens`
  - `cache_creation_input_tokens`
  - `output_tokens`
  - `total_tokens`
  - `seconds_running` (aggregate runtime seconds as of snapshot time, including active sessions)
- `rate_limits` (latest coding-agent rate limit payload, if available; telemetry only)
- `usage_limits` (provider usage-limit and headroom holds, Sections 8.4.1 and 8.4.2; empty when
  nothing is held), each with
  `provider`, `scope`, `reason`, `window`, `phase`, `since`, `resets_at`, `resume_at`, `source` and
  `utilization` (the latest utilization seen for the window, else the one the hold recorded, or null)
  and `banner` (the dashboard line for the hold, in Symphony's local time, which the menu bar shows)
- `providers` (every provider some harness reaches, in use first, then not in use), each with
  `provider`, `name`, `in_use` (a kind of run or one of its fallbacks names it), `paused` and
  `paused_since` (the Director's pause of the provider), `held` and `held_until` (a usage limit
  holds it, until the latest resume time of its holds), `usage_windows` (each window read from
  the provider when the state is asked for, or the latest reading from a read or a run when that
  read fails: `name`, `utilization` from 0 to 1, `resets_at`; shortest first: `five_hour`, the
  `seven_day` weeks, `monthly`, then any other by name; empty when it has none), `harnesses` (those that reach it), `kinds` and `fallback_for` (the kinds of run whose own
  choice, or one of whose fallbacks, is on it), `working` (runs working on it now),
  `tokens_today` (its runs' tokens on the daily budget's UTC day), `reserve` (its
  `execution.providers.<provider>.reserve`, null when it has none or Symphony can't read its usage)
  and `at_reserve` (a headroom hold keeps new runs off it, Section 8.4.2). A
  Pause or a Resume of a provider pushes the new state at once.
- `update_window`: the update the menu bar app has ready (Section 4.1.11's `update_ready`), null when
  none is: `version`, `phase` (`waiting` while dispatch goes on, `holding` once Symphony paused for
  it), `ready_at` and `holding_since`.
- `conductor_runs`: the Conductor turns mid-run, which a restart's stop waits for (Section 4.1.11's
  handover).
- `pause`, `budget`, `dispatch_state`, and `workspace_lifecycle` when those extensions are enabled.
  `pause` is Symphony's own pause (Section 4.1.11): `paused` while a `person` or `build` reason
  stops all dispatch, with the first such reason's line as `reason` (an update's is
  `updating to v<version>`) and its time as `paused_at`, and `reasons`, every reason on the pause in
  the order it was set (`kind`, `text`, `since`, `waits_on`), the usage limits' `environment`
  reasons included; `paused` stays false for usage limits alone. The Director's or an update's
  reason adds a `dispatch_state.blockers` entry `{kind: "manual", reason, since, reasons}` (`reasons`
  as `{kind, text, waits_on}`). Each usage-limit hold adds an entry
  `{kind: "usage_limit", provider, scope, window, resets_at, resume_at, phase, text}` (`text` its
  reason's line on Symphony's pause, null when the pause does not hold it), but
  `dispatch_state.active?` is false only when the holds hold every provider (and model) and run kind
  in use.

The Director's Home read (`GET /api/v1/home`), built from Symphony's own records and ledgers with
no Linear or GitHub request, SHOULD give, beside the in-progress list and the queue tree:

- `slots.entries`: one entry per slot in number order, an empty one included, each with its card
  (Section 8.3). When tickets run through an epic's slot, the entry's `epic` gives the epic's
  identifier, title, repo, since when it holds the slot, its sub-tickets `done` and `total` (a
  cancelled one counts in neither), `done_sub_tickets` (its done sub-tickets, oldest completion
  first, each with `identifier`, `title`, `pull_request_number` from its stored pull request and
  `done_at`, when it entered Done) and `open_sub_tickets` (its open sub-tickets but the card's, in
  their stored queue order, each with `phase`, `identifier`, `title`, `repo_key`, `parent` and
  `dependencies`).
- `queue.rows`: the open tickets with a place in the stored queue that are not in work, flat, in
  the stored order, a page at a time, each with its position (`path`, `number`, `parent`), state,
  identifier, title and repo; `dependencies`, every stored dependency with its `kind` (`done` or
  `released`) and `met`; `waits_on`, the open ones alone (a `released` dependency is met once its
  ticket is Done); and for an epic `sub_tickets` (`done`, `total`) and `done_sub_tickets` as in the
  slot entry. An epic's open sub-tickets are the rows under it in their own order; a done one is no
  row. A saved filter keeps the rows it matches and every row above one, so an epic stays when it or
  one of its open sub-tickets matches, with only the matching sub-rows.
- `recently_done`: the tickets of every repo Symphony saw reach done (it noted their completion, as
  the shipped read counts them; a cancelled ticket is not one), most recent first, for one of two
  ranges: `today`, since the host's local midnight, and `week`, the 7 local days ending today. Each
  entry gives `issue_id`, `identifier`, `title`, `repo_key`, `done_at` (ISO 8601, whole seconds),
  `pull_request_number` (nil when none is known) and `epic` (the parent's `identifier` and
  `title`, nil when it has none). A ticket that finishes in a slot is noted done in the handling that
  frees its slot (Section 8.3), so a read made right after gives it first. Beside the entries come `range`, `counts` (`today` and `week`,
  both on every read, whichever range is read), `offset`, `limit` and `next_offset` (nil on the
  last page). The query's `done_range` (`today` by default), `done_offset` (from 0) and
  `done_limit` (from 1, capped) pick the page, apart from the queue's `offset` and `limit`; a bad
  value answers `400 invalid_query`.

Elixir implementation note: the current snapshot's `run_history` is read from the primary repo
partition, while budget hydration reads runs across all repo partitions.

RECOMMENDED snapshot error modes:

- `timeout`
- `unavailable`

### 13.4 OPTIONAL Human-Readable Status Surface

A human-readable status surface (terminal output, dashboard, etc.) is OPTIONAL and
implementation-defined.

If present, it SHOULD draw from orchestrator state/metrics only and MUST NOT be REQUIRED for
correctness. It SHOULD show the run kind, model and effort of each running and recent run.

### 13.5 Session Metrics and Token Accounting

Token accounting rules:

- Agent events can include token counts in multiple payload shapes.
- Prefer absolute thread totals when available, such as:
  - `thread/tokenUsage/updated` payloads
  - `total_token_usage` within token-count wrapper events
- Ignore delta-style payloads such as `last_token_usage` for dashboard/API totals.
- Extract token counts leniently from common field names within the selected payload.
- Track provider-neutral buckets with consistent semantics:
  - `uncached_input_tokens`: new input processed by the model
  - `cached_input_tokens`: input served from cache or cache read
  - `cache_creation_input_tokens`: input written into cache
  - `output_tokens`: generated output
- `input_tokens` MAY be exposed as a legacy total input value, but callers SHOULD prefer the
  provider-neutral buckets.
- For Codex/OpenAI payloads where `input_tokens` includes cached input, derive uncached input as
  `max(input_tokens - cached_input_tokens, 0)` unless an explicit uncached field is present.
- For Anthropic payloads, treat `input_tokens` as uncached input and preserve
  `cache_read_input_tokens` as cached input plus `cache_creation_input_tokens`.
- Count each model message's usage once. Claude Code's stream writes one `assistant` line per
  content block of a message (its text, then each tool call), each repeating the whole message's
  `usage` under the same `message.id`; the Claude adapter sums a turn's lines by message id, adding
  only what a repeated message's usage grew by.
- For absolute totals, track deltas relative to last reported totals to avoid double-counting.
- Do not treat generic `usage` maps as cumulative totals unless the event type defines them that
  way.
- Accumulate aggregate totals in orchestrator state.
- Run records MAY keep reviewer-specific token totals (`reviewer_tokens`) next to the run's
  totals. Since the pre-push reviewer was removed no run reports any: Code Review's reviewer reads
  its turn's messages itself and sends none to the orchestrator's token stream.

Runtime accounting:

- Runtime SHOULD be reported as a live aggregate at snapshot/render time.
- Implementations MAY maintain a cumulative counter for ended sessions and add active-session
  elapsed time derived from `running` entries (for example `started_at`) when producing a
  snapshot/status view.
- Add run duration seconds to the cumulative ended-session runtime when a session ends (normal exit
  or cancellation/termination).
- Continuous background ticking of runtime totals is not REQUIRED.

Rate-limit tracking:

- Track the latest rate-limit payload seen in any agent update.
- Any human-readable presentation of rate-limit data is implementation-defined.

### 13.6 Token Budget Guardrails

The Elixir implementation supports token budget limits under `agent` in `symphony.yml`:

- `execution.limits.tokens_per_issue` (positive integer or null)
  - Default: `500000`.
  - Explicit `null` disables the per-issue cap.
  - When configured, an active agent whose cumulative issue token total reaches the limit SHOULD be
    stopped without scheduling a retry.
  - The run SHOULD be recorded with an implementation-defined budget-exhausted status and enough
    issue/session/token context for operators to understand why it stopped. The Elixir
    implementation logs the run's totals (every token kind and its turns), and records the run's
    `run.ended` event with the exit "token budget spent (100M tokens of a 100M limit)" and
    `budget_exhausted` (the limit and the run's totals), which the summary changelog shows.
  - The Elixir implementation pauses the ticket on a question to the Director (the Inbox), naming
    the spend, the limit and what the run got done (its pull request, the commits and files its
    workspace keeps), with the options "Give it another budget" (Unblock: the next pass starts one
    more run with the same limit, with no restart and no settings change), "Start it over from main"
    (Restart) and "Keep it paused"; an answer in words keeps it paused too. While it is open the
    ticket's pause reads "Its token budget is spent (100M)". A question the store refuses is asked
    again on each dispatch pass, and the ticket is not dispatched meanwhile.
  - The Elixir implementation rehydrates budget-exhausted status across restarts from durable runs
    across every repo partition, and asks the question on the ticket's next dispatch pass. It
    ignores persisted budget-exhausted records when the current limit is raised above the recorded
    token total, when the issue has a newer run, or when a person answered the run's question since
    it started.
- `execution.limits.tokens_per_day` (positive integer or null)
  - Default: `5000000`.
  - Explicit `null` disables the daily cap.
  - When configured, new dispatch SHOULD pause once the UTC-day token total reaches the limit.
  - Already-running agents SHOULD continue; the daily guardrail only gates new dispatch.
  - Daily usage SHOULD reset at the UTC day boundary.
  - The Elixir implementation rehydrates the current UTC day usage from durable runs across every
    repo partition.

Token budget enforcement depends on coding-agent token reporting. Implementations SHOULD warn, not
error, when a configured budget may not be enforceable with the configured coding-agent command.

### 13.7 Humanized Agent Event Summaries (OPTIONAL)

Humanized summaries of raw agent protocol events are OPTIONAL.

If implemented:

- Treat them as observability-only output.
- Do not make orchestrator logic depend on humanized strings.

### 13.8 OPTIONAL HTTP Server Extension

This section defines an OPTIONAL HTTP interface for observability and operational control.

If implemented:

- The HTTP server is an extension and is not REQUIRED for conformance.
- The implementation MAY serve server-rendered HTML or a client-side application for a dashboard.
- The API (and any dashboard) MUST be observability/control surfaces only and MUST NOT become
  REQUIRED for orchestrator correctness.

Extension config:

- `dashboard.port` (integer, OPTIONAL)
  - Enables or pins the HTTP server extension, depending on implementation defaults.
  - `0` requests an ephemeral port for local development and tests.
  - CLI `--port` overrides `dashboard.port` when both are present.

Enablement (extension):

- Implementations MAY start the HTTP server by default.
- Start the HTTP server when a CLI `--port` argument is provided.
- Start the HTTP server when `dashboard.port` is present in `symphony.yml`.
- The `dashboard` top-level key owns this extension's listener settings.
- Positive `dashboard.port` values bind that port.
- Implementations SHOULD bind loopback by default (`127.0.0.1` or host equivalent) unless explicitly
  configured otherwise.
- Changes to HTTP listener settings (for example `dashboard.port`) do not need to hot-rebind;
  restart-required behavior is conformant.

#### 13.8.1 Human-Readable Dashboard (`/`)

- An implementation MAY host a human-readable dashboard at `/`.
- If it does, the returned document SHOULD depict the current state of the system (for example
  active sessions, retry delays, token consumption, runtime totals, recent events, and health/error
  indicators), as server-generated HTML or a client-side app that consumes the JSON API below.
- This implementation hosts none: its UI is the macOS app (and `symphony dashboard` in a terminal),
  both reading the JSON API below. `/` and every other path outside the API answer the API's
  `404 not_found` error.

#### 13.8.2 JSON REST API (`/api/v1/*`)

Provide a JSON REST API under `/api/v1/*` for current runtime state and operational debugging.

Minimum endpoints:

- `GET /api/v1/state`
  - Returns a summary view of the current system state (running sessions, retry queue/delays,
    aggregate token/runtime totals, latest rate limits, and any additional tracked summary fields).
  - The Elixir implementation serves it from the snapshot the orchestrator publishes every
    `dashboard.snapshot_publish_ms` (a call into the orchestrator only before the first one), so a
    busy orchestrator makes it stale, not slow. `orchestrator` says how far behind it is: the orchestrator's
    `message_queue_len`, the `snapshot_age_ms` of the snapshot served, and the `snapshot_build_ms`
    of the last one with `snapshot_parts_ms` for the parts that read other processes or the run
    store. Any of them is `null` when unknown. The orchestrator logs `Orchestrator slow
    handle_call` / `handle_info` with the message for a callback that takes 1 s or more, and
    `Orchestrator snapshot build slow` with the parts for a snapshot build that does.
  - `uptime_seconds` is how long the Symphony answering has run, in whole seconds; the Mac app's
    Diagnostics view shows it.
  - `phases` lists the phases of the one ticket state machine (Section 7), once and in board
    order: `Backlog`, `Todo`, `In Progress`, `Code Review`, `QA`, `Merging`, `Rework`,
    `Epic Review`, `Waiting on sub-tickets`, `CI Fix`, then any other active state, then
    the closed states. Each has its `name` as the workflow names it (a renamed phase state goes by
    its configured name, the one the repo's Linear team shows) and `dispatches`, true when entering
    it starts a run: the active states and the phase states Symphony runs in, never `Backlog`,
    `Waiting on sub-tickets` or a closed state. A phase the config leaves out (a
    phase state turned off with `null`, an unlisted active state) is not listed. The Director's
    Move to… menu lists them, and `POST /api/v1/control/move` accepts any of their names.
  - `shipped_today` lists the tickets Symphony saw reach a done state today, newest first, each with
    its `repo_key` and `completed_at` (UTC); `counts.shipped_today` is their number. "Today" is the
    local calendar day of the host Symphony runs on, in its time zone, not the UTC day, so the count
    resets at the host's midnight. The
    Elixir implementation takes them from the `issue_completed` notification it sends once per
    ticket, and after a restart from the time it noted that event on the ticket's run record. The
    Mac app's Overview shows the count as its Shipped today stage.
  - `slot_waiting` rows carry the `repo_key` of the ticket, so a client can filter them by repo.
  - `landing_waits` lists the tracked PRs that wait for another PR that shares their files to land
    first, with the PR they wait for and the `reason` (Section 7.5). The Mac app's ticket page shows
    it as a Lands after fact (`MT-1 (shares 2 files)`), and a `Merging` ticket's phase as `Waiting on
    MT-1 to land (shares 2 files)`.
  - `red_bases` lists each check that is red on a base branch and holds watched PRs (rule R23 of
    `docs/pr-ci-decisions.md`), once per base and check: `base`, `check` and the
    `issue_identifiers` waiting for it to go green. A row leaves once the base is green.
  - `red_workflows` lists each workflow whose last run on `main` of a configured repo failed
    (`SymphonyElixir.MainWorkflows`, Section 7.5): `repo_key`, `workflow`, the commit (`sha`), the
    `job` and `step` that failed and its `fix_ticket`. A row leaves once a later run of the workflow
    passes on `main` or its fix ticket is terminal. A red workflow holds no ticket back.
  - `issues` lists the tickets the PR and CI watcher watches, each with `issue_id`, `identifier`,
    `repo_key` and `watch`: `facts`, the facts the decision table reads (`docs/pr-ci-decisions.md`)
    plus `pr_url`, `head_sha`, `source` (`poll`), `read_at`, `github` (`ok` or `rate_limited`, with
    `github_reset_at`) and `rate_limit` (`remaining`, `reset_at`); and `decision`, `applied` and
    `links`, empty until the watcher decides; and `waits_on`, what the ticket waits on: each
    competing PR of its landing hold (`identifier`, `kind: "competitor"`, `pr_url`, `shared_files`,
    `files`) and the fix ticket of the red backstop (`identifier`, `kind: "fix_ticket"`). The facts are kept on the ticket's state record, so
    they are listed right after a restart, before the watcher's first read.
  - `dispatch_skipped` lists every candidate the last dispatch pass neither started nor left waiting
    for a slot, each with its `repo_key`, `state`, the `reason` (the first closed gate: `blocked by
    MT-2`, `on a Needs Decision hold`, `priority medium is not in tickets.priorities (urgent, high)`,
    `stopped by the operator at <time>; waiting for the next poll`, a usage limit, ...; while the operator pause, the workspace free-space pause or the daily token
    budget stops the pass, the pause) and `since`, when that reason was first seen. A candidate is
    never passed over in silence; the orchestrator also logs `Skipping dispatch:` at debug level once
    per new or changed reason.
  - `counts.review_inconclusive` counts the inconclusive Code Review runs in `run_history` per
    cause (`invalid_verdict`, `no_json_object`, `review_agent_unverifiable`, `max_iterations`, ...),
    and each `run_history` row carries its `review_inconclusive_cause` (null for a run that was not
    one), so a rise in one cause shows without reading logs.
  - `waiting_on_you` lists what waits on the operator, as `GET /api/v1/inbox` does, in short, and
    `counts.waiting_on_you` is its length: the Mac app's menu bar badge, its Waiting on you menu
    items and the Overview's Waiting on you stage read them. `checks_green` is true for a pull
    request whose CI passed and that QA does not object to: its
    notification offers Approve and Merge.
  - Suggested response shape:

    ```json
    {
      "generated_at": "2026-02-24T20:15:30Z",
      "build": {"version": "0.0.1.168", "sha": "d3d301b0123456789abcdef0123456789abcdef0"},
      "uptime_seconds": 5025,
      "counts": {
        "running": 2,
        "between_turns": 0,
        "watching": 1,
        "conflicts": 0,
        "retrying": 1,
        "shipped_today": 1,
        "waiting_on_you": 1,
        "review_inconclusive": {"invalid_verdict": 1}
      },
      "repos": ["web", "api"],
      "running": [
        {
          "repo_key": "web",
          "issue_id": "abc123",
          "issue_identifier": "MT-649",
          "state": "In Progress",
          "session_id": "thread-1-turn-1",
          "turn_count": 7,
          "last_event": "turn_completed",
          "last_message": "",
          "linear_wait_until": null,
          "pending_tool": null,
          "started_at": "2026-02-24T20:10:12Z",
          "last_event_at": "2026-02-24T20:14:59Z",
          "tokens": {
            "input_tokens": 1200,
            "uncached_input_tokens": 900,
            "cached_input_tokens": 250,
            "cache_creation_input_tokens": 50,
            "output_tokens": 800,
            "total_tokens": 2000
          }
        }
      ],
      "retrying": [
        {
          "repo_key": "api",
          "issue_id": "def456",
          "issue_identifier": "MT-650",
          "attempt": 3,
          "due_at": "2026-02-24T20:16:00Z",
          "error": "The agent's turn took longer than its time limit."
        }
      ],
      "finishing": {"slots": 0, "used": 0, "running": []},
      "qa": {
        "running": [{"issue_id": "mno345", "identifier": "MT-653", "sha": "abc1234def"}],
        "queued": []
      },
      "auto_merge": [
        {
          "issue_id": "pqr678",
          "issue_identifier": "MT-654",
          "pull_request_url": "https://github.com/acme/app/pull/88",
          "state": "enabled",
          "head_sha": "abc1234def5678",
          "status": "auto-merge on, waiting for CI on `abc1234`",
          "updated_at": "2026-02-24T20:15:00Z"
        }
      ],
      "shipped_today": [
        {
          "issue_id": "vwx234",
          "issue_identifier": "MT-640",
          "title": "Fix the export rounding",
          "repo_key": "web",
          "completed_at": "2026-02-24T19:02:11Z"
        }
      ],
      "slot_waiting": [
        {
          "issue_id": "mno345",
          "issue_identifier": "MT-653",
          "repo_key": "web",
          "title": "Add the export button",
          "state": "Todo",
          "reason": "work slots full",
          "attempt": null,
          "since": "2026-02-24T20:15:30Z"
        }
      ],
      "blocked": [
        {
          "issue_id": "stu901",
          "issue_identifier": "MT-655",
          "title": "Export the run history as CSV",
          "state": "Todo",
          "kind": "blockers",
          "reason": null,
          "blocked_by": [{"issue_identifier": "MT-656", "state": "In Progress"}],
          "summary": "MT-655 waiting on MT-656 (In Progress)"
        },
        {
          "issue_id": "stu902",
          "issue_identifier": "MT-658",
          "title": "Pause a running agent from the menu bar",
          "state": "Todo",
          "kind": "app_update",
          "reason": "Waiting for a Symphony update that includes MT-659's fix",
          "blocked_by": [{"issue_identifier": "MT-659", "state": "merged in 9f54098"}],
          "summary": "MT-658 Waiting for a Symphony update that includes MT-659's fix"
        }
      ],
      "app_update": {
        "unblocks": 1,
        "issue_identifiers": ["MT-658"],
        "latest_release": {"repo": "tonypine/symphony", "tag": "v0.0.1.583", "published_at": "2026-02-24T18:00:00Z", "source": "webhook"}
      },
      "concurrency": {"max_total": 10, "finishing_max": 0},
      "watching": [
        {
          "repo_key": "web",
          "issue_id": "ghi789",
          "issue_identifier": "MT-651",
          "state": "Code Review",
          "url": "https://linear.app/example/issue/MT-651",
          "last_ran_at": "2026-02-24T18:15:00Z",
          "seconds_since_last_run": 7230
        }
      ],
      "conflicts": [],
      "run_history": [
        {
          "repo_key": "web",
          "run_id": "abc123-1771963830000000-1",
          "issue_id": "abc123",
          "issue_identifier": "MT-649",
          "status": "success",
          "attempt": 1,
          "started_at": "2026-02-24T20:10:12Z",
          "ended_at": "2026-02-24T20:14:59Z",
          "session_id": "thread-1-turn-1",
          "workspace_path": "/tmp/symphony_workspaces/web/MT-649",
          "tokens": {
            "input_tokens": 1200,
            "uncached_input_tokens": 900,
            "cached_input_tokens": 250,
            "cache_creation_input_tokens": 50,
            "output_tokens": 800,
            "total_tokens": 2000
          }
        }
      ],
      "codex_totals": {
        "input_tokens": 5000,
        "uncached_input_tokens": 4100,
        "cached_input_tokens": 700,
        "cache_creation_input_tokens": 200,
        "output_tokens": 2400,
        "total_tokens": 7400,
        "seconds_running": 1834.2
      },
      "budget": {
        "per_issue_limit": 500000,
        "daily_limit": 5000000,
        "daily_used": 1230000,
        "daily_remaining": 3770000,
        "daily_paused": false
      },
      "rate_limits": null,
      "usage_limits": [
        {
          "provider": "anthropic",
          "scope": "all",
          "reason": "claude_usage_limit",
          "window": "five_hour",
          "phase": "paused",
          "since": "2026-02-24T19:02:11Z",
          "resets_at": "2026-02-24T21:00:00Z",
          "resume_at": "2026-02-24T21:02:00Z",
          "source": "rate_limit_event",
          "utilization": 1.0,
          "issue_identifier": "MT-648",
          "banner": "Paused: Claude 5-hour limit, resumes ~18:02"
        }
      ],
      "linear_usage": {
        "window_ms": 3600000,
        "total": 412,
        "callers": [
          {"caller": "orchestrator", "requests": 240},
          {"caller": "agent:ABC-123", "requests": 130},
          {"caller": "ci_poller", "requests": 42}
        ],
        "queries": [
          {"query": "SymphonyLinearPoll", "requests": 260},
          {"query": "SymphonyLinearIssuesById", "requests": 82},
          {"query": "SymphonyAgentCurrentIssue", "requests": 70}
        ]
      },
      "linear_webhooks": {
        "enabled": true,
        "secret_configured": true,
        "total": 3,
        "rejected": 0,
        "last_at": "2026-02-24T20:14:59Z",
        "last_type": "Issue",
        "last_action": "update",
        "last_rejected_at": null,
        "last_rejected_reason": null,
        "counts": [{"type": "Issue", "action": "update", "count": 3}],
        "rejected_reasons": [],
        "observations": {"updated": 1, "unchanged": 2, "unrouted": 0, "error": 0},
        "recent": [{"type": "Issue", "action": "update", "identifier": "MT-649", "observation": "unchanged", "received_at": "2026-02-24T20:14:59Z"}]
      },
      "orchestrator": {
        "message_queue_len": 0,
        "snapshot_age_ms": 212,
        "snapshot_build_ms": 3,
        "snapshot_parts_ms": {"run_history": 1, "qa": 0, "auto_merge": 1}
      }
    }
    ```

- `GET /api/v1/health`
  - Answers `200` `{"ok": true}` as soon as the endpoint serves, reading nothing else: the
    liveness route for a dev server's health check (`verification.dev_server.health_check_url`),
    which gives each request 250 ms. `/api/v1/state` stays the app's poll.

- `GET /api/v1/drain`
  - Answers `200` `{"running": 2, "between_turns": 1, "conductor_runs": 0, "paused": true}`: the
    agent runs, how many of them wait between turns (as `counts.between_turns`), the Conductor turns
    mid-run, which the stop waits for (Section 4.1.11's handover), and whether dispatch is paused. Read
    from the orchestrator's snapshot alone, with no page presenter, so it answers when
    `/api/v1/state` fails. `503` with `snapshot_timeout` or `snapshot_unavailable` when the
    orchestrator doesn't answer.
  - The macOS app reads it while a restart or an update drain waits and a state poll fails, and
    to start an update while the state fails: a broken state can't keep the app from installing
    the release that fixes it.

- `GET /api/v1/repos`
  - Returns one entry per configured repository, in config order: its key, `default` and
    `base_branch`, where its code comes from, its GitHub repository, its Linear routing, whether
    its `WORKFLOW.md` loads, its last fetch before a dispatch, and the worktrees of its running
    agents. Read-only and served like `/api/v1/state`.
  - `source.kind` is `local` (with the checkout `path` worktrees are made from, else the repo's
    `path`, else the folder holding its `WORKFLOW.md`) or `managed` (a `workspace.source` repo,
    with `github`, `clone_path`, and `cloned` saying whether Symphony has made the clone yet).
  - `github` is `owner/repo` (`host/owner/repo` on GitHub Enterprise): the configured source for a
    managed repo, otherwise read from the checkout's `origin` remote; `null` when there is none or
    it is not a GitHub remote.
  - `workflow.status` is `valid`, `missing` or `invalid`, from the repo's workflow store (the
    file is read directly for a repo with no running store); `found` is false only when missing,
    and `error` carries the load error. A store keeps serving the last good workflow while its
    file is missing or invalid. For `workflow_source: ref`, a `WORKFLOW.md` that is missing or
    invalid (its prompt not rendering included) on the base branch ref (or a ref that no longer resolves) is reported as `missing` or
    `invalid` with that error while the last good snapshot is kept, until the ref loads again;
    the error is kept next to the snapshot, so a restart still reports it.
  - `github_jobs` says which labels have a workflow's job run on this Symphony's VMs (`labels`: `symphony-linux` when a Linux VM takes
    GitHub jobs, `symphony-macos` when a Mac does) and why the repository's jobs get no runner (`refused`, else `null`). It is `null`
    while nothing takes GitHub jobs, and for a repository not on GitHub.
  - `last_fetch` is the last `git fetch origin` before a dispatch on this host (the worktree
    source, Symphony's clone, or the checkout `WORKFLOW.md` is read from), with `result` `ok` or
    `error`; `null` until the first one. SSH-worker fetches run inside the remote prepare script
    and are not recorded.
  - `worktrees` lists the running entries for the repo (an entry without a repo key belongs to
    the primary repo).
  - Error messages have tokens, API keys and URL credentials replaced, and remote URLs are reduced
    to `owner/repo`, so the response carries no secret.
  - When the orchestrator snapshot times out or is unavailable, the repos are still listed with
    empty `worktrees`, next to an `error` object. When the config does not load, return `503` with
    `{"error":{"code":"config_unavailable","message":"..."}}`.
  - Suggested response shape:

    ```json
    {
      "generated_at": "2026-02-24T20:15:30Z",
      "repos": [
        {
          "key": "web",
          "default": true,
          "base_branch": "main",
          "source": {"kind": "local", "path": "/Users/me/code/web"},
          "github": "acme/web",
          "routing": {"team": "ENG", "projects": ["web-platform"], "labels": ["frontend"], "assignee": "me"},
          "workflow": {"path": "/Users/me/code/web/WORKFLOW.md", "found": true, "status": "valid", "error": null},
          "github_jobs": {"labels": ["symphony-linux"], "refused": null},
          "last_fetch": {"at": "2026-02-24T20:10:00Z", "result": "ok", "error": null},
          "worktrees": [
            {"issue_id": "abc123", "issue_identifier": "MT-649", "path": "/tmp/symphony_workspaces/web/MT-649", "worker_host": null}
          ]
        },
        {
          "key": "api",
          "default": false,
          "base_branch": null,
          "source": {
            "kind": "managed",
            "github": "acme/api",
            "clone_path": "/Users/me/.local/share/symphony/repos/acme/api",
            "cloned": true
          },
          "github": "acme/api",
          "routing": {"team": null, "projects": ["api"], "labels": [], "assignee": null},
          "workflow": {
            "path": "/Users/me/.local/share/symphony/repos/acme/api/WORKFLOW.md",
            "found": true,
            "status": "invalid",
            "error": "Failed to parse WORKFLOW.md: malformed yaml"
          },
          "last_fetch": {
            "at": "2026-02-24T20:12:00Z",
            "result": "error",
            "error": "git fetch exited with status 128: fatal: Could not read from remote repository."
          },
          "worktrees": []
        }
      ]
    }
    ```

- `GET /api/v1/setup`
  - The health model the app's Setup reads. Read-only and served like `/api/v1/state`.
  - `problems`, `not_checked`, `checked_at` and `linear_checked_at` are the setup checks' last
    result; `/api/v1/state` carries the same four under `setup`. The Elixir implementation
    (`SymphonyElixir.Setup`) runs every check at startup, after each config reload, every 15
    minutes and on `POST /api/v1/setup/refresh`, in the background, so the endpoint never waits on
    them. A reload counts however the edit was found: a file-watcher event, or the file's changed
    stamp on a config read when no watcher runs (the escript, which can't start one). `checked_at` is `null` until the first run ends. A healthy setup is `problems: []` and
    `not_checked: []`.
  - Each problem: `id` (stable across runs: the check and its subject, such as
    `deprecated_key:auto_review.enabled`), `severity` (`error` or `warning`), `category`
    (`routing`, `teams`, `labels`, `statuses`, `keys`, `secrets`, `runtime`), `title`,
    `consequence` (in plain words, what breaks), `repos` (repository keys), `tickets`
    (`identifier`, `url`), `details` (`label`/`value` lines) and `fix`, or `null`:
    - `{"kind": "config_edit", "path", "action": "remove" | "set" | "add", "value"}`: the app
      applies it to `symphony.yml` through its settings writer once the operator confirms.
    - `{"kind": "linear", "action", "team", "name", "type"}`: the service runs it once the operator
      confirms, through `POST /api/v1/setup/fixes`. `create_label` creates the label `name` in the
      team `team`; `create_state` (with `after` and `position`) creates the workflow state `name` of
      the type `type` in the team `team`, at `position` on its board, just after the state `after`
      (`null` when it goes first of its type; a `null` position leaves the place to Linear). It
      runs where the check put it: the request may leave `after` and `position` out, and one it
      names must be the proposed one.
    - `{"kind": "open", "target": "settings" | "symphony_yml" | "linear" | "drain_report" | "repos",
      "url"}`: no fix is safe; the app shows the button that goes where the operator fixes it.
    Symphony never fixes a problem by itself.
  - A check that can't run is not a failure: it is listed in `not_checked` (`id`, `title`,
    `reason`). Without a Linear API key every Linear-side check is there, never a problem (the
    missing key itself is one `secrets` error). When
    Linear can't be reached, the Linear-side problems of the last run that reached it are kept and
    `linear_checked_at` says when that run was. Linear-side checks read each team's workflow states
    and labels once per run, through a cache kept for the refresh interval and emptied on a refresh.
  - The checks: a deprecated or no-op `symphony.yml` key (a `warning` per key, with its path, its
    replacement and line in `details`, and a `config_edit` remove fix, or an `open` fix for a key
    that still acts); a `symphony.yml` or repo `WORKFLOW.md` edit that was rejected (an `error`
    naming the file, the key or line and the reason, and since when the last good config has kept
    running); a repo whose `WORKFLOW.md` fails to load from its base ref (an `error`); a repo whose
    fetch failed three times in a row (a `warning`); a `workspace.source` repo not cloned yet (a
    `warning`); and each repo's route, judged on the issues its last poll fetched (no issue query
    of its own) and one read of the workspace's projects and teams per run, cached with the team
    cache. Its problems: polled issues that `with_repo_key` doesn't key back to the repo (an
    `error` with up to five tickets, "N of M come back", and a `config_edit` `add` of their project
    id to `repositories[<key>].route.projects` when re-running the resolver with it routes them
    all back, else `open` `repos`); a `route.projects` or `route.team` value no Linear project (id,
    slug id, name) or team (key, id) has (an `error`, with a `config_edit` `set` to the project's
    id or the team's key when exactly one is a near match); an issue more than one non-default
    repo takes by its route or its poll (one `error` per set of repos, `open` `repos`); a repo
    whose polls fetched nothing for 24 hours (a `warning`). A default repo's poll of an issue a
    scoped repo takes is routing as designed. A route change starts the repo's poll record over;
    and a secret the config needs but the service can't read (an `error` with an `open`
    `settings` fix, naming the variable and the key, never a value): the Linear API key,
    `OPENROUTER_API_KEY` when a run kind's profile resolves to `openrouter` (naming the run kinds),
    each whole-value `$NAME` in `symphony.yml` whose variable is unset or empty (an MCP server's
    `env` and `headers`, a notification channel's `url`, `webhook_url` and `headers`, and
    `github.webhooks.secret` while no handed-off secret file stands in for it), and the GitHub CLI
    signed in when a repo is a `workspace.source` repo; and a repo with no Linear team, so self-heal
    can't file its fix tickets and its states and labels are never checked (an `error`), or without
    `route.team` whose team is only found through Linear, its projects' teams (from the same read
    of the workspace's projects) or its polled issues' (a `warning`, with a `config_edit` fix setting
    `repositories[<key>].route.team` when that is exactly one team); the labels Symphony applies
    or reads, in each routed team, from one labels read per team: one missing (an `error` for
    `Blocked`, `Needs Decision` and the CI labels, which count only spelled exactly; a `warning`
    for `qa:skip`, `protected-paths-approved`, `skip-update-hold` and
    each `escalate.labels` entry, which count in any case),
    with a `create_label` fix for the exact name; a label close to one of them (only case or
    spaces apart, or a short edit distance) or one that is both a team and a workspace label (a
    `warning` naming both, `open` `linear`); the deprecated `human-action` label in an
    `escalate.labels` list (a `warning` with a `config_edit` `remove` of it) or on polled open
    tickets (a `warning` naming them). The workflow states, in each routed team, from one states read
    per team: a state of the ticket machine the team lacks (`Todo`, `In Progress`, `Code Review`,
    `QA`, `Merging`, `Rework`, `Epic Review`, `Waiting on sub-tickets`, `CI Fix`,
    `Done`, `Canceled` or `Cancelled`, the phase and waiting states by their `issues.states.*`
    names, one turned off with `null` not wanted; an `error` saying where tickets stop, with a
    `create_state` fix of its type, placed just after the machine state of that type before it, or
    first of its type);
    one of the wrong type (an `error`, `open` `linear`); a name in an `issues.states.terminal`
    that differs from the default list that no state of the team has
    (an `error` naming the key and the value, `open` `settings`). And, without reading Linear: the
    waiting state the startup check didn't find and turned off until a restart (a `warning`);
    and tickets the drain report still finds in a retired state (one `warning` per state naming
    them, `open` `drain_report`).
  - `github_updates` is instant GitHub updates (webhooks): `mode`
    (`off`, `setting_up`, `on`, `degraded`, `needs_setup`), the relay, the secret's presence (never
    its value), each step (`relay`, `gh_ready`, `secret`, `port`, `repo:<key>`, `test:<key>`) with
    its `status` (`done`, `failed`, `waiting`, `pending`) and, when it failed, a plain-words
    `detail` and `fix`, each repository's connection and health (last delivery, signature failures
    in 24 hours, the relay's status, restarts, last error and whether it is `stable`, test, why
    it is degraded (`degraded_reason`) and the interval its watcher polls at now
    (`poll_interval_ms`)), the poll intervals and GitHub's rate limit. `needs_setup` is
    `enabled: true` on a Mac whose setup never ran; `degraded` is a relay that can't restart, or
    that stopped more than twice in ten minutes and hasn't run ten minutes since (its watcher
    keeps the normal poll interval meanwhile), or no delivery for `silence_alert_minutes` after a
    read found a change none reported.
    `/api/v1/state` carries the same section under `setup.github_updates`, so the app's Setup card
    and its Overview row follow the state poll; it is `null` there when it can't be read. The
    Elixir implementation builds that copy in the background
    (`SymphonyElixir.GitHub.WebhookSetup.Cache`): at startup, after a config reload, after each
    verified delivery, and every 5 seconds, and it keeps the section each setup action answers
    with. `/api/v1/state` serves the last one built, so a slow git, run store or relay makes it a
    few seconds stale, not the poll slow; each repository's GitHub name, which git reads, is read
    at startup and after a config reload only. `GET /api/v1/setup` builds the section on each
    request.
  - `?repo=<key>` keeps only the problems whose `repos` name that repository, and those that name
    none (keys, secrets and the rest of the global setup); `not_checked` and the times are as
    they are. While the running config has no repository `<key>` (between an Add Repo save and
    the reload or restart that reads it, or while `symphony.yml` doesn't load) it answers `404`
    `repo_not_loaded`, so the app asks again rather than reading a check that predates the repo.
- `POST /api/v1/setup/refresh`
  - Runs the setup checks again, with the team cache emptied, and answers with `problems`,
    `not_checked`, `checked_at` and `linear_checked_at` once they finish. A run already going
    finishes first. Same-origin like Check Now. `?repo=<key>` filters the answer as for
    `GET /api/v1/setup`, and answers `404` `repo_not_loaded` without running the checks while the
    running config has no such repository. The macOS app's Add Repo sheet ends with this call for
    the repo it saved.
- `POST /api/v1/setup/fixes`
  - Runs a `linear` fix (the descriptor as a problem lists it, or under `fix`): it does exactly
    what the descriptor says, runs the checks again with the team cache emptied and answers like
    a refresh. `422`
    `fix_not_proposed` for a descriptor no problem of the latest check lists. When Linear refuses
    (permissions, a name already taken) it answers `422` `fix_refused` with the reason and what to
    do in plain words, next to the problems as they were; nothing is half created. Same-origin like
    Check Now.
- `POST /api/v1/setup/github_updates/<action>`
  - `turn_on`, `run_step` (`step`), `test` (`repo` optional), `leave_on_polling` (`repo`),
    `restart_relay`, `recreate_secret` and `turn_off`; each answers with the section as it leaves it. Same-origin like Check Now: a
    client that sends no `Origin` may call it. `404` for an unknown action or step, `422` for bad
    params or a `symphony.yml` it can't edit, `409` while updates are off or nothing is connected.
  - `WebhookSetup.move_to/2` moves the hooks Symphony created, and forwarded repositories, to a
    new address; the address switch calls it.
  - Turning off stops the relays, deletes only the hooks Symphony created (their ids are kept per
    Mac in the run store) and keeps the secret. `leave_on_polling` does the same for one
    repository and forgets its steps and test, so the setup finishes without it. Polling never
    depends on any of it.
  - A failed step's `action` names the app's button for a fix only the person makes:
    `grant_permission` (`gh` lacks the webhook scope), `sign_in` (`gh` is signed out) or
    `restart_symphony` (`dashboard.port` pins another port than the one Symphony listens on).

- `GET /api/v1/inbox`
  - Returns everything that waits on the operator, oldest first (an item whose wait is unknown
    last), for the Mac app's Inbox. Read-only, served like `/api/v1/state`, and it MUST make no
    tracker request: the implementation builds it on each read from its own records of the tickets.
  - The Elixir implementation (`SymphonyElixir.Inbox`) reads the run store's ticket records on each
    request (`SymphonyElixir.Inbox.FromRecord`): each open question, and each pause reason a person may release. Nothing is
    polled or cached, so an answer, an Unblock or a Stop shows on the next read. GitHub is read for
    the pull requests an item names only when the item changed since it last read them.
  - Each record gives, in this order of precedence: one `action` item per open question, else one
    `blocked` item for a pause reason a person may release; and one item per quality-gate hold or
    skip (`awaiting_clarification`, `skipped`), with `kind` `clarify`. An issue the orchestrator sees
    running, or watches, is dropped unless a pause holds it.
  - Each item has `issue_id`, `identifier`, `title`, `repo_key`, `kind`, `state`, `ask` (one line:
    the request's title, or what the quality gate asks), `waiting_since` (the later of the latest move into its state and its newest open
    request; for `clarify`, when the gate scored it), `waiting_seconds`, `url` and `review`:
    - `action`: `title`, `question`, `why`, `if_unanswered`, `unblocks`, `steps`, `options`
      (`label`, `effect`, `recommended`, `tradeoffs`: `kind` and `text`), `recommendation_reason`
      and `requested_at`.
    - `clarify`: `held` (true while the gate waits for answers, false once it skipped the issue),
      `score`, `pass_threshold`, `round`, `max_rounds`, `found` (what the gate found) and
      `questions`.
  - Each item has `subject`: `ticket`, or, for an open question asked on Symphony itself or on a
    repository, `symphony` or `repository`. Such an item is an `action` with `issue_id`,
    `identifier`, `state` and `url` null, `title` `Symphony` or the repository's key (also in
    `repo_key`), and its `review.question_id` is what `decide` answers. A question on a repository
    the configuration no longer names is left out.
  - Each item also has `references` and `context`, resolved on the same read from the records
    (`SymphonyElixir.Inbox.References`):
    - `references` maps each ticket identifier (`TP-891`) and pull request (`PR #448`, or a bare
      `#448`, read as a pull request of the item's repo) the item's text mentions, written exactly as
      in the text, to a `ticket` (`identifier`, `title`, `repo_key`, `state`, `summary`: its Symphony
      status line, else its description's first sentence, plain text of at most 160 characters,
      `url`, `parent` `{identifier, title}`, `pull_request` `{number, url, checks}`, `waiting_on`:
      what it waits on in the ticket page's words, null while it runs or once done), a
      `pull_request` (`number`, `repo_key`, `url`, `title`, `summary`: the first sentence of its
      `## This PR` section, else of its body, `review_state` `open`/`changes_requested`/`approved`/
      `merged`/`closed`, `review_rounds`: Symphony's Code Review rounds on it, `files`, `additions`,
      `deletions`, `checks` `passed`/`failed`/`pending`/null, `ticket`), or `missing` with the best
      guess at its `url` when Symphony holds no record of it or GitHub can't read it. A failed read
      never fails the item.
    - `context` is where the item's ticket sits: `parent` (`identifier`, `title`, `done`, `total`,
      `children`: each sub-ticket's Linear state type in landing order, canceled ones left out),
      `pull_request` (`number`, `url`, `checks`, `sent_back`: how many times Code Review sent it
      back), `blocked_by`, `blocks` and `related` (`identifier`, `title`, `state`; the records hold
      no `related` links, so it is empty), and `earlier_decisions` (`at`, `title`, `answer`: the
      questions on the ticket a person answered, newest first, at most 3).
    - No Linear request: the tickets come from the records. GitHub is read for an item's pull
      requests only when the item changed since its last read, kept by its question; a failed read is
      tried again after two minutes.
  - A `CI Fix` ticket whose watcher decision waits on CI or reruns a check lists as a `waiting` item:
    its `ask` and `review.reason` the decision's reason, `review.clearing_condition` what clears it
    and `review.pull_request.url` its PR. It asks nothing of a person: the state API's
    `waiting_on_you` leaves it out, and nothing counts it as waiting on the Director.
  - `counts` has the number of items of each kind, and `total`, those that wait on the Director: every
    kind but `waiting`.
  - When the orchestrator snapshot times out or is unavailable, return `200` with an `error` object
    in place of the list, as `/api/v1/state` does.
  - Suggested response shape:

    ```json
    {
      "generated_at": "2026-10-07T14:20:00Z",
      "counts": {"total": 1, "pr": 0, "action": 0, "clarify": 1, "blocked": 0, "waiting": 0},
      "items": [
        {
          "issue_id": "i-341",
          "identifier": "SHOP-341",
          "kind": "clarify",
          "ask": "Answer the quality gate's questions",
          "review": {"held": true, "score": 3, "pass_threshold": 6, "round": 1, "max_rounds": 2, "found": "No acceptance criteria.", "questions": ["Which searches return wrong results today?"]}
        }
      ]
    }
    ```

- `GET /api/v1/pull_requests/<repo_key>/<number>`
  - Returns a pull request's page for the Mac app (`SymphonyElixir.PullRequestPage`), read-only:
    `number`, `url`, `title`, `repo_key`, `ticket` (`identifier`, `title`, `state`, `waiting_on`)
    when the pull request belongs to a ticket, `github` (`available`/`unavailable`), `state`
    (`open`/`merged`/`closed`), `review_state` (as in the Inbox's references), `opened_at`,
    `last_pushed_at`, `merged_at`, `summary` (the body's `## This PR` section as plain text, else
    its first paragraph), `review_history` (Symphony's Code Review and QA verdicts on the pull
    request, oldest first: `at`, `kind` `code_review`/`qa`, `verdict`, `reason`: the one-line
    reason the run recorded with it), `areas` (the changed files grouped by area, never named:
    `name` `Agent instructions`/`App`/`Server`/`Documentation`/`Tests`/`Other`, `files`,
    `additions`, `deletions`), `health` (`checks` with `state` `passed`/`failed`/`pending` and the
    count of each, `code_review` with the latest `verdict` and the `round`, `qa`: the latest QA
    verdict, `overlaps`: the other open pull requests Symphony tracks that change one of the same
    files, `{number, ticket}`) and `size` (`files`, `additions`, `deletions`, `commits`).
  - The ticket is the one Linear has the pull request attached to, else the one Symphony's PR
    review record or the pull request's title or branch names.
  - When GitHub can't be read, return `200` with what Linear and Symphony's records know and
    `github: "unavailable"` (`state`, `summary`, `size` and `health.checks` null, `areas` empty).
    An unknown repo returns `404` `unknown_repo`, a pull request GitHub doesn't have `404`
    `not_found`.
  - A page GitHub answered is kept for one poll interval (`polling.interval_ms`) per pull request.

- `GET /api/v1/initiatives`
  - Returns the parents Symphony split (its ticket record holds a `split` plan, or a sub-ticket it
    filed under the parent, a `ticket.filed` of kind `split_off`) that the operator follows to done,
    for the Mac app's Initiatives: active ones, then those in review (`Epic Review`), then those
    done in the last 7 days. A tracker label (`plan`, `breakdown`) lists
    nothing: a labelled ticket Symphony did not split is left out. A canceled parent, one in Backlog
    or Triage, one with no sub-ticket yet and one done earlier are left out. Read-only, served like
    `/api/v1/state`, and it MUST make no tracker request: the implementation builds the list from
    its ticket records and ledgers on each read.
  - Each initiative has `issue_id`, `identifier`, `title`, `state`, `repo_key`, `url`, `group`
    (`active`, `in_review`, `done`), `started_at` (when Symphony split it: its first split-off
    filed, else its split plan, or null) and `completed_at` (when its record entered a terminal
    phase, or null), `tokens` (the sub-tickets' ended runs' tokens, summed from their
    ledgers), `sub_tickets`, `counts` and `slot`.
  - `sub_tickets` are the parent's sub-tickets as Symphony's records link them (the records that
    name it as their parent), a done one kept under its parent,
    in landing order (the stored dependencies between them, then creation order; a cycle is broken
    by creation order), canceled ones left out. Each has `issue_id`, `identifier`, `title`, `state`, `url`,
    `completed_at` (when its record entered a terminal phase, or null), `pull_request` (the number of the pull request its
    record last read, or null), `blocked_by` (identifiers), `blockers` (each blocker's `identifier`, `open` and `completed_at`, when
    Linear says it was completed), `waits_on` and `waiting_for` (the open blockers it waits on when
    `waits_on` is `blocker`). `waits_on` is worked out at GET time from what Symphony knows
    locally: `done` (completed), `working` (the orchestrator runs it), `you` (an Inbox item, a review
    state, or not promoted out of Backlog), `blocker` (an open issue it is blocked by), `ci` (Code
    Review, QA, Merging, CI Fix or Epic Review with nothing running) or `slot` (it can run and waits
    for a free slot).
  - `counts` has `total` and the sub-tickets in each stage: `done`, `working` (`working` and `ci`),
    `you`, `queued` (`slot`) and `blocked` (`blocker`).
  - `slot` is the initiative's line in `epic_lanes`, which the epic lanes no longer fill (Section
    8.3): null.
  - The response has `generated_at`, `counts` (`active`, `in_review`, `done`) and `initiatives`. When the orchestrator snapshot times
    out or is unavailable, return `200` with an `error` object in place of the list, as
    `/api/v1/state` does.

- `GET /api/v1/history?days=N`
  - Token use and merges over the last `N` UTC days ending today (default 14, at most 90; any
    other value returns `400` `invalid_days`), for the Mac app's Usage and Quality. Read from the
    run records only; it MUST make no Linear request.
  - `tokens_per_day` has one entry per day (`date`, `total_tokens`, `providers`: tokens by
    provider). A run counts on the day it started. The
    provider is the one the run recorded, else the one its model names (`unknown` when neither).
  - `tickets` lists each ticket that ran in the period, most tokens first: `issue_id`,
    `identifier`, `title`, `repo_key`, `total_tokens`, `attempts` (its runs in the period) and
    `cap` (`execution.limits.tokens_per_issue`, null when unset).
  - `merged_per_day` has one entry per day (`date`, `merged`): the tickets whose completion
    Symphony noted that day.
  - `review` is how far the Code Review agent can be trusted, from the tickets' verdicts and
    signals (their events). A Code Review approval is upheld when QA passes or skips it or the Director
    confirms the merge, overturned when QA fails it or the Director sends it to Rework, and pending
    until one of them judges it. `agreement` and each `by_repo` entry (with the repo's
    `manual_review`) carry `agreed`, `disagreed`, `pending` and `rate` (agreed over judged, null
    when none). `qa_first_pass` (`passed`, `judged`, `rate`) counts tickets whose first QA pass or
    fail was a pass; `sent_to_rework` (`sent`, `reviewed`, `rate`) counts reviewed tickets that a
    Code Review rework, a QA fail or the Director sent back. `disagreements` lists each overturned
    approval, newest first: `issue_id`, `identifier`, `repo_key`, `review`, `decision`,
    `decided_by` (`QA` or `Director`) and `decided_at`.
  - The response also has `days`, `from`, `to`, `daily_budget` (`execution.limits.tokens_per_day`) and
    `per_ticket_cap`.

- `GET /api/v1/shipped?days=N`
  - The tickets merged over the last `N` local days of the host ending today (default 7, at most
    90; any other value returns `400` `invalid_days`), for the Mac app's Shipped view. Read from the
    run records, the tickets' signals (their events) and the initiatives; it MUST make no Linear
    request. `/api/v1/history`'s `merged_per_day` only counts merges per UTC day, so the list is its
    own endpoint.
  - A ticket counts as merged when Symphony noted its completion, on the host's local day, as
    `shipped_today` in `/api/v1/state` counts it.
  - `tickets` lists each, newest first: `issue_id`, `identifier`, `title`, `repo_key`,
    `initiative` (the plan ticket's `identifier` and `title`, kept on the run when the completion
    was noted, else the parent Symphony split that lists it, `GET /api/v1/initiatives`'s read; null
    when none), `pr_url`, `merged_at`, `date`
    (its local day), `todo_at` and `todo_to_done_seconds`: from Symphony's first claim of the ticket
    (its move out of Todo), else its first run, to the merge.
  - `shipped_per_day` has one entry per day (`date`, `shipped`). The response also has `days`,
    `from`, `to` and `total`.

- `GET /api/v1/aggregate?from=&to=&unit=&repo=&epic=&series=`
  - One aggregation read for the Insights pages (Quality, Usage and Shipped): each named series
    (`tokens`, `time_by_stage`, `runs`, `verdicts`, `shipped`, `findings`; default all) bucketed by
    `unit` (`30m`, `1h`, `6h`, `day`, `week`; default `day`) at UTC boundaries, over `from` to `to`
    (ISO 8601 times or dates, widened to whole buckets; default the 7 days ending with the bucket
    holding now), kept to a repository (`repo`) and an epic (`epic`: the epic and the tickets whose
    record names it as parent). Read from the run records' token counts and the tickets' events;
    it MUST make no Linear request. A day's `tokens` equals `/api/v1/history`'s `tokens_per_day`.
    `docs/control-api.md` documents its shape; a malformed query returns `400` `invalid_query`.

- `GET /api/v1/views` and `GET /api/v1/tickets?view=<id>` (or inline filters)
  - The saved views of the Tickets page, stored in the run store so every client lists the same
    ones: a name, filters (each a filter of the ticket entity's column catalog: `repo`, `epic`,
    `phase`, `situation`, `label`, `priority`, `since`), columns from the catalog and a sort (a
    column and `asc` or `desc`). `GET /api/v1/views` lists them with the catalog's columns (name and
    type) and filters. `GET /api/v1/tickets` answers the tickets a view selects, or the same
    filters, `columns`, `sort` and `direction` given inline, sorted, each with its `issue_id` and the
    columns asked for. The `epic` and `repo` filters match as the Journal's and the aggregation
    read's do. It reads the ticket records and the situations (from what the orchestrator holds) and
    MUST make no Linear request. `docs/control-api.md` documents the shapes; a malformed query is
    `400` `invalid_query` and an unknown view `404` `view_not_found`.

- `GET /api/v1/usage/readings?provider=&window=&since=&until=`
  - Every usage reading Symphony received, oldest first, kept append-only in files, a day each, for 90
    days, and never held in memory: each window a run reported (a Claude `rate_limit_event`, allowed or a limit hit) with the
    run that reported it (run id, ticket, run kind, model, effort), and each window of a direct read
    of a provider's usage, with no run. Each holds the time it was received, provider, window, the
    utilization exactly as reported, `resets_at` and status; a reading equal to the one before it
    is kept too. `provider` and `window` narrow it, `since` and `until` are inclusive ISO 8601
    bounds on the received time; a malformed time is `400` `invalid_query`. The holds and the
    reserve never read it; the latest windows start from it after a restart, but for one that reset since.

- `GET /api/v1/learnings?repo=&tag=&q=`
  - The learnings of every configured repo, from the learnings store, newest first. `repo` keeps one repo key, `tag` one tag, and `q` the records
    whose rule, evidence, tags or ticket identifier contain the text, in any case; a blank filter is
    ignored.
  - Each record has `id`, `repo_key`, `repo`, `rule`, `tags`, `evidence_quote`,
    `issue_identifier`, `issue_url`, `pr_number`, `pr_url`, `run_id` and `created_at`. `pr_url` is
    set only for a canonical GitHub host and `issue_url` only for an HTTPS `linear.app` link.
  - The response also has `filters` (the filters applied) and `repos` and `tags`: every repo key
    and tag the records have, before filtering.

- `GET /api/v1/audit?from=&to=&issue=&repo=&type=&run_id=&caller=&operation=&access=&since=&until=`
  - The local audit records of the inclusive UTC date range (default today), oldest first, as NDJSON
    (`application/x-ndjson`), redacted; the filters
    match exactly. `caller`, `operation` and `access` (`read` or `write`) are fields of the Linear
    request records (§13.3), and `issue` also matches a record that names the ticket among its
    `issue_ids`; `since` keeps records at or after a timestamp and `until` those before
    one. `download=1` adds a `content-disposition` for `symphony-audit.ndjson`.
  - `limit=N` pages from the start of the range: `x-next-cursor` names the cursor that reads the
    next page with `cursor=`. `last=N` instead serves the N newest matching records (still oldest
    first) and sets `x-audit-truncated: true` when older ones matched too; it can't be combined
    with `limit` or `cursor`. A bad filter returns `400` `invalid_audit_filter`.

- `GET /api/v1/audit/linear/summary?from=&to=&since=&until=&issue=&repo=&caller=&operation=&access=&run_id=`
  - The Linear audit records (§13.3) of the range, counted: `requests` (`total`, `sent`, `reads`,
    `writes`, and the same counts under `filed`, touches of a ticket Symphony held a record of, and
    `ingest`, the rest), `by_ticket` (keyed by `issue_id`, else the identifier of a ticket with
    no record, `none` for requests about no ticket, with its `issue_identifier`; a request about
    several tickets counts once under each, filed or ingest as that ticket was, so the rows can sum
    past `requests.total`), `by_caller` and `by_operation`, each row with the same counts and
    largest first, and `webhook_deliveries` (`total`, `by_outcome`). The response also has `from`,
    `to`, `since` and `until`. A bad filter returns `400` `invalid_audit_filter`.

- `POST /api/v1/control/audit/linear` (control token)
  - The macOS app reports a Linear request it sent itself (its Add Repo sheet lists Linear's
    projects, teams and labels with the key): `operation`, `access`, `outcome`, `duration_ms` and an
    optional `status`. It writes the `linear_request` record under the caller `mac_app` and answers
    `202`; a malformed report is `400` `invalid_report`.

- `GET /api/v1/audit/verify?date=` (or `from=&to=`, at most 31 days; default today)
  - The hash-chain verification of each day's audit file, for the Mac app's Audit view. `days`
    lists each day of the range (`date`, `verified`, `broken`); a day without records verifies.
    `broken` is null on a verified day, else the first record that breaks the chain: its `line` in
    the day's file, `record_hash`, `reason` (`chain_break`, or `invalid_record` for a line that
    isn't a JSON object) and the redacted `record` (null when the line doesn't read). The response
    also has `from` and `to`. A bad date or range returns `400` `invalid_audit_filter`.

- `GET /api/v1/<issue_identifier>`
  - Returns issue-specific runtime/debug details for the identified issue, including any information
    the implementation tracks that is useful for debugging.
  - Issues in the `watching` list SHOULD resolve here with `status: "watching"` and a lightweight
    `watching` object containing `state`, `url`, and `last_ran_at`; they do not have active session
    fields.
  - An issue listed under `slot_waiting` or `dispatch_skipped` in `/api/v1/state` SHOULD resolve here
    with that list's name as its `status` (`slot_waiting` or `dispatch_skipped`) and an object under
    the same key with its `state`, the `reason` it waits and `since`. A running, retrying or watched
    issue keeps that status.
  - The issue, and each entry of `running`, `retrying`, `watching`, `slot_waiting` and
    `dispatch_skipped` in `/api/v1/state`, carries the one answer to why it does not move, read from
    its ticket's record: `pause` (null when it moves; else `since`, `set_by`, `reasons` in the order
    they were set, each with `kind`, `text`, `waits_on`, `set_by`, `set_at` and `releasable`, and
    `releasable`, whether the Director may release any of them), `open_questions` (each question
    still waiting for an answer: `id`, `title`, `asked_by`, `asked_at`, `confirm`) and
    `repository_paused`. A pause or question change records a ticket event, so the live channel
    (`/api/v1/stream`) sends that ticket's notice once it commits.
  - An issue with a ticket state record or that the orchestrator tracks carries `connected`: where it
    sits among the others, from the records, the ledgers, what the orchestrator holds and the
    Initiatives' read (no tracker read per request). `parent` (`identifier`, `title`, `done`, `total`,
    `children` state types in landing order, or null), `epic` (`identifier`, `title`, `done`, `total`,
    `incomplete`, and `tickets` in chain order, each with its `situation` kind and whether it is
    `current`, or null; the same count as `/api/v1/initiatives`), and `sub_tickets`, `blocked_by`,
    `blocks`, `related`, each `identifier`, `title` and `state`. `blocked_by` lists every blocker ever
    linked, each with `status` (`open` or `resolved`) and `resolved_at`, from the ledger's dependency
    pause events; the record's `blockers` keep only the open ones, for dispatch. `blocks` also holds
    the tickets whose records name this one as an open blocker, each with its `situation` kind.
    `docs/control-api.md` documents the shape.
  - `verdicts` lists the ticket's Code Review and QA verdicts from its ticket state record, newest
    first: `kind` (`code_review` or `qa`), `outcome`, the `head_sha` judged and `recorded_at`. It
    reads no Linear. A ticket Symphony no longer runs or watches still resolves here, with
    `status: "untracked"`, while its ticket state record holds it.
  - `pause` is why the ticket does not move, from its ticket state record (null when nothing pauses
    it): `since`, `set_by` and its `reasons`, each with `kind`, `text` (one line in plain words),
    `waits_on`, `set_by`, `set_at` and `releasable`.
  - Suggested response shape:

    ```json
    {
      "repo_key": "web",
      "issue_identifier": "MT-649",
      "issue_id": "abc123",
      "status": "running",
      "workspace": {
        "path": "/tmp/symphony_workspaces/web/MT-649"
      },
      "attempts": {
        "restart_count": 1,
        "current_retry_attempt": 2
      },
      "running": {
        "repo_key": "web",
        "session_id": "thread-1-turn-1",
        "turn_count": 7,
        "state": "In Progress",
        "started_at": "2026-02-24T20:10:12Z",
        "last_event": "notification",
        "last_message": "Working on tests",
        "linear_wait_until": null,
        "pending_tool": null,
        "last_event_at": "2026-02-24T20:14:59Z",
        "tokens": {
          "input_tokens": 1200,
          "uncached_input_tokens": 900,
          "cached_input_tokens": 250,
          "cache_creation_input_tokens": 50,
          "output_tokens": 800,
          "total_tokens": 2000
        }
      },
      "retry": null,
      "logs": {
        "codex_session_logs": [
          {
            "label": "latest",
            "path": "/var/log/symphony/codex/MT-649/latest.log",
            "url": null
          }
        ]
      },
      "recent_events": [
        {
          "at": "2026-02-24T20:14:59Z",
          "event": "notification",
          "message": "Working on tests"
        }
      ],
      "last_error": null,
      "tracked": {}
    }
    ```

  - If the issue is unknown to the current in-memory state, return `404` with an error response (for
    example `{\"error\":{\"code\":\"issue_not_found\",\"message\":\"...\"}}`).

- `GET /api/v1/repos/<repo_key>/tickets/<issue_identifier>/events?since=&types=&run_id=&limit=&group=`
  - The ticket's event ledger (Section 4.1.11), the debug API through which it is visible:
    `{"events": [...], "next_since": <seq>}`, the events in the order they were written (by `seq`), each
    with its `summary` rendered on read (an event stored with older words reads as a new one does),
    `bookkeeping` (true for an event that only records Symphony's bookkeeping: a review waiting on
    the PR watcher, a stale check, a workspace already on the PR head, which the Director's timeline
    leaves out of its default view) and `rule` (the rule that did it named by what it does,
    "blockers first", "Merging lands with auto-merge", never by a PR watcher row's number; null when
    no rule did). Read-only and served like `/api/v1/state`.
  - Each event's `artifacts` are `{id, kind, mime, label, available, url}`: `url` is
    `/api/v1/artifacts/<id>`, relative to the server, and `available` is false for an artifact the
    store marks expired and for an id it doesn't know (whose other fields are null). The page's
    artifacts are read in one store read.
  - `group=run` answers `{"timeline": [...], "next_since": <seq>}`: the same page, oldest
    first, with each event that names an earlier event of the page as `parent` in that event's
    `children` (at any depth), each other event whose `run_id` names a run of the ticket in that
    run's `events`, and the rest at the top level. A run is `{"kind": "run", run_id, run_kind,
    run_number, model, model_name, effort, status, verdict, started_at, ended_at, exit, head, summary,
    outcome, events}` (`model_name` the model as a person reads it: `claude-opus-5-5` is "Claude Opus
    5.5"; `outcome` how an ended run came out in a few words, null while it runs: the question its last
    step asked, else its verdict, else its exit, "Asked you a question", "Approved", "Pushed and handed off";
    the last only for a run whose kind pushes, implementation, rework, review feedback or CI fix),
    placed where its first event on the page falls. Its header is read from the ticket's whole
    history: `model` and `effort` are the ones its run kind's entry resolved when it was dispatched (its
    `run.started`, else its `run.ended`; null when it resolved none), `status` is `ended` once its `run.ended` is written and `running` before that
    only while the orchestrator holds a run with its id or Symphony keeps a spec for it as a run on a
    host (waiting on an answer it has no task, and across a restart none until the orchestrator takes it back; when the specs can't be read, no
    run reads `ended` without its end), or the run started after the snapshot read was taken; a run with no `run.ended` the orchestrator doesn't hold reads `ended` too,
    with the `ended_at` of its own last activity (the later of its last step and the last agent event
    its row in the run list kept; a run with neither ends at the ticket's next `run.started` that is
    not a Conductor turn, else at its start: a Conductor turn never gives another run's end) and the
    exit `ended; no end was recorded`. Each boot, before its first tick, writes that `run.ended` for
    every run left without one (a run Symphony held when it quit, say to install an update) but a run
    on a host Symphony still keeps a spec for, which goes on and writes its own end, once,
    at that same time, with the `tokens` its row in the run list last kept for it (left out when it
    kept none) and `counted: false`, so the ticket's budget and token totals count the run while it
    counts toward no loop limit. `verdict` is the
    newest `verdict.recorded` naming the run (`{kind, outcome, head, at}`), else null. A run whose events span two pages shows
    on each with that page's events and its whole header; the client merges by `run_id`.
  - `since` (a `seq`, exclusive) pages: `next_since` is the `seq` of the last event returned (the
    `since` given, or null, on an empty page). The cursor is the write order, never `at`: an event
    can be written with an `at` equal to or earlier than one already served, and the next page still
    serves it, so paging with `next_since` returns every event exactly once. `at` is for display.
  - `types` is a comma-separated list of catalog types, `run_id` keeps one run's events, and `limit`
    defaults to 50 and is capped at 200.
  - The identifier resolves through the ticket's state record in that repo: a ticket with none is
    `404` `ticket_not_found`. An unknown type, a bad `since`, a `limit` that is not a positive
    integer or a `group` other than `run` is `400` `invalid_query`. Other methods are `405`.

- `GET /api/v1/stream?repo_key=&issue_identifier=`
  - The live channel: a `text/event-stream` response that stays open and tells the client the moment
    an event is written to a ticket's history (Section 4.1.11), so the Director's app reads only
    what is new instead of polling. Read-only and served like the events feed.
  - One message per written event: `event: ticket`, `id:` the event's id, and `data:` a notice as
    JSON: `repo_key`, `issue_id`, `issue_identifier` (null when the ticket's state record doesn't
    know it), `event_id`, `type` and `at`. The notice carries no payload: the client reads the
    events feed for it.
  - A comment line `: keep-alive` every 15 seconds keeps an idle connection open and lets the
    client notice a dead one.
  - `repo_key` and `issue_identifier` each keep only the notices that carry them; without either,
    every ticket's notices come.
  - A change of the dispatch queue or of its slots is its own message, `event: queue`, with no `id:`
    and `data:` a notice as JSON: `change` (`order` after a ticket moved in the queue, with its
    `issue_id` and `issue_identifier`; `slots` after the slot count changed, with the new `count`;
    later writes name their own, such as a Start or a Stop) and `at`. The write path sends it right
    after its write, never on a refused one, so the client reads the queue again at once. The queue is
    global, so every stream gets it, whatever its `repo_key` and `issue_identifier`.
  - A `slots` notice about one ticket carries its `issue_id`, `issue_identifier`, the slot's number
    (`slot`) and `by`, what changed it: `start` (a person's Start, with the tickets it `displaced`),
    `stop` (a person's Stop), `done` (the ticket in the slot is done; `ended` for another terminal
    state), with `freed` (true when no ticket keeps the slot) and `held_by` (the epic that keeps it,
    when one does), `pass` (the dispatch gave an epic's next sub-ticket the slot the epic keeps,
    `through` naming the epic) and `take` (the dispatch gave a ticket a free slot). Fields are only
    added to a notice, never renamed or removed.
  - When the client goes away a write fails, and the response ends and unsubscribes. Other methods
    are `405`. An older Symphony without the channel answers `404`, and the app keeps polling.

- `GET /api/v1/artifacts/<id>`, `GET /api/v1/artifacts/<id>/meta` and `GET /api/v1/artifacts/<id>/lines`
  - An artifact (Section 4.1.12) by id, read-only and served like the events feed. The first answers
    its bytes, sent from the file, with the artifact's `mime` as `Content-Type` (`; charset=utf-8`
    for text and JSON lines), `Cache-Control: public, max-age=31536000, immutable`,
    `X-Content-Type-Options: nosniff` and `Content-Disposition: inline` with the label as file name
    (`attachment` for `application/octet-stream`). The second answers its metadata: `id`, `mime`,
    `bytes`, `label`, `kind`, `repo_key`, `issue_id`, `run_id`, `captured_at`, `projections`,
    `expired`, `expired_at` and `references`. The third answers a session transcript (a `transcript`
    artifact holding a Claude Code session, as a `run.ended` keeps it) as the lines a step's
    transcript holds, JSON lines cached as the bytes are, so the Director reads the whole session of a
    run that walks no steps; it is `404` for an artifact of another kind.
  - An expired artifact, or one whose file is gone (the store then marks it expired), is `410` on
    each, with the metadata and an `error` (`artifact_expired`) in the body. An id that is not 64
    lowercase hex characters is `404` `artifact_not_found` before any store or filesystem lookup, so
    no path can be traversed; so is an unknown id. Other methods are `405`.

- `GET /api/v1/repos/<repo_key>/issues/<issue_identifier>/transcript`
  - Returns transcript metadata and events for a running, retrying, or watched issue in the selected
    repository.
  - Implementations SHOULD include persisted transcript-file events plus any retained in-memory
    transcript buffer, in chronological order where possible.
  - `GET /api/v1/issues/<issue_identifier>/transcript` MAY be supported as a current/default-repository
    shortcut.
  - An issue that is not in the current state (a finished one) MUST be answered from its record: `events` of
    the newest run that kept a transcript, its `run_id`, and `runs`, every ended run that kept one, newest
    first, each with its `transcripts`' artifacts.
  - If neither the current state nor the issue's record holds a transcript, return `404` with an error response.

- `POST /api/v1/refresh`
  - Queues an immediate tracker poll + reconciliation cycle (best-effort trigger; implementations
    MAY coalesce repeated requests).
  - Suggested request body: empty body or `{}`.
  - Suggested response (`202 Accepted`) shape:

    ```json
    {
      "queued": true,
      "coalesced": false,
      "requested_at": "2026-02-24T20:15:30Z",
      "operations": ["poll", "reconcile"]
    }
    ```

- `POST /api/v1/control/stop` (OPTIONAL)
  - Ends the running agent of `issue_identifier` (the identifier or the Linear id) and records the
    run as `stopped`, without changing the ticket's Linear state, and frees its slot in the call; a
    ticket that holds a slot with no live run is stopped the same way. The answer names the freed
    slot (`slot`). It answers `{"stopped": false}` when nothing runs on it and it holds no slot.
  - A stop is not a restart. Symphony's copy of the ticket still reads the state it had until a poll
    reads Linear again, so the stop pauses the ticket on a `person` reason that waits on the
    Director's Unblock: the dispatcher skips it (listed under `dispatch_skipped` with the reason's
    text, `Stopped by you at <time>. Unblock runs it again; Restart starts it over from main.`), and
    the stop asks for a poll at once. The pause is kept in the run store, so it survives a restart;
    beside it, and after it, the stop sets a `Blocked` hold of type `operator_stop`, so the ticket
    carries the `Blocked` label and the Inbox lists it as "Stopped by you".
  - Each poll reads the stopped tickets from their records. One that is gone, terminal or no longer
    in an active state, or whose state was taken from the board after the stop (a person's move there), loses
    the reason and its hold. A state Symphony or its Conductor writes (a merge, a red CI) is no person's move and
    leaves it stopped. One still active stays skipped until a person acts: `unblock` runs it again in place,
    `restart` starts it over, and the Director's `move`, or a decision that directs one, has it go on from there, each
    clearing the reason and the hold.

- `PUT /api/v1/control/files/<sha256>` (OPTIONAL)
  - Takes the bytes of a file to attach to a ticket, kept a day under their SHA-256; a body with another
    SHA-256 MUST be refused. `attachments` of `POST /api/v1/control/tickets` and `POST /api/v1/control/message`
    names files sent this way: each attachment a `name`, an optional `about` and its files by `path` and
    `sha256`. A name or path that is not a plain relative one MUST be refused, with nothing written.

- `POST /api/v1/control/message`, and its alias `POST /api/v1/control/note` (OPTIONAL)
  - Writes the Director's message to a ticket: `repo_key`, `issue_identifier` and `text`. The ticket
    resolves as the events feed resolves it. The message is a `message.sent` event (Section 4.1.11)
    whose actor is the person "the Director", since the control API authenticates one shared token.
    Each message is its own event; none replaces or hides another. Sending one never starts, stops or
    reorders a run, but on a ticket whose Conductor answers messages (`conductor.enabled` and the
    `message` junction): there no run is given the message, the Conductor's turn starts at once, in
    any state of the ticket and without taking a slot, and its reply is a `conductor.update`
    (`junction: "message"`) whose `parent` is the message. A ticket that has no plan and never ran
    (with the `grooming` junction on, not finished, no question open, every ticket it depends on done:
    until then the message waits for the Grooming of its first dispatch) is groomed first, outside any
    dispatch, and the message is answered once its plan exists; its first run then works from that
    plan and is not given the message. Its steps are the same loop a dispatch takes (Section 4.1.11),
    each starting at once after the one before; the message stays owed, is in the facts of each of
    them, and a step that fails is no failed try of the message. A message is the only way a filed ticket's
    ask changes: Symphony never reads its Linear description, title or comments back into it. That turn may record a new plan version and the message as an ask, steer or stop the
    working run, change the ticket's sub-tickets or waive a check; on a finished ticket it may only
    reply or have a new, related ticket created. A turn that fails is tried again with the reason
    in its facts, and after 3 failed tries Symphony's own reply says that nothing was done and why
    the last try failed.
  - Answers `200` `{"event": ...}` with the event as the feed shows it (`summary.title` "You wrote",
    and `read`, null until a run read it), and writes a `director_note` audit record (`event_id`, the
    text's first 500 characters). Text that is blank, or longer than the `message.sent` type's 100,000
    characters (as long as an ask), is `400` `invalid_note` with a message that says why; a ticket with no state record in
    that repo is `404` `ticket_not_found`; a request without `repo_key` or `issue_identifier` is `422`.
    None of them writes an event or an audit record. Unlike a stop's event, the message is the
    request: an answer other than `200` means it wasn't written.
  - The next run of the ticket, of any kind, is given every message no run was given yet, oldest
    first, at the top of its prompt, under a heading that says they come from the person and when
    each was written, and Symphony records a machine `message.read` for each (the message's event id
    and the run's id), keyed by the message: a message is given to one run as new, and later runs read
    it in the ticket's history summary. A run is given only the messages written before it started,
    however many prompts it builds (each step, a retry), so a message sent while it works waits for
    the next run; that run's own history summary leaves it out as well.
  - The ticket read carries `unread_messages`, the count no run read yet. The Director's ticket page
    shows each message as an entry of the timeline, from the events feed.
  - Each ticket's note from before messages (a person's `note`, read by a `note.read`) was turned into
    one `message.sent` at its time, with its `message.read` when a run had read it, once at startup.

- `POST /api/v1/control/looked` (OPTIONAL)
  - Marks that the person looked at a ticket now: `issue_identifier` and an optional `repo_key`. The
    mark is written on the ticket's state record, keyed by person (one today, the Director); it is a
    view mark, not history, so no event records it. Answers `200` with `issue_identifier`,
    `looked_at` and `new_since_looked` (`0`); a ticket with no record is `404` `ticket_not_found`
    (also when the record goes before the mark is written), a write the store refuses is `502`
    `store_error`, and a request without `issue_identifier` is `422`.
  - The ticket read carries `looked_at` and `new_since_looked`, the count of the ticket's events
    later than the mark, and each event of the events feed carries `new`. Before the person ever
    looked, every event is new.

- `POST /api/v1/control/dependency` (OPTIONAL)
  - Adds or removes a stored dependency (Stored dependencies, above): `issue_identifier` (the ticket
    that waits), `on` (the ticket it needs), `action` (`add` or `remove`) and, on an add, `kind`:
    `done` (it needs `on` merged) or `released` (installed and live). Adding a pair already stored
    with the other kind changes its kind. An add on a ticket that sits lower moves the waiting
    ticket to just below it in the same write. `POST /api/v1/control/blocker` (`issue_identifier`,
    `blocker`, `action`) keeps its request and answer and adds a `done` dependency.
  - Answers `200` with `action` (`add_dependency`, `remove_dependency`), `issue_identifier`, `on`,
    `kind` (null on a remove) and the ticket's `dependencies` (each `issue_identifier`, `title`,
    `state` and `kind`). A ticket Symphony doesn't track, a dependency on itself, one that closes a
    cycle, one on a finished ticket (a `released` one on a `Done` ticket is allowed), a pair already
    stored with that kind, or a remove of a pair not stored is `409` `move_not_allowed` with the
    reason; a missing parameter or a missing or unknown `kind` is `422`; a write the store refuses
    is `502` `store_error`. The open streams get the ticket's record change (`depends_on`) and, when
    the add moved a ticket, an `event: queue` notice (`change: order`) naming the moved ticket; the
    orchestrator walks its candidates again in the same call and polls the ticket's repository.
    Requires the control bearer token.

- `POST /api/v1/control/queue/move` (OPTIONAL)
  - Moves a ticket to another place in the stored dispatch queue, inside its scope (the top-level
    tickets, or its parent's sub-tickets): `issue_identifier` (identifier or id) and exactly one of
    `position` (`top` or `end`), `after` or `before` (a ticket of the same scope). It writes the
    ticket's sort key (a crowded spot rewrites the keys around it), and
    in the same call the orchestrator walks its candidates again and publishes its reads, so a read of
    `GET /api/v1/dispatch/order` or `GET /api/v1/home` made after the answer shows the new order, and
    a dispatch cycle runs at once. The open streams get an `event: queue` notice (`change: order`).
  - Answers `200` with `issue_id`, `issue_identifier`, `scope` (the parent's identifier, null at the
    top level) and the scope's tickets in their new `order`. A ticket that holds no place in the
    queue, a neighbour that is the ticket itself or sits in another scope, a queue that changed
    under the move, or an order that would put a ticket above one it depends on ("TP-978 depends on
    TP-977 and must stay below it.", nothing moves) is `409` `move_not_allowed` with the reason; a missing or unknown parameter, or a
    ticket or neighbour Symphony doesn't track, is `422`; a write the store refuses is `502`
    `store_error`. Requires the control bearer token.

- `POST /api/v1/control/slots` (OPTIONAL)
  - Sets the slot count (`execution.max_concurrent_agents`): `count`, a whole number from 1 to 6. It
    writes `execution.concurrency.max_total` in `symphony.yml` by editing that one line (or inserting
    the key when it is missing), keeping every other line, comment and the order, as the macOS app's
    Settings page does. The orchestrator reads it in the same call: a raised count fills the new slots
    in a dispatch cycle run at once; a lowered one stops no run, the tickets that hold slots keep them
    until they are done, and a freed slot is not given again while the slots used reach the count.
    The open streams get an `event: queue` notice (`change: slots`).
  - Answers `200` with `count` and the `slots` the reads now show (null when no orchestrator runs). A
    count outside 1 to 6 is `422` and leaves the file as it is; a file the line editor can't change
    (a section written inline, an unreadable file) is `502` `config_error` with why. Requires the
    control bearer token.

- `POST /api/v1/control/providers/:provider/reserve` (OPTIONAL)
  - Sets where new runs on a provider stop (`execution.providers.<provider>.reserve`): `percent`, a
    whole percent from 1 to 100 (95 is written as `0.95`), or null for no reserve. It writes that one
    line of Symphony's own `symphony.yml`, as the slot count is written, so a Director that names no
    `symphony.yml` of its own can change the reserve. The orchestrator reads the reserves again in the
    same call and decides the provider's holds at once, as a reload of a changed reserve does, so a
    state read made after the answer shows the new reserve.
  - Answers `200` with `provider`, `reserve` (the share, null for none) and `percent`. A provider whose
    usage Symphony doesn't read, a missing `percent` or one that isn't a whole number from 1 to 100 is
    `422` and leaves the file as it is; a file the line editor can't change is `502` `config_error`
    with why. Requires the control bearer token.

- `POST /api/v1/control/view` and `DELETE /api/v1/control/view/:id` (OPTIONAL)
  - Create a saved view (`name`, `filters`, `columns`, `sort`), update the one an `id` names (its
    creation time kept), or delete one. Each is validated against the ticket entity's column
    catalog: an unknown column, filter, situation or direction, or a missing name, is `400`
    `invalid_view` with the reason, and the reason for an unknown name lists the catalog's names; an
    `id` no view has is `404` `view_not_found`. They need the control bearer token and write no
    ticket event.

- `POST /api/v1/control/<move>` (the Director's moves, OPTIONAL)
  - The Mac app's Inbox makes the Director's Linear moves through Symphony, which holds the Linear
    key and the audit log. Like the other control endpoints they require the control bearer token.
  - Each takes `issue_identifier` (the identifier or the Linear id), reads the ticket, refuses a move
    its current state doesn't allow with `409` (`move_not_allowed` and a message that says why),
    posts its comment when it has one, makes the Linear move, writes a `director_move` audit record
    (`move`, `from_state`, `to_state`, the comment; `GET /api/v1/audit?type=director_move` lists
    them) and answers `200` with the states it moved between:

    | Move | From | To | Comment |
    | --- | --- | --- | --- |
    | `restart` | any open ticket | `In Progress`, after the reset | `reason` (required), posted before the move; the reset (close the pull requests, remove the workspaces) runs first, and a reset that fails answers `502` `restart_incomplete` and makes no move |
    | `backlog` | any open ticket | `Backlog` | `note` (optional), posted before the move |
    | `unblock` | any ticket waiting on an access, dispatch-loop, quiet-handoff or operator-stop hold | no move; the hold clears and the ticket continues in place | one comment, posted after the hold clears |
    | `decide` | any ticket waiting on a `Needs Decision` hold | no move, else the state `move` names (`rework` or `done`), through the guard | the answer, written to the Question `question_id` names (or the one the request comment `request_comment_id` names in its hidden line, still accepted) before any Linear request, then posted as a reply under the request comment; `picks` are required |
    | `undo` | the state the ticket's last move put it in | the state it came from; a `decide` also reopens its Question and sets its hold again | none |

  - `undo` takes back the last move on the ticket within 10 seconds of it, only while the ticket is
    still where the move put it; otherwise it answers `409`. A comment the move posted stays. A `restart` is never undoable: it
    closed the pull request and removed the workspace, neither of which comes
    back, so `undo` answers `409` and the ticket stays in `In Progress`.
  - `decide` reads the ticket from its record, so it answers with Linear down: the Question is
    answered (`question.answered`), the hold clears, and the Inbox drops the request's row at once.
    A reply Linear refuses is marked pending on the record (`question_answer`), and the reconciler
    posts it once Linear answers; the answer is on the ticket's record from the start. A `decide` is
    undoable whether or not it moved the ticket: `undo` reopens the Question (`question.reopened`),
    which pauses the ticket on it again, and the replies before the reopen no longer count; the
    Decisions entry of the answer taken back stays, but the PR watcher no longer reads it as an
    answer, and the protected paths it unlocked are no grant while the Question is open again.
  - A `decide` with no `issue_identifier` and a `question_id` answers the open question asked on
    Symphony itself or on a repository with that id: the first pick's answer is written to it
    (`question.answered` on the subject's own stream), its pause reason clears and the Inbox row
    goes; whoever asked acts on the answer at once (a release build's question has the build checked
    again, which reruns it on `Rerun the build`). It answers `{move, subject, repo_key,
    question_id, option, answered}`, `404` (`question_not_found`) when no such question is open,
    and `422` without `picks`.
  - A pick of `decide` may carry `text`, the person's own words: the pick then
    answers in those words, as the Inbox's "Answer in my own words…" does, so the Question is
    answered with them and the decision on the ticket shows them. An `answer` naming one of the
    Question's options stays the pick: the option decides what the answer does (a loop-guard
    question's "Run it again" runs the ticket again), and the words go with it. A pick whose
    `answer` is the own-words option ("In my own words", "Answer in my own words…") without `text`
    answers `422` and answers nothing.
  - One decision per Question: a `decide` on a Question already answered changes nothing and
    answers `200` with `already_decided: true` and the recorded `answer` and `option`. An answer
    that keeps a ticket held (a loop-guard question's "Keep it paused", or words) writes the kept
    pause with the answer, so the ticket is never free to dispatch in between, and its text says
    what the person did ("You kept it paused: …"). An answer in the person's own words, no option
    picked, to such a held question goes to the ticket's Conductor when its messages are the
    Conductor's: the words are recorded as the person's message naming the question, the ticket
    waits on that turn ("The Conductor is reading your answer: …"), and the turn acts on them. It
    moves the ticket, runs it again where it stands (`resume`, or a steer for the next run), asks
    its own question, or, when it cannot tell what the words ask, replies and has the question
    asked again; a turn that fails 3 times replies and asks it again too. So the ticket is never
    left paused with nothing running and nothing asked. When nobody reads the words (the Conductor
    or its `message` junction off, a ticket not groomed), they keep the ticket held ("You answered
    in your own words: …").
  - The answer to a question a run of the ticket asked (its agent's request, or a step of a run on
    a host; not the Conductor's own question, nor one whose decision moves the ticket), an option
    picked or the person's own words, goes to the ticket's Conductor the same way when its messages
    are the Conductor's: the answer is recorded as the person's message naming the question, and
    the ticket waits on that turn before the run goes on, so the turn carries out what the answer
    promises that only it can (a waiver of a check, the plan written again, a steer). A run on a
    host is sent the answer only once the turn ended. The answer is final: whatever the turn did,
    failed at or could not start for, the wait ends, the run goes on with the answer, and the
    question is never asked again.
  - A missing `issue_identifier`, `reason` or `picks`, or a `decide` with neither `question_id` nor
    `request_comment_id`, answers `422`, an
    unknown ticket `404`, and a
    Linear error `502`.
  - A move whose state write fails in Linear is made: it answers `200`, and the reconciler projects it
    to Linear again. A `decide` whose directed move is refused (the ticket's team has no such state, or
    its plan has open checks) answers `502` `move_incomplete` with a message that says the decision was
    recorded, and still writes its audit record, with `failed` naming the `move`.
  - Suggested response shape:

    ```json
    {
      "move": "backlog",
      "issue_id": "def456",
      "issue_identifier": "SHOP-330",
      "from_state": "Todo",
      "to_state": "Backlog",
      "moved": true,
      "commented": false,
      "undo_window_ms": 10000
    }
    ```

API design notes:

- The JSON shapes above are the RECOMMENDED baseline for interoperability and debugging ergonomics.
- Implementations MAY add fields, but SHOULD avoid breaking existing fields within a version.
- Endpoints SHOULD be read-only except for operational triggers like `/refresh`.
- Unsupported methods on defined routes SHOULD return `405 Method Not Allowed`.
- API errors SHOULD use a JSON envelope such as `{"error":{"code":"...","message":"..."}}`.
- If the dashboard is a client-side app, it SHOULD consume this API rather than duplicating state
  logic.

## 14. Failure Model and Recovery Strategy

### 14.1 Failure Classes

1. `Workflow/Config Failures`
   - Missing `symphony.yml`
   - Missing `WORKFLOW.md`
   - Invalid YAML or YAML front matter
   - Unsupported tracker kind or missing tracker credentials/project slug
   - Missing coding-agent executable

2. `Workspace Failures`
   - Workspace directory creation failure
   - Workspace population/synchronization failure (implementation-defined; can come from hooks)
   - Invalid workspace path configuration
   - Hook timeout/failure

3. `Agent Session Failures`
   - Startup handshake failure
   - Turn failed/cancelled
   - Turn timeout
   - User input requested and handled as failure by the implementation's documented policy
   - Subprocess exit
   - Stalled session (no activity)

4. `Tracker Failures`
   - API transport errors
   - Non-200 status
   - GraphQL errors
   - malformed payloads

5. `Observability Failures`
   - Snapshot timeout
   - Dashboard render errors
   - Log sink configuration failure

### 14.2 Recovery Behavior

- Dispatch validation failures:
  - Skip new dispatches.
  - Keep service alive.
  - Continue reconciliation where possible.

- Worker failures:
  - Convert to retries with exponential backoff.

- Tracker candidate-fetch failures:
  - Skip this tick.
  - Try again on next tick.

- Reconciliation state-refresh failures:
  - Keep current workers.
  - Retry on next tick.

- Dashboard/log failures:
  - Do not crash the orchestrator.

### 14.3 Partial State Recovery (Restart)

Scheduler decisions remain owned by the live orchestrator process, but implementations MAY persist
retry queue rows, run history, session metadata, and aggregate totals in a durable store.
Restart recovery means the service can resume useful operation by polling tracker state, reusing
preserved workspaces, and rehydrating persisted retry queue entries. It does not mean live worker
processes survive process restart.

After restart:

- Retry timers SHOULD be re-created from durable retry queue rows when a durable store is enabled.
- Previously running sessions are not assumed recoverable; they SHOULD remain visible in run history
  and MAY be marked failed/interrupted.
- Run history records SHOULD include the run kind and the model and effort the run started with.
  QA runs record `qa`; Code Review's reviewer runs inside the Code Review run, whose record SHOULD
  also include the reviewer's kind, model and effort (`reviewer_profile`).
- Service recovers by:
  - startup terminal workspace cleanup
  - durable retry queue hydration
  - fresh polling of active issues
  - re-dispatching eligible work

### 14.4 Operator Intervention Points

Operators can control behavior by:

- Editing `symphony.yml` (operator/runtime settings).
- Editing `WORKFLOW.md` (repo prompt and repo-local front matter). With the default
  `workflow_source: ref`, edits take effect once pushed to the repo's base branch; with
  `workflow_source: local`, local edits apply directly.
- `WORKFLOW.md` changes are detected by repo workflow stores and re-applied automatically without
  restart according to Section 6.2.
- Changing issue states in the tracker:
  - terminal state -> running session is stopped and workspace cleaned when reconciled
  - non-active state -> running session is stopped without cleanup
- Restarting the service for process recovery, deployment, or settings that require listener or
  supervisor rebinding.

## 15. Security and Operational Safety

### 15.1 Trust Boundary Assumption

Each implementation defines its own trust boundary.

Operational safety requirements:

- Implementations SHOULD state clearly whether they are intended for trusted environments, more
  restrictive environments, or both.
- Implementations SHOULD state clearly whether they rely on auto-approved actions, operator
  approvals, stricter sandboxing, or some combination of those controls.
- Workspace isolation and path validation are important baseline controls, but they are not a
  substitute for whatever approval and sandbox policy an implementation chooses.

### 15.2 Filesystem Safety Requirements

Mandatory:

- Workspace path MUST remain under configured workspace root.
- Coding-agent cwd MUST be the per-issue workspace path for the current run.
- Workspace directory names MUST use sanitized identifiers.

RECOMMENDED additional hardening for ports:

- Run under a dedicated OS user.
- Restrict workspace root permissions.
- Mount workspace root on a dedicated volume if possible.

### 15.3 Secret Handling

- Support `$VAR` indirection in supported `symphony.yml` and repo workflow config values.
- Do not log API tokens or secret env values.
- Validate presence of secrets without printing them.

### 15.4 Hook Script Safety

Workspace hooks are arbitrary shell scripts from `WORKFLOW.md`.

Implications:

- Hooks are fully trusted configuration.
- Hooks run inside the workspace directory.
- Hook output SHOULD be truncated in logs.
- Hook timeouts are REQUIRED to avoid hanging the orchestrator.

### 15.5 Harness Hardening Guidance

Running coding agents against repositories, issue trackers, and other inputs that can contain
sensitive data or externally-controlled content can be dangerous. A permissive deployment can lead
to data leaks, destructive mutations, or full machine compromise if the agent is induced to execute
harmful commands or use overly-powerful integrations.

Implementations SHOULD explicitly evaluate their own risk profile and harden the execution harness
where appropriate. This specification intentionally does not mandate a single hardening posture, but
implementations SHOULD NOT assume that tracker data, repository contents, prompt inputs, or tool
arguments are fully trustworthy just because they originate inside a normal workflow.

Possible hardening measures include:

- Tightening agent approval and sandbox settings described elsewhere in this specification instead
  of running with a maximally permissive configuration.
- Adding external isolation layers such as OS/container/VM sandboxing, network restrictions, or
  separate credentials beyond the built-in agent policy controls.
- Filtering which Linear issues, projects, teams, labels, or other tracker sources are eligible for
  dispatch so untrusted or out-of-scope tasks do not automatically reach the agent.
- Narrowing scoped Linear tools so they can only read or mutate data for the current issue, rather
  than exposing general workspace-wide tracker access.
- Reducing the set of client-side tools, credentials, filesystem paths, and network destinations
  available to the agent to the minimum needed for the workflow.
- Keeping agent runtime credentials/configuration readable only by the runtime process when needed,
  while denying command/tool reads of those same files through sandbox profiles.
- Preventing prompts, tracker text, and comments from becoming process-list or audit-log leaks by
  using stdin/private temporary files, redaction, truncation, and untrusted-input wrappers.
- Restricting public artifact uploads and externally visible tracker attachments by host,
  extension, path containment, and secret scanning before network transfer.

The correct controls are deployment-specific, but implementations SHOULD document them clearly and
treat harness hardening as part of the core safety model rather than an optional afterthought.

## 16. Reference Algorithms (Language-Agnostic)

### 16.1 Service Startup

```text
function start_service():
  configure_logging()
  start_observability_outputs()
  system_config = load_and_validate_symphony_yml()
  start_repo_workflow_stores(system_config.repos)
  start_repo_workflow_watchers(on_change=reload_repo_workflow)

  state = {
    repo_key: primary_repo_key(system_config.repos),
    poll_interval_ms: get_config_poll_interval_ms(),
    max_concurrent_agents: get_config_max_concurrent_agents(),
    running: {},
    claimed: set(),
    retry_attempts: {},
    completed: set(),
    completed_run_metadata: {},
    watching: {},
    conflicts: {},
    repo_poll_cache: {},
    repo_poll_due_at_ms: {},
    codex_totals: {input_tokens: 0, output_tokens: 0, total_tokens: 0, seconds_running: 0},
    codex_rate_limits: null
  }

  validation = validate_dispatch_config()
  if validation is not ok:
    log_validation_error(validation)
    fail_startup(validation)

  startup_terminal_workspace_cleanup()
  schedule_tick(delay_ms=0)

  event_loop(state)
```

### 16.2 Poll-and-Dispatch Tick

```text
on_tick(state):
  state = reconcile_running_issues(state)
  state = reconcile_watching_issues(state)

  validation = validate_dispatch_config()
  if validation is not ok:
    log_validation_error(validation)
    notify_observers()
    schedule_tick(state.poll_interval_ms)
    return state

  buckets = tracker.poll_candidate_issue_buckets(config.repos, state.repo_poll_cache)
  if buckets failed:
    log_tracker_error()
    notify_observers()
    schedule_tick(state.poll_interval_ms)
    return state

  state.conflicts = index_by_issue_id(buckets.conflicts)

  for issue in sort_for_dispatch(buckets.dispatchable):
    if no_available_slots(state):
      break

    if should_dispatch(issue, state):
      state = dispatch_issue(issue, state, attempt=null)

  notify_observers()
  schedule_tick(state.poll_interval_ms)
  return state
```

```text
function reconcile_watching_issues(state):
  issue_ids = keys(state.completed_run_metadata) union keys(state.watching)
  issue_ids = issue_ids excluding keys(state.retry_attempts)
  if issue_ids is empty:
    return state

  refreshed = tracker.fetch_issue_states_by_ids(issue_ids)
  if refreshed failed:
    log_warning("keep watched issues")
    return state

  for issue in refreshed:
    if issue.state in terminal_states:
      state.completed.remove(issue.id)
      state.completed_run_metadata.remove(issue.id)
      state.watching.remove(issue.id)
    else if issue.state in active_states:
      state.watching.remove(issue.id)
    else if issue.state not in active_states:
      metadata = state.completed_run_metadata[issue.id] or state.watching[issue.id] or {}
      state.watching[issue.id] = {
        identifier: issue.identifier or metadata.identifier or issue.id,
        state: issue.state,
        url: issue.url or metadata.url,
        last_ran_at: metadata.last_ran_at or now_utc(),
        transcript_buffer: metadata.transcript_buffer or []
      }

  remove missing issue IDs from completed_run_metadata and watching
  return state
```

### 16.3 Reconcile Active Runs

```text
function reconcile_running_issues(state):
  state = reconcile_stalled_runs(state)

  running_ids = keys(state.running)
  if running_ids is empty:
    return state

  refreshed = tracker.fetch_issue_states_by_ids(running_ids)
  if refreshed failed:
    log_debug("keep workers running")
    return state

  for issue in refreshed:
    if issue.state in terminal_states:
      state = terminate_running_issue(state, issue.id, cleanup_workspace=true)
    else if issue.state in active_states:
      state.running[issue.id].issue = issue
    else:
      state.completed.add(issue.id)
      state.completed_run_metadata[issue.id] = {last_ran_at: now_utc()}
      state = terminate_running_issue(state, issue.id, cleanup_workspace=false)

  return state
```

```text
function watchdog_tick(state):
  if watchdog.enabled is false:
    return state

  for each (issue_id, running_entry) in state.running:
    if running_entry.workspace_hook is not null:
      elapsed_ms = now_utc() - running_entry.workspace_hook.deadline
    else:
      clock = max(running_entry.last_event_at,
                  latest deadline of running_entry.pending_tool_calls, if any)
      elapsed_ms = now_utc() - clock
    if elapsed_ms >= watchdog.no_progress_threshold_ms:
      agent.stop_session(running_entry.agent_session)
      run_hook_best_effort("after_run", running_entry.workspace_path)
      emit_event("run_stuck", issue_id, {elapsed_ms})
      state = terminate_running_issue(state, issue_id, status="timeout")
      state = schedule_retry(state, issue_id, next_attempt_from(running_entry), {
        reason: "stuck",
        elapsed_ms: elapsed_ms
      })

  return state
```

### 16.4 Dispatch One Issue

```text
function dispatch_issue(issue, state, attempt):
  repo_key = issue.repo_key or state.repo_key
  run_id = new_run_id(issue.id)
  verification = null
  if config.verification.enabled:
    verification = verification_port_pool.allocate(issue, run_id, config.verification.port_allocation.range)
    if verification exhausted:
      log_warning("verification port range exhausted")
      return schedule_retry(state, issue.id, next_attempt(attempt), {
        identifier: issue.identifier,
        error: "verification port allocation exhausted"
      })

  worker = spawn_worker(
    fn -> run_agent_attempt(issue, attempt, parent_orchestrator_pid, verification, repo_key) end
  )

  if worker spawn failed:
    return schedule_retry(state, issue.id, next_attempt(attempt), {
      identifier: issue.identifier,
      error: "failed to spawn agent"
    })

  state.running[issue.id] = {
    worker_handle,
    monitor_handle,
    repo_key: repo_key,
    identifier: issue.identifier,
    issue,
    session_id: null,
    codex_app_server_pid: null,
    last_codex_message: null,
    last_codex_event: null,
    last_codex_timestamp: null,
    input_tokens: 0,
    uncached_input_tokens: 0,
    cached_input_tokens: 0,
    cache_creation_input_tokens: 0,
    output_tokens: 0,
    total_tokens: 0,
    last_reported_uncached_input_tokens: 0,
    last_reported_cached_input_tokens: 0,
    last_reported_cache_creation_input_tokens: 0,
    last_reported_output_tokens: 0,
    last_reported_total_tokens: 0,
    retry_attempt: normalize_attempt(attempt),
    started_at: now_utc()
  }

  state.claimed.add(issue.id)
  state.retry_attempts.remove(issue.id)
  return state
```

### 16.5 Worker Attempt (Workspace + Prompt + Agent)

```text
function run_agent_attempt(issue, attempt, orchestrator_channel, verification, repo_key):
  workspace = workspace_manager.create_for_issue(issue.identifier, repo_key)
  if workspace failed:
    fail_worker("workspace error")

  hook_env = verification_env(verification)

  if run_hook("before_run", workspace.path, env=hook_env) failed:
    fail_worker("before_run hook error")

  dev_server = null
  if verification and config.verification.dev_server.start_cmd:
    if config.verification.dev_server.build_cmd and
       sandboxed_build(config.verification.dev_server.build_cmd, cwd=workspace.path, env=hook_env) failed:
      run_hook_best_effort("after_run", workspace.path, env=hook_env)
      verification_port_pool.release(verification)
      fail_worker("verification_failed")
    dev_server = dev_server.start(
      command=config.verification.dev_server.start_cmd,
      cwd=workspace.path,
      env=hook_env,
      process_group=true
    )
    if dev_server failed health check:
      run_hook_best_effort("after_run", workspace.path, env=hook_env)
      verification_port_pool.release(verification)
      fail_worker("verification_failed")

  session = agent_adapter.start_session(workspace=workspace.path)
  if session failed:
    run_hook_best_effort("after_run", workspace.path, env=hook_env)
    dev_server.stop_best_effort(dev_server)
    verification_port_pool.release(verification)
    fail_worker("agent session startup error")

  max_turns = config.execution.limits.max_turns
  turn_number = 1

  while true:
    prompt = build_turn_prompt(workflow_template, issue, attempt, turn_number, max_turns)
    if prompt failed:
      agent_adapter.stop_session(session)
      run_hook_best_effort("after_run", workspace.path, env=hook_env)
      dev_server.stop_best_effort(dev_server)
      verification_port_pool.release(verification)
      fail_worker("prompt error")

    turn_result = agent_adapter.run_turn(
      session=session,
      prompt=prompt,
      issue=issue,
      on_message=(msg) -> send(orchestrator_channel, {agent_update, issue.id, msg})
    )

    if turn_result failed:
      agent_adapter.stop_session(session)
      run_hook_best_effort("after_run", workspace.path, env=hook_env)
      dev_server.stop_best_effort(dev_server)
      verification_port_pool.release(verification)
      fail_worker("agent turn error")

    -- The run keeps the issue it started with (its repo_key included) and never reads it from
    -- the tracker again: what it must know after a turn comes from Symphony's record.
    record = ticket_record.get(issue.repo_key, issue.id)
    if record is missing:
      break

    if record.phase is not active:
      break

    if turn_number >= max_turns:
      break

    turn_number = turn_number + 1

  agent_adapter.stop_session(session)
  run_hook_best_effort("after_run", workspace.path, env=hook_env)
  dev_server.stop_best_effort(dev_server)
  verification_port_pool.release(verification)

  exit_normal()
```

### 16.6 Worker Exit and Retry Handling

```text
on_worker_exit(issue_id, reason, state):
  running_entry = state.running.remove(issue_id)
  verification_port_pool.release(running_entry.verification)
  state = add_runtime_seconds_to_totals(state, running_entry)

  if reason == normal:
    state.completed.add(issue_id)  # bookkeeping only
    state.completed_run_metadata[issue_id] = {
      identifier: running_entry.identifier,
      url: running_entry.issue.url,
      last_ran_at: now_utc()
    }
    state = schedule_retry(state, issue_id, 1, {
      identifier: running_entry.identifier,
      delay_type: continuation
    })
  else:
    state = schedule_retry(state, issue_id, next_attempt_from(running_entry), {
      identifier: running_entry.identifier,
      error: format("worker exited: %reason")
    })

  notify_observers()
  return state
```

```text
on_retry_timer(issue_id, state):
  retry_entry = state.retry_attempts.pop(issue_id)
  if missing:
    return state

  candidates = records.candidates()
  if fetch failed:
    return schedule_retry(state, issue_id, retry_entry.attempt + 1, {
      identifier: retry_entry.identifier,
      error: "retry poll failed"
    })

  issue = find_by_id(candidates, issue_id)
  if issue is null:
    state.claimed.remove(issue_id)
    state.completed.remove(issue_id)
    state.completed_run_metadata.remove(issue_id)
    state.watching.remove(issue_id)
    return state

  if issue.state in terminal_states:
    state.claimed.remove(issue_id)
    state.completed.remove(issue_id)
    state.completed_run_metadata.remove(issue_id)
    state.watching.remove(issue_id)
    return state

  if issue.state not in active_states:
    state.claimed.remove(issue_id)
    metadata = state.completed_run_metadata[issue_id] or state.watching[issue_id] or {}
    state.watching[issue_id] = {
      identifier: issue.identifier or metadata.identifier or issue_id,
      state: issue.state,
      url: issue.url or metadata.url,
      last_ran_at: metadata.last_ran_at or now_utc()
    }
    return state

  if available_slots(state) == 0:
    state.claimed.remove(issue_id)
    state.slot_waiting[issue_id] = {
      attempt: retry_entry.attempt,
      reason: "no available orchestrator slots"
    }
    return state

  return dispatch_issue(issue, state, attempt=retry_entry.attempt)
```

## 17. Test and Validation Matrix

A conforming implementation SHOULD include tests that cover the behaviors defined in this
specification.

Validation profiles:

- `Core Conformance`: deterministic tests REQUIRED for all conforming implementations.
- `Extension Conformance`: REQUIRED only for OPTIONAL features that an implementation chooses to
  ship.
- `Real Integration Profile`: environment-dependent smoke/integration checks RECOMMENDED before
  production use.

Unless otherwise noted, Sections 17.1 through 17.7 are `Core Conformance`. Bullets that begin with
`If ... is implemented` are `Extension Conformance`.

Where checks run is split by cost, not by kind. Agents (executor, rework and CI-fix runs) run cheap,
targeted checks locally before each push: format, compile with warnings as errors, lint, and the
tests for the changed code. The full test suite, the coverage threshold and Dialyzer run only in
CI, which is the merge gate; Code Review's reviewer and the QA agent run no test suites
at all. A repository workflow MAY let an agent run the full gate locally for a change to shared
infrastructure.

### 17.1 Workflow and Config Parsing

- Operator config path precedence:
  - explicit `--config`/runtime path is used when provided
  - cwd default is `symphony.yml` when no explicit runtime path is provided
- Repo workflow path resolution uses `repositories[].workflow`. The CLI does not
  accept a workflow path; it is read only from `symphony.yml`.
- Repo workflow file changes are detected and trigger re-read/re-apply without restart
- Repo-scoped settings and prompt rendering select the workflow for the routed `repo_key`
- Invalid workflow reload keeps last known good effective configuration and emits an
  operator-visible error
- Missing `symphony.yml` returns typed error
- Missing `WORKFLOW.md` returns typed error
- Invalid `symphony.yml` YAML returns typed error
- Invalid YAML front matter returns typed error
- Front matter non-map returns typed error
- Config defaults apply when OPTIONAL values are missing
- `issues.provider` validation enforces currently supported kinds (`linear`, `memory`)
- `issues.linear.api_key` works (including `$VAR` indirection)
- `$VAR` resolution works for issue provider API key and path values
- `~` path expansion works
- Every run kind resolves a harness, a provider, a model and a command; a missing one is an error
  that names the entry
- A harness command is preserved as a shell command string
- Codex `execution.permissions.approval_policy="never"` is rejected; `auto_approve_all` is the unattended
  auto-approval switch
- `execution.permissions.outer_sandbox.kind="srt"` is rejected for non-Codex agents and with open network mode
- Workspace attachment public-upload extensions are normalized and validated as extensions
- Per-state concurrency override map normalizes state names and rejects invalid values
- Prompt template renders `issue`, `attempt`, `agent`, and `repo_key`
- Prompt rendering fails on unknown variables (strict mode)

### 17.2 Workspace Manager and Safety

- Deterministic workspace path per issue identifier
- Missing workspace directory is created
- Existing workspace directory is reused
- Existing non-directory path at workspace location is handled safely (replace or fail per
  implementation policy)
- OPTIONAL workspace population/synchronization errors are surfaced
- `after_create` hook runs on new workspace creation, and again on a reused workspace (local or on
  an SSH worker) whose `after_create` has not yet succeeded; workspace removal removes its pending
  marker
- Local `after_create` timeout is retried once within the same attempt; a second timeout fails
  creation; an `after_create` timeout on an SSH worker fails creation without a retry
- `before_run` hook runs before each attempt and failure/timeouts abort the current attempt
- `after_run` hook runs after each attempt and failure/timeouts are logged and ignored
- `before_remove` hook runs on cleanup and failures/timeouts are ignored
- Workspace path sanitization and root containment invariants are enforced before agent launch
- Agent launch uses the per-issue workspace path as cwd and rejects out-of-root paths
- Shared sandbox read/write deny lists include mounted volumes, host credential stores, macOS
  admin/persistence/keychain paths, and selected agent runtime auth/config files
- Sensitive-path detection rejects obvious secret paths, mounted-volume paths, `.env*`, `*.pem`,
  and `*.key`

### 17.3 Issue Tracker Client

- Candidate issue fetch uses active states plus tracker-level and repo-level Linear selectors.
- Linear project slug queries use the specified project filter field (`slugId`).
- Per-repo candidate fetch tags returned issues with `repo_key`.
- Duplicate issue IDs across repo candidate result sets become conflict rows and are excluded from
  dispatch.
- Pagination preserves order across multiple pages
- Blockers are normalized from inverse relations of type `blocks`
- Labels are normalized to lowercase
- Issue state refresh by ID returns minimal normalized issues
- Issue state refresh query uses GraphQL ID typing (`[ID!]`) as specified in Section 11.2
- Error mapping for request errors, non-200, GraphQL errors, malformed payloads

### 17.4 Orchestrator Dispatch, Reconciliation, and Retry

- Dispatch order is the stored queue order: each issue's sort key orders it at the top level or
  among its parent's sub-issues, inside the parent's place; a new issue joins at the end of its
  scope, a change of priority moves no issue, an issue a gate holds keeps its place, and the keys
  survive a restart
- A move writes the moved issue's key only, unless the spot is too crowded: then only the issues
  around it are rewritten, evenly spaced and in the same order
- A stored dependency is kept apart from the tracker's blockers and no read of the tracker changes
  it; added on an issue that sits lower, it moves the depending issue to just below it; an unmet one
  holds the issue from dispatch and reads "Blocked by" the issue it waits on; an issue that holds a
  slot keeps it, the first of the queue takes the free slot and waits there, and the first pass that
  finds it met lets the issue start; an issue that has not started and waits on a dependency that
  needs a slot takes none and gives back one it was given, so the dependency starts through it
- Splits, run-filed sub-issues, the Director's blockers and the agent tools write stored
  dependencies and no tracker blocker link; the first start converts the recorded `after` of open
  sub-issues
- The first start on a store without places places its open issues once, started ones in front; the
  first start on a store with integer places turns them into sort keys in the same order
- A ticket holds its slot from its first run until it is done, through every phase, machine step,
  agent turn and question to the person, and with no live run; with 1 slot no other ticket starts
  meanwhile
- A ticket gives its slot up when it is done, leaves the active states or a person stops it; it
  keeps it while it waits on a dependency or its sub-tickets, unless it has not started and the
  dependency needs that slot; the freed slot goes to the next ticket
- A ticket's sub-tickets run through its slot, one at a time with 1 slot; an extra free slot goes in
  queue order to the first ticket that can start, the parent's next ready sub-ticket first when the
  parent is at the top, and comes back when that sub-ticket is done
- A fix ticket filed for a ticket in the middle of its work is its sub-ticket and runs through its slot
- With 1 slot, the ticket a holder waits on outside its own tree (a block report's ticket, a stored
  dependency added mid-work) runs through the holder's slot, and the two count as one used slot, also
  after a restart
- A `Merging` ticket keeps its slot and gets no allowance of its own
- A retry that finds no slot keeps its attempt, gets no backoff, and starts on the first poll after
  a slot frees
- `Todo` issue with non-terminal blockers is not eligible
- `Todo` issue with terminal blockers is eligible
- plan parent with a non-terminal sub-issue is not eligible; once every sub-issue
  is terminal it is eligible
- a plan parent in the waiting state whose sub-issues are all terminal, or that has none left (each
  re-parented to another epic or deleted), moves to `Epic Review`; a non-plan ticket the merge put
  there with none left moves to `Done` on every poll, whether or not a slot is free or a dispatch
  pass runs, so the first poll after a start also closes one left waiting; its status reads
  "Closing", never "The epic review is next"
- a parent's sub-issue list follows its sub-tickets' records: a sub-ticket Symphony files under it
  and each phase Symphony writes on one update the parent's entry for it, with no read of Linear
- Active-state issue refresh updates running entry state
- Non-active state stops running agent without workspace cleanup
- Terminal state stops running agent and cleans workspace
- Reconciliation with no running issues is a no-op
- Normal worker exit schedules a short continuation retry (attempt 1)
- Abnormal worker exit increments retries with 10s-based exponential backoff
- A setup block (`verification_failed` before the first turn) is not retried: self-heal files or
  reuses the fix ticket and holds the ticket on it
- Retry backoff cap uses configured `execution.limits.retry_backoff_max_ms`
- Retry queue entries include attempt, due time, identifier, and error
- Completed issues in non-active, non-terminal states appear as watching rows
- Terminal completed issues are removed from watching rows
- First-turn stall detection kills never-started sessions and schedules retry
- Stall detection and the watchdog wait for a running workspace hook's deadline
- Watchdog no-progress detection stops stuck sessions, runs `after_run`, emits `run_stuck`, and
  schedules retry
- Slot exhaustion requeues retries with explicit error reason
- If a snapshot API is implemented, it returns running rows, watching rows, retry rows, token totals,
  and rate limits
- If a snapshot API is implemented, timeout/unavailable cases are surfaced

### 17.5 Coding-Agent Adapter Client

- Launch command uses workspace cwd and follows the launch semantics of the run's harness.
- Codex launch invokes `bash -lc <command>` locally. If wrapped by SRT through
  `execution.permissions.outer_sandbox`, the local wrapper uses `bash --noprofile --norc -c`.
- Codex launch preserves configured args while injecting the generated `workspace_write`
  permission profile
- Claude launch parses the command, appends stream-json print arguments and then the run's
  `--model` / `--effort` (when set), feeds prompt input over
  stdin from a private temporary file, and enforces `execution.timeouts.command_ms` after streamed
  tool-use events.
- Claude prompt text is not present in local process argv or remote SSH argv
- Session startup follows the configured adapter protocol.
- Client identity/capability payloads are valid when the configured adapter protocol requires them.
- Policy-related startup payloads use the implementation's documented approval/sandbox settings
- Thread and turn identities exposed by the targeted protocol are extracted and used to emit
  `session_started`
- Request/response read timeout is enforced
- Turn timeout is enforced
- Transport framing required by the targeted protocol is handled correctly
- For stdio-based transports, stdout draining is kept separate from protocol event processing, and
  diagnostic stderr handling is kept separate from the protocol stream
- Command/file-change approvals are handled according to the implementation's documented policy
- Unsupported dynamic tool calls are rejected without stalling the session
- User input requests are handled according to the implementation's documented policy and do not
  stall indefinitely
- Usage and rate-limit telemetry exposed by the targeted protocol is extracted
- Approval, user-input-required, usage, and rate-limit signals are interpreted according to the
  targeted protocol
- If client-side tools are implemented, session startup advertises the supported tool specs using
  the configured adapter protocol
- If scoped Linear client-side tool extensions are implemented:
  - tool specs are advertised with protocol-safe names
  - removed legacy tool names such as `linear_set_assignee` are not advertised
  - prompt-supplied issue ids are rejected because tools are scoped to the current issue
  - current-issue reads, state changes, comments, and attachments execute against configured Linear
    auth
  - comment bodies returned to the agent are secret-redacted before prompt-safety wrapping
  - public file uploads require an explicit option and a configured safe extension
  - URL attachments are restricted to configured exact HTTP(S) hosts
  - invalid arguments, missing auth, and transport failures return structured failure payloads
  - unsupported tool names still fail without stalling the session

### 17.6 Observability

- Validation failures are operator-visible
- Structured logging includes issue/session context fields
- Logging sink failures do not crash orchestration
- Token/rate-limit aggregation remains correct across repeated agent updates
- If a human-readable status surface is implemented, it is driven from orchestrator state and does
  not affect correctness
- If humanized event summaries are implemented, they cover key wrapper/agent event classes without
  changing orchestrator behavior

### 17.7 CLI and Host Lifecycle

- Service CLI takes no positional arguments. Repo workflow paths are read only from `symphony.yml`.
- CLI accepts a `symphony init [--force]` subcommand that scaffolds a deterministic
  `symphony.yml`, refuses to overwrite an existing file without `--force`, and exits without
  starting the runtime.
- CLI accepts a `symphony check [--config path]` subcommand that loads `symphony.yml` and every
  configured repo `WORKFLOW.md` through the same validation the service runs at startup, without
  starting the runtime or contacting the tracker or GitHub. It exits `0` and prints
  `Config OK: <path>` when valid, and exits `1` with the error on stderr when the file is missing
  or invalid. `symphony check --migrate` checks what the file reads as once migrated, on a hidden copy, leaving
  the file alone, prints `Migrated: <note>` for each key it moved, and names every key it can't read
  with its line. `symphony config migrate` rewrites the file in place with a backup beside it
  (`<file>.before-v<version>`) and a comment naming the ticket, and the service and `symphony run` do
  the same once at start, logging a note. It first prints its build on stderr, `Symphony <version>` and the short commit in
  parentheses when the build records one. For a `workflow_source: ref` repo it validates the `WORKFLOW.md` startup would use:
  the file committed on the base branch ref when it parses and renders (as last fetched; `check` does not fetch
  or write the snapshot), otherwise the last good snapshot or the file on disk. Errors name the
  file and key and never print secret values. A `workspace.source`
  repo whose clone does not exist yet is checked without its `WORKFLOW.md` (the service clones it
  at startup before reading it), and the check prints a warning naming the repo. A
  `strategy: worktree` repo on the local host fails the check when its `workspaces.repo` does
  not exist, is not a directory, or is not a git repository.
- CLI accepts `--config path-to-symphony.yml` to select an alternate operator config.
- CLI defaults to `./symphony.yml` when `--config` is omitted.
- CLI errors when the resolved `symphony.yml` (explicit or default) does not exist.
- CLI surfaces startup failure cleanly.
- Service CLI exits with success when application starts and shuts down normally.
- Service CLI exits nonzero when startup fails or the host process exits abnormally.
- One-shot CLI mode is `symphony run <issue-identifier> [--config path] [--timeout duration] [--no-retry]`.
- One-shot mode loads `symphony.yml`, reads the issue and its repo from Symphony's record of it (an
  issue Symphony holds no record of is not found), loads that repo's `WORKFLOW.md`, and runs exactly
  one synchronous issue lifecycle.
- One-shot mode starts only the runtime dependencies needed by the agent path, durable run store,
  scoped tools, and verification support. It MUST NOT start the polling loop, HTTP server,
  dashboard, PR review poller, CI poller, or durable retry-queue dispatch loop.
- One-shot mode writes durable run history records with the same core fields as orchestrator-owned
  runs. It does not persist retry queue rows between attempts.
- One-shot failure retries use the same exponential backoff formula capped by
  `execution.limits.retry_backoff_max_ms`, but are bounded within the process lifetime so exhausted retries can
  return an exit code.
- One-shot exit codes are `0` for successful run completion, `1` for agent failure after bounded
  retries, `2` for configuration or validation errors, and `124` for timeout.

### 17.8 Real Integration Profile (RECOMMENDED)

These checks are RECOMMENDED for production readiness and MAY be skipped in CI when credentials,
network access, or external service permissions are unavailable.

- A real tracker smoke test can be run with valid credentials supplied by `LINEAR_API_KEY` or a
  documented local bootstrap mechanism (for example `~/.linear_api_key`).
- Real integration tests SHOULD use isolated test identifiers/workspaces and clean up tracker
  artifacts when practical.
- A skipped real-integration test SHOULD be reported as skipped, not silently treated as passed.
- If a real-integration profile is explicitly enabled in CI or release validation, failures SHOULD
  fail that job.

## 18. Implementation Checklist (Definition of Done)

Use the same validation profiles as Section 17:

- Section 18.1 = `Core Conformance`
- Section 18.2 = `Extension Conformance`
- Section 18.3 = `Real Integration Profile`

### 18.1 REQUIRED for Conformance

- Operator config path selection supports explicit runtime path and cwd default
- `symphony.yml` loader with plain YAML map parsing
- `WORKFLOW.md` loader with YAML front matter + prompt body split
- Typed config layer with defaults and `$` resolution
- Dynamic `WORKFLOW.md` watch/reload/re-apply for config and prompt
- `repositories:` schema supports multi-repo route definitions and validation
- Polling orchestrator with single-authority mutable state
- Issue tracker client with candidate fetch + state refresh + terminal fetch
- Workspace manager with sanitized per-issue workspaces
- Workspace lifecycle hooks (`after_create`, `before_run`, `after_run`, `before_remove`)
- Hook timeout config (`hooks.timeout_ms`, default `60000`; `hooks.after_create_timeout_ms`,
  default the larger of `hooks.timeout_ms` and `600000`)
- Coding-agent adapter client for each harness a run kind resolves to
- Harness and run config (`execution.harnesses`, `runs`)
- Strict prompt rendering with `issue`, `attempt`, `agent`, and `repo_key` variables
- Exponential retry queue with continuation retries after normal exit
- Configurable retry backoff cap (`execution.limits.retry_backoff_max_ms`, default 5m)
- Reconciliation that stops runs on terminal/non-active tracker states
- Workspace cleanup for terminal issues (startup sweep + active transition)
- Structured logs with `issue_id`, `issue_identifier`, and `session_id`
- Operator-visible observability (structured logs; OPTIONAL snapshot/status surface)

### 18.2 RECOMMENDED Extensions (Not REQUIRED for Conformance)

- HTTP server extension honors CLI `--port` over `dashboard.port`, uses a safe default bind host, and
  exposes the baseline endpoints/error semantics in Section 13.8 if shipped.
- Scoped Linear client-side tool extensions expose current-issue Linear reads and writes through the
  agent session using configured Symphony auth.
- Durable run store extension persists retry queue rows, run history, session metadata, and aggregate
  totals across process restarts.
- TODO: Add first-class tracker write APIs (comments/state transitions) in the orchestrator instead
  of only via agent tools.
- TODO: Add pluggable issue tracker adapters beyond Linear.

### 18.3 Operational Validation Before Production (RECOMMENDED)

- Run the `Real Integration Profile` from Section 17.8 with valid credentials and network access.
- Verify hook execution and workflow path resolution on the target host OS/shell environment.
- If the OPTIONAL HTTP server is shipped, verify the configured port behavior and loopback/default
  bind expectations on the target environment.

## Appendix A. SSH Worker Extension (OPTIONAL)

This appendix describes a common extension profile in which Symphony keeps one central
orchestrator but executes worker runs on one or more remote hosts over SSH.

Extension config:

- `workers.ssh_hosts` (list of SSH host strings, OPTIONAL)
  - When omitted, work runs locally.
- `workers.max_concurrent_agents_per_host` (positive integer, OPTIONAL)
  - Shared per-host cap applied across configured SSH hosts.

### A.1 Execution Model

- The orchestrator remains the single source of truth for polling, claims, retries, and
  reconciliation.
- `workers.ssh_hosts` provides the candidate SSH destinations for remote execution.
- Each worker run is assigned to one host at a time, and that host becomes part of the run's
  effective execution identity along with the issue workspace.
- `workspaces.root` is interpreted on the remote host, not on the orchestrator host.
- The coding-agent app-server is launched over SSH stdio instead of as a local subprocess, so the
  orchestrator still owns the session lifecycle even though commands execute remotely.
- Continuation turns inside one worker lifetime SHOULD stay on the same host and workspace.
- A remote host SHOULD satisfy the same basic contract as a local worker environment: reachable
  shell, writable workspace root, coding-agent executable, and any required auth or repository
  prerequisites.

### A.2 Scheduling Notes

- SSH hosts MAY be treated as a pool for dispatch.
- Implementations MAY prefer the previously used host on retries when that host is still
  available.
- `workers.max_concurrent_agents_per_host` is an OPTIONAL shared per-host cap across configured SSH
  hosts.
- When all SSH hosts are at capacity, dispatch SHOULD wait rather than silently falling back to a
  different execution mode.
- Implementations MAY fail over to another host when the original host is unavailable before work
  has meaningfully started.
- Once a run has already produced side effects, a transparent rerun on another host SHOULD be
  treated as a new attempt, not as invisible failover.

### A.3 Problems to Consider

- Remote environment drift:
  - Each host needs the expected shell environment, coding-agent executable, auth, and repository
    prerequisites.
- Workspace locality:
  - Workspaces are usually host-local, so moving an issue to a different host is typically a cold
    restart unless shared storage exists.
- Path and command safety:
  - Remote path resolution, shell quoting, and workspace-boundary checks matter more once execution
    crosses a machine boundary.
- Startup and failover semantics:
  - Implementations SHOULD distinguish host-connectivity/startup failures from in-workspace agent
    failures so the same ticket is not accidentally re-executed on multiple hosts.
- Host health and saturation:
  - A dead or overloaded host SHOULD reduce available capacity, not cause duplicate execution or an
    accidental fallback to local work.
- Cleanup and observability:
  - Operators need to know which host owns a run, where its workspace lives, and whether cleanup
    happened on the right machine.
