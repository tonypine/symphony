defmodule SymphonyElixir.RemoteRuns.HostRun do
  @moduledoc """
  A run of a kind that goes to a host (`SymphonyElixir.RunKind.host_kinds/0`) as the orchestrator's agent task holds it: the
  task sends the run to a host's sandbox (`SymphonyElixir.RemoteRuns.Dispatcher.dispatch/3`), under
  the run id the orchestrator recorded, and waits for the run's end, so the run keeps its place among
  the running while it works on its host. A Stop of the ticket ends the task and stops the run on its
  host (`Dispatcher.stop_ticket/1`).

  The spec carries the run's first-turn prompt (`SymphonyElixir.FirstTurnPrompt`), the one a run on
  this Mac would open with, and the ticket's plan as the Conductor last wrote it
  (`SymphonyElixir.TicketPlan.current/1`).

  A QA pass (`SymphonyElixir.RemoteRuns.QaPass`) brings its own prompt (`host_prompt`), its pass
  context (`qa`), its steps (`qa_steps`) and the branch the clone keeps its head on (`branch`).

  A pull request's run (`prompt_mode: :pr`, `SymphonyElixir.PrRun`) goes the same way with the pull
  request as its subject (`SymphonyElixir.RemoteRuns.RunSpec`): it works on the pull request's head
  branch in a sandbox of its own, and carries no plan and no ticket message, since it has no ticket.

  The wait is on what Symphony decides once the run ends (`SymphonyElixir.RemoteRuns.FinishedRun`),
  which tells the waiting task (`notify_end/2`), so nothing is polled:

    * the run's end decided, or decided before → `:ok`;
    * a run whose end waits (on GitHub, or a Linear that refused the decision) → `:ok` as well: the
      run ended, and its ticket is not dispatched again while it waits
      (`SymphonyElixir.Dispatch.HostRunHold`); the decision, once made, dispatches its next run;
    * a run that failed, stopped, or whose end could not be decided → `{:error, reason}`;
    * a run held: one the dispatch holds (`{:held, reason}`), or one lost because its host's agent
      declined its start because it was full (`:host_full`) or for good (`{:start_refused, error}`, `convert_run_finished_to_run_end/1`)
      while the host still refuses runs (`SymphonyElixir.Infrastructure.get_host_run_start_refusal/1`) →
      `{:error, {:host_held, reason}}`, which the orchestrator holds rather than retries: the
      ticket's next pass reads the dispatch gate (`SymphonyElixir.Dispatch.HostHold`) at once. A run
      lost any other way, a transient decline or a runner gone mid-run, ends with its own error,
      whatever its host refuses;
    * a QA run a provider's usage limit ended (`SymphonyElixir.RemoteRuns.QaPass`) → `{:error,
      {:usage_limited, info}}`, which the orchestrator holds until the limit resets, as it holds
      the same pass on the Mac;
    * an epic review's pass, which the waiting task decides itself (`SymphonyElixir.EpicReview`)
      → `{:ok, pass_end}`, what the run reported of its pass.

  Once dispatched, the orchestrator is told the run's host (`{:host_run, issue_id, %{host_id: ...}}`),
  and the snapshot shows the question the run waits on (`waiting_step/3`). Nothing of the run runs on
  this Mac: an update or a restart does not wait on it (the snapshot's entry carries `host_run`), and
  the run goes on through the restart, its reports applied once Symphony is back. The task ends with
  Symphony, and Symphony's start is a trigger: the orchestrator takes back every ticket's run whose
  spec is kept (`kept/0`) and a task waits on it again (`resume/3`), the same wait as before the
  restart, so the run is among the running with its host, its setup as the ticket's record holds it
  (`SymphonyElixir.RemoteRuns.SetupSteps.resume/3`) and whatever its agent reports from then on, and
  its end comes through this wait as any run's. A run that is gone is ended lost from its host's
  report (`SymphonyElixir.RemoteRuns.RunnerLoss`), which this wait hears too. Only a run nothing
  takes back (a pull request's, an epic review's pass, whose review starts again) has no task
  waiting, and whoever decides its end finds none (`awaited?/1`).

  A decision that never tells its end (its task killed, or not started) would leave the task
  waiting for good: every `end_check_ms` (five minutes by default) the task looks for its run, and a
  run whose spec is gone (its `run.finished` was applied) with no decision of it under way
  (`register_decision/1`) at two checks in a row ends as one whose end could not be decided.

  A runner its host started that never reaches Symphony would leave the run setting up for good:
  once the run's "Start the runner" step begins, the task waits `runner_connect_timeout_ms` (three
  minutes by default) for the runner's first Run API call (`notify_runner_heard/1`). Past it, the step
  fails ("The runner could not reach Symphony") and the run ends lost as a declined start does, its
  runner stopped on its host (`SymphonyElixir.RemoteRuns.RunnerLoss.runner_unreached/3`).
  """

  alias SymphonyElixir.ClaudeCode.AppServer
  alias SymphonyElixir.{Config, FirstTurnPrompt, Infrastructure, Messages, PrWatch, Questions, RunStore}
  alias SymphonyElixir.Config.Schema.Execution
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PhaseSteps.FailedCheck
  alias SymphonyElixir.RemoteRuns.{Dispatcher, RunnerLoss, SetupSteps}
  alias SymphonyElixir.{TicketEvents, TicketPlan, TicketPullRequest}

  @registry __MODULE__
  # How often a waiting task looks for a run whose end nobody decides (see the moduledoc).
  @end_check_ms 300_000
  # How long a run's "Start the runner" step waits for the runner's first Run API call before the run
  # fails in that step (see the moduledoc).
  @runner_connect_timeout_ms 180_000

  @typedoc "What Symphony made of a remote run's end, as `notify_end/2` tells the waiting task."
  @type run_end ::
          :decided
          | :skipped
          | {:awaiting, head :: String.t() | nil, reason :: String.t()}
          | {:failed, error :: String.t() | nil}
          | {:ended, outcome :: String.t() | nil, error :: String.t() | nil}
          | {:start_refused, error :: String.t() | nil}
          | :host_full
          | {:host_restarted, error :: String.t() | nil}
          | {:out_of_memory, error :: String.t() | nil}
          | {:symphony_unreachable, error :: String.t() | nil}
          | {:held, {:usage_limited, map()}}
          | {:pass, map()}

  @doc "The registry the waiting tasks register in, one per run id: a child of the application."
  @spec child_spec(term()) :: Supervisor.child_spec()
  def child_spec(_arg), do: Registry.child_spec(keys: :unique, name: @registry)

  @doc """
  Sends `issue`'s run to a host and waits for its end (see the moduledoc). `opts` are the agent
  run's: `run_id`, `repo_key`, `settings` and `run_profile` are required, and so is `subject` for a
  pull request's run (`pull_request_run?/1`); `host_prompt`, `qa`, `qa_steps` and `branch` are a QA
  pass's (see the moduledoc); every other option goes to the prompt
  (`SymphonyElixir.FirstTurnPrompt.build/2`). The run goes through
  `dispatcher/0`. `recipient` is the orchestrator, told of the run's
  host; the wait ends with it. `end_check_ms` is how often the wait looks for a run whose end
  nobody decides (#{@end_check_ms} ms by default); `runner_connect_timeout_ms` how long a started
  runner has to reach Symphony (#{@runner_connect_timeout_ms} ms by default).
  """
  @spec run(Issue.t(), pid() | nil, keyword()) :: :ok | {:ok, map()} | {:error, term()}
  def run(%Issue{} = issue, recipient, opts) do
    run_id = Keyword.fetch!(opts, :run_id)
    run_profile = Keyword.fetch!(opts, :run_profile)
    ticket = %{repo_key: Keyword.fetch!(opts, :repo_key), issue_id: issue.id, identifier: issue.identifier}

    # Registered before the dispatch, so an end that comes at once is never missed.
    {:ok, _owner} = Registry.register(@registry, run_id, nil)

    # The run's messages are read now and recorded as read only once a host has the run: a dispatch
    # that fails leaves them for the next run.
    messages = messages(issue, run_id, opts)
    prompt = Keyword.get_lazy(opts, :host_prompt, fn -> prompt(issue, Keyword.put(opts, :messages, messages)) end)

    dispatch_opts =
      [run_id: run_id, prompt: prompt, phase: issue.state, agent: agent(run_profile, Keyword.get_lazy(opts, :settings, &Config.settings!/0)), credentials: [Infrastructure.claude_credential_name()]] ++
        subject_opts(issue, opts) ++ qa_opts(opts) ++ failure_opts(issue, opts)

    case dispatcher().dispatch(ticket, run_profile.kind, dispatch_opts) do
      {:ok, ^run_id} ->
        Messages.record_read(ticket.repo_key, issue.id, messages, run_id)
        host_id = dispatched_host_id(run_id)
        tell_host(recipient, issue.id, run_id, host_id)
        await_end(run_id, host_id, recipient, issue.id, SetupSteps.new(ticket, run_id, host_id), timing(opts))

      {:held, reason} ->
        {:error, {:host_held, reason}}

      {:error, reason} ->
        {:error, {:host_dispatch_failed, reason}}
    end
  end

  defp timing(opts) do
    %{
      check_ms: Keyword.get(opts, :end_check_ms, @end_check_ms),
      runner_connect_timeout_ms: Keyword.get(opts, :runner_connect_timeout_ms, @runner_connect_timeout_ms)
    }
  end

  @typedoc """
  A ticket's run on a host that Symphony keeps the spec of (`kept/0`): its ticket, its kind, the
  agent it started with, its host with the name a person reads, and its setup as the ticket's record holds it.
  """
  @type kept :: %{
          run_id: String.t(),
          ticket: %{repo_key: String.t(), issue_id: String.t(), identifier: String.t() | nil},
          kind: String.t() | nil,
          agent: map(),
          host_id: String.t() | nil,
          host_name: String.t() | nil,
          setup: SetupSteps.t()
        }

  @doc """
  The tickets' runs on hosts whose specs Symphony keeps (`SymphonyElixir.RunStore.list_run_specs/0`):
  the runs that have not finished, which a Symphony that starts takes back (`resume/3`). A pull
  request's run, an epic review's pass and a run that only saves a ticket's work are not among them (see the moduledoc). Specs that cannot
  be read give none.
  """
  @spec kept() :: [kept()]
  def kept do
    for %{run_id: run_id, ticket: %{repo_key: repo_key, issue_id: issue_id} = ticket} = spec <- List.wrap(RunStore.list_run_specs()),
        is_binary(run_id) and is_binary(repo_key) and is_binary(issue_id),
        not match?(%{subject: %{type: "pull_request"}}, spec),
        not match?(%{qa: %{epic_review: true}}, spec),
        not match?(%{kind: "save_work"}, spec) do
      host_id = Map.get(spec, :host_id)
      ticket = %{repo_key: repo_key, issue_id: issue_id, identifier: Map.get(ticket, :identifier)}

      %{
        run_id: run_id,
        ticket: ticket,
        kind: Map.get(spec, :kind),
        agent: Map.get(spec, :agent) || %{},
        host_id: host_id,
        host_name: host_name(host_id),
        setup: SetupSteps.resume(ticket, run_id, host_id)
      }
    end
  end

  @doc """
  Waits again on the kept run `kept` (`kept/0`) after Symphony's restart, as `run/3` waited on it
  before: the same wait, with the run's setup where the ticket's record left it. `recipient` is the
  orchestrator, which holds the run among the running already. A run whose spec is gone by the time
  the task waits ended while Symphony started, its end decided with no task waiting: `:ok`. `opts`
  are `run/3`'s `end_check_ms` and `runner_connect_timeout_ms`.
  """
  @spec resume(kept(), pid() | nil, keyword()) :: :ok | {:ok, map()} | {:error, term()}
  def resume(%{run_id: run_id, ticket: %{issue_id: issue_id}, host_id: host_id, setup: setup}, recipient, opts \\ []) do
    :ok = register_waiter(run_id)

    case RunStore.get_run_spec(run_id) do
      nil -> :ok
      _kept_or_unread -> await_end(run_id, host_id, recipient, issue_id, setup, timing(opts))
    end
  end

  # The wait a restarted orchestrator's task takes over may still be registered: the task of the
  # orchestrator before it ends as that orchestrator goes down, and the registry forgets it then.
  defp register_waiter(run_id) do
    case Registry.register(@registry, run_id, nil) do
      {:ok, _owner} ->
        :ok

      {:error, {:already_registered, waiter}} ->
        monitor = Process.monitor(waiter)

        receive do
          {:DOWN, ^monitor, :process, _pid, _reason} -> register_waiter(run_id)
        end
    end
  end

  @doc """
  Tells the task waiting on run `run_id`, if one does, the setup steps its host reported for it
  (`SymphonyElixir.RemoteRuns.SetupSteps.read/1`), which the task records.
  """
  @spec notify_setup_steps(String.t(), [SetupSteps.step()]) :: :ok
  def notify_setup_steps(run_id, steps) when is_binary(run_id) and is_list(steps), do: tell_waiter(run_id, {:setup_steps, steps})

  @doc """
  Tells the task waiting on run `run_id`, if one does, a report of the run's setup its runner made
  (`run.setup_step`, `run.prepared`), recorded already.
  """
  @spec notify_setup(String.t(), String.t(), map()) :: :ok
  def notify_setup(run_id, type, payload) when is_binary(run_id) and is_binary(type) and is_map(payload),
    do: tell_waiter(run_id, {:runner_setup, type, payload})

  @doc """
  Tells the task waiting on run `run_id`, if one does, that its runner reached Symphony (a call on
  the Run API): its "Start the runner" step ended.
  """
  @spec notify_runner_heard(String.t()) :: :ok
  def notify_runner_heard(run_id) when is_binary(run_id), do: tell_waiter(run_id, :runner_heard)

  defp tell_waiter(run_id, message) do
    for {waiter, _value} <- Registry.lookup(@registry, run_id), do: send(waiter, {__MODULE__, :setup, run_id, message})
    :ok
  end

  @doc """
  Tells the task waiting on run `run_id`, if one does, what Symphony made of the run's end
  (`t:run_end/0`).
  """
  @spec notify_end(String.t(), run_end()) :: :ok
  def notify_end(run_id, run_end) when is_binary(run_id) do
    for {waiter, _value} <- Registry.lookup(@registry, run_id), do: send(waiter, {__MODULE__, run_id, run_end})
    :ok
  end

  @doc """
  Tells the task waiting on run `run_id`, if one does, the token usage its agent reported (`event`,
  `token_count` or `turn_completed`, and the counts), which the task hands to the orchestrator as
  the update the Mac's harness would have sent, so the run's tokens are recorded the same way.
  """
  @spec notify_usage(String.t(), :token_count | :turn_completed, map()) :: :ok
  def notify_usage(run_id, event, usage) when is_binary(run_id) and is_map(usage) do
    update = usage_update(event, usage)
    for {waiter, _value} <- Registry.lookup(@registry, run_id), do: send(waiter, {__MODULE__, :harness_update, run_id, update})
    :ok
  end

  @doc """
  Tells the task waiting on run `run_id`, if one does, what its agent said or did (`update`, as the
  Mac's harness gives it: a session started, a message, a tool's call or result), which the task
  hands to the orchestrator as it does the run's usage, so the run's turns, last message and live
  lines read as a run's on the Mac.
  """
  @spec notify_activity(String.t(), map()) :: :ok
  def notify_activity(run_id, %{event: _event} = update) when is_binary(run_id) do
    for {waiter, _value} <- Registry.lookup(@registry, run_id), do: send(waiter, {__MODULE__, :harness_update, run_id, update})
    :ok
  end

  defp usage_update(:token_count, usage), do: AppServer.event_to_update({:token_usage, usage})
  defp usage_update(:turn_completed, usage), do: AppServer.event_to_update({:turn_completed, usage})

  @doc """
  What the `run.finished` `payload` of a run that did not pass tells its waiting task
  (`notify_end/2`): `{:start_refused, error}` for a run lost because its host's agent declined its
  start for good (`SymphonyElixir.RemoteRuns.Report.lost/3`), `:host_full` for one it declined because it had no
  place left, `{:host_restarted, error}` for one its host's restart cut off, `{:out_of_memory, error}` for one its host stopped for
  memory, else `{:ended, outcome, error}`. Those markers count only on a `lost` run, the only end Symphony gives them.
  A run its runner stopped as Symphony stayed out of reach (`SymphonyElixir.Runner.Walk`) is `{:symphony_unreachable, error}`.
  """
  @spec convert_run_finished_to_run_end(map()) :: run_end()
  def convert_run_finished_to_run_end(payload) when is_map(payload) do
    error = field(payload, :error)
    start_refused? = field(payload, :start_refused) == true

    case {field(payload, :outcome), field(payload, :ended_because)} do
      {"lost", _any} when start_refused? -> {:start_refused, error}
      {"lost", "host_full"} -> :host_full
      {"lost", "host_restarted"} -> {:host_restarted, error}
      {"lost", "out_of_memory"} -> {:out_of_memory, error}
      {"stopped", "symphony_unreachable"} -> {:symphony_unreachable, error}
      {outcome, _any} -> {:ended, outcome, error}
    end
  end

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  @doc """
  Registers the calling process as the one deciding run `run_id`'s end, for as long as it lives, so
  the run's waiting task does not take the run for one nobody decides (see the moduledoc). A second
  decider of the same run is `:ok` as well.
  """
  @spec register_decision(String.t()) :: :ok
  def register_decision(run_id) when is_binary(run_id) do
    _registered = Registry.register(@registry, {:deciding, run_id}, nil)
    :ok
  end

  @doc """
  Whether a task waits on run `run_id`: none does once Symphony restarted while the run was on its
  host, and whoever decides its end then tells the orchestrator itself.
  """
  @spec awaited?(String.t()) :: boolean()
  def awaited?(run_id) when is_binary(run_id), do: Registry.lookup(@registry, run_id) != []

  @doc """
  The step run `run_id` on a host waits at for the Director, as the snapshot shows a step
  (`waiting` is `"answer"`), while a question it asked on the ticket (`repo_key`, `issue_id`) is open;
  nil while none is.
  """
  @spec waiting_step(String.t() | nil, String.t(), String.t() | nil) :: map() | nil
  def waiting_step(repo_key, issue_id, run_id) when is_binary(run_id) do
    {:ticket, repo_key, issue_id}
    |> Questions.open()
    |> Enum.filter(&(Map.get(&1.asked_by, :run_id) == run_id))
    |> List.last()
    |> case do
      nil -> nil
      question -> %{id: question.step, title: question.title, mode: "delegated", started_at: nil, waiting: "answer", question_id: question.id}
    end
  end

  def waiting_step(_repo_key, _issue_id, _run_id), do: nil

  @doc """
  The module that sends runs to hosts and answers whether one can go now:
  `SymphonyElixir.RemoteRuns.Dispatcher`, unless the application's `:host_dispatcher` names a
  stand-in with its `dispatch/3` and `hold/2`.
  """
  @spec dispatcher() :: module()
  def dispatcher, do: Application.get_env(:symphony_elixir, :host_dispatcher, Dispatcher)

  @doc "Whether `opts` are a pull request's run's (`prompt_mode: :pr`), which has no ticket."
  @spec pull_request_run?(keyword()) :: boolean()
  def pull_request_run?(opts), do: Keyword.get(opts, :prompt_mode) in [:pr, "pr"]

  defp messages(issue, run_id, opts) do
    if pull_request_run?(opts), do: [], else: Messages.unread_for_run(issue.id, run_id)
  end

  # A ticket's run carries its plan; a pull request's run (its `subject` given by the dispatch) works
  # on the pull request's head branch.
  defp subject_opts(issue, opts) do
    if pull_request_run?(opts) do
      context = Keyword.get(opts, :pr_context) || issue.pr_context
      [subject: Keyword.fetch!(opts, :subject), branch: Map.get(context, :head_ref, Map.get(context, "head_ref"))]
    else
      [plan: TicketPlan.current(issue.id)]
    end
  end

  defp qa_opts(opts) do
    if Keyword.has_key?(opts, :qa), do: Keyword.take(opts, [:qa, :qa_steps, :branch]), else: []
  end

  # A CI Fix run's failed-check step runs again what failed on GitHub, which the host cannot read:
  # Symphony reads each failed check's job now, and the spec carries it. A run sent for a merge
  # conflict carries that instead, so the step knows no check failed.
  defp failure_opts(issue, opts), do: check_failure_opts(issue, opts) ++ conflict_opts(issue, opts)

  defp conflict_opts(issue, opts) do
    case Keyword.get_lazy(opts, :pr_conflict, fn -> PrWatch.pending_pr_conflict(issue.id, repo_key: Keyword.fetch!(opts, :repo_key)) end) do
      %{} = conflict -> [pr_conflict: Map.take(conflict, [:head_sha, :base_ref])]
      nil -> []
    end
  end

  defp check_failure_opts(issue, opts) do
    ci_failure = Keyword.get_lazy(opts, :ci_failure, fn -> PrWatch.pending_ci_failure(issue.id, repo_key: Keyword.fetch!(opts, :repo_key)) end)

    case FailedCheck.read_for_host(ci_failure, TicketPullRequest.current_url(%{issue | repo_key: Keyword.fetch!(opts, :repo_key)})) do
      nil -> []
      failure -> [ci_failure: failure]
    end
  end

  # The runner starts its agent as the kind's `runs.<kind>` entry says: harness, model and effort.
  # The run's harness, model and effort, and the endpoint Claude Code reaches Anthropic at
  # (`execution.providers.anthropic.base_url`) for a run on Anthropic's own provider.
  defp agent(run_profile, settings) do
    agent = Map.take(run_profile, [:harness, :model, :effort])

    case Map.get(run_profile, :provider) in [nil, "anthropic"] && Execution.base_url(settings.execution, "anthropic") do
      url when is_binary(url) -> Map.put(agent, :base_url, url)
      _none -> agent
    end
  end

  # The prompt is rendered with the run's own settings: its harness, its command and their defaults.
  # Every coding run on a host follows a step list (`SymphonyElixir.StepList`), and its prompt says so
  # (`step_runner: true`): Symphony runs the checks and pushes at the `handoff` step. The runner adds each
  # step's own section (`SymphonyElixir.PhaseSteps.prompt_section/4`) at every turn.
  defp prompt(issue, opts) do
    settings = run_settings(Keyword.fetch!(opts, :settings), Keyword.fetch!(opts, :run_profile))
    FirstTurnPrompt.build(issue, opts |> Keyword.put(:settings, settings) |> Keyword.put(:step_runner, true))
  end

  defp run_settings(settings, %Config.Runs.Run{} = run), do: Config.for_run(settings, run)
  defp run_settings(settings, _profile), do: settings

  # The host the dispatch sent the run to, read once while its spec is kept: the run's end may
  # remove the spec before the waiting task reads it.
  defp dispatched_host_id(run_id) do
    case RunStore.get_run_spec(run_id) do
      %{host_id: host_id} when is_binary(host_id) -> host_id
      _unread -> nil
    end
  end

  defp tell_host(recipient, issue_id, run_id, host_id) when is_pid(recipient),
    do: send(recipient, {:host_run, issue_id, %{run_id: run_id, host_id: host_id, host_name: host_name(host_id)}})

  defp tell_host(_recipient, _issue_id, _run_id, _host_id), do: :ok

  # The host's name as a person reads it, nil when Symphony does not know it.
  defp host_name(host_id) when is_binary(host_id), do: Infrastructure.host_name(host_id)
  defp host_name(_host_id), do: nil

  defp await_end(run_id, host_id, recipient, issue_id, setup, timing) do
    monitor = if is_pid(recipient), do: Process.monitor(recipient)
    wait = %{run_id: run_id, host_id: host_id, recipient: recipient, issue_id: issue_id, setup: setup, runner_wait: nil}
    # A run taken back while its runner starts has that step running already: the runner's wait is armed now.
    await_end(wait |> Map.merge(Map.put(timing, :monitor, monitor)) |> wait_for_runner(), false)
  end

  defp await_end(%{run_id: run_id, monitor: monitor} = wait, orphaned_before?) do
    receive do
      {__MODULE__, ^run_id, {:out_of_memory, error}} ->
        again? = stopped_for_memory_before?(wait)
        result(wait.host_id, if(again?, do: {:ended, "lost", error}, else: {:out_of_memory, error}))

      {__MODULE__, ^run_id, run_end} ->
        result(wait.host_id, run_end)

      {__MODULE__, :harness_update, ^run_id, update} ->
        if is_pid(wait.recipient), do: send(wait.recipient, {:codex_worker_update, wait.issue_id, update})
        await_end(wait, orphaned_before?)

      {__MODULE__, :setup, ^run_id, message} ->
        {setup, changed?} = take_setup(wait.setup, message)
        tell_setup(wait, setup, changed?)
        await_end(wait_for_runner(%{wait | setup: setup}), orphaned_before?)

      {__MODULE__, :runner_unreached, ^run_id, ref} when ref == wait.runner_wait ->
        {setup, changed?} = SetupSteps.runner_unreached(wait.setup)
        tell_setup(wait, setup, changed?)
        if changed?, do: RunnerLoss.runner_unreached(wait.host_id, run_id, SetupSteps.runner_unreached_error())
        await_end(%{wait | setup: setup}, orphaned_before?)

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, {:orchestrator_down, reason}}
    after
      wait.check_ms ->
        orphaned? = orphaned?(run_id)

        if orphaned? and orphaned_before?,
          do: result(wait.host_id, {:failed, "Run #{run_id} ended, but nothing decided its end"}),
          else: await_end(wait, orphaned?)
    end
  end

  # A run its host stopped for memory did not fail: the ticket's next run does the step again. When the run
  # before it ended so too, the step does not fit beside what else runs there, and doing it again at once
  # would not end: that is a failed run, counted and retried as any other.
  defp stopped_for_memory_before?(%{issue_id: issue_id, run_id: run_id}) do
    ends = TicketEvents.query(issue_id, types: ["run.finished"], limit: :all)
    before = is_list(ends) && ends |> Enum.reject(&(&1.payload[:run_id] == run_id)) |> List.last()
    match?(%{payload: %{ended_because: "out_of_memory"}}, before)
  end

  defp tell_setup(wait, setup, true) when is_pid(wait.recipient),
    do: send(wait.recipient, {:host_run_setup, wait.issue_id, wait.run_id, SetupSteps.view(setup)})

  defp tell_setup(_wait, _setup, _changed?), do: :ok

  # Once the run's "Start the runner" step begins, the runner has `runner_connect_timeout_ms` to call
  # the Run API; the wait is armed once per run.
  defp wait_for_runner(%{runner_wait: nil, setup: setup} = wait) do
    if SetupSteps.awaiting_runner?(setup) do
      ref = make_ref()
      Process.send_after(self(), {__MODULE__, :runner_unreached, wait.run_id, ref}, wait.runner_connect_timeout_ms)
      %{wait | runner_wait: ref}
    else
      wait
    end
  end

  defp wait_for_runner(wait), do: wait

  defp take_setup(setup, {:setup_steps, steps}), do: SetupSteps.from_host(setup, steps)
  defp take_setup(setup, {:runner_setup, type, payload}), do: SetupSteps.from_runner(setup, type, payload)
  defp take_setup(setup, :runner_heard), do: SetupSteps.runner_heard(setup)

  # The run's `run.finished` was applied (its spec is gone) and no decision of it is under way. A
  # spec that cannot be read says nothing.
  defp orphaned?(run_id) do
    RunStore.get_run_spec(run_id) == nil and Registry.lookup(@registry, {:deciding, run_id}) == []
  end

  defp result(_host_id, :decided), do: :ok
  defp result(_host_id, :skipped), do: :ok
  defp result(_host_id, {:awaiting, _head, _reason}), do: :ok
  defp result(_host_id, {:failed, error}), do: {:error, {:host_run_undecided, error}}

  # A run whose start its host's agent declined for good did not fail: its ticket is held as a
  # dispatch the gate holds is, not retried, while the host refuses runs. The refusal is read from
  # the host, not matched to the run, so declines that follow each other on one host hold every run
  # they ended. A refusal lifted since (the agent restarted) leaves the run lost, and its ticket goes on.
  defp result(host_id, {:start_refused, error}) do
    case is_binary(host_id) && Infrastructure.get_host_run_start_refusal(host_id) do
      {host, why} -> {:error, {:host_held, {:start_refused, host, why}}}
      _taken -> {:error, {:host_run_ended, "lost", error}}
    end
  end

  # The host filled up after the place was picked: the ticket waits for one, as it would have before the pick.
  defp result(_host_id, :host_full), do: {:error, {:host_held, :no_free_slot}}

  # Its host's restart cut the run off (a power cut): it did not fail, and the ticket's next run goes on from there.
  defp result(_host_id, {:host_restarted, error}), do: {:error, {:host_restarted, error}}
  defp result(_host_id, {:out_of_memory, error}), do: {:error, {:out_of_memory, error}}
  # So did Symphony's being out of reach for longer than the runner waits.
  defp result(_host_id, {:symphony_unreachable, error}), do: {:error, {:symphony_unreachable, error}}
  defp result(_host_id, {:ended, outcome, error}), do: {:error, {:host_run_ended, outcome, error}}
  defp result(_host_id, {:held, reason}), do: {:error, reason}
  defp result(_host_id, {:pass, pass_end}), do: {:ok, pass_end}
end
