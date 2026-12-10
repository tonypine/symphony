defmodule SymphonyElixir.RemoteRuns.SetupSteps do
  @moduledoc """
  The setup of a remote run before its agent works: the steps its host's agent goes through to
  start it (download the runner, get Claude Code, get the pull credential, pull the run image,
  install each runtime, create the sandbox, start the runner), then the runner's own (clone the
  repository, install the runtimes and dependencies), each recorded on the ticket as a
  `run.setup_step` event as it begins and as it ends (`done`, `cached` when its result was there
  already, or `failed` with its error).

  The agent reports its steps with each host report (`runs[].setup_steps`,
  `SymphonyElixir.Infrastructure.report_host/2`), at once when one begins or ends, and an image pull's
  bytes at most once a second; the runner reports its own through the Run API
  (`SymphonyElixir.RemoteRuns.Report`). The run's waiting task (`SymphonyElixir.RemoteRuns.HostRun`)
  keeps what it recorded (`t:t/0`), so a report that says nothing new writes nothing, and tells the
  orchestrator the run's setup as the ticket read shows it (`view/1`): its phase (`setting_up` until
  the runner prepared the workspace, then `running`), the step it is on and how far an image pull got.
  A pull's bytes are no ticket event: only steps beginning and ending are history.

  "Start the runner" ends when Symphony hears the runner: its first call on the Run API
  (`runner_heard/1`), or fails when it never does (`runner_unreached/1`). A start the agent declined names the step it failed in (`declined/4`).
  """

  require Logger

  alias SymphonyElixir.RemoteRuns.RunSpec
  alias SymphonyElixir.RunStore
  alias SymphonyElixir.TicketEvents

  @start_runner "Start the runner"
  @runner_unreached "The runner could not reach Symphony"
  @states ~w(running done cached failed)
  @step_max 100
  @error_max 2_000

  @typedoc "One setup step as reported: its name, state, when it started and ended, its error, and a pull's bytes."
  @type step :: %{required(String.t()) => String.t() | non_neg_integer()}

  @typedoc """
  What a run's waiting task knows of the run's setup: the ticket its events go to, the run's host,
  each step by its name and start (`{step, started_at}`) with its state, the step it is on with its
  bytes, and its phase.
  """
  @type t :: %{
          ticket: %{repo_key: String.t(), issue_id: String.t()},
          run_id: String.t(),
          host_id: String.t() | nil,
          steps: %{{String.t(), String.t()} => String.t()},
          current: map() | nil,
          phase: String.t()
        }

  @doc "The setup of run `run_id` of `ticket` on host `host_id`, before anything was reported: setting up."
  @typedoc "The ticket a run's setup events go to; other keys of the ticket are ignored."
  @type ticket :: %{required(:repo_key) => String.t(), required(:issue_id) => String.t(), optional(atom()) => term()}

  @spec new(ticket(), String.t(), String.t() | nil) :: t()
  def new(%{repo_key: _repo_key, issue_id: _issue_id} = ticket, run_id, host_id) when is_binary(run_id),
    do: %{ticket: Map.take(ticket, [:repo_key, :issue_id]), run_id: run_id, host_id: host_id, steps: %{}, current: nil, phase: "setting_up"}

  @doc """
  The setup of run `run_id` of `ticket` on host `host_id` as the ticket's record holds it
  (`run.setup_step`, `run.prepared`), for a run Symphony takes back after its restart
  (`SymphonyElixir.RemoteRuns.HostRun.resume/3`): each step with its last recorded state, the step
  it is on, and `running` once its runner prepared the workspace. A record that cannot be read gives
  the setup of a run nothing was reported of.
  """
  @spec resume(ticket(), String.t(), String.t() | nil) :: t()
  def resume(%{issue_id: issue_id} = ticket, run_id, host_id) when is_binary(run_id) do
    events =
      case TicketEvents.query(issue_id, types: ["run.setup_step", "run.prepared"], run_id: run_id, limit: :all) do
        events when is_list(events) -> Enum.sort_by(events, & &1.seq)
        {:error, _reason} -> []
      end

    setup = Enum.reduce(events, new(ticket, run_id, host_id), &recorded/2)
    if setup.phase == "running", do: %{setup | current: nil}, else: setup
  end

  defp recorded(%{type: "run.prepared"}, setup), do: %{setup | phase: "running"}

  defp recorded(%{type: "run.setup_step", payload: payload}, setup) do
    step = %{"step" => field(payload, :step), "state" => field(payload, :state), "started_at" => field(payload, :started_at)}
    setup = %{setup | steps: Map.put(setup.steps, key(step), step["state"])}
    %{setup | current: if(step["state"] == "running", do: current(step))}
  end

  @doc """
  The setup steps of a host report's run, kept when each is one (a name, a known state, a start
  time); nil when the run says none.
  """
  @spec read([map()] | term()) :: [step()] | nil
  def read(steps) when is_list(steps) do
    for %{} = step <- steps,
        name = field(step, :step),
        state = field(step, :state),
        started_at = field(step, :started_at),
        filled?(name) and state in @states and filled?(started_at) do
      %{"step" => String.slice(name, 0, @step_max), "state" => state, "started_at" => started_at}
      |> put_text("ended_at", field(step, :ended_at))
      |> put_text("error", step |> field(:error) |> bound(@error_max))
      |> put_bytes(field(step, :bytes_done), field(step, :bytes_total))
    end
  end

  def read(_steps), do: nil

  @doc """
  Takes the steps the host reported for the run (`read/1`): each step that began or ended since is
  recorded, and the step the run is on is the last that runs. Answers the setup and whether its
  view changed (`view/1`).
  """
  @spec from_host(t(), [step()]) :: {t(), boolean()}
  def from_host(setup, steps) when is_list(steps) do
    before = view(setup)
    setup = Enum.reduce(steps, setup, &take/2)
    running = steps |> Enum.filter(&running?(setup, &1)) |> List.last()
    setup = if running, do: %{setup | current: current(running)}, else: setup
    {setup, view(setup) != before}
  end

  @doc """
  Takes a setup step the runner reported (`run.setup_step`, recorded by the report itself), or that it
  prepared the workspace (`run.prepared`): the run is no longer setting up.
  """
  @spec from_runner(t(), String.t(), map()) :: {t(), boolean()}
  def from_runner(setup, "run.prepared", _payload), do: {%{setup | phase: "running", current: nil}, setup.phase != "running"}

  def from_runner(setup, "run.setup_step", payload) do
    before = view(setup)
    step = %{"step" => field(payload, :step), "state" => field(payload, :state), "started_at" => field(payload, :started_at)}
    setup = %{setup | steps: Map.put(setup.steps, key(step), step["state"])}
    setup = if step["state"] == "running", do: %{setup | current: current(step)}, else: setup
    {setup, view(setup) != before}
  end

  def from_runner(setup, _type, _payload), do: {setup, false}

  @doc """
  The runner reached Symphony: its "Start the runner" step, while the run's setup has it running, is
  recorded done.
  """
  @spec runner_heard(t()) :: {t(), boolean()}
  def runner_heard(setup) do
    case start_runner(setup) do
      nil ->
        {setup, false}

      started_at ->
        ended = %{"step" => @start_runner, "state" => "done", "started_at" => started_at, "ended_at" => now()}
        {%{take(ended, setup) | current: nil}, true}
    end
  end

  @doc "Whether the run's \"Start the runner\" step runs: its host started the runner, which has not reached Symphony yet."
  @spec awaiting_runner?(t()) :: boolean()
  def awaiting_runner?(setup), do: start_runner(setup) != nil

  @doc "The error of a \"Start the runner\" step whose runner never reached Symphony."
  @spec runner_unreached_error() :: String.t()
  def runner_unreached_error, do: @runner_unreached

  @doc """
  The runner never reached Symphony: its "Start the runner" step, while it runs, is recorded failed
  with `runner_unreached_error/0`. Answers the setup and whether the step failed now.
  """
  @spec runner_unreached(t()) :: {t(), boolean()}
  def runner_unreached(setup) do
    case start_runner(setup) do
      nil ->
        {setup, false}

      started_at ->
        failed = %{"step" => @start_runner, "state" => "failed", "started_at" => started_at, "ended_at" => now(), "error" => @runner_unreached}
        {%{take(failed, setup) | current: nil}, true}
    end
  end

  # When the run's running "Start the runner" step began; nil when none runs.
  defp start_runner(setup) do
    Enum.find_value(setup.steps, fn {{name, started_at}, state} -> if name == @start_runner and state == "running", do: started_at end)
  end

  @doc """
  The run's setup as the ticket read shows it: its phase, and while it sets up, the step it is on
  (`step`, `started_at`, and `bytes_done` of `bytes_total` while an image pull tells them).
  """
  @spec view(t()) :: map()
  def view(%{phase: "setting_up", current: %{} = current}), do: Map.put(current, :phase, "setting_up")
  def view(%{phase: phase}), do: %{phase: phase}

  @doc """
  Records that host `host_id`'s agent declined run `run_id`'s start in setup step `step`, saying
  `why`: the step failed. A decline that names no step, or a run whose spec is gone, records nothing.
  """
  @spec declined(String.t(), String.t(), String.t() | nil, String.t()) :: :ok
  def declined(host_id, run_id, step, why) when is_binary(run_id) and is_binary(why) do
    with true <- filled?(step),
         {:ok, %{ticket: ticket}} <- RunSpec.stored(run_id) do
      step = String.slice(step, 0, @step_max)
      at = now()
      started_at = started_at(ticket, run_id, step) || at
      payload = %{"step" => step, "state" => "failed", "started_at" => started_at, "ended_at" => at, "error" => bound(why, @error_max)}
      _recorded = record(%{ticket: ticket, run_id: run_id, host_id: host_id}, payload)
    end

    :ok
  end

  # When the step began, as its last `running` event of the run says; nil when none was recorded.
  defp started_at(%{issue_id: issue_id}, run_id, step) do
    # A store that can't be read gives no events, so no start.
    events = issue_id |> RunStore.list_ticket_events(types: ["run.setup_step"], run_id: run_id) |> List.wrap()

    List.last(for %{payload: payload} <- events, field(payload, :step) == step and field(payload, :state) == "running", do: field(payload, :started_at))
  end

  # A step whose state the setup does not hold yet is recorded; one it holds is nothing new.
  defp take(step, setup) do
    key = key(step)

    if Map.get(setup.steps, key) == step["state"] or terminal?(Map.get(setup.steps, key)) do
      setup
    else
      _recorded = record(setup, step)
      %{setup | steps: Map.put(setup.steps, key, step["state"])}
    end
  end

  defp running?(setup, step), do: step["state"] == "running" and Map.get(setup.steps, key(step)) == "running"

  defp terminal?(state), do: state in ~w(done cached failed)

  defp key(step), do: {step["step"], step["started_at"]}

  defp current(step) do
    %{step: step["step"], started_at: step["started_at"]}
    |> put_present(:bytes_done, step["bytes_done"])
    |> put_present(:bytes_total, step["bytes_total"])
  end

  defp record(%{ticket: %{repo_key: repo_key, issue_id: issue_id}, run_id: run_id} = setup, step) do
    payload =
      %{run_id: run_id, step: step["step"], state: step["state"], started_at: step["started_at"]}
      |> put_present(:ended_at, step["ended_at"])
      |> put_present(:error, step["error"])
      |> put_present(:host_id, Map.get(setup, :host_id))

    case TicketEvents.record(repo_key, issue_id, "run.setup_step", payload, run_id: run_id) do
      {:ok, _event} ->
        :ok

      {:error, reason} ->
        Logger.warning("Run #{run_id}'s setup step #{step["step"]} (#{step["state"]}) was not recorded: #{inspect(reason)}")
        :error
    end
  end

  defp put_text(map, key, value), do: if(filled?(value), do: Map.put(map, key, value), else: map)

  defp put_bytes(map, done, total) when is_integer(done) and is_integer(total) and done >= 0 and total > 0,
    do: Map.merge(map, %{"bytes_done" => min(done, total), "bytes_total" => total})

  defp put_bytes(map, _done, _total), do: map

  defp put_present(map, _key, nil), do: map
  defp put_present(map, key, value), do: Map.put(map, key, value)

  defp bound(text, max) when is_binary(text), do: String.slice(text, 0, max)
  defp bound(_text, _max), do: nil

  defp filled?(value), do: is_binary(value) and String.trim(value) != ""

  defp field(map, key), do: Map.get(map, Atom.to_string(key), Map.get(map, key))

  defp now, do: DateTime.utc_now() |> DateTime.truncate(:millisecond) |> DateTime.to_iso8601()
end
