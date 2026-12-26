# Logging Best Practices

This guide defines logging conventions for Symphony so Codex can diagnose failures quickly.

## Goals

- Make logs searchable by issue and session.
- Capture enough execution context to identify root cause without reruns.
- Keep messages stable so dashboards/alerts are reliable.

## Required Context Fields

When logging issue-related work, include both identifiers:

- `issue_id`: Linear internal UUID (stable foreign key).
- `issue_identifier`: human ticket key (for example `MT-620`).

When logging Codex execution lifecycle events, include:

- `session_id`: combined Codex thread/turn identifier.

## Message Design

- Use explicit `key=value` pairs in message text for high-signal fields.
- Prefer deterministic wording for recurring lifecycle events.
- Include the action outcome (`completed`, `failed`, `retrying`) and the reason/error when available.
- Avoid logging large payloads unless required for debugging.

## Scope Guidance

- `AgentRunner`: log start/completion/failure with issue context, plus `session_id` when known.
- `Orchestrator`: log dispatch, retry, terminal/non-active transitions, and worker exits with issue context. Include `session_id` whenever running-entry data has it. Dispatch lines carry `slot=`.
  A callback that takes 1 s or more logs `Orchestrator slow handle_call|handle_info duration_ms= message=` (the message inspected with limits), and a snapshot build that does logs `Orchestrator snapshot build slow build_ms=` with `<part>_ms=` for its parts.
  A run that failed in its own setup before the first turn logs `Setup block for <issue_identifier>: <component> — <cause>; self-heal holds it on <fix ticket> issue_id=` (or `self-heal asks a person to decide`, or `self-heal answered <result>, scheduling retry` when it falls back to the crash retry).
  The Linear calls the orchestrator needs an answer from run in tasks; one that dies logs `Async Linear task <kind> exited before replying:`, and one that cannot start logs `Failed to start async Linear task <kind>:`.
- `PrWatch` (the PR and CI watcher, `docs/pr-ci-decisions.md`), every line with issue context:
  - `pr_watch.decision`: once each time a ticket's decision changes (its rule, action or head), with
    `repo_key=`, `phase=`, `rule=`, `action=`, `owner=` (`none` for an action Symphony carries
    out), `head_sha=`, `outcome=` (`applied`, `recorded` or `error`) and `reason=`. The same decision
    on the next tick logs nothing.
  - `pr_watch.competitors_linked`: a wait on competing PRs, with `linked=` (the tickets Symphony
    linked as blockers), `waits_on=` and `step_behind=`; `pr_watch.competitors_unlinked`
    (`unlinked=`) when a competitor that left the race loses the link Symphony added.
  - `pr_watch.ci_fix_ticket`: the red backstop handed the failing check to the self-heal lane, with
    `outcome=` (`filed`, a fix ticket filed or reused; `escalated`, the same failure came back after
    its fix landed), `component=ci:<check>`, `fix_ticket=`, `red_attempts=`,
    `same_failure_streak=`, `pr_url=` and `head_sha=`.
  - `pr_watch.flake`: tests failed and then passed on the same commit, with `repo_key=`, `pr_url=`, `head_sha=` and
    `tests=`; `pr_watch.test_fixed`: a commit of the pull request fixed a failing test, with `commit=` and `test=`.
- `WorkspaceCleanup`: removes ended issues' workspaces outside the orchestrator. A removal task that crashes logs `Workspace cleanup failed:`, and one that cannot start logs `Failed to start workspace cleanup:`, both with issue context, `worker_host=` and `reason=`.
- `PrWatch.Repo`: a ticket that turns silent logs one `pr_watch.silent_wait` line with issue context, `repo_key=`, `phase=`, `since=`, `rule=`, `bound=` and `reason=` (`docs/pr-ci-decisions.md#silent-waits`); a read that leaves under a tenth of GitHub's rate limit logs `pr_watch.rate_limit_low`.
  Each branch upkeep action the watcher applies or fails (`docs/pr-ci-decisions.md#upkeep`) logs one `pr_watch.upkeep` line with issue context, `repo_key=`, `phase=`, `rule=` (`U1` or `U2`), `action=` (`update_branch` or `rerun_failed`), `head_sha=`, `outcome=` (`applied` or `error`) and `reason=`; an upkeep already applied (on the head, or for U2 on the cancellation) logs nothing.
- `Infrastructure.AgentUpdate` (Symphony keeping a host's agent on the build it serves): one
  `agent_update` line per step, with `outcome=` (`sent` and `updated` at info, `failed` and `refused` at
  warning), `host_id=`, `from=` and `to=` (the agent's build before and after, SHA-256) and `reason=` (why it
  failed or was refused, `none` otherwise). The host agent logs its side as `agent.update ... outcome=`
  (`declined`, `installed`, `committed`, `rolled_back`) with `from=` and `to=`.
- `Infrastructure` (a host's reports), at warning: `host_silent` with `host_id=`, `last_reported_at=` and
  `reporting_vms=` (a machine's host VMs that still report), once per silence; `host_reports_missed` with `host_id=` and
  `reason=` (how many reports got no answer, since when and the last error), once the agent is heard again. The agent
  logs each as `report: ` and the error.
- `GitHubRunners` (GitHub's jobs on Symphony's hosts), at info: `A GitHub runner started` with `runner_id=`, `host_id=`,
  `repository=` and `labels=`, and `A GitHub job waits for a runner` with `github_job_id=`, `job=`, `repository=` and `reason=`
  (each host that could have taken it and why it did not), once when a queued job starts to wait and once per change of
  the reason, never at each look nor as a host's free memory moves.
- `GitHubRunners.Runners`: a runner's end logs `A GitHub runner ended` with `runner_id=`, `host_id=`, `repository=`, `lost=` and
  `reason=` (which names a disk the job filled, and says what the system killed of the job for memory), and for each of the job's own disks, `docker_disk_` and `cache_disk_` before each
  field: `size_gb=`, `reused=`, `full=`, the use at the `start_`, `peak_` and `end_` (`gb=`, `files=`), `made_why=` for one made
  new and `problem=` for what could not be measured. The host agent logs the same on its side as `GitHub runner <id> ended:`.
- `Infrastructure.RunnerBuild` (Symphony's build of a runner it lacks): `runner_build.started` and
  `runner_build.done` at info, `runner_build.failed` at warning with `cause=` (`dirty_checkout`,
  `docker_unavailable`, `timeout` or `failed`), `exit_status=` and `output_tail=` (the build's last
  output lines, which the hold never shows), each with the ticket whose run asked (`issue_id=`,
  `issue_identifier=`), `runner_tree=` and `platform=`.
- `QaBuild` (the QA pre-build): `QA build queued`, `QA build started`, `QA build ready`,
  `QA build failed` (with `exit_status=`) and `QA build unavailable` (with `reason=`), each with
  `repo_key=`, `tree=`, `head_sha=` and the ticket that asked (`issue_identifier=`); a build asked
  for again at startup logs `QA build asked for again after a restart`, by a person's Unblock
  `QA build asked for again by a person`, by a new QA pass `QA build asked for again by a new QA
  pass`, and for a stored app that is gone `QA build asked for again: its stored app is gone`. A
  commit asked for while the ticket has no workspace folder logs `QA build waits for the ticket's
  workspace` and records nothing. A head that moved logs `QA build cancelled: the head moved`, then
  `QA build stopped on the QA host` with `worker_host=` and `outcome=` once the build is killed
  there. `QaBuildHold` logs
  `Holding QA for its build:` and `Released from the QA build hold:` with issue context,
  `QA dispatches without a build ahead: the ticket has no workspace yet` with issue context,
  `repo_key=` and `head_sha=`, and
  `QA build failed; moving the ticket to Rework` with `outcome=`.
- `QaVerification`: a blocked QA pass logs `QA blocked for` with issue context, `head=`, `model=`,
  `needs_person=`, `playbooks=`, the attempt, `retrying` or `self-healing`, and the block's reason.
- `AgentSandboxConfig`: an operator's `allow_read_paths` entry that would open one of Symphony's own
  credentials logs `Sandbox allow_read_paths entry ignored` at warning level with `path=` and
  `reason=`, once per entry and reason until Symphony restarts. It is a setting's, so it has no issue context.
- `Harnesses.EventStream`: a tool call the harness refused because its input is no JSON, which the tool never saw,
  logs `<harness> tool call input did not parse` at warning level with issue context, `session_id=`, `tool=`,
  `input_bytes=` (the whole input's length) and `input=` (what the harness hands on of it: Claude Code its first
  2,048 characters). A `review_verdict` call Symphony refuses logs `Review verdict refused` at warning level with
  issue context, `reason=` and `input=`, whole. Configured secrets are taken out of both.
- `Codex.AppServer`: log session start/completion/error with issue context and `session_id`.
- `McpServer`: log JSON decode/framing failures, handler crashes, and response-send failures with MCP method, tool name, request ID, MCP session ID, payload byte size, and transport when available. Raw payload logging must stay redacted and preview-limited.
- `RemoteRuns.GitEndpoint` (a remote run's git through Symphony): each push it passed on logs one
  `remote_runs.git_push` line with issue context, `repo_key=`, `run_id=`, `branch=`, `head_sha=`,
  `recorded=` (whether its ticket event was stored) and `outcome=` (`pushed`, or `failed` at error
  level with `undone=` and `reason=` when the push to GitHub failed). A `git http-backend` that answers
  5xx, exits with an error or ends before its answer logs `git http-backend failed` at error level with
  issue context, `repo_key=`, `run_id=`, `service=`, `status=` (the answer's, `none` when it ended before
  one), `exit_status=` and `reason=`: git's own standard error, on one line and with no credential of a URL.
- `RemoteRuns.ForwardedTools` (a remote run's forwarded tool): a tool that crashes or runs out of
  time logs `remote_runs.forwarded_tool_failed` at error level with issue context, `run_id=`, `tool=`
  `reference=` and `reason=` (the exit, or `timeout`); the runner gets a fixed text with the reference, and
  the ticket a `tool.crashed` event with the error under it. `RemoteRuns.PullRequestGate`
  logs `remote_runs.pull_request_refused` with issue context, `branch=` and `reason=` when it cannot
  read or check out the run's branch in Symphony's clone.
- `RemoteRuns.RunQuestions`: an answer to a remote run's question that could not go down its host's
  command stream logs `remote_runs.answer_unsent` at warning level with issue context, `run_id=`,
  `question_id=` and `reason=` (`:no_host`, or the publish error).

- What a VM used that could not be written to its file, or a deleted VM's diagnostics, logs `vm_usage.not_kept` at warning
  level with `host_id=`, `vm=` (`itself` for the host), `what=` (`readings` or `diagnostics`) and `reason=`. The host's report
  is taken all the same.

## Audit Events

General application logs are not the audit trail. Symphony writes side-effect audit events to
append-only NDJSON files under `<state-root>/audit/YYYY-MM-DD.ndjson`. Events include the Linear
issue ID, run ID, timestamp, event type, and structured details for prompt sends, tool calls, file
changes, PR actions, Linear state/comment actions, and token usage deltas when those fields are
available.

Prompt bodies are not stored in the audit stream. Audit prompt events store a SHA-256 prompt hash
and a redacted preview. Configured secrets such as tracker API keys, notification webhooks, and
common API key environment variables are scrubbed before records are written.

Every Linear touch point is audited too (`SymphonyElixir.Linear.Audit`): each request Symphony
sends to Linear, through the GraphQL client, a file upload or download, or the macOS app's own
requests it reports, is one `linear_request` record (operation, read or write, caller, agent tool,
ticket, repo, run id and kind, filed or ingest, outcome, status, duration; names and ids only, never
variables, bodies, URLs or tokens), and each webhook delivery received is one
`linear_webhook_delivery` record with what Symphony did with it. Read them with
`GET /api/v1/audit?type=linear_request&caller=&operation=&access=` and count them with
`GET /api/v1/audit/linear/summary` (SPEC §13.3 and §13.8). They are written through
`SymphonyElixir.AuditLog.Writer`, so a request never waits on the audit file's lock. To tag a new
caller, set `SymphonyElixir.Linear.Usage.put_caller/1` in its process; to name its run, tool or
ticket, `SymphonyElixir.Linear.Usage.put_context/1` or `with_context/2`.

Each audit record includes `previous_hash` and `record_hash` fields. Use
`SymphonyElixir.AuditLog.verify_file/1` to verify a daily file, or `mix symphony.audit ISSUE_ID
--from YYYY-MM-DD --to YYYY-MM-DD --state-root /path/to/state-root` to print an issue-scoped
chronological event stream.

## Checklist For New Logs

- Is this event tied to a Linear issue? Include `issue_id` and `issue_identifier`.
- Is this event tied to a Codex session? Include `session_id`.
- Is the failure reason present and concise?
- Is the message format consistent with existing lifecycle logs?
