defmodule SymphonyElixir.EpicReview do
  @moduledoc """
  The `Epic Review` run: the automatic close of the epic path.

  `docs/design/state-machine.md`: an epic parent waits in `Waiting on sub-tickets` while its
  sub-tickets are worked, and enters `Epic Review` by itself once every one of them is terminal.
  The poll loop does that move: the waiting state is active, so the moment the parent's children
  are terminal it is dispatched like any other ticket, with `SymphonyElixir.RunKind` classifying it
  `:epic_review`. This module turns that dispatch into the review. The tick is the recovery sweep
  as well: a run that already moved the parent into `Epic Review` and stopped is started again from
  there, and a start that finds the commit under review already decided replays that verdict rather
  than reviewing the same commit twice — and rather than filing its follow-ups a second time.

  The review is machine-owned, like the `QA` state's (`SymphonyElixir.QaVerification`): the machine runs the deterministic pre-checks,
  the agent pass and the verdict, and the agent never moves the ticket. It cannot: the follow-ups
  are filed by the machine, and an agent has no tool that enters the waiting state and none that
  records a verdict.

  What runs, in order:

    1. The **deterministic pre-checks** (`checks/2`) on the issue the dispatch read: every
       sub-issue terminal, and the epic's own comments, pull requests and the checks of its plan in
       Symphony's record (`SymphonyElixir.TicketChecks`) listed for the review to account for. The dispatch candidate can be stale, so the artifact check is
       made again here; an open child leaves the parent where it is, held by that child, and the
       tick starts the review again once the child lands (`:not_ready`).
    2. The **entry move** into the configured `Epic Review` state (`:epic_review_enter`), skipped
       when the parent is already there.
    3. The **agent pass**: `SymphonyElixir.QaAgent` in its epic-review mode, journey-driven, at the
       head of the base branch — the epic's intent against what actually shipped on the default
       branch, with every check of the epic's plan resolved by its id. It runs as a QA pass does
       (`SymphonyElixir.RemoteRuns.QaPass.review_epic/3`): on a host, driving the products through
       the `ui_*` tools, when the repository's products have an app environment, its verdict, gaps
       and evidence handed back to this review once the run ends; else in a throwaway worktree on
       this Mac. A host run that could not start, or ended without a pass, is the review's error,
       and the review runs again; it records nothing. It waits for CI: the
       orchestrator does not dispatch the review while a workflow run on the base branch's head is
       still going (`SymphonyElixir.EpicReview.MainCi`, checked before dispatch and lifted by the
       completion of CI on the commit). Should CI start between that check and the run, the agent
       does not start and the run ends with `{:error, {:ci_pending, info}}`, which the orchestrator
       retries after a short wait without counting an attempt. The parent stays in `Epic Review`, nothing is recorded, and no block
       reaches the self-heal lane: a review started the moment the last sub-ticket merged would
       otherwise judge a commit CI has not finished with. A run still unfinished after two hours
       is not waited on: the review runs and reports it, so stuck CI blocks and self-heals as any
       other block does. A commit whose runs finished with a failed one is not judged yet either:
       the review reruns its failed jobs once per commit (`SymphonyElixir.EpicReview.CiRerun`)
       and waits for the rerun the same way, so a flake on the default branch is recorded as a
       `ci_flake` signal on the epic instead of filed as a gap. Only a run red again reaches the
       agent as a failure.
    4. The **verdict**, through the one writer `SymphonyElixir.TransitionGuard`:
         * `pass` -> `Done` (`:epic_review_pass`);
         * every check of the plan the review found met, on `pass` or `fail`, is proved on the epic
           (`check.proved`, `by: qa`, on the commit reviewed), so the ticket page shows it as it
           shows any ticket's proved check. A check not met stays open and its gap is a follow-up;
         * `fail` (gaps) -> each defect the failing steps rest on, or without failing steps each
           finding, is filed as a sub-issue in `Todo` inside the epic — failing steps that name the
           same `defect` are one follow-up listing them all, a step that names none is one of its
           own — and the parent returns to the waiting state
           (`:epic_review_gaps`), where the follow-up holds it until it lands. The review runs
           again when it does, so the epic closes itself once it is whole; the loop ends at the
           first pass. A gap that can only be checked once another change has merged is two
           follow-ups: the step that checks it names the one it waits on (another gap of the same
           answer, or a sub-ticket of the epic) in `blocked_by`, and is filed after it with a stored
           dependency on it (no Linear blocker link); a blocker that is neither is logged and left
           out.
         * `blocked` (tooling, environment, an answer that did not resolve the plan's checks, gaps none
           of which could be filed, or a run dispatched to a remote worker, where the flow does
           not run the QA agent) -> retried boundedly on the same commit, then handed to the
           self-heal lane (`SymphonyElixir.SelfHeal`), which classifies the block by its cause,
           files or reuses the fix ticket and holds the parent on it — no check and no decision for
           a person. A block only a person can clear keeps the access hold a person lifts.
    5. The **report**: one `## Symphony QA Report` on the epic, carrying the pre-checks, the steps,
       the tickets filed and the reason, so the epic's history says what the review checked and why
       it ended where it did.

  `run/3` returns `:skip` for anything but an epic parent.

  Every effect is injectable: `opts[:qa_agent]`, `opts[:tracker]`, `opts[:git]`,
  `opts[:gh_runner]` (how CI is read), `opts[:linear_client]`, `opts[:store]` and `opts[:fixer]`
  default to the real ones and are fakes in tests, and `opts[:now]` is the clock the CI wait reads.
  """

  require Logger

  alias SymphonyElixir.{
    AgentTools,
    CiWait,
    Config,
    ErrorSentence,
    Handoff,
    QaVerification,
    RepoManifest,
    SelfHeal,
    SubIssueWait,
    TicketChecks,
    TicketPullRequest,
    TicketSignals,
    TransitionGuard,
    Verification,
    Workspace
  }

  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.EpicReview.{CiRerun, MainCi}
  alias SymphonyElixir.GitHub.{CiLog, CiRefusal, PullRequest}
  alias SymphonyElixir.Linear.{Issue, TransientRetry}
  alias SymphonyElixir.QaAgent
  alias SymphonyElixir.QaAgent.{DesignReferences, Report, Selection}
  alias SymphonyElixir.RemoteRuns.QaPass
  alias SymphonyElixir.Repo.Fetcher

  @verdict_kind "epic_review"
  # The state a follow-up the review files lands in, like every ticket Symphony files
  # (`SymphonyElixir.TicketCreation.file/2`): never `Backlog`.
  @gap_state "Todo"
  # The pre-checks that report what the review has to account for, after `:artifacts`.
  @evidence_checks [:artifacts, :comments, :pull_requests, :plan_checks]
  @label_prefix "qa:"
  @max_blocked_attempts 2
  @title_limit 120
  @details_limit 4_000
  # A step resolves the check it names when it says whether the merged result meets it.
  @resolved_statuses ["pass", "fail"]
  @named_checks_limit 5
  @proof_details_limit 2_000
  # Longer than the review a lost verdict would redo, so a rate limit that outlasts the default
  # five-minute wait does not throw the verdict away.
  @verdict_move_max_wait_ms 30 * 60_000
  # A follow-up about CI quotes the failed jobs of at most this many runs, each job's last lines,
  # at most this many characters of them: enough for the cause, small enough for a ticket.
  @ci_log_runs 3
  @ci_log_lines 60
  @ci_log_chars 6_000
  # A failing step or finding is about CI when it names CI or a workflow run.
  @ci_gap ~r{\bCI\b|/actions/runs/\d+}

  @typedoc "One deterministic pre-check: what it found and whether the review must account for it."
  @type check :: %{name: atom(), status: :ok | :attention, detail: String.t()}

  @doc """
  Runs the epic review for `issue` in its `workspace` when it applies, applies the outcome and
  returns `:ok`. Returns `:skip` when the ticket belongs to another run (the executor run, or
  another state's own), and `{:error, reason}` when the parent or the commit under review could not
  be read or the ticket could not be moved. A run that hit the provider's usage limit comes back as
  `{:error, {:usage_limited, info}}`, so the orchestrator holds it and starts it again once the
  limit resets, and one that found CI still running on the commit under review as
  `{:error, {:ci_pending, info}}`, so the orchestrator starts it again once CI had time to finish.

  Options: `:settings` (required), `:repo_key`, `:run_id`, `:run_profile` (the dispatch's profile
  for this run kind), `:worker_host`, `:on_message`, `:linear_retry_opts`, and `:tracker`,
  `:qa_agent`, `:git`, `:gh_runner`, `:now`, `:linear_client`, `:store`, `:fixer`, `:symphony_repo_key`
  for tests.
  """
  @spec run(Issue.t(), Path.t(), keyword()) :: :skip | :ok | {:error, term()}
  def run(%Issue{} = issue, workspace, opts) when is_binary(workspace) do
    settings = Keyword.fetch!(opts, :settings)

    if epic_review_run?(issue, settings) do
      review(issue, workspace, opts, settings)
    else
      :skip
    end
  end

  def run(_issue, _workspace, _opts), do: :skip

  @doc """
  Whether `issue` is the ticket this module reviews: an epic parent. That is a
  `breakdown` parent in the configured `Epic Review` state (the run that moved it there stopped),
  or one ready for its close (`SymphonyElixir.SubIssueWait.close_out_ready?/3`): its sub-issues are
  all terminal, or it waits in `Waiting on sub-tickets` with none left — the state the poll
  dispatches it from the moment its plan's children land or leave. One with no sub-issues outside
  the waiting state (or children still open) belongs to the executor run.
  """
  @spec epic_review_run?(Issue.t(), map()) :: boolean()
  def epic_review_run?(%Issue{} = issue, settings) when is_map(settings) do
    Issue.breakdown?(issue) and
      (in_state?(issue, state(settings)) or SubIssueWait.close_out_ready?(issue, terminal_states(settings), settings))
  end

  def epic_review_run?(_issue, _settings), do: false

  @doc "The configured `Epic Review` state name, or nil when the repo configures none."
  @spec state(map()) :: String.t() | nil
  def state(settings) do
    case Map.get(settings, :tracker) do
      %{epic_review_state: state} when is_binary(state) -> state
      _tracker -> nil
    end
  end

  @doc """
  The deterministic pre-checks the review runs before the agent pass.

  `{:ok, checks}` lists what the review must account for: every sub-issue terminal, the epic's own
  comments, the pull requests recorded on it, and the checks of its current plan in Symphony's
  record (`SymphonyElixir.TicketChecks`). The epic's Linear description is not read for them. A check whose status is `:attention` is not a failure — it is evidence the review
  has to answer, and it is recorded in the report.

  `{:not_ready, reason}` says the epic is not reviewable yet: a sub-issue is still open (a stale
  dispatch candidate). The parent is left where it is, so the tick starts the review again when the
  child really lands.
  """
  @spec checks(Issue.t(), map()) :: {:ok, [check()]} | {:not_ready, String.t()}
  def checks(%Issue{} = issue, settings) do
    case Issue.open_sub_issues(issue, terminal_states(settings)) do
      [] -> {:ok, Enum.map(@evidence_checks, &check(&1, issue))}
      open -> {:not_ready, "sub-issues still open: #{Enum.map_join(open, ", ", &sub_issue_label/1)}"}
    end
  end

  @doc "The state a follow-up the review files lands in: `Todo`, never `Backlog`."
  @spec follow_up_state() :: String.t()
  def follow_up_state, do: @gap_state

  defp review(issue, workspace, opts, settings) do
    case checks(issue, settings) do
      {:ok, checks} ->
        with :ok <- enter(issue, opts, settings) do
          review_epic(issue, workspace, opts, settings, checks)
        end

      {:not_ready, reason} ->
        not_ready(issue, reason)
    end
  end

  # A stale dispatch candidate: a sub-issue is open again, so the epic is not reviewable. Nothing is
  # moved and no verdict is recorded, and the open child holds the parent
  # (`SymphonyElixir.SubIssueWait` holds a parent whose started children are open), so the tick
  # starts the review again once the child lands.
  defp not_ready(issue, reason) do
    Logger.info("Not reviewing epic #{issue_label(issue)}: #{reason}")
    :ok
  end

  defp review_epic(issue, workspace, opts, settings, checks) do
    branch = Config.base_branch(repo_key(issue, opts))
    base_ref = "origin/" <> branch

    outcome =
      case Keyword.get(opts, :worker_host) do
        host when is_binary(host) ->
          blocked_outcome({:remote_worker_unsupported, host}, %{ref: base_ref, checks: checks})

        _local ->
          case base_commit(workspace, branch, git(opts)) do
            {:ok, sha} ->
              run_agent(issue, workspace, %{sha: sha, base_ref: base_ref}, settings, opts, checks)

            {:error, reason} ->
              blocked_outcome(reason, %{ref: base_ref, checks: checks, reason: unreachable_reason(base_ref, reason)})
          end
      end

    case outcome do
      %{usage_limit: info} ->
        Logger.info("Epic review for #{issue_label(issue)} hit the usage limit; the epic keeps its state and runs again once the hold lifts")

        {:error, {:usage_limited, info}}

      %{run_error: reason} ->
        Logger.warning("Epic review for #{issue_label(issue)} did not run on its host: #{inspect(reason)}; the epic keeps its state and runs again")
        {:error, reason}

      %{ci_pending: info} ->
        Logger.info(
          "Epic review for #{issue_label(issue)} waits for CI on #{short_sha(info.sha)}: " <>
            "#{Enum.map_join(info.runs, ", ", &run_label/1)} still running; the epic keeps its state and runs again after CI"
        )

        {:error, {:ci_pending, info}}

      outcome ->
        apply_outcome(issue, outcome, settings, Keyword.put(opts, :workspace, workspace))
    end
  end

  # A block carries both the human-readable reason the report shows and the raw cause, which is what
  # the self-heal lane classifies the block by: a dev-server or worker-host block belongs to the repo
  # or host it happened on, not to Symphony. `attrs` wins on `:reason` for a block whose reason is
  # its own (an unreadable base branch), not the agent's.
  defp blocked_outcome(cause, attrs) do
    %{verdict: :blocked, sha: nil, cause: cause, reason: QaAgent.blocked_reason(cause)}
    |> Map.merge(attrs)
  end

  defp unreachable_reason(base_ref, reason), do: ErrorSentence.describe_failure("Symphony could not read the head of #{base_ref}.", reason)

  # The commit the review judges is the base branch head: the merged result of the epic's
  # sub-tickets, which is what the epic's intent is checked against. It is fetched into the
  # workspace that hosts the run.
  defp base_commit(workspace, branch, git) do
    with {_output, 0} <- Fetcher.fetch(workspace, fn -> git.(["fetch", "--quiet", "origin", branch], workspace) end),
         {sha, 0} <- git.(["rev-parse", "--verify", "refs/remotes/origin/#{branch}^{commit}"], workspace) do
      {:ok, String.trim(sha)}
    else
      {output, status} -> {:error, {:git_failed, status, String.trim(output)}}
    end
  end

  # The parent enters `Epic Review` before the agent pass, so the board shows the review underway
  # while it runs. The edge's origin is the waiting state; a parent already in `Epic Review` is a
  # recovery run and is not moved again.
  defp enter(issue, opts, settings) do
    if in_state?(issue, state(settings)) do
      :ok
    else
      move(issue, settings, opts, :epic_review_enter, %{reason: "every sub-issue is terminal"})
    end
  end

  defp run_agent(issue, workspace, context, settings, opts, checks) do
    started_at = System.monotonic_time(:second)

    case carried_outcome(issue, settings, opts, context.sha) do
      %{} = outcome ->
        Map.merge(outcome, %{ref: context.base_ref, checks: checks, runtime_seconds: System.monotonic_time(:second) - started_at})

      nil ->
        case ci_gate(issue, workspace, context.sha, opts) do
          {:wait, runs} -> %{ci_pending: %{sha: context.sha, runs: runs}}
          {:proceed, check, runs} -> run_qa_agent(issue, workspace, Map.put(context, :ci_runs, runs), settings, opts, checks ++ List.wrap(check), started_at)
        end
    end
  end

  defp run_qa_agent(issue, workspace, context, settings, opts, checks, started_at) do
    manifest = manifest_at(workspace, context.sha, opts)
    playbooks = playbooks(issue, settings, manifest)
    context = Map.put(context, :design_references, DesignReferences.read(manifest, workspace, context.sha))
    job = agent_job(issue, workspace, context, settings, opts, playbooks)
    runtime = fn -> System.monotonic_time(:second) - started_at end

    case run_pass(job, settings, opts) do
      {:ok, %{result: result, tokens: tokens}} ->
        result
        |> run_outcome(tokens, playbooks, checks)
        |> Map.merge(%{sha: context.sha, ref: context.base_ref, runtime_seconds: runtime.()})

      {:error, {:host_run_failed, reason}, _tokens} ->
        %{run_error: reason}

      {:error, reason, tokens} ->
        reason
        |> error_outcome(tokens, checks)
        |> Map.merge(%{
          sha: context.sha,
          ref: context.base_ref,
          playbooks: playbook_kinds(playbooks),
          runtime_seconds: runtime.()
        })
    end
  end

  # Whether the agent may judge the commit's CI yet. The review judges CI by the commit's runs, and
  # a run without a conclusion cannot be judged, so the review waits for it (`review_epic/5`). Once
  # every run finished, a failed one is rerun once per commit before it can become a gap
  # (`SymphonyElixir.EpicReview.CiRerun`), and the review waits for that rerun too. Anything that
  # keeps the wait from being sure is not waited on, and the review runs as it would without the
  # wait: runs that cannot be read, and a run still unfinished after `MainCi.stuck_seconds/0`, which
  # the agent then reports. The runs it read go on to the pass (nil when they could not be read): a
  # pass on a host reads no CI itself.
  defp ci_gate(issue, workspace, sha, opts) do
    case PullRequest.list_commit_runs(sha, [cwd: workspace] ++ Keyword.take(opts, [:gh_runner])) do
      {:ok, runs} ->
        case pending_ci_runs(runs, opts) do
          [] -> issue |> ci_settled(sha, runs, workspace, opts) |> with_runs(runs)
          pending -> {:wait, pending}
        end

      {:error, reason} ->
        Logger.warning("Epic review could not read CI on #{short_sha(sha)}; reviewing without waiting for it: #{inspect(reason)}")
        {:proceed, nil, nil}
    end
  end

  defp with_runs({:proceed, check}, runs), do: {:proceed, check, runs}
  defp with_runs({:wait, _runs} = wait, _all_runs), do: wait

  # No workflow run on the commit is still going: CI settled, so a CI-wait reason left on the pause
  # clears (`SymphonyElixir.CiWait`) before a red run is judged for a rerun.
  defp ci_settled(issue, sha, runs, workspace, opts) do
    CiWait.clear_pause(repo_key(issue, opts), issue.id)
    CiRerun.check(repo_key(issue, opts), issue.id, sha, runs, [workspace: workspace] ++ Keyword.take(opts, [:gh_runner]))
  end

  defp pending_ci_runs(runs, opts), do: MainCi.pending_runs(runs, Keyword.get_lazy(opts, :now, &DateTime.utc_now/0))

  defp run_label(run), do: "#{run.workflow_name || "a workflow"} (#{run.url || run.id})"

  defp agent_job(issue, workspace, %{sha: sha, base_ref: base_ref} = context, settings, opts, playbooks) do
    %{
      issue: issue,
      # The QA agent's epic-review mode: the epic itself is the issue under test, at the head of the
      # base branch, with the checks of its current plan as required steps.
      epic_review: true,
      epic_checks: Enum.map(plan_checks(issue), &Map.take(&1, [:id, :statement])),
      base_ref: base_ref,
      sha: sha,
      ci_runs: Map.get(context, :ci_runs),
      design_references: context.design_references,
      workspace_path: workspace,
      repo_key: repo_key(issue, opts),
      run_id: epic_run_id(issue, opts, sha),
      playbooks: playbooks,
      token_limit: settings.execution.max_tokens_per_issue,
      run_profile: Keyword.get(opts, :run_profile),
      journey: QaVerification.journey(issue, "the epic")
    }
  end

  # The pass runs on a host (`SymphonyElixir.RemoteRuns.QaPass.review_epic/3`); `opts[:qa_agent]`
  # stands in for it in tests.
  defp run_pass(job, settings, opts) do
    case Keyword.fetch(opts, :qa_agent) do
      {:ok, agent} -> agent.run(job, settings, agent_opts(opts))
      :error -> QaPass.review_epic(job, settings, agent_opts(opts))
    end
  end

  defp agent_opts(opts), do: Keyword.take(opts, [:git, :linear_client, :on_message, :run_profile, :host_run_recipient])

  # A verdict already recorded for the commit under review is this epic's verdict: the run that
  # earned it moved the parent on, or stopped between the verdict and the move and the tick started
  # the review again. Reviewing the same commit twice would spend an agent run, could answer
  # differently on unchanged code, and — for a `fail` — would file its follow-ups a second time, so
  # the verdict is carried instead.
  #
  # A `fail` is carried only while the parent is still in `Epic Review`: the run that recorded it is
  # the one whose move did not land, and its follow-ups are already in `Todo`. Back in the waiting
  # state that run is over — its move landed — so a parent that reaches the review again carries a
  # change (a follow-up cancelled, the epic's children terminal once more) that deserves a fresh
  # judgement.
  defp carried_outcome(issue, settings, opts, sha) do
    case verdict_for_commit(issue, opts, sha) do
      %{outcome: "pass"} ->
        carried_outcome_for(issue, :pass, sha)

      %{outcome: "fail"} ->
        if in_state?(issue, state(settings)), do: carried_outcome_for(issue, :fail, sha)

      _other ->
        nil
    end
  end

  defp carried_outcome_for(issue, verdict, sha) do
    Logger.info("Epic review carried the earlier #{verdict} for #{issue_label(issue)} commit=#{sha}; not reviewing again")

    %{
      verdict: verdict,
      carried: true,
      summary: carried_summary(verdict),
      steps: [],
      findings: [],
      reason: nil,
      needs_person: false,
      sha: sha
    }
  end

  defp carried_summary(:pass), do: "carried forward: this commit's epic review already passed"
  defp carried_summary(:fail), do: "carried forward: this commit's gaps were already filed as follow-ups"

  defp apply_outcome(issue, outcome, settings, opts) do
    case check_plan_checks(outcome, issue) do
      %{verdict: :pass} = outcome -> with :ok <- healthy(issue, opts), do: pass(issue, outcome, settings, opts)
      %{verdict: :fail} = outcome -> with :ok <- healthy(issue, opts), do: gaps(issue, outcome, settings, opts)
      %{verdict: :blocked} = outcome -> blocked(issue, outcome, settings, opts)
      %{verdict: verdict} -> {:error, {:epic_review_unknown_verdict, verdict}}
    end
  end

  # A review that reached a verdict ran on a working environment (`SymphonyElixir.SelfHeal.healthy/3`).
  defp healthy(issue, opts), do: SelfHeal.healthy(repo_key(issue, opts), issue.id)

  defp pass(issue, outcome, settings, opts) do
    # A carried pass is the one already recorded for this commit: recording it again would leave
    # two verdicts for one review.
    unless carried?(outcome) do
      record_verdict(issue, opts, outcome.sha, "pass")
      prove_met_checks(issue, outcome, opts)
    end

    publish_report(issue, outcome, "Done", [], opts)
    Logger.info("Epic review passed for #{issue_label(issue)} commit=#{outcome.sha}")

    move(issue, settings, opts, :epic_review_pass, %{reason: verdict_reason(outcome, "every check of the epic's plan verified")})
  end

  # The gaps the review found become sub-issues of the epic in `Todo`, and the parent goes back to
  # the waiting state, where they hold it until they land: the epic reviews itself again then, so
  # the flow closes at the first pass. A set of gaps none of which could be filed is not a fail —
  # the epic would wait on nothing and the review would start again at once on the same gaps — so it
  # is a block, and the self-heal lane takes it.
  defp gaps(issue, outcome, settings, opts) do
    if carried?(outcome) do
      # The run that recorded this commit's fail filed its follow-ups and could not move the parent.
      # Filing them again would duplicate them, so the recovery run only retries the move.
      Logger.info("Epic review carried the earlier gaps for #{issue_label(issue)} commit=#{outcome.sha}; not filing them again")
      publish_report(issue, outcome, waiting_state(settings), [], opts)

      move(issue, settings, opts, :epic_review_gaps, %{reason: verdict_reason(outcome, "the review found gaps"), carried: true})
    else
      file_gaps(issue, outcome, settings, opts)
    end
  end

  defp file_gaps(issue, outcome, settings, opts) do
    case create_gaps(issue, outcome, opts) do
      [] ->
        blocked(issue, %{outcome | verdict: :blocked, reason: unfiled_reason(outcome)}, settings, opts)

      filed ->
        record_verdict(issue, opts, outcome.sha, "fail")
        prove_met_checks(issue, outcome, opts)
        publish_report(issue, outcome, waiting_state(settings), filed, opts)
        Logger.warning("Epic review found gaps for #{issue_label(issue)} commit=#{outcome.sha}: #{length(filed)} follow-up(s) filed")

        move(issue, settings, opts, :epic_review_gaps, %{reason: verdict_reason(outcome, "the review found gaps"), filed: length(filed)})
    end
  end

  defp carried?(outcome), do: Map.get(outcome, :carried, false)

  defp unfiled_reason(outcome) do
    "the epic review found gaps but could not file any follow-up for them: " <> verdict_reason(outcome, "no gap was named")
  end

  # A blocked run is retried boundedly on the same commit: a transient environment or tooling
  # failure says nothing about the epic. Once the attempts are used up the block goes to the
  # self-heal lane, which files or reuses the fix ticket for the broken component, holds the epic on
  # it, and resumes the review by itself when the fix lands — or, for a block only a person can
  # clear, takes the access hold a person lifts. Either way the epic pauses in `Epic Review` rather
  # than stopping silently.
  defp blocked(issue, outcome, settings, opts) do
    record_verdict(issue, opts, outcome.sha, "blocked")
    attempts = blocked_attempts(issue, opts, outcome.sha)
    retry? = retry_blocked?(attempts, outcome)
    publish_report(issue, outcome, blocked_target(settings, retry?), [], opts)

    if retry? do
      Logger.warning("Epic review blocked for #{issue_label(issue)} commit=#{outcome.sha} (attempt #{attempts}/#{@max_blocked_attempts}); retrying")

      :ok
    else
      self_heal(issue, opts, attempts, outcome)
    end
  end

  defp self_heal(issue, opts, attempts, outcome) do
    heal_opts =
      [outcome: outcome, attempts: attempts, repo_key: repo_key(issue, opts)] ++
        Keyword.take(opts, [:store, :tracker, :fixer, :symphony_repo_key])

    case SelfHeal.heal(issue, heal_opts) do
      {:error, reason} -> {:error, {:epic_review_self_heal_failed, reason}}
      _action -> :ok
    end
  end

  defp retry_blocked?(attempts, outcome), do: attempts < @max_blocked_attempts and not needs_person?(outcome)

  defp blocked_target(settings, true), do: "#{state(settings) || "Epic Review"} (blocked, retrying)"
  defp blocked_target(settings, false), do: "#{state(settings) || "Epic Review"} (blocked)"

  defp blocked_attempts(issue, opts, sha) do
    issue
    |> verdicts(opts)
    |> Enum.count(&(&1.head_sha == sha and &1.outcome == "blocked"))
  end

  defp needs_person?(%{needs_person: true}), do: true
  defp needs_person?(_outcome), do: false

  # Each gap the review found becomes one follow-up sub-issue of the epic, in `Todo`: the failing
  # steps when there are any, grouped by the defect they rest on, else the findings. They are filed
  # through the machine-side child creator
  # (`SymphonyElixir.AgentTools.Linear.create_follow_up/3`), the one the executor's
  # `linear_create_subissue` tool is built on, which creates it in Symphony's record
  # (`SymphonyElixir.TicketCreation.file/2`), so a follow-up is scoped exactly like any other
  # sub-ticket of the epic — same team, project, assignee, parent and priority, so
  # `tickets.priorities` dispatches it like the epic — and lands in `Todo`, as every ticket Symphony
  # files does.
  #
  # A failing step may name what it waits on (`blocked_by`): the `gap` label of another failing step
  # in the same answer, or a sub-ticket of the epic. A follow-up that can only be checked after
  # another one merges (TP-994) is filed after its blockers with a stored dependency on each, so the
  # dependency gate — and on Symphony's own repository `SymphonyElixir.UpdateHold` — keeps it in
  # `Todo` until they land, rather than both running at once and holding each other in QA.
  defp create_gaps(issue, outcome, opts) do
    {:ok, registry} = CommentRegistry.start_link()
    gaps = gap_tickets(outcome, issue, opts)
    labels = gap_labels(gaps)
    context = %{issue: issue, comment_registry: registry, epic_tickets: epic_tickets(issue), labels: labels}

    try do
      file_in_order(gaps, context, opts, %{}, [])
    after
      Agent.stop(registry)
    end
  end

  # Files the gaps whose same-answer blockers are all settled (filed or failed), then the gaps that
  # waited on them, until none is left. Gaps that only wait on each other (a cycle) are filed in
  # their order, without the relations among them.
  defp file_in_order([], _context, _opts, _settled, filed), do: Enum.reverse(filed)

  defp file_in_order(gaps, context, opts, settled, filed) do
    labels = gap_labels(gaps)

    {ready, waiting} =
      case Enum.split_with(gaps, fn gap -> not Enum.any?(gap.blocked_by, &MapSet.member?(labels, gap_label(&1))) end) do
        {[], [first | rest]} -> {[first], rest}
        split -> split
      end

    {settled, filed} =
      Enum.reduce(ready, {settled, filed}, fn gap, {settled, filed} ->
        case file_gap(gap, context, opts, settled) do
          {:ok, ticket} -> {settle(settled, gap, ticket.identifier), [ticket | filed]}
          :error -> {settle(settled, gap, nil), filed}
        end
      end)

    file_in_order(waiting, context, opts, settled, filed)
  end

  defp settle(settled, %{gaps: gaps}, identifier), do: Enum.reduce(gaps, settled, &Map.put(&2, gap_label(&1), identifier))

  defp gap_labels(gaps), do: gaps |> Enum.flat_map(& &1.gaps) |> MapSet.new(&gap_label/1)

  defp file_gap(gap, %{issue: issue} = context, opts, settled) do
    blocked_by = gap.blocked_by |> Enum.flat_map(&resolve_blocker(&1, gap, context, settled)) |> Enum.uniq()

    case create_follow_up(gap, blocked_by, context, opts) do
      {:ok, ticket} ->
        {:ok, ticket}

      {:error, reason} ->
        Logger.warning("Failed to file an epic review follow-up for #{issue.identifier}: #{inspect(reason)}")
        :error
    end
  end

  # A blocker the follow-up can be linked to: a gap of this answer that was filed, or a sub-ticket of
  # the epic. Anything else is logged and dropped, so the follow-up is still filed.
  defp resolve_blocker(name, gap, %{issue: issue} = context, settled) do
    identifier = String.upcase(name)

    cond do
      is_binary(Map.get(settled, gap_label(name))) ->
        [Map.fetch!(settled, gap_label(name))]

      Map.has_key?(settled, gap_label(name)) ->
        unlinked(issue, gap, name, "its gap could not be filed")

      MapSet.member?(context.labels, gap_label(name)) ->
        unlinked(issue, gap, name, "the gaps wait on each other")

      MapSet.member?(context.epic_tickets, identifier) ->
        [identifier]

      true ->
        unlinked(issue, gap, name, "it is neither a gap of this review nor a ticket of #{issue.identifier}")
    end
  end

  defp unlinked(issue, gap, name, why) do
    Logger.warning("Epic review follow-up \"#{gap.title}\" for #{issue.identifier} names #{inspect(name)} as its blocker, but #{why}; filing it without that relation")

    []
  end

  defp create_follow_up(gap, blocked_by, %{issue: issue} = context, opts) do
    attrs = %{"title" => gap.title, "description" => gap.description, "blocked_by" => blocked_by}
    linear_context = %{issue: issue, comment_registry: context.comment_registry}
    # The follow-up is created in Symphony's record, which never waits on Linear, so no retry is needed.
    case AgentTools.Linear.create_follow_up(linear_context, attrs, Keyword.take(opts, [:creation])) do
      {:ok, response} ->
        {:ok, %{identifier: get_in(response, ["issue", "identifier"]), title: gap.title, blocked_by: blocked_by}}

      # The epic's record no longer lists the blocker under it: the follow-up is still filed, without it.
      {:error, {:blocked_by_not_sibling, unknown, _siblings}} ->
        unlinked(issue, gap, Enum.join(unknown, ", "), "Symphony's record does not list it under #{issue.identifier}")
        create_follow_up(gap, blocked_by -- unknown, context, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp epic_tickets(%Issue{sub_issues: sub_issues}) do
    sub_issues
    |> List.wrap()
    |> Enum.map(&sub_issue_label/1)
    |> Enum.filter(&is_binary/1)
    |> MapSet.new(&String.upcase/1)
  end

  defp gap_label(name), do: name |> String.trim() |> String.downcase()

  defp gap_tickets(outcome, issue, opts) do
    case Enum.filter(Map.get(outcome, :steps, []), &(&1.status == "fail")) do
      [] -> tickets(Map.get(outcome, :findings, []), &to_string/1, &finding_ticket(&1, outcome, issue, &2), outcome, opts)
      failed -> tickets(defect_groups(failed), &group_text/1, &group_ticket(&1, outcome, issue, &2), outcome, opts)
    end
  end

  # The failing steps, grouped by the defect each one rests on, in the order the answer lists them:
  # steps that name the same defect (a design check and the plan-level step that fails because of
  # it) are one gap, filed as one follow-up, so one cause is never two tickets with two runs on the
  # same files (TP-1143). A step that names no defect is a gap of its own.
  defp defect_groups(steps) do
    keyed = steps |> Enum.with_index() |> Enum.map(fn {step, index} -> {defect_key(step, index), step} end)

    keyed
    |> Enum.map(&elem(&1, 0))
    |> Enum.uniq()
    |> Enum.map(fn key -> for {^key, step} <- keyed, do: step end)
  end

  defp defect_key(%{defect: defect}, _index) when is_binary(defect), do: {:defect, gap_label(defect)}
  defp defect_key(_step, index), do: {:step, index}

  defp group_text(steps), do: Enum.map_join(steps, "\n", &step_text/1)

  defp group_ticket([step], outcome, issue, ci_log) when not is_map_key(step, :defect), do: step_ticket(step, outcome, issue, ci_log)
  defp group_ticket(steps, outcome, issue, ci_log), do: defect_ticket(steps, outcome, issue, ci_log)

  defp tickets(gaps, text, ticket, outcome, opts) do
    Enum.zip_with(gaps, gaps |> Enum.map(text) |> ci_logs(outcome, opts), ticket)
  end

  defp step_text(step), do: Enum.join([step.name, to_string(step.details) | List.wrap(step.evidence)], "\n")

  # A follow-up about a red CI quotes the failed jobs' logs, which Symphony reads itself on the
  # commit under review (`SymphonyElixir.GitHub.CiLog`): the agent's step names the check, the log
  # names the cause, so the run that takes the follow-up starts from the cause and not from a guess
  # at it (TP-1126). The commit's runs are read once, and only when a gap is about CI.
  defp ci_logs(texts, outcome, opts) do
    if Enum.any?(texts, &ci_gap?/1) do
      failed = failed_runs(outcome.sha, opts)
      Enum.map(texts, &if(ci_gap?(&1), do: ci_log_of(&1, failed, outcome.sha, opts), else: ""))
    else
      Enum.map(texts, fn _text -> "" end)
    end
  end

  defp ci_gap?(text), do: String.match?(text, @ci_gap)

  defp failed_runs(sha, opts) do
    case PullRequest.list_commit_runs(sha, ci_opts(opts)) do
      {:ok, runs} ->
        {:ok, Enum.filter(runs, &(is_binary(&1.id) and CiLog.failed?(&1.conclusion)))}

      {:error, reason} ->
        Logger.warning("Epic review could not read CI on #{short_sha(sha)} for its follow-up: #{inspect(reason)}")
        {:error, reason}
    end
  end

  defp ci_opts(opts), do: [cwd: Keyword.get(opts, :workspace)] ++ Keyword.take(opts, [:gh_runner])

  # The runs the gap names, else every failed run on the commit.
  defp runs_named(text, runs) do
    named = Enum.filter(runs, &Regex.match?(~r{/actions/runs/#{Regex.escape(&1.id)}(?!\d)}, text))
    Enum.take(if(named == [], do: runs, else: named), @ci_log_runs)
  end

  defp ci_log_of(text, {:ok, runs}, sha, opts), do: text |> runs_named(runs) |> ci_log_section(sha, opts)

  defp ci_log_of(_text, {:error, reason}, sha, _opts),
    do: "## CI log\n\n#{CiRefusal.describe_failure("Symphony could not read the CI runs of `#{short_sha(sha)}`.", reason)}\n\n"

  defp ci_log_section([], _sha, _opts), do: ""

  defp ci_log_section(runs, sha, opts) do
    "## CI log\n\nSymphony read the failed jobs of CI on `#{short_sha(sha)}`: the cause is in these lines, not in a job's name.\n\n" <>
      Enum.map_join(runs, "\n", &run_log(&1, opts)) <> "\n"
  end

  defp run_log(run, opts) do
    case CiLog.read(CiLog.repo_from_url(run.url) || "", {:run, run.id}, [failed_only: true, line_limit: @ci_log_lines] ++ ci_opts(opts)) do
      {:ok, read} ->
        Enum.map_join(read.jobs, "\n", &job_log(run, &1))

      {:error, reason} ->
        Logger.warning("Epic review could not read the failed log of run #{run.id}: #{inspect(reason)}")
        "### #{run_name(run)}\n\n#{run.url}\n\n#{CiRefusal.describe_failure("Symphony could not read this run's failed log.", reason)}\n"
    end
  end

  defp job_log(run, job) do
    """
    ### #{run_name(run)} › #{job.name || job.job_id}

    #{job.url || run.url}

    Failed steps: #{if job.failed_steps == [], do: "none named", else: Enum.join(job.failed_steps, ", ")}

    Annotations:

    #{if job.annotations == [], do: "- none", else: Enum.map_join(job.annotations, "\n", &("- " <> unfenced(&1)))}

    #{log_heading(job)}#{if job.truncated, do: " (of #{job.total_lines})", else: ""}:

    ```text
    #{log_tail(job.log)}
    ```
    """
  end

  defp log_heading(%{notice: notice} = job) when is_binary(notice), do: "#{notice}\n\nThe last #{log_lines(job)} lines of the whole job's log"
  defp log_heading(job), do: "The last #{log_lines(job)} lines of the failed steps' log"

  defp log_lines(%{total_lines: 0}), do: 0
  defp log_lines(job), do: job.last_line - job.first_line + 1

  defp run_name(run), do: run.workflow_name || "Run #{run.id}"

  defp unfenced(text), do: String.replace(text, "```", "'''")

  # The log's last `@ci_log_chars` characters: its end is where the cause is.
  defp log_tail(log) do
    log = unfenced(log)

    if String.length(log) > @ci_log_chars,
      do: "[... earlier lines cut ...]\n" <> String.slice(log, -@ci_log_chars, @ci_log_chars),
      else: log
  end

  defp step_ticket(step, outcome, issue, ci_log) do
    body = """
    #{ticket_intro(outcome, issue)}

    ## Failing step

    #{step.name}

    ```text
    #{fence_safe(step.details)}
    ```

    ## Evidence

    #{evidence_list(step.evidence)}

    #{ci_log}## Acceptance criteria

    - [ ] The step "#{step.name}" behaves as #{issue.identifier} describes on the default branch.
    - [ ] The epic's review passes this step when it runs #{issue.identifier} again.
    """

    %{
      title: title("Epic review fails: " <> step.name),
      description: body,
      gaps: List.wrap(Map.get(step, :gap)),
      blocked_by: Map.get(step, :blocked_by, [])
    }
  end

  # One follow-up for every failing step that rests on one defect: titled after the defect, with
  # each step's text and evidence, and each step an acceptance criterion, so the next review marks
  # them. It answers to every gap label its steps carry and waits on what any of them waits on,
  # except on one another.
  defp defect_ticket([first | _] = steps, outcome, issue, ci_log) do
    body = """
    #{ticket_intro(outcome, issue)}

    ## Defect

    #{first.defect}

    #{length(steps)} failing step(s) of the review rest on this defect: fixing it fixes each of them.

    ## Failing steps

    #{Enum.map_join(steps, "\n", &defect_step_section/1)}
    #{ci_log}## Acceptance criteria

    #{Enum.map_join(steps, "\n", &~s(- [ ] The step "#{&1.name}" behaves as #{issue.identifier} describes on the default branch.))}
    - [ ] The epic's review passes these steps when it runs #{issue.identifier} again.
    """

    gaps = steps |> Enum.flat_map(&List.wrap(Map.get(&1, :gap))) |> Enum.uniq_by(&gap_label/1)
    own = MapSet.new(gaps, &gap_label/1)

    blocked_by =
      steps
      |> Enum.flat_map(&Map.get(&1, :blocked_by, []))
      |> Enum.reject(&MapSet.member?(own, gap_label(&1)))
      |> Enum.uniq_by(&gap_label/1)

    %{title: title("Epic review fails: " <> first.defect), description: body, gaps: gaps, blocked_by: blocked_by}
  end

  defp defect_step_section(step) do
    """
    ### #{step.name}

    ```text
    #{fence_safe(step.details)}
    ```

    Evidence:

    #{evidence_list(step.evidence)}
    """
  end

  defp finding_ticket(finding, outcome, issue, ci_log) do
    body = """
    #{ticket_intro(outcome, issue)}

    ## Finding

    #{finding}

    ## Evidence

    #{outcome |> Map.get(:steps, []) |> Enum.flat_map(& &1.evidence) |> evidence_list()}

    #{ci_log}## Acceptance criteria

    - [ ] The finding above is fixed on the default branch.
    - [ ] The epic's review passes when it runs #{issue.identifier} again.
    """

    %{title: title("Epic review finding: " <> first_line(finding)), description: body, gaps: [], blocked_by: []}
  end

  defp ticket_intro(outcome, issue) do
    "The epic review of #{issue.identifier}#{url_suffix(issue)} failed on commit " <>
      "`#{short_sha(outcome.sha)}` (head of `#{outcome.ref}`). The full report is on #{issue.identifier}."
  end

  defp url_suffix(%Issue{url: url}) when is_binary(url), do: " (#{url})"
  defp url_suffix(_issue), do: ""

  # A follow-up is only ever filed from an outcome the agent answered, and every one of those carries
  # the sha the review read from the base branch.
  defp short_sha(sha) when is_binary(sha), do: String.slice(sha, 0, 12)

  # The checks of the epic's plan are its definition of done, so a `pass` that resolved none of
  # them, or left most of them unresolved, verified nothing (the rule TP-545 set for epic
  # verification). It is not a pass but a block: retried boundedly, then handed to the self-heal
  # lane, which takes it to a person when only a person can clear it. The checks are read again
  # here, so a plan a message changed during the run is the one judged.
  # A carried pass has no steps of its own: the checks were resolved by the review that earned it,
  # and re-judging an empty answer would block an epic that is already done.
  defp check_plan_checks(%{carried: true} = outcome, _issue), do: outcome

  defp check_plan_checks(%{verdict: :pass} = outcome, issue) do
    checks = plan_checks(issue)
    unresolved = Enum.reject(checks, &resolved?(&1, steps(outcome)))

    cond do
      checks == [] ->
        outcome

      length(unresolved) == length(checks) ->
        unresolved_checks(outcome, "The epic review answered pass without a verdict on #{plan_of(issue)}")

      length(unresolved) * 2 > length(checks) ->
        unresolved_checks(outcome, unresolved_reason(issue, checks, unresolved))

      true ->
        outcome
    end
  end

  defp check_plan_checks(outcome, _issue), do: outcome

  defp unresolved_checks(outcome, reason) do
    reason = reason <> ". The epic review passes only once it resolves the checks of the epic's plan: run the epic review again."

    Map.merge(outcome, %{verdict: :blocked, reason: reason})
  end

  defp plan_of(issue), do: "any check of #{issue.identifier}'s plan"

  defp unresolved_reason(issue, checks, unresolved) do
    {named, rest} = Enum.split(unresolved, @named_checks_limit)
    more = if rest == [], do: "", else: " and #{length(rest)} more"

    "The epic review answered pass but did not resolve #{length(unresolved)} of the #{length(checks)} checks of " <>
      "#{issue.identifier}'s plan: #{Enum.map_join(named, ", ", & &1.id)}#{more}"
  end

  defp resolved?(check, steps), do: Enum.any?(steps_for(check, steps), &(&1.status in @resolved_statuses))

  # A check is met when at least one step resolves it and every step that names it passed.
  defp met?(check, steps) do
    case steps_for(check, steps) do
      [] -> false
      named -> Enum.all?(named, &(&1.status == "pass"))
    end
  end

  defp steps_for(check, steps), do: Enum.filter(steps, &(Map.get(&1, :check) == check.id))

  defp steps(outcome), do: Map.get(outcome, :steps, [])

  # Each check of the plan the review found met is proved on the epic, on the commit it judged: once
  # per check and commit (`SymphonyElixir.TicketChecks.prove/4`), so a review run again on the same
  # commit records nothing twice.
  defp prove_met_checks(issue, outcome, opts) do
    steps = steps(outcome)
    record_opts = [head_sha: outcome.sha, run_id: epic_run_id(issue, opts, outcome.sha)]

    results =
      for check <- plan_checks(issue), met?(check, steps) do
        proof = %{check_id: check.id, by: "qa", details: proof_details(steps_for(check, steps), outcome.sha)}
        {check.id, TicketChecks.prove(repo_key(issue, opts), issue.id, proof, record_opts)}
      end

    failed = for {id, {:error, reason}} <- results, do: "#{id} (#{inspect(reason)})"

    if failed != [], do: Logger.warning("Epic review could not record the proof of #{Enum.join(failed, ", ")} for #{issue_label(issue)}")

    :ok
  end

  defp proof_details(steps, sha) do
    text = "Epic review on #{short_sha(sha)}: " <> Enum.map_join(steps, "; ", &step_proof/1)

    String.slice(text, 0, @proof_details_limit)
  end

  defp step_proof(%{details: details} = step) when is_binary(details) and details != "", do: "#{step.name}: #{details}"
  defp step_proof(step), do: step.name

  # Every move goes through the one writer. The entry move's origin is the waiting state, the pass
  # and gaps moves' is `Epic Review`; the table in `SymphonyElixir.TransitionGuard` defines those
  # edges and is tested directly.
  defp move(issue, settings, opts, signal, extra) do
    ctx = Map.merge(%{settings: settings, repo_key: repo_key(issue, opts)}, extra)
    target = TransitionGuard.target(signal, ctx)
    move = fn -> TransitionGuard.perform(issue.id, signal, ctx, tracker_opts(opts)) end

    case with_linear_retry(move, "moving #{issue.identifier} to #{target} after its epic review", verdict_move_opts(opts)) do
      :ok ->
        record_move_signal(issue, opts, signal, Map.put(extra, :target, target))
        :ok

      {:error, reason} ->
        {:error, {:epic_review_move_failed, signal, reason}}
    end
  end

  defp tracker_opts(opts) do
    case Keyword.get(opts, :tracker) do
      nil -> []
      tracker -> [tracker: tracker]
    end
  end

  # The review run gave the verdict, so its event names that run, the one its QA agent ran as.
  defp record_verdict(issue, opts, sha, outcome) do
    TicketSignals.record_verdict(repo_key(issue, opts), issue.id, @verdict_kind, sha, outcome, %{}, run_id: epic_run_id(issue, opts, sha))
  end

  defp epic_run_id(issue, opts, sha), do: Keyword.get(opts, :run_id) || "epic-review-#{issue.identifier}-#{String.slice(to_string(sha), 0, 12)}"

  defp record_move_signal(issue, opts, signal, extra) do
    details =
      extra
      |> Map.take([:target, :reason, :carried, :filed])
      |> Map.put(:signal, to_string(signal))

    TicketSignals.record(repo_key(issue, opts), issue.id, @verdict_kind, details)
  end

  # The newest verdict bound to the commit under review, or nil. A `pass` bound to it is carried
  # (`carried_outcome/4`); a `blocked` one counts toward the bounded retry.
  defp verdict_for_commit(issue, opts, sha) do
    issue
    |> verdicts(opts)
    |> Enum.find(&(&1.head_sha == sha))
  end

  defp verdicts(issue, opts), do: Handoff.verdicts(repo_key(issue, opts), issue.id, @verdict_kind)

  defp publish_report(issue, outcome, target_state, filed, opts) do
    report =
      outcome
      |> Map.merge(%{target_state: target_state, target_issue: issue.identifier, filed: filed})
      |> Report.render()

    case Report.publish(issue, report, Keyword.take(opts, [:linear_client, :settings])) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Failed to publish the epic review report for #{issue_label(issue)}: #{inspect(reason)}")
    end
  end

  defp run_outcome(result, tokens, playbooks, checks) do
    %{
      verdict: result.verdict,
      summary: result.summary,
      steps: Map.get(result, :steps, []),
      findings: Map.get(result, :findings, []),
      reason: Map.get(result, :reason),
      needs_person: Map.get(result, :needs_person, false),
      needs_dev_server: Map.get(result, :needs_dev_server, false),
      covered_by: Map.get(result, :covered_by),
      tokens: tokens,
      playbooks: playbook_kinds(playbooks),
      checks: checks
    }
    |> Map.merge(Map.take(result, [:cause, :gaps]))
  end

  # An agent that could not run at all: a usage limit holds the ticket and starts it again once the
  # limit resets, anything else is a block (retried boundedly, then self-healed, which classifies the
  # block by its cause — `SymphonyElixir.SelfHeal`).
  defp error_outcome(reason, tokens, checks) do
    case QaAgent.usage_limit(reason) do
      %{} = info ->
        %{usage_limit: info}

      nil ->
        %{verdict: :blocked, cause: reason, reason: QaAgent.blocked_reason(reason), tokens: tokens, checks: checks}
    end
  end

  defp manifest_at(workspace, sha, opts) do
    case Keyword.get(opts, :read_manifest, &RepoManifest.read/2).(workspace, sha) do
      {:ok, manifest} -> manifest
      {:error, _none} -> nil
    end
  end

  defp playbooks(issue, settings, manifest) do
    playbooks = Selection.playbooks(settings.auto_review, [manifest: manifest] ++ Verification.selection_opts(settings))
    labels = labels(issue)

    case Enum.filter(playbooks, &((@label_prefix <> &1.kind) in labels)) do
      [] -> playbooks
      labelled -> labelled
    end
  end

  defp labels(issue), do: issue |> Issue.label_names() |> Enum.map(&(&1 |> String.trim() |> String.downcase()))

  defp playbook_kinds(playbooks), do: Enum.map(playbooks, & &1.kind)

  defp check(:artifacts, %Issue{sub_issues: sub_issues}) do
    count = length(List.wrap(sub_issues))

    %{name: :artifacts, status: :ok, detail: "all #{count} sub-issue(s) terminal"}
  end

  defp check(:comments, %Issue{} = issue) do
    comments = List.wrap(issue.comments)

    case comments do
      [] -> %{name: :comments, status: :ok, detail: "no comment on the epic to account for"}
      _comments -> %{name: :comments, status: :attention, detail: "#{length(comments)} comment(s) to account for, the newest from #{comment_author(List.last(comments))}"}
    end
  end

  defp check(:pull_requests, issue) do
    urls = pull_request_urls(issue)

    case urls do
      [] -> %{name: :pull_requests, status: :ok, detail: "no pull request of the epic's own: its sub-tickets carry theirs"}
      urls -> %{name: :pull_requests, status: :attention, detail: "#{length(urls)} pull request(s) recorded on the epic: #{Enum.join(urls, ", ")}"}
    end
  end

  defp check(:plan_checks, %Issue{} = issue) do
    case plan_checks(issue) do
      [] ->
        %{name: :plan_checks, status: :attention, detail: "the epic holds no checks in Symphony's record: the review judges it from its ask, plan documents and journeys"}

      checks ->
        open = Enum.count(checks, &(&1.state == :open))
        %{name: :plan_checks, status: :ok, detail: "#{length(checks)} check(s) of the epic's plan for the review to resolve, #{open} still open"}
    end
  end

  defp comment_author(%{author: author}) when is_binary(author) and author != "", do: author
  defp comment_author(_comment), do: "unknown"

  defp pull_request_urls(issue), do: issue |> TicketPullRequest.current_urls() |> Enum.uniq()

  # The checks of the epic's current plan, the ones nobody waived: what the review resolves. An epic
  # that was never groomed holds none.
  defp plan_checks(%Issue{id: id}), do: id |> TicketChecks.list() |> Enum.reject(&(&1.state == :waived))

  defp terminal_states(settings) do
    case Map.get(settings, :tracker) do
      %{terminal_states: states} when is_list(states) -> states
      _tracker -> []
    end
  end

  defp waiting_state(settings), do: SubIssueWait.state(settings)

  defp in_state?(%Issue{state: state}, expected) when is_binary(state) and is_binary(expected),
    do: normalize_state(state) == normalize_state(expected)

  defp in_state?(_issue, _expected), do: false

  defp normalize_state(state), do: state |> String.trim() |> String.downcase()

  defp sub_issue_label(sub_issue), do: Map.get(sub_issue, :identifier) || Map.get(sub_issue, :id)

  defp verdict_reason(%{findings: [first | _]}, _default) when is_binary(first), do: first
  defp verdict_reason(%{reason: reason}, _default) when is_binary(reason) and reason != "", do: reason
  defp verdict_reason(_outcome, default), do: default

  defp evidence_list([]), do: "The review recorded no evidence for this; see the step details."
  defp evidence_list(links), do: Enum.map_join(links, "\n", &("- " <> &1))

  defp fence_safe(text) do
    text = text |> to_string() |> String.replace("```", "'''")

    if byte_size(text) > @details_limit, do: binary_part(text, 0, @details_limit) <> "\n[... truncated ...]", else: text
  end

  defp first_line(text), do: text |> to_string() |> String.split("\n", parts: 2) |> hd()

  defp title(text), do: text |> String.slice(0, @title_limit) |> String.trim()

  defp git(opts), do: Keyword.get(opts, :git, &default_git/2)

  defp default_git(args, cwd), do: Workspace.safe_git(["-C", cwd | args], stderr_to_stdout: true)

  # A caller's own `:max_wait_ms` still wins.
  defp verdict_move_opts(opts) do
    Keyword.update(
      opts,
      :linear_retry_opts,
      [max_wait_ms: @verdict_move_max_wait_ms],
      &Keyword.put_new(&1, :max_wait_ms, @verdict_move_max_wait_ms)
    )
  end

  defp with_linear_retry(fun, label, opts) do
    TransientRetry.run(fun, opts |> Keyword.get(:linear_retry_opts, []) |> Keyword.put(:label, label))
  end

  defp repo_key(issue, opts), do: Keyword.get(opts, :repo_key) || Map.get(issue, :repo_key)

  defp issue_label(%Issue{identifier: identifier}) when is_binary(identifier), do: identifier
  defp issue_label(%Issue{id: id}), do: inspect(id)
end
