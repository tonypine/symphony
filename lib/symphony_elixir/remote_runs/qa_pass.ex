defmodule SymphonyElixir.RemoteRuns.QaPass do
  @moduledoc """
  A QA pass that goes to a host (`on_host?/2`, which the agent run asks before it builds anything,
  `SymphonyElixir.AgentRunner`): the guards before it run here, on Symphony's clone of the
  repository at the pull request's head (`head/2`), with no workspace, hook or dev server on this
  Mac (`SymphonyElixir.QaVerification.run_on_host/2`: the PR check, a carried pass, `QaPolicy`,
  `EmptyChange`, the `QaState` gate, `QaPreCheck`). When they let it go, its agent runs in a
  sandbox on a host whose placement fits the manifest's products
  (`SymphonyElixir.RemoteRuns.Dispatcher`).

  `dispatch/4` sends it (`SymphonyElixir.RemoteRuns.HostRun`, kind `qa`): the QA prompt of the job
  the guards built (`SymphonyElixir.QaAgent.prompt/2`) with a section on the runner's `ui_*` tools,
  the steps of `phases.qa`, and the pass's context (`qa`), which the spec keeps: the head the
  verdict binds to, which the clone keeps on the run's branch (`qa/<identifier>`), the PR, the
  playbooks, the pre-checks and what no playbook of the pass can prove.

  `apply_end/4` applies the run's end, once its `run.finished` arrived
  (`SymphonyElixir.RemoteRuns.FinishedRun`): the verdict the runner held (`qa_verdict`) moves the
  ticket as a pass on this Mac does (`QaVerification.apply_host_pass/4`), with the gaps, the
  evidence the run reported and whether an app started; a run that ended without a verdict is a
  block. A stopped run applies nothing, nor does a run lost with its runner or host
  (`SymphonyElixir.RemoteRuns.RunnerLoss`), and a run a provider's usage limit ended is held as on the
  Mac: nothing recorded, the ticket untouched, and the waiting task ends on the limit. The end is
  recorded (`run.decided`) and told to the task waiting on the run.

  An epic review's pass (`review_epic/3`, `SymphonyElixir.EpicReview`) goes to a host the same way,
  at the head of the base branch: its end is handed back to the waiting review, which decides it
  (files the follow-ups, closes the epic, or blocks), rather than applied here. A base head that
  does not build there is a `fail` the review files as a follow-up, as a red base branch is. A
  pass that ended while no review waited on it (Symphony restarted under it) is left undecided,
  and the review that starts again takes it rather than running the pass again.
  """

  require Logger

  alias SymphonyElixir.{Config, Orchestrator, PhaseSteps, QaAgent, QaVerification, RunStore, TicketEvents}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.QaAgent.Verdict
  alias SymphonyElixir.RemoteRuns.{HostFaults, HostRun}
  alias SymphonyElixir.{TicketPullRequest, TicketRecord, UsageLimit}

  # A run stopped, or lost with its runner or host, has no pass to apply: the ticket's next pass
  # runs, and an epic review's is its error, which runs the review again.
  @unapplied_outcomes ~w(stopped lost)
  # The outcomes of a run that ended its pass, verdict or none.
  @pass_outcomes ~w(passed failed)
  @evidence_note ~r/\AQA (?:picture|element tree|gap list|report): (.+)\z/s

  @host_section """
  ## This pass runs on a host

  This pass runs in a sandbox on a host, not on the Mac. Drive the products through the `ui_*` tools
  (`ui_start_app` starts a product's app environment and its UI adapter; `ui_look`, `ui_find`,
  `ui_click`, `ui_type` and the rest act on it), not the `qa_*` tools, which this sandbox does not
  have. A tool that answers `gap` is a tool the adapter does not offer: it is reported with the pass
  and is never a finding. A tool that answers `environment_fault` names what the host lacks: block
  on it, naming it. The pictures and reports the tools keep are the pass's evidence: name their
  paths, as the tools answered them, in each step's `evidence`. Name `host` as each step's `environment`
  (the app you drove in this host's sandbox), never `fixture` or `live`. End the pass with one `qa_verdict` call.
  """

  @doc """
  Whether the QA pass of `issue` goes to a host: `opts[:qa_on_host]` when given, else whether its
  repository's manifest has a product with an app environment
  (`SymphonyElixir.RemoteRuns.Dispatcher.qa_on_host?/2`, through `HostRun.dispatcher/0`), read in
  Symphony's clone, made first when it is missing (`clone_if_missing`): this runs in the pass's own
  task, which may wait on git. A ticket with no repository stays here.
  """
  @spec on_host?(Issue.t(), keyword()) :: boolean()
  def on_host?(%Issue{} = issue, opts) do
    case {Keyword.fetch(opts, :qa_on_host), Keyword.get(opts, :repo_key) || issue.repo_key} do
      {{:ok, on_host?}, _repo_key} -> on_host? == true
      {:error, repo_key} when is_binary(repo_key) -> HostRun.dispatcher().qa_on_host?(%{repo_key: repo_key, issue_id: issue.id, identifier: issue.identifier}, clone_if_missing: true)
      {:error, _none} -> false
    end
  end

  @doc """
  The head of `issue`'s pull request in Symphony's clone of `repo_key`, which the guards of its pass
  read (`SymphonyElixir.RemoteRuns.Dispatcher.qa_head/2`, through `HostRun.dispatcher/0`), on the
  pull request's branch as `SymphonyElixir.TicketPullRequest` keeps it, else on the pull request's
  own head (`refs/pull/<number>/head`, the number read from its URL).
  """
  @spec head(Issue.t(), String.t()) :: {:ok, %{clone: Path.t(), head: String.t()}} | {:error, term()}
  def head(%Issue{} = issue, repo_key) do
    HostRun.dispatcher().qa_head(%{repo_key: repo_key, issue_id: issue.id, identifier: issue.identifier}, head_source(repo_key, issue.id))
  end

  @doc """
  Sends the QA pass of `issue` to a host and waits for its end (`HostRun.run/3`). `job` is the QA
  agent's job the guards built (`QaVerification`), `pass` the pass's context (`t:SymphonyElixir.RemoteRuns.RunSpec.qa/0`
  without `pr_branch`, read here). `opts` are the run's: `run_profile`, `repo_key`, `settings`,
  `host_run_recipient` (the orchestrator, told the run's host) and `qa_steps` (the steps of
  `phases.qa`, `SymphonyElixir.PhaseSteps.steps/1` by default). A ticket's pass answers `:ok` once
  its end is applied (`apply_end/4`); an epic review's answers `{:ok, pass_end}`, the end handed
  back to it.
  """
  @spec dispatch(Issue.t(), map(), map(), keyword()) :: :ok | {:ok, map()} | {:error, term()}
  def dispatch(%Issue{} = issue, job, pass, opts) do
    repo_key = Keyword.get(opts, :repo_key) || issue.repo_key
    pass = Map.put_new_lazy(pass, :pr_branch, fn -> pr_branch(repo_key, issue.id) end)

    run_opts =
      opts
      |> Keyword.merge(
        run_id: job.run_id,
        repo_key: repo_key,
        run_profile: %{Keyword.fetch!(opts, :run_profile) | kind: :qa},
        host_prompt: QaAgent.prompt(Map.put(job, :on_host, true), QaAgent.parent(issue)) <> "\n\n" <> @host_section,
        qa: pass,
        qa_steps: Keyword.get_lazy(opts, :qa_steps, fn -> PhaseSteps.steps(:qa) end),
        branch: "qa/#{issue.identifier}"
      )

    Logger.info("QA for #{issue.identifier} head=#{pass.head} goes to a host run_id=#{job.run_id}")
    HostRun.run(issue, Keyword.get(opts, :host_run_recipient), run_opts)
  end

  @doc """
  Runs the agent pass of an epic review (`SymphonyElixir.EpicReview`): `job` is the review's QA job
  (`epic_review: true`, `sha` the head of the base branch). It goes to a host when its repository's
  products have an app environment (`on_host?/2`), at that head, which the clone keeps from the base
  branch, and the pass its run reported comes back as a pass on this Mac does
  (`SymphonyElixir.QaAgent.run/3`'s answer): the verdict its agent recorded with its gaps and the
  evidence files, a block naming what the host could not give it (`HostFaults`), or one saying the
  run ended without a verdict. A run that could not start or did not end as a pass is
  `{:error, {:host_run_failed, reason}, tokens}`, the review's own error. A repository with no app
  environment runs the pass here (`QaAgent.run/3`). `opts` are the review's: `run_profile`,
  `host_run_recipient` and `qa_on_host` (`on_host?/2`) among them.
  """
  @spec review_epic(map(), Schema.t(), keyword()) :: {:ok, %{result: map(), tokens: map()}} | {:error, term(), map()}
  def review_epic(%{epic_review: true, issue: %Issue{} = issue} = job, %Schema{} = settings, opts) do
    opts = Keyword.merge(opts, settings: settings, repo_key: job.repo_key)

    if on_host?(issue, opts) do
      pass = %{
        head: job.sha,
        pr_url: nil,
        pr_branch: Config.base_branch(job.repo_key),
        playbooks: Enum.map(job.playbooks, & &1.kind),
        environments: nil,
        checks: [],
        unprovable: %{unselected: [], dev_server_ruled_out: nil},
        epic_review: true
      }

      case unclaimed_pass(job) do
        {:ok, pass_end} -> epic_pass({:ok, pass_end})
        nil -> job.issue |> dispatch(job, pass, opts) |> epic_pass()
      end
    else
      QaAgent.run(job, settings, opts)
    end
  end

  # The pass a run of this review (its run id names the head) ended while no review waited on it:
  # Symphony restarted under it. The newest of the run's events is its `run.finished`, a pass with
  # no usage limit, and no decision took it yet: the review takes it, records it decided, and does
  # not run the pass again.
  defp unclaimed_pass(%{run_id: run_id, repo_key: repo_key, issue: %Issue{id: issue_id}}) do
    with [_ | _] = events <- TicketEvents.query(issue_id, types: ~w(run.dispatched run.finished run.decided), run_id: run_id, limit: :all),
         %{type: "run.finished", payload: payload} <- Enum.max_by(events, &{DateTime.to_unix(&1.at, :microsecond), &1.seq}),
         true <- field(payload, :outcome) in @pass_outcomes and usage_limit(payload) == nil do
      Logger.info("Epic review of issue_id=#{issue_id} takes the pass run #{run_id} ended while no review waited")
      record_decided(run_id, %{ticket: %{repo_key: repo_key, issue_id: issue_id}}, %{result: "decided"})
      {:ok, pass_end(run_id, issue_id, payload)}
    else
      _none -> nil
    end
  end

  # The base head that does not build is the epic's gap, as a red base branch is: a `fail` whose
  # findings the review files as a follow-up, never a block for self-heal or a fix ticket of the
  # environment.
  defp epic_pass({:ok, pass_end}) do
    case HostFaults.build_failure(pass_end.faults) do
      nil ->
        epic_verdict(pass_end)

      build ->
        {:ok,
         %{
           result: pass_end.verdict |> QaVerification.host_build_outcome(build) |> Map.merge(%{artifacts: %{files: pass_end.files, transcript: nil}, gaps: pass_end.gaps}),
           tokens: QaAgent.empty_tokens()
         }}
    end
  end

  # `HostRun.run/3` answers a bare `:ok` only for a run decided, skipped or awaiting, which a QA
  # run is never told: no pass came back.
  defp epic_pass(:ok), do: {:error, {:host_run_failed, :no_pass}, QaAgent.empty_tokens()}
  defp epic_pass({:error, {:usage_limited, _info} = reason}), do: {:error, reason, QaAgent.empty_tokens()}
  defp epic_pass({:error, reason}), do: {:error, {:host_run_failed, reason}, QaAgent.empty_tokens()}

  defp epic_verdict(pass_end) do
    fault = HostFaults.block(pass_end.faults)

    result =
      case Verdict.from_map(pass_end.verdict) do
        {:ok, result} ->
          result
          |> Map.merge(%{artifacts: %{files: pass_end.files, transcript: nil}, gaps: pass_end.gaps})
          |> QaVerification.with_host_fault(fault)

        {:error, reason} ->
          why = "the QA run on its host ended without a verdict: #{QaVerification.host_pass_error(pass_end.verdict, reason, pass_end.error)}"
          Map.merge(%{verdict: :blocked, summary: why, reason: why, steps: [], findings: [], gaps: pass_end.gaps}, fault || %{})
      end

    {:ok, %{result: result, tokens: QaAgent.empty_tokens()}}
  end

  defp pr_branch(repo_key, issue_id) do
    case TicketPullRequest.get(repo_key, issue_id) do
      %{branch: branch} when is_binary(branch) -> branch
      _none -> nil
    end
  end

  # The pull request's branch, else its number (`{:pull, number}`), which names its own head.
  defp head_source(repo_key, issue_id) do
    with nil <- pr_branch(repo_key, issue_id),
         %{pr_url: pr_url} when is_binary(pr_url) <- TicketPullRequest.get(repo_key, issue_id),
         [_url, number] <- Regex.run(~r{/pull/(\d+)}, pr_url) do
      {:pull, String.to_integer(number)}
    else
      branch when is_binary(branch) -> branch
      _none -> nil
    end
  end

  @doc """
  Applies the end of the QA run `run_id` of `spec` (as kept, `RunSpec.encode/1`) from its
  `run.finished` `payload`. Options go to `QaVerification.apply_host_pass/4` (`settings`, the
  stand-ins of its tests) and `fetch_issue` reads the ticket (`TicketRecord.fetch/1` by default).
  """
  @spec apply_end(String.t(), map(), map(), keyword()) :: :decided | :failed | :skipped | :held
  def apply_end(run_id, %{ticket: %{repo_key: repo_key, issue_id: issue_id}} = spec, payload, opts \\ []) do
    case {field(payload, :outcome), usage_limit(payload)} do
      {outcome, _limit} when outcome in @unapplied_outcomes ->
        unless HostRun.awaited?(run_id), do: Orchestrator.request_refresh(repo_key, due: :now)
        :ok = HostRun.notify_end(run_id, HostRun.convert_run_finished_to_run_end(payload))
        :skipped

      {_ended, %{} = info} ->
        hold(run_id, spec, info)

      {_ended, nil} when spec.qa.epic_review == true ->
        hand_back(run_id, spec, payload)

      {_ended, nil} ->
        # One decision per ticket at a time, as a coding run's end (`FinishedRun.decide/2`).
        :global.trans({{SymphonyElixir.RemoteRuns.FinishedRun, issue_id}, self()}, fn ->
          apply_verdict(run_id, spec, payload, Keyword.merge([repo_key: repo_key, run_id: run_id], opts))
        end)
    end
  end

  # A run whose turn a provider's usage limit ended, or whose agent could not reach the model API,
  # is held as a pass on the Mac is (`QaVerification`'s agent error): no verdict, no report, no
  # decision recorded and the ticket's state untouched; the task waiting on it ends on the limit
  # (`{:usage_limited, info}`), which the orchestrator holds until it resets.
  defp hold(run_id, spec, info) do
    Logger.info(
      "QA run #{run_id} of issue_id=#{spec.ticket.issue_id} could not run (provider usage limit or unreachable model API); " <>
        "the ticket keeps its state and the run starts again once the hold lifts"
    )

    :ok = HostRun.notify_end(run_id, {:held, {:usage_limited, info}})
    :held
  end

  # An epic review's pass is decided by the review that waits on it (`review_epic/3`): its end is
  # handed back, and recorded as decided once handed. A pass no review waits on (Symphony restarted
  # while it ran) is left undecided for the review that starts again to take (`unclaimed_pass/1`).
  defp hand_back(run_id, spec, payload) do
    if HostRun.awaited?(run_id) do
      :ok = HostRun.notify_end(run_id, {:pass, pass_end(run_id, spec.ticket.issue_id, payload)})
      record_decided(run_id, spec, %{result: "decided"})
      :decided
    else
      Logger.info("Epic review run #{run_id} of issue_id=#{spec.ticket.issue_id} ended with no review waiting; its pass waits for the review to start again")
      Orchestrator.request_refresh(spec.ticket.repo_key, due: :now)
      :skipped
    end
  end

  defp usage_limit(payload) do
    case field(payload, :usage_limit) do
      %{} = reported -> QaAgent.usage_limit({:usage_limited, UsageLimit.from_report(reported)})
      _none -> nil
    end
  end

  defp apply_verdict(run_id, spec, payload, opts) do
    fetch_issue = Keyword.get(opts, :fetch_issue, &TicketRecord.fetch/1)
    settings = Keyword.get_lazy(opts, :settings, &Config.settings!/0)

    with {:ok, %Issue{} = issue} <- fetch_issue.(spec.ticket.issue_id),
         pass_end = pass_end(run_id, spec.ticket.issue_id, payload),
         :ok <- QaVerification.apply_host_pass(issue, spec.qa, pass_end, Keyword.merge(opts, settings: settings, run_profile: run_profile(spec))) do
      decided(run_id, spec, %{result: "decided"}, :decided)
    else
      {:error, reason} ->
        Logger.warning("The QA verdict of run #{run_id} could not be applied: #{inspect(reason)}")
        decided(run_id, spec, %{result: "failed", error: String.slice(inspect(reason), 0, 2_000)}, :failed)
    end
  end

  # The model the run's agent ran on, as its spec carries it, which a block records; nil leaves the
  # QA profile's, as on the Mac.
  defp run_profile(spec) do
    case field(Map.get(spec, :agent) || %{}, :model) do
      model when is_binary(model) -> %{model: model}
      _none -> nil
    end
  end

  # What the run reported of its pass: the verdict it held (string keys, as the agent sent it), the
  # gaps, whether an app started, what its host could not give it (`faults`), the end of a pass
  # walked in steps (`stepped`, `SteppedQa.result/1`), why it ended without a verdict, and the files of its evidence as
  # this Mac keeps them: each note the runner recorded with a picture or report names its path as
  # the tool answered it, which a step's `evidence` names, and carries its artifact. Each file is
  # found by that whole path and by its artifact id, never by its file name alone: two products'
  # `screenshot.png` are two files.
  defp pass_end(run_id, issue_id, payload) do
    qa = field(payload, :qa) || %{}

    %{
      verdict: stringify(field(qa, :verdict)),
      gaps: Enum.map(List.wrap(field(qa, :gaps)), &%{tool: field(&1, :tool), adapter: field(&1, :adapter), reason: field(&1, :reason)}),
      app_started: field(qa, :app_started) == true,
      faults: List.wrap(field(qa, :faults)),
      stepped: stringify(field(qa, :stepped)),
      error: field(payload, :error),
      files: evidence_files(run_id, issue_id)
    }
  end

  defp evidence_files(run_id, issue_id) do
    events = with {:error, _unreadable} <- RunStore.list_ticket_events(issue_id, run_id: run_id, types: ["note"]), do: []

    for %{payload: payload, artifacts: [id | _rest]} <- events,
        [_text, path] <- [Regex.run(@evidence_note, to_string(field(payload, :text)))],
        name <- [path, id],
        into: %{},
        do: {name, id}
  end

  defp decided(run_id, spec, payload, answer) do
    record_decided(run_id, spec, payload)
    :ok = HostRun.notify_end(run_id, if(answer == :decided, do: :decided, else: {:failed, payload[:error]}))
    answer
  end

  defp record_decided(run_id, spec, payload) do
    %{repo_key: repo_key, issue_id: issue_id} = spec.ticket

    with {:error, reason} <- TicketEvents.record(repo_key, issue_id, "run.decided", Map.put(payload, :run_id, run_id), run_id: run_id) do
      Logger.warning("The decision on QA run #{run_id} was not recorded reason=#{inspect(reason)}")
    end

    Orchestrator.request_refresh(repo_key, due: :now)
  end

  defp stringify(%{} = map), do: Map.new(map, fn {key, value} -> {to_string(key), stringify(value)} end)
  defp stringify(list) when is_list(list), do: Enum.map(list, &stringify/1)
  defp stringify(value), do: value

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
