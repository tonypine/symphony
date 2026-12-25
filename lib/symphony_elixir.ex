defmodule SymphonyElixir do
  @moduledoc """
  Entry point for the Symphony orchestrator.
  """

  @doc """
  Start the orchestrator in the current BEAM node.
  """
  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []) do
    SymphonyElixir.Orchestrator.start_link(opts)
  end
end

defmodule SymphonyElixir.Application do
  @moduledoc """
  OTP application entrypoint that starts core supervisors and workers.
  """

  use Application

  alias SymphonyElixir.Config
  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.Infrastructure.{Address, Tunnels}
  alias SymphonyElixir.RemoteRuns.SavedWork
  alias SymphonyElixir.TicketFiles.Uploads

  @required_runtime_functions [
    {SymphonyElixir.ProjectGuidePrompt, :append_to_prompt, 4},
    {SymphonyElixir.ProjectGuides, :append_to_prompt, 4}
  ]

  @impl true
  def start(_type, _args) do
    :ok = SymphonyElixir.CLI.maybe_configure_packaged_runtime()
    :ok = SymphonyElixir.LauncherEnv.clear()
    :ok = SymphonyElixir.LogFile.configure()
    # A piece of saved work whose upload was cut off by Symphony's stop.
    :ok = SavedWork.sweep_receiving()
    # Files sent for a ticket over a day ago.
    :ok = Uploads.sweep()

    children = child_specs_for_runtime()

    case Supervisor.start_link(
           children,
           strategy: :one_for_one,
           name: SymphonyElixir.Supervisor
         ) do
      {:ok, _pid} = started ->
        started

      {:error, _reason} = error ->
        clear_runtime_bootstrap_env()
        error
    end
  end

  @impl true
  def stop(_state) do
    SymphonyElixir.StatusDashboard.render_offline_status_for_runtime()
    :ok
  end

  @doc false
  @spec child_specs_for_runtime(map()) :: [Supervisor.child_spec() | module() | {module(), term()}]
  def child_specs_for_runtime(env \\ System.get_env()) when is_map(env) do
    system_config = Config.system!()
    primary_repo = SystemSchema.primary_repo(system_config)

    try do
      validate_runtime_modules!()
      refresh_workflows!(system_config)
      validate_runtime_config!()
      Application.put_env(:symphony_elixir, :primary_repo_name, primary_repo.name)
      SymphonyElixir.Workflow.set_workflow_file_path(SymphonyElixir.WorkflowSource.read_path(primary_repo))

      core_children =
        [
          {Phoenix.PubSub, name: SymphonyElixir.PubSub},
          # Before the task supervisor, so it stops after the agent runners and
          # can stop the agent processes they leave behind.
          SymphonyElixir.AgentProcesses,
          # Before the task supervisor too: the Conductor turns its tasks run enter and leave it.
          SymphonyElixir.ConductorGate,
          # Before the task supervisor too: the agent tasks waiting on a run on a host register in it.
          SymphonyElixir.RemoteRuns.HostRun,
          {Task.Supervisor, name: SymphonyElixir.TaskSupervisor},
          # After the task supervisor, where it runs each read.
          SymphonyElixir.ProviderUsage,
          SymphonyElixir.WorkspaceCleanup,
          {SymphonyElixir.Config.Cache, config_watch(system_config, env)},
          SymphonyElixir.AuditLog.Writer,
          # Reads the secret store's key once, at boot, and holds it in memory
          # (`SymphonyElixir.Infrastructure`).
          SymphonyElixir.Infrastructure.Secrets.Store,
          # What Symphony sends each host's agent, kept until the agent acks it.
          SymphonyElixir.Infrastructure.CommandStream,
          SymphonyElixir.Infrastructure.HostCommand.Carriers,
          # The remote runs whose reports Symphony could not store, and since when, in memory.
          SymphonyElixir.RemoteRuns.RefusedReports,
          # The forwarded tool calls of remote runs that outlast one request, in memory.
          SymphonyElixir.RemoteRuns.ToolCalls,
          # Why the last attempt to make each repository's clone failed, in memory.
          SymphonyElixir.RemoteRuns.CloneFailures,
          # What Symphony asks of projects a person started on a host, until its agent answers, in memory.
          SymphonyElixir.Infrastructure.HostReading,
          # The pairing codes not yet used and the addresses that sent wrong ones, in memory.
          SymphonyElixir.Infrastructure.Pairing,
          # Connect Claude's login, at most one, in memory: a restart ends it.
          SymphonyElixir.Infrastructure.ClaudeLogin,
          SymphonyElixir.DirectorMoves,
          SymphonyElixir.Linear.Usage,
          SymphonyElixir.Linear.Webhook.Deliveries,
          SymphonyElixir.Repo.FetchLog,
          SymphonyElixir.Routing.PollLog,
          SymphonyElixir.TicketObservation,
          SymphonyElixir.PullRequestPage,
          SymphonyElixir.Repo.Fetcher,
          SymphonyElixir.McpServer,
          {Registry, keys: :unique, name: SymphonyElixir.Repo.Registry},
          repo_supervisor_specs(system_config.repos),
          SymphonyElixir.Notifications.Notifier
        ]
        |> List.flatten()

      if orchestrator_runtime_disabled?(env) do
        core_children
      else
        (core_children ++
           [
             SymphonyElixir.RunStore,
             # After the run store, before the orchestrator: it starts with the seeded runs and pauses.
             qa_seed_child_spec(),
             # After the run store and the secret store, before the orchestrator: a headless
             # Symphony's Claude token (`SYMPHONY_CLAUDE_TOKEN`), stored before the first dispatch.
             SymphonyElixir.Infrastructure.ClaudeTokenFromEnv,
             # After the run store, where it keeps its records, and before the orchestrator, which
             # asks it for builds.
             # Before the orchestrator, whose dispatch gate asks it for a missing runner; its build's
             # end asks the orchestrator for a cycle.
             runner_build_child_spec()
           ] ++
           verification_child_specs(system_config) ++
           [
             SymphonyElixir.Orchestrator,
             # After the orchestrator, whose running runs it watches (`conductor.watch`).
             SymphonyElixir.Conductor.Watch,
             situation_recorder_child_spec(),
             pr_review_child_spec(system_config),
             pr_watch_child_spec(system_config),
             SymphonyElixir.StrayProcesses,
             ci_child_spec(system_config),
             human_actions_child_spec(system_config),
             report_scheduler_child_spec(),
             SymphonyElixir.Setup,
             SymphonyElixir.HttpServer,
             # After the HTTP server: it serves the paths hosts use through its endpoint, over HTTPS.
             SymphonyElixir.Infrastructure.HostsListener,
             # After the HTTP server: Tailscale Serve publishes the paths hosts use to its port.
             SymphonyElixir.Infrastructure.AgentUrl,
             # After the HTTP server and Serve's publish: the connectors of Symphony's public address,
             # then the address, which brings its addresses up again at start.
             {Tunnels, on_stop: &Address.tunnel_stopped/2},
             Address,
             # After the run store: it keeps which versions have their images published.
             SymphonyElixir.Infrastructure.PublishedImages,
             # After the published images: it reads the builds that Symphony did not hear of while away.
             SymphonyElixir.Infrastructure.VersionBuilds,
             # After the run store and the command stream: the deploys a restart came in the middle of.
             SymphonyElixir.Infrastructure.DeployRunner,
             # After the command stream and the run store: the GitHub jobs queued while Symphony was away.
             github_runners_child_spec(),
             # After the address: a change of this machine's network brings its addresses back.
             network_watch_child_spec(),
             # After the HTTP server: the Mac's machine agent reaches the port it listens on.
             this_mac_child_spec(),
             # After the HTTP server: a relay forwards to the port it listens on.
             SymphonyElixir.GitHub.RelaySupervisor,
             # After the relays: the GitHub updates section reads the port and each relay's status.
             SymphonyElixir.GitHub.WebhookSetup.Cache,
             SymphonyElixir.StatusDashboard
           ])
        |> List.flatten()
        |> Enum.reject(&is_nil/1)
      end
    rescue
      exception ->
        clear_runtime_bootstrap_env()
        reraise exception, __STACKTRACE__
    end
  end

  defp repo_supervisor_specs(repos) do
    Enum.map(repos, &SymphonyElixir.Repo.Supervisor.child_spec/1)
  end

  @doc false
  @spec validate_runtime_modules!() :: :ok
  def validate_runtime_modules! do
    validate_runtime_modules!(@required_runtime_functions)
  end

  @doc false
  @spec validate_runtime_modules!([{module(), atom(), non_neg_integer()}]) :: :ok
  def validate_runtime_modules!(requirements) when is_list(requirements) do
    Enum.each(requirements, fn {module, function, arity} ->
      cond do
        not Code.ensure_loaded?(module) ->
          raise ArgumentError, message: "runtime module unavailable: #{inspect(module)}"

        not function_exported?(module, function, arity) ->
          raise ArgumentError, message: "runtime function unavailable: #{inspect(module)}.#{function}/#{arity}"

        true ->
          :ok
      end
    end)

    :ok
  end

  @doc """
  What the running app watches for a settings change, as `SymphonyElixir.Config.Cache`'s options:
  `:watch`, the folders it starts a file watcher on, one each (the one that holds `symphony.yml`,
  and each repo's workflow folder in Symphony's state, `SymphonyElixir.WorkflowSource.watch_dir/1`),
  and `:watch_files`, the files whose own stamp it checks instead. `symphony.yml` is one of those
  when its folder is a repository root, or holds a repo checkout, the workspace root, the clones root
  or Symphony's state: a watcher there would watch every file below it. Neither for a one-shot
  `symphony` command (`SYMPHONY_DISABLE_ORCHESTRATOR`), or with `:config_watch` off, as in the test
  suite: a file there is checked by its stamp on each read (TP-1603).
  """
  @spec config_watch(SystemSchema.t(), map()) :: [watch: [Path.t()], watch_files: [Path.t()]]
  def config_watch(%SystemSchema{repos: repos} = system_config, env) when is_map(env) do
    if Application.get_env(:symphony_elixir, :config_watch, true) and not orchestrator_runtime_disabled?(env) do
      symphony_file = Path.expand(SymphonyElixir.Workflow.symphony_file_path())
      symphony_dir = Path.dirname(symphony_file)
      workflow_dirs = Enum.flat_map(repos, &List.wrap(SymphonyElixir.WorkflowSource.watch_dir(&1)))

      if large_folder?(symphony_dir, system_config),
        do: [watch: Enum.uniq(workflow_dirs), watch_files: [symphony_file]],
        else: [watch: Enum.uniq([symphony_dir | workflow_dirs]), watch_files: []]
    else
      [watch: [], watch_files: []]
    end
  end

  # A folder whose watcher would cover a checkout or one of Symphony's own trees.
  defp large_folder?(dir, %SystemSchema{repos: repos, workspace: workspace}) do
    roots =
      [workspace.root, workspace.clones_root || SymphonyElixir.ManagedClone.default_root(), SymphonyElixir.Paths.state_root()] ++
        Enum.map(repos, & &1.path)

    File.exists?(Path.join(dir, ".git")) or
      Enum.any?(roots, &(is_binary(&1) and inside?(Path.expand(&1), dir)))
  end

  defp inside?(path, dir), do: path == dir or String.starts_with?(path, String.trim_trailing(dir, "/") <> "/")

  defp refresh_workflows!(system_config) do
    case SymphonyElixir.WorkflowSource.refresh_all(system_config) do
      :ok -> :ok
      {:error, message} -> raise ArgumentError, message: message
    end
  end

  defp validate_runtime_config! do
    case Config.validate_repo_workflows() do
      :ok -> :ok
      {:error, reason} -> raise ArgumentError, message: inspect(reason)
    end
  end

  defp verification_child_specs(%SystemSchema{repos: repos}) do
    Enum.find_value(repos, [], fn repo ->
      settings = Config.settings_for_repo!(repo.name)

      if SymphonyElixir.Verification.enabled?(settings) do
        SymphonyElixir.Verification.child_specs_for_runtime(settings)
      end
    end)
  end

  defp qa_seed_child_spec do
    case SymphonyElixir.QaSeed.configured_dir() do
      nil -> nil
      dir -> {SymphonyElixir.QaSeed, dir: dir}
    end
  end

  defp pr_review_child_spec(%SystemSchema{repos: repos}) do
    if Enum.any?(repos, &pr_review_enabled_for_repo?/1) do
      SymphonyElixir.PrReviewPoller
    end
  end

  # Off in tests (`config/config.exs`): no test runs the real `scripts/build-runner.sh`; its own
  # tests start it on a fake checkout.
  defp runner_build_child_spec do
    if Application.get_env(:symphony_elixir, :runner_build, true), do: SymphonyElixir.Infrastructure.RunnerBuild
  end

  # Off in tests (`config/config.exs`): it would watch the network of the machine the tests run on.
  defp github_runners_child_spec do
    if Application.get_env(:symphony_elixir, :github_runners, true), do: SymphonyElixir.GitHubRunners
  end

  defp network_watch_child_spec do
    if Application.get_env(:symphony_elixir, :network_watch, true), do: SymphonyElixir.Infrastructure.NetworkWatch
  end

  # Off in tests (`config/config.exs`): it would enrol the Mac the tests run on and load its
  # agent's launchd job. Off too where `SYMPHONY_THIS_MAC=off`, without a build.
  defp this_mac_child_spec do
    if Application.get_env(:symphony_elixir, :this_mac, true) and SymphonyElixir.Config.this_mac_enabled?(),
      do: SymphonyElixir.Infrastructure.ThisMac
  end

  # Off in tests (`config/config.exs`): its events would join the ones each test asserts.
  defp situation_recorder_child_spec do
    if Application.get_env(:symphony_elixir, :situation_recorder, true), do: SymphonyElixir.Situation.Recorder
  end

  # Off in tests (`config/config.exs`): a report run at startup would read the events each suite writes.
  defp report_scheduler_child_spec do
    if Application.get_env(:symphony_elixir, :report_scheduler, true), do: SymphonyElixir.Reports.Scheduler
  end

  # The PR and CI watcher decides and acts on every CI and merge row; it watches the repos whose PRs
  # are polled.
  defp pr_watch_child_spec(%SystemSchema{repos: repos}) do
    case for(repo <- repos, pr_review_enabled_for_repo?(repo), do: repo.name) do
      [] -> nil
      repo_keys -> {SymphonyElixir.PrWatch, repo_keys: repo_keys}
    end
  end

  defp pr_review_enabled_for_repo?(repo) do
    Config.settings_for_repo!(repo.name).pr_review.mode == "polling"
  end

  defp ci_child_spec(%SystemSchema{repos: repos}) do
    if Enum.any?(repos, &ci_enabled_for_repo?/1) do
      SymphonyElixir.CiPoller
    end
  end

  defp human_actions_child_spec(%SystemSchema{repos: repos}) do
    if Enum.any?(repos, &SymphonyElixir.HumanActions.enabled?(Config.settings_for_repo!(&1.name))) do
      SymphonyElixir.HumanActions
    end
  end

  defp ci_enabled_for_repo?(repo) do
    settings = Config.settings_for_repo!(repo.name)
    settings.pr_review.mode == "polling" and settings.ci.enabled
  end

  defp clear_runtime_bootstrap_env do
    Application.delete_env(:symphony_elixir, :primary_repo_name)
    Application.delete_env(:symphony_elixir, :workflow_file_path)
    :ok
  end

  defp orchestrator_runtime_disabled?(env) do
    truthy_env?(Map.get(env, "SYMPHONY_DISABLE_ORCHESTRATOR")) ||
      (truthy_env?(Map.get(env, "SYMPHONY_AGENT_RUNTIME")) && Map.get(env, "MIX_ENV") != "test")
  end

  defp truthy_env?(value) when is_binary(value) do
    value
    |> String.trim()
    |> String.downcase()
    |> then(&(&1 in ["1", "true", "yes", "on"]))
  end

  defp truthy_env?(_value), do: false
end
