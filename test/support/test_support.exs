defmodule SymphonyElixir.TestSupport do
  alias SymphonyElixir.Config.Cache
  alias SymphonyElixir.Infrastructure.CommandStream
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: SecretStore
  alias SymphonyElixir.RemoteRuns.{Dispatcher, Places, SandboxRemoval, SavedWork}
  alias SymphonyElixir.TicketEvents

  @workflow_prompt "You are an agent for this repository."
  @supervised_child_wait_ms 5_000
  @supervised_child_retry_ms 10
  @leftover_task_grace_ms 500
  @eventually_timeout_ms 10_000
  @eventually_retry_ms 10

  defmacro __using__(_opts) do
    quote do
      use ExUnit.Case
      import ExUnit.CaptureLog

      alias SymphonyElixir.AgentRunner
      alias SymphonyElixir.CLI
      alias SymphonyElixir.Codex.AppServer
      alias SymphonyElixir.Config
      alias SymphonyElixir.Config.Cache
      alias SymphonyElixir.FirstTurnPrompt
      alias SymphonyElixir.HttpServer
      alias SymphonyElixir.Linear.Client
      alias SymphonyElixir.Linear.Issue
      alias SymphonyElixir.Linear.Reachability
      alias SymphonyElixir.Orchestrator
      alias SymphonyElixir.PromptBuilder
      alias SymphonyElixir.RunStore
      alias SymphonyElixir.StatusDashboard
      alias SymphonyElixir.Tracker
      alias SymphonyElixir.Workflow
      alias SymphonyElixir.WorkflowStore
      alias SymphonyElixir.Workspace
      alias SymphonyElixir.WorkspaceCleanup

      import SymphonyElixir.TestSupport,
        only: [
          write_workflow_file!: 1,
          write_workflow_file!: 2,
          write_symphony_blocks!: 0,
          put_ticket_phase: 3,
          file_tickets!: 1,
          file_tickets!: 2,
          observe_existing: 2,
          observe_existing: 3,
          put_ticket_record: 1,
          put_ticket_record: 2,
          sandbox_and_saved_work!: 2,
          sandbox_and_saved_work: 1,
          fire_removal_triggers: 1,
          command_stream_down: 1,
          on_ticket_record: 1,
          local_run_profile: 0,
          restore_env: 2,
          linear_tracker: 0,
          linear_tracker: 1,
          ensure_symphony_started!: 0,
          eventually: 1,
          stop_default_orchestrator: 0,
          stop_default_http_server: 0,
          stop_process: 1,
          stop_orchestrator_agent_tasks: 0,
          stop_verification_port_pool: 0,
          clear_run_store!: 0,
          ticket_events: 2,
          ticket_events: 3,
          put_signal: 4,
          put_signal: 5,
          put_verdict: 5,
          put_verdict: 6,
          put_verdict: 7,
          put_dispatch: 3,
          put_dispatch: 4,
          put_dispatch_outcome: 4,
          put_dispatch_outcome: 5,
          ticket_signals: 1,
          ticket_verdicts: 1,
          ticket_dispatches: 1,
          ticket_records_unreadable: 1,
          run_specs_unreadable: 1,
          run_store_table_unreadable: 2,
          unix_socket_bind_probe: 0,
          unix_socket_bind_probe: 1,
          unix_socket_bind_supported?: 0,
          unix_socket_bind_supported?: 1
        ]

      setup do
        SymphonyElixir.TestSupport.stop_leftover_work()

        workflow_root =
          Path.join(
            System.tmp_dir!(),
            "symphony-elixir-workflow-#{System.pid()}-#{System.unique_integer([:positive])}"
          )

        File.mkdir_p!(workflow_root)
        repo_root = Path.join(workflow_root, "repo")
        File.mkdir_p!(repo_root)
        workflow_file = Path.join(repo_root, "WORKFLOW.md")
        Workflow.set_symphony_file_path(Path.join(workflow_root, "symphony.yml"))
        Workflow.set_workflow_file_path(workflow_file)
        Cache.clear()
        Client.reset_viewer_cache_for_test()
        Reachability.reset()
        write_workflow_file!(workflow_file, tracker_api_token: nil)
        Workflow.set_workflow_file_path(workflow_file)
        ensure_symphony_started!()
        SymphonyElixir.TestSupport.ensure_pubsub_started!()
        if Process.whereis(SymphonyElixir.WorkflowStore), do: SymphonyElixir.WorkflowStore.force_reload()
        stop_default_orchestrator()
        SymphonyElixir.TestSupport.stop_default_setup()
        :ok = SymphonyElixir.TestSupport.clear_run_store!()
        stop_verification_port_pool()
        stop_default_http_server()
        # The test repository names no clone, which holds every run on a host (`:no_clone`): a
        # coding run goes to the stand-in dispatcher, unless a test of the real one opts out.
        SymphonyElixir.HostDispatchDouble.install()

        on_exit(fn ->
          stop_verification_port_pool()
          stop_default_orchestrator()
          stop_default_http_server()
          Application.delete_env(:symphony_elixir, :primary_repo_name)
          Application.delete_env(:symphony_elixir, :symphony_file_path)
          Application.delete_env(:symphony_elixir, :workflow_file_path)
          Application.delete_env(:symphony_elixir, :server_host_override)
          Application.delete_env(:symphony_elixir, :server_port_override)
          Application.delete_env(:symphony_elixir, :memory_tracker_issues)
          Application.delete_env(:symphony_elixir, :memory_tracker_recipient)
          Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_state_result)
          Application.delete_env(:symphony_elixir, :memory_tracker_fetch_issue_states_result)
          Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_result)
          Application.delete_env(:symphony_elixir, :memory_tracker_add_issue_label_result)
          Application.delete_env(:symphony_elixir, :memory_tracker_remove_issue_label_result)
          Application.delete_env(:symphony_elixir, :memory_tracker_fetch_candidate_sleep_ms)
          Application.delete_env(:symphony_elixir, :memory_tracker_fetch_states_sleep_ms)
          Application.delete_env(:symphony_elixir, :memory_tracker_create_comment_sleep_ms)
          Application.delete_env(:symphony_elixir, :memory_tracker_update_issue_state_sleep_ms)
          Application.delete_env(:symphony_elixir, :config_cache_file_reader)
          Cache.clear()
          File.rm_rf(workflow_root)
        end)

        :ok
      end
    end
  end

  defp clear_config_cache! do
    Cache.clear()
  catch
    :exit, reason -> raise "Symphony's config cache was gone: #{inspect(reason)}. #{SymphonyElixir.AppFailures.said()}"
  end

  def write_workflow_file!(path, overrides \\ []) do
    overrides = Keyword.put_new(overrides, :workspace_root, Path.join(Path.dirname(path), "workspaces"))
    {system_config, repo_config, prompt} = split_workflow_content(path, overrides)
    File.mkdir_p!(Path.dirname(path))
    symphony_path = SymphonyElixir.Workflow.symphony_file_path()
    write_atomically!(path, repo_workflow_content(repo_config, prompt))
    write_atomically!(symphony_path, symphony_content(system_config, path))
    clear_config_cache!()

    if Process.whereis(SymphonyElixir.WorkflowStore) do
      try do
        SymphonyElixir.WorkflowStore.force_reload()
      catch
        :exit, _reason -> :ok
      end
    end

    settle_config_cache!([path, symphony_path])
  end

  # `write_workflow_file!/2` writes each section of `symphony.yml` as one inline map. A test of a
  # one-line edit (`Config.LineEditor`) needs the file in indented blocks, as a person writes it:
  # this rewrites it that way, with the same values.
  def write_symphony_blocks! do
    path = SymphonyElixir.Workflow.symphony_file_path()
    {:ok, document} = YamlElixir.read_from_file(path)
    write_atomically!(path, Enum.join(yaml_block_lines(document, 0), "\n") <> "\n")
    Cache.clear()
    settle_config_cache!([path])
  end

  defp yaml_block_lines(map, indent) do
    map
    |> Enum.sort_by(&elem(&1, 0))
    |> Enum.flat_map(fn {key, value} ->
      head = String.duplicate(" ", indent) <> yaml_block_key(key) <> ":"

      if is_map(value) and map_size(value) > 0,
        do: [head | yaml_block_lines(value, indent + 2)],
        else: [head <> " " <> Jason.encode!(value)]
    end)
  end

  defp yaml_block_key(key) when is_binary(key) do
    if key =~ ~r/\A[A-Za-z0-9_][A-Za-z0-9_\-]*\z/, do: key, else: Jason.encode!(key)
  end

  defp yaml_block_key(key), do: Jason.encode!(to_string(key))

  # A test may rewrite the workflow while its orchestrator runs. `File.write!` truncates the file
  # first, so a config read in between would see an empty `symphony.yml`; a rename swaps it whole.
  # The new file is a second newer than the one it replaces: `Config.Cache` stamps a file by its
  # mtime in seconds and its size, and two writes of the same size within a second (`null` and
  # `true`) would otherwise share a stamp, so an entry of the old file would read as current.
  defp write_atomically!(path, content) do
    tmp_path = "#{path}.tmp-#{System.unique_integer([:positive])}"
    File.write!(tmp_path, content)
    File.touch!(tmp_path, next_mtime(path))
    File.rename!(tmp_path, path)
  end

  defp next_mtime(path) do
    case File.stat(path, time: :posix) do
      {:ok, %File.Stat{mtime: mtime}} -> max(System.os_time(:second), mtime + 1)
      {:error, _reason} -> System.os_time(:second)
    end
  end

  # A config read that started before the rewrite can put the old file's entry back after the
  # clear, and a rejected rewrite then reads as that entry, stale. Cleared until every entry for the
  # written files is the file on disk.
  def settle_config_cache!(paths) do
    eventually(fn ->
      current? = Enum.all?(paths, &config_cache_entries_current?/1)
      if not current?, do: Cache.clear()
      current?
    end)

    :ok
  end

  defp config_cache_entries_current?(path) do
    path = Path.expand(path)

    case File.stat(path, time: :posix) do
      {:ok, stat} -> Enum.all?([:symphony, :workflow], &config_cache_entry_current?({Cache, &1, path}, stat))
      {:error, _reason} -> true
    end
  end

  defp config_cache_entry_current?(key, stat) do
    case :persistent_term.get(key, nil) do
      nil -> true
      entry -> entry_stamp_current?(entry, {stat.mtime, stat.size, stat.type})
    end
  end

  # A stale entry is never the file on disk: it serves the file from before the rewrite. After the
  # clear, a read of a rejected file leaves no entry, so a stale one was put back by a read that
  # began before the clear, and a test asserting the rejection would read the old config (TP-1545).
  defp entry_stamp_current?(%{stale?: true}, _stamp), do: false
  defp entry_stamp_current?(%{stale?: false, stamp: entry}, stamp), do: entry == stamp

  # Waits until `fun` returns a truthy value and returns it, trying again every few milliseconds. A
  # test waits on the state it asserts this way, never on a fixed sleep; the bound only ends a wait
  # that will never be met, and flunks it.
  def eventually(fun, timeout_ms \\ @eventually_timeout_ms) when is_function(fun, 0) do
    eventually(fun, timeout_ms, System.monotonic_time(:millisecond) + timeout_ms)
  end

  defp eventually(fun, timeout_ms, deadline_ms) do
    case fun.() do
      unmet when unmet in [nil, false] ->
        if System.monotonic_time(:millisecond) >= deadline_ms do
          ExUnit.Assertions.flunk("condition not met within #{timeout_ms} ms")
        else
          Process.sleep(@eventually_retry_ms)
          eventually(fun, timeout_ms, deadline_ms)
        end

      result ->
        result
    end
  end

  defp split_workflow_content(path, overrides) do
    {:ok, {config, prompt}} = SymphonyElixir.Workflow.parse_document(workflow_content(overrides))

    repo_config = Map.take(config, ["hooks", "prompts", "verification"])
    repos = Map.get(config, "repositories")
    tracker_team = get_in(config, ["issues", "linear", "scope", "team"])
    default_team = if is_binary(tracker_team) and String.trim(tracker_team) != "", do: tracker_team, else: "Test"

    default_repos = [
      %{
        "key" => "default",
        "workflow" => path,
        "route" => %{"team" => default_team}
      }
    ]

    system_config =
      config
      |> Map.drop(["hooks", "prompts", "verification"])
      |> Map.put("repositories", repos || default_repos)

    {system_config, repo_config, prompt}
  end

  defp symphony_content(config, _workflow_path) do
    config
    |> Enum.map_join("\n", fn {key, value} -> "#{key}: #{yaml_value(value)}" end)
    |> Kernel.<>("\n")
  end

  defp repo_workflow_content(config, prompt) when map_size(config) == 0 do
    prompt <> "\n"
  end

  defp repo_workflow_content(config, prompt) do
    [
      "---",
      Enum.map_join(config, "\n", fn {key, value} -> "#{key}: #{yaml_value(value)}" end),
      "---",
      prompt
    ]
    |> Enum.join("\n")
    |> Kernel.<>("\n")
  end

  @doc """
  The config of a test of the Linear adapter, to merge into `write_workflow_file!/2`'s overrides:
  Linear, with a token and an endpoint on this machine, so a request the test didn't stub fails
  here and never reaches Linear.
  """
  def linear_tracker(overrides \\ []) do
    Keyword.merge([tracker_kind: "linear", tracker_endpoint: "http://127.0.0.1:9/graphql", tracker_api_token: "token"], overrides)
  end

  @doc "Puts back the application env `key` as it was: `previous` when it was set, else nothing."
  def restore_app_env(key, nil), do: Application.delete_env(:symphony_elixir, key)
  def restore_app_env(key, previous), do: Application.put_env(:symphony_elixir, key, previous)

  @doc "Makes the file of the secret store one it can't read, until the test ends."
  def unreadable_secrets! do
    file = :sys.get_state(SecretStore).file || SecretStore.default_file()
    kept = File.read(file)
    File.write!(file, "no store")

    ExUnit.Callbacks.on_exit(fn ->
      case kept do
        {:ok, content} -> File.write!(file, content)
        _none -> File.rm(file)
      end
    end)
  end

  def restore_env(key, nil), do: System.delete_env(key)
  def restore_env(key, value), do: System.put_env(key, value)

  # Opens an HTTP/2 connection with prior knowledge (RFC 9113 §3.4) to a loopback port and returns
  # the server's first reply: a server that speaks HTTP/2 answers the preface with its SETTINGS
  # frame, one that doesn't closes the connection.
  def send_http2_preface(port) do
    {:ok, socket} = :gen_tcp.connect(~c"127.0.0.1", port, [:binary, active: false, packet: :raw], 2_000)
    :ok = :gen_tcp.send(socket, "PRI * HTTP/2.0\r\n\r\nSM\r\n\r\n")
    reply = :gen_tcp.recv(socket, 0, 2_000)
    :gen_tcp.close(socket)
    reply
  end

  def unix_socket_bind_supported?(root \\ System.tmp_dir!()) do
    unix_socket_bind_probe(root) == :ok
  end

  def unix_socket_bind_probe(root \\ System.tmp_dir!()) when is_binary(root) do
    dir = Path.join(root, "symphony-unix-socket-probe-#{System.unique_integer([:positive])}")
    path = Path.join(dir, "sock")

    with :ok <- File.mkdir_p(dir),
         {:ok, socket} <- :socket.open(:local, :stream) do
      try do
        with :ok <- :socket.bind(socket, %{family: :local, path: path}),
             :ok <- :socket.listen(socket) do
          :ok
        else
          {:error, reason} -> {:error, reason}
          other -> {:error, other}
        end
      after
        :socket.close(socket)
        File.rm_rf(dir)
      end
    else
      {:error, reason} ->
        File.rm_rf(dir)
        {:error, reason}
    end
  end

  def ensure_symphony_started! do
    ensure_application_started()
    ensure_named_supervised_child_started!(SymphonyElixir.TaskSupervisor, SymphonyElixir.TaskSupervisor)
  end

  def ensure_pubsub_started! do
    ensure_application_started()
    ensure_named_supervised_child_started!(Phoenix.PubSub.Supervisor, SymphonyElixir.PubSub)
  end

  def ensure_config_cache_started! do
    ensure_application_started()
    ensure_named_supervised_child_started!(Cache, Cache)
  end

  # The fetch log's table exists once its owner has run `init/1`; the call waits for that.
  def ensure_fetch_log_started! do
    ensure_application_started()
    ensure_named_supervised_child_started!(SymphonyElixir.Repo.FetchLog, SymphonyElixir.Repo.FetchLog)
    _state = :sys.get_state(SymphonyElixir.Repo.FetchLog)
    :ok
  end

  # The events recorded on a ticket (`SymphonyElixir.TicketEvents`), oldest first, as `{type,
  # payload}`; with `types`, only those types.
  def ticket_events(_repo_key, issue_id, types \\ nil) do
    for event <- SymphonyElixir.RunStore.list_ticket_events(issue_id, []),
        is_nil(types) or event.type in List.wrap(types),
        do: {event.type, event.payload}
  end

  # A ticket's signals, verdicts and dispatched runs are its events (`TicketState.signals/1`,
  # `verdicts/1`, `dispatches/1`). These record one as the live writers do (`TicketSignals.record/4`,
  # `TicketSignals.record_verdict/7`, the orchestrator's dispatch), at `at` (default now), with none
  # of their side effects: no phase written, no cycle asked, no projection.
  def put_signal(repo_key, issue_id, name, details, at \\ nil) do
    {type, payload, opts} = SymphonyElixir.TicketSignals.signal_event(name, details)
    record_event!(repo_key, issue_id, type, payload, opts, at || DateTime.utc_now())
  end

  def put_verdict(repo_key, issue_id, kind, head_sha, outcome, details \\ %{}, at \\ nil) do
    {type, payload, opts} = SymphonyElixir.TicketSignals.verdict_event(kind, outcome, head_sha, details: details)
    record_event!(repo_key, issue_id, type, payload, opts, at || DateTime.utc_now())
  end

  # A run Symphony dispatched: `attrs` names its `:kind`, `:run_id`, `:state` and `:head`.
  def put_dispatch(repo_key, issue_id, attrs, at \\ nil) do
    attrs = Map.new(attrs)
    run_id = Map.get(attrs, :run_id) || "run-#{System.unique_integer([:positive])}"
    payload = %{run_id: run_id, run_kind: to_string(Map.get(attrs, :kind, :implementation)), state: Map.get(attrs, :state), head: Map.get(attrs, :head)}
    record_event!(repo_key, issue_id, "run.started", payload, [run_id: run_id], at || DateTime.utc_now())
  end

  # How the run `run_id` ended: `attrs` names its `:exit` (default "ended normally") and `:head`,
  # or `counted: false`.
  def put_dispatch_outcome(repo_key, issue_id, run_id, attrs, at \\ nil) do
    attrs = attrs |> Map.new() |> Map.put_new(:exit, "ended normally")
    payload = %{run_id: run_id, exit: attrs.exit, head: Map.get(attrs, :head), counted: Map.get(attrs, :counted, true)}
    record_event!(repo_key, issue_id, "run.ended", payload, [run_id: run_id], at || DateTime.utc_now())
  end

  @doc """
  Writes `phase` as the phase of `repo_key`'s ticket `issue_id` on its record, creating the record
  when there is none and keeping its other fields: what a run reads of its ticket after a turn.
  """
  def put_ticket_phase(repo_key, issue_id, phase) do
    record = SymphonyElixir.RunStore.get_ticket_state(issue_id) || SymphonyElixir.TicketState.new(repo_key, issue_id)
    :ok = record |> SymphonyElixir.TicketState.put_phase(phase) |> SymphonyElixir.RunStore.put_ticket_state()
  end

  @doc """
  The run profile of a `landing` run under the test's workflow: a kind that runs on this Mac.
  The coding kinds go to a host's sandbox (`SymphonyElixir.RunKind.host_kinds/0`), so a test of
  what a run does in its workspace here (its turns, its tools, how it ends) runs the ticket as this
  kind, passed to `SymphonyElixir.AgentRunner.run/3` as `run_profile`.
  """
  def local_run_profile, do: hd(SymphonyElixir.Config.runs(SymphonyElixir.Config.settings!(), :landing))

  @doc """
  Puts the ticket `issue_id`'s record in Symphony's store, belonging to `repo_key` (the test's
  configured repository when none is given), and keeps a record it already has. A run's tools find
  their repository through it (`SymphonyElixir.AgentTools.TicketRepo`), as in production.
  """
  def put_ticket_record(issue_id, repo_key \\ nil) do
    case SymphonyElixir.RunStore.get_ticket_state(issue_id) do
      %{} ->
        :ok

      nil ->
        repo_key = repo_key || SymphonyElixir.Config.repo_key!()
        :ok = SymphonyElixir.RunStore.put_ticket_state(SymphonyElixir.TicketState.new(repo_key, issue_id))
    end
  end

  @doc """
  Gives ticket `issue_id` of `repo_key` what its end takes from it: a sandbox on a host (a run sent there, whose
  removal the host's command stream would hold) and saved work, kept in a folder of the test's own. Answers what
  `sandbox_and_saved_work/1` reads them back by. Call it once the ticket has its record.
  """
  def sandbox_and_saved_work!(repo_key, issue_id) do
    root = Application.get_env(:symphony_elixir, :saved_work_root) || own_saved_work_root!()
    host_id = "hst_ticket_end_#{System.unique_integer([:positive])}"
    run_id = "#{issue_id}-10-1"
    dispatched = %{run_id: run_id, host_id: host_id, kind: "implementation"}
    {:ok, _event} = TicketEvents.record(repo_key, issue_id, "run.dispatched", dispatched, run_id: run_id)
    folder = Path.join([root, repo_key, issue_id, run_id])
    File.mkdir_p!(folder)
    File.write!(Path.join(folder, "saved.json"), Jason.encode!(%{run_id: run_id, host_kind: "linux", pieces: []}))
    %{repo_key: repo_key, issue_id: issue_id, host_id: host_id, run_id: run_id}
  end

  # A folder of the test's own for saved work, gone with the test. A test that set one keeps it.
  defp own_saved_work_root! do
    root = Path.join(System.tmp_dir!(), "ticket-end-#{System.unique_integer([:positive])}")
    Application.put_env(:symphony_elixir, :saved_work_root, root)

    ExUnit.Callbacks.on_exit(fn ->
      Application.delete_env(:symphony_elixir, :saved_work_root)
      File.rm_rf(root)
    end)

    root
  end

  @doc """
  What is left of what `sandbox_and_saved_work!/2` gave a ticket: `:kept` when nothing was sent to its host, no removal
  is recorded and its saved work is there; `:removed` when its host was sent `run.stop` then `run.remove`, the removal
  is recorded and the saved work is gone; else what was found.
  """
  def sandbox_and_saved_work(%{repo_key: repo_key, issue_id: issue_id, host_id: host_id, run_id: run_id}) do
    {:ok, pending} = CommandStream.connect(host_id, nil)
    :ok = CommandStream.disconnect(host_id)
    sent = for command <- pending, do: {command.type, command.run_id}
    removed = for event <- TicketEvents.query(issue_id, types: ["run.removed"], limit: :all), do: event.payload.run_id
    saved? = SavedWork.latest(repo_key, issue_id) != nil

    case {sent, removed, saved?} do
      {[], [], true} -> :kept
      {[{"run.stop", ^run_id}, {"run.remove", ^run_id}], [^run_id], false} -> :removed
      found -> found
    end
  end

  @doc "Runs `fun` with the command stream to the hosts' agents down, so every command sent exits; it is back after."
  def command_stream_down(fun) do
    :ok = Supervisor.terminate_child(SymphonyElixir.Supervisor, CommandStream)

    try do
      fun.()
    after
      {:ok, _pid} = Supervisor.restart_child(SymphonyElixir.Supervisor, CommandStream)
    end
  end

  @doc """
  Fires every trigger of the removal but a mover's own (`SymphonyElixir.RemoteRuns.SandboxRemoval`), for the ticket
  `sandbox_and_saved_work!/2` answered: a report of its host that lists its sandbox, the end of a run of the ticket, and
  the check of Symphony's start.
  """
  def fire_removal_triggers(%{repo_key: repo_key, issue_id: issue_id, host_id: host_id, run_id: run_id}) do
    now = DateTime.utc_now()
    capacity = %{"sandboxes" => [Places.ticket_sandbox(repo_key, issue_id)], "places_by_runs" => true}
    runs = [%{"run_id" => run_id, "starting" => false, "runner_gone" => true}]
    host = %{id: host_id, last_reported_at: DateTime.to_iso8601(now), last_report: %{"capacity" => capacity, "runs" => runs}}
    :ok = SandboxRemoval.after_host_report(host, now)

    ended = "#{issue_id}-20-1"
    spec = %{run_id: ended, ticket: %{repo_key: repo_key, issue_id: issue_id}}
    :ok = SymphonyElixir.RunStore.put_run_spec(ended, spec)
    :ok = Dispatcher.finish(ended)

    :ok = SandboxRemoval.reconcile()
  end

  @doc """
  Gives the ticket of `issue` a record in Symphony's store (`put_ticket_record/2`), belonging to the
  repository the test routes it to (its `repo_key`, else the test's configured repository), and
  returns `issue`: a run takes its repository from that record, as in production.
  """
  def on_ticket_record(issue) do
    :ok = put_ticket_record(Map.fetch!(issue, :id), Map.get(issue, :repo_key))
    issue
  end

  @doc """
  Files each of `issues` in Symphony's record, in `repo_key`'s repository (each issue's own
  `repo_key`, else the test's configured repository), as the repo poll files a ticket it has not
  seen, and returns `issues`. Dispatch, a retry and the reconcile of running tickets read a filed
  ticket from its record only, so a ticket a test only puts in the memory tracker is never seen.
  Each is filed under its own id and identifier, as a ticket filed before Symphony issued its own
  (`identity: :linear`), so a test finds it by them.
  """
  def file_tickets!(issues, repo_key \\ nil) when is_list(issues) do
    Enum.each(issues, fn issue ->
      key = repo_key || Map.get(issue, :repo_key) || SymphonyElixir.Config.repo_key!()
      {:ok, _outcome} = SymphonyElixir.TicketObservation.observe(key, issue, identity: :linear)
    end)

    issues
  end

  @doc """
  Observes `issue` into `repo_key`'s records as `SymphonyElixir.TicketObservation.observe/3` does,
  filing a ticket it has not seen under its own id and identifier, as a ticket filed before Symphony
  issued its own (`identity: :linear`), so a test finds it by them.
  """
  def observe_existing(repo_key, issue, opts \\ []),
    do: SymphonyElixir.TicketObservation.observe(repo_key, issue, Keyword.put(opts, :identity, :linear))

  def ticket_signals(issue_id), do: SymphonyElixir.TicketState.signals(%{issue_id: issue_id})
  def ticket_verdicts(issue_id), do: SymphonyElixir.TicketState.verdicts(%{issue_id: issue_id})
  def ticket_dispatches(issue_id), do: SymphonyElixir.TicketState.dispatches(%{issue_id: issue_id})

  defp record_event!(repo_key, issue_id, type, payload, opts, at) do
    payload = payload |> Enum.reject(fn {_key, value} -> is_nil(value) end) |> Map.new()
    {:ok, _event} = SymphonyElixir.TicketEvents.record(repo_key, issue_id, type, payload, Keyword.put(opts, :at, at))
    :ok
  end

  # Runs `fun` while the store can't read a ticket's record (its table is gone), as a store
  # refusal looks to every reader, then puts the empty table back.
  def ticket_records_unreadable(fun) do
    {:atomic, :ok} = :mnesia.delete_table(:symphony_run_store_ticket_index)

    try do
      fun.()
    after
      definition = [attributes: [:issue_id, :repo_key, :record], disc_copies: [node()]]
      {:atomic, :ok} = :mnesia.create_table(:symphony_run_store_ticket_index, definition)
    end
  end

  # Runs `fun` while the store can't read the runs on hosts' specs (their table, the totals, is
  # gone), as a store refusal looks to every reader, then puts the table and its rows back.
  def run_specs_unreadable(fun), do: run_store_table_unreadable(:symphony_run_store_totals, fun)

  @doc "Runs `fun` with the run store's mnesia `table` gone, so every read of it fails; the table comes back after, then its rows: what `fun` has another process read must end in `fun`."
  def run_store_table_unreadable(table, fun) do
    create_opts = [
      attributes: :mnesia.table_info(table, :attributes),
      type: :mnesia.table_info(table, :type),
      index: :mnesia.table_info(table, :index),
      disc_copies: [node()]
    ]

    rows = :mnesia.dirty_select(table, [{:_, [], [:"$_"]}])
    {:atomic, :ok} = :mnesia.delete_table(table)

    try do
      fun.()
    after
      {:atomic, :ok} = :mnesia.create_table(table, create_opts)
      Enum.each(rows, &:mnesia.dirty_write/1)
    end
  end

  def clear_run_store! do
    File.rm_rf!(SymphonyElixir.Paths.usage_readings_dir())

    case SymphonyElixir.RunStore.clear() do
      :ok ->
        :ok

      {:error, reason} ->
        recover_run_store!(reason)

        case SymphonyElixir.RunStore.clear() do
          :ok -> :ok
          {:error, retry_reason} -> raise "failed to clear RunStore after recovery: #{inspect(retry_reason)}"
        end
    end
  end

  def ensure_application_started do
    case named_process(SymphonyElixir.Supervisor) do
      pid when is_pid(pid) ->
        :ok

      _ ->
        do_ensure_application_started()
    end

    case wait_for_named_process(SymphonyElixir.Supervisor) do
      :ok -> :ok
      :timeout -> recover_missing_application_supervisor!()
    end
  end

  defp do_ensure_application_started do
    do_ensure_application_started(false)
  end

  defp do_ensure_application_started(recovered?) do
    case Application.ensure_all_started(:symphony_elixir) do
      {:ok, _started} -> :ok
      {:error, {:symphony_elixir, {:already_started, _pid}}} -> :ok
      {:error, {:already_started, _pid}} -> :ok
      {:error, reason} when not recovered? -> maybe_recover_application_start!(reason)
      {:error, reason} -> raise "failed to start symphony_elixir test application: #{inspect(reason)}"
    end
  end

  defp maybe_recover_application_start!(reason) do
    case orphan_run_store_pid(reason) do
      pid when is_pid(pid) ->
        stop_process(pid)
        stop_mnesia()
        do_ensure_application_started(true)

      nil ->
        raise "failed to start symphony_elixir test application: #{inspect(reason)}"
    end
  end

  defp orphan_run_store_pid({:symphony_elixir, {shutdown_reason, start_mfa}}) do
    case {shutdown_reason, start_mfa} do
      {
        {:shutdown, {:failed_to_start_child, SymphonyElixir.RunStore, {:already_started, pid}}},
        {SymphonyElixir.Application, :start, [:normal, []]}
      }
      when is_pid(pid) ->
        pid

      _other ->
        nil
    end
  end

  defp orphan_run_store_pid(_reason), do: nil

  defp recover_missing_application_supervisor! do
    _ = Application.stop(:symphony_elixir)
    do_ensure_application_started()
    wait_for_named_process!(SymphonyElixir.Supervisor)
  end

  defp ensure_named_supervised_child_started!(child_id, process_name) do
    case named_process(process_name) do
      pid when is_pid(pid) ->
        :ok

      _ ->
        ensure_named_supervised_child_started!(child_id, process_name, false)
    end
  end

  defp ensure_named_supervised_child_started!(child_id, process_name, recovered?) do
    :ok = ensure_application_started()
    restart_result = restart_supervised_child(child_id)

    case wait_for_named_process(process_name) do
      :ok ->
        :ok

      :timeout ->
        if not recovered? and recoverable_supervisor_restart_failure?(restart_result) do
          recover_missing_application_supervisor!()
          ensure_named_supervised_child_started!(child_id, process_name, true)
        else
          raise "failed to start #{inspect(process_name)} from child #{inspect(child_id)}: #{inspect(restart_result)}"
        end
    end
  end

  defp restart_supervised_child(child_id) do
    ensure_application_started()

    case named_process(SymphonyElixir.Supervisor) do
      supervisor when is_pid(supervisor) ->
        case Supervisor.restart_child(supervisor, child_id) do
          {:ok, _pid} -> :ok
          {:ok, _pid, _info} -> :ok
          {:error, {:already_started, _pid}} -> :ok
          {:error, :running} -> :ok
          {:error, :restarting} -> :ok
          {:error, reason} -> {:error, reason}
        end

      _ ->
        do_ensure_application_started()
    end
  catch
    :exit, reason -> {:error, {:exit, reason}}
  end

  defp recoverable_supervisor_shutdown?({:error, {:exit, {:shutdown, _reason}}}), do: true
  defp recoverable_supervisor_shutdown?({:error, {:exit, :shutdown}}), do: true
  defp recoverable_supervisor_shutdown?(_result), do: false

  defp recoverable_supervisor_restart_failure?(restart_result) do
    recoverable_supervisor_shutdown?(restart_result) or is_nil(named_process(SymphonyElixir.Supervisor))
  end

  defp recover_run_store!(reason) do
    run_store_dir = SymphonyElixir.RunStore.store_dir()
    stop_supervised_child(SymphonyElixir.RunStore)
    stop_mnesia()
    File.rm_rf(run_store_dir)
    File.mkdir_p!(run_store_dir)

    case restart_supervised_child(SymphonyElixir.RunStore) do
      :ok ->
        wait_for_named_process!(SymphonyElixir.RunStore)

      {:error, :not_found} ->
        recover_missing_application_supervisor!()
        wait_for_named_process!(SymphonyElixir.RunStore)

      {:error, restart_reason} ->
        raise "failed to recover RunStore after #{inspect(reason)}: #{inspect(restart_reason)}"
    end
  end

  defp stop_supervised_child(child_id) do
    pid = Process.whereis(child_id)

    case named_process(SymphonyElixir.Supervisor) do
      supervisor when is_pid(supervisor) ->
        case Supervisor.terminate_child(supervisor, child_id) do
          :ok -> :ok
          {:error, :not_found} -> :ok
          {:error, _reason} -> :ok
        end

      _ ->
        :ok
    end

    stop_process(pid)
  catch
    :exit, _reason -> stop_process(Process.whereis(child_id))
  end

  defp stop_mnesia do
    case :mnesia.stop() do
      :stopped -> :ok
      :ok -> :ok
      {:error, {:not_started, :mnesia}} -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp wait_for_named_process!(process_name) do
    case wait_for_named_process(process_name) do
      :ok -> :ok
      :timeout -> raise "timed out waiting for #{inspect(process_name)} to start"
    end
  end

  defp wait_for_named_process(process_name) do
    deadline_ms = System.monotonic_time(:millisecond) + @supervised_child_wait_ms
    wait_for_named_process(process_name, deadline_ms)
  end

  defp wait_for_named_process(process_name, deadline_ms) do
    case named_process(process_name) do
      pid when is_pid(pid) ->
        :ok

      _ ->
        if System.monotonic_time(:millisecond) >= deadline_ms do
          :timeout
        else
          Process.sleep(@supervised_child_retry_ms)
          wait_for_named_process(process_name, deadline_ms)
        end
    end
  end

  defp named_process(process_name) do
    case Process.whereis(process_name) do
      pid when is_pid(pid) ->
        case Process.info(pid, :status) do
          {:status, :exiting} -> nil
          nil -> nil
          _status -> pid
        end

      _ ->
        nil
    end
  end

  def stop_default_http_server do
    with supervisor when is_pid(supervisor) <- named_process(SymphonyElixir.Supervisor),
         {SymphonyElixir.HttpServer, pid, _type, _modules} when is_pid(pid) <- find_default_http_server(supervisor) do
      :ok = Supervisor.terminate_child(supervisor, SymphonyElixir.HttpServer)

      stop_process(pid)

      :ok
    else
      _ -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  # The app's Setup server checks the config after every reload, from a task of its own: a run that
  # reads the config while a test rewrites it would put the old file back in the cache. Tests that
  # need Setup start their own.
  def stop_default_setup do
    case named_process(SymphonyElixir.Supervisor) do
      supervisor when is_pid(supervisor) -> Supervisor.terminate_child(supervisor, SymphonyElixir.Setup)
      _ -> :ok
    end

    :ok
  catch
    :exit, _reason -> :ok
  end

  def stop_default_orchestrator do
    with supervisor when is_pid(supervisor) <- named_process(SymphonyElixir.Supervisor),
         {SymphonyElixir.Orchestrator, pid, _type, _modules} when is_pid(pid) <-
           find_default_orchestrator(supervisor) do
      :ok = Supervisor.terminate_child(supervisor, SymphonyElixir.Orchestrator)

      stop_process(pid)

      :ok
    else
      _ -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  # Agent tasks run under the shared TaskSupervisor and outlive the orchestrator that dispatched
  # them. Stop them before a test removes their workspaces, or one goes on to spawn a command there
  # and the port prints `spawn: Could not cd to ...`.
  def stop_orchestrator_agent_tasks do
    case Process.whereis(SymphonyElixir.TaskSupervisor) do
      nil ->
        :ok

      _pid ->
        SymphonyElixir.TaskSupervisor
        |> Task.Supervisor.children()
        |> Enum.filter(&orchestrator_task?/1)
        |> Enum.each(&await_or_stop_task/1)
    end
  end

  # Killing a task in the middle of `System.cmd` breaks the port's pipe, so let it finish first.
  defp await_or_stop_task(pid) do
    ref = Process.monitor(pid)

    receive do
      {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
    after
      5_000 ->
        Process.demonitor(ref, [:flush])
        stop_process(pid)
    end
  end

  # Work a test starts in the background outlives it: agent runs and an orchestrator's startup
  # workspace sweep run under the shared TaskSupervisor, and so do WorkspaceCleanup's removals.
  # Each reads the workflow, the workspace root and the run store as it gets to a step, so one left
  # running acts on the next test's: it runs that test's `after_create` hook, sweeps that test's
  # workspace root, or changes what that test dispatches. Every test starts with none left: they get a
  # moment to finish, then are stopped. WorkspaceCleanup stops first, so it starts no queued
  # removal meanwhile, and starts again empty.
  def stop_leftover_work do
    with supervisor when is_pid(supervisor) <- named_process(SymphonyElixir.TaskSupervisor),
         [_ | _] = tasks <- Task.Supervisor.children(supervisor) do
      cleanup_stopped? = stop_busy_workspace_cleanup()
      await_or_stop_tasks(tasks, System.monotonic_time(:millisecond) + @leftover_task_grace_ms)
      if cleanup_stopped?, do: :ok = restart_supervised_child(SymphonyElixir.WorkspaceCleanup)
    end

    :ok
  end

  defp stop_busy_workspace_cleanup do
    with pid when is_pid(pid) <- named_process(SymphonyElixir.WorkspaceCleanup),
         %{running: running, queue: queue} when map_size(running) > 0 or queue != [] <- :sys.get_state(pid) do
      Supervisor.terminate_child(SymphonyElixir.Supervisor, SymphonyElixir.WorkspaceCleanup) == :ok
    else
      _idle -> false
    end
  catch
    :exit, _reason -> false
  end

  defp await_or_stop_tasks(tasks, deadline_ms) do
    tasks
    |> Enum.map(&{&1, Process.monitor(&1)})
    |> Enum.each(fn {pid, ref} ->
      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
      after
        max(deadline_ms - System.monotonic_time(:millisecond), 0) ->
          Process.demonitor(ref, [:flush])
          stop_process(pid)
      end
    end)
  end

  defp orchestrator_task?(pid) do
    case Process.info(pid, :dictionary) do
      {:dictionary, dictionary} -> match?({SymphonyElixir.Orchestrator, _fun, _arity}, Keyword.get(dictionary, :"$initial_call"))
      nil -> false
    end
  end

  def stop_process(pid) when is_pid(pid) do
    if Process.alive?(pid) do
      ref = Process.monitor(pid)
      Process.unlink(pid)
      Process.exit(pid, :shutdown)

      receive do
        {:DOWN, ^ref, :process, ^pid, _reason} ->
          :ok
      after
        1_000 ->
          Process.exit(pid, :kill)

          receive do
            {:DOWN, ^ref, :process, ^pid, _reason} -> :ok
          after
            1_000 -> :ok
          end
      end
    else
      :ok
    end
  end

  def stop_process(_pid), do: :ok

  defp find_default_http_server(supervisor) do
    Enum.find(Supervisor.which_children(supervisor), fn
      {SymphonyElixir.HttpServer, _pid, _type, _modules} -> true
      _child -> false
    end)
  catch
    :exit, _reason -> nil
  end

  defp find_default_orchestrator(supervisor) do
    Enum.find(Supervisor.which_children(supervisor), fn
      {SymphonyElixir.Orchestrator, _pid, _type, _modules} -> true
      _child -> false
    end)
  catch
    :exit, _reason -> nil
  end

  # The pool is a permanent child of the app when the app started while a test's workflow had
  # verification on. Stopped directly, the app's supervisor restarts it, and each restart counts
  # towards that supervisor's limit (3 in 5 seconds): this runs twice a test, so two tests reach it,
  # and the supervisor then stops every child, the TaskSupervisor among them, under the next test.
  # Terminated through the supervisor, it is not restarted and counts nothing.
  def stop_verification_port_pool do
    case Process.whereis(SymphonyElixir.Verification.PortPool) do
      pid when is_pid(pid) -> stop_port_pool(pid)
      _ -> :ok
    end
  catch
    :exit, _reason -> :ok
  end

  defp stop_port_pool(pid) do
    with supervisor when is_pid(supervisor) <- named_process(SymphonyElixir.Supervisor),
         true <- Enum.any?(Supervisor.which_children(supervisor), &match?({SymphonyElixir.Verification.PortPool, ^pid, _type, _modules}, &1)) do
      _ = Supervisor.terminate_child(supervisor, SymphonyElixir.Verification.PortPool)
      :ok
    else
      _not_the_apps -> GenServer.stop(pid)
    end
  end

  # Every test runs on the memory ticket system, never Linear: a test of the Linear adapter opts into
  # `tracker_kind: "linear"` with an endpoint of its own on 127.0.0.1 (`SymphonyElixir.OutboundGuard`).
  @default_tracker_kind "memory"

  defp workflow_content(overrides) do
    config =
      Keyword.merge(
        [
          tracker_kind: @default_tracker_kind,
          tracker_endpoint: nil,
          tracker_api_token: nil,
          tracker_project_slug: "project",
          tracker_team: nil,
          tracker_labels: [],
          tracker_assignee: nil,
          tracker_terminal_states: ["Closed", "Cancelled", "Canceled", "Duplicate", "Done"],
          tracker_phase_names: nil,
          tickets: nil,
          poll_interval_ms: 30_000,
          poller: nil,
          watchdog: nil,
          workspace_root: Path.join(System.tmp_dir!(), "symphony_workspaces"),
          workspace_strategy: "clone",
          workspace_repo: nil,
          workspace_fetch_before_dispatch: true,
          workspace_git_network_timeout_ms: nil,
          workspace_attachments: nil,
          workspace_sandbox: nil,
          workspace_lifecycle: nil,
          worker_ssh_hosts: [],
          worker_max_concurrent_agents_per_host: nil,
          github: nil,
          max_concurrent_agents: 10,
          max_turns: 20,
          max_retry_backoff_ms: 300_000,
          max_consecutive_identical_tool_failures: 5,
          max_tokens_per_issue: nil,
          max_tokens_per_day: nil,
          agent_kind: "codex",
          agent_command: "codex app-server",
          agent_approval_policy: %{reject: %{sandbox_approval: true, rules: true, mcp_elicitations: true}},
          agent_include_project_guides: true,
          agent_project_guide_files: nil,
          agent_codex_stdio_soft_limit_bytes: nil,
          agent_thread_sandbox: "workspace-write",
          agent_turn_sandbox_policy: nil,
          agent_mcp: nil,
          agent_network_access: nil,
          agent_sandbox_runtime: nil,
          agent_turn_timeout_ms: 3_600_000,
          agent_read_timeout_ms: 30_000,
          agent_stall_timeout_ms: 300_000,
          agent_command_timeout_ms: 600_000,
          agent_mcp_tool_timeout_ms: nil,
          hook_after_create: nil,
          hook_before_run: nil,
          hook_after_run: nil,
          hook_before_remove: nil,
          hook_timeout_ms: 60_000,
          hook_after_create_timeout_ms: nil,
          prompts: nil,
          observability_enabled: true,
          observability_refresh_ms: 1_000,
          observability_render_interval_ms: 16,
          observability_snapshot_publish_ms: 500,
          observability_transcript_buffer_size: 200,
          pr_review_mode: "tracker",
          pr_review_cooldown_minutes: nil,
          pr_review_stale_days: nil,
          pr_review_ignored_users: nil,
          pr_review_auto_reply: nil,
          pr_review_auto_request_review: nil,
          pr_review_auto_merge: nil,
          ci: nil,
          verification: nil,
          server_port: nil,
          server_host: nil,
          quality_gate: %{enabled: false},
          learnings: nil,
          review_agent: nil,
          auto_review: nil,
          dependencies: nil,
          notifications: nil,
          repos: nil,
          prompt: @workflow_prompt
        ],
        overrides
      )

    tracker_kind = Keyword.get(config, :tracker_kind)
    tracker_endpoint = Keyword.get(config, :tracker_endpoint)
    tracker_memory_issues_file = Keyword.get(config, :tracker_memory_issues_file)
    tracker_api_token = Keyword.get(config, :tracker_api_token)
    tracker_project_slug = Keyword.get(config, :tracker_project_slug)
    tracker_team = Keyword.get(config, :tracker_team)
    tracker_labels = Keyword.get(config, :tracker_labels)
    tracker_assignee = Keyword.get(config, :tracker_assignee)
    tracker_terminal_states = Keyword.get(config, :tracker_terminal_states)
    tracker_phase_names = Keyword.get(config, :tracker_phase_names)
    tickets = Keyword.get(config, :tickets)
    poll_interval_ms = Keyword.get(config, :poll_interval_ms)
    poller = Keyword.get(config, :poller)
    watchdog = Keyword.get(config, :watchdog)
    workspace_root = Keyword.get(config, :workspace_root)
    workspace_strategy = Keyword.get(config, :workspace_strategy)
    workspace_repo = Keyword.get(config, :workspace_repo)
    workspace_fetch_before_dispatch = Keyword.get(config, :workspace_fetch_before_dispatch)
    workspace_attachments = Keyword.get(config, :workspace_attachments)
    workspace_sandbox = Keyword.get(config, :workspace_sandbox)
    workspace_lifecycle = Keyword.get(config, :workspace_lifecycle)
    worker_ssh_hosts = Keyword.get(config, :worker_ssh_hosts)
    worker_max_concurrent_agents_per_host = Keyword.get(config, :worker_max_concurrent_agents_per_host)
    github = Keyword.get(config, :github)
    max_concurrent_agents = Keyword.get(config, :max_concurrent_agents)
    max_turns = Keyword.get(config, :max_turns)
    max_retry_backoff_ms = Keyword.get(config, :max_retry_backoff_ms)
    max_consecutive_identical_tool_failures = Keyword.get(config, :max_consecutive_identical_tool_failures)
    max_tokens_per_issue = Keyword.get(config, :max_tokens_per_issue)
    max_tokens_per_day = Keyword.get(config, :max_tokens_per_day)
    agent_kind = Keyword.get(config, :agent_kind)
    agent_command = Keyword.get(config, :agent_command)
    agent_approval_policy = Keyword.get(config, :agent_approval_policy)
    agent_include_project_guides = Keyword.get(config, :agent_include_project_guides)
    agent_project_guide_files = Keyword.get(config, :agent_project_guide_files)
    agent_codex_stdio_soft_limit_bytes = Keyword.get(config, :agent_codex_stdio_soft_limit_bytes)
    agent_thread_sandbox = Keyword.get(config, :agent_thread_sandbox)
    agent_turn_sandbox_policy = Keyword.get(config, :agent_turn_sandbox_policy)
    agent_network_access = Keyword.get(config, :agent_network_access)
    agent_sandbox_runtime = Keyword.get(config, :agent_sandbox_runtime)
    agent_turn_timeout_ms = Keyword.get(config, :agent_turn_timeout_ms)
    agent_read_timeout_ms = Keyword.get(config, :agent_read_timeout_ms)
    agent_stall_timeout_ms = Keyword.get(config, :agent_stall_timeout_ms)
    agent_command_timeout_ms = Keyword.get(config, :agent_command_timeout_ms)
    prompts = Keyword.get(config, :prompts)
    observability_enabled = Keyword.get(config, :observability_enabled)
    observability_refresh_ms = Keyword.get(config, :observability_refresh_ms)
    observability_render_interval_ms = Keyword.get(config, :observability_render_interval_ms)
    observability_snapshot_publish_ms = Keyword.get(config, :observability_snapshot_publish_ms)
    observability_transcript_buffer_size = Keyword.get(config, :observability_transcript_buffer_size)
    pr_review_mode = Keyword.get(config, :pr_review_mode)
    pr_review_cooldown_minutes = Keyword.get(config, :pr_review_cooldown_minutes)
    pr_review_stale_days = Keyword.get(config, :pr_review_stale_days)
    pr_review_ignored_users = Keyword.get(config, :pr_review_ignored_users)
    pr_review_auto_reply = Keyword.get(config, :pr_review_auto_reply)
    pr_review_auto_request_review = Keyword.get(config, :pr_review_auto_request_review)
    pr_review_auto_merge = Keyword.get(config, :pr_review_auto_merge)
    ci = Keyword.get(config, :ci)
    verification = Keyword.get(config, :verification)
    server_port = Keyword.get(config, :server_port)
    server_host = Keyword.get(config, :server_host)
    quality_gate = Keyword.get(config, :quality_gate)
    learnings = Keyword.get(config, :learnings)
    review_agent = Keyword.get(config, :review_agent)
    auto_review = Keyword.get(config, :auto_review)
    dependencies = Keyword.get(config, :dependencies)
    notifications = Keyword.get(config, :notifications)
    repos = Keyword.get(config, :repos)
    prompt = Keyword.get(config, :prompt)

    sections =
      [
        "---",
        issues_yaml(%{
          kind: tracker_kind,
          endpoint: tracker_endpoint,
          memory_issues_file: tracker_memory_issues_file,
          api_token: tracker_api_token,
          project_slug: tracker_project_slug,
          team: tracker_team,
          labels: tracker_labels,
          assignee: tracker_assignee,
          terminal_states: tracker_terminal_states,
          phase_names: tracker_phase_names,
          interval_ms: poll_interval_ms
        }),
        poller && "poller: #{yaml_value(poller)}",
        tickets && "tickets: #{yaml_value(tickets)}",
        watchdog_yaml(watchdog),
        workspaces_yaml(
          workspace_root,
          workspace_strategy,
          workspace_repo,
          workspace_fetch_before_dispatch,
          Keyword.get(config, :workspace_git_network_timeout_ms),
          workspace_attachments,
          workspace_lifecycle
        ),
        worker_yaml(worker_ssh_hosts, worker_max_concurrent_agents_per_host),
        github && "github: #{yaml_value(github)}",
        agent_yaml(%{
          kind: agent_kind,
          command: agent_command,
          small_model: Keyword.get(config, :agent_small_model),
          code_review: section_run(review_agent, agent_kind),
          qa: section_run(auto_review, agent_kind),
          max_concurrent_agents: max_concurrent_agents,
          max_turns: max_turns,
          max_retry_backoff_ms: max_retry_backoff_ms,
          max_consecutive_identical_tool_failures: max_consecutive_identical_tool_failures,
          max_tokens_per_issue: max_tokens_per_issue,
          max_tokens_per_day: max_tokens_per_day,
          turn_timeout_ms: agent_turn_timeout_ms,
          read_timeout_ms: agent_read_timeout_ms,
          stall_timeout_ms: agent_stall_timeout_ms,
          command_timeout_ms: agent_command_timeout_ms,
          mcp_tool_timeout_ms: Keyword.get(config, :agent_mcp_tool_timeout_ms),
          include_project_guides: agent_include_project_guides,
          project_guide_files: agent_project_guide_files,
          codex_stdio_soft_limit_bytes: agent_codex_stdio_soft_limit_bytes,
          approval_policy: agent_approval_policy,
          thread_sandbox: agent_thread_sandbox,
          turn_sandbox_policy: agent_turn_sandbox_policy,
          workspace_sandbox: workspace_sandbox,
          network_access: agent_network_access,
          sandbox_runtime: agent_sandbox_runtime,
          mcp: Keyword.get(config, :agent_mcp),
          usage_limit: Keyword.get(config, :agent_usage_limit),
          providers: Keyword.get(config, :execution_providers)
        }),
        runs_yaml(%{
          kind: agent_kind,
          command: agent_command,
          model: Keyword.get(config, :agent_model),
          effort: Keyword.get(config, :agent_effort),
          provider: Keyword.get(config, :agent_provider),
          run_profiles: Keyword.get(config, :agent_run_profiles),
          code_review: section_run(review_agent, agent_kind),
          qa: section_run(auto_review, agent_kind)
        }),
        hooks_yaml(config),
        prompts_yaml(prompts),
        dashboard_yaml(
          observability_enabled,
          observability_refresh_ms,
          observability_render_interval_ms,
          observability_snapshot_publish_ms,
          observability_transcript_buffer_size,
          server_port,
          server_host
        ),
        pull_requests_yaml(
          pr_review_mode,
          [
            cooldown_minutes: pr_review_cooldown_minutes,
            stale_days: pr_review_stale_days,
            ignored_users: pr_review_ignored_users,
            auto_reply: pr_review_auto_reply,
            auto_request_review: pr_review_auto_request_review,
            auto_merge: pr_review_auto_merge
          ],
          ci,
          learnings
        ),
        verification_yaml(verification),
        quality_gate_yaml(quality_gate),
        review_agent_yaml(review_agent),
        auto_review && "auto_review: #{yaml_value(without_run_keys(auto_review))}",
        dependencies && "dependency_audit: #{yaml_value(dependencies)}",
        notifications_yaml(notifications),
        repos && "repositories: #{yaml_value(normalize_test_repositories(repos))}",
        "---",
        prompt
      ]
      |> Enum.reject(&(&1 in [nil, ""]))

    Enum.join(sections, "\n") <> "\n"
  end

  defp yaml_value(value) when is_binary(value) do
    escaped =
      value
      |> String.replace("\\", "\\\\")
      |> String.replace("\"", "\\\"")
      |> String.replace("\n", "\\n")

    "\"" <> escaped <> "\""
  end

  defp yaml_value(value) when is_integer(value), do: to_string(value)
  defp yaml_value(value) when is_float(value), do: Float.to_string(value)
  defp yaml_value(true), do: "true"
  defp yaml_value(false), do: "false"
  defp yaml_value(nil), do: "null"

  defp yaml_value(values) when is_list(values) do
    "[" <> Enum.map_join(values, ", ", &yaml_value/1) <> "]"
  end

  defp yaml_value(values) when is_map(values) do
    "{" <>
      Enum.map_join(values, ", ", fn {key, value} ->
        "#{yaml_value(to_string(key))}: #{yaml_value(value)}"
      end) <> "}"
  end

  defp yaml_value(value), do: yaml_value(to_string(value))

  defp hooks_yaml(config) do
    after_create_timeout_ms = Keyword.get(config, :hook_after_create_timeout_ms)

    [
      "hooks:",
      "  timeout_ms: #{yaml_value(Keyword.get(config, :hook_timeout_ms))}",
      after_create_timeout_ms && "  after_create_timeout_ms: #{yaml_value(after_create_timeout_ms)}",
      hook_entry("after_create", Keyword.get(config, :hook_after_create)),
      hook_entry("before_run", Keyword.get(config, :hook_before_run)),
      hook_entry("after_run", Keyword.get(config, :hook_after_run)),
      hook_entry("before_remove", Keyword.get(config, :hook_before_remove))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp phase_names_yaml(nil), do: nil
  defp phase_names_yaml(names), do: Enum.map_join(names, "\n", fn {phase, name} -> "    #{phase}: #{yaml_value(name)}" end)

  defp issues_yaml(config) do
    [
      "issues:",
      "  provider: #{yaml_value(config.kind)}",
      "  poll_interval_ms: #{yaml_value(config.interval_ms)}",
      "  linear:",
      "    endpoint: #{yaml_value(config.endpoint)}",
      "    api_key: #{yaml_value(config.api_token)}",
      "    assignee: #{yaml_value(config.assignee)}",
      "    scope:",
      "      project_slug: #{yaml_value(config.project_slug)}",
      "      team: #{yaml_value(config.team)}",
      "      labels: #{yaml_value(config.labels)}",
      config.memory_issues_file && "  memory:\n    issues_file: #{yaml_value(config.memory_issues_file)}",
      "  states:",
      "    terminal: #{yaml_value(config.terminal_states)}",
      phase_names_yaml(config.phase_names)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp workspaces_yaml(root, strategy, repo, fetch_before_dispatch, git_network_timeout_ms, attachments, lifecycle) do
    [
      "workspaces:",
      "  root: #{yaml_value(root)}",
      "  strategy: #{yaml_value(strategy)}",
      "  repo: #{yaml_value(repo)}",
      "  fetch_before_dispatch: #{yaml_value(fetch_before_dispatch)}",
      optional_yaml_line("  git_network_timeout_ms", git_network_timeout_ms),
      attachments && "  attachments: #{yaml_value(attachments)}",
      lifecycle && "  cleanup: #{yaml_value(normalize_workspace_cleanup(lifecycle))}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join("\n")
  end

  defp normalize_workspace_cleanup(lifecycle) do
    lifecycle = map_from(lifecycle)

    %{}
    |> maybe_put(:enabled, lifecycle_value(lifecycle, :age_gc_enabled, :enabled))
    |> maybe_put(:max_age_days, Map.get(lifecycle, :max_age_days))
    |> maybe_put(:interval_ms, lifecycle_value(lifecycle, :gc_interval_ms, :interval_ms))
    |> maybe_put(:min_free_bytes, Map.get(lifecycle, :min_free_bytes))
    |> maybe_put(:orphan_action, Map.get(lifecycle, :orphan_action))
    |> maybe_put(:trash_dir, Map.get(lifecycle, :trash_dir))
  end

  defp lifecycle_value(lifecycle, primary_key, fallback_key) do
    cond do
      Map.has_key?(lifecycle, primary_key) -> Map.get(lifecycle, primary_key)
      Map.has_key?(lifecycle, fallback_key) -> Map.get(lifecycle, fallback_key)
      true -> nil
    end
  end

  defp worker_yaml(ssh_hosts, max_concurrent_agents_per_host)
       when ssh_hosts in [nil, []] and is_nil(max_concurrent_agents_per_host),
       do: nil

  defp worker_yaml(ssh_hosts, max_concurrent_agents_per_host) do
    [
      "workers:",
      ssh_hosts not in [nil, []] && "  ssh_hosts: #{yaml_value(ssh_hosts)}",
      !is_nil(max_concurrent_agents_per_host) &&
        "  max_concurrent_agents_per_host: #{yaml_value(max_concurrent_agents_per_host)}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join("\n")
  end

  @test_models %{"claude" => "claude-test", "codex" => "gpt-test", "opencode" => "opencode-test"}
  @test_providers %{"claude" => "anthropic", "codex" => "openai", "opencode" => "opencode-go"}
  @test_small_model "small-test"

  # The `execution.harnesses` map: the run's harness with its command, and a small model for
  # every provider a harness that calls one can reach.
  defp test_harnesses(config) do
    [config.kind, get_in(config, [:code_review, :harness]), get_in(config, [:qa, :harness])]
    |> Enum.reject(&is_nil/1)
    |> Enum.uniq()
    |> Map.new(fn harness ->
      command = if harness == config.kind, do: config.command
      small_model? = SymphonyElixir.Harnesses.small_model?(harness)
      small_model = if small_model?, do: test_small_models(harness, config.small_model)
      {harness, %{} |> maybe_put(:command, command) |> maybe_put(:small_model, small_model)}
    end)
  end

  defp test_small_models(harness, small_model) do
    Map.new(SymphonyElixir.Harnesses.providers(harness), &{&1, small_model || @test_small_model})
  end

  # The `runs:` section: `default` from the harness, provider, model and effort options, and
  # the run kinds from `run_profiles`, Code Review's reviewer and the QA agent.
  defp runs_yaml(config) do
    default =
      %{harness: config.kind, provider: config.provider || @test_providers[config.kind], model: config.model || @test_models[config.kind]}
      |> maybe_put(:effort, config.effort)

    runs =
      (config.run_profiles || %{})
      |> Map.new(fn {kind, entry} -> {to_string(kind), entry} end)
      |> merge_run("code_review", config.code_review)
      |> merge_run("qa", config.qa)
      |> Map.put("default", default)

    "runs: #{yaml_value(runs)}"
  end

  defp merge_run(runs, _kind, nil), do: runs
  defp merge_run(runs, _kind, entry) when map_size(entry) == 0, do: runs
  defp merge_run(runs, kind, entry), do: Map.update(runs, kind, entry, &Map.merge(map_from(&1), entry))

  # A section's own run settings (`kind`, `command`, `model`, `effort`), as its `runs:` entry.
  # A harness other than the default one brings its test provider and model with it.
  defp section_run(nil, _default_harness), do: nil

  defp section_run(section, default_harness) do
    section = map_from(section)
    harness = Enum.find_value([:kind, "kind", :runtime, "runtime"], &Map.get(section, &1))

    %{}
    |> maybe_put(:harness, harness)
    |> maybe_put(:command, Map.get(section, :command) || Map.get(section, "command"))
    |> maybe_put(:model, Map.get(section, :model) || Map.get(section, "model"))
    |> maybe_put(:effort, Map.get(section, :effort) || Map.get(section, "effort"))
    |> other_harness_defaults(harness, default_harness)
  end

  defp other_harness_defaults(entry, harness, default_harness) when harness in [nil, default_harness], do: entry

  defp other_harness_defaults(entry, harness, _default_harness) do
    entry |> Map.put_new(:provider, @test_providers[harness]) |> Map.put_new(:model, @test_models[harness])
  end

  @section_run_keys [:kind, :runtime, :command, :model, :effort, "kind", "runtime", "command", "model", "effort"]
  defp without_run_keys(nil), do: nil
  defp without_run_keys(section), do: section |> map_from() |> Map.drop(@section_run_keys)

  defp agent_yaml(config) do
    filesystem = normalize_agent_filesystem(config.thread_sandbox, config.turn_sandbox_policy, config.workspace_sandbox)
    outer_sandbox = normalize_outer_sandbox(config.sandbox_runtime)

    [
      "execution:",
      "  harnesses: #{yaml_value(test_harnesses(config))}",
      "  concurrency:",
      "    max_total: #{yaml_value(config.max_concurrent_agents)}",
      "  limits:",
      "    max_turns: #{yaml_value(config.max_turns)}",
      "    retry_backoff_max_ms: #{yaml_value(config.max_retry_backoff_ms)}",
      "    max_consecutive_identical_tool_failures: #{yaml_value(config.max_consecutive_identical_tool_failures)}",
      "    tokens_per_issue: #{yaml_value(config.max_tokens_per_issue)}",
      "    tokens_per_day: #{yaml_value(config.max_tokens_per_day)}",
      "  timeouts:",
      "    turn_ms: #{yaml_value(config.turn_timeout_ms)}",
      "    read_ms: #{yaml_value(config.read_timeout_ms)}",
      "    stall_ms: #{yaml_value(config.stall_timeout_ms)}",
      "    command_ms: #{yaml_value(config.command_timeout_ms)}",
      optional_yaml_line("    mcp_tool_ms", config.mcp_tool_timeout_ms),
      "  prompts:",
      "    include_project_guides: #{yaml_value(config.include_project_guides)}",
      "    project_guide_files: #{yaml_value(config.project_guide_files)}",
      config.codex_stdio_soft_limit_bytes &&
        "    codex_stdio_soft_limit_bytes: #{yaml_value(config.codex_stdio_soft_limit_bytes)}",
      "  permissions:",
      "    approval_policy: #{yaml_value(config.approval_policy)}",
      "    filesystem: #{yaml_value(filesystem)}",
      config.network_access && "    network: #{yaml_value(config.network_access)}",
      outer_sandbox && "    outer_sandbox: #{yaml_value(outer_sandbox)}",
      config.mcp && "  mcp: #{yaml_value(config.mcp)}",
      config.usage_limit && "  usage_limit: #{yaml_value(config.usage_limit)}",
      config.providers && "  providers: #{yaml_value(config.providers)}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join("\n")
  end

  defp optional_yaml_line(_key, nil), do: nil
  defp optional_yaml_line(key, value), do: "#{key}: #{yaml_value(value)}"

  defp normalize_agent_filesystem(thread_sandbox, turn_sandbox_policy, workspace_sandbox) do
    workspace_sandbox = if is_nil(workspace_sandbox), do: %{}, else: map_from(workspace_sandbox)

    %{}
    |> maybe_put(:sandbox, thread_sandbox)
    |> maybe_put(:turn_policy, turn_sandbox_policy)
    |> maybe_put(:allow_read_paths, Map.get(workspace_sandbox, :allow_read_paths))
    |> maybe_put(:allow_write_paths, Map.get(workspace_sandbox, :allow_write_paths))
  end

  defp normalize_outer_sandbox(nil), do: nil

  defp normalize_outer_sandbox(sandbox_runtime) do
    sandbox_runtime = map_from(sandbox_runtime)

    %{}
    |> maybe_put(:kind, Map.get(sandbox_runtime, :kind) || Map.get(sandbox_runtime, :runtime))
    |> maybe_put(:command, Map.get(sandbox_runtime, :command))
    |> maybe_put(:enable_weaker_network_isolation, Map.get(sandbox_runtime, :enable_weaker_network_isolation))
  end

  @dispatch_loop_keys [
    :dispatch_loop_runs,
    :dispatch_loop_window_ms,
    :dispatch_loop_long_runs,
    :dispatch_loop_long_window_ms
  ]

  defp watchdog_yaml(nil), do: nil

  defp watchdog_yaml(opts) when is_list(opts) or is_map(opts) do
    config = Map.new(opts)

    [
      "watchdog:",
      "  enabled: #{yaml_value(Map.get(config, :enabled))}",
      "  tick_interval_ms: #{yaml_value(Map.get(config, :tick_interval_ms))}",
      "  no_progress_threshold_ms: #{yaml_value(Map.get(config, :no_progress_threshold_ms))}",
      if(Map.has_key?(config, :stray_process_cpu_minutes),
        do: "  stray_process_cpu_minutes: #{yaml_value(config.stray_process_cpu_minutes)}"
      ),
      if(Map.has_key?(config, :pending_tool_report_after_ms),
        do: "  pending_tool_report_after_ms: #{yaml_value(config.pending_tool_report_after_ms)}"
      )
    ]
    |> Enum.concat(
      for {key, value} <- Map.take(config, @dispatch_loop_keys),
          do: "  #{key}: #{yaml_value(value)}"
    )
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp dashboard_yaml(enabled, refresh_ms, render_interval_ms, snapshot_publish_ms, transcript_buffer_size, port, host) do
    [
      "dashboard:",
      "  enabled: #{yaml_value(enabled)}",
      "  refresh_ms: #{yaml_value(refresh_ms)}",
      "  render_interval_ms: #{yaml_value(render_interval_ms)}",
      "  snapshot_publish_ms: #{yaml_value(snapshot_publish_ms)}",
      "  transcript_buffer_size: #{yaml_value(transcript_buffer_size)}",
      port && "  port: #{yaml_value(port)}",
      host && "  host: #{yaml_value(host)}"
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp pull_requests_yaml(mode, review, ci, learnings) do
    ci = if is_nil(ci), do: %{}, else: map_from(ci)
    enabled = pull_requests_enabled_value(mode)

    [
      "pull_requests:",
      "  enabled: #{yaml_value(enabled)}",
      "  poll_interval_ms: #{yaml_value(Map.get(ci, :poll_interval_ms))}",
      "  auto_merge: #{yaml_value(review[:auto_merge])}",
      "  review_comments:",
      "    rework_delay_minutes: #{yaml_value(review[:cooldown_minutes])}",
      "    stale_after_days: #{yaml_value(review[:stale_days])}",
      "    ignored_reviewers: #{yaml_value(review[:ignored_users])}",
      "    reply_after_addressing: #{yaml_value(review[:auto_reply])}",
      "    request_review_after_push: #{yaml_value(review[:auto_request_review])}",
      checks_yaml(ci),
      learnings && "  learnings: #{yaml_value(learnings)}"
    ]
    |> Enum.reject(&(&1 in [nil, false]))
    |> Enum.join("\n")
  end

  defp pull_requests_enabled_value("polling"), do: true
  defp pull_requests_enabled_value("tracker"), do: false
  defp pull_requests_enabled_value(nil), do: nil
  defp pull_requests_enabled_value(value), do: value

  defp checks_yaml(ci) when map_size(ci) == 0, do: nil

  defp checks_yaml(ci) do
    [
      "  checks:",
      "    enabled: #{yaml_value(Map.get(ci, :enabled))}",
      "    log_excerpt_lines: #{yaml_value(Map.get(ci, :log_excerpt_lines))}",
      "    retry_failed_once: #{yaml_value(Map.get(ci, :flaky_retry))}",
      "    max_fix_attempts: #{yaml_value(Map.get(ci, :max_retries))}",
      "    landing_wait_timeout_ms: #{yaml_value(Map.get(ci, :merging_wait_timeout_ms))}"
    ]
    |> Enum.join("\n")
  end

  defp normalize_test_repositories(repos) do
    Enum.map(repos, &normalize_test_repository/1)
  end

  defp normalize_test_repository(repo) when is_list(repo) or is_map(repo) do
    repo = map_from(repo)
    route = normalize_test_repository_route(repo)
    workspace = Map.get(repo, :workspace) || Map.get(repo, "workspace")

    %{}
    |> maybe_put(:key, Map.get(repo, :key) || Map.get(repo, "key") || Map.get(repo, :name) || Map.get(repo, "name"))
    |> maybe_put(:workflow, normalize_test_repository_workflow(repo))
    |> maybe_put(:workflow_source, repo_field(repo, :workflow_source))
    |> maybe_put(:base_branch, repo_field(repo, :base_branch))
    |> maybe_put(:default, repo_field(repo, :default))
    |> maybe_put(:route, route)
    |> maybe_put(:workspace, workspace)
    |> maybe_put(:runs, repo_runs(repo_field(repo, :agent)))
    |> maybe_put(:acceptance_gate, repo_field(repo, :acceptance_gate))
    |> maybe_put(:manual_review, repo_field(repo, :manual_review))
    |> maybe_put(:internet_access, repo_field(repo, :internet_access))
    |> maybe_put(:browser_downloads, repo_field(repo, :browser_downloads))
    |> maybe_put(:prefix, repo_field(repo, :prefix))
  end

  # A repository's `agent` option (`model`, `effort`, `provider`, `run_profiles`) as its `runs:`.
  defp repo_runs(nil), do: nil

  defp repo_runs(agent) do
    agent = Map.new(map_from(agent), fn {key, value} -> {to_string(key), value} end)
    default = Map.take(agent, ["model", "effort", "provider"])

    (agent["run_profiles"] || %{})
    |> Map.new(fn {kind, entry} -> {to_string(kind), entry} end)
    |> maybe_put("default", default)
  end

  defp repo_field(repo, key), do: Map.get(repo, key) || Map.get(repo, Atom.to_string(key))

  defp normalize_test_repository_route(repo) do
    %{}
    |> maybe_put(:team, Map.get(repo, :team) || Map.get(repo, "team"))
    |> maybe_put(:projects, Map.get(repo, :projects) || Map.get(repo, "projects"))
    |> maybe_put(:labels, Map.get(repo, :labels) || Map.get(repo, "labels"))
    |> maybe_put(:assignee, Map.get(repo, :assignee) || Map.get(repo, "assignee"))
  end

  defp normalize_test_repository_workflow(repo) do
    workflow = Map.get(repo, :workflow) || Map.get(repo, "workflow")
    path = Map.get(repo, :path) || Map.get(repo, "path")

    cond do
      is_nil(workflow) -> nil
      is_nil(path) -> workflow
      Path.type(workflow) == :absolute -> workflow
      true -> Path.join(path, workflow)
    end
  end

  defp verification_yaml(nil), do: nil

  defp verification_yaml(opts) when is_list(opts) or is_map(opts) do
    config = map_from(opts)
    port_allocation = map_from(Map.get(config, :port_allocation) || %{})
    dev_server = map_from(Map.get(config, :dev_server) || %{})

    fields =
      [
        kv("enabled", Map.get(config, :enabled)),
        nested_yaml("port_allocation", [
          kv("range", Map.get(port_allocation, :range))
        ]),
        nested_yaml("dev_server", [
          kv("build_cmd", Map.get(dev_server, :build_cmd)),
          kv("start_cmd", Map.get(dev_server, :start_cmd)),
          kv("health_check_url", Map.get(dev_server, :health_check_url)),
          kv("health_timeout_ms", Map.get(dev_server, :health_timeout_ms)),
          kv("stop_signal", Map.get(dev_server, :stop_signal)),
          kv("stop_timeout_ms", Map.get(dev_server, :stop_timeout_ms))
        ])
      ]
      |> Enum.reject(&is_nil/1)

    case fields do
      [] -> nil
      lines -> Enum.join(["verification:" | lines], "\n")
    end
  end

  defp nested_yaml(name, fields) do
    fields = Enum.reject(fields, &is_nil/1)

    case fields do
      [] -> nil
      lines -> Enum.join(["  #{name}:" | Enum.map(lines, &"  #{&1}")], "\n")
    end
  end

  defp quality_gate_yaml(nil), do: nil

  defp quality_gate_yaml(opts) when is_list(opts) or is_map(opts) do
    config = map_from(opts)

    fields =
      [
        kv("enabled", Map.get(config, :enabled)),
        kv("provider", Map.get(config, :provider)),
        kv("model", Map.get(config, :model)),
        kv("pass_threshold", Map.get(config, :pass_threshold)),
        kv("clarification_floor", Map.get(config, :clarification_floor)),
        kv("max_clarification_rounds", Map.get(config, :max_clarification_rounds)),
        kv("on_error", Map.get(config, :on_error))
      ]
      |> Enum.reject(&is_nil/1)

    case fields do
      [] -> nil
      lines -> Enum.join(["issue_gate:" | lines], "\n")
    end
  end

  defp review_agent_yaml(nil), do: nil

  defp review_agent_yaml(opts) when is_list(opts) or is_map(opts) do
    config = map_from(opts)

    fields =
      [
        kv("enabled", Map.get(config, :enabled))
      ]
      |> Enum.reject(&is_nil/1)

    case fields do
      [] -> nil
      lines -> Enum.join(["code_review:" | lines], "\n")
    end
  end

  defp notifications_yaml(nil), do: nil

  defp notifications_yaml(opts) when is_list(opts) or is_map(opts) do
    config = map_from(opts)

    fields =
      [
        kv("enabled", Map.get(config, :enabled)),
        kv("redact_titles", Map.get(config, :redact_titles)),
        notification_channels_yaml(Map.get(config, :channels))
      ]
      |> Enum.reject(&is_nil/1)

    case fields do
      [] -> nil
      lines -> Enum.join(["notifications:" | lines], "\n")
    end
  end

  defp notification_channels_yaml(nil), do: nil
  defp notification_channels_yaml([]), do: "  channels: []"

  defp notification_channels_yaml(channels) when is_list(channels) do
    channel_lines =
      channels
      |> Enum.map(&notification_channel_yaml/1)
      |> Enum.reject(&is_nil/1)

    if channel_lines == [] do
      nil
    else
      Enum.join(["  channels:" | channel_lines], "\n")
    end
  end

  defp notification_channels_yaml(_channels), do: nil

  defp notification_channel_yaml(channel) when is_list(channel) or is_map(channel) do
    channel = map_from(channel)

    [
      "    - kind: #{yaml_value(Map.get(channel, :kind))}",
      notification_channel_entry("webhook_url", Map.get(channel, :webhook_url)),
      notification_channel_entry("url", Map.get(channel, :url)),
      notification_channel_entry("events", Map.get(channel, :events)),
      notification_headers_yaml(Map.get(channel, :headers))
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n")
  end

  defp notification_channel_yaml(_channel), do: nil

  defp notification_channel_entry(_name, nil), do: nil
  defp notification_channel_entry(name, value), do: "      #{name}: #{yaml_value(value)}"

  defp notification_headers_yaml(nil), do: nil
  defp notification_headers_yaml(headers) when headers == %{}, do: nil

  defp notification_headers_yaml(headers) when is_map(headers) do
    entries =
      Enum.map_join(headers, "\n", fn {key, value} -> "        #{key}: #{yaml_value(value)}" end)

    "      headers:\n" <> entries
  end

  defp notification_headers_yaml(_headers), do: nil

  defp prompts_yaml(nil), do: nil
  defp prompts_yaml(prompts), do: "prompts: #{yaml_value(prompts)}"

  defp map_from(opts) when is_list(opts), do: Enum.into(opts, %{})
  defp map_from(opts) when is_map(opts), do: opts

  defp maybe_put(map, _key, nil), do: map
  defp maybe_put(map, _key, %{} = value) when map_size(value) == 0, do: map
  defp maybe_put(map, key, value), do: Map.put(map, key, value)

  defp kv(_name, nil), do: nil
  defp kv(name, value), do: "  #{name}: #{yaml_value(value)}"

  defp hook_entry(_name, nil), do: nil

  defp hook_entry(name, command) when is_binary(command) do
    indented =
      command
      |> String.split("\n")
      |> Enum.map_join("\n", &("    " <> &1))

    "  #{name}: |\n#{indented}"
  end
end

defmodule SymphonyElixir.TestSupport.ProofSteps do
  @moduledoc """
  Walkthrough steps with proofs, written as a test reads best: `1. Do it. Proved by: <spec>` lines,
  where `<spec>` is `QA` or a test (`<check> › <test>`, the older form, is read as the test, as
  `SymphonyElixir.Walkthrough.proof_test/1` reads it). Symphony reads a step's proof from the
  ticket's `evidence` events only (`SymphonyElixir.Walkthrough.proof_steps/1`); the QA prompt takes
  steps of this shape, and these tests build them from text.
  """

  alias SymphonyElixir.Walkthrough

  @spec steps(String.t()) :: [Walkthrough.step()]
  def steps(text) do
    for step <- Walkthrough.steps(text) do
      case Regex.run(~r/\A(.*)\s*Proved by:\s*(.*?)\.?\s*\z/su, step.text) do
        [_all, rest, spec] -> %{step | text: String.trim(rest), proof: proof(spec |> String.replace("`", "") |> String.replace(~r/\s+/, " ") |> String.trim())}
        nil -> step
      end
    end
  end

  defp proof(spec) do
    if spec == "" or Regex.match?(~r/^qa(?:$|\s*[(:,;]|\s+[-–—]\s)/iu, spec),
      do: %{by: :qa},
      else: %{by: :test, test: Walkthrough.proof_test(spec)}
  end
end

defmodule SymphonyElixir.TestSupport.JobLogs do
  @moduledoc """
  A job log shaped like run 46831620106's `release gate / mac checks (app)` job: step 7, `Test the desktop
  lock`, fails after 13 s with a few lines ending in its failure line, and the steps that run after
  it (an installer with progress bars, the build-store prune) print well over 400 lines. The steps
  before and after it share its first and last second, as GitHub's second-precision step times let
  them.
  """

  @day "2026-12-02T"
  @failure "FAIL: DesktopLockTests.testLockIsTaken failed: the desktop lock was not taken within 10 s"

  @doc "The failed step's failure line."
  @spec failure() :: String.t()
  def failure, do: @failure

  @doc """
  The job's log as the jobs API serves it, each line `timestamp line`.
  """
  @spec log() :: String.t()
  def log, do: for({_step, lines} <- sections(), {at, line} <- lines, do: "#{@day}#{at}.1234567Z #{line}") |> Enum.join("\n")

  @doc """
  The job's steps as `gh run view --json jobs` (`:camel`) or the jobs API (`:snake`) lists them,
  with their start and end times unless `times: false`.
  """
  @spec steps(:camel | :snake, keyword()) :: [map()]
  def steps(keys \\ :camel, opts \\ []) do
    times? = Keyword.get(opts, :times, true)
    {started, completed} = if keys == :camel, do: {"startedAt", "completedAt"}, else: {"started_at", "completed_at"}

    for {number, name, conclusion, from, to} <- [
          {6, "Build the app", "success", "07:21:52", "07:22:02"},
          {7, "Test the desktop lock", "failure", "07:22:02", "07:22:15"},
          {8, "Install the QA tools", "success", "07:22:15", "07:23:40"},
          {9, "Prune the build store", "success", "07:23:40", "07:24:10"}
        ] do
      step = %{"number" => number, "name" => name, "conclusion" => conclusion}
      if times?, do: Map.merge(step, %{started => "#{@day}#{from}Z", completed => "#{@day}#{to}Z"}), else: step
    end
  end

  defp sections do
    [
      {"Build the app", [{"07:21:52", "##[group]Run swift build"}, {"07:21:53", "##[endgroup]"}, {"07:22:01", "Compiling DesktopLock"}, {"07:22:02", "Build complete!"}]},
      {"Test the desktop lock",
       [
         {"07:22:02", "##[group]Run scripts/test-desktop-lock.sh"},
         {"07:22:02", "##[endgroup]"},
         {"07:22:03", "Testing the desktop lock"},
         {"07:22:14", @failure},
         {"07:22:15", "##[error]Process completed with exit code 1."}
       ]},
      {"Install the QA tools",
       [{"07:22:15", "##[group]Run brew install qa-tools"}] ++
         for(n <- 1..600, do: {clock(7 * 3600 + 22 * 60 + 16 + div(n, 8)), "Downloading qa-tools #{String.duplicate("#", rem(n, 40))} #{rem(n, 100)}%"})},
      {"Prune the build store", [{"07:23:40", "##[group]Run scripts/prune-build-store.sh"}] ++ for(n <- 1..300, do: {"07:23:5#{rem(n, 10)}", "Pruned build #{n}"})}
    ]
  end

  defp clock(seconds), do: :io_lib.format("~2..0B:~2..0B:~2..0B", [div(seconds, 3600), rem(div(seconds, 60), 60), rem(seconds, 60)]) |> IO.iodata_to_binary()
end

defmodule SymphonyElixir.TestSupport.CiLogAnswer do
  @moduledoc "What `SymphonyElixir.GitHub.CiLog.read/3` answers for one failed job, for a stand-in of GitHub that answers only logs."

  @doc "The read of the job of `target` whose failed steps printed `log`."
  @spec of(SymphonyElixir.GitHub.CiLog.target(), String.t()) :: {:ok, map()}
  def of(target, log), do: {:ok, %{jobs: for(id <- ids(target), do: %{job_id: id, name: "specs", log: log, notice: nil}), omitted_jobs: 0}}

  defp ids({:jobs, ids}), do: ids
  defp ids({_kind, id}), do: [id]
end

defmodule SymphonyElixir.TestSupport.RerunRun do
  @moduledoc """
  What GitHub answered about a run that failed and was run again: run 50888396461 of `acme/app` (MA-20),
  whose attempt 1 failed in the step `Publish the app images` of its job `publish-images` and whose
  attempt 2 passed on the same commit. The line that names the cause does not read like an error.
  The answers are trimmed copies of GitHub's (`test/fixtures/github_actions/rerun`), names replaced.
  """

  @fixtures "test/fixtures/github_actions/rerun"
  @run "actions/runs/50888396461"
  @failed_job_id "157079286776"
  @passed_job_id "157161110437"
  @cause "the api image (app-api:b03fc165fbd52414) was not published to ghcr.io/acme: unexpected status from HEAD request to " <>
           "https://ghcr.io/v2/acme/app-api/manifests/b03fc165fbd52414: 403 Forbidden"

  @doc "The id of the run."
  @spec run_id() :: String.t()
  def run_id, do: "50888396461"

  @doc "The id of attempt 1's failed job."
  @spec failed_job_id() :: String.t()
  def failed_job_id, do: @failed_job_id

  @doc "The line of the failed step's log that names the cause."
  @spec cause() :: String.t()
  def cause, do: @cause

  @doc """
  GitHub's answer to `path` of the repository, as `gh api` prints it, with its exit status. A log is
  answered by the job's id alone; anything else GitHub was not asked at the time is not found.
  """
  @spec answer(String.t()) :: {String.t(), non_neg_integer()}
  def answer(@run), do: fixture("run.json")
  def answer(@run <> "/attempts/1"), do: fixture("attempt_1.json")
  def answer(@run <> "/attempts/" <> <<number::binary-size(1)>> <> "/jobs?per_page=100") when number in ["1", "2"], do: fixture("attempt_#{number}_jobs.json")
  def answer(@run <> "/artifacts?per_page=100"), do: {~s({"artifacts": []}), 0}
  def answer("actions/jobs/#{@failed_job_id}"), do: job("attempt_1_jobs.json", @failed_job_id)
  def answer("actions/jobs/#{@passed_job_id}"), do: job("attempt_2_jobs.json", @passed_job_id)
  def answer("actions/jobs/#{@failed_job_id}/logs"), do: fixture("attempt_1_publish_job.log")
  def answer("actions/jobs/#{@passed_job_id}/logs"), do: fixture("attempt_2_publish_job.log")
  def answer("check-runs/#{@failed_job_id}/annotations"), do: {~s([{"annotation_level": "failure", "path": ".github", "start_line": 13, "message": "Process completed with exit code 1."}]), 0}
  def answer(_path), do: {~s|{"message":"Not Found","status":"404"}gh: Not Found (HTTP 404)\n|, 1}

  @doc "A `gh` runner that gives those answers for the repository `repo`."
  @spec gh(String.t()) :: ([String.t()], keyword() -> {String.t(), non_neg_integer()})
  def gh(repo \\ "acme/app") do
    prefix = "repos/#{repo}/"

    fn ["api", path], _opts ->
      {output, status} = path |> String.replace_prefix(prefix, "") |> answer()
      {String.replace(output, "github.com/acme/app/", "github.com/#{repo}/"), status}
    end
  end

  defp fixture(name), do: {File.read!(Path.join(@fixtures, name)), 0}

  defp job(jobs, id) do
    {listed, 0} = fixture(jobs)
    {listed |> Jason.decode!() |> Map.fetch!("jobs") |> Enum.find(&(to_string(&1["id"]) == id)) |> Jason.encode!(), 0}
  end
end
