# The ticket read

What `GET /api/v1/:issue_identifier` serves about one ticket, and what each entry of
`GET /api/v1/state`'s `issues` shares with it. The older fields (`status`, `pause`, `watch`) stay for
the pages that read them.

## A ticket by an external key

Every route and read that takes a ticket identifier (`GET /api/v1/:issue_identifier`, the
`/api/v1/tickets/:issue_identifier/*` reads, the transcript and watch routes, and the control moves'
`issue_identifier`, `blocker`, `on`, `before` and `after`) also takes the key of one of the ticket's
external references: a ticket holds references (`linear` today, with its id, key such as `TP-1722`
and URL), and a key that is not a ticket's own identifier resolves to the ticket holding it. A
ticket's own identifier wins over another ticket's external key. The answer names the ticket by its
own identifier. A ticket first seen from Linear is filed under Symphony's own identifier (the
repository's prefix and next number, `SY-12`), with Linear's key (`TP-1800`) as its `linear`
reference's key: `GET /api/v1/TP-1800` answers the ticket `SY-12`. A ticket filed before keeps the
identifier it has, which may be its Linear key. `GET /api/v1/tickets` lists each ticket's `references` (`system`, `key`, `url`), and
`GET /api/v1/state` lists under `external_keys` each reference key that differs from its ticket's
identifier (`identifier`, `key`), so the app's Tickets search and Find a ticket match them too and
open the ticket under its own identifier.

## Reading again only on change

`GET /api/v1/:issue_identifier`, `GET /api/v1/tickets/:issue_identifier/decisions` (the ticket's
decisions, D1, D2…) and `GET /api/v1/home` (the Home read) answer with an `ETag`: a strong validator made of the SHA-256 of the answer's
body. A read whose `If-None-Match` names that tag (or `*`) gets `304 Not Modified` with the same
`ETag` and no body while the answer is unchanged. Any change to the answer (a state move, a label, a
new question, an answered decision, a run's progress) changes the tag, so the next read gets the
full answer with `200`. Errors (`404`, `503`) carry no tag.

```http
GET /api/v1/TP-1 HTTP/1.1
If-None-Match: "3f2a9c41d0b7e6a58c21f0de94b3a7c2"

HTTP/1.1 304 Not Modified
etag: "3f2a9c41d0b7e6a58c21f0de94b3a7c2"
```

The Director's ticket page reads both after each state poll and sends the tags of the answers it
shows, so while nothing changes Symphony sends no body and the app decodes nothing; a change reaches
the open page on the next poll, as before. Opening a ticket's page reads both in full.

## `ticket`

The ticket itself, as its record holds it: the same values the ticket list's `title`, `phase`,
`priority` and `labels` columns serve (`GET /api/v1/tickets`, below), so a client reads one ticket's
title without listing every ticket, its description as runs receive it, and its external
references.

```json
{ "title": "Undo a Director move within ten seconds", "phase": "Rework", "priority": 1, "labels": ["qa:live"],
  "references": [{ "system": "linear", "key": "TP-1800", "url": "https://linear.app/acme/issue/TP-1800" }] }
```

| Field | What it holds |
| --- | --- |
| `title` | The ticket's title; null when Symphony holds no record of it. |
| `phase` | The phase (state) the record says it is in, also when its ledger holds no `phase.entered` and `phase_path.current` is null. |
| `priority` | Linear's priority: 0 none, 1 urgent, 2 high, 3 medium, 4 low; null when unknown. |
| `labels` | The ticket's labels; `[]` when it has none. |
| `description` | The ticket's description as the last read of Linear gave it, without Symphony's summary block: the text a run receives. The ticket page shows its first section before a run writes a brief, and all of it under the brief's "What was asked". Null when Symphony holds none. |
| `references` | The ticket's external references, each its `system` (`linear`), its `key` there (`TP-1800`) and its `url`. The ticket page shows the Linear key beside a Symphony identifier, as a link to the issue. `[]` when it holds none. A ticket created in Symphony holds a `linear` reference with no key and no URL until its Linear issue exists. |
| `linear_behind` | True while the ticket was created in Symphony (`POST /api/v1/control/tickets`, below) and its Linear issue is not created yet; false once it is, and for every ticket that came from Linear. The ticket page shows a short "Linear behind" chip beside the identifier while it is true, and no Linear key. |

## `situation`

Where the ticket stands now: one kind from the closed vocabulary of the ticket page
(`docs/design/director-ticket-page.md`, section 3). `SymphonyElixir.Situation` computes it from the
ticket's record, its ledger and what the orchestrator holds in memory, never from Linear.

```json
{
  "kind": "waiting_for_ci",
  "word": "Waiting for CI",
  "cause": "Checks are running on PR #741.",
  "next": "Code Review starts when they pass.",
  "since": "2026-10-30T16:39:00Z",
  "waits_on": { "pr": 741, "check": null },
  "and_more": 0,
  "step": null,
  "run": null,
  "retry": null
}
```

| Field | What it holds |
| --- | --- |
| `kind` | One of the kinds below. |
| `word` | The pattern's first words, as the situation line shows them. |
| `cause` | One sentence of fact, at most 300 characters. |
| `next` | What moves it next; null once the ticket ended. |
| `since` | When this situation began, ISO 8601; null when no fact says. |
| `waits_on` | What it waits on, by kind (below); null when nothing names it. |
| `and_more` | The pause's further reasons, which `pause` lists. |
| `step` | For `working` when a step is open: `id`, `title`. |
| `run` | For `working`: `id`, `kind`, `number`, `label` (`Implementation run 2`). |
| `retry` | For `retrying`: `try`, `of` (null past the limit), `at` (ISO 8601). |

When more than one holds, the first in this order is the situation:

| `kind` | `word` | `waits_on` |
| --- | --- | --- |
| `waiting_on_you` | Waiting on you | `question_id` |
| `retrying` | Retrying | null |
| `blocked_by_ticket` | Blocked by TP-n | `ticket` |
| `waiting_on_sub_tickets` | Waiting on its sub-tickets | `sub_tickets`: the open ones' identifiers |
| `waiting_for_provider` | Waiting: you paused *provider* | `provider` |
| `paused_by_rule` | Paused | the pause reason's own |
| `waiting_for_ci` | Waiting for CI | `pr`, `check`; for a wait on a commit, the pause reason's own |
| `waiting_for_build` | Waiting for a build | the pause reason's own |
| `waiting_for_slot` | Waiting for a slot | `slot`: why the slot is taken |
| `working` | Working on the *step* step | `step`, `run_id` |
| `done` | Shipped | null |
| `cancelled` | Cancelled | null |
| `unknown` | Not known | null |

`waiting_for_slot` is said only of a ticket that passed every dispatch condition but a free slot:
one in `slot_waiting`, one whose run is due with every slot in use, or one the PR watcher holds back for a slot. Its cause says its
place in the dispatch order ("It is 3rd in line, behind TP-1402."). A slot held with no run is in use. With a slot free, or in the slot it
holds, a due run reads "Starting" until it starts; one the last dispatch pass did not have reads "Not started", with no place in line yet. Some tickets have no kind of their own in the design, and read the
closest one:

- A ticket `dispatch_skipped` lists reads `waiting_for_slot` only when the PR watcher holds back what it
  would do on the PR (a CI Fix run, an update of the branch) until the ticket has a slot; its cause is that
  rule's own. One a rule passed over (Symphony's
  or its repository's pause, the usage limit, a spent token budget, the priority
  filter, a reviewer turned off) reads `paused_by_rule`, unless a run works on it. Any other skip is
  told by its `gate`, what closed: a run on it (`working`), a claim in flight (`working`,
  "Starting"), its sub-tickets (`waiting_on_sub_tickets`), Linear's relations or a plan being
  replaced ("Waiting on Linear"), a turn of its Conductor that does not work yet (`paused_by_rule`,
  "Waiting on the Conductor"), the PR watcher or a `Merging` hold
  (`waiting_for_ci`), a build or an update (`waiting_for_build`), its own pause by its reasons, a
  phase that is not active (`paused_by_rule`), and one the pass can't tell apart reads "Not started"
  (`unknown`).
- A parent the dispatch pass held for its sub-tickets, or one in `Waiting on sub-tickets` with one
  still open, reads `waiting_on_sub_tickets`: its cause says how many are done ("2 of 5 done.").
  A ticket that is no plan, which its PR's merge put there and whose sub-tickets all ended, reads
  `waiting_for_ci` "Closing": Symphony moves it to `Done` on its next poll, with no run. Only a plan
  reads "The epic review is next" there.
- A ticket paused on a wait for CI on a commit (an epic review held for CI on its base branch), and
  one whose run ended on CI still running and starts again after it, read `waiting_for_ci` naming the
  commit and the workflows still running.
- A ticket its Conductor works on outside any run (a message it answers, the Grooming a message on a
  never-run ticket starts, a sub-ticket that ended, the final check) reads `working`: "Tracing the plan"
  with the round while its plan is drafted and traced, else "With the Conductor". A rule, a provider or a
  slot its next run waits for, or `Backlog`, never reads over that; a question, a pause, a blocker, open
  sub-tickets or CI does.
- A ticket in `Backlog` reads `paused_by_rule` while its Conductor does not work on it.
- A ticket the dispatch pass held because the Director paused its run's provider
  (`POST /api/v1/control/providers/<provider>/pause`) and no fallback of its run can take it reads
  `waiting_for_provider`: "Waiting: you paused Anthropic", "Starts when you resume Anthropic.". It
  never reads a slot's or a rule's words.
- A ticket waiting for a slot while Symphony is paused reads `paused_by_rule`.
- A `Merging` ticket held until CI settles reads `waiting_for_ci`.
- A ticket Symphony can tell nothing of reads `unknown` ("Not known", "Symphony can't tell what it
  waits on."); the Inbox lists it, and Symphony logs a warning naming the ticket and its phase.

## The `situation.changed` event

When the kind changes, or the `word` of a ticket that stays `waiting_for_slot` ("Starting", "Waiting for a slot"), Symphony records one `situation.changed` event on the ticket's ledger, never
on a read: `from` (none on the first), `to`, `word`, `cause` and `since`. A timeline tells how long a
situation lasted from the time of this event and of the next.

## `lifecycle`

Where the ticket is on its way to landing: the five stages in order and its tokens against its cap.
`SymphonyElixir.Lifecycle` computes it from the `phase.entered`, `run.started` and `run.ended` events
of the ticket's ledger, never from Linear's state history, and from the orchestrator's entry for the
run working on the ticket now.

```json
{
  "current": "code_review",
  "stages": [
    { "id": "coding", "name": "Coding", "state": "passed", "visits": 2, "time_ms": 2340000, "agent_time_ms": 2280000, "tokens": 2400000, "runs": 2 },
    { "id": "code_review", "name": "Code Review", "state": "current", "visits": 2, "time_ms": 3120000, "agent_time_ms": 1020000, "tokens": 1200000, "runs": 2 },
    { "id": "qa", "name": "QA", "state": "not_yet", "visits": 0, "time_ms": 0, "agent_time_ms": 0, "tokens": 0, "runs": 0 },
    { "id": "merging", "name": "Merging", "state": "not_yet", "visits": 0, "time_ms": 0, "agent_time_ms": 0, "tokens": 0, "runs": 0 },
    { "id": "done", "name": "Done", "state": "not_yet", "visits": 0, "time_ms": 0, "agent_time_ms": 0, "tokens": 0, "runs": 0 }
  ],
  "tokens": { "total": 3900000, "conductor_tokens": 300000, "cap": 8000000 }
}
```

| Field | What it holds |
| --- | --- |
| `current` | The `id` of the stage the ticket is in; null in a phase outside the stages and once it is Done. |
| `stages[].id`, `name` | `coding` (In Progress), `code_review`, `qa`, `merging`, `done`, always these five in this order. |
| `stages[].state` | `current`; `paused`: the stage the ticket is in while it is held: a pause holds it (the ticket read's `pause`), or its `situation` is `paused_by_rule` (Symphony's, its repository's or a dispatch rule's pause) or `waiting_for_provider`, so no run can work in it; `passed`: a stage behind the current one that it entered, or a stage ahead it left for a later one; `skipped`: a stage behind the current one that it never entered; `sent_back`: a stage ahead that sent the ticket back (its last move out of it went into Rework, a Code Review or QA verdict), until the ticket enters it again; `not_yet`: the other stages ahead. Done reads `passed` once reached. |
| `stages[].visits` | How many times the ticket entered the stage. |
| `stages[].time_ms` | Wall time in the stage, summed over its visits, up to now for the phase it is in. Pauses count. Done takes none. |
| `stages[].agent_time_ms` | How long the runs of the stage ran: the ended ones, and the one working now up to now. |
| `stages[].tokens` | The tokens of the runs of the stage, the Conductor's left out: the ended ones, and the one working now so far. |
| `stages[].runs` | How many runs the stage holds: the ended ones, and the one working now. |
| `tokens.total` | The tokens of all the ticket's runs, the one working now and the Conductor's included: the stages' `tokens` and `conductor_tokens` add up to it. |
| `tokens.conductor_tokens` | The tokens of the Conductor's own runs (run kind `conductor`). They belong to no stage: they are left out of every stage's `tokens`, `runs` and `agent_time_ms`. |
| `tokens.cap` | The ticket's cap, `execution.limits.tokens_per_issue`; null when there is none. |

Rework and CI Fix have no stage of their own; they count as visits of the stage they serve:

- Rework serves Coding: the ticket is written again, whichever stage sent it back. A ticket in
  Rework for the first time reads Coding as `current` with `visits` 2, and the stage that sent it
  back reads `sent_back`.
- CI Fix serves the stage it interrupted: Code Review, QA or Merging.
- Each move into Rework or CI Fix is one visit. The move back out of them into the stage they serve
  is the same visit going on.
- A stage ahead of the ticket reads by its last move out of it: QA reads `sent_back`, with its
  earlier visits, while QA's verdict holds the ticket in Rework or back in Code Review, and Code
  Review, which passed it on to QA, reads `passed`. A stage left backwards by a person's move (not
  into Rework) reads `not_yet`.

A run belongs to the stage the ticket was in when it started, so the work a Rework run does counts in
Coding. A run that started outside any stage counts in Coding: a first run starts just before
its move out of Todo, and an epic review never enters a stage. A run still working counts
its tokens and time so far, so the numbers move while it works; once it ends, its `run.ended` counts
instead.

Code Review, QA and CI Fix go by the names the repository configures (`issues.states.code_review`,
`qa` and `ci_fix`); In Progress, Rework, Merging and Done are fixed. A stage's `id` and `name` stay the
same under a renamed phase, and `phase_path` shows the phase's own name. An event naming a phase by a
name it no longer has counts as a phase outside the stages.

A phase outside the stages (Backlog, Todo, Waiting on sub-tickets, Epic Review, a
cancelled ticket's) adds to no stage. With nothing current, the stages up to the last one entered
read `passed` or `skipped`.

## `phase_path`

The phases the ticket went through, for the Phase path component and the timeline's phase moves.

```json
{
  "current": "Rework",
  "phases": [
    { "phase": "In Progress", "count": 1, "time_ms": 2340000, "first_entered_at": "2026-10-30T15:23:00Z" },
    { "phase": "Code Review", "count": 1, "time_ms": 2160000, "first_entered_at": "2026-10-30T16:02:00Z" },
    { "phase": "Rework", "count": 1, "time_ms": 960000, "first_entered_at": "2026-10-30T16:38:00Z" }
  ],
  "moves": [
    { "from": "Todo", "to": "In Progress", "at": "2026-10-30T15:23:00Z" },
    { "from": "In Progress", "to": "Code Review", "at": "2026-10-30T16:02:00Z" },
    { "from": "Code Review", "to": "Rework", "at": "2026-10-30T16:38:00Z" }
  ]
}
```

| Field | What it holds |
| --- | --- |
| `current` | The phase the ticket is in, as the last `phase.entered` names it; null before any (`ticket.phase` says it from the record). |
| `phases` | Each phase once, in the order it first entered each. |
| `phases[].count` | How many `phase.entered` events name it, so a return from CI Fix counts. A second event naming the phase it is already in is no move. |
| `phases[].time_ms` | Wall time in the phase, summed, up to now for the phase it is in. A terminal phase takes none. |
| `moves` | Every move, oldest first, with its time. `from` is what the event says, else the phase before it; null on a first move that does not say. |

## `moves`

What the Director can do with the ticket now, each move saying why when it can't, so the app disables
it with a tooltip and computes nothing. `SymphonyElixir.TicketMoves` answers from the record and what
the orchestrator holds in memory, never from Linear, and the control call refuses with the same guard
and the same words. The older `start` field is `moves.start`, with the same shape.

```json
{
  "start": { "allowed": false, "reason": "A run is already working on it." },
  "stop": { "allowed": true, "reason": null },
  "move_to": { "allowed": true, "reason": null, "states": ["Backlog", "Todo", "Rework", "Done"] }
}
```

| Field | What it holds |
| --- | --- |
| `allowed` | Whether the move may be made now. |
| `reason` | Why it may not, in the app's words, verbatim as the call refuses; null when allowed. |
| `states` | On `move_to` only: the phases the free move may name now, every phase of the workflow but the one the ticket is in; empty when refused. |

| Move | Control call | Refused when | Example `reason` |
| --- | --- | --- | --- |
| `answer` | `/decide` with the `question_id` of one of `open_questions` | no Question is open | TP-1 is not waiting on a decision |
| `start` | `/start` | Backlog, closed, it waits on its sub-tickets, a stored dependency is unmet, Symphony or the repository is paused, a Question is open, a run works on it | TP-977 depends on TP-976 and can't start before it is done. |
| `stop` | `/stop` | no run works on it | No run is working. |
| `restart` | `/restart` | closed, or no record | The ticket is done. |
| `cancel` | `/cancel` | closed, no record, or open tickets depend on it | TP-976 can't be cancelled: TP-977 and TP-978 depend on it. Remove those dependencies first. |
| `move_to` | `/move` | in no repository, or no record | The ticket is not one Symphony tracks. |
| `unblock` | `/unblock` | nothing a person can release | TP-1 has nothing a person can unblock |
| `note` | `/note` | no record | No ticket TP-1 in symphony |
| `blocker` | `/blocker` | no record, or removed in Linear | Symphony doesn't track TP-1, so it can't be linked as a blocker or be given one. |
| `priority` | `/priority` | no record, or removed in Linear | Symphony doesn't track TP-1, so it can't set its priority. |
| `labels` | `/label` | no record, or removed in Linear | Symphony doesn't track TP-1, so it can't change its labels. |
| `ruling` | `/decision` | no record, or removed in Linear | Symphony doesn't track TP-1, so it can't record a decision on it. |
| `backlog` | `/backlog` | closed, already in Backlog, or no record | TP-1 is already in Backlog |

A `start` clears the holds it overrides before the run starts (a self-heal fix ticket's wait, a
block report's wait on another ticket, and any reason `unblock` releases), each with its pause
event; a wait on competing pull requests stays. `unblock` also releases a self-heal fix ticket's
wait, which otherwise lifts by itself the moment the fix ticket ends.

A closed ticket's reason names its phase: `The ticket is done.`, `The ticket is cancelled.`

What the read and the call each answer for:

- A move the read allows is not refused for the ticket's state. A call may still fail on what no
  record says: Linear refusing a write, a label or state the team doesn't have.
- `stop` never refuses the state the read calls not allowed: the call answers 200 with nothing
  done (`stopped: false`).
- A call refuses on its own argument, which is no fact of the ticket: a phase the workflow doesn't
  name (`states` lists those it does), a blocker that is the ticket itself, already linked, finished
  making a cycle or one the ticket is a sub-ticket of, a label already on or off, the priority it already has, a ruling already recorded,
  a Question closed since. Empty input (`Write a note first.`) is the app's own.
- A call judges the ticket as Linear last answered it where it reads Linear, the read as the record
  holds it, so the two can part only while Linear lags a move.
- `/undo` is no entry: the move it takes back answers with its `undo_window_ms`, and the app offers it
  for that long.

## `pull_request`

The ticket's pull request and its checks, for the Pull request panel (facts 9 and 10 of
`docs/design/director-ticket-page.md`); null before the watcher has read one. It makes no GitHub read
of its own: the PR and CI watcher keeps what its one read of the PR says
(`SymphonyElixir.PrWatch.Snapshot`) on the ticket's record, so it changes on the watcher's triggers
(a webhook delivery's confirm read, the timed poll, Check Now) and it stays once the watch ends: a
merged ticket still reads its PR. Its `checks` change sooner: a check reads `waiting` from the moment
Symphony asks GitHub to run it again, and `running`, `passed` or `failed` from GitHub's message that its
job started or ended.

```json
{
  "number": 741,
  "url": "https://github.com/acme/app/pull/741",
  "title": "TP-1244 The paused line on the ticket page",
  "state": "open",
  "draft": false,
  "head_sha": "8b03e51c0ffee0123456789abcdef0123456789a",
  "head_short": "8b03e51",
  "base": "main",
  "mergeable": "clean",
  "behind_base": false,
  "review_state": "changes_requested",
  "review_rounds": 2,
  "files_changed": 9,
  "additions": 486,
  "deletions": 52,
  "checks": [
    {
      "workflow": "CI",
      "checks": [
        {
          "name": "Tests",
          "state": "failed",
          "started_at": "2026-11-06T10:00:00Z",
          "duration_ms": 372000,
          "url": "https://github.com/acme/app/actions/runs/100/job/1",
          "required": true
        }
      ]
    }
  ],
  "red_kind": "failure",
  "next_action": {
    "rule": "R22",
    "action": "rerun_failed",
    "reason": "Tests failed on PR #741: rerunning it once before CI Fix",
    "owner": "symphony",
    "clears_when": "the failed checks run again",
    "since": "2026-11-06T10:06:30Z",
    "outcome": "applied"
  },
  "read_at": "2026-11-06T10:06:30Z"
}
```

| Field | What it holds |
| --- | --- |
| `state` | `open`, `merged` or `closed`. A PR Symphony saw close or merge after the last read says so. |
| `draft` | Whether an open PR is a draft. |
| `head_sha`, `head_short` | The head the read saw, in full and its first seven characters. |
| `base` | The branch it merges into. |
| `mergeable` | `clean`, `behind`, `dirty` (conflicts), `unstable`, `blocked` or `unknown`. |
| `behind_base` | Whether GitHub reads it as behind its base (`mergeable` is `behind`). |
| `review_state` | `merged` or `closed`, else GitHub's review decision (`approved`, `changes_requested`), else the newest Code Review verdict, else `open`. |
| `review_rounds` | How many heads Code Review judged. |
| `files_changed`, `additions`, `deletions` | The PR's size. |
| `checks` | The head's checks grouped by workflow, in the order GitHub lists them. `workflow` is null for a status from outside GitHub Actions. |
| `red_kind` | Why the head is red, as the watcher reads it: `failure`, `cancelled`, `human_only`, `also_red_on_base`, `run_in_progress` or `runner_failure` (`docs/pr-ci-decisions.md`); null when it isn't, or the watcher doesn't watch the ticket. |
| `next_action` | What the watcher decided on its last read, with the `watch` block's words: `rule`, `action`, `reason`, `owner`, `clears_when`, `since`, `outcome`. Null without a decision, or when the watcher doesn't watch the ticket. |
| `read_at` | When the watcher read it. |

Each check is the newest run of that name in its workflow: the watcher's dedupe has already dropped
superseded runs and earlier attempts, and a check every run of the workflow left cancelled is listed
once. A check that waits for its run's new attempt stays listed as `waiting`, though GitHub's own list
drops it until the attempt creates it.

| Field | What it holds |
| --- | --- |
| `name` | The check. |
| `state` | `passed` (also a neutral result), `failed`, `running`, `waiting`, `skipped` or `cancelled_no_machine`. |
| `started_at` | When it started; null before it does. |
| `duration_ms` | How long it took; null until it finishes. |
| `url` | Its log. |
| `required` | Whether the base branch requires it; null while the watcher doesn't know: it reads what a base requires only once a head has no real failure, and keeps it 10 minutes. |

GitHub says only `CANCELLED` of a job that never got a machine, and the watcher treats every cancelled
check that way (reruns it, spends no fix run), so `cancelled_no_machine` never reads as `failed`.

## `connected`

Where the ticket sits among the others, for the Connected panel (facts 15, 16 and 21 of
`docs/design/director-ticket-page.md`). A ticket with a record, or one the orchestrator tracks, has it;
it reads the records, the ledgers, what the orchestrator holds and the Initiatives' read, never Linear
(`SymphonyElixir.Connected.Read`).

| Field | What it holds |
| --- | --- |
| `epic` | The plan the ticket is part of, below; null when it has none, and on a plan ticket itself. |
| `parent` | The ticket it is part of, from Symphony's own tree of its records (the tree the queue orders by: as the ticket's record names its parent), whether a split, a person or an adoption filed it and whether or not a run worked on it: `identifier`, `title`, `done`, `total` and `children` (`completed` for a done sub-ticket, else null). What a run's enrichment read from Linear does not decide it. Null when the tree names none. |
| `sub_tickets` | The ticket's own sub-tickets in the same tree (the tickets whose record names it as parent): `identifier`, `title`, `state` and `situation`, in their order inside it: the done ones first, oldest first, then the open ones in the stored queue order. A cancelled one is left out. |
| `blocked_by` | Every blocker ever linked, below. |
| `blocks` | The tickets it holds up, below. |
| `related` | The related links of a tracked ticket: `identifier`, `title` and `state`. A ticket the orchestrator no longer tracks has none: its record does not keep them. |

A `title` and a `state` come from the other ticket's record when Symphony has one, otherwise from the
link, where each may be null.

### `epic`

| Field | What it holds |
| --- | --- |
| `identifier`, `title` | The plan ticket. |
| `done`, `total` | Its progress: sub-tickets completed, of all of them but the canceled ones. It equals the same plan's count on `GET /api/v1/initiatives`, which reads the same records. |
| `incomplete` | Always false: the records hold every sub-ticket, as on the Initiatives. |
| `tickets` | The sub-tickets in chain order: `identifier`, `title`, `state`, `situation` (the kind of its `situation`, null without a record) and `current`, true on this ticket. |

A plan the Initiatives don't list (done more than 7 days ago, or not split by Symphony) comes from the
tree: the parent's sub-tickets (as `sub_tickets` finds them) in creation order,
counted by state, where `Done` is done and any other terminal state leaves it out. With no record of the
parent, `done` and `total` are the parent's own and `tickets` is empty.

### `blocked_by`

Each entry is one blocker, in the order they were first linked:

| Field | What it holds |
| --- | --- |
| `identifier`, `title`, `state` | The blocker. |
| `status` | `open` or `resolved`. |
| `resolved_at` | When it resolved: the time its dependency reason left the pause; null while `open`, and on a blocker that was already done when it was linked. |

It comes from the ledger: a dependency reason's `pause.set` or `pause.reason_added` opens the blocker, and
`pause.reason_cleared` or `pause.cleared` resolves it. The record's `blockers` keep holding only the open
ones, for dispatch, so a Done blocker stays here and the page can strike it through. Three cases go beyond
the events:

- A link the ticket has with no reason (it was linked while no active phase held the ticket) reads `open`
  until its blocker ends.
- A reason still set reads `open` even when its blocker landed: the ticket still waits, for the app to
  include it.
- A reason cleared while its blocker is still open and no longer linked was unlinked, not resolved, and the
  entry leaves the list.

### `blocks`

The links the run read and the tickets whose records name this one as an open blocker: `identifier`,
`title`, `state` and `situation`, the kind of the held ticket's `situation`, null without a record. A ticket
that ended holds nothing up.

## Marks

What is new since the person last looked, and how many of the messages written to the ticket no run
read yet (facts 6 and 18 of `docs/design/director-ticket-page.md`; `SymphonyElixir.Marks`):

| Field | What it holds |
| --- | --- |
| `looked_at` | When the person last looked at the ticket, set by `POST /api/v1/control/looked`; null when they never did. |
| `new_since_looked` | How many of the ticket's events are later than `looked_at`; every event when it is null. |
| `unread_messages` | How many messages (see Messages below) no run was given yet. |

`POST /api/v1/control/looked` takes `issue_identifier` and an optional `repo_key`, and needs the control
token. It writes the mark on the ticket's record, keyed by person (the Director, the one person the token
names today). It is a view mark, not history: no ledger event records it. It answers `200`
`{"issue_identifier", "looked_at", "new_since_looked": 0}`, `404` `ticket_not_found` for a ticket with no
record (also when the record goes before the mark is written), `502` `store_error` when the store refuses
the write, and `422` without `issue_identifier`.

Each event of the events feed (`GET /api/v1/repos/:repo_key/tickets/:issue_identifier/events`, with or
without `group=run`) carries `new`: `true` when it is later than the mark, or the person never looked.

The Director sends the look when the person leaves a ticket page they had in front for at least two
seconds: another place in the window, the window closing, or the app quitting. It never sends it on
opening the page or from a read, so a page kept open keeps the `looked_at` it opened with: its line
"Since you last looked" stays where it was for the visit, while each new event still comes `new` and gets
its dot. A first visit (`looked_at` null) shows no line, no dots and no count, although the feed calls
every event new then.

## Creating a ticket

    POST /api/v1/control/tickets  {"repo": "symphony", "title": "Undo a Director move", "ask": "Let me undo a move within ten seconds.", "priority": "high"}

Creates a ticket in Symphony's record and needs the control token. Symphony is where the ticket
starts: the record exists before the route answers, and its Linear issue is created from it
afterwards.

| Field | What it holds |
| --- | --- |
| `repo` | Required. The key of a configured repository. |
| `title` | Required. The ticket's title, without an identifier. |
| `ask` | Required. What is asked, word for word, at most 100,000 characters: recorded as the ticket's first ask (`source: "control"`) and its description. |
| `priority` | Required. One of Linear's five, by name (`urgent`, `high`, `medium`, `low`, `none`) or number, as `/control/priority` takes it. |
| `parent` | Optional. The ticket it is a sub-ticket of, by its identifier, its id or an external key. |
| `depends_on` | Optional. A list of tickets, named the same way, it cannot start before: each is stored as a `done` dependency, as `/control/dependency` stores one. A ticket the new one is under (its `parent`, or any above it) is refused: it waits for its sub-tickets to end. |
| `position`, `after`, `before` | Optional, one of them. Its place in the queue, as `/control/queue/move` takes it: `top` or `end`, or after or before a ticket of the same scope (the top level, or the parent's sub-tickets). With none it joins the end of its scope. |
| `attachments` | Optional. Files for its runs, sent before: see "Attaching files" below. |

```json
{ "action": "create_ticket", "issue_id": "01M8SY13…", "issue_identifier": "SY-13", "repo_key": "symphony", "linear_behind": true }
```

The answer is `201`. In one write of the store the ticket gets a Symphony-issued id and identifier
(the repo's prefix and its next number), its record (the title, the ask as its description, the
priority, phase `Todo`, the user the repo's route polls with as its assignee, the parent), its
dependencies and its place, so dispatch can take it at once. Every field is checked before anything
is written: a missing field, an unknown repo, parent, dependency or neighbour, an ask too long, a
priority that is not one or a refused prefix is `422` `invalid_request`, its `message` naming the
problem; a place that breaks the queue (a neighbour in another scope, above a ticket it depends on)
is `409` `move_not_allowed`; a store that could not write is `502` `store_error`. A refusal writes no
record, no ask and no dependency.

Then, outside the request, Symphony creates the Linear issue from the record: its title is the
identifier and the title (`SY-13 Undo a Director move`), its description the ask, with the record's
priority and phase as its state, the parent's Linear issue as its parent, and the repo's Linear team,
first project and the record's assignee. Symphony chooses the issue's id before it sends the create
and stores it as the ticket's `linear` reference, so a webhook delivery or a poll that reports the
new issue finds the same ticket, never a second one. Once Linear answers, the issue's key and URL are
stored in that reference and `linear_behind` turns false. When Linear fails, the ticket is still
worked (Symphony writes nothing to Linear for it meanwhile) and the repo poll creates the issue again
at each poll, with no person, until it succeeds; a parent whose own Linear issue is behind holds its
sub-ticket's create until it exists. Tickets a person files in Linear are still ingested as before.

Every ticket Symphony files itself goes through the same creation, with no route: a Conductor's
sub-ticket (a split, a tree `add`, a ticket a turn files), a run's sub-ticket
(`linear_create_subissue`), an epic review's follow-up and a self-heal fix ticket. The filing writes
the record at once, with the parent, the dependencies and the queue place it chose, its ask and its
`ticket.filed_from`; its Linear issue is created from the record afterwards, in the team and project
the filing chose (held on the record) with the labels it set, and a follow-up's issue is linked as
related to the ticket it came from once both issues exist. No other code creates a Linear issue.

## Attaching files

A prototype, a screenshot or a document goes to a ticket with its creation or with a message, and every run
of the ticket reads it, so none is committed to a repository only for a run to see it
(`SymphonyElixir.TicketFiles`). First each file's bytes, one request a file, under their SHA-256:

    PUT /api/v1/control/files/<sha256>   (Content-Type: application/octet-stream)  the file's bytes

It answers `200` with `sha256` and `bytes`, and keeps the file a day. A body whose SHA-256 is not the
address's is `422` `sha256_differs`, an address that is no SHA-256 (64 lowercase hex characters) `422`
`invalid_sha256`, a file over `ledger.artifact_max_bytes` (50 MB by default) `413` `too_large`. A file a
ticket already holds need not be sent again.

Then `attachments` of `POST /api/v1/control/tickets` or `POST /api/v1/control/message` names them:

```json
{ "attachments": [{ "name": "prototype", "about": "The approved design of the home page.",
                    "files": [{ "path": "index.html", "sha256": "9f86…" }, { "path": "photos/hero.jpg", "sha256": "60303…" }] }] }
```

| Field | What it holds |
| --- | --- |
| `name` | Required. The attachment's name, a plain file or folder name of at most 80 characters: its folder in the sandbox. |
| `about` | Optional. What it is for, at most 500 characters: the run's agent and the Conductor read it. |
| `files` | Required. Each file's `path` inside the attachment, a plain relative one, and its `sha256`. At most 500 files and 200 MB. |

A request takes at most 20 attachments and is checked whole before anything is written: on a new ticket a
problem is `422` `invalid_request`, on a message `422` `invalid_attachments`, its `message` naming it. Each
attachment is a `files.attached` event of the ticket, and a message sent with some names them (`files`). A
message whose files could not be stored is not sent (`502` `store_error`); a new ticket is created without them,
and a note on it says which.

An attachment sent again under the same name (whatever its case) takes the older one's place whole for the
next run: a file the newer one leaves out is gone from it. The older one stays on the ticket's history. A run
that is working keeps the files it started with.

A run on a host finds them in a read-only folder beside its clone, `ticket-files-<issue id>`, each attachment
a folder of its name, and its prompt lists them; a file that cannot be put there fails the run's setup (the
step "Fetch the attached files"). A sub-ticket's runs have those of every ticket it is a part of too, its own
in place of one of the same name. Code Review and a landing run, which work on the Mac, have copies in their run's temp folder. So do
the Grooming turn that writes the ticket's plan and the reviewer that traces it; the Conductor's other turns read
their names, what each is for and their paths. QA judges screens by them.
The design files Symphony copied from the ticket's Linear issue are among them.

`GET /api/v1/<issue_identifier>` lists the ticket's own under `files`: each `name`, `about` and its `files`
(`path`, `bytes` and the `artifact` that `GET /api/v1/artifacts/:id` reads).

## Messages

Writing to a ticket works like a prompt sent to it (`SymphonyElixir.Messages`).
`POST /api/v1/control/message` takes `repo_key`, `issue_identifier` and `text` (at most 100,000 characters, as long as an ask), and optionally `attachments` ("Attaching files", above),
and needs the control token; `POST /api/v1/control/note` is an alias of it, kept for older callers. It records a `message.sent` event on the ticket's ledger: the text, who wrote
it (the person, the Director, whom the token names today) and when, and answers `200` with the event as the
events feed shows it. Each message is its own event; none replaces or hides an earlier one. Blank or
over-long text is `400` `invalid_note`, a ticket with no record `404` `ticket_not_found`, and a request
without `repo_key` or `issue_identifier` `422`.

The next run of the ticket, of any kind (implementation, rework, code review, QA, CI fix), is given every
message no run was given yet, oldest first, at the very top of its prompt, under the heading "Messages from
the person", each with when it was written. Symphony then records a machine `message.read` for each:
the message (`message_id`, the `message.sent` event's id), the run (`run_id`) and when (`at`), keyed by the
message, so a message is given to exactly one run as new. Later runs read it in the ticket's history
summary (its Messages section), not as a new instruction. A run is given only the messages written before it
started (its `run.started`), however many prompts it builds (each step of a stepped pass, a retry), so a
message sent while it works waits for the next run: the run's own history summary leaves it out too,
so the run in progress never reads it. Sending a message never starts, stops or reorders a
run. A preview of the prompt records nothing.

In the events feed (`GET /api/v1/repos/:repo_key/tickets/:issue_identifier/events`, with or without
`group=run`), a `message.sent` has `summary.title` "You wrote" ("<name> wrote" for a writer other than the
Director), the text as `summary.detail`, and `read`: null while no run read it, else `run_id`, `run` (the
run's title, "Implementation run 2") and `at`. A `message.read` sits in its run's group as "Message read by a
run".

### A groomed ticket: the Conductor answers

On a ticket that has a plan (a `plan.written`), while `conductor.enabled` is on and
`conductor.junctions` lists `message`, a message goes to the ticket's Conductor and to no run. The
request answers as above, and the Conductor's turn starts at once, in the background:

- Its reply is a `conductor.update` event with `junction: "message"` whose `parent` is the message's
  event id. It says what the Conductor took the message to be and what it did.
- A message that changes what is asked: Symphony records a new `plan.written` (`by: recalibration`,
  with the Conductor's reason) and then the message as an `ask.recorded` (`source: "message"`, `from`
  the message's event id).
- Information a run needs is passed to the working run (`conductor.steer`, `trigger: "message"`) or,
  when none works or steering is off, recorded as `conductor.instructions` for the next run. A run
  whose work the message makes wrong is stopped (`conductor.intervention`, `action: "stopped"`).
- The answer may split a ticket that has no pull request into sub-tickets and change the ones it has
  (the tree operations), and it may waive a check nobody can prove (`check.waived`).
- A turn that fails, times out or answers something Symphony cannot read is counted on the message
  in a status note, and the message stays owed its turn: the next poll tries again. A turn whose task
  stopped (an error, a kill) is counted the same way, with what stopped it, and its run ends with that cause. After 3 failed
  tries Symphony leaves its own reply under the message: "The Conductor could not read this message
  (…), 3 times, so nothing was done with it. It stays in the ticket's history. Send it again to have
  it read."
- A message written before the ticket had its plan is answered as soon as the plan is written. A
  message with no reply yet is still owed its turn after a restart of Symphony.
- One Conductor turn works on a ticket at a time. A message that arrives while another turn works on
  the ticket (a tree turn, a run's junction, Grooming, an earlier message's turn) waits, and its turn
  starts when that one ends. One turn answers every message that waits at that moment: the reply
  hangs under the newest, and each earlier one gets its own `conductor.update` ("Answered together
  with your later message, below.", `refs` the newest message). The turn reads every ask that stands and the
  newest 20 messages with their replies.
- No run of the ticket starts while a turn on its messages is owed or works: what the Conductor reads
  may change the plan or send the ticket elsewhere. The ticket shows "Tracing the plan" while the
  message's turn grooms it, "With the Conductor" while the turn answers, "Waiting on the Conductor" while
  the turn is owed and does not work yet, and is dispatched as the turn ends.
- While no provider of `runs.conductor` can take a run (a paused provider, a usage limit), or
  Symphony or the repository is paused, the turn waits, still owed, and is not counted as failed.
- On a ticket in Done or Canceled the Conductor may only reply, or have a new ticket created: in
  Todo, Urgent, in the same team and project, linked to the finished one as related, with the
  message as its ask (`ask.recorded`, `source: "message"`) and a `ticket.filed_from`.
- A message on a sub-ticket is also shown to its parent's Conductor (`child_message`), once the
  sub-ticket's own Conductor replied. It owes no reply and records nothing unless it changes the
  parent's plan or its sub-tickets. One turn of the parent reads every such message that waits, and
  the parent records each as read in a status note.

No `message.read` is written for such a message, and `read` stays null in the feed. With the
Conductor or the `message` junction off, a groomed ticket's messages are read by its next run, as
on any other ticket.

Symphony's own notes (`note`: "QA waits on the PR watcher…", the notes of a stop or a move) are not
messages: they keep their type and are never given to a run as the person's words.

Before messages, a person left one note for the next run (a person's `note`, read by a `note.read`). Each
ticket's note was turned into one `message.sent` at the note's time, with its `message.read` when a run had
read it, once, at startup; the run store marker `messages_from_notes_v1` records that it ran.

## `brief`

What the ticket does and why, in a person's words, with its walkthrough (fact 25 of
`docs/design/director-ticket-page.md`; `SymphonyElixir.TicketBrief`). Null until a run wrote one.

| Field | What it holds |
| --- | --- |
| `brief.id` | The id of the `brief.written` event it comes from. |
| `brief.text` | What the ticket does and why, in plain words: at most 1,200 characters, no backtick. |
| `brief.walkthrough` | The steps a person takes to see it work, as prose: at most 4,000 characters, no backtick. |
| `brief.at` | When it was written. |
| `brief.by` | Who wrote it: `kind` (`agent`), `run_kind` and `run_id`. |

An implementation, rework or review-feedback run writes it with `ticket_record` as a `brief.written` event:
at its first delegated step, and again at its handoff when the work changed what the ticket does. The newest
`brief.written` is the brief; the earlier ones stay in the ticket's history. The catalog refuses a brief
over its bounds or holding a backtick, and from any other run kind, the machine or a person. Linear's
description is left as it is. The summary of the ticket's history that every run's prompt carries opens
with the brief, in full, under `Brief`.

## `plan`, `checks`, `asks` and `trace`

What a groomed ticket works from (`SymphonyElixir.TicketPlan`, `SymphonyElixir.TicketChecks`). A ticket is
groomed when its history holds a `plan.written`; a ticket that holds none reads `plan: null`, `checks: []`
and the asks it has, if any.

| Field | What it holds |
| --- | --- |
| `plan` | The newest `plan.written`, without its checks: `version`, `reason`, `by` (`grooming`, `recalibration`, `parent`, `run`), `shape` (`single`, `split`), `layers`, `summary` (for a person), `text` (for agents), `size` (`tokens`, `runs`), `sub_tickets` for a split (each `key`, `title`, `ask`, `after`, `repo`, `identifier`), the event's id as `event_id` and when it was written as `at`. Null for a ticket with no plan. |
| `checks` | The plan's checks, in its order: `id` (the same across plan versions), `kind` (`outcome`, `evidence`, and `qa` in a plan written before checks had types), `statement`, `type` (`test`, `qa_step`, `design_match`, `removed`; a stored check of an older plan that fits none of them is not listed), `proof` (`test`, `qa`, `design`, `search`), for a `removed` check the `search` text and its optional `path`, and for a `qa_step` check `needs` (the app state it needs), `action`, `expect`, `size` and `story`. |
| `checks[].state` | `open`, `proved` (a `check.proved` names it, on any head, and no `check.reopened` came after it) or `waived` (no proof names it and a `check.waived` does). |
| `checks[].reopened` | For an open check whose proof Symphony found not to hold: the `reason` (`test_not_found`, `attachment_removed`, `nothing_attached`, `found_again`; `skipped`, `never_ran` and `failed` only in events from before 2026-12-24), its `text`, the `event_id` and `at`. Null otherwise. |
| `checks[].proved_by` | The newest proof: `by`, `test` (every test that proves it, as one text), `tests` (each with its `file` and `name`; null when the proof names one test as a text), `evidence`, `details`, the proof's `event_id`, `at`, `head` and `run_id`. Null until the check is proved. |
| `checks[].waived` | The waiver: `reason`, `event_id` and `at`. Null when the check was not waived. |
| `asks` | Every `ask.recorded`, oldest first: `text` (what a person asked for, word for word), `source` (`linear`, `message`, `parent`, `control`: the ticket was created through `POST /api/v1/control/tickets`), `from` (the parent ticket or the message event), `at` and `event_id`. |

`trace` is the loop a first plan goes through before it is written (`SymphonyElixir.Conductor.PlanTrace`):
a draft, a fresh reviewer's trace of it, and a draft again while a major gap is open. When the traces stop
converging the last draft is published with no trace of its own, and `trace.gaps` keeps the ones it answered. It is null before
the first draft, and stays after the plan is written. A sub-ticket whose plan its parent's split wrote holds that draft
from the start (`tracing`, round 1), and is traced when it is about to start.

| Field | What it holds |
| --- | --- |
| `trace.state` | `drafting`, `tracing` (also while a traced draft is about to be published), `asking` (a question to the person is open, or is asked next) or `published` (the ticket has its plan). |
| `trace.round` | The round the loop is in, from 1: the traces made, and one more while it works towards the next. |
| `trace.majors_by_round` | The major gaps open after each trace, oldest first, such as `[7, 3]`. |
| `trace.draft` | The newest draft, in the shape of `plan`, with its `checks` in the shape of `checks` above, all `open`. It is not the plan: `plan` stays null until it is published. |
| `trace.segments` | The newest trace's path, in order: `id`, `name`, `where`, `exists` (`yes`, `partly`, `no`), `owner` (the check or sub-ticket that builds it, `none needed`, or null) and `tested_by`. |
| `trace.gaps` | The gaps open after the newest trace: `id`, `segment` (a segment's `id`), `missing` and `severity` (`major`, `minor`). |

A check the newest plan dropped is no longer listed; one it kept keeps its state. The summary of the
ticket's history that every run's prompt carries opens, for a groomed ticket, with `Ask`, `Plan` and
`Checks` in the brief's place.

## The `tests.ran` event

A run's test result is a `tests.ran` event on the ticket's history: `passed` and `failed` (both
required, integers of 0 or more) and, when known, `skipped`, `duration_ms`, the test `files` that
ran, the `failed_files` among them and their skipped or excluded tests (`tests_not_run`) when the framework names them. A test command that broke counts as one failed test, with all its files in `failed_files`; one that gave no result leaves its files in `files_without_result` (`tests_without_result` for single tests), and `command_errors` says why. An end-to-end test that reached no result is in `tests_without_result` too. `failed_then_skipped` names the tests that failed earlier in the round and were skipped in this run. A run of single tests holds `tests` and the `failed_tests` among them, each `<file>: <name>`, and no `files`; `workspace_state` is a digest of the files and services the tests ran on. A call that repeated adds `repeat` (how many times it was asked to),
`repeats_passed` and, when one failed, `failed_repeat` (its number), and its title ends "20 of 20 repeats passed" or "repeat 7 of 20 failed". The `run_tests` tool records it for the run, with the counts its test framework's results state and
the files it ran. The tool alone records it (`ticket_record` refuses the type), so each one is a
test run Symphony saw. In
the events feed (`GET /api/v1/repos/:repo_key/tickets/:issue_identifier/events`, with or without
`group=run`) the event sits in its run's group, its `payload` holding those fields as recorded, and its
`summary.title` reads "Tests ran: 1 failed, 41 passed, 2 skipped" (the failed and skipped counts only
when above 0), with the duration as `summary.detail`.

```json
{ "type": "tests.ran", "run_id": "run-impl-1", "payload": { "passed": 41, "failed": 1, "skipped": 2, "duration_ms": 95000 } }
```

A code review's `verdict.recorded` carries its `trace` in its `payload` (absent on a verdict with
none, such as an approval carried to a new head): `segments`, the path the change lives on, `gaps`,
what is missing on it, and `earlier`, what earlier reviews asked for, each with its `state`
(`closed`, `partly` or `open`).

```json
{ "segments": [{ "id": "p1", "name": "The runner's key", "where": "the runner", "exists": "yes", "evidence": "lib/key.ex:12", "owner": "c1", "tested_by": "key_test.exs" }],
  "gaps": [{ "id": "g1", "segment": "p1", "missing": "Nothing grants the key.", "would_cause": "The run stops.", "suggested_fix": "Grant it at dispatch.", "severity": "major", "needs_director": false }],
  "earlier": [{ "id": "r41f2", "state": "closed", "proof": "lib/key.ex:20", "missing": "The error path is untested." }] }
```

A call of the `run_checks` tool is a `checks.ran` event in the same place: `findings` (how many
findings its static checks returned) and `formatted` (how many files it formatted), both required
integers of 0 or more. Only the tool records it, never `ticket_record`. Its `summary.title` reads
"Checks ran: 2 findings" or "Checks ran: no findings", with "1 file formatted" as `summary.detail`
when it formatted any.

A lookup of a Conductor turn's code tools (`code_search`, `code_read`) is a `code.looked` event:
`tool`, the `ref` it read (the ticket's branch while its pull request is open, else
`origin/<base branch>`), the `pattern` or `path`, `from_line` and `to_line` for a read, and how much
it `found` (matches, lines or folder entries). Only the tools record it, at most five per turn. It
is bookkeeping: the timeline's default view leaves it out. Its `summary.title` reads "The Conductor
searched the code for `queue`" or "The Conductor read `lib/queue.ex`", with the path and the ref as
`summary.detail`.

The check a test proves is the `check.proved` the feed already carries: with `by: "test"`, its
`check_id` (the plan's check) and the `tests` the run named (each a `file` and a `name`), the first of
them as `test`; a proof that named one test as a text has `test` alone. The Director reads both events into typed
values from these fields only.

## `running`

The live run, null when none is. Beside the run's session, workspace and tokens, it says what the run is
doing now, for the run in place on the ticket page (facts 4, 8 and 13 of
`docs/design/director-ticket-page.md`; `SymphonyElixir.PhaseSteps.Transcript`):

| Field | What it holds |
| --- | --- |
| `current_step` | The step the run started and has not ended, from its `step.started` on the ledger: `id`, `title`, `mode` and `started_at`. Null between steps and on a run with no step list. |
| `recent_lines` | The run's lines, oldest first, every one the session stream still holds the orchestrator buffers for the run: that step's while `current_step` names one, else the lines since the run's last step completed, or the whole stream's for a run that walks no steps (a QA or Code Review run, whose lines the Director draws under the run). Each is a line as below; a Claude tool call carries its arguments in short, its `tool` and its `file` as the saved lines do, another harness's only the tool's name. |

Once a step ends, its whole slice of the session transcript is a `transcript` artifact on its
`step.completed`, served by `GET /api/v1/artifacts/:id` like any other, so the Director's timeline unfolds
the step from the ledger. A run's whole session, the `transcript` artifact its `run.ended` keeps, reads
as the same lines at `GET /api/v1/artifacts/:id/lines`: the Director's session reader reads it for a run
that walks no steps. It is JSON lines (`text/x-ndjson`), one object a line:

| Field | What it holds |
| --- | --- |
| `kind` | `say` (what the agent said), `tool` (a call: the tool's name and its arguments summarised, the command, path, pattern or query when it has one, else its input as JSON) or `result` (what the call returned, summarised). |
| `text` | The line. What the agent said is whole, its line breaks kept (it is Markdown); a call's arguments have their whitespace folded and are bounded at 300 characters; a result keeps its lines, blank ones dropped, bounded at 500. |
| `tool` | On a call, the tool's name (`Bash`, `Edit`, `mcp__symphony__ticket_record`): the app counts a step's actions from it, never from `text`. |
| `file` | On a call whose input names one (`file_path`, `notebook_path` or `path`), that file: the app names the files written or edited from it. |
| `at` | When the entry was written; absent when the transcript gave no time. |
| `duration_ms` | On a result, how long its call took. |
| `failed` | `true` on a result whose call failed. |

`GET /api/v1/issues/:identifier/transcript` (and under `/api/v1/repos/:repo_key`) answers the whole session's own
entries as `events`. For a ticket Symphony no longer runs or watches they are the newest run's that kept a
session (`run_id`), and `runs` lists every ended run that did, newest first: `run_id`, `run_kind`, `run_number`,
`ended_at` and `transcripts`, its artifacts (`id`, `kind`, `mime`, `label`, `available`, `url`). A session too large for
one artifact has several, in order.

A step's slice holds the lines of every turn it ran (a retry adds to them), cut only at whole entries, so a
session's slices concatenated are the lines of its whole transcript. A machine step has no slice, a turn that
said nothing leaves none, and a session Symphony reads no transcript of (Codex's, or one on another host)
has none.

# The Home read

`GET /api/v1/home`: the two lists the Director's Home page draws, already shaped
(`SymphonyElixir.Home`, `docs/design/director-window-and-home.md`, section Home). It is built from the
ticket records, their ledgers and what the orchestrator walked at its last poll cycle (the dispatch
order below), makes no Linear request, carries no time of its own and answers conditional requests
with an `ETag` and `304` as the ticket read does.

```json
{
  "in_progress": [
    {
      "kind": "epic", "issue_id": "e1", "identifier": "SHOP-280", "title": "Checkout that survives a reload", "repo_key": "shop",
      "counts": { "done": 4, "in_progress": 2, "needs_person": 0, "needs_fix": 0, "not_started": 3 }, "total": 9,
      "tickets": [
        { "kind": "ticket", "issue_id": "t5", "identifier": "SHOP-305", "title": "Checkout total rounding", "repo_key": "shop", "phase": "In Progress",
          "situation": { "kind": "working", "...": "..." }, "since": "2026-11-18T09:46:00Z", "working": true, "move": null }
      ]
    },
    { "kind": "ticket", "identifier": "TP-1480", "title": "A poll that changes nothing redraws nothing", "phase": "In Progress",
      "situation": { "kind": "waiting_on_you", "...": "..." }, "since": "2026-11-18T09:55:00Z", "working": false,
      "move": { "name": "unblock", "allowed": true, "reason": null }, "...": "..." }
  ],
  "queue": {
    "roots": [
      { "issue_id": "q1", "identifier": "SHOP-311", "title": "Gift card balance on the receipt", "repo_key": "shop",
        "epic": { "identifier": "SHOP-280", "title": "Checkout that survives a reload" }, "after": "SHOP-305", "also_waits_on": [], "situation": null,
        "children": [
          { "identifier": "SHOP-312", "after": null, "also_waits_on": ["SHOP-309"], "situation": null, "children": [], "...": "..." }
        ] },
      { "identifier": "MOT-93", "epic": null, "after": null, "also_waits_on": [], "situation": { "kind": "waiting_for_slot", "...": "..." }, "children": [], "...": "..." }
    ]
  },
  "outside": { "backlog": 12, "below_priority": 3, "epic": 2, "behind": 4 },
  "slots": { "total": 2, "used": 2, "free": 0, "holders": [{ "issue_id": "t5", "identifier": "SHOP-305", "state": "In Progress", "running": true, "...": "..." }], "...": "..." }
}
```

`slots` is the dispatch order's `slots` (below): the slot count, how many are used and free, and the
ticket that holds each slot, none of these before the orchestrator's first walk; with `entries`, the slot
cards (below). Every entry of `in_progress`
and of `queue.roots`, children included, carries `in_progress`: true exactly when the ticket holds a
slot, which is the only meaning of in progress (SPEC.md Section 8.3).

`in_progress` is every ticket that has started and has not landed or been cancelled: its phase is past
Todo (and Backlog) and not terminal, or a run works on it, whatever it is doing now. Its entries come in
the dispatch order (a ticket the walk did not reach after the others, by identifier); an epic stands where
its first ticket would.

| Field | What it holds |
| --- | --- |
| `kind` | `ticket`, or `epic` for an epic's node. |
| `issue_id`, `identifier`, `title`, `repo_key`, `phase` | The ticket. |
| `situation` | The ticket's `situation`, as the ticket read gives it. |
| `since` | The situation's `since`. |
| `working` | Whether a run works on the ticket now. |
| `move` | When the ticket waits on the Director (`situation.kind` `waiting_on_you`), the move that answers it: its `moves` entry (`allowed`, `reason`) with its `name`, `answer` when it has an open question, else `unblock`; null otherwise. |

An epic's node holds the tickets of the epic in progress (`tickets`, entries as above) under the epic's
`issue_id` (null when Symphony holds no record of the epic), `identifier`, `title` and `repo_key`, with
`counts` of the epic's tickets by state, which `total` sums: `done`, `in_progress`, `needs_person` (it
waits on the Director), `needs_fix` (in Rework or CI Fix) and `not_started` (Backlog or Todo). The epic's
tickets are the records naming it as their parent; a cancelled
one counts in none. An epic is a node only while one of its tickets is in progress; a ticket with no epic
is an entry of its own.

`queue.roots` is every ticket Symphony would dispatch that has not started, as a tree: a ticket in Todo
that the dispatch walk reached (assigned, in a set-up repository) at a priority `tickets.priorities`
dispatches. A ticket's `children` are the queued tickets it blocks. A ticket blocked by two
queued tickets appears once, under the one that lands last (the one with more queued tickets above it,
then the later in the dispatch order), and names its other open blockers in `also_waits_on`. A root waits
on no queued ticket: when it waits on a ticket in progress, `after` names the one later in the dispatch
order (the others in `also_waits_on`); a root that waits on nothing carries its `situation`, null on
every other entry. Roots that are ready come in the dispatcher's order, then the roots with an `after`,
in the order of the ticket they wait on; children come in the dispatch order. `epic` is the ticket's
epic (`identifier`, `title`), null when it has none. An empty queue is `"roots": []`.

`outside` counts the open tickets neither list holds, with no rows: `backlog` (in Backlog),
`below_priority` (in Todo, at a priority `tickets.priorities` does not dispatch), `epic` (an epic none of
whose tickets is in progress) and `behind` (a queued ticket whose open blocker is outside both lists, or
behind one). A ticket in Todo the dispatch walk does not reach counts in none.

When the orchestrator can't be read the situations are the records' alone, the queue tree is empty (no
walk to read), the slot entries are numbered to the configured slot count and the answer carries `error`
(`snapshot_timeout`, `snapshot_unavailable`).

## Slot entries and queue rows

The new Home (`docs/design/prototypes/home-queue/README.md`) reads two more parts, built from the
ticket records at the read (`SymphonyElixir.Home.Slots`, `SymphonyElixir.Home.Queue`): a read made
after a queue move, a slot count change, a Start or a Stop (and the stream's `queue` notice) shows it.

    GET /api/v1/home?offset=0&limit=100
    GET /api/v1/home?view=<id>&offset=100
    GET /api/v1/home?phase=Todo,Backlog&epic=TP-1400

`slots.entries` is one entry per slot, from 1 to the slot count (and any higher number a ticket still
holds after the count was lowered), in number order: `slot`, `empty`, `since` (when the slot's owner
took it), `epic` and `ticket`, both null for an empty slot. A sub-ticket that runs through its
ancestor's slot, at any depth, shares that slot's number: the card is then that ticket's (the one a run
works on, else the one that joined the slot last) and `epic` is the slot's owner (`issue_id`,
`identifier`, `title`, `repo_key`, `since`, and its sub-tickets `done` and `total`); otherwise `ticket`
is the owner's own and `epic` is null.

```json
{ "slot": 1, "empty": false, "since": "2026-11-21T09:00:00Z",
  "epic": { "identifier": "TP-1607", "title": "Home: the queue", "since": "2026-11-21T09:00:00Z", "done": 7, "total": 14, "...": "..." },
  "ticket": {
    "issue_id": "t5", "identifier": "TP-1631", "title": "The Home read", "repo_key": "symphony", "phase": "In Progress",
    "situation": { "kind": "working", "...": "..." }, "since": "2026-11-24T07:16:00Z", "working": true, "waits_on_you": false, "move": null,
    "current_stage": "coding",
    "stages": [{ "id": "coding", "name": "Coding", "state": "current", "tokens": 1200000, "runs": 1 }, { "id": "code_review", "state": "not_yet", "...": "..." }],
    "tokens": { "used": 1200000, "budget": 100000000 },
    "plan": { "summary": "GET /api/v1/home gains what the new Home screen needs." },
    "checks": { "proved": 5, "waived": 0, "total": 9, "next": { "id": "c6", "statement": "The queue is read in pages." } },
    "pull_request": { "number": 1062, "url": "...", "state": "open", "draft": false, "files_changed": 12, "additions": 840, "deletions": 60,
                      "branch": "auto/TP-1631", "ci": "running", "review_state": "..." }
  } }
```

`stages` are the ticket read's `lifecycle` stages without their times; `tokens.budget` is the token cap
(null with none). `plan`, `checks` (null for a ticket with no plan) and `pull_request` (null before one
is read; `ci` is `failed`, `running`, `passed`, or null with no check) are null when the ticket has none
yet.

`queue.rows` is one page of the queue: every open ticket with a place in the stored queue that is not in
work (it holds no slot, no run works on it, and no ancestor of it holds a slot or has a run), Backlog
included, flat, in the stored order. A ticket's parent is the one its own record names, which the
read that files it writes, so a sub-ticket that never ran sits under its parent.

| Field | What it holds |
| --- | --- |
| `issue_id`, `identifier`, `title`, `phase`, `repo_key` | The ticket. |
| `number`, `path` | Its position: the top-level number, then its number inside each parent (`"6.1"`, `[6, 1]`), counted over the whole queue before the filter and the page. |
| `parent` | The identifier of the row it sits under; null at the top level. |
| `waits_on` | Its open stored dependencies: `issue_id`, `identifier` and `kind` (`done`, or `released`: it needs a release). |
| `sub_tickets` | An epic's sub-tickets, `done` and `total` (a cancelled one counts in neither); null for a ticket with none. |
| `situation`, `waits_on_you`, `move` | Its `situation`, whether it waits on the Director, and the move that answers it, as in `in_progress`. |

Beside the rows: `count` (the rows the filter keeps), `total` (the rows of the whole queue), `offset`,
`limit` (default 100, at most 500), `next_offset` (the `offset` of the next page, null on the last),
`view` (the saved view asked for, null without one) and `filters`. `offset` and `limit` are whole numbers
(from 0 and from 1). The filter is a saved view of the Tickets page (`view=<id>`) or its inline filters,
read as `GET /api/v1/tickets` reads them, with the same errors: `404` `view_not_found`, `400`
`invalid_query` (also for a malformed `offset` or `limit`). It keeps the rows it matches and the rows above
them, so an epic's row stays while one of its sub-tickets matches, with only the matching sub-rows under
it; the order stays the stored order, and the view's sort and columns do not apply.

# The dispatch order

`GET /api/v1/dispatch/order`, and `order` on `GET /api/v1/state`: every open ticket Symphony works,
grouped by the kind of its `situation`, and the dispatch candidates in the order the dispatcher starts
them, each with the reason it is or is not next (`SymphonyElixir.Dispatch.Order`).

The orchestrator walks the poll's candidates at the end of each poll cycle, after the cycle's dispatch
pass, in the order the pass walks them (the stored queue order) and through the pass's own gates and
slot decision, and numbers the ones in line in the order the slots go to them: while a parent keeps
the only slot, its sub-tickets come before a ticket at the top of the queue, which needs a slot of
its own. A ticket a
pass run now would start takes its slot for the tickets after it. The read is recomputed on the
triggers a poll cycle runs on and never on a timer of its own; it
makes no Linear request.

```json
{
  "generated_at": "2026-11-09T22:00:00Z",
  "computed_at": "2026-11-09T21:59:58.120Z",
  "next": "TP-1401",
  "slots": {
    "total": 2,
    "used": 1,
    "free": 1,
    "holders": [{ "issue_id": "t9", "identifier": "TP-1399", "state": "Code Review", "repo_key": "symphony", "since": "2026-11-09T20:10:00Z", "running": false }],
    "concurrency": { "max_total": 2, "finishing_max": 0 },
    "work_used": 1,
    "work_free": 1,
    "finishing": { "slots": 0, "used": 0, "running": [] },
    "epic_lanes": { "max_total": null, "lanes": [], "queued_epics": [], "shared": { "slots": null, "used": 1 } }
  },
  "queue": [
    { "identifier": "TP-1401", "position": 1, "outcome": "starts", "reason": "next: a slot is free", "slot": "shared", "starts_now": true, "...": "..." },
    { "identifier": "TP-1402", "position": 2, "outcome": "waits", "reason": "2nd: behind TP-1401", "wait": "work slots full", "starts_now": false, "...": "..." }
  ],
  "groups": [
    { "kind": "blocked_by_ticket", "count": 1, "tickets": [{ "identifier": "TP-1408", "outcome": "held", "reason": "Waiting for TP-1399 to finish", "...": "..." }] },
    { "kind": "waiting_for_slot", "count": 2, "tickets": ["..."] }
  ]
}
```

| Field | What it holds |
| --- | --- |
| `computed_at` | When the orchestrator walked the candidates; null before its first poll cycle. |
| `next` | The identifier of the ticket first in line; null when none is. |
| `slots` | The slots the walk read (SPEC.md Section 8.3): `total` (`max_total`), `used`, `free` and `holders`, each slot's ticket (`issue_id`, `identifier`, `state`, `repo_key`, `since` it holds the slot, `running` whether a run works on it now), the longest held first; a PR run with no ticket counts as a holder while it runs. `concurrency`, `work_used` and `work_free` repeat them as before; `finishing` and `epic_lanes` stay, empty: those settings have no effect. |
| `queue` | The tickets in line, by `position`. |
| `groups` | Every open ticket exactly once: each walked candidate, and every ticket record neither removed nor in a terminal state. The groups follow the situation kinds' precedence and hold only kinds some ticket has; within one, tickets in line come first by `position`, then the rest by identifier. |

Each ticket, in `queue` and in `groups`:

| Field | What it holds |
| --- | --- |
| `issue_id`, `identifier`, `title`, `state`, `repo_key` | The ticket. |
| `outcome` | `starts` (a pass run now starts it), `waits` (it waits for a slot, or it is a sub-ticket that waits only for tickets that go before it in the slot it works through), `paused` (its gates are open but the whole pass is paused), `held` (a gate keeps it out of the pass), `running` (a run works on it) or `not_a_candidate` (an open ticket the poll does not offer for dispatch: Backlog, a parent waiting on its sub-tickets). |
| `position` | Its place in line, 1 for the next one; null for `held`, `running` and `not_a_candidate`. |
| `reason` | `next: a slot is free`; `next: ` and why it waits (`next: work slots full`, `next: waiting for TP-1399 to be done`); `2nd: a slot is free` for a later one a pass run now starts too; `2nd: behind TP-n` for a later one that waits; the pause's line for a paused one (`dispatch is paused: updating to v0.0.1.825`); the gate's reason for a held one (`Waiting for TP-1399 to finish`); `already running` for a running one; the situation's `cause` for one that is not a candidate. |
| `wait` | For `waits`: why it waits (`work slots full`, or `no worker host is free` for a ticket that holds its slot). |
| `rule` | The rule behind a `held` or `paused` ticket (`priority`, `usage_limit`, `symphony_pause`, `daily_budget`...), as `dispatch_skipped` names it; null when no rule is. |
| `slot` | For `starts` and `running`: `shared`, the one kind of slot. |
| `in_progress` | Whether the ticket holds a slot: true exactly for the `holders` of `slots`. |
| `starts_now` | `true` for `starts`. |
| `situation` | The ticket's `situation`, as the ticket read gives it. |

The read answers `200` with `error` (`snapshot_timeout`, `snapshot_unavailable`) when the orchestrator
can't be read, as `GET /api/v1/state` does.

# The events across tickets (the Journal)

`GET /api/v1/events?since=&until=&repo=&epic=&classes=&notable=&limit=`: the events of every ticket,
of Symphony's own stream (its pauses and questions) and, of the infrastructure stream, the GitHub
runners that keep failing on a VM and the GitHub jobs not run again, newest first and paged
(`SymphonyElixir.TicketEvents.Journal`). It reads Symphony's store only and makes no Linear request.

```json
{
  "events": [
    {
      "id": "01JC…", "at": "2026-11-09T14:02:11Z", "type": "rule.action", "phase": "Code Review",
      "summary": { "title": "Reran the failed checks", "detail": "A check failed on PR #741…" },
      "rule": "a failed check runs again once", "bookkeeping": false,
      "ticket": { "repo_key": "symphony", "identifier": "TP-1401", "title": "The situation read model" },
      "class": "rule", "notable": true, "by": { "kind": "rule", "name": "PR watcher R22" },
      "...": "the ticket feed's other fields"
    }
  ],
  "next_until": "2026-11-09T13:40:00Z"
}
```

| Parameter | What it does |
| --- | --- |
| `since`, `until` | ISO 8601; keep the events after `since` and before `until` (both exclusive). |
| `repo` | A repository's key: its tickets' events, its GitHub jobs', and Symphony's own and the VMs' (they hold every repository). |
| `epic` | An epic's identifier: the epic's own events and its sub-tickets'. Symphony's own and the infrastructure's are left out. |
| `classes` | Comma-separated: `finding`, `move`, `note`, `pause`, `person`, `question`, `rule`, `run`, `situation`, `ticket`, `verdict`. |
| `notable` | `true` (the default): the notable events only; `false`: every event. |
| `limit` | Default 50, at most 200. A page never ends inside a group of events that share one `at`. |

Each event is the ticket feed's event (`GET /api/v1/repos/:repo_key/tickets/:id/events`) with:

| Field | What it holds |
| --- | --- |
| `ticket` | `repo_key`, `identifier` and `title` from the ticket's record; null fields on Symphony's own stream and for a VM's runners; a GitHub job has its `repo_key` alone. |
| `class` | The event's class, as `classes` filters it; `other` for a type no class names. |
| `notable` | Whether a rule of the notable rule set holds for it (below). |
| `by` | Who did it: `{kind, name}`, `kind` one of `symphony`, `rule` (`name` the rule: `CI wait`, `PR watcher R22`, `Self-heal`), `person` (the Director) or `run` (`name` its kind, with its `run_id`). |

`next_until` is the `at` the next, older page passes as `until`; null on the last page. A `since` or
`until` that is not ISO 8601, an unknown class, a `notable` other than `true` or `false` or a `limit`
that is not a positive integer answers `400` `invalid_query`.

## The notable rule set

An event is notable when one rule holds for it (`SymphonyElixir.TicketEvents.Notable`): a verdict; a
phase entered, or a person's move or cancel; a question asked or answered; a ticket's pause that
lasted at least 15 minutes (or has, so far); a `rule.action`; a fix ticket self-heal filed or a ticket
split off (`ticket.filed`); a ticket shipped (entered Done) or cancelled; a release installed
(Symphony's pause lost an update's build reason); the factory paused or resumed (Symphony's own pause
set or cleared); a `situation.changed` to `waiting_on_you`, `retrying` or `blocked_by_ticket`; the
third GitHub runner in a row that failed the same way on a VM (`infrastructure.github_runners_failing`);
a GitHub job that failed for its runner on a second attempt, whose rerun GitHub refused, or whose workflow run could not be
read, that is not run again (`infrastructure.github_job_not_rerun`).

## The `rule.action` event

Each time a rule of Symphony's acts on a ticket, the ledger records one `rule.action`
(`SymphonyElixir.RuleActions`): `rule` (its name), `action` (`rerun`, `paused`, `parked`,
`filed_ticket`, `lifted_pause`, `moved`, `updated_branch`, `auto_merge`, `asked`, `other`), `text`
(its line in plain words) and `filed` (the ticket it filed). The writers are each action the PR and CI
watcher applied (`PR watcher R22`), a pause reason a rule set or lifted (`CI wait`, `Release build
watch`, `Blocked-by links`, `Self-heal`, the update and instructions holds), the dispatch-loop guard,
the idle park and self-heal's new fix ticket. Its summary says what the rule did ("Paused the
ticket"), and the feed's `rule` names the rule by what it does ("a red or running check holds the
ticket"; a PR watcher row by what the row did, never by its number). The audit records the rules
write stay as they are.

# The aggregation read (Insights)

`GET /api/v1/aggregate?from=&to=&unit=30m|1h|6h|day|week&repo=&epic=&series=`: the numbers the
Insights pages (Quality, Usage and Shipped) draw, as series bucketed by period and unit, kept to a
repository and an epic (`SymphonyElixir.Aggregate`). It reads the run records' token counts and the
tickets' events from Symphony's store, writes nothing and makes no Linear request. The pages' older
reads (`/api/v1/history`, `/api/v1/shipped`, `/api/v1/runs`) stay until the pages move to this one.

```json
{
  "generated_at": "2026-11-09T20:00:00Z",
  "from": "2026-11-03T00:00:00Z",
  "to": "2026-11-10T00:00:00Z",
  "unit": "day",
  "repo": null,
  "epic": "TP-1400",
  "series": {
    "tokens": {
      "total": 477,
      "by": { "anthropic": 427, "openai": 50 },
      "tickets": { "TP-1401": 420, "TP-1402": 50, "TP-1400": 7 },
      "buckets": [
        { "start": "2026-11-03T00:00:00Z", "end": "2026-11-04T00:00:00Z", "value": 0, "by": {} },
        { "start": "2026-11-04T00:00:00Z", "end": "2026-11-05T00:00:00Z", "value": 120, "by": { "anthropic": 120 } }
      ]
    },
    "shipped": {
      "total": 1, "by": { "symphony": 1 }, "tickets": { "TP-1401": 1 },
      "buckets": [{ "start": "2026-11-06T00:00:00Z", "end": "2026-11-07T00:00:00Z", "value": 1, "by": { "symphony": 1 }, "tickets": ["TP-1401"] }]
    }
  }
}
```

| Parameter | What it does |
| --- | --- |
| `from`, `to` | ISO 8601 times or dates. A date `from` starts at its midnight; a date `to` takes in its whole day; a time `to` is exclusive. The period widens to whole buckets, and `from` and `to` in the answer are its bounds. Default: the 7 days that end with the bucket holding now. At most 366 days and 5000 buckets. |
| `unit` | `30m`, `1h`, `6h` (from UTC midnight), `day` (UTC midnight, the day the daily token budget resets on) or `week` (from Monday's UTC midnight). Default `day`. |
| `repo` | A repository's key: its runs and its tickets. |
| `epic` | An epic's identifier: the epic and the tickets whose record names it as parent (a run whose ticket has no record counts when its identifier is the epic's). |
| `series` | Comma-separated names (below); default all of them. |

Every series has its `total` over the period, that total `by` the series' key and by ticket
identifier (`tickets`), and one bucket per unit of the period, empty ones at `value` 0 with an empty
`by`:

| Series | Value | `by` | Source |
| --- | --- | --- | --- |
| `tokens` | Tokens (the run's and its reviewer's), at the run's start. | Provider: the run's, else the one its model names. | Run records, as `/api/v1/history`'s `tokens_per_day`: a day's bucket equals that day's `total_tokens` and `providers`. |
| `time_by_stage` | Milliseconds tickets spent in a stage, a stay split across the buckets it overlaps; the phase a ticket is in runs to now. | Stage id (`coding`, `code_review`, `qa`, `merging`), as the ticket read's `lifecycle` counts them. | The ledger's `phase.entered`. |
| `runs` | Runs started. | The status the run record ends with (`success`, `failure`, `timeout`, `stopped`...; `unknown`). | Run records. |
| `verdicts` | Verdicts recorded. | `kind:outcome` (`code_review:approve`, `qa:fail`). | The ledger's `verdict.recorded`. A day's `code_review:approve` is the approvals `/api/v1/history`'s `review` judges that day. |
| `shipped` | Tickets merged: one per ticket, at its latest completion Symphony noted, on its UTC day (Shipped's own read counts the host's local day). Each bucket also lists its `tickets`. | Repository. | Run records, with the 30 days before the period for runs that started before the merge. |
| `findings` | QA findings recorded. | Class. | The ledger's `finding.recorded`. |

A `from` or `to` that is neither an ISO 8601 time nor a date, a `from` not before `to`, an unknown
unit or series, or a period over 366 days or 5000 buckets answers `400` `invalid_query`. Like the
other reads of `/api/v1`, it needs no token.

# Saved views and the tickets read (the Tickets page)

The Tickets page's views live on the server (`SymphonyElixir.Views`, in the run store), so a view
saved on one client is listed by every other. A view is a name, filters, columns and a sort over the
ticket entity, and nothing more. Its columns and filters come from one catalog
(`SymphonyElixir.TicketColumns`), and every write is validated against it.

## The column catalog

| Column | Type | What it holds |
| --- | --- | --- |
| `identifier` | `identifier` | The ticket's identifier. |
| `title` | `string` | The ticket's title. |
| `repo` | `string` | The key of the repository the ticket lives in. |
| `epic` | `identifier` | The identifier of the epic the ticket is a sub-ticket of (its record's parent). |
| `phase` | `string` | The phase (state) the ticket is in. |
| `situation` | `situation` | The kind of the ticket's situation (the ticket read's `situation.kind`). |
| `situation_since` | `time` | Since when the situation holds. |
| `labels` | `list` | The ticket's labels. |
| `priority` | `integer` | Linear's priority: 0 none, 1 urgent, 2 high, 3 medium, 4 low. |
| `assignee` | `string` | Who the ticket is assigned to. |
| `url` | `string` | The ticket's page in Linear. |
| `created_at` | `time` | When the ticket was created. |
| `phase_at` | `time` | When the ticket entered its phase. |
| `updated_at` | `time` | When Symphony last wrote the ticket's record. |

| Filter | Column | Matches |
| --- | --- | --- |
| `repo` | `repo` | Any of its values, in any case. |
| `epic` | `epic` | The epic itself and the tickets whose record names it as parent, as the Journal's and the aggregation read's `epic`. |
| `phase` | `phase` | Any of its values, in any case. |
| `situation` | `situation` | Any of its kinds (`waiting_on_you`, `retrying`, `blocked_by_ticket`, `waiting_on_sub_tickets`, `waiting_for_provider`, `paused_by_rule`, `waiting_for_ci`, `waiting_for_build`, `waiting_for_slot`, `working`, `done`, `cancelled`, `unknown`). |
| `label` | `labels` | A ticket holding any of its labels, in any case. |
| `priority` | `priority` | Any of its values, integers from 0 to 4. |
| `since` | `updated_at` | The tickets whose record was written after its one ISO 8601 time. |

A ticket passes when every filter lets it through. A filter's `value` is a list (a single value is
read as a list of one), except `since`'s.

## `GET /api/v1/views`

```json
{
  "views": [
    {
      "id": "view-3f9a1c2b7d4e",
      "name": "Epic 6, waiting",
      "filters": [
        { "column": "epic", "value": ["TP-1400"] },
        { "column": "situation", "value": ["waiting_on_you", "waiting_for_ci", "waiting_for_build", "waiting_for_slot"] }
      ],
      "columns": ["identifier", "title", "situation", "priority"],
      "sort": { "column": "priority", "direction": "asc" },
      "created_at": "2026-11-10T04:00:00.000000Z",
      "updated_at": "2026-11-10T04:00:00.000000Z"
    }
  ],
  "columns": [{ "name": "identifier", "type": "identifier", "description": "The ticket's identifier." }],
  "filters": ["repo", "epic", "phase", "situation", "label", "priority", "since"]
}
```

The views by name, with the catalog's columns and filter names. Like the other reads of `/api/v1`, it
needs no token.

## `POST /api/v1/control/view` and `DELETE /api/v1/control/view/:id`

`POST` takes `name` (required, at most 120 bytes), `filters` (default none), `columns` (default
`identifier`, `title`, `phase`, `situation`) and `sort` (default `identifier`, `asc`), and creates a
view; with an `id` it replaces that view's name, filters, columns and sort and keeps its
`created_at`. It answers `200` `{"view": view}`. `DELETE` answers `200` `{"deleted": id}`.

An unknown column, sort column or filter, an unknown situation, a priority outside 0 to 4, a `since`
that is not ISO 8601, an empty value list, an empty `columns`, a direction other than `asc` or
`desc`, or a missing name is `400` `invalid_view` with the reason; an unknown name's reason lists the
catalog's names (`Unknown column(s): colour. The columns are: identifier, title, …`). An `id` no
view has is `404` `view_not_found`. Both need the control token, and neither writes a ticket event.

## `GET /api/v1/tickets`

    GET /api/v1/tickets?view=<id>
    GET /api/v1/tickets?epic=TP-1400&situation=waiting_on_you,waiting_for_slot&columns=identifier,situation&sort=priority&direction=desc

The tickets a saved view selects, or the same grammar inline: each filter by its name with
comma-separated values, `columns` comma-separated, `sort` a column and `direction`. `view` and inline
parameters don't mix.

```json
{
  "view": { "id": "view-3f9a1c2b7d4e", "name": "Epic 6, waiting", "...": "..." },
  "filters": [{ "column": "epic", "value": ["TP-1400"] }],
  "columns": [{ "name": "identifier", "type": "identifier", "description": "The ticket's identifier." }],
  "sort": { "column": "priority", "direction": "asc" },
  "count": 2,
  "tickets": [
    { "issue_id": "4b1c…", "identifier": "TP-1402", "situation": "waiting_on_you", "priority": 1 },
    { "issue_id": "9e2d…", "identifier": "TP-1403", "situation": "waiting_for_slot", "priority": 2 }
  ]
}
```

A ticket is a record with an identifier that no webhook removed and that Linear still has. Each row
is its `issue_id`, its `linear_behind` (as the ticket read's, above) and the columns asked for, times in ISO 8601. The sort puts the tickets without a
value last, either way, and breaks ties by identifier (`TP-9` before `TP-10`). The situations are
computed from the ledger and what the orchestrator holds now, only when the view shows, filters or
sorts by one; when the orchestrator's snapshot can't be read they come from the records alone and the
answer carries an `error` (`snapshot_timeout` or `snapshot_unavailable`). An unknown view is `404`
`view_not_found`; a malformed query, or `view` with inline parameters, is `400` `invalid_query`. It
reads Symphony's store only, makes no Linear request and needs no token.

# Update ready

    POST /api/v1/control/update_ready  {"version": "0.0.1.1056"}

The menu bar app sends it in Automatically when released once the release is downloaded and
verified. Dispatch goes on: Symphony pauses on the update's `build` reason itself at the first moment
no agent run is active, checked when a run ends before its slot is refilled, and the app stops
Symphony and swaps once it sees that pause with no active run. After 15 minutes ready with runs
always active, Symphony holds dispatch so a gap forms, once no active run began less than 3 minutes
earlier, and lifts the hold after 10 minutes if runs are still active, to try again later (SPEC.md,
Section 4.1.11). A newer version replaces the one ready and keeps the time waited. It answers 200
with the update as `GET /api/v1/state`'s `update_window` gives it:

```json
{ "version": "0.0.1.1056", "phase": "waiting", "ready_at": "2026-11-21T14:17:02Z", "holding_since": null }
```

A missing version, or one that isn't a release's (`0.0.1.42`), is `422` `invalid_update`. Resume
with `{"kind": "build", "version": "<version>"}` calls the update off.

Conductor turns are not held by an update's pause: they keep starting and answering while the
update waits, holds or pauses (SPEC.md, Section 4.1.11).

# Handover

    POST /api/v1/control/handover

The menu bar app asks it once dispatch is paused and no agent run is active, before it stops
Symphony for an update or a restart. With no Conductor turn running it answers `200`
`{"handover": true, "conductor_runs": 0}`, and from then on no Conductor turn starts until Symphony is
up again (one due waits and runs after the restart). While turns run it answers `409`
`conductor_running` with `{"handover": false, "conductor_runs": 1}`, and the app asks again at its
next poll. Two minutes after the first ask that finds one, no new turn starts, so a gap forms.
Resume opens the gate again.

# Resume and Try Now

    POST /api/v1/control/resume
    POST /api/v1/control/resume  {"kind": "build", "version": "0.0.1.956"}
    POST /api/v1/control/resume  {"condition": "usage_limit:anthropic:all"}

Without a body, Resume clears the Director's pause and an update's, and answers 200 with Symphony's
pause as `GET /api/v1/state`'s `pause` reads it. A usage limit's reason (`kind: environment`) stays
with its hold: when every reason Symphony's pause holds is one Resume can't clear, it lifts nothing
and answers `409` `nothing_to_resume`, its `message` naming what Symphony waits on and its
`reasons` listing them, each with its `waits_on.condition`.

```json
{
  "error": {
    "code": "nothing_to_resume",
    "message": "Nothing to resume: no pause of yours or an update's holds Symphony. It waits on Claude's 5-hour limit until 20:02 UTC-3. Try Now checks a usage limit before its reset.",
    "reasons": [
      { "kind": "environment", "text": "Claude's 5-hour limit until 20:02 UTC-3", "since": "2026-11-11T20:03:00Z", "waits_on": { "condition": "usage_limit:anthropic:all" } }
    ]
  }
}
```

With `kind`, Resume lifts that one reason and keeps every other: whoever set a reason lifts that
reason. `{"kind": "build", "version": "<version>"}` lifts the update's pause for that version, which
the menu bar app sends once its update installed, was rolled back or failed to launch;
`{"kind": "person"}` lifts the Director's. A pause someone else set (the Director's reason added
while the update waited) stays, and dispatch stays paused while it does. A reason the pause doesn't
hold changes nothing; either way the answer is 200 with the pause as it now stands. A `build`
without `version`, or another kind, is `422` `invalid_resume`.

With `condition`, the usage limit's reason's `waits_on.condition`, Resume is **Try Now**: the person
says the limit is back, and Symphony checks it the way it does at the hold's `resume_at`. The paused
hold moves to its canary phase at once and one held run goes out alone. When the provider allows
it, the hold clears and every held run dispatches; when the provider refuses it, the hold pauses
again on the provider's latest reset, and its reason reads `Claude's 5-hour limit is still on,
until 23:02 UTC-3`. With no run held, the hold clears and the next run is the check. A person's word
is a trigger, never a bypass: no run goes past a limit the provider still enforces.

The answer is Symphony's pause with `usage_limit`, the hold as `GET /api/v1/state`'s `usage_limits`
lists it (`phase: "canary"` while it checks), or null once it cleared. A hold already checking
answers the same, and starts nothing more. No hold on `condition` is `404` `usage_limit_not_found`.

On a reserve hold (`phase: "headroom"`: the provider at its reserve, never a refusal) Resume lifts
the hold: nothing is tried, the hold clears at once, the runs it held dispatch, and the answer
carries `lifted_by: "person"` with `usage_limit` null. The hold is not placed again on that window
until the window resets, the provider's reserve setting changes, or the provider refuses a run.

The reason's time is local to Symphony's host and names its zone (`UTC-3`), so it reads in one clock
beside the hold's UTC `resume_at` and `resets_at`.

# The Conductor's facts

`GET /api/v1/tickets/:issue_identifier/facts?junction=<name>` answers the facts the Conductor reads at
a junction of a ticket's life (`SymphonyElixir.Conductor`, `conductor` in `docs/configuration.md`): one
deterministic JSON document built only from what Symphony already holds on the ticket, its record and
its events, plus the workspace's git diff stat when the workspace exists. Like the other reads of
`/api/v1`, it needs no token. The identifier resolves through the ticket's record, by identifier in any
case or by id: a ticket with none is `404` `ticket_not_found`. `junction` is optional; one that is not
`grooming`, `after_coding`, `after_qa_fail`, `after_qa_blocked`, `after_rework`, `after_run_failed`, `before_merge`, `message`, `sub_ticket_ended`, `final_check`, `child_message`, `during_run` or `before_park` is `400` `invalid_query`.

At `grooming` the document is another one, since no run has worked on the ticket yet: `schema`, `junction` and `focus` as below, `ticket` (`identifier`, `title`, `url`, `repo`, `labels`), `asks` (the asks that stand, oldest first: `event_id`, `source`, `from`, `text`; one of the parent's asks that a later one of the parent's replaced is left out), `files` (what a person attached to the ticket and to the ones it is a part of: `name`, `about`, `from`, `file_count`, `bytes` and the first 30 `paths`; the tree's and the conversation's documents hold it too), the person's `decisions`, `notes` and `answers`, `parent` (null, or the parent ticket's `identifier`, `title`, current `plan` (`event_id`, `version`, `shape`, `layers`, `summary`, `text`, `sub_tickets`) and tagged `notes`), `siblings` (the parent's other sub-tickets that hold a tagged note: `identifier`, `title`, `phase`, `notes`), `layers` (each layer a plan may name: `name`, `means`; a plan may name none, and Symphony drops a name outside the list), `conductor`, `earlier_tries` (each earlier Grooming try on the ticket that wrote no plan, oldest first: `event_id`, `try`, `at` and the `reason` Symphony gave, such as why it refused the answer; empty on a first try) and `budget`. The Grooming turn itself also reads `code`: whether the repository is checked out in its working directory. It also reads `repositories` and `live` (every repository Symphony manages, and what runs now), which this read leaves out. The document also holds `messages` (each message the person sent on the ticket: `event_id`, `at`, `text`); in a sub-ticket's `parent`, `segments` (the parts of the parent's traced path this sub-ticket owns, with their neighbours, each with its `files` when its evidence rests on the repository's files alone); and, once a draft of the plan exists, `last_draft` (the plan as that draft holds it, with its `parts` and `limits`, and in a split the `plan` of each new sub-ticket), `last_trace` (its `segments` and `gaps`), `open_gaps` (the major gaps still open, with those of a trace whose marks on the earlier ones were never given), `leave_sub_ticket_plans_out` (true once a limit cut a draft: the next split is written without its sub-tickets' plans, and `last_draft` leaves them out) and `publish_refused` (why Symphony could not publish the draft). On the fix ticket of a workflow that failed on `main`, it holds `main_runs`: what the workflow did there since, oldest first (`at`, `text`). The document also holds `sub_tickets`: the sub-tickets the ticket already has (`identifier`, `title`, `state`), for a split to adopt.

At `sub_ticket_ended` and `final_check`, on a groomed ticket, the document is the tree's: `schema`, `junction` and `focus` as below, `ticket` (`identifier`, `title`, `url`, `repo`, `phase` and `pull_request`: `merged`, `unmerged` or `none`), `asks`, `plan` (as a parent's at `grooming`), `checks` (each `id`, `kind`, `statement`, `type` and `state`: `open`, `proved` or `waived`), `sub_tickets` (each `identifier` and `state`, and for one Symphony tracks its `title`, `phase`, `pull_request`, `plan` (its plan's summary), `checks`, tagged `notes` and `asks`), `rounds` (`made`, `limit`, `left`), the person's `decisions`, `notes` and `answers`, `conductor` and `budget`.

| Key | What it holds |
| --- | --- |
| `schema` | `symphony.conductor.facts/1`. |
| `junction`, `focus` | The junction the document is shaped for (null for none) and what the turn there is for. |
| `ticket` | `identifier`, `title`, `url`; the description's `problem`, `acceptance` and `walkthrough` sections; `proved_steps`, the walkthrough steps recorded as proved by a test (`step`, `test`, `event_id`; the newest proof of each, which QA's pre-check runs instead of QA walking the step); the newest `brief`; the person's `decisions`, `notes` and `answers` to questions. |
| `main_runs` | On a ticket Symphony filed for a workflow that failed on `main`, at every junction: what that workflow did there since (`event_id`, `at`, `text`), oldest first. |
| `standing` | `phase`, `attempt` (the implementation and rework runs started), `pull_request` (`number`, `url`, `state`, and once the PR watcher read its head, `ci`: `pending`, `green`, `none`, `red` or `required_missing`, with the `failing_check` of a red one) and its `head`. |
| `last_run` | The newest run that ended other than the Conductor's own: `kind`, `model`, `exit`, `duration_ms`, `tokens`, its `steps` and their results (each step's `outcome` is its one word: a QA check reads what it judged), `files_changed` (`path`, `added`, `removed`; left out when the workspace does not exist) and `resolved_findings`. |
| `findings` | Every finding: `state` (`open`, `resolved`, `reopened`, `confirmed`), `class`, `class_count` (how many times that class was recorded on the ticket), `severity`, `step`, `description`, `evidence`, its `resolution` and the event that reopened it. |
| `verdicts` | The newest verdicts: `kind`, `outcome`, `head`, `reason` (a QA verdict's from its details). |
| `failed_runs` | At `after_run_failed` only: the runs that failed in a row up to the last one (the newest 5), oldest first: `event_id`, `run_id`, `kind`, `ended_at`, `exit`, `duration_ms`, the `error` its host or runner gave, `work` (what the run left in the ticket's workspace, as its runner reported it: `start_head`, `head`, `pushed_head`, `unpushed_commits`, `clean`, `took_base`; left out when it reported none), and `failed_setup_step` (`event_id`, `step`, `error`, `host_id`) when it failed before its agent started. |
| `qa_passes` | At `after_qa_blocked` only: every QA verdict (the newest 10), oldest first: `event_id`, `run_id`, `outcome`, `head`, `reason`, `on_ci` (a block on CI), and `blocked_steps`, the steps of its pass that ended blocked (a stepped pass's `step_id`, `title` and `result`: `status`, `expected`, `actual`; the verdict's own `step` and `details`), at most 4. |
| `conductor` | The Conductor's earlier updates, instructions and steers on the ticket (the newest 10): `type` (`update`, `instructions`, `steer`), `junction`, `at`, `text`, and an instruction's `route` (`rerun`, `rework`, `ticket`) or a steer's `when` and `trigger`. |
| `budget` | `ticket_tokens` (the ticket's total: every run's, the Conductor's among them; nothing limits it), `last_run_tokens` (the last run's own, null when unknown) and `tokens_limit_per_run` (`execution.limits.tokens_per_issue`, which stops a run whose own tokens reach it; null without one), `qa_passes` and `rework_runs`. |
| `filings` | The Conductor's `ticket` route on this ticket: `relations` (the relations it takes here: `before` and `after` on a groomed ticket, `blocks` and `follow_up` on any other), `open`, `closed` (why not, or null), `filed` (each ticket it filed or linked: `identifier`, `relation`, `repo`, `title`, `existing`, `event_id`), `left` (filings that remain) and `repos` (the repo keys a ticket may be filed in). |

A watch turn (`during_run`) reads the same document plus `live`: the run's `run_id`, `kind`, `model`,
`harness`, its `steps` and their outcomes, `failed_step` (the newest step that ended `failed`: `step_id`,
`title`, `reason` and `output`, the start and the end, 3,000 characters in all, of its report
(`reason_detail`), else of its `step_output` artifact; null `output` for an agent step, which keeps none), `current_step`, `newest_lines`,
`elapsed_minutes` and `tokens`.

A recorded `conductor.update` carries the blocks the Conductor picked, resolved from the ticket's
records, as `blocks` (absent when none), in this order, each a map with a `type`:

| `type` | Shape |
| --- | --- |
| `steps` | `run_id`, `run_kind`, `steps`: `step_id`, `title`, `outcome` (`passed`, `failed`, `blocked`, `skipped`: the step's one word, so a QA check that judged `fail` or `blocked` reads `failed` or `blocked`), `duration_ms`, `returns_to` (the newest 8). |
| `evidence` | `items`: `event_id`, `artifact_id` (the screenshot artifact of the event, as its timeline entry loads it), `caption` (1 to 4). |
| `budget` | `tokens_used` (the ticket's total; an update recorded before 2026-12-23 may carry a `tokens_cap`), `parts`: `kind`, `runs`, `tokens` by run kind, largest first (5). |
| `path` | `stops`: `phase`, `state` (`done`, `failed`, `current`, `upcoming`), `times`, `run_number`; `loops` (entries of Rework); `elapsed_ms`. |
| `attempts` | `run_id`, `step_id`, `title`, `tries`: `at`, `outcome`, `duration_ms`, `line` (the newest 5); `same_line`. |
| `compare` | `expected`, `actual`: `{text}` or `{event_id, artifact_id}`. |
| `findings` | `items`: `id`, `title`, `state` (`open`, `resolved`), `severity` (8, open first); `open`, `resolved`. |
| `epic` | `identifier`, `title`, `rows`: `identifier`, `title`, `state`, `current`. |
| `question` | `decision_id`, `title`, `question`, `options`: `label`, `recommended`. |

Each fact read from an event carries its `event_id`, so a claim built on it can be traced; the
Conductor's update keeps only the ids the facts carry as its `refs`. Long texts end in ` [cut by
Symphony]`, lists keep their newest entries and no transcript is read, so a normal ticket's document
stays well under 20,000 tokens.

# A provider's reserve

    POST /api/v1/control/providers/anthropic/reserve  {"percent": 95}
    POST /api/v1/control/providers/anthropic/reserve  {"percent": null}

Sets where new runs on a provider stop (`execution.providers.<provider>.reserve`) in Symphony's own
`symphony.yml`, by editing that one line: `percent` is a whole percent from 1 to 100 (95 is written
as `0.95`), null removes the reserve. The Director's "Stop new runs at" sends it when the app names no
`symphony.yml` of its own. The orchestrator decides the provider's holds again in the same call, so a
state read after the answer shows the new reserve. It answers `200`
`{"action": "set_reserve", "provider": "anthropic", "reserve": 0.95, "percent": 95}`; a provider whose
usage Symphony doesn't read, a missing `percent` or one out of range is `422` `invalid_request`, and a
file Symphony can't change is `502` `config_error`. Either refusal leaves the file as it is.

# The Linear audit

    POST /api/v1/control/audit/linear  {"operation": "SymphonyBarProjects", "access": "read", "outcome": "ok", "duration_ms": 120, "status": 200}

The macOS app sends Linear a few requests itself, with the key, while its Add Repo sheet lists the
workspace's projects, a project's teams and its labels. After each one it reports it here, so
Symphony's audit log holds every Linear request (`SymphonyElixir.Linear.Audit`). `operation` is the
GraphQL operation name, `access` `read` or `write`, `outcome` `ok`, `error` or `rate_limited`,
`duration_ms` a whole number of milliseconds, and `status` the HTTP status (absent when Linear wasn't
reached). Nothing else of the request is read: no key, variables or answer. It writes one
`linear_request` record under the caller `mac_app` and answers `202` `{"status": "recorded"}`; a
report missing a field or with one out of range is `400` `invalid_report`.

`GET /api/v1/audit?type=linear_request` reads the records back, with the `caller`, `operation`,
`access`, `issue`, `since` and `until` filters, and `GET /api/v1/audit/linear/summary` counts them by
ticket, by caller and by operation, reads apart from writes and touches of a filed ticket apart from
ingest (SPEC §13.8). A record names the ticket its request concerns, resolved against Symphony's
record by id or identifier; a request about several tickets (Symphony's read by ids) is one record
naming them all in `issue_ids`, with the filed ones in `filed_issue_ids`. The `issue` filter finds
it under each of them, and the summary counts it once in `requests`, `by_caller` and
`by_operation` (filed when one of its tickets is) and once under each ticket in `by_ticket`, filed
or ingest as that ticket was.

## `GET /api/v1/usage/readings`

    GET /api/v1/usage/readings?provider=&window=&since=&until=

```json
{
  "readings": [
    {
      "received_at": "2026-12-02T09:30:01.590689Z",
      "provider": "anthropic",
      "window": "seven_day",
      "utilization": 0.4312,
      "resets_at": "2026-12-05T10:00:00Z",
      "status": "allowed",
      "run": { "id": "run-1", "ticket_id": "issue-1", "ticket": "TP-1685", "kind": "work", "model": "claude-opus-5-5", "effort": "high" }
    }
  ]
}
```

Every usage reading Symphony received, oldest first by when it received it: each window a Claude run
reported in a `rate_limit_event` (allowed or a limit hit), with the run, ticket, run kind, model and
effort that reported it, and each window of a direct read of a provider's usage (Anthropic,
OpenCode Go), whose `run` is `null`. `utilization` is the number exactly as it arrived. A reading
equal to the one before it is listed too: its time bounds the interval. Symphony keeps 90 days. Of
the direct reads before 2026-12-26, only the ones where the `utilization` or `status` changed are kept.

Every parameter is optional: `provider` and `window` keep that provider's or window's readings, and
`since` and `until` are inclusive ISO 8601 bounds on `received_at`. A `since` or `until` that is not
ISO 8601 is `400` `invalid_query`. Like the other reads of `/api/v1`, it needs no token.

# Hosts

`GET /api/v1/infrastructure/hosts` answers each machine and VM, and `GET /api/v1/infrastructure/runs` what runs on them. The
rest of both, and every other infrastructure route, is in `lib/symphony_elixir/infrastructure/README.md`.

`system` is on each host, and on each running run or job for the VM it is in: `macos`, `windows` or `linux`, null while
nothing says it. A job in a Mac's job VM, and a ticket's run in a VM of its own on a Mac, are `macos`.

`GET /api/v1/infrastructure/hosts/:id/usage?vm=&hours=` answers what a host used in the last `hours` (1 to 720, 24 when absent), or `vm`, a VM its
Mac made. Its `points` are a line each of `point_minutes` (1 up to 3 hours, 10 up to 24), and each says what every run and GitHub
job at work in it used, beside `work`, the sum:

```json
{
  "at": "2026-12-26T12:16:00Z",
  "minutes": 1,
  "cpu_cores": {"average": 7.75, "highest": 7.96},
  "memory_mb": {"average": 5813.63, "highest": 6899},
  "work": {"cpu_cores": {"average": 7.5, "highest": 7.82}, "memory_mb": {"average": 5172.08, "highest": 6350}},
  "work_ids": ["01MAQA1E60728N4PVK0SDNG4JH-1798286654136119-114506", "rnr_01MAS3RATEVH72C9TJPJJHPXM2"],
  "work_items": [
    {"id": "01MAQA1E60728N4PVK0SDNG4JH-1798286654136119-114506", "kind": "run", "readings": 12,
     "cpu_cores": {"average": 2.1, "highest": 3.4}, "memory_mb": {"average": 1790.5, "highest": 2210},
     "repo_key": "web", "issue_identifier": "SY-1", "run_kind": "implementation"},
    {"id": "rnr_01MAS3RATEVH72C9TJPJJHPXM2", "kind": "github_job", "readings": 12,
     "cpu_cores": {"average": 5.4, "highest": 6.1}, "memory_mb": {"average": 3381.58, "highest": 4140}}
  ],
  "most_at_once": {"runs": 1, "github_jobs": 1}
}
```

| Field | What it is |
| --- | --- |
| `work_items[].id` | as in `work_ids`: the run's, or the GitHub runner's that has the job |
| `work_items[].kind` | `run`, its own services with it, or `github_job` |
| `work_items[].readings` | how many readings it was in, 12 a minute: its average is of those alone, and so is not a share of the point's |
| `repo_key`, `issue_identifier`, `run_kind` | a run's ticket and kind (`implementation`, `qa`, `ci_fix`...), while Symphony knew them when a minute of it came |
| `most_at_once` | the most runs and GitHub jobs that went at once in one reading |

The highest CPU is of 5 seconds, the memory is less the file cache. The items add up to `work` but for a site's use and a
sandbox's kept with no run going. A point has no `work_items` when its agent told none apart: one from before them, a job VM with
two GitHub jobs at work, a macOS host VM. An empty list is nothing at work.

`work_summary` sums the asked hours up, from the `minutes` whose items were told apart:

```json
{
  "minutes": 1420,
  "runs": {
    "count": 31,
    "peak_memory_mb": {"median": 1890, "percentile_95": 3020, "highest": 3410},
    "average_cpu_cores": {"median": 1.12, "percentile_95": 2.9, "highest": 3.35}
  },
  "github_jobs": {
    "count": 84,
    "peak_memory_mb": {"median": 2240, "percentile_95": 4100, "highest": 4380},
    "average_cpu_cores": {"median": 2.61, "percentile_95": 5.7, "highest": 6.4}
  },
  "at_once": [
    {"runs": 0, "github_jobs": 0, "minutes": 610, "cpu_cores": {"average": 0.21, "highest": 2.4}, "memory_mb": {"average": 905.2, "highest": 1480}},
    {"runs": 1, "github_jobs": 2, "minutes": 95, "cpu_cores": {"average": 6.8, "highest": 8}, "memory_mb": {"average": 5120.4, "highest": 6899}}
  ]
}
```

A spread is of the items' own figures in those hours, by the nearest rank, so of fewer than 20 the 95th percentile is the highest;
null for a kind with none. `at_once` is what the whole VM used, by the most that went at once in each minute.

`PUT /api/v1/control/infrastructure/hosts/:id/name` gives a machine or a VM the name people read:

```json
{"name": "Studio VM", "by": "tonypine"}
```

It answers `{"host": …}`. `by` is who asked, "the Director" when absent. A VM's name on its machine (`vm_name`) stays as it is.
A name is trimmed. A refusal is `422` `host_name_refused`, its `message` one of:

| Message | When |
| --- | --- |
| `Enter a name.` | It is empty |
| `A name has 40 characters at most.` | It is longer |
| `A name is one line of text.` | It has a line break or another control character |
| `Another host is called <name>.` | Another host has it, in capitals or not |

An id no host has is `422` `unknown_host`. A change records `person.action` (`rename_host`) and
`infrastructure.host_renamed` (`host_id`, `name`, `previous_name`, `by`); the name a host has already records nothing.

# A Mac's VMs, and deleting a VM

`GET /api/v1/infrastructure/hosts` lists the machines and their host VMs. A Mac's machine row (`kind` `machine`) also says:

| Field | What it is |
| --- | --- |
| `ticket_vm` | what its next ticket VMs are made with (`cpu`, `memory_mb`), set or worked out from what the Mac has; null on another machine, before the Mac said what it has, and while its agent is from before it |
| `job_vm` | what its next CI jobs VM is made with (`cpu`, `memory_mb`, `slots`) |
| `macos_vms` | the ticket and job VMs that are there: `name`, `kind` (`ticket`, `job`), `key`, `state` (`making`, `starting`, `on`, `off`, `deleting`), `since`, `made_at`, `cpu`, `memory_mb`, `disk_gb`, `failed`, `repository`, `ticket` (`issue_id`, `identifier`, `title`), `deleting` (`by`, `at`), `delete`; null while the agent is from before it |
| `macos_image` | the image they come from: `reference`, `macos_version`, `xcode_version`, `disk_gb`, `copy` (`state` `ready`, `making`, `failed` or `missing`, and `failed`) |
| `first_vm_deleted_at` | when the machine's first host VM was deleted, on any machine; null for never |

A `delete`, on a host VM's row and on each of `macos_vms`, is what a person confirms: `title`, `message`, `digest` and `refused`,
the sentence that says why it can't be deleted now, or null.

Each of these is a control call: it needs the control token and takes `by`, the person's name, except `ticket_vm`.

| Route | Body | What it does |
| --- | --- | --- |
| `PUT /api/v1/control/infrastructure/hosts/:id/ticket_vm` | any of `cpu`, `memory_mb` | changes what the next ticket VMs are made with; `422` `makes_no_ticket_vms`, `no_machine_facts`, `agent_updating`, `invalid_settings` |
| `DELETE /api/v1/control/infrastructure/hosts/:id/macos_vms/:name` | `confirmed` (the `digest`) | deletes a ticket's VM or a job VM; the next run or job makes its own; `422` `delete_refused`, `unknown_vm` |
| `DELETE /api/v1/control/infrastructure/hosts/:id` | `confirmed` (the `digest`) | deletes a host VM for good, on any machine; its row stays, `recovery.step` `delete`, until the machine says it is gone; `422` `delete_refused`, `no_machine` |

A `confirmed` that is not the `digest` of now is `409` `delete_changed`, whose message says what it does now. While a VM is being
deleted any other action on it is `422` `vm_being_deleted`.
