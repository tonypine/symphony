# Ticket state machine (v0)

- **Status:** approved (2026-10-10); implemented on main by the TP-808 epic (2026-10-13).
- **How this is used:** the design of record for the state-machine redesign: the contract the implementation follows and the reference for future changes to ticket flow. Behavior changes edit this document first.
- **Scope:** the ticket lifecycle: states, holds, owners, entry signals, exits, guards, exceptions. Not in scope: run-loop internals (turns, sessions, retries), prompts, token accounting.
- **State ownership:** Symphony's store is the canonical state — phases, holds, verdicts, CI state. Linear is a projected window. The long-term direction is to own the ticketing flow end-to-end, with Linear as an optional view.

## Principles

1. **Explicit signals, never silence.** Every transition is triggered by a named signal. A run that ends without its signal never advances the ticket; the machinery retries or escalates it. (Inverts today's catch-handler: quiet no longer means done.)
2. **Deterministic first.** The machine moves what it can: claims, merges, branch updates, blocker watches, CI state, verdict forwarding. Agents run only where judgment is needed; people only for decisions.
3. **One writer.** Agents and people *request* transitions; Symphony validates the guards and performs them. One authority defines what is legal.
4. **Verdicts bind to a head.** A review or QA verdict attaches to a specific commit. Mechanical repair (CI Fix) carries it forward; substantive change (Rework) invalidates it and re-enters review.
5. **People decide, never check.** Person-facing requests are structured decisions (one question, 2–4 options, one recommended, custom answer allowed), never runbooks, plans-as-walls-of-text, or manual tests.
6. **No silent freezes.** Every waiting ticket is visible (a phase state or a hold label), has an owner, and has a clearing condition.
7. **One focus per state.** Each phase state is one actor doing one kind of work — implementation, review, verification, mechanical repair — or a determinate wait owned by the machine. A state that would mix unrelated work or actors gets split, never widened.
8. **Self-heal first.** When a flow is blocked by broken tooling or environment, the first resolution is always to repair it: bounded retries for transient failures, then a fix ticket at least as urgent as High; the affected ticket is paused on the fix ticket (the `Blocked` label) and resumes automatically when the fix lands. Fixes target the root cause. People decide; the machine repairs its own instruments. Applies to every flow — QA, review, CI Fix, merging.
9. **Holds overlay, never relocate.** Blocked and Needs Decision are attributes (labels), not states: the ticket stays in its phase, gains the label plus a recorded reason or decision payload, and the machine pauses dispatch while the hold is set. A hold clears when its condition clears and the ticket continues in place — always from where it stopped. Runs happen in states; holds pause them.
10. **Symphony owns the state; Linear is a window.** Every phase, hold and attribute persists at the Symphony layer. Linear is a projection written from that store; its state and labels are read back only as requests (e.g., a human drag), validated like any other signal. Guards and the dispatcher consult the Symphony store, never the board. History is Symphony's too: each ticket's event ledger (`SymphonyElixir.TicketEvents`) is the record of what happened to it, and Linear is a projection of that record. Its signals, verdicts and dispatched runs are events only; the store's record of the ticket reads them as views over its events (`TicketState.signals/1`, `verdicts/1`, `dispatches/1`) and keeps no field for them. A Needs Decision hold is the projection of an open decision request (a Question's `question.asked` that no `question.answered` or `question.withdrawn` names yet, or names only before a `question.reopened`, or an older `decision.requested` that no `decision.recorded` or `decision.withdrawn` names), never an event of its own. Long-term direction: own the ticketing flow end-to-end — Linear becomes an optional view.

## At a glance

```
ticket path: Backlog → Todo → In Progress → Code Review → QA → Merging → Done
epic path:   Backlog → Todo → In Progress → Plan Review → Waiting on sub-tickets → Epic Review → Done

phases:      Rework · CI Fix
overlays:    Blocked · Needs Decision   (labels — tickets stay in their phase)
```

CI state is **not** a state: it is an attribute (`running` / `green` / `red`) tracked per PR head.

## Pipeline states

| State | Owner | Waits on | Enters from | Exits to |
|---|---|---|---|---|
| **Backlog** | Person | A priority decision; parked work, never picked | Person only (deprioritization; an agent may move it only when explicitly asked by a person) | Triage → Todo |
| **Todo** | Machine | A free slot; the ready queue | Triage from Backlog; sub-tickets promoted by plan approval | Deterministic claim (pre-first-turn) → In Progress; open blockers → paused on them (Blocked) |
| **In Progress** | Agent | First implementation (net-new work on this ticket), and PR review comments addressed on the same PR | Claim from Todo; Restart (fresh re-implementation); PR review comments (the poller's rework, same PR and branch) | Handoff → Code Review; blocked report → paused (Blocked); decision request → Needs Decision hold |
| **Code Review** | Agent (reviewer) | Implementation judgment on the PR: correctness, scope, criteria, intent | Handoff; Rework done (re-review); CI Fix return | Approve → QA (or → Merging when QA is skipped by policy); rework → Rework; escalate → Needs Decision hold; approve on a red head, or a conflict → CI Fix |
| **QA** | Agent (QA) | User-journey validation: the change exercised end to end from the user's point of view | Code Review approve | Pass → Merging; fail → Rework; blocked (tooling/env) → bounded retries, then fix ticket + pause on it (Blocked); CI red or conflict → CI Fix |
| **Merging** | Machine | The merge to land; deterministic, no agent on the happy path | QA pass, or review approve when QA is skipped (with manual review on, confirmed first via a Needs Decision hold) | Merged → Done; a merged parent whose started sub-tickets are still open waits in **Waiting on sub-tickets** until they finish; CI red or conflict → CI Fix |
| **Done** | — | Terminal: merged. Epic parents: after the epic review | Merge settled; epic review pass; a no-op close decided via a Needs Decision hold | — |

## Phase states

Rework and CI Fix run agent work.

| State | Owner | Waits on | Enters from | Exits to |
|---|---|---|---|---|
| **Rework** | Agent | Returned-for-changes work; continues the existing PR. Not from scratch | Code Review rework; QA fail; CI Fix (substantive); a conflict back after its fix runs with no PR competing; a PR closed without merging (D5); a return from a Needs Decision hold | Changes done → Code Review (re-review of the new head); for epic parents → Plan Review (revised plan); conflict, or CI red unless a changes verdict stands on the head → CI Fix |
| **CI Fix** | Agent (mechanical lane) | Red checks or a merge conflict; minimal repair only | Any phase whose head goes red or whose PR conflicts with its base (Code Review, QA, Merging, Rework) | Fixed → origin state (returns where it came from; approvals carried forward, unless a plan version was written after the code: then Rework, TP-1589); substantive → Rework; cannot fix → Rework or Needs Decision hold (needs access or a secret); a conflict back after its fix runs → paused on the competing PRs (Blocked), or Rework with none; still red at the backstop → paused on a fix ticket for CI (Blocked) |

## Epic path

Epic parents (breakdown) have a distinct path: **Backlog → Todo → In Progress → Plan Review → Waiting on sub-tickets → Epic Review → Done**. They skip Code Review and QA — their checks are the plan review (a person) and the epic review (automatic).

| State | Owner | Waits on | Enters from | Exits to |
|---|---|---|---|---|
| **Plan Review** | Person | The plan: designs, screens, user stories, proposed sub-tickets | Breakdown done (In Progress) | Approve → sub-tickets promoted to Todo, parent → Waiting on sub-tickets; changes → Rework (re-plan) → Plan Review |
| **Waiting on sub-tickets** | Machine | The children to finish | Plan approved | All children terminal → Epic Review |
| **Epic Review** | Machine + agent | Epic integrity: the checks of the epic's plan in Symphony's record, its artifacts, comments and PRs verified against what shipped | Children terminal | Pass → Done; gaps → follow-ups filed in Todo (same epic), parent → Waiting on sub-tickets; blocked → self-heal |

An epic's definition of done is the checks of its plan in Symphony's record, as for any ticket, never
rows of its Linear description, which Symphony does not read once the ticket is filed. The epic
review resolves each check by its id, records the proof of every check it found met on the epic
(`check.proved`, by QA, on the commit reviewed), and is blocked when it answers pass without
resolving most of them. A change to what an epic must deliver arrives as a message and changes its
plan and checks.

## Holds

Holds pause a ticket in its current phase. They are attributes persisted at the Symphony layer and surfaced as machine-owned labels — the label is the projection; the store is the truth. The machine performs every set and clear, and dispatch gates on the store, never the board. A hold never moves a ticket.

| Hold | Label | Recorded with it | Set when | Clears when |
|---|---|---|---|---|
| **Blocked** | `Blocked` | The reason and what it waits on (a dependency key, an access need, the fix ticket, the competing PRs, a dispatch loop, or an epic review's CI wait past its hour) | A dependency opens on a Todo ticket; an agent reports a block from In Progress or Rework; self-heal files a fix ticket (including one for a check that keeps failing); a conflicting PR waits on the PRs that share its files; the dispatch-loop guard sees one run kind dispatched past its limit without progress; an epic review waited an hour for CI on one commit | The dependency or fix ticket goes terminal, the competing PRs land or leave the race, or access is granted — automatically; the ticket continues in place. A dispatch loop waits on a person's Unblock or Restart, a CI wait past its hour on Unblock |
| **Needs Decision** | `Needs Decision` | One question, 2–4 options, one recommended (custom answer allowed) | The machine needs a person's decision or confirmation: escalations, product calls, access, a merge gate with manual review on, a repair with no clear next step | The decision is recorded; the phase continues, or the decision directs a move (e.g., → Rework) |

## Human-only actions

| Action | Effect |
|---|---|
| **Triage** | Backlog → Todo (the routine human move). |
| **Approve Plan** | Resolve Plan Review: approve promotes sub-tickets and moves the parent to Waiting on sub-tickets; changes → Rework (re-plan). |
| **Deprioritize** | Any active phase → Backlog. Never automatic. |
| **Unblock** | Clear an access, dispatch-loop or CI-wait hold; the ticket continues. |
| **Decide** | Resolve a Needs Decision hold: it clears and the phase continues, or the decision directs a move. |
| **Restart** | Full reset: close the PR, fresh branch from main, supersede the workpad → In Progress. The old "Rework" meaning, kept rare and deliberate. |

## Attributes (not states)

- **CI state** — `running` / `green` / `red` per PR head. Owned by the machinery, derived from GitHub (webhooks primary, slow poll as reconciliation; a delivery writes the coarse state it carries — a moved head, a failed check, a closed PR — at once, while only the poll's rollup read calls a head green). Gates the QA agent, which runs only on a green head, and the merge; a Code Review agent runs whatever CI says, and red routes to CI Fix once a review has approved. Interim visualization: machine-owned `CI green` / `CI red` / `CI running` labels on the ticket.
- **Manual review** — per repo, `on` / `off`; default `off`. Controls decision authority on the ticket path, not verification: the machine verifies the same way either way — same agents, same evidence. The epic path is unaffected: plan review is always a person, epic review always automatic.
  - `off` (default): verdicts move the ticket — Code Review approve → QA; QA pass → Merging. The machine stops for a person only on escalations and holds.
  - `on`: the final step into Merging pauses with a Needs Decision hold carrying the summary — recommendation, Code Review reasons, QA result, PR link. Confirming continues into Merging exactly as when off; a redirect directs a move (e.g., → Rework). Everything else runs unchanged: rework verdicts never wait on a person, and CI Fix and holds behave the same.
- **Verdict binding** — verdicts (Code Review, QA) record against the head SHA. CI Fix preserves; Rework invalidates.
- **Signals** — the transition vocabulary, e.g.: `claim` (Todo → In Progress), `handoff`, `blocked` / `unblocked`, `review verdict`, `QA verdict`, `fix verdict` (mechanical vs substantive), `plan verdict` (approve / changes), `epic verdict` (pass / gaps), `decision requested` / `decision returned`, `merge settled`, `restart`, `deprioritized`. Emitted mechanically where possible (tool hooks for push/PR events, GitHub webhooks for CI); requested by agents where judgment is involved. The audit ledger is the timeline both the machinery and agents read.

## Workspace

A ticket's workspace follows its known state, not the end of a run.

- **Made** by the first run that needs it (the ticket's first, or its first after a Restart): the run creates the folder (or the `auto/<identifier>` worktree) under the repo's workspace root, from the base branch.
- **Kept** while the ticket is in any phase. A run that ends with its ticket still in a phase leaves it, whether it handed off, was stopped by a move or by a person's Stop, was displaced by a Start, timed out, failed, was refused or was cut short by an app update. A move between the phases (Code Review, QA, Rework, CI Fix, Merging, back and forth) leaves it, and so do a person's push in Merging sending the ticket back to Code Review (R11), a drift revert and a Director move. The next run of the ticket reuses it.
- **Rebuilt** only when it is gone: a run that finds no workspace makes one again, starting on the newest known head of the ticket's branch, never guessed from main (`SymphonyElixir.WorkspaceRebuild`). The heads compared are the open PR's head, the branch's head on `origin`, the newest run's recorded unpushed head and the ticket's local branch; the head every other one is an ancestor of wins, and the pushed one wins when they diverge. The base branch is the start only when none of those exists. The choice is recorded as a `workspace.rebuilt` event naming why, the heads compared and the one chosen (SPEC.md §4.1.11).
- **Removed** only for a reason on the allow list of SPEC.md §9.1, each by the machine; every other case keeps it, uncommitted changes included:
  - a terminal state (Done, Canceled): the orchestrator queues the removal when it reads the state, and the startup sweep removes what a terminal ticket left;
  - Restart, a person's move in the Director, which ends a live run first (as Stop does), closes the PR and starts over from main;
  - the age GC of idle workspaces and the startup sweep of orphan folders, only for a workspace whose ticket has ended or no longer exists.

A removal waits for the agent processes of a stopped run to exit, so a workspace is never removed under a live agent. A removal that finds a directory git no longer lists as a worktree deletes it with the branch, so the next run gets a fresh worktree; a run that finds one fails and keeps it.

The startup sweep of orphan folders (a folder no ticket, run or retry claims, whose ticket has ended or no longer exists) follows `orphan_action`, which only logs by default.

## Guards and exceptions

- **Handoff.** In Progress → Code Review happens on the session's explicit handoff signal (with the PR), not when a run merely goes quiet.
- **CI gating.** A green CI gates the merge, not the review: Code Review starts when the PR is open and CI's state applies after its verdict. Approve on a red head → CI Fix → back to Code Review once green, and on to QA with no second review; changes → Rework whatever CI says. Red in QA / Merging → CI Fix → return to origin once green. The PR and CI watcher decides every CI, conflict and PR case by one table, rule by rule: [PR and CI decisions](../pr-ci-decisions.md). Its sources only record facts; one pure decision acts on them, and every wait it leaves names an owner and what ends it.
- **Closed PR.** A PR closed without merging (or its branch deleted) in Code Review, QA, CI Fix or Merging moves the ticket to Rework with the reason, never a question (D5); the rework run opens a new PR from main. In In Progress or Rework the next run does the same.
- **Conflicts wait on their competitors.** A conflict while a PR that shares its files is ahead in the landing order, or one back after its 3 fix runs while open PRs share its files, waits on those PRs as a pause in place (the `Blocked` label), with a Linear blocked-by link from each competitor's ticket (D14); the pause lifts by itself once they land or leave the race. A conflict back after its fix runs with no PR competing goes to Rework (D16). A conflict never asks a person.
- **A reviewer is what Code Review is.** The state has no verdict without a reviewer to make one: a repo with `code_review.enabled` off parks its Code Review tickets with the reason recorded (`code_review_reviewer_disabled`) and never dispatches a run, rather than recording an approval no reviewer made. Turning the reviewer on opens the gate. The gate is designed-only, like the green-head one.
- **Mechanical vs substantive.** CI Fix is constrained to minimal repairs, and every red check is fixed at its cause, never rerun: a flaky test is a defect, fixed whether or not the ticket touched its code. The run ends with a new head, a move to Rework, or a request for a person. If the fixing agent judges the repair needs a substantive change, it says so and the ticket goes to Rework.
- **No re-traversal for repairs.** CI Fix returns to where it came from and approvals survive; only Rework re-enters review.
- **Escalation rules inform the review or ask a person; a review runs once.** The rules are checked before the reviewer starts. Risk rules (size, busy files, dependencies, sensitive areas) tell the reviewer what they found, in plain words, so its one review weighs it; a change's size is three numbers (added, changed and removed lines), so a large deletion reads as a deletion. On an approval, a rule that needs a person (protected files, access, product calls), and a risk rule set to ask (`on_match: ask`), sets a Needs Decision hold with the approval recommended; nothing starts a second review of the same head. An inconclusive review retries boundedly, then sets a Needs Decision hold.
- **QA is journey-driven.** QA verifies the user stories and journeys the change delivers or updates (from the epic plan where one exists; otherwise derived from the ticket's walkthrough and acceptance criteria). It exercises the product end to end from the user's point of view and judges the outcome with critical thinking — what a careful engineer does when testing their own feature before shipping. It is not script execution: automated end-to-end suites (Playwright and friends) belong to CI. Changes that deliver or update no user journey (docs-only, internal-only) skip QA; the Code Review verdict carries them. The skip decision is hybrid: a diff that matches the deterministic skip globs skips QA automatically, and any other diff is carried by the Code Review verdict as an explicit run-or-skip decision — either way the decision and its reason are recorded and auditable.
- **Hold gating and clearing.** Dispatch and any run pickup consult the ticket's pause in the Symphony store — its reasons, an open question among them; the `Blocked` and `Needs Decision` labels are the pause projector's projection of it, and a paused ticket does not flow. A hold never moves a ticket; it clears automatically when its condition clears (dependency or fix terminal, access granted, decision recorded) and the ticket continues from where it stopped.
- **Self-heal on environment blocks.** A flow blocked by tooling or environment retries transient failures boundedly; if still blocked, the machine files one fix ticket per broken component, created in Symphony's record first and copied to Linear afterwards (deduplicated; affected tickets link to it as blocked-by) at the affected ticket's priority when that is more urgent than High, else High, so `tickets.priorities` dispatches it wherever the ticket it unblocks would run; a fix ticket is reused only while it is open and was filed for the same failure, and a reused one keeps the priority it was filed at. It pauses each affected ticket on the fix ticket (the `Blocked` label), and they resume automatically when the fix lands — for a fix to Symphony itself, once the running app includes it. A QA run that names an open ticket already tracking the missing tool waits on that ticket instead of filing another. CI still failing at the watcher's backstop (10 CI Fix runs, or 3 in a row on the same failure) is such a block: the lane files or reuses one fix ticket for the failing check (component `ci:<check>`) and holds the ticket on it, in place, instead of asking (D15). No decision request and no check for a person — unless the fix itself needs a person (hardware, accounts, licenses), in which case that surfaces through the fix ticket's own flow.
- **Fix-ticket scope.** The fix ticket lands in the repo that owns the broken component: **Symphony** for the orchestration itself (dispatch, agents, QA environments, tracking) and for structural causes; a **managed project's repo** (cycle, job-search-hub) for that project's own build, test or run setup. A block surfaced through a managed repo still lands in Symphony when the cause is structural there.
- **Repairs iterate on new information.** A recurring block is not a dead end. After each repair lands and the flow retries, the machine compares the new failure against the old one: a changed or narrowed failure is progress — more information, a better hypothesis — and justifies another targeted repair attempt. The machine keeps repairing while it has a clear option to try, and sets a Needs Decision hold only when it is genuinely stuck: the same failure recurs with no new information and no concrete next step. A failure is compared by what stays put when a run rewords it: the machine's own cause, else the steps the QA agent marked blocked and the ticket it named as covering the gap (`covered_by`), and the agent's wording only when it gave neither. The retries are bounded per head: once one head has five blocked runs, a failure that changed again escalates to the Needs Decision hold too, so a run that rewords the same block cannot loop. A block whose `covered_by` names an open ticket waits on that ticket, however many failures were recorded before. A block whose fix belongs to another repo than the last one's (say, the QA agent finds the project's own server missing after a repair to Symphony's QA setup) is a new break: the repair landed where it could not reach it, so the new owner gets its own fix ticket instead of a comparison.
- **Needs Decision content.** Decisions only, as structured options. Checks are not a decision: a check belongs to CI (automate it) or QA (cover it); one neither can run is a coverage gap to close, never a task handed to a person.
- **Epic gaps.** Follow-ups for an epic are filed in Todo within the same epic — never Backlog, which freezes the epic without anyone noticing — and inherit the epic's priority, so `tickets.priorities` dispatches them like the epic. Each one must be checkable on its own PR before it merges: a gap whose check needs another unmerged ticket, or the change running in Symphony (a QA tool, orchestrator behaviour on Symphony's own repo), is two follow-ups, the second blocked by the first, so the dependency gate (and the update hold on Symphony's own repo) keeps the second in Todo until the first is in. If all phases pass, the ticket moves on by itself.
- **Parent handoffs.** Breakdown parents hand off to **Plan Review** — an epic-only state for a person's plan review (approving top-level designs is a person's job). Approval promotes sub-tickets into Todo and moves the parent to Waiting on sub-tickets; changes go back through Rework to re-plan.

## The review skill, diluted

Every duty the review skill performed has exactly one home. No state is added for it — and none of the homes is ambiguous.

| Duty | Home |
|---|---|
| PR judgment: correctness, security, criteria, intent | **Code Review** (inputs: the QA report and the workpad) |
| Approve → merge | **Code Review** verdict → **QA** → **Merging**; the machinery arms auto-merge, and no run touches it by hand |
| Changes on the same PR | **Rework** |
| Full reset / re-plan | **Restart** (human); parents re-plan via **Rework** |
| Epic plan approval | **Plan Review** state — approve promotes sub-tickets; changes → **Rework** |
| Final epic integrity check | **Epic Review** state (automatic) |
| Person items: product calls, keys, protected files | **Needs Decision** hold (structured decision) |
| Checks an implementation run can't do (host, device, DB-backed) | **QA** (its VM, emulator, and host driver) or **CI** (write the test) — a coverage gap to close; when it blocks work, the self-heal rule applies |
| Review modes (decide / advise / watch) | The **manual review** setting: decide → `off`; advise → `on`; watch → operator monitoring |
| Queue discipline ("a reviewed ticket never stays") | Machine routing: states are pass-through; holds are the only overlay; nothing rests in a queue |
| Factory duties: error watching, config, restarts, Linear usage, runaway processes | Operator layer — outside this machine, unchanged |

The active consequence: QA coverage absorbs the host and device checks the review skill used to run, driven by user journeys; each capability is either automated into CI, brought into a QA playbook, or consciously left out. The capability-level inventory — every check that used to be handed over, and its home — is [`supervisor-checks.md`](supervisor-checks.md).

## Retired

| Old | New |
|---|---|
| `Auto Review` state (CI wait + QA + gate bundled) | Split: CI attribute + **Code Review** (before QA) + **QA** state |
| `In Review` (informal mix: post-QA approvals, escalations, plan handoffs, checks) | No resting queue: routine approvals flow automatically; escalations and confirmations become Needs Decision holds; checks go to CI or QA |
| Gate `escalate` → In Review / Human Review | Escalations → Needs Decision hold (structured decision); risk rules inform the one review, or ask a person when set to |
| `Rework` = full reset (close PR, fresh branch) | **Rework** = continue and improve the existing work; full reset becomes **Restart** (human-only) |
| Blocked → `Backlog` escape hatch; blockers held invisibly in Todo | **Blocked** hold: a label that pauses the ticket in its phase with the reason recorded; clears and resumes automatically. An open blocked-by link holds a ticket in every active phase, not only in Todo |
| `Human Review` (a state named like a review) | **Needs Decision** hold for decisions; **Plan Review** state for epic plans |
| Breakdown plans promoted by a supervisor session | **Plan Review** state: the person approves (promotes sub-tickets) or sends to **Rework** to re-plan |
| Quiet "done" heuristic (infer completion from inactivity) | Explicit **handoff** signal; silence never advances a ticket |
| `Final verification:` tickets, sign-offs | **Epic Review** state for parents; follow-ups in Todo; no sign-offs |
| `human-action` label; manual tests handed to a person | Structured decisions (Needs Decision holds); checks are CI's or QA's |

## Board states

Every phase is a board-visible Linear state; holds are labels, not states.

- **New states to create:** `Code Review`, `QA`, `Plan Review`, `Epic Review`, `CI Fix`.
- **States kept:** `Backlog`, `Todo`, `In Progress`, `Rework`, `Waiting on sub-tickets`, `Merging`, `Done` (and the terminal states).
- **States retired after migration:** `Auto Review`, `In Review`, `Human Review`.
- **Labels (machine-owned):** `Blocked`, `Needs Decision`, plus the CI state labels (`CI green` / `CI red` / `CI running`).
- Migrating in-flight tickets out of retired states is an implementation concern.
  They drain (D11: no migration command): startup and the dashboard's drain report list every ticket still in one with what it waits on and the hand move that frees it, and log where each one that leaves lands. The states leave the workflow only once that report is empty.
  Once it was empty (2026-10-13) `In Review` and `Human Review` left the team workflow, and the legacy machine went with them: one machine remains, the `state_machine` and `issues.states.human_review` keys load with a deprecation warning and do nothing, and startup still logs at error level any ticket found in a retired state.
