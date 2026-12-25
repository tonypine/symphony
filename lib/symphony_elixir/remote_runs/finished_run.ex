defmodule SymphonyElixir.RemoteRuns.FinishedRun do
  @moduledoc """
  What Symphony decides once a remote run ends, from the run's `run.finished`: the decisions that
  end a coding run (`SymphonyElixir.RunEnd.decide_after_remote_run/3`), read from the clone's facts
  the runner reported (`SymphonyElixir.Runner.WorkspaceFacts`).

  `SymphonyElixir.RemoteRuns.Report` starts it off the request process once it applied a
  `run.finished`, with what the run's spec said (its ticket and whether its list ends on the
  `handoff` step), read before the spec is forgotten. Only a passed run is decided: a failed run's
  work is committed and pushed in the sandbox, and a stopped run's committed there, and the ticket's
  next run goes on from it.

  A decision is recorded on the ticket: `run.decided` (`decided`, or `failed` with why), or
  `run.awaiting` while it waits: on GitHub (a pushed head GitHub has not attached to the PR yet,
  TP-1422; CI running on the head), or on Linear. A Linear call the decision makes is retried in its
  task as a run's own call is (`SymphonyElixir.Linear.TransientRetry`); one Linear still refuses
  when that wait runs out defers the decision: a rate limit until it resets, any other failure
  Linear may recover from by a minute. A park whose note Linear refused stands: its wait carries the
  note (`owed_note`), which the deferred decision posts. A `run.awaiting` is recorded when what the run waits on changes, never twice for the same
  wait. A waiting run is decided again, from the same facts, when GitHub reports on its head or its
  ticket's PR (`redecide_reported/2`: a check run completed, a push to the PR), at startup
  (`redecide_awaiting/1`), and once its wait reached its bound (`SymphonyElixir.CiWait.limit_ms/0`,
  an hour from its first `run.awaiting`): a run still undecided then is parked, as a run that
  changed nothing is. The bound is read from the record, so a restart keeps it: startup parks a run
  whose wait passed its bound while Symphony was stopped. A newer run of the ticket ends the wait, and
  so does anything that decides what comes next without it: a move, restart or cancel of the ticket
  by a person or the Conductor, made while the run worked or since, and a phase the ticket entered or
  a run a person started while it waits (`taken_over?/2`).
  While a run waits, its ticket is not dispatched (`SymphonyElixir.Dispatch.HostRunHold`), and a
  decision tells the orchestrator, which dispatches the ticket's next run at once
  (`SymphonyElixir.Orchestrator.request_refresh/2`). So does a wait only the ticket's next run ends
  (`next_run`), as that of a run that pushed its head and opened no pull request: its `run.awaiting`
  says what it `owes`, the next run is told to open it (`pull_request_owed?/1`,
  `SymphonyElixir.RemoteRuns.TicketContext`), and when that one opens none either it is parked.

  A passed run's pending review comments are done with as its `run.finished` arrives, before its end
  is decided, as a run's are when its task ends: the run answered them (a comment whose review read a
  head the run did not move past stays pending), so they hold no wait of its end.

  Every end it reads, decided or not, is told to the orchestrator's task that waits on the run
  (`SymphonyElixir.RemoteRuns.HostRun.notify_end/2`). A run on a host goes on through Symphony's
  restart, and the orchestrator that starts waits on it again (`HostRun.resume/3`). A run no task
  waits on (one that ended before the orchestrator took it back, a pull request's): an end that is
  not decided (failed, stopped, lost) then tells the orchestrator itself, so the ticket's next run
  goes at once.
  """

  require Logger

  alias SymphonyElixir.AgentTools.Linear.CommentRegistry
  alias SymphonyElixir.{CiWait, ErrorSentence, FailureCause, Orchestrator, PrReviewPoller, RunEnd}
  alias SymphonyElixir.Linear.{RateLimit, TransientRetry}
  alias SymphonyElixir.RemoteRuns.{FinishedPullRequestRun, HostRun, QaPass}
  alias SymphonyElixir.{RunStore, TicketEvents, TicketPullRequest, TicketRecord, Tracker}

  @handoff_step "handoff"
  @qa_kinds [:qa, "qa"]

  defguardp ticket?(repo_key, issue_id) when is_binary(repo_key) and is_binary(issue_id)
  @moves ~w(ticket.moved ticket.cancelled)
  @starts ~w(phase.entered run.started_by_person)
  @types ~w(run.dispatched run.finished run.awaiting run.decided person.action) ++ @moves ++ @starts
  # A Linear failure that names no reset is tried again after this long.
  @linear_retry_ms 60_000

  @typedoc """
  The run whose end is decided: its ticket, whether its list ends on `handoff`, its `run.finished`
  payload and, for a run that waits already, when its wait started (`since`), on what (`reason`,
  `head`) and what ends it (`ends_on`).
  """
  @type finished :: %{
          required(:run_id) => String.t(),
          required(:repo_key) => String.t(),
          required(:issue_id) => String.t(),
          required(:handed_off) => boolean(),
          required(:payload) => map(),
          optional(:since) => DateTime.t(),
          optional(:reason) => String.t(),
          optional(:head) => String.t(),
          optional(:ends_on) => String.t() | nil,
          optional(:owed_note) => String.t()
        }

  @doc """
  The run `run_id` of `spec` (as kept, `SymphonyElixir.RemoteRuns.RunSpec.encode/1`) ended with the
  `run.finished` `payload`: its end is decided in a task of `SymphonyElixir.TaskSupervisor`. A run that only saved its
  ticket's work (`save_work`) decides nothing. A pull
  request's run (its `subject`) has its end applied to the pull request, with no ticket move
  (`SymphonyElixir.RemoteRuns.FinishedPullRequestRun`), and a QA run its verdict to its ticket
  (`SymphonyElixir.RemoteRuns.QaPass.apply_end/4`). A spec that names no ticket decides nothing.
  """
  @spec start(String.t(), map() | nil, map(), keyword()) :: :ok
  def start(run_id, spec, payload, opts \\ []) do
    case spec do
      # A run that only saved its ticket's work (`Dispatcher.save_work/3`) decides nothing of the ticket.
      %{kind: "save_work"} ->
        :ok

      %{subject: %{type: "pull_request"}} ->
        :ok = CommentRegistry.forget_run(run_id)
        decide_in_task(run_id, fn -> FinishedPullRequestRun.apply_end(spec, payload) end, opts)

      %{kind: kind, ticket: %{repo_key: repo, issue_id: issue}} when kind in @qa_kinds and ticket?(repo, issue) ->
        :ok = CommentRegistry.forget_run(run_id)
        decide_in_task(run_id, fn -> QaPass.apply_end(run_id, spec, payload, Keyword.take(opts, [:settings, :fetch_issue])) end, opts)

      %{ticket: %{repo_key: repo_key, issue_id: issue_id}} when ticket?(repo_key, issue_id) ->
        handed_off = ends_on_handoff?(spec)
        finished = %{run_id: run_id, repo_key: repo_key, issue_id: issue_id, handed_off: handed_off, payload: payload}

        decide_in_task(run_id, fn -> decide_at_run_end(finished, opts) end, opts)

      _no_ticket ->
        CommentRegistry.forget_run(run_id)
    end
  end

  defp decide_at_run_end(finished, opts) do
    if field(finished.payload, :outcome) == "passed", do: complete_pending_reviewer_comments(finished)
    decide(finished, opts)
  end

  @doc """
  Decides the end of `finished` and records it (see the moduledoc). `opts` go to
  `SymphonyElixir.RunEnd.decide_after_remote_run/3` (its stand-ins in tests), and so do these, which
  are this module's: `wait_bound_ms`, the bound of a wait (`SymphonyElixir.CiWait.limit_ms/0` by
  default), `now`, which answers the time a bound is read at (`DateTime.utc_now/0` by default), and
  `task_supervisor`, which its tasks start under (`SymphonyElixir.TaskSupervisor` by default).
  A deferred decision waits with `linear_retry_opts`' `sleep_fun` and reads a rate limit's reset
  against its `now_ms_fun`, as `SymphonyElixir.Linear.TransientRetry.run/2` does.
  """
  @spec decide(finished(), keyword()) :: :decided | :awaiting | :failed | :skipped
  def decide(%{run_id: run_id} = finished, opts \\ []) do
    answer = decide_end(finished, opts)
    # What the run's tools remembered of it is read by its decision, and by the next one while it waits.
    if answer != :awaiting, do: CommentRegistry.forget_run(run_id)
    answer
  end

  defp decide_end(%{payload: payload} = finished, opts) do
    case field(payload, :outcome) do
      "passed" ->
        # One decision per ticket at a time: the lock's resource is the ticket, its requester this process.
        :global.trans({{__MODULE__, finished.issue_id}, self()}, fn -> decide_passed(finished, opts) end)

      _not_passed ->
        # No task waits on a run Symphony restarted under: the orchestrator is told, so the
        # ticket's next run goes at once.
        unless HostRun.awaited?(finished.run_id), do: Orchestrator.request_refresh(finished.repo_key, due: :now)
        :ok = HostRun.notify_end(finished.run_id, HostRun.convert_run_finished_to_run_end(payload))
        :skipped
    end
  end

  @typedoc "What GitHub reported on: a head (`head`, nil when the delivery names none) and the pull requests it named (`pr_urls`)."
  @type github_report :: %{head: String.t() | nil, pr_urls: [String.t()]}

  @doc """
  Decides again every run waiting on GitHub (`run.awaiting`) that `report` is about, as GitHub
  reported on it: one of its head's checks completed, its head was pushed to a PR, or anything
  happened on its ticket's PR. A run whose head the clone could not give waits on its PR only.
  """
  @spec redecide_reported(github_report(), keyword()) :: :ok
  def redecide_reported(%{head: head, pr_urls: pr_urls} = _report, opts \\ []) do
    Enum.each(awaiting(), fn finished ->
      if reported_on?(finished, head, pr_urls), do: decide(finished, opts)
    end)
  end

  defp reported_on?(finished, head, pr_urls) do
    (is_binary(head) and run_head(finished) == head) or ticket_pr_url(finished) in pr_urls
  end

  defp ticket_pr_url(%{repo_key: repo_key, issue_id: issue_id}) do
    case TicketPullRequest.get(repo_key, issue_id) do
      %{pr_url: pr_url} when is_binary(pr_url) -> pr_url
      _none -> nil
    end
  end

  @doc """
  Decides again every waiting run: what it waited on may have come while Symphony was down, and its
  wait may have passed its bound. A run that still waits is decided again once its bound is due.
  """
  @spec redecide_awaiting(keyword()) :: :ok
  def redecide_awaiting(opts \\ []) do
    Enum.each(awaiting(), fn finished ->
      if decide(finished, opts) == :awaiting, do: start_bound(finished, opts)
    end)
  end

  @doc "Starts `redecide_awaiting/1` in a task of `SymphonyElixir.TaskSupervisor`, so startup does not wait on it."
  @spec start_redecide_awaiting() :: :ok
  def start_redecide_awaiting do
    _started = in_task(fn -> redecide_awaiting() end)
    :ok
  end

  @doc "Starts `redecide_reported/2` for `report` in a task of `SymphonyElixir.TaskSupervisor`, so a webhook does not wait on it."
  @spec start_redecide_reported(github_report()) :: :ok
  def start_redecide_reported(report) do
    _started = in_task(fn -> redecide_reported(report) end)
    :ok
  end

  # SymphonyElixir.TaskSupervisor (`task_supervisor` in `opts`) sets no limit on its children: a
  # start only fails with it down, which leaves the run to the next GitHub report or startup.
  defp in_task(fun, opts \\ []) do
    {:ok, _task} = Task.Supervisor.start_child(Keyword.get(opts, :task_supervisor, SymphonyElixir.TaskSupervisor), fun)
    :ok
  catch
    :exit, reason ->
      Logger.warning("A remote run's decision could not be started reason=#{inspect(reason)}")
      {:not_started, reason}
  end

  # The decision of a run that just ended always tells the run's waiting task its end: a decision
  # that raised, exited or could not start ends the run as one whose end could not be decided, so its
  # ticket is retried rather than held running for good. The task registers as the run's decider
  # (`HostRun.register_decision/1`) while it decides.
  defp decide_in_task(run_id, decide, opts) do
    guarded = fn ->
      :ok = HostRun.register_decision(run_id)
      end_undecided_on_failure(run_id, decide)
    end

    with {:not_started, reason} <- in_task(guarded, opts) do
      :ok = HostRun.notify_end(run_id, {:failed, "The decision on the run's end could not start: #{FailureCause.describe(reason)}"})
    end

    :ok
  end

  defp end_undecided_on_failure(run_id, decide) do
    decide.()
  catch
    kind, reason ->
      error = Exception.format_banner(kind, reason, __STACKTRACE__)
      Logger.warning("The decision on the end of run #{run_id} failed: #{error}")
      :ok = HostRun.notify_end(run_id, {:failed, "The decision on the run's end failed: " <> String.slice(error, 0, 2_000)})
  end

  @doc "The runs that wait, each its ticket's newest, as `decide/2` takes them (`awaiting_of/1`)."
  @spec awaiting() :: [finished()]
  def awaiting do
    case RunStore.list_all_ticket_states() do
      {:error, reason} ->
        Logger.warning("The runs waiting on GitHub could not be read reason=#{inspect(reason)}")
        []

      records ->
        records |> Enum.map(&Map.get(&1, :issue_id)) |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.flat_map(&List.wrap(awaiting_of(&1)))
    end
  end

  @doc """
  The newest run of the ticket `issue_id` while it waits, with when its wait started (`since`) and
  on what (`reason`, `head`): its newest `run.awaiting` is open, no `run.decided` closed it, no newer
  run started and nothing took its ticket over (`taken_over?/2`). nil when the ticket has none, and when its events cannot be read.
  """
  @spec awaiting_of(String.t()) :: finished() | nil
  def awaiting_of(issue_id) when is_binary(issue_id) do
    with events when is_list(events) <- TicketEvents.query(issue_id, types: @types, limit: :all),
         run_id when is_binary(run_id) <- newest_run(events),
         false <- decided?(events, run_id) or taken_over?(events, run_id),
         %{} = waiting <- newest(events, "run.awaiting", run_id),
         %{} = run_finished <- newest(events, "run.finished", run_id) do
      %{
        run_id: run_id,
        repo_key: run_finished.repo_key,
        issue_id: issue_id,
        handed_off: field(waiting.payload, :handed_off) == true,
        payload: run_finished.payload,
        since: waiting_since(events, run_id),
        reason: field(waiting.payload, :reason),
        head: field(waiting.payload, :head),
        ends_on: field(waiting.payload, :ends_on),
        owed_note: field(waiting.payload, :owed_note)
      }
      |> Map.reject(fn {_key, value} -> is_nil(value) end)
    else
      _not_waiting -> nil
    end
  end

  @doc """
  Whether a run of the ticket `issue_id` pushed its work and opened no pull request since the ticket
  entered its phase, so its next run is told to open it. False when its events cannot be read.
  """
  @spec pull_request_owed?(String.t()) :: boolean()
  def pull_request_owed?(issue_id) when is_binary(issue_id), do: owed_since(issue_id, ["phase.entered"], nil) != nil

  # The newest run but `run_id` that owes the ticket's pull request, with none of `ends` after it.
  defp owed_since(issue_id, ends, run_id) do
    case TicketEvents.query(issue_id, types: @types, limit: :all) do
      events when is_list(events) ->
        events
        |> Enum.reverse()
        |> Enum.take_while(&(&1.type not in ends))
        |> Enum.find(&(&1.type == "run.awaiting" and field(&1.payload, :owes) == "pull_request" and field(&1.payload, :run_id) != run_id))

      {:error, reason} ->
        Logger.warning("Whether ticket #{issue_id} owes a pull request could not be read reason=#{inspect(reason)}")
        nil
    end
  end

  defp decide_passed(finished, opts) do
    case still_open(finished) do
      :open ->
        decide_on_record(finished, opts)

      :closed ->
        :ok = HostRun.notify_end(finished.run_id, :skipped)
        :skipped

      {:unknown, reason} ->
        # A ticket whose run events cannot be read is not decided and gets no record: the waiting
        # task ends the run as one that failed, and the ticket's next run goes on from its work.
        Logger.warning("The end of run #{finished.run_id} of ticket #{finished.issue_id} was not decided: its events could not be read reason=#{inspect(reason)}")
        :ok = HostRun.notify_end(finished.run_id, {:failed, "The ticket's run events could not be read"})
        :skipped
    end
  end

  # The run is still the ticket's newest, and nothing and no one decided what comes after it yet.
  defp still_open(%{issue_id: issue_id, run_id: run_id}) do
    case TicketEvents.query(issue_id, types: @types, limit: :all) do
      events when is_list(events) -> open_or_closed(events, run_id)
      {:error, reason} -> {:unknown, reason}
    end
  end

  defp open_or_closed(events, run_id) do
    superseded = newest_run(events) not in [run_id, nil] or taken_over?(events, run_id)
    if superseded or decided?(events, run_id), do: :closed, else: :open
  end

  # A run parked already whose note Linear refused is decided by posting that note: its park stands.
  defp decide_on_record(%{owed_note: note} = finished, opts) do
    case TransientRetry.run(fn -> Tracker.create_comment(finished.issue_id, note) end, linear_retry_opts(opts, "posting the park note of run #{finished.run_id}")) do
      :ok -> record(:ok, finished, opts)
      {:error, reason} -> record({:error, {:idle_park_failed, {:owed_note, note}, reason}}, finished, opts)
    end
  end

  defp decide_on_record(%{issue_id: issue_id} = finished, opts) do
    case TicketRecord.fetch(issue_id) do
      {:ok, issue} ->
        run_end = run_end(finished)
        # A decision in between (a park the person lifted) starts the count again.
        owed_before? = owed_since(issue_id, ["phase.entered", "run.decided"], finished.run_id) != nil

        defaults = [
          repo_key: finished.repo_key,
          run_id: finished.run_id,
          park_waiting: over_bound?(finished, opts),
          pull_request_owed_before: owed_before?
        ]

        issue |> RunEnd.decide_after_remote_run(run_end, Keyword.merge(defaults, opts)) |> record(finished, opts)

      {:error, reason} ->
        record({:error, {:no_ticket_record, reason}}, finished, opts)
    end
  rescue
    error -> record({:error, {:raised, Exception.message(error)}}, finished, opts)
  end

  # The wait started with the run's first `run.awaiting`; a run that never waited has no bound yet.
  defp over_bound?(%{since: %DateTime{} = since}, opts), do: DateTime.diff(now(opts), since, :millisecond) >= bound_ms(opts)
  defp over_bound?(_finished, _opts), do: false

  defp bound_ms(opts), do: Keyword.get(opts, :wait_bound_ms, CiWait.limit_ms())
  defp now(opts), do: Keyword.get(opts, :now, &DateTime.utc_now/0).()

  defp run_end(%{payload: payload, handed_off: handed_off}) do
    workspace = field(payload, :workspace) || %{}

    [:start_head, :head, :pushed_head, :clean, :unpushed_commits, :took_base]
    |> Map.new(&{&1, field(workspace, &1)})
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.put_new(:head, field(payload, :head))
    |> Map.put(:handed_off, handed_off)
  end

  defp record(:ok, finished, _opts), do: recorded(finished, "run.decided", %{result: "decided"}, :decided)

  defp record({:continue, cause}, finished, opts), do: awaiting(finished, {"github", cause}, nil, opts)
  defp record({:next_run, cause}, finished, opts), do: awaiting(finished, {"next_run", cause}, nil, opts)
  defp record({:pull_request_owed, cause}, finished, opts), do: awaiting(finished, {"next_run", cause}, nil, opts, %{owes: "pull_request"})
  defp record({:error, {:ci_pending, %{sha: sha}}}, finished, opts), do: awaiting(finished, {"github", "CI runs on the run's head"}, sha, opts)

  defp record({:error, reason}, finished, opts) do
    case linear_failure(reason) do
      nil ->
        Logger.warning("Symphony could not decide the end of run #{finished.run_id} of ticket #{finished.issue_id}: #{inspect(reason)}")
        recorded(finished, "run.decided", %{result: "failed", error: ErrorSentence.describe_failure("Symphony could not decide what comes after the run.", reason)}, :failed)

      failure ->
        wait_ms = linear_wait_ms(failure, opts)
        Logger.info("Deciding the end of run #{finished.run_id} of ticket #{finished.issue_id} again in #{wait_ms}ms: Linear did not take its decision reason=#{inspect(reason)}")
        answer = awaiting(finished, {"linear", linear_wait_reason(failure)}, nil, opts, %{owed_note: owed_note(reason)})
        in_task(fn -> redecide_after(finished, wait_ms, opts) end, opts)
        answer
    end
  end

  # The Linear failure a decision ended on (`TransientRetry.transient?/1`), however deep the reason
  # holds it as its last element; nil for any other failure.
  defp linear_failure(reason) when is_tuple(reason) and tuple_size(reason) > 1 do
    if TransientRetry.transient?(reason), do: reason, else: linear_failure(elem(reason, tuple_size(reason) - 1))
  end

  defp linear_failure(_reason), do: nil

  # A rate limit is waited out until it resets, any other Linear failure a minute.
  defp linear_wait_ms({:linear_rate_limited, _until_ms} = limited, opts),
    do: TransientRetry.delay_ms(limited, linear_retry_opt(opts, :now_ms_fun, &RateLimit.now_ms/0).(), 1)

  defp linear_wait_ms(_failure, _opts), do: @linear_retry_ms

  defp linear_wait_reason({:linear_rate_limited, _until_ms}), do: "Linear's rate limit holds the decision until it resets"
  defp linear_wait_reason(_failure), do: "Linear did not answer; the decision is made again in a minute"

  defp linear_retry_opt(opts, key, default), do: opts |> Keyword.get(:linear_retry_opts, []) |> Keyword.get(key, default)
  defp linear_retry_opts(opts, label), do: opts |> Keyword.get(:linear_retry_opts, []) |> Keyword.put(:label, label)

  # The note a park owes when Linear refused it (`SymphonyElixir.RunEnd`'s idle park).
  # Cut to the bound `run.awaiting` keeps it at, so a long note never fails the record.
  defp owed_note({:idle_park_failed, {:owed_note, note}, _reason}), do: String.slice(note, 0, 4_000)
  defp owed_note(_reason), do: nil

  defp redecide_after(finished, wait_ms, opts) do
    linear_retry_opt(opts, :sleep_fun, &Process.sleep/1).(wait_ms)
    finished.issue_id |> awaiting_of() |> redecide_if_same_run(finished, opts)
  end

  defp redecide_if_same_run(%{run_id: run_id} = waiting, %{run_id: run_id}, opts), do: decide(waiting, opts)
  defp redecide_if_same_run(_other, _finished, _opts), do: :skipped

  # The wait's bound is due `bound_ms` after its start (`since`; a wait just recorded starts now):
  # the run is decided again then, from the record, which parks a run that still waits
  # (`decide_on_record/2`). One task keeps a run's bound.
  defp start_bound(finished, opts) do
    waiting = Map.put_new_lazy(finished, :since, fn -> now(opts) end)

    in_task(
      fn ->
        case Registry.register(HostRun, {:wait_bound, finished.run_id}, nil) do
          {:ok, _owner} -> await_bound(waiting, opts)
          {:error, {:already_registered, _task}} -> :skipped
        end
      end,
      opts
    )
  end

  defp await_bound(waiting, opts) do
    due = DateTime.add(waiting.since, bound_ms(opts), :millisecond)
    # The difference drops what is under a millisecond: one more keeps the wake past the bound.
    Process.sleep(max(DateTime.diff(due, now(opts), :millisecond), 0) + 1)

    # A wait that ended without a decision (a newer run, a move) leaves what the run's tools remembered.
    answer = waiting.issue_id |> awaiting_of() |> redecide_if_same_run(waiting, opts)
    if answer == :skipped, do: CommentRegistry.forget_run(waiting.run_id)
  end

  defp complete_pending_reviewer_comments(finished) do
    completed = PrReviewPoller.complete_pending_reviewer_comments(finished.issue_id, repo_key: finished.repo_key)

    with {:error, reason} <- completed do
      Logger.warning("Ticket #{finished.issue_id}'s review comments were not completed at the end of run #{finished.run_id}: #{inspect(reason)}")
    end
  end

  # A wait is recorded when what it waits on changes, its reason or its head; the first starts its bound.
  # `ends_on` says what ends it: GitHub's next report (`github`), Linear's reset (`linear`), or the
  # ticket's next run (`next_run`), which the dispatch gate lets start (`Dispatch.HostRunHold`).
  # `owed` is what is still to do: a park's note (`owed_note`), the pull request (`owes`).
  defp awaiting(finished, {ends_on, reason}, head, opts, owed \\ %{}) do
    payload =
      %{handed_off: finished.handed_off, head: head || run_head(finished), reason: reason, ends_on: ends_on}
      |> Map.merge(owed)
      |> Map.reject(fn {_key, value} -> is_nil(value) end)

    if Enum.all?([:reason, :head, :owed_note], &(Map.get(finished, &1) == Map.get(payload, &1))) do
      :ok = HostRun.notify_end(finished.run_id, host_run_end(:awaiting, payload))
      :awaiting
    else
      answer = recorded(finished, "run.awaiting", payload, :awaiting)
      if not Map.has_key?(finished, :since), do: start_bound(finished, opts)
      answer
    end
  end

  defp recorded(finished, type, payload, answer) do
    with {:error, reason} <- TicketEvents.record(finished.repo_key, finished.issue_id, type, Map.put(payload, :run_id, finished.run_id), run_id: finished.run_id) do
      Logger.warning("The decision on run #{finished.run_id} was not recorded (#{type}) reason=#{inspect(reason)}")
    end

    # A decision lifts the ticket's dispatch gate (`HostRunHold`), and a wait on its next run closes
    # none: that run starts now.
    if type == "run.decided" or Map.get(payload, :ends_on) == "next_run", do: Orchestrator.request_refresh(finished.repo_key, due: :now)
    :ok = HostRun.notify_end(finished.run_id, host_run_end(answer, payload))
    answer
  end

  defp host_run_end(:decided, _payload), do: :decided
  defp host_run_end(:failed, payload), do: {:failed, payload.error}
  defp host_run_end(:awaiting, payload), do: {:awaiting, Map.get(payload, :head), payload.reason}

  defp newest_run(events) do
    case events |> Enum.filter(&(&1.type in ["run.dispatched", "run.finished"])) |> List.last() do
      nil -> nil
      event -> field(event.payload, :run_id)
    end
  end

  defp decided?(events, run_id), do: newest(events, "run.decided", run_id) != nil

  # What comes after a waiting run was decided without it. Since it waits: the ticket entered a phase
  # (whoever moved it, a rule included), or a person moved, restarted or cancelled it or started its
  # next run. While it still worked: a person or the Conductor moved the ticket out of the phase the
  # run was sent for (a move into that phase is the one that sent it, recorded late). The run then
  # holds the ticket no longer, and no bound parks it. An Unblock that moves nothing decides nothing.
  # A run whose end is not decided yet is never taken over: a move it ended under is what its decision
  # reads. A decision that moved the ticket and waits on Linear for the rest records that wait after
  # the move, so it stands.
  defp taken_over?(events, run_id) do
    case newest(events, "run.awaiting", run_id) do
      nil ->
        false

      waiting ->
        sent = newest(events, "run.dispatched", run_id) || newest(events, "run.finished", run_id)
        Enum.any?(events, &(takes_over_wait?(&1, waiting) or moved_under?(&1, sent)))
    end
  end

  defp takes_over_wait?(event, waiting), do: event.seq > waiting.seq and (event.type in @starts or moved_by_hand?(event))
  defp moved_under?(event, sent), do: event.seq > sent.seq and moved_by_hand?(event) and field(event.payload, :to) != sent.phase

  defp moved_by_hand?(%{type: "person.action", payload: payload}), do: field(payload, :action) in ~w(move restart)
  # An answer that moved the ticket (a Decide's "Send to Rework") writes its phase only.
  defp moved_by_hand?(%{type: "phase.entered", payload: payload}), do: field(payload, :signal) == "decision returned"
  defp moved_by_hand?(%{type: type}), do: type in @moves

  defp newest(events, type, run_id), do: events |> Enum.filter(&(&1.type == type and field(&1.payload, :run_id) == run_id)) |> List.last()

  # Asked only of a run with a `run.awaiting` among `events`.
  defp waiting_since(events, run_id), do: Enum.find(events, &(&1.type == "run.awaiting" and field(&1.payload, :run_id) == run_id)).at

  defp run_head(%{payload: payload}), do: field(field(payload, :workspace) || %{}, :head) || field(payload, :head)

  defp ends_on_handoff?(%{steps: [_ | _] = steps}), do: field(List.last(steps), :id) == @handoff_step
  defp ends_on_handoff?(_spec), do: false

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
