# PR and CI decisions

What the PR and CI watcher does for a ticket in each phase and PR situation. The upkeep rules act
first, each one that matches; then the flow rules are checked in order and the first that matches
decides.

Upkeep keeps a PR's branch on its base (U1) and reruns a run GitHub cancelled (U2). It is not a
step in the decision chain: a Needs Decision or Blocked hold, a question, a CI wait or a competitor
wait says nothing about whether the branch should follow main, so none of them stops it, and it
never changes the flow decision taken on the same read. It waits only on a run: a verdict binds to
the head it judged, and a rework or CI Fix run pushes to the branch, so while a run is active the
upkeep is deferred and fires on the read that sees the run end (the orchestrator asks the watcher
to read at once when a run ends). The landing order stays: a PR with a PR ahead of it that changes
the same files is not updated until that one lands or leaves the race. A Code Review approval
survives the update: merging main in leaves the diff against main as it was, and a red merged head
takes the usual red paths. An approval still in Code Review, or held for it through CI Fix, is carried
to the head the update made, so that head is not reviewed again. A GitHub merge queue may later do
the final update for `Merging`; the between-runs upkeep of the earlier phases stays useful under one.

The watcher acts only for a ticket that holds a slot (TP-1606). Symphony works as many tickets at
once as it has slots, and the CI runners' time belongs to them and to the release run. For a ticket
without a slot the watcher reads its PR and records what it finds (the checks, a conflict, the CI
label), but neither the upkeep nor a flow action that acts on the PR or the ticket is applied: no
update-branch, no rerun, no CI Fix in or out, no fix ticket, no question, no competitor wait, no
landing step. The decision is recorded as a `wait` on `symphony` until the ticket takes a slot,
naming the rule it holds back and what that rule would do (`args.withheld`), so the Director and the
silent-wait detector read it as a wait for a slot, never a stall, and `mix pr_watch.sweep` counts it
as `gate: waits for a slot`. A hold's wait (R4) stays the decision, and the reads of a ticket without
a slot lift no hold, with one exception: the landing wait on competing PRs still ends when they land
or leave the race. That wait gave the slot up, so nothing else would clear it; it clears only its own
landing reasons and links, never a blocker's or a person's hold. A merge or a close by a person still applies (R2, R8), and a run's dispatch
outside QA stays the orchestrator's, which takes a slot as it starts it; a QA run waits for the slot,
since the app is built for its head first. When a slot is free, the orchestrator gives it to such a
ticket in its place in the queue, with no run, and asks the watcher to read it at once: the held-back
rule then acts on that read.

A green CI gates the merge, not the review and not QA. In Code Review and QA R27 dispatches the reviewer
or the QA agent on any clean PR, with checks running beside it, and a head that turns red meanwhile only
records the fact (R9): nothing interrupts the run, and no CI Fix starts before it ends. The merge needs
both, CI green and QA's pass.

One reading of CI comes before QA: a head red on a failure of its own (`red_kind` is `failure`), in QA or
approved in Code Review. QA would walk code about to change, so R20a, R22's rerun and R21's CI Fix act
first; a rerun leaves the head pending, and QA starts beside it. An approve on such a head stays in Code
Review with the approval recorded, and R27 carries it on with no second review. Every other reading (a
cancelled run, a check red on the base too, a required check that never reported, a check only a person
clears) holds QA back in nothing: its rule acts once the ticket is in Merging.

What QA found decides what follows a pass on a red head. A fail goes to Rework, and that one run answers
QA's findings and the CI failure: the watcher keeps the failure of the head QA is on (`head_failure`)
and the run is told it. A failure CI reports while that run already works is told to it at once, as a message
its agent reads with its next tool's answer, so its next push answers it too. A pass goes to Merging, where R22 and R21 act. The fix's push keeps QA's verdict and proofs
unless it changed what QA tested: a ticket R25 returns from a fix it left Merging for goes through QA when
the head is a new one, where Symphony reads the push's own paths by the decision that routes a change to
QA. A push that reaches no client (a test, a CI file) carries the pass on to Merging with no session.

A plan holds the merge (R9a, TP-1589). Where the merge is next or a step carries a ticket on to it
(Code Review, QA, CI Fix and Merging), the watcher reads the ticket's plan on every read
(`merge_guard`). When a plan version was written after the newest implementation or rework run
started, the code on the PR is for an older plan, so no approval of it counts: R9a ranks above CI
Fix's return with its approvals (R25), the approved head's carry-on (R27) and every merge and
auto-merge rule (R29 to R33), turns auto-merge off when it is armed, and moves the ticket to Rework,
where a run codes the plan as it is now on the same PR. The same holds when the Conductor held the
merge (its instructions routed `hold`), and when a check of the current plan the next step owes is
open: in Merging, and in CI Fix on its way back there, every open check;
before it, a check a test or an attachment proves. A plan version written asks the watcher to read
the ticket at once, so a ticket already in Merging has its auto-merge turned off on that read.
`TransitionGuard` refuses a move into Merging while such a check is open (a QA pass it refuses goes to
Rework with the checks named), and a move to Done that closes a ticket on its own PR. A PR merged by
hand meanwhile leaves the ticket out of Done: R2 asks the person to waive the open checks and close
it, or cancel it.

A ticket in Merging waits while the Conductor works on it (R9b). As a QA or Code Review run carries a
ticket there, the Conductor looks at the result once more, and may ask the person, hold the merge or
say how a red CI is repaired; so may its answer to a message. A merge or a CI Fix started beside that
turn would not know what it decides. The orchestrator publishes the turn before the run it follows is
over, and the watcher reads the runs before the published turns, so it always finds one or the other at
work. It looks again right before it decides on a ticket, after it read the plan: GitHub's answer takes
seconds, and a Rework run that started meanwhile has already taken the hold it answers, so without it the
red head would get a CI Fix beside it. The turn's end has the watcher read the ticket at once. No turn runs, and nothing waits for one,
while the Conductor is off, no provider can take its turn, or dispatch is paused; one that fails or that
a restart cut off holds nothing.

A changes verdict, a QA fail or a merge the plan holds (R9a) means the code is about to change, so no CI work is
spent on that head. While one stands (`review` is `changes_requested`, or `merge_guard` is not `clear`, read in
Rework), the CI rules (R17 to R23)
and the upkeep (U1, U2) stand back and R26 dispatches the rework run whatever CI says: no rerun, no CI
Fix, no update of the branch. CI runs again on the push that run makes, and from that head on the usual
rules apply. A conflict still goes through its own rules (R14), since no check can run on a PR that
conflicts.

A workflow run counts by its newest attempt only. A run with a check still queued or running is
pending, even when an earlier attempt's checks were cancelled: a rerun waiting for a runner reads
as checks running (R24, or R32 in Merging), never as a cancelled run, so U2 never reruns it.

A check that says how or when it ended is finished, whatever its status says, and so is one still
open in a workflow run that passed: GitHub can leave a check `in_progress` after it concluded. Past a
two-minute grace, the ticket's history records a `stale_check` note naming the check, once per head
and check. A base branch that requires checks decides green by them: the head is green once each one
reported and passed, and the checks it doesn't require that still run hold nothing. They stay in the
watch summary (`still running: …`), and one that fails later turns the head red as usual. A base
branch that requires none waits on every check, and so does a read of its required checks that fails.

A failed job is read as soon as it ends, with the rest of its workflow run still going: GitHub's
delivery of its end has the head read, and GitHub serves the log of a job that ended. When the log
names the tests that failed, each fails for the first time on the pull request, none is known to fail
now and then and the check is not red on the base branch too, `CI Fix` starts at once (R21), with no
rerun: a rerun would only repeat the failure, and the fix's push replaces the run. So does a head
whose failed check was rerun already and names its failed tests again.

Any other failure waits until that run finishes (R19b), because what comes next needs it to:

- a known flake, a test that failed on an earlier head of the pull request, and a failure that names no
  test (a lost runner, a timeout, a step that is no test, a log that could not be read) are rerun, and
  GitHub refuses to rerun a run in progress;
- a check red on the base branch too waits for the base, and the run's other jobs may still fail for the change.

Meanwhile the head stays out of landing, its card says the checks are still running and names
the check that already failed, and its CI label reads running. When the run ends red, R22's one rerun and
then CI Fix follow. A check GitHub left open in a run that completed counts as finished without having failed,
so it can't hold the run's failure back. Should GitHub still answer "already running" to a rerun (a
job it hadn't created when the head was read), nothing is logged as a failure and nothing is spent:
the decision is recorded as a wait on CI, and the next read decides again.

A check that failed for Symphony's own runner is Symphony's failure, not the change's: the runner broke,
or its VM did, or the job filled a disk of its runner's. The runner's own record says it, never the job's
log (`SymphonyElixir.GitHubRunners.JobFailures`, which `main` and the release gate ask too). Symphony has
GitHub run such a job again by itself, once. Until that rerun reports the check counts as one still to
report, never as failed: no rerun (R22), no CI Fix run (R21), no attempt spent, the CI label reads
running, and the wait (R24, or R32 in Merging) says what happens: "The `images` check on PR #42 failed
for the runner, not for the code, and Symphony has GitHub run it again. The job's Docker disk was full:
17.0 of 17.0 GB." Another failed check of the same workflow run, such as a gate that sums it up, waits for
it too (R19b) unless it names new failed tests (R21), and one of another run is acted on as usual. When GitHub's word that the job failed comes before
the VM's word on how the runner ended, the check waits for that, two minutes at most from the job's end;
the notice of the runner's end has the head read again at once. A job that is not run again (its second
attempt failed for its runner too, or GitHub refuses the rerun) leaves the head red with
`red_kind: runner_failure`, and still no CI Fix run starts: R19c asks a person, naming the check, the pull
request and the measured cause, with the ticket held in its phase. **Run it again** has GitHub rerun the
job through the code of Symphony's own rerun, whatever its attempt, and the check waits for it as above; a
job that fails for its runner once more, or that GitHub refuses to rerun, is asked about again. **Leave it to me**, or an answer
that picks no option, runs nothing again: R19c waits on the person until they run the job on GitHub or a new
head is pushed. A question nobody answered is withdrawn once the head no longer waits on its job. A check of
its run that only sums it up counts with it; one that failed for the code goes to R22 and R21.

A run that waits for CI, a landing agent and the tools that read or merge a pull request read its checks
through the same filter (`SymphonyElixir.CiPoller.settle_runner_failures/2`): none is told that such a check failed.

<!-- BEGIN mix pr_decision.table: generated from SymphonyElixir.PrDecision.rules/0, do not edit by hand -->

## Upkeep

Checked first on every read of a PR, by poll or by a delivery. Every upkeep rule that matches acts, and none stops the chain: the flow rule below still decides on the same read, from the same facts. Upkeep never waits on a hold or a flow wait, only on a run, and spends nothing on a head a changes verdict stands on: while a run is active it is deferred, and it fires on the read that sees the run end.

| Rule | Phases | When | Then |
| --- | --- | --- | --- |
| U1 | all | The PR is behind main, no run is active, no PR ahead in the landing order shares its files, the head is not red on a failure or a cancelled run, and no changes verdict or QA fail stands on it in Rework, nor does the plan hold its merge there; whatever the flow rule (a hold, a question, a CI or competitor wait) | `update_branch`, once per head; a conflict GitHub reports goes to the conflict rules on the next read |
| U2 | Code Review, QA, Rework, CI Fix, Merging | Red only because every run of a workflow was cancelled, its newest attempt with nothing queued or running, that run rerun fewer than 2 times on the head, no run is active, and no changes verdict or QA fail stands on the head in Rework, nor does the plan hold its merge there; whatever the flow rule | `rerun_failed` each new cancellation, no attempt spent |

## Rules

The flow decision: the first rule that matches decides what happens to the ticket.

| Rule | Phases | When | Then |
| --- | --- | --- | --- |
| R1 | all | GitHub's rate limit is spent, so the facts can't be read | `wait` on `github` until the limit resets |
| R2 | all | The PR is merged, by Symphony or anyone else | `close_ticket` |
| R3 | In Progress, Code Review, QA, Rework, CI Fix | Auto-merge is armed and the ticket is not in Merging | `disarm` |
| R4 | all | A Needs Decision or Blocked hold is set | `wait` on `person` (Needs Decision) or `symphony` (Blocked) until the hold clears |
| R5 | In Progress | No PR yet | `wait` on `agent` until it opens one |
| R6 | Code Review, QA, Rework, CI Fix, Merging | No PR on the ticket and no run | `decision`: attach the PR, Restart, or cancel the ticket |
| R7 | all | The PR's base is not the repo's base branch, and no run | `decision`: put the base back, or accept the new base |
| R8 | all | The PR was closed without merging (or its branch deleted) | run active: `wait` on `agent`; In Progress or Rework: `dispatch`; otherwise `to_rework` |
| R9 | all | A run is active | `wait` on `agent` until the run ends |
| R9a | Code Review, QA, CI Fix, Merging | The ticket's plan holds the merge: a plan version written after the newest coding run started, a Conductor hold, or an open check the next step owes (in Merging: any check) | `hold_merge`: auto-merge off when armed, then Rework, where a run codes the plan as it is now |
| R9b | Merging | The Conductor works on the ticket: its look before the merge, or an answer to a message | `wait` on `agent` until its turn ends: it may ask the person, hold the merge or say how to repair red CI |
| R10 | Code Review, QA, Merging | The PR is a draft | `wait` on `person` until it is marked ready for review |
| R11 | Merging | A person pushed the PR's head | `to_code_review` (auto-merge goes off by R3) |
| R12 | In Progress | The PR is open and no run | `dispatch` the agent |
| R13 | Code Review, QA, Merging | Review comments or requested changes are unaddressed | `to_in_progress` on the same PR |
| R14a | Code Review, QA, Rework, CI Fix, Merging | The PR conflicts with main and a PR sharing its files is ahead in the landing order | `wait_for_competitors` on the PRs ahead |
| R14 | Code Review, QA, Rework, CI Fix, Merging | The PR conflicts with main, fewer than 3 conflict fix runs | `ci_fix` for the conflict |
| R15 | Code Review, QA, Rework, CI Fix, Merging | The conflict is back after 3 fix runs and open PRs share its files | `wait_for_competitors` on every competing PR, stepping behind them |
| R15a | Code Review, QA, Rework, CI Fix, Merging | The conflict is back after 3 fix runs and no open PR competes | `to_rework` (Rework: `dispatch`) |
| R16 | Code Review, QA, Rework, CI Fix, Merging | GitHub has not computed whether the PR can merge (`unknown` is never conflict-free), whatever CI says | `wait` on `github`; the watcher reads the PR again |
| R17 | Rework, CI Fix, Merging | A required check never reported within `landing_wait_timeout_ms` | `decision`: proceed without it for this PR (this head only), rerun, or fix the workflow in Rework |
| R18 | Rework, CI Fix, Merging | Only a check a person must clear is red (`protected-paths-check`) | `decision`: allow the change (the option unlocks the protected paths the PR changes for the ticket), or drop the change in Rework |
| R19 | Rework, CI Fix, Merging | Red only because every run of a workflow was cancelled, its newest attempt with nothing queued or running, and that run was rerun fewer than 2 times on the head | `wait` on `ci`: the upkeep (U2) reruns each new cancellation, no attempt spent |
| R19a | Rework, CI Fix, Merging | Red only because a workflow run was cancelled again after 2 reruns on the head | `decision`: keep retrying it, or wait |
| R19b | Rework, CI Fix, Merging | Red, a workflow run with a failed check still has a check queued or running, and the failure may need a rerun or is red on the base branch too: it names no failed test, or one that failed before on the PR or is known to fail now and then, and was not rerun yet | `wait` on `ci` until the run finishes: GitHub refuses a rerun before that |
| R19c | Rework, CI Fix, Merging | Red only because a check failed for Symphony's own runner (it broke, or its disk was full), and Symphony does not run the check again: its rerun failed for its runner too, or GitHub refuses it | `decision`: run it again, or leave it to the person; no CI Fix, no attempt spent |
| R20a | Code Review, QA, Rework, CI Fix, Merging | Red on a failure, on a head that was red on the base branch too (R23) and whose branch was not updated from the base since: the check is no longer red on the base, and the head lacks the base's fix | `update_branch` from the base, once per head, with no rerun and no CI Fix: CI runs on the new head and the rules read it; a conflict goes to the conflict rules, and a head GitHub can't update gets R22 and R21 |
| R20 | Code Review, QA, Rework, CI Fix, Merging | Red, and the same failure 3 fix runs in a row or `red_attempts` at `max_red_attempts` | `file_fix_ticket` for the failing check, waiting on `symphony` until it is terminal |
| R21 | Code Review, QA, Rework, CI Fix, Merging | Red after a rerun, or on tests that fail for the first time on the PR, none known to fail now and then, with no CI Fix run ended on the head | `ci_fix` for the red head, back to the phase it came from |
| R22 | Code Review, QA, Rework, CI Fix, Merging | Red on any other failure, not rerun yet | `rerun_failed` once |
| R23 | Rework, CI Fix, Merging | Red, and the same check is red on the base branch | `wait` on `ci` until the base goes green; then R20a updates the branch from the base |
| R24 | CI Fix | Checks are running on the head | `wait` on `ci` |
| R25 | CI Fix | Green (or no CI) and conflict-free | `return_to_origin`, approvals carried forward |
| R26 | Rework | Not red, or a changes verdict or a QA fail stands on the head, or the plan holds its merge, whatever CI says (R17 to R23 stand back); not conflicting, no run | `dispatch` the rework run |
| R27 | Code Review, QA | A clean PR, whatever CI says: CI runs beside the review and the QA pass and gates the merge. In QA, or on an approved head, not red on a failure (R20a to R22 come first). Not behind main with nothing ahead (the upkeep, U1, updates that one) | `dispatch` the reviewer or the QA agent; an approved head carries its approval on, with no second review |
| R28 | Code Review, QA, Merging | The PR is behind main: in Code Review and QA with no PR ahead sharing its files and the upkeep (U1) due on this read, in Merging not red | a PR ahead shares its files: `wait` on `symphony`; otherwise `wait` on `symphony` while the upkeep (U1) updates the branch |
| R29 | Merging | Green (or no CI) and mergeable now | `merge_now`, the ticket closed out in the same step |
| R30 | Merging | Auto-merge off, and checks running or branch protection still blocking | `arm` auto-merge |
| R31 | Merging | Branch protection blocked the merge past the merge wait | `land_agent` |
| R32 | Merging | Auto-merge armed and checks running | `wait` on `ci`; auto-merge lands it |
| R33 | Merging | Auto-merge armed and branch protection still blocking | `wait` on `github` until it is satisfied or the merge wait passes |

## Facts

Each fact a rule decides on, the values the table test enumerates, and when the fact is read. Counts list the value under the limit and the limit (`max_red_attempts` is 10 by default; a conflict gets 3 fix runs).

| Fact | Values | Read when |
| --- | --- | --- |
| `phase` | `in_progress`, `code_review`, `qa`, `rework`, `ci_fix`, `merging` | always |
| `github` | `ok`, `rate_limited` | always |
| `hold` | `none`, `question`, `blocked` | always |
| `run` | `none`, `active` | always |
| `auto_merge` | `off`, `armed` | always |
| `pr` | `missing`, `open`, `draft`, `closed`, `merged` | always |
| `base` | `ok`, `changed` | `pr` is `open` or `draft` |
| `head_origin` | `symphony`, `person` | `pr` is `open` or `draft` |
| `review_comments` | `none`, `unaddressed` | `pr` is `open` or `draft` |
| `review` | `pending`, `approved` | `phase` is `code_review` and `pr` is `open` or `draft` |
| `review` | `pending`, `changes_requested` | `phase` is `rework` and `pr` is `open` or `draft` |
| `ci` | `pending`, `green`, `none`, `red`, `required_missing` | `pr` is `open` or `draft` |
| `red_kind` | `failure`, `cancelled`, `human_only`, `also_red_on_base`, `run_in_progress`, `runner_failure` | `ci` is `red` |
| `cancel_reruns` | `1`, `2` | `ci` is `red` and `red_kind` is `cancelled` |
| `base_held` | `false`, `true` | `ci` is `red` and `red_kind` is `failure` |
| `flake` | `none`, `known` | `ci` is `red` and `red_kind` is `failure` |
| `rerun_done` | `false`, `true` | `ci` is `red` and `red_kind` is `failure` |
| `new_test_failure` | `false`, `true` | `ci` is `red` and `red_kind` is `failure` and `flake` is `none` and `rerun_done` is `false` |
| `red_attempts` | `9`, `10` | `ci` is `red` and `red_kind` is `failure` |
| `same_failure_streak` | `2`, `3` | `ci` is `red` and `red_kind` is `failure` |
| `mergeable` | `clean`, `behind`, `dirty`, `unstable`, `blocked`, `unknown` | `pr` is `open` or `draft` |
| `ahead` | empty, not empty | `mergeable` is `dirty` or `behind` |
| `conflict_attempts` | `2`, `3` | `mergeable` is `dirty` |
| `competing` | empty, not empty | `mergeable` is `dirty` |
| `landing_timed_out` | `false`, `true` | `mergeable` is `blocked` |
| `merge_guard` | `clear`, `open_checks`, `rewritten`, `held` | `phase` is `code_review` or `qa` or `ci_fix` or `merging` and `hold` is `none` and `run` is `none` and `pr` is `open` and `ci` is `green` and `mergeable` is `clean` or `dirty` |
| `merge_guard` | `clear`, `held` | `phase` is `rework` and `hold` is `none` and `run` is `none` and `pr` is `open` and `mergeable` is `clean` |
| `conductor_turn` | `none`, `active` | `phase` is `merging` and `hold` is `none` and `run` is `none` and `pr` is `open` |

## Waits

These actions leave the ticket waiting, so each names who it waits on and what ends the wait: `wait`, `wait_for_competitors`, `file_fix_ticket`, `decision`.

Owners: `agent`, `ci`, `github`, `person`, `symphony`.

<!-- END mix pr_decision.table -->

## How to read a wait

Every decision that leaves a ticket where it is names who acts next (its owner) and what ends the
wait, so a waiting ticket is never a mystery. The app's PR and CI section, the Inbox and the
`watch` block in `/api/v1/state` show both (`owner` and `clears_when`), with the rule that decided
and since when it stands.

| Owner | Who acts next | The wait ends when |
| --- | --- | --- |
| `agent` | A run that is working, the Conductor at work on a ticket in Merging, or the agent that opens the PR (R5, R8, R9, R9b) | The run or the Conductor's turn ends, or the PR is opened |
| `ci` | GitHub Actions running the head's checks, or the base branch's (R19, R19b, R23, R24, R32) | The checks report, or the base goes green |
| `github` | GitHub itself: its rate limit, a mergeability it hasn't computed, branch protection (R1, R16, R33) | The limit resets, GitHub computes it, or the merge wait passes |
| `person` | A person: a Needs Decision hold, a draft PR, a question the watcher asked, a job Symphony's runner failed that a person runs again themselves (R4, R6, R7, R10, R17, R18, R19a, R19c) | The decision is recorded, the PR is marked ready, or the job is run again |
| `symphony` | Symphony itself: a Blocked hold, a fix ticket it filed, a competing PR it waits on (R4, R14a, R15, R20, R28) | The fix ticket or the competitors are done, and the hold clears by itself |

An action Symphony carries out at once (`dispatch`, `ci_fix`, `update_branch` and the like) names
`symphony` until it is done, so the block always says who acts next. A wait with no owner that
nothing follows, or one past its bound, is reported as a silent wait (see
[Silent waits](#silent-waits)). Only `person` waits ask anything of a person, and only R6, R7, R17,
R18, R19a and R19c ask a question. A conflict never does, and a check that keeps failing gets a fix ticket
instead (see [When CI keeps failing](#when-ci-keeps-failing)).

While a `CI Fix` ticket's decision waits on CI (R23, R24), reruns a check (R19, R22, U2) or updates
the branch from the base (R20a), or while the only failure is Symphony's runner's (R19c), no CI Fix
run starts: there is nothing to repair yet, and the next decision returns the ticket (R25) or sends
a fix run (R14, R21). Nor on a decision made while the ticket was paused (R4): it says nothing of the PR, and
the pause may have ended because the checks went green, so the watcher reads the PR first. Nor while GitHub has yet to say whether the PR can merge (R16), unless a fix is
pending on the head: a mergeability GitHub hasn't computed is never read as conflict-free, in any
phase, so R25 returns a ticket only on a reading that says the PR can merge, and a timed read that
finds it `unknown` reads the PR again within seconds. Nor once the CI Fix run sent on the decision ended:
the watcher reads the PR first, and its new decision says what comes next.

A fix the watcher decides (R14, R21) is done when its run ends, not when the ticket moved: the
decision is pending on the head until the ticket's ledger shows a CI Fix run that started after it
and ended counted (`run.started`, `run.ended`). Only then is a conflict or red attempt spent, so
`conflict fix run 1 of 3` stays 1 of 3 while no run ended, and a run a restart or a usage limit cut
short starts again on the same head, spending nothing. A ticket out of CI Fix with its fix still
pending is sent there again. While the fix is pending in CI Fix the decision is recorded as it is and
the orchestrator starts its run; the watcher tells it again on each read that finds the run due and
not started. A decision that needs a run (the reviewer, QA, a CI Fix run, the landing run) that still
has not started once the ticket is listed as a silent wait, with nothing else holding it back, pauses
the ticket with a reason the Director may release, which the Inbox lists among the tickets to
unblock. A CI Fix run already going that finds the head's checks running ends in that
wait after its first idle turn. The Inbox lists the ticket under Waiting on CI meanwhile: the row asks
nothing of a person, so it adds no badge and no notification, and it goes when the decision changes.

A run that really makes no progress for two turns is held in its phase, never moved out of it: it
stays watched, shows in the Inbox with its question and in `silent_waits` with its reason and age,
and R4 waits. A read that shows a head later than the one the park left, or checks that reported
green or red where they had not, lifts the hold. The WIP commit a park pushes is the head it left, so
that push lifts nothing, and neither does a late read of the head before it.

## Where the facts come from

The watcher reads them by polling, one watcher per repository whose pull requests are polled,
every `pull_requests.poll_interval_ms`. Each read takes the watched tickets from Linear: every
ticket in `Code Review`, `QA`, `Rework`, `CI Fix` or `Merging`, and in `In Progress` once it has a
PR, whether or not Symphony ran it. It then reads each ticket's PR in one GitHub query, the checks
its base branch requires (kept 10 minutes), whether the base branch has workflow files (only for a
head with no check at all, kept 10 minutes), the base branch's workflow runs only to tell a red head
that is also red on the base (with the jobs of a run that failed there, and the two failed logs when
the job of the same name failed too, kept 10 minutes per head job and base job), a red head's failed
log once per head (its first error line; by the job ids of its failed checks, so a rerun that starts
in between never changes which attempt's log it is), and,
when two or more watched PRs are open or one conflicts or waits on its competitors, the
repository's open PRs and their files once: the landing order fills `ahead`, and `competing` lists
every open PR that shares a file with the ticket's, with its ticket when the watcher watches it,
leaving out one on a hold or idle two hours. Neither names a PR whose wait would close a cycle of
blocked-by links, nor one a person's `Unblock` released the ticket from.

The facts are kept on the ticket's state record and listed under each ticket's `watch.facts` in
`/api/v1/state`. A GitHub error doubles the wait between reads, up to 5 minutes; GitHub's rate
limit marks the tickets it left unread `github: rate_limited` and waits for the reset.

Before deciding, the watcher completes the read with what it keeps between reads (`attempts` on the
ticket's record): the CI Fix runs counted, the heads whose failed checks it reran, whether a rerun's
checks have reported yet (a head whose rerun hasn't reported reads as running), since when a
`Merging` head has been blocked by branch protection on green checks (the merge wait), and the last
head Symphony put on a `Merging` PR (any other one is a person's push). A failed check only a person
clears (`protected-paths-check`) doesn't make a head red before `Merging`: when it is the only failure,
the head reads as its other checks (green once they passed, running while one runs), so the
reviewer, QA and the rework run go on and a CI Fix head returns to its origin. In `Merging`, that
check holds the head back unless the ticket's unlock decisions cover it. A check the base branch
doesn't require that GitHub cancelled beside it is set aside at once, so the head is never sent to
CI Fix or R22's rerun for the person's check; a cancelled check the base requires beside it is
rerun as a cancellation (U2). A check the base branch
doesn't require, cancelled again after U2's reruns, is set aside the same way (see
[Cancelled checks](#cancelled-checks)). The
review comments still to address come from the PR review poller's record: reviewer comments left on
the current head, once `pull_requests.review_comments.rework_delay_minutes` has passed since the
latest one (a push that addresses them moves the head, so they never send the fix back twice).

### Checks that never report, and no CI

A head with no check at all on a base branch with no workflow files has no CI: `ci: none`, which
counts as green (D2), and the decision says so ("No CI configured on main"). With workflow files on
the base, the head waits for its first check; past `pull_requests.checks.landing_wait_timeout_ms`
with none, it reads as having no CI too ("No check reported on the head within the wait"), so a
workflow that never runs on pull requests doesn't park the ticket.

A check the base branch requires that hasn't reported reads as running until the same wait passes,
in any phase. Past it, R17 asks a person (D3), with the ticket held in its phase: **Proceed without
it for this PR** waives the check for that head only (a new head waits for it again), **Rerun the
checks** reruns the head's workflow runs and starts the wait over, and **Fix the workflow in
Rework** moves the ticket to Rework, where nothing is asked again on that head. The watcher reads
the answer from the ticket's recorded decisions once the hold clears; an answer that picks no option
starts the wait over, and the question comes again.

A head whose only failure is `protected-paths-check`, which only a person clears, is not red: the CI
poller records it `green` with the check under `failed_checks`, the ticket's label is `CI green`, and
the reviewer and QA run on it. Only the landing asks (R18, reached in `Merging`): **Allow the
change**, whose option unlocks the protected paths the PR changes for the ticket (the watcher reads
them with git in the ticket's workspace, and asks only once it has), or **Drop the change in
Rework**. Once the ticket's decisions cover every protected path the PR changes, the head reads as
green in `Merging` too and lands. A head with another failed check beside it is red as usual, and
its CI Fix prompt names `protected-paths-check` as not the agent's to fix. A check that is red on the base
branch too (R23) is a wait on CI, with no CI Fix spent:
logged once per base and check, listed under `red_bases` in `/api/v1/state`, and cleared once the
base is green. A failing check counts as red on the base only when the job of the same name failed
in its workflow's latest finished run there, not when another job of that workflow did; and when the
head's failed log names failing tests (ExUnit, XCTest or pytest), only when the base's job failed
every one of them too. A head log that names no test, or a log that can't be read, leaves the
comparison by name only. The wait's reason and its log line name the base run and commit compared
and whether by tests or by name only.

When the base goes green, the head held there still lacks the base's fix, so a rerun on it would
fail again. The watcher marks the head it read red on the base too (`base_held`), and once the same
head reads as a plain failure, R20a updates the branch from the base itself (GitHub's update-branch,
no agent run) instead of R22's rerun and R21's CI Fix: CI runs on the new head and the rules read it,
so a green head goes on in its phase and only a head still red goes to CI Fix. The update is made
once per head; until GitHub moves the head, nothing reruns. A conflict GitHub reports goes to the
conflict rules on the next read. A head GitHub can't update (already up to date with the base, or a
refusal) loses its mark and is read again a second later, and R22 and R21 follow as for any failure. U1 does not cover this case:
GitHub reports a PR with a failing required check as `BLOCKED`, never `BEHIND`, so a red PR is never
read as behind. The update is made whatever PRs ahead in the landing order share its files, since a
rerun on the old head cannot pass.

### Cancelled checks

A check GitHub cancelled is never a failure: GitHub cancels a job it finds no runner for (its
annotation reads "The job was not acquired by Runner of type hosted even after multiple attempts"),
and a capacity shortage on macOS runners can cancel several workflows of one head minutes apart. A
head red only on cancelled runs is rerun by the upkeep (U2), each cancellation once, whatever hold
or wait the ticket is on: the watcher keeps, per head
and workflow run, how many times it reran the run and which cancelled jobs those reruns answered.
A second workflow cancelled on the same head is rerun as the first was, and so is a rerun GitHub
cancels again, whose new attempt has new job ids. No CI Fix attempt is spent, and R22's one rerun of
a failure is left for a real failure. While a rerun hasn't reported (its checks still cancelled, or
gone from the rollup until the new attempt queues them), the head waits on CI for it rather than
rerunning it twice, and the silent-wait detector reports that wait past its bound.

A run is rerun twice on a head. Cancelled a third time, it asks a person (R19a), naming the check
and the cause, with the ticket held in its phase: **Keep retrying** reruns the check and gives it two
more reruns before asking again; **Wait** stops rerunning it on that head, and the ticket waits until
a person reruns it on GitHub or a new head is pushed. The watcher acts on the option the person
picked, kept with their answer, whatever words they added (the same holds for R7's and R17's
answers); only an answer with no pick, a plain reply in Linear, is read from its text, by the
option's number or label it opens with. A check the base branch doesn't require is
never a reason to hold a ticket: cancelled again after its two reruns, it is set aside, the head
reads as its other checks, and the reviewer's or QA's dispatch reason names it. A failure on such a
check still goes to CI Fix like any other, since those checks catch real regressions. Beside a real
failure, a cancelled check is rerun with it (R22) but never named as the failure, and a CI Fix run
reads only the failed checks and their logs.
A question nobody answered is withdrawn once someone has the check run again on GitHub or a new commit is pushed; one
cancelled again after that is asked about again.

The epic review reads the default branch's CI the same way: a cancelled run on the commit under
review is rerun and waited on, twice per run and commit, never spending the one rerun of a failed
run, and the review agent reads a cancelled run as not run, never as a defect to file.

### Release builds

A ticket held for an app update (`SymphonyElixir.UpdateHold`) waits on the `release` workflow's run
on its blocker's merge commit, which publishes the update. The hold's owner watches that run
(`SymphonyElixir.ReleaseBuild`), on every poll and at once on a `workflow_run` delivery for the
commit, as R19 and R19a watch a PR's checks:

- Cancelled before any job ran a step (GitHub had no machine for it): Symphony reruns the whole run,
  twice per commit, with no attempt spent. Cancelled a third time, it asks a person on the first held
  ticket: **Keep retrying** gives it two more reruns before asking again; **Wait** stops rerunning
  it, and the ticket waits until a person reruns it on GitHub or a newer build is published.
- Failed for a real reason (a step failed, it ran out of time or failed to start, or it was cancelled
  once a job had started and no newer run exists): Symphony's pause gains an `environment` reason with the failure
  (`release_build:<repo key>:<sha>`) and a person is asked: **Rerun the build** reruns it once and
  asks again if it fails again; **Wait for a fix** clears the reason, and the ticket waits for a newer
  build. The reason also clears once no held ticket waits on the commit. It never stops dispatch.
- Failed only because a job failed for Symphony's own runner (it broke, or its disk was full): no fix
  ticket is filed. A gate's job published nothing, so Symphony reruns the run once by itself, unless a
  newer run replaced it. When that attempt fails so too, GitHub refuses the rerun, or the job is past the
  gate, a person is asked as for a real failure, with why.

The held ticket's line says what the build is at: "Waiting for the v0.0.1.750 build with TP-1238's
fix: queued on GitHub for 23 min; cancelled for lack of a machine, rerun 1 of 2". Once the build is
published, the line is the update hold's own again.

Every merge to `main` of Symphony's own repository is watched too, held ticket or not (TP-1340): the
running app carries every fix merged since its build. The poll reads the newest `release` push run on
`main` at most once a minute, and a `workflow_run` delivery of that workflow on `main` checks its
commit at once. The same rules apply; with no held ticket to ask, a third cancellation or a failure is
logged with the commit and the run and asked on Symphony itself (TP-1341): one Inbox row with no
ticket, "Rerun the build" or "Wait for a fix", which stops no dispatch. Picking "Rerun the build"
checks the build at once and reruns it; the question is withdrawn once the build starts again on
GitHub, is published, or a newer merge is the one watched.

A run cancelled while a newer `release` run on `main` exists was replaced, whether or not a job of it
had started: a newer merge cancels the gate of an older run that has not passed it. Symphony never reruns it,
never counts it toward the stop line, never asks about it and files no fix ticket for it, and the
tickets held for it wait for the newer build. Rerunning it would cancel the newer run in turn and could
publish an older build after a newer one. A run with a job that failed on its own before that is a
failure like any other.

## What the watcher does

Every read first applies the upkeep the facts call for, then decides and applies the flow action
(`SymphonyElixir.PrDecision.Apply`), from the same facts. The upkeep applied joins the record's last
actions, before the flow action of the same read, and logs one `pr_watch.upkeep` line. Linear moves go
through the transition guard, holds through the Needs Decision hold and the self-heal lane, GitHub
calls through `SymphonyElixir.AutoMerge`. The record keeps the decision (its rule, reason, who a
wait is on and what ends it) and the actions applied in the ticket's stay in its phase. An action is
applied once per head and rule in a stay, so a repeated read never repeats a move, a rerun, an
update-branch or a fix-ticket filing (a cancelled run's rerun, U2, is kept per cancellation instead); one that fails is not recorded, and the next read decides
again. An upkeep action GitHub refuses stays on the record (`upkeep_failure`: its rule, the head,
the error and when) until a read applies it or no longer calls for it. The ticket's CI label (`CI green`, `CI red`, `CI running`) follows the facts.

The CI and PR review pollers decide nothing in the watched phases: the CI poller keeps the head it
last read for a landing agent's CI wait, and the PR review poller keeps a PR's reviewer comments for
the run's prompt and cleans up after a merged or closed PR. The orchestrator starts a `Code Review`
or `QA` run only on the decision `dispatch`, and, with auto-merge on, a `Merging` landing agent only
on `land_agent`.

Some rows are recorded without an action: the CI rows (R17 to R22, and R18 outside `Merging`) with
`pull_requests.checks` off, and the landing rows (R18 in `Merging` too, and a conflict and review
comments there) with `pull_requests.auto_merge` off.

### A PR's life

The facts follow the ticket's PR from open to merged or closed, and then the new PR a rework run
opens:

- **Merged**, by Symphony or by a person on GitHub, in any watched phase (R2): the ticket moves to
  Done, or waits on its started sub-tickets. A PR merged before the watcher followed it (a ticket
  reopened after its merge) is not followed: that ticket has no PR yet.
- **Closed without merging**, or its branch deleted (R8, D5): a run that is working is left to end;
  in In Progress or Rework the next run opens a new PR from main; in Code Review, QA, CI Fix or
  Merging auto-merge goes off and the ticket moves to Rework with the reason "PR #N was closed
  without merging", with no question. The rework run is dispatched on the closed PR and never moved
  again for it; once it opens its new PR, the facts describe that one.
- **Draft** in Code Review, QA or Merging (R10): a wait on a person until it is marked ready for
  review. In `Merging` auto-merge goes off while it is a draft, and the landing resumes once it is
  ready.
- **On another base** than the repo's `base_branch` (else GitHub's default branch) (R7): a person is
  asked. "Put the base back" retargets the PR once; "Accept the new base" lets it go on, for that
  base only.
- **No PR** past In Progress (R6): a person is asked to attach it, restart or cancel the ticket.
  In Progress without a PR waits for the agent to open one (R5). A plan parent never has one and
  isn't watched without it.
- **Review comments** to address in Code Review, QA or Merging (R13, D8): auto-merge goes off and
  the ticket goes back to In Progress on the same PR, where the run reads the comments.

### Reads Symphony asks for itself

No GitHub event reports a change Symphony makes, so it asks the watcher to read at once rather than
leave the decision to the next timed tick. A move into `Merging` and a run's normal end make every
watched PR read (`poll_now`). Any other move, and a run Symphony stopped, have that ticket's PR read
(`read_ticket`), as a confirm read with no delay and only for a ticket the watcher follows. A
change of a ticket's phase, blockers or pause is also re-decided at once on the read the watcher
holds. A dispatch held back on the decision logs the watcher's own reason and rule, and a retry
that the dispatch refuses names the check that refused it and asks for another cycle.

### Silent waits

Each tick also looks for a ticket that waits with nothing under way and no reason anybody can act
on (`SymphonyElixir.PrWatch.SilentWait`). A watched ticket with an active run or a hold is never
silent, nor one the watcher acted on in this tick (a move, a rerun, a GitHub call), nor one whose
decision, made within the last two ticks, leaves it waiting on an owner
until something happens (`owner` and `clears_when`), nor one whose fresh decision is a run
(`dispatch`, `ci_fix`, `land_agent`) while its situation names a wait: a slot (in line behind a
ticket that takes the free slot, or with every slot in use), a provider at its reserve or usage
limit, paused or failing to sign in, a build, CI, a ticket it depends on, its sub-tickets, a person,
a retry, a rule or Symphony's pause. That is the same fact the ticket's situation shows
(`SymphonyElixir.Situation.names_wait?/3`, from the record and the orchestrator's last published
snapshot), so the two never disagree, and the wait is recorded however long it lasts. "Starting"
and "Not started" name no wait: those are the tickets this detector exists for. Any other ticket is quiet: a decision with no
owner (such as `dispatch`) that nothing followed, no decision, or one older than two ticks. A ticket
quiet for two poll cycles in a row is silent; quiet ticks count poll intervals, not polls, so a
`poll_now` or Check Now inside an interval adds none. A wait that outlived its bound is silent too: on `ci` past
`ci.merging_wait_timeout_ms`, or on `github` still rate limited one tick past the reset. A ticket
whose upkeep GitHub refused on its head (`upkeep_failure`) is quiet whatever its decision waits on,
since only the next read retries the upkeep and no wait ends while it fails: an update-branch
refused on every read (a token without the `workflow` scope, for main's changes under
`.github/workflows/`) is listed after two ticks, its reason naming the rule and the error. So is
one whose R28 waits on the update U1 already made on its head on an earlier read: GitHub took the
update (or found a conflict) but the head never moved, and U1 never repeats on that head, so the
ticket is listed two ticks after the update.

A silent ticket is listed in `silent_waits` in `GET /api/v1/state` (its phase, since when, the last
rule, the bound that passed and why) and logs one `pr_watch.silent_wait` line when it turns silent.
It leaves the list on the first tick a run is active, a hold is set, a wait is recorded or the
ticket is seen waiting on something its situation names.

### The watch block and Check Now

`GET /api/v1/state` lists each watched ticket under `issues` with its `watch` block, and
`GET /api/v1/<identifier>` carries the same block: the phase, the PR `head`, how the facts arrived
(`source`), the decision (`rule`, `action`, `reason`, who acts next (`owner`) and what clears it
(`clears_when`), since when it stands, its `outcome`), the facts in one line (`summary`) and in full (`facts`), the last five actions
applied (`actions`, each with its `source`) and the ticket's `silent` wait. `facts.protected_files`
lists the protected paths the PR's own commits change when only the `protected-paths-check` check is red
on the head (R18), in any phase: the watcher reads them in the ticket's workspace once per head, as
`mix protected_paths.check` does, and a read that fails lists none and logs why. It is empty for any
other head. A wait names its own owner and
clearing condition; an action Symphony carries out names `symphony` until it is done (for
`dispatch`, `a run starts on the ticket`), so the block always says who acts next. The silent-wait
detector still counts only waits as recorded: a `dispatch` that no run followed stays quiet.
`test/fixtures/api/watch_block.json` is an example of the block, which the API's tests compare
against. `GET /api/v1/state` also carries GitHub's `rate_limit` (`remaining`, `limit`, `reset`) as the
newest read left it; with under a tenth left, the watcher's next tick waits up to four intervals, or
until the reset when that comes sooner.

`POST /api/v1/issues/<identifier>/watch/check` (Check Now) makes the ticket's watcher read and
decide at once and returns its new `watch` block; 404 when the watcher doesn't watch the ticket.
A client that sends no `Origin` header (curl, the app) may call it; a browser on another origin is
refused.

## When CI keeps failing

A CI Fix run sent for a red head spends a **red** attempt, held against
`pull_requests.checks.max_fix_attempts` (default 10). Its prompt lists the earlier runs' failures
(the check, its first error line and the head), so it knows what was tried. A run sent for a
conflict spends a **conflict** attempt, against a fixed 3. A run never spends the other kind, and the run a ticket
entered CI Fix for spends no second attempt while it works there. Both counts reset only once the
PR is green **and** conflict-free: a conflicting PR keeps its last green checks, because GitHub runs
no workflow on it while it conflicts.

The red backstop also stops **the same failure in a row** (`same_failure_streak`, D15 (c)). A red
head's signature is its failed check and the first error line of its failed log. Each CI Fix run
that pushed a head failing with the same signature as the run before adds 1; a different failure, a
green head, a green and conflict-free PR, or a cleared fix-ticket hold starts it again. At 3 the
backstop fires, whatever the red count: twice in a row still gets another CI Fix run. The signature
is the self-heal lane's own for the fix ticket, so the lane's check for the same failure after a fix
lands compares like with like.

At the red backstop (R20) the watcher turns auto-merge off and hands the failing check to the
self-heal lane, which files one fix ticket per failing check per repo (component `ci:<check>`) or
reuses the open one, attaches each fix run's failing check, first error line and head, the red
count ("3 of 10 CI Fix runs"), the PR and its head as evidence, links it as a blocker and holds the
ticket on it, in place, and logs `pr_watch.ci_fix_ticket`. No question is asked and the ticket
doesn't move: the wait is on `symphony` ("CI keeps failing: waiting on TP-90, a fix ticket for the
`specs` check"). The hold clears by itself once the fix ticket is terminal, the red count restarts,
and the head gets CI Fix runs again. The same failure reaching the backstop again after its fix
landed is the self-heal lane's own escalation to a person, as for any fix ticket that didn't fix
its component.

## A test that fails now and then

Symphony keeps one record per test that fails in a repository's CI (`SymphonyElixir.FailingTests`). A test
is known by the name GitHub's check annotations give it (Vitest, Playwright), else the one its runner's own log
reader does (ExUnit, `go test`, `xcodebuild`). A red head names its tests when every job that caused
the red names its own; a job GitHub kept 10 failure annotations of may have failed more, and names none.

A test's record says:

- **where it is red**: each ticket whose pull request it fails on, and whether a rerun or a CI Fix run is under way there;
- **that it fails now and then**: its job failed and then passed on the same commit, whoever ran it again. Each commit counts once, with
  the first and last sighting. The ticket's history gets a `ci_flake` note; runs on `main` and the epic review's rerun count too;
- **the ticket that owns it**: filed by the Conductor with the test named (`failing_tests` on its ticket route, kept on
  `ticket.filed`), by a red workflow on `main`, or by Symphony when a known flake costs a CI Fix run (below);
- **the change that fixed it**: the pull request's own newest commit that changed the test's file, once its job passes on it.

When every test that failed on a head is known to fail now and then, seen elsewhere than on that ticket, the read says `flake: known`:

- the first red is rerun once (R22), even with `flaky_retry` off or the base branch red for it too, and the decision says why: "failed on
  PR #48 on a test known to fail now and then: `<test>`, seen 3 times since 2026-12-20";
- red again, it goes to CI Fix like any failure (R21): the run is told what the record says of the test, may fix it there whoever's
  ticket it is, and spends an attempt. The red backstop (R20) counts it too, but never before the rerun;
- with that second red, a test no open ticket owns gets one (`SymphonyElixir.FailingTests.FixTicket`): one per test whichever pull request
  it fails on, shared by the tests that failed together. The pull request's ticket does not wait for it.

A test that fails now and then for the first time is not known to yet, so it goes to CI Fix with no rerun (R21). A run that finds
its cause fixes it. A run that changes nothing ends without a question, and the check then gets its one rerun on the same head
(R19b until its workflow run finishes, then R22): passing, the test is recorded as one that fails now and then and the ticket goes back
(R25); red again, a second CI Fix run follows, and one that changes nothing either is parked with its question.
From then on a failure with that test among those that failed is rerun first, on this ticket's pull request too.

A test may be fixed by another ticket's pull request than its own ticket. The Conductor of the ticket that owns it then reads who fixed it
(`failing_tests` in its facts), and can cancel or rewrite it. A ticket Symphony filed itself ends without a turn: when the pull request that fixed its tests
merges, Symphony cancels it with that reason, unless it has started.

A flake not seen for 14 days is forgotten: a repository runs its CI hundreds of times in that time, so one that still
fails now and then has been seen again. It is forgotten at once when the ticket that owns the test, or the one that fixed it, is done.

## Competing PRs

Two open PRs compete when they change a file in common. The watcher finds them in the read
described under [Where the facts come from](#where-the-facts-come-from): when two or more watched
PRs are open, or one conflicts or waits on its competitors, it lists the repository's open PRs and
their files once per tick. The landing order (`SymphonyElixir.LandingOrder`, below the table in
SPEC.md) puts the PRs that share files in line: `ahead` lists the competitors ahead of this one,
and `competing` every open PR sharing a file, with its ticket when the watcher watches it. A PR on a
hold or idle two hours drops out of both, and neither names a PR whose wait would close a cycle of
blocked-by links.

A conflict while a PR that shares its files is ahead in the landing order waits for that one to
land (R14a); a conflict back after its 3 fix runs while open PRs share its files waits on all of
them and steps behind them in the landing order, so none of them waits for it (R15). With nobody
competing, the same conflict goes to `Rework` (R15a, D16), where a run can change as much as the
conflict needs. None of them asks a person.

The wait is a visible dependency (`SymphonyElixir.PrWatch.Competitors`): auto-merge off in
`Merging`, a `Blocked` hold of the landing kind in place ("Waiting on TP-1 and PR #12 (Docs pass)
to land: they change the same files (SPEC.md)"), never a move, and a Linear blocked-by link from
each competitor's ticket that Linear doesn't have yet. A person's PR gets no link. The ticket's
record keeps the competitors under `links`, with whether Symphony added each link, and
`/api/v1/state` lists them under `watch.waits_on`. Linking logs `pr_watch.competitors_linked`.

Each read judges the wait before deciding. A competitor that lands stays linked, as history; one
that leaves the race (its PR closed, on a hold, idle two hours, or no longer sharing a file) is
unlinked when Symphony added the link, which logs `pr_watch.competitors_unlinked`. The hold clears
once no competitor is left, and the same read decides on the conflict: CI Fix, with the approvals
carried forward. The R15 wait restarts the conflict count. A person's `Unblock` clears the hold and
removes Symphony's links, and the ticket no longer waits on those PRs while they stay open.

## Replayed incidents and the skip-reason sweep

The tickets the old pollers parked until a person noticed (TP-896, TP-920/TP-892, TP-921/TP-891,
TP-886, TP-903, TP-917), two tickets racing for the same files (D14) and a check that keeps
failing (D15 (c)) are replayed as facts in `test/symphony_elixir/pr_watch/incidents_test.exs`, once
by polling only and once by GitHub's deliveries (`SymphonyElixir.PrWatchParity`). Both runs make
the same calls in the same order, and every ticket ends Done, in an action Symphony carries out, a
wait with an owner, a hold that clears by itself or a person's decision, with no person's move on
the way.

`mix pr_watch.sweep [--since 7d]` checks the table against the live log: it lists every `Skipping
dispatch` / `Not dispatching` line and `pr_watch.silent_wait` line in Symphony's log (and the
silent waits listed now), maps each to its rule, to a dispatch gate that is no PR case (`gate:
blocked by a ticket`, `gate: paused` and the like), or to `no rule`, and prints the count per rule,
then `no rule: N` and each line no rule covers. A `no rule` line is a case for a new table row.
`--log PATH` sweeps a saved log instead of this host's (`SymphonyElixir.PrWatch.Sweep`).
