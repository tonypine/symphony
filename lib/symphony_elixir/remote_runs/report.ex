defmodule SymphonyElixir.RemoteRuns.Report do
  @moduledoc """
  Applies what a runner in a remote sandbox reports (`POST /run-api/:run_id/reports`,
  `SymphonyElixirWeb.RunApiController`): the same events and artifacts the step walker records on
  the Mac through `SymphonyElixir.PhaseSteps.LocalSink`.

  A report is `%{"seq", "type", "payload", "artifact", "artifact_compression", "artifact_meta", "head_sha"}`: the runner
  numbers its reports from 1 and resends what Symphony has not acknowledged. The sandbox runs
  untrusted code, so a batch is checked whole before any of it is applied (`validate/1`): the `type`
  must be one the walker records through its sink (`step.started`, `step.completed`, `note`) or one
  of the runner's own (`run.prepared`, `run.setup_step`, `runtime.added`, `service.started`, `heavy_step.waiting`, `heavy_step.started`, `agent.event`, `tool.crashed`, `run.finished`; and `agent.usage`, its agent's token counts, and `agent.activity`, what its agent said and did, which are no ticket events: Symphony hands them to the run's waiting task, `HostRun.notify_usage/3` and `HostRun.notify_activity/2`); the payload must pass the
  ticket event catalog (`SymphonyElixir.TicketEvents.Types`) as the machine's, with the `run_id` of
  the events that name one set to the run's own, never the body's. Two more are the agent's: what
  its `run_checks` and `run_tests` tools record (`checks.ran`, `tests.ran`), which the runner runs
  in the sandbox; they pass the catalog and are recorded as the run's agent, of the kind of the spec
  Symphony kept for the run (`SymphonyElixir.RemoteRuns.RunSpec.stored/1`), so a run with no spec
  cannot report them. Some reports are not ticket
  events but what the walker's sink does on the Mac, applied the same way here:

    * `checks.refused` (`check_ids`, the checks of the plan the run met open or with a proof that
      does not hold, the `head` it met them on, and `missing_files`, the attached files of the
      repository its checkout no longer holds): the refusal `SymphonyElixir.ChecksHold.refused/4`
      records, on the checks of those ids that are still open and on those whose proof Symphony
      finds not to hold (`SymphonyElixir.CheckProof.unproved/4`), with `missing_tests`, the ids of
      the checks whose proof names a test its checkout does not hold (and `test_faults`, what is missing by check id), and `found_again`, the ids of the proved `removed` checks whose
      search finds their text in the checkout again;
    * `checks.searched` (`check_ids`, the open `removed` checks of the plan whose search found
      nothing in the run's checkout, and the `head`): each is recorded as proved by the search
      (`SymphonyElixir.TicketJourney.prove_searched/4`);
    * `step.transcript` (`event_id`, the `step.completed` the agent recorded, and its `step_id`),
      with the transcript as its artifact: the artifact is kept and put on that event
      (`SymphonyElixir.TicketEvents.attach_artifacts/2`).

  An `artifact` must be base64, of the artifact or, when `artifact_compression` is `zstd`, of it compressed
  (`SymphonyElixir.RemoteRuns.ArtifactCompression`), of a size and type the store keeps, described by an `artifact_meta` with a store `kind`, a short `label` and
  a plain `extension` (`.log`); `head_sha` is a 40-digit hex string or nothing. A batch with any
  invalid report is refused with each report's `seq` and reasons, and nothing of it is applied.

  `apply/2` applies a valid batch in `seq` order and only the next one in line: a report at or below
  the last applied `seq` is skipped, a gap stops the batch, and the answer is the last `seq` applied,
  which the runner resends from. The last applied `seq` is kept with the run
  (`SymphonyElixir.RunStore`), so a restart applies nothing twice; the ticket event also carries the
  report's `seq` as its idempotency key, so a crash between the event and the `seq` does not record
  it twice. A storage failure stops the batch where it is: what was applied stays, the `seq` is not
  advanced past a report that was not applied, and the answer is `{:error, {:unavailable, applied_through}}`
  for the runner to resend. Symphony keeps since when it refuses a run's reports (an `unavailable`
  answer, or an apply that raised or exited, which the Run API answers `500`)
  (`SymphonyElixir.RemoteRuns.RefusedReports`) until it takes them again, so a run it keeps
  refusing is ended rather than held (`SymphonyElixir.RemoteRuns.RunnerLoss.after_refusals/1`).

  A batch that applied the run's `run.finished` ends the run's stay on its host
  (`SymphonyElixir.RemoteRuns.Dispatcher.finish/1`): its token is revoked, its spec and how far its
  reports were applied are forgotten.
  """

  import Kernel, except: [apply: 2]

  require Logger

  alias SymphonyElixir.{Artifacts, CheckProof, ChecksHold, CodeSpan, RunStore, TicketEvents, TicketJourney}
  alias SymphonyElixir.PhaseSteps.LocalSink
  alias SymphonyElixir.RemoteRuns.{ArtifactCompression, Dispatcher, FinishedRun, HostRun, RefusedReports}
  alias SymphonyElixir.RemoteRuns.{RunSpec, SavedWork, SessionTranscripts, TransferLimits}
  alias SymphonyElixir.TicketEvents.Types

  # What the step walker records through its sink, the runner's own events and what the agent's
  # tools run in the sandbox record. Nothing else a machine may write to a ticket (a verdict, a
  # proved check, a cleared hold) is a runner's to write.
  @reportable_types ~w(step.started step.completed question.answer_delivered question.answer_corrected note run.prepared run.setup_step runtime.added runtime.not_added service.started heavy_step.waiting heavy_step.started agent.event agent.usage agent.activity run.finished checks.refused checks.searched step.transcript checks.ran tests.ran work.saved work.save_failed tool.crashed)
  # The reportable types the run's agent records, through the tools the runner runs for it.
  @agent_types ~w(checks.ran tests.ran)
  # The reportable types that are not ticket events but what the walker's sink does on the Mac.
  @sink_actions ~w(checks.refused checks.searched step.transcript agent.usage agent.activity)
  # The reportable types whose payload names the run: set from the path, never from the body.
  @run_types ~w(question.answer_delivered question.answer_corrected run.prepared run.setup_step runtime.added runtime.not_added service.started heavy_step.waiting heavy_step.started agent.event run.finished work.saved work.save_failed tool.crashed)
  # The reportable types of the run's setup, which its waiting task follows (`HostRun.notify_setup/3`).
  @setup_types ~w(run.prepared run.setup_step)
  # The token counts a runner reports of its agent's turns (`SymphonyElixir.Runner.Walk`).
  @usage_keys %{
    "input_tokens" => :input_tokens,
    "uncached_input_tokens" => :uncached_input_tokens,
    "cached_input_tokens" => :cached_input_tokens,
    "cache_creation_input_tokens" => :cache_creation_input_tokens,
    "output_tokens" => :output_tokens,
    "total_tokens" => :total_tokens,
    "usage_series" => :usage_series
  }
  @usage_events %{"token_count" => :token_count, "turn_completed" => :turn_completed}
  # What the agent said and did, as a runner forwards it (`SymphonyElixir.Runner.Walk`): the event and
  # the fields of each, all strings but `failed` and `symphony`.
  @activity_fields %{
    "session_started" => ~w(session_id),
    "agent_text" => ~w(text),
    "tool_use" => ~w(tool summary file phrase icon symphony),
    "tool_result" => ~w(text failed)
  }
  @activity_text_max 4_000
  @extension ~r/\A\.[a-z0-9]{1,10}\z/
  @head_sha ~r/\A[0-9a-f]{40}\z/
  @label_max 200
  @default_extension ".txt"
  @default_kind "step_output"

  @type problem :: %{seq: integer(), reasons: [String.t()]}
  @type applied_through :: non_neg_integer() | nil

  @doc "The event types a runner may report."
  @spec reportable_types() :: [String.t()]
  def reportable_types, do: @reportable_types

  @doc """
  Checks every report of a batch for run `run_id` (see the moduledoc): the batch ready to apply, or
  the problems of the reports that are not valid.
  """
  @spec validate(String.t(), [map()]) :: {:ok, [map()]} | {:error, [problem()]}
  def validate(run_id, reports) when is_binary(run_id) and is_list(reports), do: check_batch(run_id, reports, :runner)

  # A batch is the runner's (`apply/2`) or Symphony's own end of the run (`ended/4`): only Symphony
  # decides that a run's start was refused.
  defp check_batch(run_id, reports, writer) do
    run_kind = if Enum.any?(reports, &agent_report?/1), do: run_kind(run_id)
    checked = Enum.map(reports, &check(run_id, run_kind, writer, &1))

    case Enum.flat_map(checked, fn
           {:error, problem} -> [problem]
           {:ok, _report} -> []
         end) do
      [] -> {:ok, Enum.map(checked, fn {:ok, report} -> report end)}
      problems -> {:error, problems}
    end
  end

  @doc """
  Validates and applies `reports` of run `run_id` and answers the last `seq` applied in a row; of a batch of none, which
  a runner sends when a large report got no answer, only that.
  """
  @spec apply(String.t(), [map()]) ::
          {:ok, non_neg_integer()}
          | {:error, :unknown_run}
          | {:error, {:invalid, [problem()]}}
          | {:error, {:unavailable, applied_through()}}
  def apply(run_id, reports) when is_binary(run_id) and is_list(reports) do
    in_run_lock(run_id, fn -> run_id |> apply_in_lock(reports, :runner) |> note_refusal(run_id, reports) end)
  catch
    # A batch whose apply raised or exited is answered 500, which the runner resends as it does a
    # 503: Symphony refused it all the same.
    kind, reason ->
      :ok = RefusedReports.refused(run_id)
      :erlang.raise(kind, reason, __STACKTRACE__)
  end

  # Symphony keeps which runs' reports it could not store, and since when (`RefusedReports`), under
  # the run's lock, so a late answer never outdates a newer one.
  # A runner that asks what was applied has no report taken or refused.
  defp note_refusal(answer, _run_id, []), do: answer

  defp note_refusal({:error, {:unavailable, _applied}} = refused, run_id, _reports) do
    :ok = RefusedReports.refused(run_id)
    refused
  end

  defp note_refusal(answer, run_id, _reports) do
    :ok = RefusedReports.taken(run_id)
    answer
  end

  # One run's reports are applied one batch at a time, Symphony's own ends (`ended/4`) included.
  defp in_run_lock(run_id, fun), do: :global.trans({{__MODULE__, run_id}, self()}, fun)

  defp apply_in_lock(run_id, reports, writer) do
    with {:ok, checked} <- invalid(check_batch(run_id, reports, writer)),
         {:ok, progress} <- progress(run_id) do
      pending = checked |> Enum.uniq_by(& &1.seq) |> Enum.sort_by(& &1.seq)
      run_id |> advance(progress, pending) |> finished(run_id, pending)
    end
  end

  @doc """
  Ends run `run_id`, whose sandbox is gone with its host (a recreated host VM, a runner gone), as
  its runner's own end would: `ended/4` with outcome `lost`. Option `start_refused: true` marks a
  run lost because its host's agent declined its start for good
  (`SymphonyElixir.RemoteRuns.RunnerLoss.start_declined/4`): its ticket is held, not retried
  (`SymphonyElixir.RemoteRuns.HostRun`).
  """
  @spec lost(String.t(), String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def lost(run_id, error, opts \\ []) when is_binary(run_id) and is_binary(error), do: ended(run_id, "lost", error, opts)

  @doc """
  Ends run `run_id`, whose runner cannot report its own end, as that end would: a `run.finished`
  with `outcome` (`lost`, or `stopped` for a run stopped on a host that cannot hear it) and
  `error`, applied next in line after what the runner reported (`apply/2`), so its spec is
  forgotten and its ticket's waiting task told. The `seq` it takes is read under the run's lock, so
  a runner's report applied at the same time never takes its place. A run whose spec is gone ended
  already (`{:error, :unknown_run}`, nothing recorded); a run with a spec that Symphony has no
  record of only has its spec forgotten. Option `start_refused`, as `lost/3`'s. Option
  `ended_because` (one of `SymphonyElixir.ErrorSentence.ended_because_values/0`) says why the run ended so, and
  `runner_status` how its runner's process ended ("exit status 1"), when its host saw it; `memory_used_mb` and
  `memory_guaranteed_mb` are what a run stopped for memory used and was guaranteed. Option
  `wait_for_lock: false` takes the run's lock only if it is free now, and answers `{:error, :busy}`
  while a batch of the run's reports holds it, for a caller that must not wait on that batch.
  """
  @spec ended(String.t(), String.t(), String.t(), keyword()) :: {:ok, non_neg_integer()} | {:error, term()}
  def ended(run_id, outcome, error, opts \\ []) when is_binary(run_id) and outcome in ~w(lost stopped) and is_binary(error) do
    payload =
      ~w(ended_because runner_status memory_used_mb memory_guaranteed_mb)a
      |> Map.new(&{Atom.to_string(&1), Keyword.get(opts, &1)})
      |> Map.put("start_refused", Keyword.get(opts, :start_refused) == true || nil)
      |> Map.reject(fn {_field, value} -> is_nil(value) end)

    end_run = fn ->
      case RunStore.get_run_spec(run_id) do
        %{} -> end_in_lock(run_id, Map.merge(payload, %{"outcome" => outcome, "error" => error}))
        nil -> {:error, :unknown_run}
        {:error, _reason} = unreadable -> unreadable
      end
    end

    if Keyword.get(opts, :wait_for_lock, true), do: in_run_lock(run_id, end_run), else: in_free_run_lock(run_id, end_run)
  end

  # One try at the run's lock, which a batch being applied may hold.
  defp in_free_run_lock(run_id, fun) do
    case :global.trans({{__MODULE__, run_id}, self()}, fun, [node()], 0) do
      :aborted -> {:error, :busy}
      result -> result
    end
  end

  defp end_in_lock(run_id, payload) do
    seq =
      case RunStore.get_run_reports(run_id) do
        %{applied_through: applied} -> applied + 1
        _none -> 1
      end

    report = %{"seq" => seq, "type" => "run.finished", "payload" => payload}

    case apply_in_lock(run_id, [report], :symphony) do
      {:error, :unknown_run} ->
        :ok = Dispatcher.finish(run_id)
        {:error, :unknown_run}

      result ->
        result
    end
  end

  # The run's stay on its host ends once its `run.finished` is applied: its host is told, so the place is
  # free there too (`Dispatcher.run_ended_on_host/1`), and Symphony decides what
  # comes after it (`FinishedRun`) from what the run's spec said, read before the spec is forgotten.
  # A `run.finished` resent after it was applied finishes again what a failure left undone; once its
  # spec is gone there is nothing left to decide.
  defp finished({:ok, applied}, run_id, pending) do
    case Enum.find(pending, &(&1.type == "run.finished" and &1.seq <= applied)) do
      nil ->
        :ok

      %{payload: payload} ->
        spec = with({:error, _reason} <- RunStore.get_run_spec(run_id), do: nil)
        :ok = file_saved_session(run_id, spec)
        :ok = Dispatcher.finish(run_id)
        :ok = Dispatcher.run_ended_on_host(spec)
        FinishedRun.start(run_id, spec, payload)
    end

    {:ok, applied}
  end

  defp finished(error, _run_id, _pending), do: error

  # The run sends nothing more: a session it saved and did not send is kept from its save. Its end stands whatever comes
  # of it, and the save is not removed before its session is on the ticket (`SavedWork.forget/2`).
  defp file_saved_session(run_id, %{ticket: %{repo_key: repo_key, issue_id: issue_id}}) when is_binary(repo_key) and is_binary(issue_id) do
    with {:error, why} <- SavedWork.file_session(repo_key, issue_id, run_id) do
      Logger.warning("Run ended with its session in its saved work only issue_id=#{issue_id} run_id=#{run_id}: #{why}")
      :ok
    end
  end

  defp file_saved_session(_run_id, _no_spec_or_ticket), do: :ok

  defp invalid({:ok, checked}), do: {:ok, checked}
  defp invalid({:error, problems}), do: {:error, {:invalid, problems}}

  defp progress(run_id) do
    case RunStore.get_run_reports(run_id) do
      %{} = progress -> {:ok, progress}
      nil -> start_progress(run_id)
      {:error, reason} -> unavailable(run_id, nil, reason)
    end
  end

  # The run's ticket, or a pull request's run's ledger identity, as its spec names it; a run whose
  # spec is gone (a lost run) as Symphony recorded it.
  defp start_progress(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{ticket: %{repo_key: repo_key, issue_id: issue_id} = ticket} -> {:ok, %{applied_through: 0, repo_key: repo_key, issue_id: issue_id, identifier: Map.get(ticket, :identifier)}}
      _none_or_unreadable -> recorded_progress(run_id)
    end
  end

  defp recorded_progress(run_id) do
    case RunStore.find_run(run_id) do
      %{repo_key: repo_key, issue_id: issue_id} = run ->
        {:ok, %{applied_through: 0, repo_key: repo_key, issue_id: issue_id, identifier: Map.get(run, :issue_identifier)}}

      {:error, reason} ->
        unavailable(run_id, nil, reason)

      _absent ->
        {:error, :unknown_run}
    end
  end

  defp advance(_run_id, %{applied_through: applied}, []), do: {:ok, applied}

  defp advance(run_id, %{applied_through: applied} = progress, [%{seq: seq} | rest]) when seq <= applied, do: advance(run_id, progress, rest)

  defp advance(run_id, %{applied_through: applied} = progress, [%{seq: seq} = report | rest]) when seq == applied + 1 do
    with :ok <- keep(run_id, progress, report),
         advanced = %{progress | applied_through: seq},
         :ok <- put_progress(run_id, progress, advanced) do
      advance(run_id, advanced, rest)
    end
  end

  # A gap: the runner resends from what was applied.
  defp advance(_run_id, %{applied_through: applied}, _gap), do: {:ok, applied}

  defp put_progress(run_id, %{applied_through: applied}, advanced) do
    with {:error, reason} <- RunStore.put_run_reports(run_id, advanced), do: unavailable(run_id, applied, reason)
  end

  defp keep(run_id, progress, %{type: "checks.refused", payload: payload}) do
    claims = Enum.filter(TicketJourney.proof_claims(progress.issue_id), &(&1.id in payload.check_ids))
    # The proofs are judged here again from the ticket's record: only what the checkout holds is on
    # the runner's word, so a runner of before that refused a proof because its test never ran reopens nothing.
    searched = fn claim -> if claim.id in payload.found_again, do: "the search for `#{claim.search}` finds it in the run's checkout again." end
    # A runner of before 2026-12-26 does not say what is missing (`test_faults`).
    unsaid = &"test not found: the run's checkout does not hold #{CodeSpan.of(&1.proved_by.test)}."
    test_fault = fn claim -> if claim.id in payload.missing_tests, do: Map.get(payload.test_faults, claim.id) || unsaid.(claim) end
    failing = CheckProof.unproved(claims, &(&1 not in payload.missing_files), searched, test_fault)
    open = Enum.filter(TicketJourney.unproved(progress.issue_id), &(&1.id in payload.check_ids))

    # What follows a refusal (`:retry` or `:ask`) the runner reads from `GET unproved_checks`.
    case open ++ failing do
      [] -> :ok
      checks -> _answer = ChecksHold.refused(progress.repo_key, progress.issue_id, checks, %{run_id: run_id, head: payload.head})
    end

    :ok
  end

  # Only the `removed` checks that are open are proved: the runner's search is Symphony's own code,
  # and its word covers nothing else.
  defp keep(run_id, progress, %{type: "checks.searched", payload: payload}) do
    open = for %{type: "removed"} = check <- TicketJourney.unproved(progress.issue_id), check.id in payload.check_ids, do: check
    TicketJourney.prove_searched(progress.repo_key, progress.issue_id, open, run_id: run_id, head_sha: payload.head)
  end

  # The agent's token usage is not a ticket event: the run's waiting task hands it to the orchestrator
  # as the Mac's harness updates are (`HostRun.notify_usage/3`).
  defp keep(run_id, _progress, %{type: "agent.usage", payload: %{event: event, usage: usage}}) do
    HostRun.notify_usage(run_id, event, usage)
  end

  # What the agent said and did is no ticket event either: the run's waiting task hands it to the
  # orchestrator as the Mac's harness updates are (`HostRun.notify_activity/2`), for the run's turns,
  # last message and live lines.
  defp keep(run_id, _progress, %{type: "agent.activity", payload: update}), do: HostRun.notify_activity(run_id, update)

  defp keep(run_id, %{applied_through: applied} = progress, %{type: "step.transcript", payload: payload} = report) do
    context = %{repo_key: progress.repo_key, issue_id: progress.issue_id, run_id: run_id, identifier: Map.get(progress, :identifier)}

    with {:ok, artifacts} <- keep_artifact(context, report),
         {:ok, event} <- agent_completion(progress.issue_id, run_id, payload.event_id),
         :ok <- TicketEvents.attach_artifacts(event, artifacts) do
      :ok
    else
      :gone ->
        Logger.warning("Remote run #{run_id} sent a transcript for event #{payload.event_id}, which the ticket does not hold; it is dropped")
        :ok

      {:error, reason} ->
        unavailable(run_id, applied, reason)
    end
  end

  # A run that only saved its ticket's work (`Dispatcher.save_work/3`) ends no run of the ticket: its end is recorded
  # only when it could not report its save (lost, stopped), as the save that failed. One its host declined for want of
  # a place is no failed save.
  defp keep(run_id, progress, %{type: "run.finished"} = report) do
    if run_kind(run_id) == "save_work", do: keep_save_end(run_id, progress, report), else: keep_event(run_id, progress, report)
  end

  defp keep(run_id, progress, report), do: keep_event(run_id, progress, report)

  defp keep_save_end(_run_id, _progress, %{payload: %{outcome: "passed"}}), do: :ok
  # A host that had no place for it started nothing: no save failed, and it is asked again when a place is free
  # (`SymphonyElixir.Infrastructure.HostVmReplace`).
  defp keep_save_end(_run_id, _progress, %{payload: %{ended_because: "host_full"}}), do: :ok

  defp keep_save_end(run_id, progress, %{payload: payload} = report) do
    error = Map.get(payload, :error) || "Its run ended (#{payload[:outcome]}) before it saved the work."
    keep_event(run_id, progress, %{report | type: "work.save_failed", payload: %{run_id: run_id, error: String.slice(error, 0, 2_000)}})
  end

  defp keep_event(run_id, %{applied_through: applied} = progress, %{seq: seq, type: type} = report) do
    context = %{repo_key: progress.repo_key, issue_id: progress.issue_id, run_id: run_id, identifier: Map.get(progress, :identifier)}

    with {:ok, report} <- redact_saved_session(progress, run_id, report),
         {:ok, artifacts} <- keep_artifact(context, report),
         opts = [actor: report.actor, run_id: run_id, idempotency: "remote:#{run_id}:#{seq}", artifacts: artifacts, head_sha: report.head_sha],
         {:ok, _event} <- TicketEvents.record(progress.repo_key, progress.issue_id, type, report.payload, opts),
         :ok <- attach_session(progress.issue_id, report) do
      if type in @setup_types, do: HostRun.notify_setup(run_id, type, report.payload)
      if type == "work.saved", do: keep_saved_work(progress, run_id, report.payload)
      :ok
    else
      {:error, reason} -> unavailable(run_id, applied, reason)
    end
  end

  # A run that only saves the ticket's work is given no secret, so its runner has none to take out of a session.
  defp redact_saved_session(%{repo_key: repo_key}, run_id, %{type: "agent.event", artifact: bytes} = report) when is_binary(bytes) do
    with "save_work" <- run_kind(run_id),
         {:ok, clean} <- SessionTranscripts.redact(repo_key, bytes) do
      {:ok, %{report | artifact: clean}}
    else
      {:error, reason} -> {:error, reason}
      _runner_redacted_it -> {:ok, report}
    end
  end

  defp redact_saved_session(_progress, _run_id, report), do: {:ok, report}

  # A session the runner sent whole goes on the end of its runs, when that is written already.
  defp attach_session(issue_id, %{type: "agent.event", artifact: bytes}) when is_binary(bytes), do: SessionTranscripts.attach_to_ended_runs(issue_id)
  defp attach_session(_issue_id, _report), do: :ok

  # A save that its pieces do not bear out is not kept, and the ticket says why: the work before it stays the
  # one put back.
  defp keep_saved_work(progress, run_id, payload) do
    with {:error, why} <- SavedWork.keep(run_id, payload) do
      opts = [run_id: run_id, idempotency: "saved_work_refused:#{run_id}"]
      {:ok, _event} = TicketEvents.record(progress.repo_key, progress.issue_id, "work.save_failed", %{run_id: run_id, error: why}, opts)
    end

    :ok
  end

  defp agent_completion(issue_id, run_id, event_id) do
    case TicketEvents.query(issue_id, types: ["step.completed"], run_id: run_id, limit: 200) do
      {:error, reason} -> {:error, reason}
      events -> events |> Enum.find(&(&1.id == event_id)) |> found_event()
    end
  end

  defp found_event(nil), do: :gone
  defp found_event(event), do: {:ok, event}

  defp keep_artifact(_context, %{artifact: nil}), do: {:ok, []}
  defp keep_artifact(context, %{artifact: bytes, artifact_meta: meta}), do: LocalSink.ingest_artifact(context, bytes, meta)

  defp unavailable(run_id, applied, reason) do
    Logger.error("Remote run #{run_id} reports could not be stored after #{inspect(applied)}: #{inspect(reason)}")
    {:error, {:unavailable, applied}}
  end

  defp agent_report?(%{"type" => type}), do: type in @agent_types
  defp agent_report?(_report), do: false

  # The kind of the run as Symphony dispatched it, which the run's agent records as.
  defp run_kind(run_id) do
    case RunSpec.stored(run_id) do
      {:ok, spec} -> spec |> Map.get(:kind) |> run_kind_name()
      {:error, :unknown_run} -> nil
    end
  end

  defp run_kind_name(kind) when is_atom(kind) and not is_nil(kind), do: Atom.to_string(kind)
  defp run_kind_name(kind) when is_binary(kind), do: kind
  defp run_kind_name(_kind), do: nil

  # A report is checked into what `keep/3` records, or into its problems.
  defp check(run_id, run_kind, writer, %{"seq" => seq, "type" => type} = report) when is_integer(seq) do
    with {:ok, actor} <- check_actor(run_id, run_kind, type),
         :ok <- check_writer(writer, type, report["payload"]),
         {:ok, payload} <- check_payload(run_id, type, report["payload"], actor),
         {:ok, artifact, meta} <- check_artifact(report),
         :ok <- carries_transcript(type, artifact),
         {:ok, head_sha} <- check_head_sha(report["head_sha"]) do
      checked = %{seq: seq, type: type, actor: actor, payload: payload, head_sha: head_sha}
      {:ok, Map.merge(checked, %{artifact: artifact, artifact_meta: meta})}
    else
      {:error, reasons} -> {:error, %{seq: seq, reasons: reasons}}
    end
  end

  defp check(_run_id, _run_kind, _writer, _report), do: {:error, %{seq: 0, reasons: ["a report needs an integer seq and a type"]}}

  defp check_actor(_run_id, nil, type) when type in @agent_types, do: {:error, ["#{type} is the agent's, and the run has no spec that names its kind"]}
  defp check_actor(run_id, run_kind, type) when type in @agent_types, do: {:ok, {:agent, run_id, run_kind}}
  defp check_actor(_run_id, _run_kind, _type), do: {:ok, :machine}

  # `start_refused` marks a run whose host's agent declined its start for good, which Symphony
  # learns from the agent (`ended/4`); a runner never had its start declined.
  defp check_writer(:runner, "run.finished", %{"start_refused" => _marker}),
    do: {:error, ["start_refused is Symphony's to record, never a runner's"]}

  # Its runner alone knows it interrupted the run as Symphony stayed out of reach (`SymphonyElixir.Runner.Walk`).
  defp check_writer(:runner, "run.finished", %{"outcome" => "stopped", "ended_because" => "symphony_unreachable"}), do: :ok

  # Why Symphony ended a run its runner could not end is Symphony's to say, as `start_refused` is.
  defp check_writer(:runner, "run.finished", %{"ended_because" => _kind}),
    do: {:error, ["ended_because is Symphony's to record, never a runner's"]}

  defp check_writer(:runner, "run.finished", %{"runner_status" => _status}),
    do: {:error, ["runner_status is Symphony's to record, never a runner's"]}

  defp check_writer(_writer, _type, _payload), do: :ok

  defp carries_transcript("step.transcript", nil), do: {:error, ["a step.transcript report carries its transcript as its artifact"]}
  defp carries_transcript(_type, _artifact), do: :ok

  defp check_payload(_run_id, type, _payload, _actor) when type not in @reportable_types, do: {:error, ["type #{inspect(type)} is not one a runner may report"]}

  defp check_payload(_run_id, "checks.refused", %{"check_ids" => [_ | _] = ids} = payload, _actor) do
    head = Map.get(payload, "head")
    # A runner of before 2026-12-10 does not say `missing_tests`, nor one of before 2026-12-26 `test_faults`.
    [missing, missing_tests, found_again] = Enum.map(["missing_files", "missing_tests", "found_again"], &(Map.get(payload, &1) || []))
    test_faults = Map.get(payload, "test_faults") || %{}

    if head?(head) and is_map(test_faults) and Enum.all?([ids, missing, missing_tests, Map.values(test_faults), found_again], &strings?/1),
      do:
        {:ok,
         %{
           check_ids: ids,
           head: head,
           missing_files: missing,
           missing_tests: missing_tests,
           test_faults: test_faults,
           found_again: found_again
         }},
      else: {:error, ["payload needs check_ids as strings, head as 40 hex digits or nothing, and missing_files, missing_tests, the texts of test_faults and found_again as strings or nothing"]}
  end

  defp check_payload(_run_id, "checks.searched", %{"check_ids" => [_ | _] = ids} = payload, _actor) do
    head = Map.get(payload, "head")

    if strings?(ids) and head?(head),
      do: {:ok, %{check_ids: ids, head: head}},
      else: {:error, ["payload needs check_ids as strings and head as 40 hex digits or nothing"]}
  end

  defp check_payload(_run_id, "step.transcript", %{"event_id" => event_id, "step_id" => step_id}, _actor) when is_binary(event_id) and is_binary(step_id),
    do: {:ok, %{event_id: event_id, step_id: step_id}}

  defp check_payload(_run_id, "agent.usage", %{"event" => event, "usage" => %{} = usage}, _actor) when is_map_key(@usage_events, event) do
    known = Map.take(usage, Map.keys(@usage_keys))

    if map_size(known) == map_size(usage) and Enum.all?(known, fn {_key, count} -> is_integer(count) and count >= 0 end),
      do: {:ok, %{event: Map.fetch!(@usage_events, event), usage: Map.new(known, fn {key, count} -> {Map.fetch!(@usage_keys, key), count} end)}},
      else: {:error, ["usage needs non-negative whole token counts under #{Enum.join(Map.keys(@usage_keys), ", ")}"]}
  end

  defp check_payload(_run_id, "agent.activity", %{"event" => event, "at" => at} = payload, _actor)
       when is_map_key(@activity_fields, event) and is_binary(at) do
    fields = Map.drop(payload, ["event", "at"])

    with {:ok, timestamp, _offset} <- DateTime.from_iso8601(at),
         true <- Enum.all?(fields, &activity_field?(event, &1)),
         %{} = update <- activity_update(event, Map.new(fields, fn {key, value} -> {String.to_existing_atom(key), value} end), timestamp) do
      {:ok, update}
    else
      _invalid -> {:error, ["payload is invalid for agent.activity"]}
    end
  end

  defp check_payload(_run_id, type, _payload, _actor) when type in @sink_actions, do: {:error, ["payload is invalid for #{type}"]}

  defp check_payload(run_id, type, %{} = payload, actor) do
    payload = if type in @run_types, do: Map.put(payload, "run_id", run_id), else: payload

    case validate_as(actor, type, payload) do
      {:ok, normalized} -> {:ok, normalized}
      {:error, {:invalid_payload, fields}} -> {:error, ["payload is invalid: " <> Enum.map_join(fields, ", ", &to_string/1)]}
      {:error, {:not_allowed, why}} -> {:error, [why]}
    end
  end

  defp check_payload(_run_id, _type, _payload, _actor), do: {:error, ["payload must be an object"]}

  defp activity_field?(_event, {flag, value}) when flag in ["failed", "symphony"], do: is_boolean(value)

  defp activity_field?(event, {key, value}),
    do: key in Map.fetch!(@activity_fields, event) and is_binary(value) and String.length(value) <= @activity_text_max

  # The update the Mac's harness gives for the same event (`SymphonyElixir.ClaudeCode.AppServer.event_to_update/1`).
  defp activity_update("session_started", %{session_id: id}, at), do: %{event: :session_started, timestamp: at, session_id: id, payload: %{session_id: id}}
  defp activity_update("agent_text", %{text: text}, at), do: tool_update(:agent_text, "agent_message_delta", %{msg: %{content: text}}, at)
  defp activity_update("tool_use", %{tool: _tool} = fields, at), do: tool_update(:tool_use, "item/tool/call", fields, at)
  defp activity_update("tool_result", %{text: _text} = fields, at), do: tool_update(:tool_result, "item/tool/result", fields, at)
  defp activity_update(_event, _fields, _at), do: nil

  defp tool_update(event, method, params, at), do: %{event: event, timestamp: at, payload: %{method: method, params: params}}

  defp validate_as(:machine, type, payload), do: Types.validate(type, payload, :machine, nil)
  defp validate_as({:agent, _run_id, run_kind}, type, payload), do: Types.validate(type, payload, :agent, run_kind)

  defp check_artifact(%{"artifact" => nil} = report), do: no_artifact(report)
  defp check_artifact(%{"artifact" => encoded} = report) when is_binary(encoded), do: decode_artifact(encoded, report)
  defp check_artifact(%{"artifact" => _other}), do: {:error, ["artifact must be base64 text"]}
  defp check_artifact(report), do: no_artifact(report)

  defp no_artifact(%{"artifact_meta" => nil}), do: {:ok, nil, nil}
  defp no_artifact(%{"artifact_meta" => _meta}), do: {:error, ["artifact_meta needs an artifact"]}
  defp no_artifact(_report), do: {:ok, nil, nil}

  defp decode_artifact(encoded, report) do
    with {:ok, bytes} <- decode(encoded),
         {:ok, bytes} <- decompress(bytes, report["artifact_compression"]),
         {:ok, meta} <- check_meta(report["artifact_meta"], report["type"]),
         :ok <- fits(meta, bytes) do
      {:ok, bytes, meta}
    end
  end

  defp decode(encoded) do
    case Base.decode64(encoded) do
      {:ok, bytes} -> {:ok, bytes}
      :error -> {:error, ["artifact is not valid base64"]}
    end
  end

  defp decompress(bytes, nil), do: {:ok, bytes}

  defp decompress(bytes, "zstd") do
    most_bytes = TransferLimits.artifact_max_bytes()
    with {:error, reason} <- ArtifactCompression.decompress(bytes, most_bytes), do: {:error, [reason]}
  end

  defp decompress(_bytes, _other), do: {:error, ["artifact_compression must be zstd"]}

  defp fits(%{kind: kind, extension: extension}, bytes) do
    case Artifacts.check_bytes(kind, bytes, extension) do
      :ok -> :ok
      {:error, reason} -> {:error, ["artifact is refused: #{reason}"]}
    end
  end

  defp check_meta(meta, type) when is_nil(meta) or is_map(meta) do
    meta = meta || %{}
    kind = Map.get(meta, "kind", @default_kind)
    extension = Map.get(meta, "extension", @default_extension)
    label = Map.get(meta, "label", type)

    case Enum.reject([check_kind(kind), check_extension(extension), check_label(label)], &(&1 == :ok)) do
      [] -> {:ok, %{kind: kind, label: label, extension: extension}}
      reasons -> {:error, Enum.map(reasons, &elem(&1, 1))}
    end
  end

  defp check_meta(_meta, _type), do: {:error, ["artifact_meta must be an object"]}

  defp check_kind(kind), do: if(kind in Artifacts.kinds(), do: :ok, else: {:error, "artifact_meta.kind is not an artifact kind"})

  defp check_extension(extension) do
    if is_binary(extension) and Regex.match?(@extension, extension),
      do: :ok,
      else: {:error, "artifact_meta.extension must be a dot and up to 10 letters or digits"}
  end

  defp check_label(label) do
    if is_binary(label) and String.trim(label) != "" and String.length(label) <= @label_max,
      do: :ok,
      else: {:error, "artifact_meta.label must be 1 to #{@label_max} characters"}
  end

  defp check_head_sha(nil), do: {:ok, nil}

  defp check_head_sha(head_sha) when is_binary(head_sha) do
    if Regex.match?(@head_sha, head_sha), do: {:ok, head_sha}, else: {:error, ["head_sha must be 40 hex digits"]}
  end

  defp check_head_sha(_head_sha), do: {:error, ["head_sha must be 40 hex digits"]}

  defp strings?(values), do: is_list(values) and Enum.all?(values, &is_binary/1)
  defp head?(head), do: is_nil(head) or (is_binary(head) and Regex.match?(@head_sha, head))
end
