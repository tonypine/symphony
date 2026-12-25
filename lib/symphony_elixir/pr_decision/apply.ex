defmodule SymphonyElixir.PrDecision.Apply do
  @moduledoc """
  Carries out the action `SymphonyElixir.PrDecision.decide/1` chose for a ticket: the PR and CI
  watcher's only writer (`docs/pr-ci-decisions.md`). Linear moves go through
  `SymphonyElixir.TransitionGuard`, holds through `SymphonyElixir.DecisionRequest` and the
  self-heal lane (`SymphonyElixir.SelfHeal`), and GitHub calls through `SymphonyElixir.AutoMerge`
  and `SymphonyElixir.GitHub.PullRequest`.

  It applies the upkeep actions (`SymphonyElixir.PrDecision.upkeep/1`) the same way, before the
  flow decision on the same read.

  Each action applied is recorded on the ticket as the watcher row's `rule.action`
  (`SymphonyElixir.RuleActions`): "PR watcher R22 reran the failed checks", with the action's reason.

  An action is applied once per head and rule in a stay in the phase: the stay's `applied` ledger
  holds what was done, so a repeated tick or a duplicate trigger never repeats a move, a rerun, an
  update-branch or a fix-ticket filing. A cancelled run's rerun (U2) is the exception: it is kept
  per cancellation instead (`SymphonyElixir.PrWatch.Attempts.new_cancellations/2`), so a second
  workflow cancelled on the head, or a rerun GitHub cancelled again, is rerun too. An action that
  fails is not recorded, so the next tick decides again from fresh facts. So is a rerun GitHub
  refuses because the workflow run is still going, which is the wrong moment rather than a failure:
  it is recorded as a wait on CI, with no warning.

  The actions:

    * `wait`, `dispatch` – nothing to do here: a wait is recorded with its reason, and the
      orchestrator dispatches a ticket whose decision is `dispatch` (or `land_agent`). A draft PR in
      `Merging` (R10) has auto-merge turned off while it waits; marking it ready arms it again (R30).
    * `rerun_failed` – reruns the failed jobs of the head's failed workflow runs, once per head
      (R22). The upkeep's U2 reruns the head's newly cancelled runs that are under
      `SymphonyElixir.PrDecision.max_cancel_reruns/0`, each cancellation once and with no attempt
      spent; with no new cancellation there is nothing to do, and R19 waits on CI for the rerun.
    * `ci_fix` – sends the ticket to CI Fix for a red head or a conflict, recording its origin, and
      records the fix as pending on the head (`SymphonyElixir.PrWatch.Attempts.pending/5`). It
      spends no attempt: the red or conflict count is spent when a CI Fix run that started after the
      decision ends, as the ticket's ledger says (`run.started`, `run.ended`), so a move whose run
      never started, or a run a restart or a usage limit cut short, spends nothing. In `Merging`
      auto-merge goes off first. In CI Fix itself the ticket stays and the orchestrator starts the
      run: while the fix is pending on the head, the decision is recorded as it is, the run still
      to start or to end. A ticket out of CI Fix with the fix still pending (moved back before its
      run ended) is sent again: the ledger of a stay never stands in for the run. A red head's fix
      context lists the earlier fix runs' failures (check, first error line, head), so the run knows
      what was tried.
    * `return_to_origin` – a green, conflict-free CI Fix ticket goes back where it came from, with
      the approval it carried.
    * `to_code_review` (a person pushed in `Merging`, D4) and `to_rework` (a conflict back after
      the conflict fix runs with nobody competing, D16) – auto-merge goes off, then the move, with
      the reason posted on the ticket. A PR closed without merging (R8, D5) goes to Rework the same
      way, with no question: the rework run opens a new PR from main, which the facts then follow.
    * `to_in_progress` – review comments still to address (R13, D8): auto-merge goes off, then the
      ticket goes back to In Progress on the same PR, where the run reads the comments the PR
      review poller keeps. In `Merging` only with auto-merge on, as the landing rows.
    * `update_branch` – the upkeep's U1 merges the base into the PR's branch, in any phase and
      whatever `pull_requests.auto_merge` says; a conflict GitHub reports shows on the next read.
      R20a does the same for a head that was red on the base too once the base is green, instead of
      a rerun and CI Fix; a head GitHub can't update loses that mark, so R22 and R21 follow.
    * `merge_now`, `arm`, `disarm` – the GitHub calls of a landing. A `merge_now` that merged closes
      the ticket out in the same step, as `close_ticket` does: Symphony made the merge, so the record
      holds Done at once, from Symphony's own write.
    * `land_agent` – says on the ticket that a landing agent takes the PR over; the orchestrator
      dispatches it.
    * `close_ticket` – a merged PR moves its ticket to Done, or to the waiting state when its started
      sub-issues are open, in every watched phase and whoever merged it.
    * `file_fix_ticket` – the red backstop (10 fix runs, or 3 in a row on the same failure): auto-merge
      off, then the self-heal lane files or reuses the fix ticket for the failing check and holds the
      ticket on it (D15 (c)). The outcome it hands the lane carries the same signature the streak
      compares (`SymphonyElixir.PrWatch.Attempts.cause/1`), and each fix run's failure and the red
      count as evidence. For a test known to fail now and then that failed again on its rerun (R19d), the ticket is the test's
      own, whichever pull request it fails on: the open one that owns it (`SymphonyElixir.FailingTests`), else one filed once.
    * `wait_for_competitors` – the PRs ahead in the landing order (R14a), or every competing PR
      once the conflict came back after its fix runs (R15): in `Merging` auto-merge goes off, then
      a `Blocked` hold of the landing kind, waiting on each competitor
      (`SymphonyElixir.PrWatch.Competitors`); no Linear blocker link is written. The ledger doesn't hold it back: a hold that
      cleared on the same head while the conflict stays waits again.
    * `decision` – a Needs Decision hold with its request, the ticket left in its phase: a ticket
      past In Progress with no PR (R6: attach it, Restart, or cancel), a PR on another base than the
      repo's (R7: put the base back, or accept the new base; `base_answer/3` reads the answer, and a
      "put back" retargets the PR once), a required check that never reported (R17: proceed without
      it for this PR, rerun, or fix the workflow in Rework; the answer is read back by
      `SymphonyElixir.PrWatch.Repo`, `unreported_answer/1`), and a PR whose only red check is one a
      person must clear (R18: allow the change, an option that unlocks the protected paths the PR
      changes for the ticket (`SymphonyElixir.PathUnlock`), or drop the change in Rework), and a run
      GitHub cancelled again after its reruns (R19a: keep retrying, or wait; `cancelled_answer/1`
      reads the answer back, and once a person chose to wait nothing more is asked on the head), and
      a check that failed for Symphony's own runner and is not run again (R19c: run it again, or leave
      it to the person; `runner_failure_answer/1`), asked once about each failed job.
      Answering an R17 or R18 Rework option moves the ticket there.

  The CI rows with `pull_requests.checks` off and the landing rows with auto-merge off are recorded
  as the decision without an action. A check red on the base too (R23) is a wait on CI: nothing to
  do until the base goes green.
  """

  import Kernel, except: [apply: 2]

  require Logger

  alias SymphonyElixir.{
    AuditLog,
    AutoMerge,
    ChecksHold,
    CiFix,
    DecisionMove,
    DecisionRequest,
    Decisions,
    FailingTests,
    MergeConfirmation,
    Notifications,
    PathUnlock,
    PrDecision,
    RuleActions,
    RunStore,
    SelfHeal,
    SubIssueWait,
    TicketJourney,
    TicketPullRequest,
    TicketSignals,
    TicketState,
    Tracker,
    TransitionGuard
  }

  alias SymphonyElixir.PrWatch.Competitors

  alias SymphonyElixir.GitHub.FailedLog
  alias SymphonyElixir.HumanActions.{PlainWords, Request}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PrDecision.{Action, Facts}
  alias SymphonyElixir.PrWatch.{Attempts, Fetch, RunnerFailures}

  @rework_state "Rework"
  @other_branch "another branch"
  @merging_state "Merging"
  @in_progress_state "In Progress"

  # The CI rows (`pull_requests.checks`).
  @ci_rules ["R17", "R19", "R19a", "R19b", "R19c", "R19d", "R20a", "R20", "R21", "R22", "U2"]
  # The landing rows, and a conflict in `Merging` (`pull_requests.auto_merge`).
  @landing_rules ["R3", "R29", "R30", "R31"]
  @conflict_rules ["R14", "R14a", "R15", "R15a"]
  # Kinds with nothing to apply.
  @no_op [:wait, :dispatch]
  # R7's options, and what each answer does (`base_answer/3`).
  @put_back "Put the base back"
  @accept_base "Accept the new base"
  # R17's options, and what each answer does to the head's wait (`unreported_answer/1`).
  @proceed "Proceed without it for this PR"
  @rerun "Rerun the checks"
  @fix_in_rework "Fix the workflow in Rework"
  # R19a's options, and what each answer does to the head's cancelled runs (`cancelled_answer/1`).
  @keep_retrying "Keep retrying"
  @wait "Wait"
  # R19c's options, and what each answer does to the jobs that failed for their runner (`runner_failure_answer/1`).
  @run_again "Run it again"
  @leave "Leave it to me"
  @most_title_length 120

  @typedoc "One action done in the stay: the head and rule it was for, its kind and when."
  @type entry :: %{head_sha: String.t() | nil, rule: String.t(), kind: Action.kind(), at: DateTime.t()}

  @typedoc """
  What the ticket's fix runs read: the red head's failure (`ci_failure`) and the conflict
  (`pr_conflict`), each as the CI Fix run's prompt renders it.
  """
  @type fix :: %{ci_failure: map() | nil, pr_conflict: map() | nil}

  @typedoc """
  What applying needs: the repo and its settings, the ticket as Linear read it, the watcher's read
  of its PR (nil without one), the facts decided on, the attempts, this stay's ledger, the fix
  context, the clock, the ticket's recorded decisions (`decisions`, optional: R17 counts the earlier
  answers to its question), the competitors it recorded (`links`, `SymphonyElixir.PrWatch.Competitors`),
  and the injectable `opts` (`:tracker`, `:github`, `:run_store`, `:self_heal`, `:fixer`,
  `:gh_runner`).
  """
  @type ctx :: %{
          required(:repo_key) => String.t(),
          required(:settings) => map(),
          required(:issue) => Issue.t(),
          required(:read) => map() | nil,
          required(:facts) => Facts.t(),
          required(:attempts) => Attempts.t(),
          required(:applied) => [entry()],
          required(:fix) => fix(),
          required(:now) => DateTime.t(),
          required(:opts) => keyword(),
          optional(:decisions) => [map()],
          optional(:links) => [Competitors.link()]
        }

  @typedoc """
  What applying did: the action as recorded (a filed fix ticket names itself in the reason), the
  attempts, the ledger and the fix context to keep, and the outcome: `:applied`, `:recorded` (nothing
  to do, already done, or a row this ticket doesn't apply), or `{:error, reason}`, which keeps the
  attempts, ledger, fix context and links the tick began with. `moved_to` is the phase a move put the ticket
  in, which starts a new stay even when the next read already finds it back where it was.
  """
  @type result :: %{
          action: Action.t(),
          attempts: Attempts.t(),
          applied: [entry()],
          fix: fix(),
          links: [Competitors.link()],
          moved_to: Facts.phase() | nil,
          outcome: :applied | :recorded | {:error, term()}
        }

  @doc "Applies `action` (see the moduledoc) and returns what to record."
  @spec apply(Action.t(), ctx()) :: result()
  def apply(%Action{} = action, ctx) do
    cond do
      not owned?(action, ctx) -> recorded(action, ctx)
      no_op?(action, ctx) -> recorded(action, ctx)
      fix_pending?(action, ctx) -> recorded(action, ctx)
      done = already_done(action, ctx) -> recorded(done, ctx)
      true -> action |> perform(ctx) |> finish(action, ctx)
    end
  end

  @doc "Whether `rule` was applied to `head` in the stay the ledger covers."
  @spec applied?([entry()] | ctx(), String.t(), String.t() | nil) :: boolean()
  def applied?(ledger, rule, head) when is_list(ledger), do: Enum.any?(ledger, &(&1.rule == rule and &1.head_sha == head))

  defp applied?(ctx, rule), do: applied?(ctx.applied, rule, head(ctx))

  # What applying would only repeat, as it is recorded instead; nil when there is something to do. A
  # wait on competitors may come back on the same head, and U2 is kept per cancellation: with none
  # new, the rerun it sent is still to report. Once a person chose to wait, R19a asks nothing more.
  defp already_done(%Action{kind: :wait_for_competitors}, _ctx), do: nil

  # A fix is done when its run ends, not when the ticket moved: pending in CI Fix it is recorded
  # before here (`fix_pending?/2`), and anywhere else it is sent again.
  defp already_done(%Action{kind: :ci_fix}, _ctx), do: nil
  defp already_done(%Action{rule: "U2"} = action, ctx), do: if(cancels_due(ctx) == [], do: action)

  defp already_done(%Action{rule: "R19a"} = action, ctx) do
    if waiting_by_choice?(ctx), do: chose_to_wait(ctx), else: applied_action(action, ctx)
  end

  # The ledger knows the head only, and a job that ran again and failed for its runner too is asked about anew.
  defp already_done(%Action{rule: "R19c"} = action, ctx) do
    cond do
      RunnerFailures.left?(not_rerun_jobs(ctx)) -> left_to_person(ctx)
      Attempts.asks_about_runner?(ctx.attempts, ctx.read) -> action
      true -> nil
    end
  end

  defp already_done(action, ctx), do: applied_action(action, ctx)

  defp applied_action(action, ctx), do: if(applied?(ctx, action.rule), do: action)

  defp cancels_due(ctx), do: Attempts.cancels_due(ctx.attempts, ctx.read, PrDecision.max_cancel_reruns())

  defp waiting_by_choice?(ctx), do: match?(%{cancels: %{answer: :wait}}, Attempts.normalize(ctx.attempts))

  defp chose_to_wait(ctx) do
    Action.new!("R19a", :wait,
      reason: "A person chose to wait on #{cancelled_checks(ctx)}, which GitHub keeps cancelling on #{pr_name(ctx)}",
      owner: :person,
      clears_when: "a person reruns the check or new changes are pushed"
    )
  end

  defp left_to_person(ctx) do
    Action.new!("R19c", :wait,
      reason: "A person takes care of #{runner_failed_checks(ctx)} on #{pr_name(ctx)}, which failed for the runner, not for the code: Symphony runs nothing again",
      owner: :person,
      clears_when: "a person runs the job again on GitHub or new changes are pushed"
    )
  end

  # In CI Fix, a fix already pending on the head waits for its run: the orchestrator starts it, and its
  # end spends the attempt.
  defp fix_pending?(%Action{kind: :ci_fix, args: %{cause: cause}}, %{facts: %{phase: :ci_fix}} = ctx), do: Attempts.pending?(ctx.attempts, head(ctx), cause)
  defp fix_pending?(_action, _ctx), do: false

  defp owned?(%Action{rule: "R13"}, %{facts: %{phase: :merging}} = ctx), do: AutoMerge.enabled?(ctx.settings)
  defp owned?(%Action{rule: "R18"}, %{facts: %{phase: :merging}} = ctx), do: AutoMerge.enabled?(ctx.settings)
  defp owned?(%Action{rule: "R18"}, ctx), do: ci_enabled?(ctx.settings)
  defp owned?(%Action{rule: rule}, ctx) when rule in @ci_rules, do: ci_enabled?(ctx.settings)
  defp owned?(%Action{rule: rule}, ctx) when rule in @landing_rules, do: AutoMerge.enabled?(ctx.settings)
  defp owned?(%Action{rule: rule}, %{facts: %{phase: :merging}} = ctx) when rule in @conflict_rules, do: AutoMerge.enabled?(ctx.settings)
  defp owned?(_action, _ctx), do: true

  defp ci_enabled?(settings), do: settings.ci.enabled == true

  # A wait or a dispatch has nothing to do, but a draft `Merging` PR (R10) has auto-merge turned off
  # while it waits for a person, so it doesn't merge as a draft's checks pass.
  defp no_op?(%Action{rule: "R10"}, %{facts: %{phase: :merging, auto_merge: :armed}} = ctx), do: not AutoMerge.enabled?(ctx.settings)
  defp no_op?(action, _ctx), do: action.kind in @no_op

  defp recorded(action, ctx) do
    %{action: action, attempts: ctx.attempts, applied: ctx.applied, fix: ctx.fix, links: links(ctx), moved_to: nil, outcome: :recorded}
  end

  defp finish({:ok, changes}, action, ctx) do
    entry = %{head_sha: head(ctx), rule: action.rule, kind: action.kind, at: ctx.now}
    applied = Map.get(changes, :action, action)
    record_rule_action(Map.get(changes, :rule_action, RuleActions.watcher_action(action.kind)), action, applied, ctx)

    %{
      action: Map.get(changes, :action, action),
      attempts: Map.get(changes, :attempts, ctx.attempts),
      applied: ctx.applied ++ [entry],
      fix: Map.get(changes, :fix, ctx.fix),
      links: Map.get(changes, :links, links(ctx)),
      moved_to: Map.get(changes, :moved_to),
      outcome: :applied
    }
  end

  # GitHub said the run is still going, though the read saw nothing unfinished: a job it hadn't
  # created yet. Nothing was done and nothing failed, so the next read decides again.
  defp finish({:run_in_progress, run_id}, action, ctx) do
    Logger.info("PR watch waits for workflow run #{run_id} to finish before #{action.rule} issue_id=#{ctx.issue.id} issue_identifier=#{ctx.issue.identifier} pr_url=#{pr_url(ctx)}")

    reason = "A failed check's workflow run is still going on #{pr_name(ctx)}: Symphony reruns it once it finishes"
    recorded(Action.new!(action.rule, :wait, reason: reason, owner: :ci, clears_when: "the workflow run finishes"), ctx)
  end

  defp finish({:error, reason}, action, ctx) do
    Logger.warning(
      "PR watch could not apply #{action.rule} #{action.kind} issue_id=#{ctx.issue.id} issue_identifier=#{ctx.issue.identifier} " <>
        "pr_url=#{pr_url(ctx)} reason=#{inspect(reason)}"
    )

    %{recorded(action, ctx) | outcome: {:error, reason}}
  end

  # The action's `rule.action`: what it did, or nothing when an outcome did nothing of its own (a
  # fix ticket the self-heal lane filed, which records its own, a red backstop with nothing to do, or
  # a wait on competitors, whose pause records its own).
  defp record_rule_action(nil, _action, _applied, _ctx), do: :ok

  defp record_rule_action(rule_action, action, applied, ctx),
    do: RuleActions.record(ctx.repo_key, ctx.issue.id, RuleActions.watcher_rule(action.rule), rule_action, applied.reason, head: head(ctx), at: ctx.now)

  # The actions.

  # Only the runs whose cancellation is new and under the bound: a cancelled run is rerun once per
  # cancellation, and spends no attempt.
  defp perform(%Action{kind: :rerun_failed, rule: "U2"} = action, ctx) do
    due = cancels_due(ctx)
    run_ids = run_ids(due)

    with :ok <- rerun(run_ids, ctx) do
      Logger.info("PR watch reran the cancelled checks of #{label(ctx)} rule=#{action.rule} pr_url=#{pr_url(ctx)} head_sha=#{head(ctx)} run_ids=#{Enum.join(run_ids, ",")}")
      {:ok, %{attempts: Attempts.cancel_rerun(ctx.attempts, head(ctx), due)}}
    end
  end

  defp perform(%Action{kind: :rerun_failed} = action, ctx) do
    run_ids = ctx |> failed_checks() |> run_ids()

    with :ok <- rerun(run_ids, ctx) do
      checks = ctx |> failed_checks() |> Enum.map(& &1.name)
      Logger.info("PR watch reran the failed checks of #{label(ctx)} rule=#{action.rule} pr_url=#{pr_url(ctx)} head_sha=#{head(ctx)} run_ids=#{Enum.join(run_ids, ",")}")
      {:ok, %{attempts: Attempts.rerun(ctx.attempts, head(ctx), checks)}}
    end
  end

  defp perform(%Action{kind: :ci_fix, args: %{cause: cause, origin: origin}} = action, ctx) do
    with {:ok, changes} <- send_fix(origin, cause, ctx) do
      record_fix_dispatch(action, cause, origin, ctx)
      {:ok, changes}
    end
  end

  defp perform(%Action{kind: :return_to_origin, args: %{origin: origin}}, ctx) do
    origin_state = state_name(origin, ctx.settings)

    with :ok <- move(:ci_fix_mechanical, %{target: origin_state}, ctx) do
      CiFix.carry_verdict(ctx.repo_key, ctx.issue.id, origin_state, head(ctx), ctx.settings)
      _ = CiFix.record_origin(ctx.repo_key, ctx.issue.id, nil, store_opts(ctx))
      CiFix.record_verdict(ctx.repo_key, ctx.issue.id, "mechanical", %{to: origin_state, carried: true, head: head(ctx), reason: "green_and_conflict_free"})
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "ci fix return", %{to: origin_state, kind: :ci_fix, head: head(ctx), move: true})
      {:ok, %{moved_to: origin}}
    end
  end

  defp perform(%Action{kind: :to_code_review} = action, ctx) do
    with :ok <- disarm_if_armed(ctx, :person_push),
         :ok <- move(:person_push, %{}, ctx) do
      comment(ctx, "#{action.reason}: Symphony moved this ticket back to #{ctx.settings.tracker.code_review_state} so the new head is reviewed again.")
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "review verdict", %{outcome: "person_push", to: ctx.settings.tracker.code_review_state})
      {:ok, %{moved_to: :code_review}}
    end
  end

  defp perform(%Action{rule: "R10"}, ctx) do
    with :ok <- disarm_if_armed(ctx, :draft), do: {:ok, %{}}
  end

  # A PR closed without merging (D5): Rework, where the run opens a new PR from main. A closed PR
  # can't merge, so a failure to turn its auto-merge off doesn't hold the move back.
  defp perform(%Action{kind: :to_rework, rule: "R8"} = action, ctx) do
    disarm_closed(ctx)

    with :ok <- move(:pr_closed, %{}, ctx) do
      TicketPullRequest.mark_finished(ctx.repo_key, pr_url(ctx), "closed")
      comment(ctx, "Symphony moved this ticket to #{@rework_state}: #{action.reason}. A rework run opens a new pull request from main.")
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "review verdict", %{outcome: "pr_closed", to: @rework_state, reason: action.reason})
      {:ok, %{moved_to: :rework}}
    end
  end

  defp perform(%Action{kind: :to_rework} = action, ctx) do
    with :ok <- disarm_if_armed(ctx, :conflict),
         :ok <- move(:conflict_rework, %{}, ctx) do
      comment(ctx, "Symphony moved this ticket to #{@rework_state}: #{action.reason}. A rework run resolves the conflict on the same pull request.")
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "review verdict", %{outcome: "conflict", to: @rework_state, reason: action.reason})
      {:ok, %{moved_to: :rework}}
    end
  end

  # The plan holds the merge (R9a): auto-merge goes off first, so GitHub cannot land the head while
  # the ticket moves, then Rework, where a run codes the plan as it is now on the same pull request.
  defp perform(%Action{kind: :hold_merge} = action, ctx) do
    with :ok <- disarm_if_armed(ctx, :merge_held),
         :ok <- move(:merge_held, %{}, ctx) do
      comment(ctx, "Symphony moved this ticket to #{@rework_state}: #{action.reason}. A rework run works from the plan as it is now, on the same pull request.")
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "review verdict", %{outcome: "merge_held", to: @rework_state, reason: action.reason})
      {:ok, %{moved_to: :rework}}
    end
  end

  defp perform(%Action{kind: :to_in_progress} = action, ctx) do
    with :ok <- disarm_if_armed(ctx, :review_comments),
         :ok <- move(:review_rework, %{target: @in_progress_state}, ctx) do
      comment(ctx, "Symphony moved this ticket back to #{@in_progress_state}: #{action.reason}. The run addresses them on the same pull request.")
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "review verdict", %{outcome: "review_comments", to: @in_progress_state})
      {:ok, %{moved_to: :in_progress}}
    end
  end

  # The base's fix taken in on a head held red on the base too (R20a): CI runs on the head the update
  # makes. A head GitHub can't update (up to date already, or refused) loses its mark, so the next
  # read reruns its red checks and sends it to CI Fix as for any failure.
  defp perform(%Action{kind: :update_branch, rule: "R20a"} = action, ctx) do
    case AutoMerge.update_branch(ctx.read, github_opts(ctx)) do
      :ok ->
        {:ok, %{attempts: Attempts.updated_from(ctx.attempts, head(ctx))}}

      {:error, :conflict} ->
        {:ok, %{}}

      {:error, reason} ->
        Logger.info("PR watch could not update #{label(ctx)} from the base; its red checks follow R22 rule=#{action.rule} pr_url=#{pr_url(ctx)} reason=#{inspect(reason)}")
        reason = "GitHub did not update #{pr_name(ctx)} from the base branch: its failed checks are rerun once before CI Fix"
        {:ok, %{attempts: Attempts.base_taken(ctx.attempts), rule_action: nil, action: Action.new!("R20a", :wait, reason: reason, owner: :ci, clears_when: "the rerun reports")}}
    end
  end

  defp perform(%Action{kind: :update_branch}, ctx) do
    case AutoMerge.update_branch(ctx.read, github_opts(ctx)) do
      :ok -> {:ok, %{attempts: Attempts.updated_from(ctx.attempts, head(ctx))}}
      # GitHub couldn't merge the base branch in: the next read shows the PR conflicting.
      {:error, :conflict} -> {:ok, %{}}
      {:error, reason} -> {:error, reason}
    end
  end

  # Symphony made the merge, so it knows the outcome first: the ticket is closed out in the same
  # step, and the record holds Done from Symphony's own write. A close-out that fails leaves it
  # to R2 on the next read, as for a PR merged by anyone else.
  defp perform(%Action{kind: :merge_now}, ctx) do
    with :ok <- AutoMerge.merge(ctx.read, github_opts(ctx)) do
      Logger.info("PR watch squash-merged #{label(ctx)} pr_url=#{pr_url(ctx)} head_sha=#{head(ctx)}")

      with {:error, reason} <- perform(Action.new!("R2", :close_ticket, reason: "#{pr_name(ctx)} was merged"), ctx) do
        Logger.warning("PR watch merged #{label(ctx)} but could not close it out; R2 follows reason=#{inspect(reason)}")
      end

      {:ok, %{}}
    end
  end

  defp perform(%Action{kind: :arm}, ctx) do
    case AutoMerge.arm(ctx.read, github_opts(ctx)) do
      :ok ->
        Logger.info("PR watch turned GitHub auto-merge on for #{label(ctx)} pr_url=#{pr_url(ctx)} head_sha=#{head(ctx)}")
        {:ok, %{}}

      # The head moved under the call: the next tick reads the new head and decides again.
      {:error, :head_moved} = error ->
        error

      # GitHub refuses auto-merge here (the PR can already merge, no branch protection, the repo
      # doesn't allow it): the PR lands by `merge_now` once it is green, or by a landing agent once
      # branch protection held it past the merge wait.
      {:error, reason} ->
        Logger.info("PR watch: GitHub refused auto-merge for #{label(ctx)}; it lands without it pr_url=#{pr_url(ctx)} reason=#{inspect(reason)}")
        {:ok, %{}}
    end
  end

  defp perform(%Action{kind: :disarm}, ctx) do
    with :ok <- disarm(ctx, :left_merging) do
      state = ctx.issue.state
      comment(ctx, AutoMerge.exit_comment(pr_url(ctx), state))
      {:ok, %{}}
    end
  end

  defp perform(%Action{kind: :land_agent} = action, ctx) do
    comment(ctx, AutoMerge.fallback_comment(pr_url(ctx), action.reason))
    {:ok, %{}}
  end

  defp perform(%Action{kind: :close_ticket}, ctx) do
    case close_ticket(ctx) do
      :ok ->
        TicketPullRequest.mark_finished(ctx.repo_key, pr_url(ctx), "merged")
        {:ok, %{}}

      # The pull request merged anyway (by hand on GitHub) while the plan has open checks: the ticket
      # stays out of Done, and the person decides through the one decision path.
      {:error, {:move_failed, _signal, {:open_checks, ids}}} ->
        TicketPullRequest.mark_finished(ctx.repo_key, pr_url(ctx), "merged")
        ask_merged_open(ids, ctx)

      {:error, _reason} = error ->
        error
    end
  end

  defp perform(%Action{kind: :file_fix_ticket} = action, ctx) do
    with :ok <- disarm_if_armed(ctx, :ci_failure) do
      heal(action, ctx)
    end
  end

  defp perform(%Action{kind: :wait_for_competitors, args: %{prs: prs, step_behind: step_behind}}, ctx) do
    opts = [repo_key: ctx.repo_key, now: ctx.now, links: links(ctx), tracker: tracker(ctx), store: store(ctx)]

    with :ok <- disarm_in_merging(ctx, :conflict),
         {:ok, links} <- Competitors.wait(ctx.issue, prs, step_behind, opts) do
      # The wait comes back on every read while it lasts: the blocked-by pause it sets records the
      # rule's `paused` action once, when a reason is new, so the wait records none of its own.
      {:ok, %{links: links, rule_action: nil}}
    end
  end

  defp perform(%Action{kind: :decision, rule: "R6"}, ctx) do
    with :ok <- ask(missing_pr_request(ctx), "pr_missing", ctx, nil), do: {:ok, %{}}
  end

  defp perform(%Action{kind: :decision, rule: "R7"}, %{read: %{base_answer: :put_back}} = ctx), do: put_base_back(ctx)

  defp perform(%Action{kind: :decision, rule: "R7"}, ctx) do
    with :ok <- ask(base_request(ctx), "base_changed", ctx, nil), do: {:ok, %{}}
  end

  defp perform(%Action{kind: :decision, rule: "R17"}, ctx) do
    request = unreported_request(ctx)

    with :ok <- ask(request, "required_check_missing", ctx) do
      prior = Enum.count(Map.get(ctx, :decisions, []), &same_title?(&1, request.title))
      {:ok, %{attempts: Attempts.asked(ctx.attempts, head(ctx), request.title, prior)}}
    end
  end

  defp perform(%Action{kind: :decision, rule: "R19a"}, ctx) do
    request = cancelled_request(ctx)

    with :ok <- ask(request, "check_cancelled", ctx, nil) do
      prior = Enum.count(Map.get(ctx, :decisions, []), &same_title?(&1, request.title))
      {:ok, %{attempts: Attempts.cancel_asked(ctx.attempts, head(ctx), request.title, prior)}}
    end
  end

  defp perform(%Action{kind: :decision, rule: "R19c"}, ctx) do
    request = runner_failure_request(ctx)

    with :ok <- ask(request, "runner_failure", ctx, nil) do
      prior = Enum.count(Map.get(ctx, :decisions, []), &same_title?(&1, request.title))
      {:ok, %{attempts: Attempts.runner_asked(ctx.attempts, ctx.read, request.title, prior)}}
    end
  end

  # R18 offers to unlock the protected paths the PR changes, as the PR watch read them
  # (`SymphonyElixir.ProtectedPathsGate.changed_entries/2`). A read without them waits for the next
  # tick rather than asking a question whose Allow would unlock nothing.
  defp perform(%Action{kind: :decision}, ctx) do
    with {:ok, paths} <- changed_protected_paths(ctx),
         :ok <- disarm_if_armed(ctx, :protected_paths),
         :ok <- ask(protected_paths_request(ctx, paths), "protected_paths", ctx) do
      {:ok, %{}}
    end
  end

  defp changed_protected_paths(ctx) do
    case read_field(ctx, :protected_paths) do
      [_path | _more] = paths -> {:ok, paths}
      _unread -> {:error, :protected_paths_unread}
    end
  end

  defp send_fix(origin, cause, ctx) do
    with {:ok, fix} <- fix_context(cause, ctx),
         :ok <- disarm_in_merging(ctx, cause),
         :ok <- enter_ci_fix(origin, ctx) do
      attempts = Attempts.pending(ctx.attempts, head(ctx), cause, evidence(cause, fix, ctx), ctx.now)
      {:ok, %{attempts: attempts, fix: fix, moved_to: :ci_fix}}
    end
  end

  # Rerunning a head whose failed checks carry no run id has nothing to call; the rerun counts as
  # done, so the next red read takes the head to CI Fix.
  defp rerun([], _ctx), do: :ok

  defp rerun(run_ids, ctx) do
    github = Keyword.get(ctx.opts, :github, SymphonyElixir.GitHub.PullRequest)

    Enum.reduce_while(run_ids, :ok, fn run_id, :ok ->
      case github.rerun_failed(run_id, gh_opts(ctx)) do
        :ok -> {:cont, :ok}
        {:error, reason} -> {:halt, rerun_refused(run_id, reason)}
      end
    end)
  end

  defp rerun_refused(run_id, {:gh_failed, _args, _status, output} = reason) when is_binary(output) do
    if output =~ "already running", do: {:run_in_progress, run_id}, else: {:error, {:rerun_failed, run_id, reason}}
  end

  defp rerun_refused(run_id, reason), do: {:error, {:rerun_failed, run_id, reason}}

  # What the CI Fix run reads: the failed checks with their log for a red head, the conflict for a
  # conflicting one. The read already carries the log when it read it this tick.
  defp fix_context(:red, ctx) do
    with {:ok, %{excerpt: excerpt, error: error}} <- failed_log(ctx) do
      failure = %{
        commit_sha: head(ctx),
        head_ref_name: read_field(ctx, :head_ref),
        is_cross_repository: false,
        head_repository: nil,
        failed_checks: failures(ctx),
        log_excerpt: excerpt,
        first_error: error,
        earlier_failures: ctx.attempts.fix_failures,
        known_tests: known_tests(ctx),
        approved: ctx.facts.phase == :merging or ctx.facts.origin == :merging
      }

      {:ok, %{ctx.fix | ci_failure: failure}}
    end
  end

  defp fix_context(:conflict, ctx) do
    attempt = ctx.attempts.conflict + 1

    conflict = %{
      pr_url: pr_url(ctx),
      pr_title: read_field(ctx, :pr_title),
      pr_number: ctx.facts.pr_number,
      head_ref: read_field(ctx, :head_ref),
      head_sha: head(ctx),
      base_ref: read_field(ctx, :base_ref),
      base_sha: read_field(ctx, :base_sha),
      mergeable: "CONFLICTING",
      merge_state_status: "DIRTY",
      conflict_key: "#{head(ctx)}|#{read_field(ctx, :base_sha) || read_field(ctx, :base_ref)}",
      observed_at: ctx.now,
      retry_count: attempt,
      max_retries: PrDecision.max_conflict_attempts(),
      approved: ctx.facts.phase == :merging or ctx.facts.origin == :merging
    }

    {:ok, %{ctx.fix | pr_conflict: conflict}}
  end

  # What the repository knows of the tests that failed: the ticket filed for one, who fixed it already.
  defp known_tests(ctx) do
    names = for %{name: name} <- Map.get(head_failure(ctx) || %{}, :tests, []), do: name
    FailingTests.fix_run_lines(ctx.repo_key, names, ctx.issue.identifier || ctx.issue.id, [now: ctx.now] ++ Keyword.take(ctx.opts, [:run_store, :terminal_states]))
  end

  defp failed_log(ctx) do
    case read_field(ctx, :failed_log) do
      %{excerpt: _excerpt, error: _error} = log -> {:ok, log}
      _none -> FailedLog.read(FailedLog.job_ids(failures(ctx)), ctx.settings.ci.log_excerpt_lines, github_opts(ctx))
    end
  end

  # What the red run spends as evidence once it ends: the head's signature the streak reads
  # (`read.failure`), so the next head compares like with like; without one, the log the run reads.
  defp evidence(:red, %{ci_failure: failure}, ctx) do
    head_failure(ctx) || %{check: ctx.facts.failing_check || "a check", error: failure.first_error, head_sha: head(ctx)}
  end

  defp evidence(:conflict, _fix, _ctx), do: nil

  # From a watched phase the ticket enters the lane, its origin recorded first so the repair has
  # somewhere to return; already in CI Fix, it stays and the next run takes the fix.
  defp enter_ci_fix(_origin, %{facts: %{phase: :ci_fix}}), do: :ok

  defp enter_ci_fix(origin, ctx) do
    {:ok, signal, origin_state} = CiFix.entry(state_name(origin, ctx.settings), ctx.settings)

    case CiFix.record_origin(ctx.repo_key, ctx.issue.id, origin_state, store_opts(ctx)) do
      :ok -> move(signal, %{}, ctx)
      {:error, reason} -> {:error, {:ci_fix_origin_failed, reason}}
    end
  end

  defp record_fix_dispatch(action, cause, origin, ctx) do
    target = CiFix.state(ctx.settings)
    origin_state = state_name(origin, ctx.settings)
    CiFix.record_verdict(ctx.repo_key, ctx.issue.id, "mechanical", %{to: target, origin: origin_state, reason: fix_reason(cause)})
    Logger.info("PR watch sent #{label(ctx)} to #{target}: #{action.reason} rule=#{action.rule} pr_url=#{pr_url(ctx)} head_sha=#{head(ctx)}")

    if cause == :red do
      Notifications.emit_event(:ci_failed, %{
        issue_id: ctx.issue.id,
        issue_identifier: ctx.issue.identifier,
        issue_url: ctx.issue.url,
        pr_url: pr_url(ctx),
        pr_title: read_field(ctx, :pr_title),
        state: target,
        reason: "CI failed; dispatching agent",
        metadata: %{source: "pr_watch", commit_sha: head(ctx), retry_count: ctx.attempts.red + 1, failed_checks: Enum.map(failures(ctx), &Map.take(&1, [:name, :run_id, :conclusion]))}
      })
    end
  end

  defp fix_reason(:red), do: "ci_failure"
  defp fix_reason(:conflict), do: "merge_conflict"

  # The red backstop (D15 (c)): the self-heal lane files or reuses one fix ticket for the failing
  # check in the repo whose CI fails, links it as a blocker and holds the ticket on it. The same
  # failure after a fix landed is the lane's own escalation to a person.
  defp heal(%Action{rule: "R19d"} = action, ctx), do: heal_flaky_test(action, ctx)

  defp heal(action, ctx) do
    check = Map.get(action.args, :check) || ctx.facts.failing_check || "a check"
    self_heal = Keyword.get(ctx.opts, :self_heal, SelfHeal)
    outcome = backstop_outcome(check, ctx)

    case self_heal.heal(ctx.issue, heal_opts(ctx, outcome)) do
      :filed ->
        identifier = fix_ticket(ctx)
        log_fix_ticket(:filed, check, identifier, ctx)
        reason = "CI keeps failing: waiting on #{identifier || "a fix ticket"}, a fix ticket for the `#{check}` check"
        args = Map.put(action.args, :fix_ticket, identifier)
        # The lane records the filing itself (`SymphonyElixir.SelfHeal`): one event per fix ticket.
        {:ok, %{attempts: Attempts.filed(ctx.attempts, identifier), action: %{action | reason: reason, args: args}, rule_action: nil}}

      :escalated ->
        log_fix_ticket(:escalated, check, nil, ctx)

        {:ok, %{action: %{action | reason: "CI keeps failing on the `#{check}` check after its fix ticket landed: a person decides", owner: :person}, rule_action: "asked"}}

      :retry ->
        {:ok, %{attempts: Attempts.restart_red(ctx.attempts), rule_action: nil}}

      :held ->
        {:ok, %{rule_action: nil}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # R19d: the ticket waits on the one that fixes the test, and once that is over its branch is updated from the base.
  defp heal_flaky_test(%{args: %{flake: %{tests: [test | _more] = tests} = flake}} = action, ctx) do
    check = Map.get(action.args, :check) || "a check"
    self_heal = Keyword.get(ctx.opts, :self_heal, SelfHeal)

    case self_heal.heal(ctx.issue, heal_opts(ctx, flaky_test_outcome(check, flake, ctx))) do
      :filed ->
        identifier = fix_ticket(ctx)
        log_fix_ticket(:filed, check, identifier, ctx)
        if identifier, do: FailingTests.filed(ctx.repo_key, [%{name: test}], identifier, [now: ctx.now] ++ Keyword.take(ctx.opts, [:run_store, :terminal_states]))
        reason = "CI failed again on #{pr_name(ctx)} on #{flake.words}: waiting on #{identifier || "a ticket"}, which fixes the test, with no CI Fix"
        args = %{check: check, tests: tests, fix_ticket: identifier}
        attempts = Attempts.waits_for_test(ctx.attempts, head(ctx), test, identifier)
        {:ok, %{attempts: attempts, action: %{action | reason: reason, args: args}, rule_action: nil}}

      {:error, reason} ->
        {:error, reason}
    end
  end

  # What the self-heal lane is handed for a test known to fail now and then: the test is broken, not the pull request.
  defp flaky_test_outcome(check, %{tests: [test | _more]} = flake, ctx) do
    outcome = %{
      cause: {:flaky_test, test},
      reason: "The `#{check}` check failed twice on #{pr_name(ctx)} on #{flake.words}",
      findings: List.wrap(head_failure(ctx) && finding(head_failure(ctx))),
      pr_url: pr_url(ctx),
      head_sha: head(ctx)
    }

    if flake.ticket, do: Map.put(outcome, :covered_by, flake.ticket), else: outcome
  end

  defp log_fix_ticket(outcome, check, identifier, ctx) do
    Logger.info(
      "pr_watch.ci_fix_ticket issue_id=#{ctx.issue.id} issue_identifier=#{ctx.issue.identifier} outcome=#{outcome} " <>
        "component=ci:#{check} fix_ticket=#{identifier || "none"} red_attempts=#{ctx.facts.red_attempts} " <>
        "same_failure_streak=#{ctx.facts.same_failure_streak} pr_url=#{pr_url(ctx)} head_sha=#{head(ctx)}"
    )
  end

  @doc """
  The outcome the red backstop hands the self-heal lane for `check`: its cause is the head's failure
  (`SymphonyElixir.PrWatch.Attempts.cause/1`), so the lane's signature is the streak's, and its
  evidence names each fix run's failing check, first error line and head, and the red count.
  """
  @spec backstop_outcome(String.t(), ctx()) :: map()
  def backstop_outcome(check, ctx) do
    error = (head_failure(ctx) || List.last(ctx.facts.fix_failures) || %{error: ""}).error
    runs = "#{ctx.facts.red_attempts} of #{ctx.facts.max_red_attempts} CI Fix runs"
    streak = if ctx.facts.same_failure_streak > 1, do: ", the last #{ctx.facts.same_failure_streak} in a row with the same failure", else: ""

    %{
      cause: Attempts.cause(%{check: check, error: error}),
      reason: "CI keeps failing: the `#{check}` check is still red on #{pr_name(ctx)} after #{runs}#{streak}",
      findings: Enum.map(ctx.facts.fix_failures, &finding/1),
      pr_url: pr_url(ctx),
      head_sha: head(ctx)
    }
  end

  defp finding(%{head_sha: head} = failure) when is_binary(head), do: "#{failure.check} at #{String.slice(head, 0, 7)}: #{failure.error}"
  defp finding(failure), do: "#{failure.check}: #{failure.error}"

  # The current head's failure, as the read gave it.
  defp head_failure(ctx) do
    head = head(ctx)

    case read_field(ctx, :failure) do
      %{head_sha: ^head} = failure when is_binary(head) -> failure
      _none -> nil
    end
  end

  defp heal_opts(ctx, outcome) do
    [outcome: outcome, attempts: ctx.facts.red_attempts, repo_key: ctx.repo_key]
    |> Keyword.merge(Keyword.take(ctx.opts, [:tracker, :fixer, :symphony_repo_key, :terminal_states]))
    |> Keyword.put(:store, store(ctx))
  end

  defp fix_ticket(ctx) do
    case store(ctx).get_ticket_state(ctx.issue.id) do
      %{} = record -> record |> TicketState.self_heal() |> then(&(&1 && &1.fix_ticket))
      _none -> nil
    end
  end

  defp close_ticket(ctx) do
    if SubIssueWait.wait_on_merge?(ctx.issue, ctx.settings.tracker.terminal_states, ctx.settings) do
      SubIssueWait.wait_on_merge(ctx.issue, ctx.settings, tracker(ctx))
    else
      with :ok <- move(close_signal(ctx.facts.phase), %{}, ctx) do
        TicketSignals.record(ctx.repo_key, ctx.issue.id, "merge settled", %{to: "Done"})
      end
    end
  end

  defp close_signal(:merging), do: :landing_done
  defp close_signal(_phase), do: :pr_merged

  # Auto-merge.

  defp disarm_in_merging(%{facts: %{phase: :merging}} = ctx, why), do: disarm_if_armed(ctx, why)
  defp disarm_in_merging(_ctx, _why), do: :ok

  defp disarm_if_armed(%{facts: %{auto_merge: :armed}} = ctx, why) do
    with :ok <- disarm(ctx, why) do
      comment(ctx, disarm_comment(why, ctx))
    end
  end

  defp disarm_if_armed(_ctx, _why), do: :ok

  defp disarm(ctx, why) do
    case AutoMerge.disarm(ctx.read, github_opts(ctx)) do
      :ok ->
        Logger.info("PR watch turned GitHub auto-merge off for #{label(ctx)} reason=#{why} pr_url=#{pr_url(ctx)} head_sha=#{head(ctx)}")
        audit_disarm(ctx, why)

      {:error, reason} ->
        {:error, {:disable_auto_merge_failed, reason}}
    end
  end

  defp audit_disarm(ctx, why) do
    %{
      event_type: "auto_merge_disabled",
      repo_key: ctx.repo_key,
      issue_id: ctx.issue.id,
      issue_identifier: ctx.issue.identifier,
      pr_url: pr_url(ctx),
      head_sha: head(ctx),
      reason: Atom.to_string(why),
      detail: "GitHub auto-merge turned off by the PR watcher (#{why})"
    }
    |> AuditLog.record()
    |> log_audit_failure(ctx)
  end

  defp log_audit_failure(:ok, _ctx), do: :ok

  defp log_audit_failure({:error, reason}, ctx) do
    Logger.warning("Failed to record auto_merge_disabled audit event issue_id=#{ctx.issue.id}: #{inspect(reason)}")
    :ok
  end

  defp disarm_closed(%{facts: %{auto_merge: :armed}} = ctx) do
    case disarm(ctx, :pr_closed) do
      :ok -> :ok
      {:error, reason} -> Logger.info("PR watch could not turn auto-merge off on the closed #{pr_url(ctx)}; it can't merge: #{inspect(reason)}")
    end
  end

  defp disarm_closed(_ctx), do: :ok

  defp disarm_comment(:conflict, ctx), do: AutoMerge.conflict_comment(pr_url(ctx))
  defp disarm_comment(:person_push, ctx), do: AutoMerge.person_push_comment(pr_url(ctx))

  defp disarm_comment(:draft, ctx) do
    "Symphony turned off GitHub auto-merge on #{pr_url(ctx) || "this PR"} because a person marked it as a draft. " <>
      "Marking it ready for review turns auto-merge back on."
  end

  defp disarm_comment(:review_comments, ctx) do
    "Symphony turned off GitHub auto-merge on #{pr_url(ctx) || "this PR"} because it has review comments to address. " <>
      "The change they ask for goes back through review; moving this ticket to Merging again turns auto-merge back on."
  end

  defp disarm_comment(:merge_held, ctx) do
    "Symphony turned off GitHub auto-merge on #{pr_url(ctx) || "this PR"} because the ticket's plan holds the merge. " <>
      "The change goes back through Rework and review; moving this ticket to Merging again turns auto-merge back on."
  end

  defp disarm_comment(_why, ctx), do: AutoMerge.ci_fix_comment(pr_url(ctx))

  # A decision pauses the ticket in its phase on a Needs Decision hold; the option that moves it to
  # `confirm` (Rework) does so once answered (`SymphonyElixir.DirectorMoves`). With no `confirm`
  # the ticket continues in place once a person answers.
  defp ask(request, reason, ctx, confirm \\ @rework_state) do
    held = %{id: ctx.issue.id, state: ctx.issue.state, repo_key: ctx.repo_key}

    with :ok <- DecisionRequest.ask(held, request, [tracker: tracker(ctx)] ++ store_opts(ctx), confirm) do
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "decision requested", %{to: ctx.issue.state, reason: reason})
    end
  end

  defp ask_merged_open(ids, ctx) do
    checks = Enum.filter(TicketJourney.owed_before_merge(ctx.issue.id), &(&1.id in ids))
    request = ChecksHold.merged_question(ctx.issue.identifier || ctx.issue.id, Request.pull_request(pr_url(ctx)), checks)
    held = %{id: ctx.issue.id, state: ctx.issue.state, repo_key: ctx.repo_key}

    with :ok <- DecisionRequest.ask(held, request, [tracker: tracker(ctx)] ++ store_opts(ctx)) do
      TicketSignals.record(ctx.repo_key, ctx.issue.id, "decision requested", %{to: ctx.issue.state, reason: request.title})
      {:ok, %{}}
    end
  end

  # The Director reads each file by its plain description, never its path; the paths travel in the
  # Allow option's `unlocks`, so picking it grants them for this ticket.
  defp protected_paths_request(ctx, paths) do
    label = label(ctx)
    pr = Request.pull_request(pr_url(ctx)) || "its pull request"
    state = ctx.issue.state
    files = PathUnlock.describe_all(paths)
    asked? = asked_for?(ctx.issue, paths)

    %{
      title: "Protected files changed on #{label}",
      question: "#{subject(pr)} of #{label} changes #{files}. Agents may change these only with a person's permission. Allow the change?",
      why:
        "Symphony's check for changes to those files failed on #{pr}, and only a person's permission clears it. " <>
          if(asked?, do: "The ticket itself asks for this change.", else: "Nothing on the ticket asks for this change."),
      if_unanswered: "#{label} stays in #{state} and #{pr} isn't merged.",
      options: [
        %{
          label: "Allow the change",
          effect: "#{label} may change #{files}; #{pr} goes on through review and merges with the change, and the ticket continues in #{state}",
          recommended: asked?,
          unlocks: paths
        },
        %{
          label: "Drop the change in Rework",
          effect: "the ticket moves to Rework, where a run takes the change to those files out of the pull request",
          recommended: not asked?
        }
      ],
      recommendation_reason:
        if(asked?,
          do: "The ticket's description or a person's ruling asks for the change.",
          else: "No one asked for the change on the ticket, so taking it out is the safe default."
        )
    }
  end

  # Whether the ticket's description, or a ruling a person gave in a comment, names one of the paths.
  defp asked_for?(%Issue{} = issue, paths) do
    text = [issue.description | Enum.map(List.wrap(issue.rulings), &Map.get(&1, :answer))] |> Enum.filter(&is_binary/1) |> Enum.join("\n") |> String.downcase()
    Enum.any?(paths, &String.contains?(text, String.downcase(&1)))
  end

  defp missing_pr_request(ctx) do
    label = label(ctx)
    state = ctx.issue.state

    %{
      title: "No pull request on #{label}",
      question: "#{mention(ctx)} is in #{state}, but Symphony finds no pull request for it, so there is nothing to review, check or merge. How should it continue?",
      why:
        "Symphony keeps the pull request a run opens for a ticket, and finds one a person opened from the ticket's branch. " <>
          "It found neither for #{label}.",
      if_unanswered: "#{label} stays in #{state} and nothing runs on it.",
      options: [
        %{
          label: "Attach the PR",
          effect: "you open or reopen the ticket's pull request on GitHub, then pick this; Symphony finds it and the ticket continues in #{state}",
          recommended: true
        },
        %{label: "Restart", effect: "you restart the ticket from the Symphony app; it starts again from the main branch with a fresh pull request"},
        DecisionMove.option(%{label: "Cancel", effect: "Symphony moves the ticket to Canceled; nothing is merged"}, %{to: "Canceled"})
      ],
      recommendation_reason: "Attaching keeps the work and the reviews already done."
    }
  end

  defp base_request(ctx) do
    label = label(ctx)
    state = ctx.issue.state
    pr = pr_name(ctx)
    {base, expected} = {branch_words(read_field(ctx, :base_ref)), branch_words(read_field(ctx, :base_branch))}

    %{
      title: base_title(ctx.issue, ctx.read),
      question: "#{subject(pr)} of #{mention(ctx)} merges into #{the_branch(base)}, not into #{expected}, where the repo's pull requests merge. Which should it merge into?",
      why: "Someone changed the branch #{pr} merges into on GitHub. Symphony merges a ticket's pull request into #{expected} unless a person says otherwise.",
      if_unanswered: "#{label} stays in #{state} and #{pr} isn't reviewed or merged.",
      options: [
        %{label: @put_back, effect: "Symphony changes #{pr} to merge into #{expected} again, and the ticket continues in #{state}", recommended: true},
        %{label: @accept_base, effect: "#{pr} keeps merging into #{base}, and the ticket continues in #{state}"}
      ],
      recommendation_reason: "The repo's pull requests merge into #{expected}; another branch is usually a slip."
    }
  end

  @doc """
  What a person answered to R7's question about `read`'s PR on another base, from the ticket's
  recorded `decisions`: `:accept` (the PR keeps its new base), `:put_back` (Symphony retargets it to
  the repo's base branch), or nil while nobody answered, or the answer picks neither option.
  """
  @spec base_answer([map()], Issue.t(), map()) :: :accept | :put_back | nil
  def base_answer(decisions, %Issue{} = issue, read) do
    with %{answer: _answer} = decision <- Decisions.find(decisions, base_title(issue, read), nil) do
      case MergeConfirmation.picked_answer([@put_back, @accept_base], decision) do
        1 -> :put_back
        2 -> :accept
        nil -> nil
      end
    end
  end

  # The question names the PR and both branches, so an answer stands for that change of base only.
  defp base_title(issue, read) do
    pr = Request.pull_request(read.pr_url) || "The pull request"
    "#{pr} of #{issue.identifier || issue.id} merges into #{branch_words(read.base_ref)}, not #{branch_words(read.base_branch)}"
  end

  # A branch as a request names it: by its name when that reads as plain words (`main`), else by what
  # it is, since the Director reads no code (`release/2.0` would read as a path).
  defp branch_words(name) do
    if is_binary(name) and PlainWords.tokens(name) == [], do: name, else: @other_branch
  end

  defp the_branch(@other_branch), do: @other_branch
  defp the_branch(name), do: "the #{name} branch"

  defp put_base_back(ctx) do
    github = Keyword.get(ctx.opts, :github, SymphonyElixir.GitHub.PullRequest)

    with :ok <- github.change_base(pr_url(ctx), read_field(ctx, :base_branch), gh_opts(ctx)) do
      comment(ctx, "Symphony changed #{pr_name(ctx)} to merge into #{read_field(ctx, :base_branch)} again, as a person decided.")
      {:ok, %{}}
    end
  end

  defp unreported_request(ctx) do
    label = label(ctx)
    pr = Request.pull_request(pr_url(ctx)) || "its pull request"
    state = ctx.issue.state
    checks = ctx.facts.missing_checks |> Enum.join(", ") |> PlainWords.scrub()
    minutes = div(ctx.settings.ci.merging_wait_timeout_ms, 60_000)

    %{
      title: "Check #{checks} never reported on #{label}",
      question: "The base branch requires the #{checks} check, but it never reported on #{pr} of #{label} within #{minutes} minutes. How should #{label} continue?",
      why:
        "No workflow reported the #{checks} check on the pull request's latest changes. " <>
          "The check may have been renamed in the branch rules, or its workflow may not run on this pull request. " <>
          "Symphony doesn't skip a required check without a person's say.",
      if_unanswered: "#{label} stays in #{state} and keeps waiting for the check.",
      options: [
        %{
          label: @proceed,
          effect: "#{label} continues in #{state} on its current changes without the check; a new push waits for it again",
          tradeoffs: [%{kind: "good", text: "the work goes on today"}, %{kind: "risk", text: "the change is not checked by #{checks}"}]
        },
        %{label: @rerun, effect: "Symphony runs the checks of #{pr} again and waits for the check once more", recommended: true},
        %{label: @fix_in_rework, effect: "the ticket moves to Rework, where a run changes the workflow so it reports the check"}
      ],
      recommendation_reason: "A rerun costs nothing and shows whether the check was only lost."
    }
  end

  @doc """
  What a person's answer to R17 picks: `:proceed`, `:rerun`, `:rework`, or `:other` for an answer
  that picks none. A recorded answer that carries its pick (`option`, the option the Director
  picked beside their own words) is read by the pick; one with no pick (a reply in Linear, or a
  plain text) by its number or label, as `SymphonyElixir.MergeConfirmation.picked_answer/2` reads it.
  """
  @spec unreported_answer(map() | String.t() | nil) :: :proceed | :rerun | :rework | :other
  def unreported_answer(answer) do
    case MergeConfirmation.picked_answer([@proceed, @rerun, @fix_in_rework], answer) do
      1 -> :proceed
      2 -> :rerun
      3 -> :rework
      nil -> :other
    end
  end

  defp cancelled_request(ctx) do
    label = label(ctx)
    pr = Request.pull_request(pr_url(ctx)) || "its pull request"
    checks = ctx |> cancelled_names() |> Enum.join(", ") |> PlainWords.scrub()
    reruns = PrDecision.max_cancel_reruns()

    %{
      title: "Check #{checks} keeps being cancelled on #{label}",
      question:
        "GitHub cancelled the #{checks} check on #{pr} of #{label} #{reruns + 1} times in a row without running it. " <>
          "Should Symphony keep retrying it, or wait?",
      why:
        "GitHub cancels a check it can't find a machine for, as happens when its macOS machines are busy. " <>
          "Symphony reran the check #{reruns} times, and GitHub cancelled it again each time. " <>
          "A cancelled check is not a failure of the change, so no fix run is spent on it.",
      if_unanswered: "#{label} stays in #{ctx.issue.state} and waits for the check.",
      options: [
        %{
          label: @keep_retrying,
          effect: "Symphony reruns the check up to #{reruns} more times while GitHub keeps cancelling it, then asks again",
          recommended: true,
          tradeoffs: [%{kind: "good", text: "nothing to do by hand once GitHub has machines again"}]
        },
        %{
          label: @wait,
          effect: "Symphony stops rerunning the check on these changes; #{label} waits until a person reruns it on GitHub or new changes are pushed",
          tradeoffs: [%{kind: "cost", text: "the ticket waits until someone reruns the check"}]
        }
      ],
      recommendation_reason: "A shortage of GitHub machines usually passes within the hour, and a rerun costs nothing."
    }
  end

  @doc """
  What a person's answer to R19a picks: `:rerun` (keep retrying), `:wait`, or `:other` for an
  answer that picks neither. A recorded answer that carries its pick (`option`) is read by the
  pick, whatever words came with it; one with no pick by its number or label, as
  `unreported_answer/1` reads R17's.
  """
  @spec cancelled_answer(map() | String.t() | nil) :: :rerun | :wait | :other
  def cancelled_answer(answer) do
    case MergeConfirmation.picked_answer([@keep_retrying, @wait], answer) do
      1 -> :rerun
      2 -> :wait
      nil -> :other
    end
  end

  defp runner_failure_request(ctx) do
    label = label(ctx)
    pr = pr_name(ctx)
    %{checks: checks, reason: reason, no_rerun: no_rerun} = ctx.facts.runner_failure
    names = checks |> Enum.map_join(", ", &(&1 || "a check")) |> PlainWords.scrub()
    subject = if length(checks) == 1, do: "The #{names} check", else: "The checks #{names}"

    %{
      title: runner_failure_title(names, label),
      question:
        "#{subject} on #{pr} of #{label} failed for Symphony's runner, not for the code. #{PlainWords.scrub(reason)} " <>
          "Symphony does not run it again by itself: #{PlainWords.scrub(no_rerun)}. Should it run again on a fresh runner?",
      why:
        "Nothing in the change has to be fixed, so no fix run is spent on it. " <>
          "Symphony runs such a check again once by itself; after that, or when GitHub refuses, a person decides.",
      if_unanswered: "#{label} stays in #{ctx.issue.state} and #{pr} isn't merged.",
      options: [
        %{
          label: @run_again,
          effect: "Symphony has GitHub run the check again on a fresh runner with an empty disk, and #{label} goes on once it passes",
          recommended: true,
          tradeoffs: [%{kind: "good", text: "nothing to do by hand"}, %{kind: "cost", text: "a job that needs more than the whole disk fails the same way, and you are asked again"}]
        },
        %{
          label: @leave,
          effect: "Symphony doesn't run the check again on these changes; #{label} waits until you run it on GitHub or new changes are pushed",
          tradeoffs: [%{kind: "good", text: "you can give the runner more room first"}, %{kind: "cost", text: "the ticket waits until then"}]
        }
      ],
      recommendation_reason: "A fresh runner is often enough, and another try costs only the time the check takes."
    }
  end

  # The names of a matrix can be longer than a title may be.
  defp runner_failure_title(names, label) do
    title = "Check #{names} failed for its runner on #{label}"
    if String.length(title) <= @most_title_length, do: title, else: "A check failed for its runner on #{label}"
  end

  @doc """
  What a person's answer to R19c picks: `:rerun` (run it again), or `:leave`, as an answer that picks
  neither also reads: Symphony runs nothing again that a person did not ask for. The pick is read as
  `cancelled_answer/1` reads R19a's.
  """
  @spec runner_failure_answer(map() | String.t() | nil) :: :rerun | :leave
  def runner_failure_answer(answer), do: if(MergeConfirmation.picked_answer([@run_again, @leave], answer) == 1, do: :rerun, else: :leave)

  @doc "Whether a recorded decision answers a question with `title`, ignoring case, spacing and Linear's escapes."
  @spec same_title?(map(), String.t()) :: boolean()
  def same_title?(%{title: recorded}, title) when is_binary(recorded), do: comparable(recorded) == comparable(title)
  def same_title?(_decision, _title), do: false

  defp comparable(text), do: text |> String.replace("\\", "") |> String.replace(~r/\s+/, " ") |> String.trim() |> String.downcase()

  # Linear.

  defp move(signal, extra, ctx) do
    guard_ctx = Map.merge(%{repo_key: ctx.repo_key, settings: ctx.settings}, extra)

    case TransitionGuard.perform(ctx.issue.id, signal, guard_ctx, tracker: tracker(ctx)) do
      :ok -> :ok
      {:error, reason} -> {:error, {:move_failed, signal, reason}}
    end
  end

  defp comment(ctx, body) do
    case tracker(ctx).create_comment(ctx.issue.id, body) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("PR watch could not comment on #{label(ctx)}: #{inspect(reason)}")
    end

    :ok
  end

  # Helpers.

  defp state_name(:code_review, settings), do: settings.tracker.code_review_state
  defp state_name(:qa, settings), do: settings.tracker.qa_state
  defp state_name(:rework, _settings), do: @rework_state
  defp state_name(:merging, _settings), do: @merging_state

  defp failed_checks(ctx), do: read_field(ctx, :failed_checks) || []

  # What a CI Fix run is sent for: the checks that failed, never one GitHub cancelled beside them.
  defp failures(ctx), do: ctx |> failed_checks() |> Fetch.failures()

  # The head's cancelled checks by name: the newly cancelled ones, else every cancelled one.
  defp cancelled_names(ctx) do
    checks =
      case Attempts.new_cancellations(ctx.attempts, ctx.read) do
        [] -> Enum.filter(failed_checks(ctx), &(Map.get(&1, :conclusion) == "CANCELLED"))
        new -> new
      end

    case for(%{name: name} <- checks, is_binary(name), uniq: true, do: name) do
      [] -> [ctx.facts.failing_check || "a check"]
      names -> names
    end
  end

  defp cancelled_checks(ctx), do: ctx |> cancelled_names() |> name_checks()

  defp runner_failed_checks(ctx), do: name_checks(ctx.facts.runner_failure.checks)

  defp name_checks([name]), do: "the `#{name}` check"
  defp name_checks(names), do: "the #{Enum.map_join(names, ", ", &"`#{&1}`")} checks"

  defp not_rerun_jobs(ctx), do: read_field(ctx, :not_rerun_jobs) || []

  defp run_ids(checks), do: checks |> Enum.map(&Map.get(&1, :run_id)) |> Enum.filter(&(is_binary(&1) and &1 != "")) |> Enum.uniq()

  defp read_field(ctx, field), do: Map.get(ctx.read || %{}, field)

  defp head(ctx), do: read_field(ctx, :head_sha)
  defp links(ctx), do: Map.get(ctx, :links, [])
  defp pr_url(ctx), do: read_field(ctx, :pr_url)
  defp pr_name(ctx), do: Request.pull_request(pr_url(ctx)) || "its pull request"

  defp label(%{issue: %Issue{} = issue}), do: issue.identifier || issue.id

  defp mention(%{issue: %Issue{title: title}} = ctx) when is_binary(title) and title != "", do: "#{label(ctx)} (#{PlainWords.scrub(title)})"
  defp mention(ctx), do: label(ctx)

  # A phrase opening a sentence.
  defp subject(<<first::utf8, rest::binary>>), do: String.upcase(<<first::utf8>>) <> rest

  defp tracker(ctx), do: Keyword.get(ctx.opts, :tracker, Tracker)
  defp store(ctx), do: Keyword.get(ctx.opts, :run_store, RunStore)
  defp store_opts(ctx), do: [run_store: store(ctx), store: store(ctx)]

  defp github_opts(ctx), do: Keyword.take(ctx.opts, [:github]) ++ gh_opts(ctx)

  defp gh_opts(ctx), do: Keyword.take(ctx.opts, [:gh_runner]) ++ repo_opt(pr_url(ctx))

  # `gh run` needs the repository when it doesn't run in a clone of it.
  defp repo_opt(pr_url) when is_binary(pr_url) do
    case URI.parse(pr_url) do
      %URI{host: "github.com", path: "/" <> path} -> [repo: path |> String.split("/") |> Enum.take(2) |> Enum.join("/")]
      %URI{host: host, path: "/" <> path} when is_binary(host) -> [repo: Enum.join([host | path |> String.split("/") |> Enum.take(2)], "/")]
      _other -> []
    end
  end

  defp repo_opt(_pr_url), do: []
end
