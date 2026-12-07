defmodule SymphonyElixir.RemoteRuns.FinishedRun do
  @moduledoc """
  What Symphony decides once a remote run ends, from the run's `run.finished`: the decisions an
  in-app run makes after its last turn and its handoff step (`SymphonyElixir.RunEnd.decide_after_remote_run/3`),
  read from the clone's facts the runner reported (`SymphonyElixir.Runner.WorkspaceFacts`).

  `SymphonyElixir.RemoteRuns.Report` starts it off the request process once it applied a
  `run.finished`, with what the run's spec said (its ticket and whether its list ends on the
  `handoff` step), read before the spec is forgotten. Only a passed run is decided: a failed run's
  work is committed and pushed in the sandbox, and a stopped run's committed there, and the ticket's
  next run goes on from it.

  A decision is recorded on the ticket: `run.decided` (`decided`, or `failed` with why), or
  `run.awaiting` while it waits on GitHub: a pushed head GitHub has not attached to the PR yet
  (TP-1422), CI running on the head. A waiting run is decided again, from the same facts, when GitHub
  reports on its head or its ticket's PR (`redecide_reported/2`: a check run completed, a push to the PR) and at startup
  (`redecide_awaiting/1`). A newer run of the ticket ends the wait.

  Every end it reads, decided or not, is told to the orchestrator's task that waits on the run
  (`SymphonyElixir.RemoteRuns.HostRun.notify_end/2`).
  """

  require Logger

  alias SymphonyElixir.RemoteRuns.HostRun
  alias SymphonyElixir.{RunEnd, RunStore, TicketEvents, TicketPullRequest, TicketRecord}

  @handoff_step "handoff"
  @types ~w(run.dispatched run.finished run.awaiting run.decided)

  @typedoc "The run whose end is decided: its ticket, whether its list ends on `handoff`, and its `run.finished` payload."
  @type finished :: %{
          required(:run_id) => String.t(),
          required(:repo_key) => String.t(),
          required(:issue_id) => String.t(),
          required(:handed_off) => boolean(),
          required(:payload) => map()
        }

  @doc """
  The run `run_id` of `spec` (as kept, `SymphonyElixir.RemoteRuns.RunSpec.encode/1`) ended with the
  `run.finished` `payload`: its end is decided in a task of `SymphonyElixir.TaskSupervisor`. A spec
  that names no ticket decides nothing.
  """
  @spec start(String.t(), map() | nil, map(), keyword()) :: :ok
  def start(run_id, spec, payload, opts \\ []) do
    case spec do
      %{ticket: %{repo_key: repo_key, issue_id: issue_id}} when is_binary(repo_key) and is_binary(issue_id) ->
        handed_off = ends_on_handoff?(spec)
        finished = %{run_id: run_id, repo_key: repo_key, issue_id: issue_id, handed_off: handed_off, payload: payload}
        in_task(fn -> decide(finished, opts) end)

      _no_ticket ->
        :ok
    end
  end

  @doc """
  Decides the end of `finished` and records it (see the moduledoc). `opts` go to
  `SymphonyElixir.RunEnd.decide_after_remote_run/3` (its stand-ins in tests).
  """
  @spec decide(finished(), keyword()) :: :decided | :awaiting | :failed | :skipped
  def decide(%{payload: payload} = finished, opts \\ []) do
    case field(payload, :outcome) do
      "passed" ->
        # One decision per ticket at a time: the lock's resource is the ticket, its requester this process.
        :global.trans({{__MODULE__, finished.issue_id}, self()}, fn -> decide_passed(finished, opts) end)

      outcome ->
        :ok = HostRun.notify_end(finished.run_id, {:ended, outcome, field(payload, :error)})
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
    Enum.each(awaiting(opts), fn finished ->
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

  @doc "Decides again every run waiting on GitHub: what it waited on may have come while Symphony was down."
  @spec redecide_awaiting(keyword()) :: :ok
  def redecide_awaiting(opts \\ []), do: Enum.each(awaiting(opts), &decide(&1, opts))

  @doc "Starts `redecide_awaiting/1` in a task of `SymphonyElixir.TaskSupervisor`, so startup does not wait on it."
  @spec start_redecide_awaiting() :: :ok
  def start_redecide_awaiting, do: in_task(fn -> redecide_awaiting() end)

  @doc "Starts `redecide_reported/2` for `report` in a task of `SymphonyElixir.TaskSupervisor`, so a webhook does not wait on it."
  @spec start_redecide_reported(github_report()) :: :ok
  def start_redecide_reported(report), do: in_task(fn -> redecide_reported(report) end)

  # SymphonyElixir.TaskSupervisor sets no limit on its children: a start only fails with it down.
  defp in_task(fun) do
    {:ok, _task} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fun)
    :ok
  end

  @doc "The runs waiting on GitHub, each its ticket's newest, as `decide/2` takes them."
  @spec awaiting(keyword()) :: [finished()]
  def awaiting(_opts \\ []) do
    case RunStore.list_all_ticket_states() do
      {:error, reason} ->
        Logger.warning("The runs waiting on GitHub could not be read reason=#{inspect(reason)}")
        []

      records ->
        records |> Enum.map(&Map.get(&1, :issue_id)) |> Enum.filter(&is_binary/1) |> Enum.uniq() |> Enum.flat_map(&awaiting_run/1)
    end
  end

  defp decide_passed(finished, opts) do
    case still_open(finished) do
      :open ->
        decide_on_record(finished, opts)

      :closed ->
        :ok = HostRun.notify_end(finished.run_id, :skipped)
        :skipped
    end
  end

  # The run is still the ticket's newest and nothing decided it yet.
  defp still_open(%{issue_id: issue_id, run_id: run_id}) do
    case TicketEvents.query(issue_id, types: @types, limit: :all) do
      events when is_list(events) -> open_or_closed(events, run_id)
      {:error, _reason} -> :open
    end
  end

  defp open_or_closed(events, run_id) do
    if newest_run(events) in [run_id, nil] and not decided?(events, run_id), do: :open, else: :closed
  end

  defp decide_on_record(%{issue_id: issue_id} = finished, opts) do
    case TicketRecord.fetch(issue_id) do
      {:ok, issue} ->
        run_end = run_end(finished)
        opts = Keyword.merge([repo_key: finished.repo_key, run_id: finished.run_id], opts)
        issue |> RunEnd.decide_after_remote_run(run_end, opts) |> record(finished)

      {:error, reason} ->
        record({:error, {:no_ticket_record, reason}}, finished)
    end
  rescue
    error -> record({:error, {:raised, Exception.message(error)}}, finished)
  end

  defp run_end(%{payload: payload, handed_off: handed_off}) do
    workspace = field(payload, :workspace) || %{}

    [:start_head, :head, :pushed_head, :clean, :unpushed_commits, :took_base]
    |> Map.new(&{&1, field(workspace, &1)})
    |> Map.reject(fn {_key, value} -> is_nil(value) end)
    |> Map.put_new(:head, field(payload, :head))
    |> Map.put(:handed_off, handed_off)
  end

  defp record(:ok, finished), do: recorded(finished, "run.decided", %{result: "decided"}, :decided)
  defp record({:continue, cause}, finished), do: awaiting(finished, cause)
  defp record({:error, {:ci_pending, wait}}, finished), do: awaiting(finished, "CI runs on the run's head", Map.get(wait, :sha) || Map.get(wait, :commit_sha))

  defp record({:error, reason}, finished) do
    Logger.warning("Symphony could not decide the end of run #{finished.run_id} of ticket #{finished.issue_id}: #{inspect(reason)}")
    recorded(finished, "run.decided", %{result: "failed", error: String.slice(inspect(reason), 0, 2_000)}, :failed)
  end

  defp awaiting(finished, reason, head \\ nil) do
    payload = %{handed_off: finished.handed_off, head: head || run_head(finished), reason: reason} |> Map.reject(fn {_key, value} -> is_nil(value) end)
    recorded(finished, "run.awaiting", payload, :awaiting)
  end

  defp recorded(finished, type, payload, answer) do
    with {:error, reason} <- TicketEvents.record(finished.repo_key, finished.issue_id, type, Map.put(payload, :run_id, finished.run_id), run_id: finished.run_id) do
      Logger.warning("The decision on run #{finished.run_id} was not recorded (#{type}) reason=#{inspect(reason)}")
    end

    :ok = HostRun.notify_end(finished.run_id, host_run_end(answer, payload))
    answer
  end

  defp host_run_end(:decided, _payload), do: :decided
  defp host_run_end(:failed, payload), do: {:failed, payload.error}
  defp host_run_end(:awaiting, payload), do: {:awaiting, Map.get(payload, :head), payload.reason}

  defp awaiting_run(issue_id) do
    with events when is_list(events) <- TicketEvents.query(issue_id, types: @types, limit: :all),
         run_id when is_binary(run_id) <- newest_run(events),
         false <- decided?(events, run_id),
         %{} = waiting <- newest(events, "run.awaiting", run_id),
         %{} = run_finished <- newest(events, "run.finished", run_id) do
      handed_off = field(waiting.payload, :handed_off) == true

      [
        %{
          run_id: run_id,
          repo_key: run_finished.repo_key,
          issue_id: issue_id,
          handed_off: handed_off,
          payload: run_finished.payload
        }
      ]
    else
      _not_waiting -> []
    end
  end

  defp newest_run(events) do
    case events |> Enum.filter(&(&1.type in ["run.dispatched", "run.finished"])) |> List.last() do
      nil -> nil
      event -> field(event.payload, :run_id)
    end
  end

  defp decided?(events, run_id), do: newest(events, "run.decided", run_id) != nil

  defp newest(events, type, run_id), do: events |> Enum.filter(&(&1.type == type and field(&1.payload, :run_id) == run_id)) |> List.last()

  defp run_head(%{payload: payload}), do: field(field(payload, :workspace) || %{}, :head) || field(payload, :head)

  defp ends_on_handoff?(%{steps: [_ | _] = steps}), do: field(List.last(steps), :id) == @handoff_step
  defp ends_on_handoff?(_spec), do: false

  defp field(map, key) when is_map(map), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))
end
