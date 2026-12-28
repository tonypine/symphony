defmodule SymphonyElixir.QaVerification do
  @moduledoc """
  The `QA` state's verification run.

  A `QA` ticket is dispatched by the poll loop like any other active ticket; this
  module turns that dispatch into a QA pass instead of an executor run. Its guards run here, on
  Symphony's clone of the repository at the pull request's head (`run_on_host/2`), and its agent
  (the prompt of `SymphonyElixir.QaAgent` and its playbook selection) runs on a host, through the
  runner's `ui_*` tools (`SymphonyElixir.RemoteRuns.QaPass`), from the user's point of view.

  The run starts whatever CI's state is: CI runs beside it and gates the merge, which needs both
  green CI and a pass. Only a head red on a failure of its own is rerun or fixed first
  (`SymphonyElixir.PrDecision`), and CI failing while the pass runs never ends it. Its verdict is
  recorded bound to the head SHA it judged, then performed
  through the one writer, `SymphonyElixir.TransitionGuard`:

    * `pass` -> `Merging`
    * `pass` with `scope: none` (nothing to judge on screen, by the agent's answer or by
      `SymphonyElixir.QaPolicy`) -> `Merging` with the reason in the report, only when the pass built,
      started the app; otherwise `inconclusive`
    * `fail` -> `Rework`, with the report on the ticket for the next run
    * `inconclusive` (the QA run's own omission: the agent answered `inconclusive`, a stepped
      pass's review still asked for a recheck after its last round, or a `scope: none` pass whose app
      never started) -> rerun once on the same change, then a Needs Decision hold in `QA`; never the
      self-heal lane, since nothing in the environment is broken
    * skip (the deterministic docs-only/internal-only rule, `SymphonyElixir.QaPolicy`) -> `Merging`
    * a pass that would run on a head whose QA seed and fixtures miss the state a QA check of the
      plan is walked on (`SymphonyElixir.QaState`, the second guard after Code Review's) -> `Rework`
      with a finding per check, before any QA host or session is taken
    * no open pull request, or a PR whose diff GitHub reports empty -> a Needs Decision hold in `QA`
      (`SymphonyElixir.ClosedPullRequest`), with no verdict recorded: an empty diff means there is
      no change to verify, never a docs-only one. A workspace that finds nothing to verify while
      GitHub's diff is not empty is out of sync: it is re-synced once, and one that still finds
      nothing pauses the ticket on a reason the Director releases with Unblock
      (`SymphonyElixir.EmptyChange`)
    * `blocked` (tooling or environment) -> retried boundedly on the same change, then the self-heal
      lane when the QA tools raised the block themselves or only a person can clear it, else a Needs
      Decision hold in `QA`: a block nothing names as broken gets no fix ticket
    * a `blocked` or `inconclusive` pass on the QA agent's own account (no CI rejection, nothing for
      the self-heal lane, not `unprovable`) -> first the Conductor's turn at `after_qa_blocked`
      (`SymphonyElixir.Conductor.route_blocked_qa/3`), once the verdict is recorded and the report
      published: its route sends the ticket to `Rework` with its finding (`qa_blocked_rework`) or to
      one more pass, its question holds the ticket so Symphony asks none of its own, and a stage it
      moved the ticket to itself (its `move`) is left as it is. A Conductor
      that is off, fails or routes nothing leaves the retry and the question as they are
    * a step the pass cannot prove here (`unprovable`: it needs the app on a pass the diff did not
      select the app's playbook for, or the project's own server on a repo whose setup rules a dev
      server out of a pass none of whose playbooks runs it,
      `SymphonyElixir.SelfHeal.dev_server_ruled_out/2`) -> decided by the other steps, the
      steps a recorded test proves and CI: a failing step fails, a passing one passes, and with nothing left to prove
      a Needs Decision hold in `QA` at once, recommending a merge without a QA result; a
      `needs_dev_server` block on such a pass makes its blocked steps unprovable instead of filing a
      dev-server repair. A block that names its own cause (a person to ask, the ticket that covers
      it, a QA tool's own failure, the project's server) stays that block
    * a `fail` on a head whose CI failed too -> `Rework` as any fail: the one rework run answers QA's
      findings and is told the CI failure (`SymphonyElixir.PrWatch.ci_failure_for_run/2`)
    * a block, or an `inconclusive` pass, on a head the PR and CI watcher reads as red on a failure of
      its own, and any of the three on a head that conflicts with the base branch -> `blocked` with the
      component `ci`, the ticket left in `QA` for the watcher to route (a rerun, then CI Fix, or a
      conflict fix)
    * a pass on an earlier head of the pull request, when what was pushed since reaches no client QA
      walks (`SymphonyElixir.QaPolicy.fix_decision/3`) and the plan has no open check only QA proves ->
      carried to the new head and on to `Merging` with no session, its proofs kept; a push that does
      reach one is walked again
    * a provider usage limit, or a model API the agent could not reach -> no verdict and no report:
      the run comes back as `{:error, {:usage_limited, info}}`, and the orchestrator holds it until
      the limit resets (SPEC §8.4.1)

  A pass's attempts count the passes in a row that reached no result on the ticket's current
  change: since its last coding run ended, whatever head each judged
  (`SymphonyElixir.TicketState.qa_verdicts_without_result_in/1`), so a merge of the base branch into
  the pull request starts no new count.

  A walkthrough step or plan check a recorded test proves is proved: a test proof is complete when
  it is recorded, and CI runs the test on the pull request and gates the merge. The pass neither
  reads nor waits for CI on a proof's account: the proved steps reach the agent as proved, named
  with their tests and not walked (`SymphonyElixir.QaPreCheck`), and each is one line of the
  report's `### Pre-checks`.

  QA is journey-driven: the prompt carries the ticket's user walkthrough and acceptance criteria
  (the epic plan, where one exists, is the parent the QA agent reads with its Linear tools), and the
  agent judges the outcome as a careful engineer testing their own feature, not by executing a
  script.

  A verdict also judges the findings an agent resolved (`SymphonyElixir.TicketEvents.findings/1`).
  A `pass` confirms every finding resolved and awaiting QA, each with a `finding.confirmed` naming
  its resolution and the head the pass judged: every resolution the ticket holds was recorded on
  that head or an earlier one. A `fail` records each report finding whose `class`, `step` and
  `viewport` match a resolved finding's (the step named and equal ignoring case, the viewport equal
  or absent on both) with `supersedes` naming that finding's resolution, which reopens it; each
  resolution is superseded by one report finding at most, the newest finding first.
  """

  require Logger

  alias SymphonyElixir.{
    ClosedPullRequest,
    Conductor,
    Config,
    DecisionMove,
    DecisionRequest,
    EmptyChange,
    ErrorSentence,
    Handoff,
    MergeConfirmation,
    PrWatch,
    QaPolicy,
    QaPreCheck,
    QaState,
    Questions,
    RunStore,
    SelfHeal,
    TicketChecks,
    TicketEvents,
    TicketItems,
    TicketJourney,
    TicketPullRequest,
    TicketSignals,
    TicketState,
    TransitionGuard,
    Walkthrough
  }

  alias SymphonyElixir.GitHub.PullRequest
  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.QaAgent
  alias SymphonyElixir.QaAgent.{DesignReferences, EarlierPasses, Report, Selection, Steps, Verdict}
  alias SymphonyElixir.RemoteRuns.{HostFaults, QaPass, SteppedQa}
  alias SymphonyElixir.Repo.Fetcher
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{QaSteps, QaTarget}
  alias SymphonyElixir.TicketEvents.VerdictFacts

  @verdict_kind "qa"
  @run_kind "qa"
  @max_blocked_attempts 2
  # The playbooks that drive an app with a window of its own.
  @windowed_playbooks ~w(macos_app web)
  # What a pass whose plan leaves an opening unnamed is recorded `blocked` on.
  @plan_component "plan"
  @max_inconclusive_attempts 2
  @ci_component "ci"
  @run_again "Run QA again"
  @acceptance_heading ~r/^\s*\#{1,6}\s+Acceptance criteria\s*:?\s*$/i
  @any_heading ~r/^\s*\#{1,6}\s+\S/

  @doc """
  Verifies `issue`, a `QA` ticket, with its guards on Symphony's clone of its repository at the pull request's head
  (`SymphonyElixir.RemoteRuns.QaPass.head/2`) in place of a workspace: no workspace, hook or dev
  server is built on this Mac. A guard that ends the pass records its outcome and dispatches
  nothing; one that lets it go sends the pass to a host
  (`SymphonyElixir.RemoteRuns.QaPass.dispatch/4`). A ticket with no open pull request pauses on a
  person's decision. A head the clone cannot fetch is the run's error, retried as a failed run, never a
  verdict. No workspace is re-synced: a local diff GitHub disagrees with fetches the clone's origin
  once (`opts[:fetch_origin]`, `SymphonyElixir.Repo.Fetcher.fetch_origin/1` by default), reads the
  head again and decides again, and one that still disagrees pauses the ticket.

  `opts`: `:settings` (required), `:repo_key`; `opts[:qa_policy]` and `opts[:tracker]` override
  the skip policy and the tracker (tests, a fake), `opts[:conductor]` the Conductor's turn after a
  pass that could not judge the change (`(Issue.t(), repo_key) ->
  SymphonyElixir.Conductor.blocked_qa_route()`, default `SymphonyElixir.Conductor.route_blocked_qa/3`),
  and `opts[:merge_conductor]` the `before_merge` turn of a pass the merge gate holds on open checks
  (`(Issue.t(), repo_key) -> SymphonyElixir.Conductor.gate_turn()`, default
  `SymphonyElixir.Conductor.before_merge_held/3`).
  """
  @spec run_on_host(Issue.t(), keyword()) :: :ok | {:error, term()}
  def run_on_host(%Issue{} = issue, opts) do
    settings = Keyword.fetch!(opts, :settings)

    case TicketPullRequest.current_url(issue, repo_key(issue, opts)) do
      nil ->
        hold(issue, opts, nil, ClosedPullRequest.missing_cause(issue, repo_key(issue, opts)))

      pr_url ->
        with {:ok, %{clone: clone, head: head}} <- QaPass.head(issue, repo_key(issue, opts)),
             do: verify_change(issue, clone, Keyword.put(opts, :pr_url, pr_url), settings, head, pr_url)
    end
  end

  defp build_report(%{command: command, exit_status: status, output: output}) do
    "Symphony ran the build command `#{command}` on the QA host and it exited with status #{status}. " <>
      "The end of its output:\n\n```\n#{String.trim(output)}\n```"
  end

  defp build_failed_outcome(%{command: command, exit_status: status} = build) do
    %{
      verdict: :fail,
      summary: build_report(build),
      steps: [],
      findings: [build_finding(command, status)],
      checks: [],
      reason: nil,
      needs_person: false,
      playbooks: []
    }
  end

  defp build_finding(command, status),
    do: "The app does not build on this commit: `#{command}` exits with status #{status}. Fix the build; its output is in the QA report."

  # A pass on a host whose change did not build there (a `build` fault, `HostFaults.build_failure/1`)
  # fails to Rework with the build's output, whatever the agent recorded: a `fail` keeps its own
  # findings beside the build's, and anything else is replaced by the build failure. It never
  # becomes a fix ticket of the environment.

  @doc """
  The `fail` a pass on a host makes of a change that did not build there (`build`,
  `HostFaults.build_failure/1`), whatever the agent recorded (`verdict`, its `qa_verdict`
  arguments): a `fail` keeps its own findings beside the build's, and anything else is replaced by
  the build failure, whose summary carries the build's output. A ticket's pass sends it to Rework;
  an epic review's files it as a follow-up, as it does a red base branch.
  """
  @spec host_build_outcome(map() | nil, HostFaults.build_failure()) :: map()
  def host_build_outcome(verdict, build) do
    built = build_failed_outcome(build)

    case Verdict.from_map(verdict) do
      {:ok, %{verdict: :fail} = result} ->
        build_details = for line <- built.findings, do: %{line: line, step: nil, viewport: nil, evidence: []}
        details = Map.get(result, :finding_details, []) ++ build_details
        findings = Enum.uniq(QaAgent.failure_findings(result) ++ built.findings)
        Map.merge(result, %{summary: result.summary <> "\n\n" <> built.summary, findings: findings, finding_details: details, reason: nil, needs_person: false})

      _no_fail ->
        %{built | summary: "The change did not build on the QA host (#{build.product}), so QA judged nothing on it. " <> built.summary}
    end
  end

  @doc """
  Whether `issue` is the ticket this module verifies: one in the configured QA state. Every
  other ticket belongs to the executor run (or another state's own run).
  """
  @spec qa_run?(Issue.t(), map()) :: boolean()
  def qa_run?(%Issue{state: state}, settings) when is_binary(state) do
    normalize_state(state) == normalize_state(settings.tracker.qa_state)
  end

  def qa_run?(_issue, _settings), do: false

  @doc """
  Whether the ticket's newest `qa` verdict is a pass that judged another head than `head`: whether it
  covers `head` too is for the QA state to decide (`SymphonyElixir.CiFix.return_state/5`).
  """
  @spec passed_other_head?(String.t() | nil, String.t() | nil, String.t() | nil) :: boolean()
  def passed_other_head?(repo_key, issue_id, head) do
    is_binary(head) and match?(%{outcome: "pass", head_sha: judged} when judged != head, latest_verdict(repo_key, issue_id))
  end

  @doc """
  The journey context for `issue`: its `## User walkthrough` when it has one, with its steps and the
  proof the implementer recorded for each as an `evidence` event (`SymphonyElixir.Walkthrough`),
  else its acceptance criteria, else nothing but the
  instruction to derive them. The QA prompt renders this, so the run knows what to verify from the
  user's point of view and which steps a named test proves instead.

  A groomed ticket's journey is its plan's QA checks (`SymphonyElixir.TicketJourney.journey/2`), and
  its description is not read.

  `label` names whose plan the journeys come from in the source phrase: the ticket for the QA
  state's own run (the default), and the epic for the epic review of a plan parent
  (`SymphonyElixir.EpicReview`), so the prompt reads right about which issue carries them.
  """
  @spec journey(Issue.t(), String.t()) ::
          %{required(:source) => String.t(), required(:text) => String.t() | nil, required(:steps) => [Walkthrough.step()], optional(:groomed) => true}
  def journey(issue, label \\ "the ticket"),
    do: TicketJourney.journey(issue, label) || journey_for(issue, label)

  defp journey_for(%Issue{description: description} = issue, label) when is_binary(description) do
    cond do
      text = Walkthrough.section(description) ->
        steps = text |> Walkthrough.steps() |> Walkthrough.with_recorded_proofs(Walkthrough.recorded_proofs(issue.id))
        %{source: "#{label}'s `## User walkthrough`", text: text, steps: steps}

      text = section(description, @acceptance_heading) ->
        %{source: "#{label}'s acceptance criteria", text: text, steps: []}

      true ->
        %{source: "#{label}'s walkthrough and acceptance criteria", text: nil, steps: []}
    end
  end

  defp journey_for(_issue, label), do: %{source: "#{label}'s walkthrough and acceptance criteria", text: nil, steps: []}

  defp verify_change(issue, workspace, opts, settings, head, pr_url) do
    case pass_covering(issue, workspace, opts, settings, head) do
      nil -> decide(issue, workspace, opts, settings, head, pr_url)
      reason -> carry(issue, opts, settings, head, reason)
    end
  end

  defp decide(issue, workspace, opts, settings, head, pr_url) do
    policy = Keyword.get(opts, :qa_policy, QaPolicy)

    case policy.decide(issue, settings, workspace: workspace, repo_key: repo_key(issue, opts), sha: head) do
      {:skip, reason} -> skip(issue, opts, settings, head, reason)
      {:nothing_to_verify, _reason} -> nothing_to_verify(issue, workspace, opts, settings, head, pr_url)
      {:run, playbooks, _reason} -> gate_state(issue, workspace, opts, settings, head, playbooks)
    end
  end

  # The second guard of the QA seed and fixtures check (`SymphonyElixir.QaState`; Code Review's
  # approve is the first): a ticket that reached QA another way, on a head not checked yet, goes back
  # to Rework with a finding per check when state is missing, before any QA host or session is taken.
  defp gate_state(issue, workspace, opts, settings, head, playbooks) do
    case QaState.gate(issue, workspace, head, repo_key: repo_key(issue, opts), run_id: qa_run_id(issue, opts, head)) do
      :go ->
        run_agent(issue, workspace, opts, settings, head, playbooks, QaPreCheck.proved(TicketJourney.proof_steps(issue)))

      {:rework, reason} ->
        Logger.warning("QA for #{issue_label(issue)} head=#{head} goes back to Rework without a QA session: #{reason}")
        move(issue, opts, settings, :qa_fail, %{reason: reason})
    end
  end

  # A local "nothing to verify" is asked of GitHub before anything else (`SymphonyElixir.EmptyChange`):
  # only GitHub's own empty diff asks the Restart-or-Cancel question. A non-empty one means the
  # clone is out of sync: it is fetched again once and the run decides again, and a clone that
  # still finds nothing pauses the ticket on a reason the Director releases with Unblock. A diff
  # GitHub cannot answer is a block, retried like any other.
  defp nothing_to_verify(issue, workspace, opts, settings, head, pr_url) do
    empty_opts = [repo_key: repo_key(issue, opts), run: "QA"] ++ Keyword.take(opts, [:gh_runner])

    case EmptyChange.check(issue, pr_url, head, empty_opts) do
      {:empty, heads} ->
        hold(issue, opts, head, {:no_change, pr_url, heads})

      {:not_empty, heads} ->
        out_of_sync(issue, workspace, opts, settings, {heads, pr_url}, empty_opts)

      {:error, reason} ->
        cause = ErrorSentence.describe_failure("Symphony could not read GitHub's diff of the pull request.", reason)
        blocked(issue, opts, settings, head, blocked_outcome(cause, %{}))
    end
  end

  defp out_of_sync(issue, clone, opts, settings, {heads, pr_url}, empty_opts) do
    if Keyword.get(opts, :qa_change_resynced, false),
      do: EmptyChange.pause(issue, heads, empty_opts),
      else: refetch_clone(issue, clone, Keyword.put(opts, :qa_change_resynced, true), settings, {heads, pr_url}, empty_opts)
  end

  # A pass decides on Symphony's clone, which no workspace sync touches: its origin (the base
  # branch with it) is fetched again once, the pull request's head read again, and the pass
  # decides again.
  defp refetch_clone(issue, clone, opts, settings, {heads, pr_url}, empty_opts) do
    with {_fetched, 0} <- Keyword.get(opts, :fetch_origin, &Fetcher.fetch_origin/1).(clone),
         {:ok, %{clone: clone, head: head}} <- QaPass.head(issue, repo_key(issue, opts)) do
      verify_change(issue, clone, opts, settings, head, pr_url)
    else
      {output, status} when is_integer(status) ->
        Logger.warning("#{issue_label(issue)}'s clone could not fetch its origin again (status #{status}): #{String.trim(output)}")
        EmptyChange.pause(issue, heads, empty_opts)

      {:error, _reason} = error ->
        error
    end
  end

  # With no open pull request there is no change to verify; an empty diff has nothing to verify
  # either. Neither is a verdict on the change, so none is recorded and the ticket does not move: it
  # pauses in QA on a person's decision.
  defp hold(issue, opts, head, cause) do
    Logger.warning("Not verifying #{issue_label(issue)} head=#{head}: #{inspect(cause)}")

    case ClosedPullRequest.pause(issue, cause, Keyword.put(opts, :repo_key, repo_key(issue, opts))) do
      :ok -> :ok
      {:error, reason} -> {:error, {:qa_hold_failed, reason}}
    end
  end

  # Why a pass the ticket already has covers `head`, or nil when QA has to walk it. One on this very head
  # does. So does the ticket's newest verdict when it is a pass on an earlier head and what was pushed
  # since, by a CI Fix or a rework, reaches no client QA walks: the verdict and its proofs are QA's, and
  # only a change of what they were taken on revokes them. A check only QA proves that is open (the plan
  # was rewritten, a finding reopened it) is not covered by any earlier pass.
  defp pass_covering(issue, workspace, opts, settings, head) do
    repo_key = repo_key(issue, opts)

    if match?(%{outcome: "pass"}, verdict_for_head(repo_key, issue.id, head)),
      do: "QA already passed this head",
      else: earlier_pass_covering(latest_verdict(repo_key, issue.id), issue, workspace, opts, settings, head)
  end

  defp earlier_pass_covering(%{outcome: "pass", head_sha: passed_head}, issue, workspace, opts, settings, head) when is_binary(passed_head) do
    policy = Keyword.get(opts, :qa_policy, QaPolicy)
    policy_opts = [workspace: workspace, repo_key: repo_key(issue, opts), sha: head, passed_head: passed_head]

    with [] <- TicketJourney.owed_by_qa(issue),
         {:keep, reason} <- policy.fix_decision(issue, settings, policy_opts) do
      "QA passed #{short(passed_head)}, and the pushes since do not touch what it tested: #{reason}"
    else
      {:walk, reason} ->
        Logger.info("QA walks #{issue_label(issue)} again head=#{head}: the pushes since its pass on #{passed_head} touch what it tested: #{reason}")
        nil

      [_ | _] ->
        nil
    end
  end

  defp earlier_pass_covering(_verdict, _issue, _workspace, _opts, _settings, _head), do: nil

  defp short(head), do: String.slice(head, 0, 8)

  # The pass is recorded on the head it now covers, so the next push is compared with that one. A merge
  # a person already confirmed under this pass is not asked again.
  defp carry(issue, opts, settings, head, reason) do
    Logger.info("QA carried the earlier pass for #{issue_label(issue)} head=#{head}; not verifying again: #{reason}")
    confirmed? = merge_confirmed?(issue, opts)
    repo_key = repo_key(issue, opts)
    # No run gave the carried verdict, so it names none.
    if passed_other_head?(repo_key, issue.id, head), do: TicketSignals.record_verdict(repo_key, issue.id, @verdict_kind, head, "pass", %{carried: true, reason: reason})
    publish_report(issue, opts, head, carried_outcome(reason), "Merging", false)

    merge_entry(issue, opts, settings, :qa_pass, %{reason: "the earlier QA pass still covers this head", carried: true, confirmed: confirmed?}, %{
      recommendation: "the earlier QA pass still covers this head; ready to merge",
      qa: "carried forward: #{reason}"
    })
  end

  # Whether the ticket entered Merging since its newest QA pass.
  defp merge_confirmed?(issue, opts) do
    issue
    |> qa_events(opts)
    |> Enum.reverse()
    |> Enum.find(&(entered_merging?(&1) or qa_verdict?(&1)))
    |> then(&(&1 != nil and entered_merging?(&1)))
  end

  defp entered_merging?(%{type: type, payload: payload}), do: type == "phase.entered" and Map.get(payload, :to) == TransitionGuard.target(:qa_pass, %{})
  defp qa_verdict?(%{type: type, payload: payload}), do: type == "verdict.recorded" and Map.get(payload, :kind) == @verdict_kind

  defp carried_outcome(reason) do
    %{
      verdict: :pass,
      summary: "carried forward: #{reason}",
      steps: [],
      findings: [],
      reason: nil,
      needs_person: false,
      playbooks: []
    }
  end

  # The same hybrid skip rule the Code Review verdict applied, seen from the QA state: a docs-only
  # or internal-only diff lands in `Merging` with the reason recorded, and no agent runs.
  defp skip(issue, opts, settings, head, reason) do
    record_verdict(issue, opts, head, "skip")
    publish_report(issue, opts, head, %{verdict: :skip, reason: reason, steps: [], findings: []}, "Merging", false)
    Logger.info("Skipping QA for #{issue_label(issue)} head=#{head}: #{reason}")

    merge_entry(issue, opts, settings, :qa_skip, %{reason: reason}, %{
      recommendation: "no QA run applies to this diff; ready to merge",
      qa: "QA skipped: #{reason}"
    })
  end

  defp run_agent(issue, _workspace, opts, settings, head, [], proofs) do
    blocked(issue, opts, settings, head, blocked_outcome("no QA playbook applies to this change", %{checks: QaPreCheck.report_checks(proofs)}))
  end

  # A check whose app could only be opened on a guess is the plan's to name: the pass ends blocked,
  # with no host taken, and the Conductor's turn after it writes the plan again and runs QA again.
  defp run_agent(issue, clone, opts, settings, head, playbooks, proofs) do
    case unnamed_openings(issue, clone, opts, head, playbooks) do
      [] ->
        run_passes(issue, clone, opts, settings, head, playbooks, proofs)

      unnamed ->
        cause =
          "The plan does not say how to open the app, and Symphony never picks it: #{Enum.map_join(unnamed, "; ", &String.trim_trailing(&1, "."))}. " <>
            "Write the plan again with each named on its check, then run QA again (`rerun`)."

        checks = QaPreCheck.report_checks(proofs)
        extra = %{component: @plan_component, sent_back: sent_back?(issue, opts), checks: checks}
        blocked(issue, opts, settings, head, blocked_outcome(cause, extra))
    end
  end

  # Whether a pass on the same change ended for this cause before.
  defp sent_back?(issue, opts) do
    issue |> qa_events(opts) |> TicketState.qa_verdicts_without_result_in() |> Enum.any?(&(Map.get(&1.details, :component) == @plan_component))
  end

  # What the checks each pass would walk leave unnamed (`QaTarget.unnamed/2`), read on the head's
  # manifest; one that cannot be read names no app, and the pass says why.
  defp unnamed_openings(issue, clone, opts, head, playbooks) do
    case Keyword.get(opts, :read_manifest, &RepoManifest.read/2).(clone, head) do
      {:ok, %RepoManifest{} = manifest} -> playbooks |> Enum.filter(&(&1.kind in @windowed_playbooks)) |> Enum.flat_map(&unnamed_in(issue, manifest, &1)) |> Enum.uniq()
      _unread -> []
    end
  end

  defp unnamed_in(issue, manifest, playbook) do
    passes = Map.get(playbook, :passes, [])

    for pass <- if(passes == [], do: [nil], else: passes),
        driven = List.wrap(pass),
        {:ok, name} <- [QaSteps.pass_product(manifest, driven)],
        product = manifest |> QaSteps.drive_on_pass_platforms(driven) |> QaSteps.driven_product(name),
        job = routed_if(%{journey: journey(issue)}, pass != nil and not Selection.unplaced?([playbook]), pass),
        unnamed <- QaTarget.unnamed(job, product),
        do: unnamed
  end

  defp run_passes(issue, clone, opts, settings, head, playbooks, proofs) do
    passes = Enum.flat_map(playbooks, &Map.get(&1, :passes, []))
    placed? = not Selection.unplaced?(playbooks)
    not_covered = if placed?, do: not_covered(issue, passes), else: []
    opts = Keyword.put(opts, :pull_request, read_pull_request(issue, opts))

    case passes do
      [_first, _second | _rest] ->
        groups = pass_groups(playbooks, passes)
        run_each_pass(issue, {clone, head, proofs, {placed?, not_covered}}, opts, settings, groups)

      one_or_none ->
        job = issue |> agent_job(clone, opts, settings, head, playbooks, proofs) |> routed_if(placed?, List.first(one_or_none)) |> with_earlier_passes(List.first(one_or_none))
        pass = issue |> host_pass(job, playbooks, QaPreCheck.report_checks(proofs), opts) |> Map.put(:not_covered, not_covered)
        QaPass.dispatch(issue, job, pass, opts)
    end
  end

  # The pull request's title and description, read once for every pass, which its prompts carry
  # (`QaAgent.prompt_parts/3`'s `:issue`). A pass goes on without them: its agent has the tool that reads them.
  defp read_pull_request(issue, opts) do
    gh_runner = Keyword.get(opts, :gh_runner) || Application.get_env(:symphony_elixir, :qa_pull_request_gh_runner)

    case PullRequest.fetch_description(Keyword.fetch!(opts, :pr_url), gh_runner: gh_runner) do
      {:ok, pull_request} ->
        Map.take(pull_request, [:title, :body])

      {:error, reason} ->
        Logger.warning("QA of issue_id=#{issue.id} issue_identifier=#{issue.identifier} starts without its pull request's description, which GitHub did not give: #{inspect(reason)}")
        nil
    end
  end

  # How a groomed ticket's QA checks are routed to the passes of its change: a check that names the
  # client it drives and its platform (`part`, `platform`) is walked by the pass of that client and
  # platform alone, and one that names none (a plan written before checks named one) by every pass
  # (`TicketJourney.for_pass/2`). A check whose client and platform no pass of the change drives is
  # walked by none: the verdict lists it as not covered, and the check stays open, so the guard keeps
  # the ticket from merging until a pass proves it or the plan changes.
  defp routed(job, pass), do: Map.update!(job, :journey, &TicketJourney.for_pass(&1, pass))

  # A change the map could not place (`SymphonyElixir.QaAgent.Selection.unplaced/1`) runs every
  # playbook with no pass, which says nothing of the clients it reaches: the run walks every check,
  # and none is held as not covered.
  defp routed_if(job, true = _placed, pass), do: routed(job, pass)
  defp routed_if(job, false, _pass), do: job

  # What the ticket's earlier QA passes decided (`EarlierPasses`), which every session of this one reads; nil
  # on its first. And the points recorded for this pass that are still open (`TicketItems`), which its plan
  # reads before it briefs a step and its review answers before the verdict.
  defp with_earlier_passes(job, pass) do
    events = with {:error, _unreadable} <- TicketEvents.query(job.issue.id, limit: :all), do: []

    open_checks = for check <- TicketChecks.open(events), do: check.id
    pass_name = Selection.pass_name(pass)

    job
    |> Map.put(:earlier_passes, EarlierPasses.fact(events, job, pass_name))
    |> Map.put(:approved, EarlierPasses.approved(events, job, pass_name, open_checks))
    |> Map.put(:open_items, TicketItems.open_ids(job.issue.id, "qa"))
  end

  defp not_covered(issue, passes) do
    for step <- TicketJourney.not_covered(journey(issue), passes), do: %{check_id: step.check_id, part: step.part, platform: Map.get(step, :platform)}
  end

  # A change reaching several clients gets one pass per client and platform (`passes`), each its
  # own run on the host its platform needs, with its own playbook, catalogs and verdict
  # (`qa_pass.judged`); the playbooks no pass names (a custom kind, a walkthrough's command line)
  # run in one pass more. The passes run one after another; a pass that does not end (held, or its
  # run failed) ends the QA run there, and the next QA run runs every pass again: verdicts bind to
  # the head, so no pass's verdict is carried from one run to the next.
  # A change the map did not place (a label picked its passes) routes no check: each pass walks every
  # one, so none is left to no pass.
  defp run_each_pass(issue, {clone, head, proofs, {placed?, not_covered}}, opts, settings, groups) do
    checks = QaPreCheck.report_checks(proofs)

    ended =
      Enum.reduce_while(groups, {:ok, []}, fn {subject, playbooks}, {:ok, ended} ->
        job =
          issue |> agent_job(clone, opts, settings, head, playbooks, proofs) |> Map.update!(:run_id, &"#{&1}-#{run_id_suffix(subject)}") |> routed_if(placed?, subject) |> with_earlier_passes(subject)

        pass = issue |> host_pass(job, playbooks, checks, opts) |> Map.merge(%{combined: true, not_covered: not_covered})

        case QaPass.dispatch(issue, job, pass, opts) do
          {:ok, pass_end} -> {:cont, {:ok, [{subject, job.run_id, pass, pass_end} | ended]}}
          # `HostRun` answers a bare `:ok` only for a run it decided, which a handed back pass never is.
          other -> {:halt, with(:ok <- other, do: {:error, {:host_run_failed, :no_pass}})}
        end
      end)

    with {:ok, ended} <- ended, do: apply_combined(issue, opts, settings, head, Enum.reverse(ended))
  end

  # Each pass with the playbook of its platform, and the playbooks no pass names in one pass more.
  defp pass_groups(playbooks, passes) do
    by_pass =
      for pass <- passes,
          driving = for(playbook <- playbooks, pass in Map.get(playbook, :passes, []), do: Map.put(playbook, :passes, [pass])),
          do: {pass, driving}

    by_pass ++ for(rest <- [Enum.filter(playbooks, &(Map.get(&1, :passes, []) == []))], rest != [], do: {nil, rest})
  end

  defp run_id_suffix(nil), do: "rest"
  defp run_id_suffix(%{part: part, platform: nil}), do: part
  defp run_id_suffix(%{part: part, platform: platform}), do: "#{part}-#{platform}"

  # The ticket's QA verdict, from every pass's: a pass whose change did not build sends it to
  # `Rework` as a single pass would; else the worst verdict (fail, then blocked, then inconclusive)
  # is the ticket's, naming its pass, with every pass's steps and findings, and all passed is a pass.
  defp apply_combined(issue, opts, settings, head, ended) do
    judged =
      for {subject, run_id, pass, pass_end} <- ended do
        judged = pass |> host_pass_outcome(pass_end) |> held_by_items(TicketItems.open_ids(issue.id, "qa"))
        record_judged(issue, opts, head, {subject, run_id}, judged)
        {subject, judged}
      end

    applied = for {subject, {:apply, outcome}} <- judged, do: {subject, outcome}

    case Enum.find(judged, &match?({_subject, {:rework, _outcome}}, &1)) do
      {subject, {:rework, outcome}} -> fail_to_rework(issue, opts, settings, head, named_outcome(outcome, subject))
      nil -> apply_outcome(issue, opts, settings, head, combined_outcome(applied))
    end
  end

  defp record_judged(issue, opts, head, {subject, run_id}, {_how, outcome}) do
    payload =
      %{
        head: head,
        run_id: run_id,
        part: (subject && subject.part) || "other",
        platform: subject && subject.platform && Atom.to_string(subject.platform),
        verdict: Atom.to_string(outcome.verdict),
        summary: String.slice(to_string(outcome.summary), 0, 2_000)
      }

    TicketSignals.record_event(repo_key(issue, opts), issue.id, "qa_pass.judged", payload)
  end

  @verdict_rank %{fail: 0, blocked: 1, inconclusive: 2, pass: 3}

  defp combined_outcome([{_subject, _outcome} | _rest] = judged) do
    {subject, worst} = Enum.min_by(judged, fn {_subject, outcome} -> @verdict_rank[outcome.verdict] end)
    verdicts = Enum.map_join(judged, "; ", fn {subject, outcome} -> "#{Selection.pass_name(subject)}: #{outcome.verdict}" end)

    worst
    |> named_outcome(subject)
    |> Map.merge(%{
      summary: "#{verdicts}. #{Selection.pass_name(subject)}: #{worst.summary}",
      steps: Enum.flat_map(judged, fn {subject, outcome} -> Enum.map(outcome.steps, &named_step(&1, subject)) end),
      findings: Enum.flat_map(judged, fn {_subject, outcome} -> outcome.findings end),
      playbooks: judged |> Enum.flat_map(fn {_subject, outcome} -> Map.get(outcome, :playbooks, []) end) |> Enum.uniq(),
      gaps: Enum.flat_map(judged, fn {_subject, outcome} -> Map.get(outcome, :gaps, []) end),
      not_covered: judged |> Enum.flat_map(fn {_subject, outcome} -> Map.get(outcome, :not_covered, []) end) |> Enum.uniq(),
      artifacts: %{files: Enum.reduce(judged, %{}, fn {_subject, outcome}, files -> Map.merge(files, get_in(outcome, [:artifacts, :files]) || %{}) end)}
    })
  end

  # The outcome of one pass, its summary and its reason naming the pass.
  defp named_outcome(outcome, subject) do
    named = %{outcome | summary: "#{Selection.pass_name(subject)}: #{outcome.summary}"}

    case Map.get(outcome, :reason) do
      reason when is_binary(reason) -> %{named | reason: "#{Selection.pass_name(subject)}: #{reason}"}
      _none -> named
    end
  end

  defp named_step(%{name: name} = step, subject), do: %{step | name: "#{Selection.pass_name(subject)}: #{name}"}

  # What a pass on a host is applied with once it ends (`apply_host_pass/4`), kept with its spec,
  # with the QA passes the change reaches that its playbooks drive (`passes`), which place it and
  # name what it drives and starts (`SymphonyElixir.Runner.QaSteps.passes/1`). A
  # pass whose playbook has a step list to walk (`QaAgent.Steps.list/2`) carries it, which the
  # runner walks (`SymphonyElixir.Runner.QaSteps`).
  defp host_pass(issue, job, playbooks, checks, opts) do
    pass = %{
      head: job.sha,
      pr_url: job.pr_url,
      playbooks: playbook_kinds(playbooks),
      environments: environments(playbooks),
      checks: checks,
      unprovable: job.unprovable,
      passes: Enum.flat_map(playbooks, &Map.get(&1, :passes, []))
    }

    case Steps.list(job, opts) do
      [] -> pass
      steps -> Map.put(pass, :stepped, SteppedQa.pass(job, steps, QaAgent.parent(issue)))
    end
  end

  @doc """
  Applies the end of a QA pass that ran on a host (`SymphonyElixir.RemoteRuns.QaPass`) to `issue`:
  `pass` is the context the guards read before its dispatch
  (`t:SymphonyElixir.RemoteRuns.RunSpec.qa/0`) and `pass_end` what the run reported: the `verdict`
  its agent recorded with `qa_verdict` (string keys, as the tool took it; nil without one), the
  `gaps` (tools its adapters do not offer, never findings), whether an app started
  (`app_started`, which a `scope: none` pass rests on), the run's `error`, and the `files` of its
  evidence (each evidence path its steps may name, to the artifact Symphony keeps). A run that
  ended without a verdict, or with one the tool would refuse, is a block naming why. A change that
  did not build on the host (a `build` fault) fails to `Rework` with the build's command, status and
  output, never a block or a fix ticket. What the host
  could not give the pass (`faults`) names a block that does not name its own cause
  (`SymphonyElixir.RemoteRuns.HostFaults`): the project's app, Symphony's QA environment, or a
  grant a person gives. `opts` are `run_on_host/2`'s, with `repo_key` and the run's `run_id`.
  """
  @spec apply_host_pass(Issue.t(), map(), map(), keyword()) :: :ok | {:error, term()}
  def apply_host_pass(%Issue{} = issue, pass, pass_end, opts) do
    settings = Keyword.fetch!(opts, :settings)
    opts = Keyword.put(opts, :pr_url, pass.pr_url)

    case pass |> host_pass_outcome(pass_end) |> held_by_items(TicketItems.open_ids(issue.id, "qa")) do
      {:rework, outcome} -> fail_to_rework(issue, opts, settings, pass.head, outcome)
      {:apply, outcome} -> apply_outcome(issue, opts, settings, pass.head, outcome)
    end
  end

  # A verdict a host's runner let through while one of QA's items was still open (the runner refuses
  # `qa_verdict` then, as the Mac does): the pass did not answer what it was asked, so it is no
  # verdict, and the ticket is blocked naming the items. A failed build still goes to Rework.
  defp held_by_items({:apply, %{verdict: verdict} = outcome}, [_ | _] = open) when verdict != :blocked do
    cause = "the QA run on its host gave its verdict with its items #{Enum.join(open, ", ")} unanswered"
    {:apply, Map.merge(outcome, %{verdict: :blocked, reason: cause, cause: cause, needs_person: false})}
  end

  defp held_by_items(judged, _open), do: judged

  # The outcome of a pass's end: `{:rework, outcome}` for a change that did not build on the host,
  # else `{:apply, outcome}`, a block when the run ended without a verdict.
  defp host_pass_outcome(pass, pass_end) do
    fault = HostFaults.block(Map.get(pass_end, :faults))
    extra = %{playbooks: pass.playbooks, environments: pass.environments, checks: pass.checks, gaps: pass_end.gaps, not_covered: Map.get(pass, :not_covered, [])}
    build = HostFaults.build_failure(Map.get(pass_end, :faults))

    case Verdict.from_map(pass_end.verdict) do
      _verdict when build != nil ->
        {:rework, pass_end.verdict |> host_build_outcome(build) |> Map.put(:artifacts, %{files: pass_end.files}) |> Map.merge(extra)}

      _verdict when is_map_key(pass, :stepped) ->
        {:apply, stepped_outcome(pass, pass_end, {extra, fault})}

      {:ok, result} ->
        started = pass_end.app_started

        outcome =
          result
          |> Map.merge(%{artifacts: %{files: pass_end.files}, app_check: %{built: started, launched: started, checked: started}})
          |> run_outcome(nil, [])
          |> Map.merge(extra)
          |> with_host_fault(fault)
          |> settle_unprovable(pass.unprovable)

        {:apply, outcome}

      {:error, reason} ->
        cause = "the QA run on its host ended without a verdict: #{host_pass_error(pass_end.verdict, reason, pass_end.error)}"
        {:apply, cause |> blocked_outcome(extra) |> Map.merge(fault || %{})}
    end
  end

  # A pass the runner walked in steps ends with the result of its steps (`SteppedQa.read_result/1`),
  # with what its build and launch steps proved of the app (`app_check`), settled as a plain pass's,
  # and a pass that could not end is a block naming why.
  defp stepped_outcome(pass, pass_end, {extra, fault}) do
    case SteppedQa.read_result(Map.get(pass_end, :stepped)) do
      {:ok, %{result: result, tokens: tokens}} ->
        result
        |> Map.put(:artifacts, %{files: pass_end.files})
        |> run_outcome(tokens, [])
        |> Map.merge(extra)
        |> with_host_fault(fault)
        |> settle_unprovable(pass.unprovable)

      {:error, reason, tokens} ->
        cause = ErrorSentence.describe_failure("The QA run on its host could not end its pass.", reason)
        cause |> blocked_outcome(Map.put(extra, :tokens, tokens)) |> Map.merge(fault || %{})
    end
  end

  @doc """
  `outcome` (a pass's result) with the block of what its host could not give it
  (`SymphonyElixir.RemoteRuns.HostFaults.block/1`, nil for none): a block the agent gave no cause
  of takes the host's fault as its cause, the fault's reason leading and the agent's own account of
  the block beside it. A port held on the host leads even a block that names its own cause (a
  failed `Build the app` step), since it caused it; a block that needs a person keeps its own. Any other outcome is left as it is.
  """
  @spec with_host_fault(map(), map() | nil) :: map()
  def with_host_fault(%{verdict: :blocked} = outcome, %{} = fault) do
    if needs_person?(outcome) or (own_block?(outcome) and not port_held?(fault)),
      do: outcome,
      else: Map.merge(outcome, %{fault | reason: beside_agent_reason(fault.reason, Map.get(outcome, :reason))})
  end

  def with_host_fault(outcome, _fault), do: outcome

  # A port held on the host is the cause of what failed after it, a step's own cause included.
  defp port_held?(fault), do: match?({:qa_host_fault, "port", _product, _detail}, Map.get(fault, :cause))

  defp beside_agent_reason(reason, agent), do: if(is_binary(agent) and String.trim(agent) not in ["", reason], do: "#{reason} (the QA agent: #{agent})", else: reason)

  @doc """
  Why a pass on a host has no verdict: the run's `error` when its agent recorded none, else that it
  never called `qa_verdict`, or why the one it recorded is not one (`reason`, `Verdict.from_map/1`'s).
  """
  @spec host_pass_error(map() | nil, term(), String.t() | nil) :: String.t()
  def host_pass_error(nil, _reason, error) when is_binary(error), do: error
  def host_pass_error(nil, _reason, _error), do: "its agent recorded no verdict"
  def host_pass_error(_verdict, reason, _error), do: "the recorded verdict is not one: " <> Verdict.describe_error(reason)

  # A step the pass could not prove here (TP-1284): it needs what no playbook of this pass gives —
  # the running app on a pass the diff did not select the app's playbook for, or the project's own
  # server on a repo whose setup rules a dev server out of a pass none of whose playbooks runs it
  # (`SelfHeal.dev_server_ruled_out/2`, read once for the agent's job). Such a step can neither
  # pass nor be repaired, so it decides nothing: on such a pass, a `needs_dev_server` block makes
  # its blocked steps `unprovable` with the repo's reason rather than filing a dev-server repair the
  # repo decided against, and a pass or block whose only open steps are unprovable is decided by
  # the rest. A failing step fails it; a passing step or a step a recorded test proves passes it, the report
  # naming each unprovable step; with nothing left to prove it stays blocked, marked `unprovable`,
  # and goes straight to a person, who is told merging without a QA result is the way on. Any other
  # blocked step, or a block that names its own cause, keeps the pass blocked as before.
  #
  # Only a pass that offered the status (an unselected playbook or a ruled-out server) settles: on
  # any other pass an `unprovable` step is the agent's own block, so it is `blocked` again and takes
  # the retry, self-heal or person path as before. A step Symphony marked itself before any session
  # (`SymphonyElixir.QaAgent.PlanCheck`, which sets its `needs`) keeps its status on every pass and
  # settles it the same way.
  defp settle_unprovable(outcome, %{unselected: [], dev_server_ruled_out: nil}),
    do: settle(%{outcome | steps: Enum.map(outcome.steps, &unoffered_step/1)})

  defp settle_unprovable(outcome, %{dev_server_ruled_out: ruled_out}) do
    outcome |> rule_out_dev_server(ruled_out) |> settle()
  end

  defp unoffered_step(%{status: "unprovable", needs: [_ | _]} = step), do: step
  defp unoffered_step(%{status: "unprovable"} = step), do: %{step | status: "blocked"}
  defp unoffered_step(step), do: step

  defp rule_out_dev_server(%{verdict: :blocked, needs_dev_server: true} = outcome, reason) when is_binary(reason) do
    steps =
      if Enum.any?(outcome.steps, &(&1.status == "blocked")),
        do: outcome.steps,
        else: outcome.steps ++ [%{name: "The steps that need the project's own server", status: "blocked", details: outcome.reason || "", evidence: []}]

    %{outcome | needs_dev_server: false, steps: Enum.map(steps, &unprovable_step(&1, reason))}
  end

  defp rule_out_dev_server(outcome, _reason), do: outcome

  defp unprovable_step(%{status: "blocked"} = step, reason),
    do: %{step | status: "unprovable", details: String.trim("#{reason}. #{step.details}")}

  defp unprovable_step(step, _reason), do: step

  defp settle(%{verdict: verdict, steps: steps} = outcome) when verdict in [:pass, :blocked] do
    case Enum.filter(steps, &(&1.status == "unprovable")) do
      [] -> outcome
      unprovable -> settle(outcome, unprovable, Enum.group_by(steps, & &1.status))
    end
  end

  defp settle(outcome), do: outcome

  defp settle(outcome, unprovable, by_status) do
    cond do
      Map.has_key?(by_status, "blocked") or own_block?(outcome) ->
        outcome

      Map.has_key?(by_status, "fail") ->
        %{outcome | verdict: :fail, findings: settled_findings(outcome.findings, by_status["fail"])}

      Map.has_key?(by_status, "pass") or Enum.any?(Map.get(outcome, :checks, []), &(&1.status == :proved)) ->
        %{outcome | verdict: :pass, summary: String.trim("#{outcome.summary} #{unprovable_note(unprovable)}")}

      true ->
        Map.merge(outcome, %{verdict: :blocked, unprovable: true, reason: "QA could prove none of the steps here. #{unprovable_note(unprovable)}"})
    end
  end

  # A block that names its own cause is that block, whatever its steps say: a person to ask (an
  # access case, or a real device the host lacks, `QaAgent`), the open ticket that already
  # covers it, a QA tool's own failure, or the project's server a pass that runs it lacked.
  defp own_block?(%{verdict: :blocked} = outcome) do
    needs_person?(outcome) or Map.get(outcome, :needs_dev_server) == true or is_binary(Map.get(outcome, :covered_by)) or
      not is_nil(Map.get(outcome, :cause))
  end

  defp own_block?(_outcome), do: false

  defp settled_findings([], failing), do: Enum.map(failing, &"#{&1.name}: #{&1.details}")
  defp settled_findings(findings, _failing), do: findings

  defp unprovable_note(steps), do: "Unprovable here: " <> Enum.map_join(steps, "; ", &"#{&1.name} (#{&1.details})") <> "."

  defp apply_outcome(issue, opts, settings, head, %{verdict: :pass, scope: :none} = outcome) do
    if app_started?(outcome),
      do: pass(issue, opts, settings, head, outcome),
      else: inconclusive(issue, opts, settings, head, Map.merge(outcome, %{verdict: :inconclusive, reason: unproved_app_reason(outcome)}))
  end

  defp apply_outcome(issue, opts, settings, head, %{verdict: :pass} = outcome) do
    healthy(issue, opts)
    pass(issue, opts, settings, head, outcome)
  end

  defp apply_outcome(issue, opts, settings, head, %{verdict: :fail} = outcome) do
    healthy(issue, opts)
    fail(issue, opts, settings, head, outcome)
  end

  defp apply_outcome(issue, opts, settings, head, %{verdict: :blocked} = outcome) do
    blocked(issue, opts, settings, head, outcome)
  end

  defp apply_outcome(issue, opts, settings, head, %{verdict: :inconclusive} = outcome) do
    inconclusive(issue, opts, settings, head, outcome)
  end

  # A pass or fail verdict ran on a working QA environment, so the reason an access hold set beside
  # an earlier block clears (`SelfHeal.healthy/3`).
  defp healthy(issue, opts), do: SelfHeal.healthy(repo_key(issue, opts), issue.id)

  defp pass(issue, opts, settings, head, %{scope: :none} = outcome) do
    record_pass_verdict(issue, opts, head, "pass", outcome, %{scope: "none", reason: outcome.reason})
    publish_report(issue, opts, head, outcome, "Merging")
    Logger.info("QA passed for #{issue_label(issue)} head=#{head} with nothing on screen to judge: #{outcome.reason}")

    merge_entry(issue, opts, settings, :qa_pass, %{reason: "the app built, launched and checked healthy; nothing on screen to judge"}, %{
      recommendation: "the app built, launched and checked healthy, and the change has nothing on screen to judge; ready to merge",
      qa: "nothing on screen to judge: #{outcome.reason}"
    })
  end

  defp pass(issue, opts, settings, head, outcome) do
    record_pass_verdict(issue, opts, head, "pass", outcome)
    publish_report(issue, opts, head, outcome, "Merging")
    Logger.info("QA passed for #{issue_label(issue)} head=#{head}")

    merge_entry(issue, opts, settings, :qa_pass, %{reason: "every journey verified"}, %{
      recommendation: "every journey verified; ready to merge",
      qa: qa_result(outcome)
    })
  end

  # A pass with nothing on screen to judge rests on the app starting: the merge stays gated on what
  # the host reported of the app (`app_check`). A pass walked in steps reports the build, the launch
  # and the health check each from its own step (`SteppedQa.result/1`); a pass that was one session
  # reports that the app started (`app_started`), which sets the three at once (`apply_host_pass/4`).
  defp app_started?(outcome), do: match?(%{built: true, launched: true, checked: true}, Map.get(outcome, :app_check))

  defp unproved_app_reason(outcome) do
    missing =
      case Map.get(outcome, :app_check) do
        %{launched: false} -> "the pass never started the app"
        %{built: false} -> "no build step of the pass passed"
        %{checked: false} -> "the app it started did not check healthy"
        nil -> "the run did not report whether the app started"
      end

    "the pass answered `scope: none` (nothing on screen to judge), but #{missing}, so it did not prove the app builds and starts"
  end

  # An inconclusive pass is the QA run's own omission, not a fault of its environment: it ran but did
  # not reach a verdict it could ground (its own `inconclusive` answer, a review still asking for a
  # recheck after its last round, a `scope: none` pass that never started the app). Nothing is
  # broken for the self-heal lane to repair, so it never goes there: the Conductor's turn routes it
  # first (`conduct/3`), and without a route the pass reruns once on the same change, like an
  # inconclusive Code Review, then asks a person on a Needs Decision hold. A head CI rejects is the PR watcher's first.
  defp inconclusive(issue, opts, settings, head, outcome) do
    case ci_rejection(issue, opts, head) do
      nil -> inconclusive_run(issue, opts, settings, head, outcome)
      rejection -> ci_blocked(issue, opts, settings, head, outcome, rejection)
    end
  end

  defp inconclusive_run(issue, opts, settings, head, outcome) do
    details = blocked_details(opts, settings, outcome)
    record_pass_verdict(issue, opts, head, "inconclusive", outcome, details)
    attempts = count_verdicts(issue, opts, "inconclusive")
    rerun? = attempts < @max_inconclusive_attempts
    publish_report(issue, opts, head, outcome, if(rerun?, do: "QA (inconclusive, rerunning)", else: "QA (inconclusive; a person decides)"))

    Logger.warning(
      "QA inconclusive for #{issue_label(issue)} head=#{head} model=#{details.model} playbooks=#{Enum.join(details.playbooks, ",")} " <>
        "(attempt #{attempts}/#{@max_inconclusive_attempts}); #{if rerun?, do: "rerunning", else: "asking a person"}: #{details.reason}"
    )

    case conduct(issue, opts, outcome) do
      :none -> if rerun?, do: :ok, else: escalate(issue, opts, settings, head, attempts, details.reason)
      route -> follow_route(route, issue, opts, settings, head)
    end
  end

  defp qa_result(outcome) do
    case Map.get(outcome, :summary) do
      summary when is_binary(summary) and summary != "" -> summary
      _none -> verdict_reason(outcome)
    end
  end

  # QA's findings stand whatever CI says of the head: the ticket goes to Rework, whose run answers them
  # and the CI failure together. Only a conflict with the base branch goes first, as the watcher's fix.
  defp fail(issue, opts, settings, head, outcome) do
    case conflict_rejection(issue, opts, head) do
      nil -> fail_to_rework(issue, opts, settings, head, outcome)
      rejection -> ci_blocked(issue, opts, settings, head, outcome, rejection)
    end
  end

  defp fail_to_rework(issue, opts, settings, head, outcome) do
    record_pass_verdict(issue, opts, head, "fail", outcome)
    publish_report(issue, opts, head, outcome, "Rework")
    Logger.warning("QA failed for #{issue_label(issue)} head=#{head}: #{verdict_reason(outcome)}")

    move(issue, opts, settings, :qa_fail, %{reason: verdict_reason(outcome)})
  end

  # A blocked run is retried boundedly on the same change: a transient environment failure says
  # nothing about the change. A block on the QA agent's own account takes the Conductor's turn
  # first (`conduct/3`), whose route or question replaces the retry and Symphony's own question.
  # Once the attempts are used up the block goes to the self-heal lane
  # (`SymphonyElixir.SelfHeal`), which files or reuses the fix ticket for the broken component,
  # holds the ticket on it, and resumes it by itself when the fix lands — or, for a block only a
  # person can clear, takes the access hold a person lifts. Either way the ticket pauses in QA
  # rather than failing silently. The block's reason, whether it needs a person, the model the run
  # used and the playbooks it ran are logged and recorded on the verdict, so a block can be
  # diagnosed after the fact.
  defp blocked(issue, opts, settings, head, outcome) do
    case ci_rejection(issue, opts, head) do
      nil -> blocked_on_environment(issue, opts, settings, head, outcome)
      rejection -> ci_blocked(issue, opts, settings, head, outcome, rejection)
    end
  end

  defp blocked_on_environment(issue, opts, settings, head, outcome) do
    details = opts |> blocked_details(settings, outcome) |> Map.merge(Map.take(outcome, [:component]))
    record_pass_verdict(issue, opts, head, "blocked", outcome, details)
    attempts = blocked_attempts(issue, opts)
    next = blocked_next(attempts, outcome)
    publish_report(issue, opts, head, outcome, blocked_target(attempts, outcome))

    Logger.warning(
      "QA blocked for #{issue_label(issue)} head=#{head} model=#{details.model} needs_person=#{details.needs_person} " <>
        "playbooks=#{Enum.join(details.playbooks, ",")} (attempt #{attempts}/#{@max_blocked_attempts}); " <>
        "#{next_label(next)}: #{details.reason}"
    )

    case conduct(issue, opts, outcome) do
      :none -> blocked_next_step(next, issue, opts, settings, head, {attempts, details.reason, outcome})
      route -> follow_route(route, issue, opts, settings, head)
    end
  end

  defp blocked_next_step(:retry, _issue, _opts, _settings, _head, _block), do: :ok
  defp blocked_next_step(:self_heal, issue, opts, _settings, _head, {attempts, _reason, outcome}), do: self_heal(issue, opts, attempts, outcome)

  defp blocked_next_step(:escalate, issue, opts, settings, head, {attempts, reason, outcome}),
    do: escalate(issue, opts, settings, head, attempts, reason, unprovable?(outcome))

  # The Conductor's turn after a pass that could not judge the change (`Conductor.route_blocked_qa/3`,
  # `opts[:conductor]`), on the QA agent's own account of it only: a block the self-heal lane takes
  # or an `unprovable` one keeps its own path, as does a block on CI, which never gets here. So does
  # a plan sent back once already for not saying how to open the app: the person is asked.
  defp conduct(issue, opts, outcome) do
    if self_heal_input?(outcome) or unprovable?(outcome) or Map.get(outcome, :sent_back, false),
      do: :none,
      else: Keyword.get(opts, :conductor, &Conductor.route_blocked_qa/2).(issue, repo_key(issue, opts))
  end

  # What the Conductor's route does. A question it asked holds the ticket, so Symphony asks none of
  # its own and does not rerun, nor does a move the turn made itself; a rerun leaves the ticket in QA
  # for the next pass, which reads the turn's instructions; a rework records the turn's finding in
  # this QA run and moves the ticket to Rework under its own signal, and the rework run reads the
  # finding and the instructions.
  defp follow_route(:held, issue, _opts, _settings, _head) do
    Logger.info("QA for #{issue_label(issue)} waits on the Conductor's question; Symphony asks none of its own")
    :ok
  end

  # The Conductor moved the ticket itself, through the person's free move: the pass moves nothing
  # and asks nothing of its own.
  defp follow_route(:moved, issue, _opts, _settings, _head) do
    Logger.info("QA for #{issue_label(issue)} leaves the ticket where the Conductor moved it; Symphony asks none of its own")
    :ok
  end

  defp follow_route(:rerun, issue, _opts, _settings, head) do
    Logger.info("QA for #{issue_label(issue)} runs again on the Conductor's route head=#{head}")
    :ok
  end

  defp follow_route({:rework, finding}, issue, opts, settings, head) do
    Logger.info("QA for #{issue_label(issue)} goes back to Rework on the Conductor's route head=#{head}: #{finding}")
    record_conductor_finding(issue, opts, head, finding)
    move(issue, opts, settings, :qa_blocked_rework, %{reason: finding})
  end

  # The Conductor's finding, recorded as the QA run's like its own findings: `unclassified` and
  # `unrated` until the findings model classifies them, and naming no step, so it is never read as
  # QA failing a step again.
  defp record_conductor_finding(issue, opts, head, finding) do
    repo_key = repo_key(issue, opts)

    if is_binary(repo_key) do
      run_id = qa_run_id(issue, opts, head)
      payload = %{class: "unclassified", severity: "unrated", description: cut(finding, 2_000)}
      TicketSignals.record_event(repo_key, issue.id, "finding.recorded", payload, pass_event_opts(run_id, "finding:#{run_id}:conductor", []))
    end
  end

  defp blocked_next(attempts, outcome) do
    cond do
      retry_blocked?(attempts, outcome) -> :retry
      self_heal_input?(outcome) -> :self_heal
      true -> :escalate
    end
  end

  defp next_label(:retry), do: "retrying"
  defp next_label(:self_heal), do: "self-healing"
  defp next_label(:escalate), do: "asking a person"

  # What the self-heal lane may repair: a block the QA tools raised themselves, which names the
  # broken part of the QA environment, or one only a person can clear (`needs_person`, the access
  # hold). Two structured answers of the QA agent route there too: `covered_by` waits on the open
  # ticket that already tracks the gap and files nothing, and `needs_dev_server` files the project's
  # own dev server setup in its repo (TP-1106). Any other block — the agent's own account of what
  # went wrong, a run that crashed or ran out of tokens, a check that never finished — names nothing
  # broken to fix, so a fix ticket for it would chase a non-problem (TP-1118): it goes to a person.
  defp self_heal_input?(%{unprovable: true}), do: false
  defp self_heal_input?(%{needs_person: true}), do: true
  defp self_heal_input?(%{needs_dev_server: true}), do: true
  defp self_heal_input?(%{covered_by: identifier}) when is_binary(identifier), do: true
  defp self_heal_input?(outcome), do: tool_cause?(Map.get(outcome, :cause))

  # What a QA run's host could not give the pass (`SymphonyElixir.RemoteRuns.HostFaults`).
  defp tool_cause?({:qa_host_app_failed, _product, _detail}), do: true
  defp tool_cause?({:qa_host_fault, _kind, _product, _detail}), do: true
  defp tool_cause?(_cause), do: false

  # A pass that keeps ending without a verdict and names nothing the machine can repair: the ticket
  # pauses in QA on a person's decision. "Run QA again" clears the hold and QA runs again on the same
  # change; each further run that ends the same way asks again. The other two picks are moves Symphony
  # makes itself (`SymphonyElixir.DecisionMove`): Rework, or the QA pass's target with a `qa`
  # verdict `skip` bound to this head, recorded as skipped by decision.
  #
  # "Run QA again" is recommended until the person picked it on this change and QA ended the same
  # way after it (`rerun_answered?/2`); from then on "Send it back to Rework" is. A pass with nothing
  # it could prove here (every open step `unprovable`) asks at once, with the same three options:
  # another run would end the same way, so merging without a QA result is the recommended one.
  #
  # A ticket holds one open question about its stage (`Questions.open_stage_question/2`): while one
  # asked in QA is open (the Conductor's), QA asks none of its own and the ticket stays held on it.
  defp escalate(issue, opts, settings, head, attempts, reason, unprovable? \\ false) do
    case Questions.open_stage_question({:ticket, repo_key(issue, opts), issue.id}, settings.tracker.qa_state) do
      nil ->
        ask_escalation(issue, opts, settings, head, {attempts, reason, unprovable?})

      %{title: title} ->
        Logger.info("QA for #{issue_label(issue)} could not reach a verdict after #{attempts} run(s); it already waits on #{inspect(title)}, so it asks nothing more")
        :ok
    end
  end

  defp ask_escalation(issue, opts, settings, head, {attempts, reason, unprovable?}) do
    Logger.warning("QA for #{issue_label(issue)} could not reach a verdict after #{attempts} run(s); asking a person: #{reason}")
    hold_opts = opts |> Keyword.take([:tracker, :store]) |> Keyword.put(:repo_key, repo_key(issue, opts))
    recommended = escalation_pick(unprovable?, rerun_answered?(issue, opts))

    case DecisionRequest.ask(issue, escalation_request(issue, settings, head, {attempts, reason, unprovable?}, recommended), hold_opts) do
      :ok -> :ok
      {:error, error} -> {:error, {:qa_escalation_failed, error}}
    end
  end

  defp escalation_pick(true = _unprovable?, _rerun_answered?), do: :merge
  defp escalation_pick(false, true), do: :rework
  defp escalation_pick(false, false), do: :rerun

  defp escalation_request(issue, settings, head, {attempts, reason, unprovable?}, recommended) do
    merging = TransitionGuard.target(:qa_pass, %{settings: settings})
    skip = %{kind: @verdict_kind, outcome: "skip", head_sha: head, reason: "skipped by decision"}

    %{
      title: "QA could not finish its check of #{issue_label(issue)}",
      question: escalation_question(issue, attempts, unprovable?),
      why: escalation_why(reason, unprovable?),
      options: [
        recommend(%{label: @run_again, effect: "the ticket continues in QA and QA runs once more on the same change"}, recommended == :rerun),
        recommend(
          DecisionMove.option(%{label: "Send it back to Rework", effect: "Symphony moves #{issue_label(issue)} to Rework, and its next run reads QA's report"}, %{to: "Rework"}),
          recommended == :rework
        ),
        recommend(
          DecisionMove.option(
            %{label: "Merge without a QA result", effect: "Symphony moves #{issue_label(issue)} to #{merging}, and it merges on its review and CI alone"},
            %{to: merging, verdict: skip}
          ),
          recommended == :merge
        )
      ],
      if_unanswered: "#{issue_label(issue)} stays in #{settings.tracker.qa_state} and goes no further.",
      recommendation_reason: escalation_recommendation(recommended)
    }
  end

  # Whether the person already answered this question with "Run QA again" on the ticket's current
  # change (since its last coding run ended), read from the recorded question
  # events: an answer that picked that option of a question Symphony asked.
  defp rerun_answered?(issue, opts) do
    events = qa_events(issue, opts)
    asked = for %{type: "question.asked", payload: payload} <- events, symphony_asked?(payload), into: MapSet.new(), do: Map.get(payload, :question_id)

    events
    |> TicketState.events_since_coding_run_in()
    |> Enum.any?(&(&1.type == "question.answered" and Map.get(&1.payload, :option) == @run_again and MapSet.member?(asked, Map.get(&1.payload, :question_id))))
  end

  defp symphony_asked?(payload), do: to_string(get_in(payload, [:asked_by, :kind])) == "symphony"

  defp escalation_question(issue, _attempts, true),
    do: "QA could not prove any step of #{issue_mention(issue)} here, because each one needs something this repo's QA pass does not have. How should it continue?"

  defp escalation_question(issue, attempts, false),
    do: "QA ran #{issue_mention(issue)} #{attempts} times on the same change without a pass or a fail. How should it continue?"

  defp escalation_why(reason, true),
    do: "The run ended with: #{PlainWords.scrub(reason)} No step QA could run failed, and nothing in the QA environment is broken, so the machine files no fix ticket for it."

  defp escalation_why(reason, false),
    do: "The last run ended with: #{PlainWords.scrub(reason)}. No QA tool reported a broken part of the QA environment, so the machine files no fix ticket for it."

  defp escalation_recommendation(:merge), do: "QA can never prove these steps on this repo, so another run would end the same way; the review judged the change and CI gates the merge."

  defp escalation_recommendation(:rework),
    do: "QA ended the same way after the last rerun you asked for, so one more run would likely end the same way. A rework can change what stops QA."

  defp escalation_recommendation(:rerun), do: "A run that ends without a result is often a passing hiccup, and one more run costs little."

  defp recommend(option, true), do: Map.put(option, :recommended, true)
  defp recommend(option, false), do: option

  defp issue_mention(%Issue{identifier: identifier, title: title}) when is_binary(identifier) and is_binary(title), do: "#{identifier} (#{PlainWords.scrub(title)})"
  defp issue_mention(issue), do: issue_label(issue)

  # A head the PR and CI watcher reads as rejected by CI: red on a failure of its own, or in conflict
  # with the base branch (which runs no workflow at all). A QA pass that reached no result there may owe
  # that to the CI or merge state, and those cases are the watcher's own: a rerun, then CI Fix with the
  # failed log (R22, R21), or a conflict fix (R14), each bounded. So the pass is recorded `blocked` with
  # the component `ci`, its report is published, and the ticket stays in QA: the dispatch gate holds QA
  # back on that head, and the watcher's next read routes it. No blocked attempt is spent and no fix
  # ticket is filed. Any other reading of CI (a cancelled run, a check red on the base too) holds no QA
  # pass back, so a block there is counted as any block. Only the watcher's record of this same head
  # counts; with none, the outcome is applied as it is.
  defp ci_rejection(issue, opts, head), do: issue |> watched_facts(opts, head) |> rejection()

  defp conflict_rejection(issue, opts, head) do
    case watched_facts(issue, opts, head) do
      %{mergeable: :dirty} = facts -> rejection(facts)
      _no_conflict -> nil
    end
  end

  defp watched_facts(issue, opts, head) do
    case PrWatch.watch(issue.id, repo_key: repo_key(issue, opts)) do
      %{head_sha: ^head, facts: facts} -> facts
      _none_or_other_head -> nil
    end
  end

  defp rejection(%{mergeable: :dirty}), do: "the PR conflicts with its base branch, so CI cannot run on this head"
  defp rejection(%{ci: :red, red_kind: :failure, failing_check: check}) when is_binary(check), do: "CI is red on this head: #{check} failed"
  defp rejection(%{ci: :red, red_kind: :failure}), do: "CI is red on this head"
  defp rejection(_facts), do: nil

  defp ci_blocked(issue, opts, settings, head, outcome, rejection) do
    outcome = Map.merge(outcome, %{verdict: :blocked, reason: rejection, needs_person: false})
    details = opts |> blocked_details(settings, outcome) |> Map.merge(%{reason: rejection, component: @ci_component})
    record_pass_verdict(issue, opts, head, "blocked", outcome, details)
    publish_report(issue, opts, head, outcome, "QA (blocked on CI; the PR watcher routes the head)")

    Logger.warning("QA blocked on CI for #{issue_label(issue)} head=#{head} model=#{details.model}; handing the head to the PR watcher: #{rejection}")

    :ok
  end

  defp blocked_details(opts, settings, outcome) do
    %{
      reason: verdict_reason(outcome),
      needs_person: needs_person?(outcome),
      model: qa_model(opts, settings),
      playbooks: Enum.map(Map.get(outcome, :playbooks, []), &to_string/1)
    }
  end

  # The model the QA agent ran on: the run's profile, else the QA profile `QaAgent` starts with.
  defp qa_model(opts, settings) do
    profile = Keyword.get(opts, :run_profile) || Config.run(settings, :qa)
    Map.get(profile, :model) || "default"
  end

  defp self_heal(issue, opts, attempts, outcome) do
    heal_opts = [outcome: outcome, attempts: attempts, repo_key: repo_key(issue, opts)] ++ Keyword.take(opts, [:store, :tracker, :fixer, :symphony_repo_key])

    case SelfHeal.heal(issue, heal_opts) do
      {:error, reason} -> {:error, {:qa_self_heal_failed, reason}}
      _action -> :ok
    end
  end

  defp retry_blocked?(attempts, outcome), do: attempts < @max_blocked_attempts and not needs_person?(outcome) and not unprovable?(outcome)

  defp blocked_target(attempts, outcome) do
    if retry_blocked?(attempts, outcome), do: "QA (blocked, retrying)", else: "QA (blocked)"
  end

  # The passes in a row that reached no result on the ticket's current change, on any head
  # (`TicketState.qa_verdicts_without_result_in/1`): a merge of the base branch into the PR is no
  # change of its own, so it starts no new count. A block on CI is the watcher's, not the
  # environment's, so it spends no attempt.
  defp blocked_attempts(issue, opts), do: count_verdicts(issue, opts, "blocked")

  defp count_verdicts(issue, opts, outcome) do
    issue
    |> qa_events(opts)
    |> TicketState.qa_verdicts_without_result_in()
    |> Enum.count(&(&1.outcome == outcome))
  end

  # The ticket's events a QA decision reads: its verdicts, the runs that ended and the questions; none
  # for a ticket with no repo key, which records none.
  defp qa_events(issue, opts) do
    with repo_key when is_binary(repo_key) <- repo_key(issue, opts),
         events when is_list(events) <- RunStore.list_ticket_events(issue.id, types: ["verdict.recorded", "phase.entered", "run.ended", "question.asked", "question.answered"]) do
      events
    else
      _none -> []
    end
  end

  defp needs_person?(%{needs_person: true}), do: true
  defp needs_person?(_outcome), do: false

  defp unprovable?(%{unprovable: true}), do: true
  defp unprovable?(_outcome), do: false

  # The repository's manifest at the head; nil when it has none that can be read.
  defp manifest_at(clone, head, opts) do
    case Keyword.get(opts, :read_manifest, &RepoManifest.read/2).(clone, head) do
      {:ok, %RepoManifest{} = manifest} -> manifest
      _none -> nil
    end
  end

  defp agent_job(issue, workspace, opts, settings, head, playbooks, proofs) do
    manifest = manifest_at(workspace, head, opts)

    %{
      issue: issue,
      sha: head,
      workspace_path: workspace,
      worker_host: Keyword.get(opts, :worker_host),
      repo_key: repo_key(issue, opts),
      run_id: qa_run_id(issue, opts, head),
      pr_url: Keyword.get(opts, :pr_url),
      pull_request: Keyword.get(opts, :pull_request),
      playbooks: playbooks,
      token_limit: settings.execution.max_tokens_per_issue,
      run_profile: Keyword.get(opts, :run_profile),
      journey: journey(issue),
      proofs: proofs,
      design_references: DesignReferences.read(manifest, workspace, head),
      unprovable: %{
        unselected: QaPolicy.unselected_playbooks(settings, playbooks, manifest: manifest),
        dev_server_ruled_out: SelfHeal.dev_server_ruled_out(settings, playbooks)
      }
    }
  end

  defp run_outcome(result, tokens, playbooks) do
    %{
      verdict: result.verdict,
      summary: result.summary,
      steps: Map.get(result, :steps, []),
      findings: Map.get(result, :findings, []),
      finding_details: Map.get(result, :finding_details),
      artifacts: Map.get(result, :artifacts),
      reason: Map.get(result, :reason),
      needs_person: Map.get(result, :needs_person, false),
      needs_dev_server: Map.get(result, :needs_dev_server, false),
      covered_by: Map.get(result, :covered_by),
      cause: Map.get(result, :cause),
      scope: Map.get(result, :scope),
      app_check: Map.get(result, :app_check),
      design: Map.get(result, :design),
      verdict_retries: Map.get(result, :verdict_retries),
      tokens: tokens,
      playbooks: playbook_kinds(playbooks),
      environments: environments(playbooks)
    }
  end

  defp blocked_outcome(cause, extra) do
    base = %{
      verdict: :blocked,
      reason: cause,
      cause: cause,
      summary: nil,
      steps: [],
      findings: [],
      needs_person: false
    }

    Map.merge(base, extra)
  end

  defp playbook_kinds(playbooks), do: Enum.map(playbooks, & &1.kind)

  # What the app under test could read on this pass, and why (`QaPolicy` marks it): the report's
  # header says so, so a `qa:live` or `qa:fixture` label shows where it took effect.
  defp environments(playbooks) do
    case Enum.find(playbooks, &is_binary(Map.get(&1, :live_reason))) do
      %{live: true, live_reason: why} -> "fixtures and a live server (#{why})"
      %{live_reason: why} -> "fixtures only (#{why})"
      nil -> nil
    end
  end

  # A pass's report renders its steps and findings from the events the pass just recorded
  # (`record_pass_verdict/6`), with each file linked to its Linear upload (`Report.ledger/4`). A
  # carried pass and a skip ran no pass, so theirs render the outcome alone. Publishing uploads the
  # pass's files to Linear one by one, up to a minute for a pass with many pictures, so it is a task
  # of its own (`opts[:start_task]`): the ticket moves on the verdict without waiting for its copy.
  defp publish_report(issue, opts, head, outcome, target, ledger? \\ true) do
    outcome = Map.merge(outcome, %{sha: head, target_state: target})
    events = if ledger?, do: pass_events(issue, opts)
    run_id = if events, do: qa_run_id(issue, opts, head)
    report_opts = Keyword.take(opts, [:linear_client, :upload_client, :settings])
    start_task = Keyword.get(opts, :start_task, &Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, &1))

    {:ok, _task} =
      start_task.(fn ->
        ledger = if events, do: Report.ledger(issue, events, run_id, report_opts), else: %{}

        with {:error, reason} <- Report.publish(issue, outcome |> Map.merge(ledger) |> Report.render(), Keyword.take(opts, [:linear_client, :settings])),
             do: Logger.warning("Failed to publish the QA report for #{issue_label(issue)}: #{inspect(reason)}")
      end)

    :ok
  end

  # A job with no repo key recorded no events (`record_pass_verdict/6`).
  defp pass_events(issue, opts) do
    with true <- is_binary(repo_key(issue, opts)), events when is_list(events) <- RunStore.list_ticket_events(issue.id, []), do: events, else: (_none -> nil)
  end

  # The step into `Merging`. With the repo's manual review `on`, the verdict pauses the ticket where
  # it is on a Needs Decision hold carrying the summary and waits for a person's confirmation
  # (`SymphonyElixir.MergeConfirmation`); with it `off` — the default — the verdict moves the ticket
  # as it always did, as does one a person confirmed before (`extra.confirmed`). The gate itself is
  # the guard's edge table, not a check here.
  defp merge_entry(issue, opts, settings, signal, extra, parts) do
    if TransitionGuard.confirmation_required?(signal, %{settings: settings}) and not Map.get(extra, :confirmed, false) do
      confirm_merge(issue, opts, parts)
    else
      issue |> move(opts, settings, signal, extra) |> checks_open(issue, opts, settings, {signal, extra})
    end
  end

  # A pass the guard refuses to carry into Merging, because checks of the plan are still open (QA
  # did not prove its `qa_step` and `design_match` ones, or a `test` or `removed` one is open).
  # The `before_merge` Conductor turn runs
  # first (`Conductor.before_merge_held/3`, `opts[:merge_conductor]`): it may prove a check from the
  # pass's own record, move the ticket, or name what is missing. Then the guard is asked again:
  # nothing owed carries the pass into Merging; checks still open send the ticket to Rework on the
  # guard's own `:merge_held` edge, with the Conductor's words as the reason when it gave some, else
  # the checks named, instead of sitting in QA where every read would pass and be refused again.
  defp checks_open({:error, {:qa_move_failed, _signal, {:open_checks, _ids}}}, issue, opts, settings, {signal, extra}) do
    case Keyword.get(opts, :merge_conductor, &Conductor.before_merge_held/2).(issue, repo_key(issue, opts)) do
      turn when turn in [:moved, :held] ->
        Logger.info("QA passed with checks open; the Conductor's before_merge turn routed the ticket issue_id=#{issue.id} issue_identifier=#{issue.identifier}")
        :ok

      {:none, said} ->
        issue |> move(opts, settings, signal, extra) |> still_open(issue, opts, settings, said)
    end
  end

  defp checks_open(result, _issue, _opts, _settings, _move), do: result

  defp still_open({:error, {:qa_move_failed, _signal, {:open_checks, ids}}}, issue, opts, settings, said) do
    reason = "QA passed, but the plan's checks #{Enum.join(ids, ", ")} are still open: the ticket does not merge until they are proved"
    Logger.warning("#{reason} issue_id=#{issue.id} issue_identifier=#{issue.identifier}")
    move(issue, opts, settings, :merge_held, %{reason: conductor_reason(said, reason)})
  end

  defp still_open(result, _issue, _opts, _settings, _said), do: result

  defp conductor_reason(said, reason) when is_binary(said) and said != "", do: String.slice(reason <> ". The Conductor: " <> String.trim(said), 0, 2_000)
  defp conductor_reason(_said, reason), do: reason

  defp confirm_merge(issue, opts, parts) do
    summary = MergeConfirmation.summary(issue, opts, parts)

    case MergeConfirmation.pause(issue, opts, summary) do
      :ok ->
        record_move_signal(issue, opts, :merge_confirmation, %{target: "Merging", reason: parts[:recommendation]})
        :ok

      {:error, reason} ->
        {:error, {:qa_merge_confirmation_failed, reason}}
    end
  end

  # Every move goes through the one writer. `run/3` only ever gets here for a ticket already in the
  # configured QA state (`qa_run?/2`), which is the origin of each of these edges in the table;
  # the table itself is what defines them, and is tested directly.
  defp move(issue, opts, settings, signal, extra) do
    ctx = Map.merge(%{settings: settings, repo_key: repo_key(issue, opts)}, extra)
    target = TransitionGuard.target(signal, ctx)

    case TransitionGuard.perform(issue.id, signal, ctx, tracker_opts(opts)) do
      :ok ->
        record_move_signal(issue, opts, signal, Map.put(extra, :target, target))
        :ok

      {:error, reason} ->
        {:error, {:qa_move_failed, signal, reason}}
    end
  end

  defp tracker_opts(opts) do
    case Keyword.get(opts, :tracker) do
      nil -> []
      tracker -> [tracker: tracker]
    end
  end

  defp qa_run_id(issue, opts, head), do: Keyword.get(opts, :run_id) || "qa-#{issue.identifier}-#{String.slice(to_string(head), 0, 12)}"

  # A verdict the QA pass reached, after the pass's own events: one `evidence` per step that cites
  # evidence, then, on a `fail`, one `finding.recorded` per finding. The QA run writes them
  # (`agent{run_id, run_kind: "qa"}`), keyed on the run and their position, so handling the same
  # outcome again writes none twice. A write that fails is logged (`TicketSignals.record_event/5`)
  # and changes neither the verdict nor the move.
  defp record_pass_verdict(issue, opts, head, verdict, outcome, details \\ %{}) do
    repo_key = repo_key(issue, opts)

    if is_binary(repo_key) do
      run_id = qa_run_id(issue, opts, head)
      record_evidence(repo_key, issue, run_id, outcome)
      record_checks(repo_key, issue, run_id, head, verdict, outcome)
      if verdict == "fail", do: record_findings(repo_key, issue, run_id, outcome)
      if verdict == "pass", do: confirm_findings(repo_key, issue, run_id, head)
    end

    record_verdict(issue, opts, head, verdict, details, VerdictFacts.qa(outcome))
  end

  # A groomed ticket's check QA saw pass is proved by QA on this head (`TicketJourney.record_walked/4`):
  # each walked check through the step the pass's own plan gave it, and on a pass each design check
  # the passing Design check judged, resting on that step's own event.
  defp record_checks(repo_key, issue, run_id, head, verdict, outcome) do
    opts = [actor: {:agent, run_id, @run_kind}, run_id: run_id, head_sha: head]
    opts = opts ++ design_opts(issue, run_id, verdict, outcome)
    TicketJourney.record_walked(repo_key, issue, Map.get(outcome, :steps, []), opts)
  end

  defp design_opts(issue, run_id, "pass", %{design: %{} = design}), do: [design: design, design_evidence: design_event(issue.id, run_id)]
  defp design_opts(_issue, _run_id, _verdict, _outcome), do: []

  # The design check's own `step.completed` in this run, or nil.
  defp design_event(issue_id, run_id) do
    events = with {:error, _unreadable} <- RunStore.list_ticket_events(issue_id, types: ["step.completed"]), do: []
    events |> Enum.reverse() |> Enum.find_value(&(&1.run_id == run_id and Map.get(&1.payload, :step_id) in Steps.design_check_ids() and &1.id))
  end

  # Every step is recorded, with its answer in the one shape a QA step's answer has (`result`: its
  # status and what QA saw, `SymphonyElixir.TicketEvents.Types.step_answer_spec/0`), the environment
  # it was proved in and its evidence: the files the pass kept as the event's artifacts, any other
  # entry (a CI run's URL) as `links`. A file already on the run's record (a picture a QA tool
  # recorded as it took it) is not attached again: the step
  # names its path in `links`, and the QA report links it from there. The QA report renders its
  # steps from these events (`Report.render/1`).
  defp record_evidence(repo_key, issue, run_id, outcome) do
    artifacts = Map.get(outcome, :artifacts)
    on_record = on_record(issue.id, run_id)

    steps =
      for step <- Map.get(outcome, :steps, []) do
        entries = Map.get(step, :evidence, [])
        {named, ids} = entries |> resolved_entries(artifacts) |> Enum.split_with(fn {_entry, id} -> MapSet.member?(on_record, id) end)
        links = (unresolved(artifacts, entries) || []) ++ Enum.map(named, &elem(&1, 0))

        fields = %{
          step: cut(step.name, 200),
          result: step_answer(step),
          environment: Map.get(step, :environment),
          links: if(links == [], do: nil, else: links)
        }

        ids = ids |> Enum.map(&elem(&1, 1)) |> Enum.uniq()

        {"#{step.name}: #{step.status}", ids, fields}
      end

    steps
    |> Enum.with_index(1)
    |> Enum.each(fn {{caption, ids, fields}, n} ->
      payload = Map.put(fields, :caption, cut(caption, 500))
      TicketSignals.record_event(repo_key, issue.id, "evidence", payload, pass_event_opts(run_id, "evidence:#{run_id}:#{n}", ids))
    end)
  end

  # The files the run's evidence carries so far.
  defp on_record(issue_id, run_id) do
    for %{artifacts: ids} <- List.wrap(RunStore.list_ticket_events(issue_id, run_id: run_id, types: ["evidence"])), id <- ids, into: MapSet.new(), do: id
  end

  defp resolved_entries(entries, artifacts) do
    for entry <- entries, id = QaAgent.evidence_artifact(artifacts, entry), is_binary(id), uniq: true, do: {entry, id}
  end

  defp step_answer(step) do
    case cut(Map.get(step, :details), 1_500) do
      details when is_binary(details) and details != "" -> %{status: step.status, actual: details}
      _none -> %{status: step.status}
    end
  end

  defp unresolved(artifacts, entries) do
    case Enum.filter(entries, &is_nil(QaAgent.evidence_artifact(artifacts, &1))) do
      [] -> nil
      links -> links
    end
  end

  # Each finding until the findings model classifies them (epic 4): `unclassified` and `unrated`,
  # its line as the description, its step and viewport as given and its evidence as written. Its
  # artifacts are the files its evidence names, or those of the step it names when it cites none.
  defp record_findings(repo_key, issue, run_id, outcome) do
    artifacts = Map.get(outcome, :artifacts)
    steps = Map.get(outcome, :steps, [])
    resolved = issue.id |> ticket_findings() |> Enum.filter(&(&1.state in [:resolved, :confirmed])) |> Enum.reverse()

    outcome
    |> finding_details()
    |> Enum.with_index(1)
    |> Enum.map_reduce(resolved, fn {finding, n}, candidates ->
      {match, rest} = take_match(candidates, finding)
      {{finding, n, match}, rest}
    end)
    |> elem(0)
    |> Enum.each(fn {finding, n, match} ->
      ids =
        case finding.evidence do
          [] -> resolved(artifacts, step_evidence(steps, finding.step))
          entries -> resolved(artifacts, entries)
        end

      payload = %{
        class: "unclassified",
        severity: "unrated",
        description: cut(finding.line, 2_000),
        step: cut(finding.step, 200),
        viewport: cut(finding.viewport, 100),
        evidence: if(finding.evidence == [], do: nil, else: finding.evidence)
      }

      opts = pass_event_opts(run_id, "finding:#{run_id}:#{n}", ids) ++ [supersedes: match && match.resolution.id]
      TicketSignals.record_event(repo_key, issue.id, "finding.recorded", payload, opts)
    end)
  end

  # The report finding's class is `unclassified` until the findings model classifies them.
  defp take_match(candidates, %{step: step} = finding) when is_binary(step) do
    key = {"unclassified", match_text(step), match_text(finding.viewport)}

    case Enum.split_with(candidates, &(finding_key(&1.finding) == key)) do
      {[match | others], rest} -> {match, others ++ rest}
      {[], rest} -> {nil, rest}
    end
  end

  defp take_match(candidates, _finding), do: {nil, candidates}

  defp finding_key(%{payload: payload}), do: {match_text(Map.get(payload, :class)), match_text(Map.get(payload, :step)), match_text(Map.get(payload, :viewport))}

  defp match_text(text) when is_binary(text), do: text |> String.trim() |> String.downcase()
  defp match_text(_text), do: nil

  # A pass confirms every finding resolved and awaiting QA. The machine writes it, in the QA run,
  # keyed by the resolution, so handling the same pass again confirms nothing twice.
  defp confirm_findings(repo_key, issue, run_id, head) do
    for %{state: :resolved, finding: finding, resolution: resolution} <- ticket_findings(issue.id) do
      payload = %{finding_id: finding.id, resolution: resolution.id, head: head}
      TicketSignals.record_event(repo_key, issue.id, "finding.confirmed", payload, run_id: run_id, head_sha: head)
    end

    :ok
  end

  defp ticket_findings(issue_id) do
    events = RunStore.list_ticket_events(issue_id, [])
    if is_list(events), do: TicketEvents.findings(events), else: []
  end

  # The findings the agent gave, else its failing steps, as `QaAgent.failure_findings/1` reads them.
  defp finding_details(%{finding_details: [_ | _] = details}), do: details

  defp finding_details(%{findings: [_ | _] = findings}) do
    for line <- findings, is_binary(line), do: %{line: line, step: nil, viewport: nil, evidence: []}
  end

  defp finding_details(outcome) do
    for %{status: "fail"} = step <- Map.get(outcome, :steps, []),
        do: %{line: String.trim("#{step.name}: #{step.details}"), step: step.name, viewport: nil, evidence: step.evidence}
  end

  defp step_evidence(_steps, nil), do: []

  defp step_evidence(steps, name) do
    name = String.downcase(name)
    Enum.find_value(steps, [], &(String.downcase(&1.name) == name and &1.evidence))
  end

  defp resolved(artifacts, entries) do
    entries |> Enum.map(&QaAgent.evidence_artifact(artifacts, &1)) |> Enum.reject(&is_nil/1) |> Enum.uniq()
  end

  defp pass_event_opts(run_id, key, ids), do: [actor: {:agent, run_id, @run_kind}, idempotency: key, artifacts: ids]

  defp cut(nil, _max), do: nil
  defp cut(text, max), do: String.slice(text, 0, max)

  # The QA run gave the verdict, so its event names that run, as its evidence and findings do, and
  # carries what QA said (its summary, steps and findings) in its typed fields (`VerdictFacts.qa/1`).
  defp record_verdict(issue, opts, head, outcome, details \\ %{}, facts \\ %{}) do
    run_opts = [run_id: qa_run_id(issue, opts, head), facts: facts]
    TicketSignals.record_verdict(repo_key(issue, opts), issue.id, @verdict_kind, head, outcome, details, run_opts)
  end

  defp record_move_signal(issue, opts, signal, extra) do
    details =
      extra
      |> Map.take([:target, :reason, :carried])
      |> Map.put(:signal, to_string(signal))

    TicketSignals.record(repo_key(issue, opts), issue.id, @verdict_kind, details)
  end

  # The ticket's newest `qa` verdict, whatever head it judged: a pass is carried only while it is the
  # newest, since a newer fail or blocked is the verdict.
  defp latest_verdict(repo_key, issue_id), do: List.first(Handoff.verdicts(repo_key, issue_id, @verdict_kind))

  # The newest verdict bound to `head`, or nil. `head` is the workspace's real head — an unreadable
  # one parks the run before it gets here (`park_unreadable_head/2`) — so it always binds to a commit.
  defp verdict_for_head(repo_key, issue_id, head) do
    repo_key
    |> Handoff.verdicts(issue_id, @verdict_kind)
    |> Enum.find(&(&1.head_sha == head))
  end

  defp verdict_reason(%{findings: [first | _]}) when is_binary(first), do: first
  defp verdict_reason(%{reason: reason}) when is_binary(reason) and reason != "", do: reason
  defp verdict_reason(_outcome), do: "the run could not verify the change"

  defp repo_key(issue, opts), do: Keyword.get(opts, :repo_key) || Map.get(issue, :repo_key)

  defp issue_label(%Issue{identifier: identifier}) when is_binary(identifier), do: identifier
  defp issue_label(%Issue{id: id}), do: inspect(id)

  defp section(description, heading) do
    lines = String.split(description, "\n")

    case Enum.find_index(lines, &Regex.match?(heading, &1)) do
      nil ->
        nil

      index ->
        body =
          lines
          |> Enum.drop(index + 1)
          |> Enum.take_while(&(not Regex.match?(@any_heading, &1)))
          |> Enum.join("\n")
          |> String.trim()

        if body == "", do: nil, else: body
    end
  end

  defp normalize_state(state), do: state |> String.trim() |> String.downcase()
end
