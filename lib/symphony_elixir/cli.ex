defmodule SymphonyElixir.CLI do
  @moduledoc """
  Escript entrypoint for running Symphony with an operator `symphony.yml`.
  """

  alias SymphonyElixir.{
    BuildInfo,
    Config,
    ControlClient,
    HostSsh,
    HttpServer,
    LogFile,
    OpenRouter,
    Paths,
    ReleaseNode,
    TerminalDashboard
  }

  alias SymphonyElixir.Config.Migration
  alias SymphonyElixir.Infrastructure.HostsListener
  alias SymphonyElixir.Infrastructure.Secrets.Store, as: SecretsStore
  alias SymphonyElixir.Reports.Period

  require Logger

  # Retained so existing scripts (ops runbooks) that still pass the long
  # flag keep parsing — its value is ignored.
  @acknowledgement_switch :i_understand_that_this_will_be_running_without_the_usual_guardrails
  # Set by the release launcher (`rel/overlays/bin/symphony-app`) before it execs the BEAM.
  @release_root_env "SYMPHONY_RELEASE_ROOT"
  @service_switches [
    {@acknowledgement_switch, :boolean},
    config: :string,
    host: :string,
    logs_root: :string,
    port: :integer,
    qa_seed: :string,
    state_root: :string
  ]
  @run_switches [
    {@acknowledgement_switch, :boolean},
    config: :string,
    logs_root: :string,
    no_retry: :boolean,
    state_root: :string,
    timeout: :string
  ]
  @check_switches [config: :string, migrate: :boolean]
  @config_migrate_switches [config: :string]
  @dashboard_switches [url: :string]
  @report_switches [from: :string, to: :string]
  @openrouter_stub_switches [port: :integer]
  @default_symphony_file "symphony.yml"

  @type ensure_started_result :: {:ok, [atom()]} | {:error, term()}
  @type one_shot_result ::
          {:ok, map()}
          | {:error, term()}
          | {:config_error, term()}
          | {:timeout, term()}

  @type deps :: %{
          check_config: (-> :ok | {:error, term()}),
          check_findings: (-> %{errors: [String.t()], warnings: [String.t()]}),
          file_regular?: (String.t() -> boolean()),
          init: ([String.t()] -> SymphonyElixir.Init.result()),
          set_symphony_file_path: (String.t() -> :ok | {:error, term()}),
          set_state_root: (String.t() -> :ok | {:error, term()}),
          set_state_root_from_env: (-> :ok | {:error, term()}),
          set_logs_root: (String.t() -> :ok | {:error, term()}),
          set_logs_root_from_env: (-> :ok | {:error, term()}),
          set_secrets_key_source_from_env: (-> :ok | {:error, term()}),
          set_hosts_port_from_env: (-> :ok | {:error, String.t()}),
          set_server_host_override: (String.t() | nil -> :ok | {:error, term()}),
          set_server_port_override: (non_neg_integer() | nil -> :ok | {:error, term()}),
          set_qa_seed_dir: (String.t() -> :ok),
          ensure_all_started: (-> ensure_started_result()),
          run_one_shot: (String.t(), keyword() -> one_shot_result()),
          control_url: (-> String.t()),
          run_dashboard: ((-> String.t()) -> :ok),
          start_openrouter_stub: (non_neg_integer() -> {:ok, :inet.port_number()} | {:error, term()}),
          start_report: (DateTime.t(), DateTime.t() -> ControlClient.control_result()),
          host_ssh_handoff_folder: (-> Path.t() | nil),
          person: (-> String.t()),
          start_operator_session: (String.t(), String.t() | nil, String.t(), pos_integer() | nil ->
                                     ControlClient.control_result()),
          finish_operator_session: (String.t(), non_neg_integer() -> ControlClient.control_result())
        }

  @spec main([String.t()]) :: no_return()
  def main(args) do
    case evaluate(args) do
      :ok -> wait_for_shutdown()
      :serve -> serve_until_stopped()
      result -> halt(result)
    end
  end

  @spec halt({:halt, non_neg_integer()} | {:error, String.t()} | {:error, String.t(), non_neg_integer()}) ::
          no_return()
  defp halt(result), do: result |> finish() |> System.halt()

  @doc """
  Prints the error of a command that ended, writes out the log file, and
  returns the exit status for `System.halt/1`.
  """
  @spec finish({:halt, non_neg_integer()} | {:error, String.t()} | {:error, String.t(), non_neg_integer()}) ::
          non_neg_integer()
  def finish({:halt, code}) do
    LogFile.flush()
    code
  end

  def finish({:error, message, code}) do
    IO.puts(:stderr, message)
    LogFile.flush()
    code
  end

  def finish({:error, message}), do: finish({:error, message, 1})

  @spec evaluate([String.t()], deps()) ::
          :ok | :serve | {:halt, non_neg_integer()} | {:error, String.t()} | {:error, String.t(), non_neg_integer()}
  def evaluate(args, deps \\ runtime_deps()), do: dispatch(args, deps)

  defp dispatch(["check" | check_args], deps), do: evaluate_check(check_args, deps)
  defp dispatch(["config" | config_args], deps), do: evaluate_config(config_args, deps)
  defp dispatch(["dashboard" | dashboard_args], deps), do: evaluate_dashboard(dashboard_args, deps)
  defp dispatch(["host" | host_args], deps), do: evaluate_host(host_args, deps)
  defp dispatch(["init" | init_args], deps), do: evaluate_init(init_args, deps)
  defp dispatch(["pr" | pr_args], _deps), do: dispatch_pr(pr_args)
  defp dispatch(["report" | report_args], deps), do: evaluate_report(report_args, deps)
  defp dispatch(["run" | run_args], deps), do: evaluate_run(run_args, deps)
  defp dispatch(["vm" | vm_args], deps), do: evaluate_vm(vm_args, deps)
  defp dispatch(["workflow" | workflow_args], _deps), do: evaluate_workflow(workflow_args)
  defp dispatch(args, deps), do: evaluate_service(args, deps)

  # The long-running commands: the OpenRouter QA stub, or Symphony itself.
  defp evaluate_service(["openrouter-stub" | stub_args], deps), do: evaluate_openrouter_stub(stub_args, deps)

  defp evaluate_service(args, deps) do
    with :ok <- configure(args, deps) do
      start_runtime(deps)
    end
  end

  defp evaluate_init(args, deps) do
    case deps.init.(args) do
      {:ok, message} ->
        IO.puts(message)
        {:halt, 0}

      {:error, message} ->
        {:error, message}
    end
  end

  # Serves the OpenRouter QA stub until the process is stopped (`:serve`), for QA of
  # OpenRouter flows without a real key.
  defp evaluate_openrouter_stub(args, deps) do
    with {opts, [], []} <- OptionParser.parse(args, strict: @openrouter_stub_switches),
         port when port in 0..65_535 <- Keyword.get(opts, :port, 0) do
      case deps.start_openrouter_stub.(port) do
        {:ok, port} ->
          IO.puts(openrouter_stub_message(port))
          :serve

        {:error, :eaddrinuse} ->
          {:error, "Could not start the OpenRouter QA stub: port #{port} is already in use"}

        {:error, reason} ->
          {:error, "Could not start the OpenRouter QA stub: #{inspect(reason)}"}
      end
    else
      _ -> {:error, openrouter_stub_usage_message()}
    end
  end

  defp openrouter_stub_message(port) do
    url = OpenRouter.Stub.url(port)

    """
    OpenRouter QA stub listening on #{url}
    Valid key: #{OpenRouter.Stub.valid_key()} (any other key is rejected)
    Models: #{Enum.map_join(OpenRouter.Stub.models(), ", ", & &1["id"])}
    Symphony and the macOS app use it only in QA mode:
      export SYMPHONY_BAR_QA_ROOT="$TMPDIR/qa-root" #{OpenRouter.qa_url_env()}=#{url}\
    """
  end

  # Loads symphony.yml and every repo WORKFLOW.md startup would read (the committed
  # ref, see `WorkflowSource.load_for_check/1`) through the same validation the
  # application runs at boot, without starting the supervisor or touching the network.
  # The build goes to stderr first, so the menu bar app's QA log shows which Symphony
  # checked, and stdout stays `Config OK: <path>` for scripts. The escript has not loaded
  # the application yet, and its version and build come from the application's spec.
  defp evaluate_check(args, deps) do
    case OptionParser.parse(args, strict: @check_switches) do
      {opts, [], []} ->
        _loaded = Application.load(:symphony_elixir)
        IO.puts(:stderr, build_line(BuildInfo.current()))

        with :ok <- set_symphony_config(opts, deps) do
          check_file(symphony_config_path(opts), opts, deps)
        end

      _ ->
        {:error, check_usage_message()}
    end
  end

  defp check_file(path, opts, deps) do
    if Keyword.get(opts, :migrate, false), do: check_migrated(path, deps), else: check_config(path, deps)
  end

  # What a new build reads the file as once it has migrated it, without changing the file, so the
  # menu bar app can ask a downloaded build before it installs it. Each `Migrated:` line is a note
  # the app shows after the update; a refusal names every key the build can't read and its line.
  defp check_migrated(path, deps) do
    case Migration.migrated_copy(path) do
      {:ok, :unchanged} ->
        path |> check_config(deps) |> naming_refused_lines(path, path)

      {:ok, copy, notes} ->
        Enum.each(notes, &IO.puts("Migrated: #{&1}"))
        :ok = deps.set_symphony_file_path.(copy)
        result = copy |> check_copy(path, deps) |> naming_refused_lines(copy, path)
        _ = File.rm(copy)
        :ok = deps.set_symphony_file_path.(path)
        result

      {:error, reason} ->
        {:error, "Config error in #{path}: #{Migration.format_error(reason)}"}
    end
  end

  defp check_copy(copy, path, deps) do
    case check_config(path, deps) do
      {:error, message} -> {:error, String.replace(message, copy, path)}
      result -> result
    end
  end

  defp naming_refused_lines({:error, message}, checked, path), do: {:error, message <> Migration.refused_lines(checked, path)}
  defp naming_refused_lines(result, _checked, _path), do: result

  # `symphony config migrate` rewrites the file; `symphony config migrations` prints the table the
  # release's `version.json` carries.
  defp evaluate_config(["migrations"], _deps) do
    IO.puts(Migration.migrations_json())
    {:halt, 0}
  end

  defp evaluate_config(["migrate" | args], deps) do
    case OptionParser.parse(args, strict: @config_migrate_switches) do
      {opts, [], []} ->
        with :ok <- set_symphony_config(opts, deps) do
          config_migrate(symphony_config_path(opts))
        end

      _ ->
        {:error, config_usage_message()}
    end
  end

  defp evaluate_config(_args, _deps), do: {:error, config_usage_message()}

  defp config_migrate(path) do
    case Migration.migrate_file(path) do
      {:ok, [], nil} ->
        IO.puts("Nothing to migrate: #{path}")
        {:halt, 0}

      {:ok, notes, backup} ->
        Enum.each(notes, &IO.puts("Migrated: #{&1}"))
        IO.puts("Backup: #{backup}")
        {:halt, 0}

      {:error, reason} ->
        {:error, "Config error in #{path}: #{Migration.format_error(reason)}"}
    end
  end

  # Once, at start: the file holds the new keys from here on. The notes stay in the log.
  defp migrate_at_start(opts) do
    path = symphony_config_path(opts)

    case Migration.migrate_file(path) do
      {:ok, [], nil} ->
        :ok

      {:ok, notes, backup} ->
        Enum.each(notes, &Logger.warning("symphony.yml migrated: #{&1}; the file as it was: #{backup}"))

      {:error, reason} ->
        {:error, "Config error in #{path}: #{Migration.format_error(reason)}"}
    end
  end

  # Draws the running Symphony's dashboard from its control API; no config needed.
  defp evaluate_dashboard(args, deps) do
    case OptionParser.parse(args, strict: @dashboard_switches) do
      {opts, [], []} ->
        :ok = deps.run_dashboard.(dashboard_url_source(opts, deps))
        {:halt, 0}

      _ ->
        {:error, dashboard_usage_message()}
    end
  end

  # Without --url, the URL is looked up on every poll: a restarted Symphony may listen on a new port.
  defp dashboard_url_source(opts, deps) do
    case opts |> Keyword.get_values(:url) |> List.last() do
      nil -> fn -> String.trim_trailing(deps.control_url.(), "/") end
      url -> fn -> String.trim_trailing(url, "/") end
    end
  end

  # A report run on the period, started through the running Symphony: the times are read on this
  # host's clock (`SymphonyElixir.Reports.Period`), so `yesterday 18:00` is the operator's.
  defp evaluate_report(args, deps) do
    with {opts, [], []} <- OptionParser.parse(args, strict: @report_switches),
         {:ok, period} <- Period.new(opts[:from], opts[:to] || "now") do
      period.from |> deps.start_report.(period.to) |> report_result(deps)
    else
      {:error, message} when is_binary(message) -> {:error, message <> "\n" <> report_usage_message()}
      _invalid -> {:error, report_usage_message()}
    end
  end

  defp report_result({:ok, started}, _deps) do
    IO.puts(
      "Report run #{started.run_id} started on #{started.events} notable events from #{started.from} to #{started.to} with #{started.model}; " <>
        "GET /api/v1/reports lists the report once it is published"
    )

    {:halt, 0}
  end

  defp report_result(:unavailable, _deps), do: {:error, "Symphony's orchestrator is unavailable; try again once it has started"}

  defp report_result({:error, reason}, deps), do: {:error, control_error_message(reason, deps, "start a report")}

  defp control_error_message(:no_events, _deps, _action), do: "No notable event happened in that period, so there is nothing to report."

  defp control_error_message(:control_token_unavailable, _deps, _action),
    do: "No control token: start Symphony first, or set SYMPHONY_CONTROL_TOKEN to the token in <state-root>/control_token"

  defp control_error_message({:unauthorized, _payload}, _deps, _action),
    do: "The running Symphony rejected the control token; check SYMPHONY_CONTROL_TOKEN"

  defp control_error_message({:connection_failed, _reason}, deps, _action),
    do: "Could not reach Symphony at #{deps.control_url.()}; is it running?"

  defp control_error_message({:invalid_request, %{"error" => %{"message" => message}}}, _deps, _action) when is_binary(message),
    do: message

  defp control_error_message({:http_status, _status, %{"error" => %{"message" => message}}}, _deps, _action) when is_binary(message),
    do: message

  defp control_error_message(reason, _deps, action), do: "Could not #{action}: #{inspect(reason)}"

  # A person's session on a host (`SymphonyElixir.HostSsh`): Symphony records its start and answers how
  # to reach a Mac's host VM, then the launcher runs ssh; or it carries the command to a Linux host,
  # and the launcher runs the agent's `carry-host-command` with the person's streams.
  # `ssh-ended` is the launcher's, once
  # either ended.
  defp evaluate_host(["ssh", host], deps) when host != "--help", do: open_host_ssh(host, nil, deps)

  defp evaluate_host(["ssh", host, "--" | [_word | _words] = words], deps), do: open_host_ssh(host, Enum.join(words, " "), deps)

  defp evaluate_host(["ssh", host, "--timeout", timeout, "--" | [_word | _words] = words], deps) do
    case time_limit_seconds(timeout) do
      nil -> {:error, "#{timeout} is no time limit: give seconds, or a number with s, m or h, such as 45m"}
      seconds -> open_host_ssh(host, Enum.join(words, " "), deps, nil, seconds)
    end
  end

  # A picture of the host's desktop: the agent's own command over the same SSH session, its output kept
  # in a file here.
  defp evaluate_host(["screenshot", host], deps) when host != "--help" do
    taken_at = Calendar.strftime(NaiveDateTime.local_now(), "%Y-%m-%d-%H%M%S")
    evaluate_host(["screenshot", host, "symphony-screenshot-#{taken_at}.png"], deps)
  end

  defp evaluate_host(["screenshot", host, file], deps) do
    if File.dir?(file),
      do: {:error, "#{file} is a folder: name the picture's file"},
      else: open_host_ssh(host, HostSsh.screenshot_command(), deps, Path.expand(file))
  end

  defp evaluate_host(["ssh-ended", session_id, exit_status], deps) do
    case Integer.parse(exit_status) do
      {status, ""} when status >= 0 -> session_id |> deps.finish_operator_session.(status) |> host_ssh_ended(deps)
      _not_a_status -> {:error, host_usage_message()}
    end
  end

  defp evaluate_host(_args, _deps), do: {:error, host_usage_message()}

  defp host_ssh_ended({:ok, _recorded}, _deps), do: {:halt, 0}
  defp host_ssh_ended(failed, deps), do: {:error, "The end of this session was not recorded. " <> host_ssh_error(failed, deps)}

  defp time_limit_seconds(text) do
    case Integer.parse(text) do
      {count, unit} when count > 0 and unit in ["", "s"] -> count
      {count, "m"} when count > 0 -> count * 60
      {count, "h"} when count > 0 -> count * 3_600
      _other -> nil
    end
  end

  defp open_host_ssh(host, command, deps, output_file \\ nil, time_limit_seconds \\ nil) do
    case deps.host_ssh_handoff_folder.() do
      nil ->
        {:error, "symphony host ssh runs from the packaged symphony (Symphony.app's, or a release's bin/symphony-app): its launcher gives ssh the terminal, which this build can't"}

      folder ->
        case deps.start_operator_session.(host, command, deps.person.(), time_limit_seconds) do
          {:ok, %{carried: true} = carried} ->
            handed_off(HostSsh.hand_off_carried(folder, carried.session_id, deps.control_url.()), carried, deps)

          {:ok, connection} ->
            handed_off(HostSsh.hand_off(folder, connection, command, output_file), connection, deps)

          failed ->
            {:error, host_ssh_error(failed, deps)}
        end
    end
  end

  # `vm shell`: a login shell on the VM through its agent, on the live session's own connection
  # (`SymphonyElixir.Infrastructure.VmSession`), which the agent's build here carries with this terminal.
  defp evaluate_vm(["shell", vm], deps) when vm != "--help" do
    case deps.host_ssh_handoff_folder.() do
      nil -> {:error, "symphony vm shell runs from the packaged symphony (Symphony.app's, or a release's bin/symphony-app), whose launcher gives it the terminal"}
      folder -> with :ok <- HostSsh.hand_off_vm_shell(folder, vm, deps.person.(), deps.control_url.()), do: {:halt, 0}
    end
  end

  # `vm run`: one command, as `host ssh <vm> -- <command>` runs it.
  defp evaluate_vm(["run", vm, "--" | [_word | _words] = words], deps), do: evaluate_host(["ssh", vm, "--" | words], deps)
  defp evaluate_vm(_args, _deps), do: {:error, vm_usage_message()}

  defp vm_usage_message do
    """
    Usage: symphony vm shell <VM name or id, or a ticket with a run going>
           symphony vm run <VM name or id> -- command...
    shell opens a login shell on the VM in this terminal, through its agent: root on a Linux VM, the operator's user on a Mac's.
    A ticket on a Mac has a VM of its own: name the ticket, and the shell is its desktop user's there.
    run runs one command there, as symphony host ssh does. Who opened it and when are recorded.\
    """
  end

  defp handed_off(:ok, _connection, _deps), do: {:halt, 0}

  # The start is on the ledger and ssh never ran: its end is recorded with ssh's own status for that.
  defp handed_off({:error, message}, connection, deps) do
    case evaluate_host(["ssh-ended", connection.session_id, "255"], deps) do
      {:halt, 0} -> {:error, message, 255}
      {:error, unrecorded} -> {:error, message <> "\n" <> unrecorded, 255}
    end
  end

  defp host_ssh_error(:unavailable, _deps), do: "Symphony is unavailable; try again once it has started"
  defp host_ssh_error({:error, reason}, deps), do: control_error_message(reason, deps, "open the session")

  defp host_usage_message do
    """
    Usage: symphony host ssh <host name or id> [--timeout 45m] [-- command...]
           symphony host screenshot <host name or id> [file.png]
    Opens an SSH session on a Mac's host VM, or runs the command there, as a user whose sudo asks for no password.
    On a Linux host it runs the command as root, through the host's agent, with this terminal's input and output:
    one command at a time, no shell, ended after 30 minutes or the --timeout given (a day at most).
    Who opened it, when and the command's text are recorded: put no secret in the command.
    screenshot keeps a picture of the VM's desktop in the file (a new one in this folder by default) and prints its path.\
    """
  end

  defp person do
    {name, 0} = System.cmd("id", ["-un"])
    String.trim(name)
  end

  defp report_usage_message do
    "Usage: symphony report --from <time> [--to <time>] (an ISO 8601 time, now, today or yesterday with an hour such as 18:00, or 2 hours ago)"
  end

  defp check_config(path, deps) do
    case deps.check_config.() do
      :ok ->
        %{errors: errors, warnings: warnings} = deps.check_findings.()
        if errors == [], do: IO.puts("Config OK: #{path}")
        Enum.each(warnings, &IO.puts("Warning: #{&1}"))
        check_result(path, errors)

      {:error, reason} ->
        {:error, "Config error in #{path}: #{Config.format_error(reason)}"}
    end
  end

  defp check_result(_path, []), do: {:halt, 0}
  defp check_result(path, errors), do: {:error, "Config error in #{path}: #{Enum.join(errors, "; ")}"}

  defp build_line(%{version: version, sha: nil}), do: "Symphony #{version}"
  defp build_line(%{version: version, sha: sha}), do: "Symphony #{version} (#{BuildInfo.short_sha(sha)})"

  defp dispatch_pr(args) do
    case OptionParser.parse(args, strict: [intent: :string]) do
      {opts, [target], []} ->
        pr_opts =
          opts
          |> Keyword.take([:intent])
          |> Enum.reject(fn {_key, value} -> is_nil(value) or String.trim(value) == "" end)

        case SymphonyElixir.ControlClient.dispatch_pr(target, pr_opts) do
          {:ok, result} ->
            IO.puts("Dispatched PR run: #{Map.get(result, :pull_request_url) || target}")
            {:halt, 0}

          :unavailable ->
            {:error, "Orchestrator unavailable"}

          {:error, reason} ->
            {:error, "PR dispatch failed: #{inspect(reason)}"}
        end

      _ ->
        {:error, "Usage: symphony pr <url-or-number> [--intent \"address review comments\"]"}
    end
  end

  @workflow_preview_usage "Usage: symphony workflow preview [--file WORKFLOW.md] [--agent codex|claude] [--repo REPO_KEY] [--kind RUN_KIND]"

  defp evaluate_workflow(["preview" | preview_args]), do: dispatch_workflow_preview(preview_args)

  defp evaluate_workflow(_args),
    do: {:error, @workflow_preview_usage}

  defp dispatch_workflow_preview(args) do
    case OptionParser.parse(args, strict: [file: :string, agent: :string, repo: :string, kind: :string]) do
      {opts, [], []} ->
        # The step list above the prompt is an implementation run's unless `--kind` names another.
        render_opts =
          [run_kind: Keyword.get(opts, :kind, "implementation")]
          |> maybe_put(:file, Keyword.get(opts, :file))
          |> maybe_put(:agent_kind, Keyword.get(opts, :agent))
          |> maybe_put(:repo_key, Keyword.get(opts, :repo))

        case SymphonyElixir.WorkflowPreview.render(render_opts) do
          {:ok, prompt} ->
            IO.puts(prompt)
            {:halt, 0}

          {:error, message} ->
            {:error, message}
        end

      _ ->
        {:error, @workflow_preview_usage}
    end
  end

  defp maybe_put(opts, _key, nil), do: opts
  defp maybe_put(opts, key, value), do: Keyword.put(opts, key, value)

  @spec configure([String.t()], deps()) :: :ok | {:error, String.t()}
  def configure(args, deps \\ runtime_deps()) do
    # The hosts listener's port (`SYMPHONY_HOSTS_PORT`), as config/runtime.exs reads it in prod: an
    # escript (the QA server) has no runtime config, and before the application starts.
    set_hosts_port = Map.get(deps, :set_hosts_port_from_env, &HostsListener.set_port_from_env/0)

    with :ok <- deps.set_state_root_from_env.(),
         :ok <- deps.set_logs_root_from_env.(),
         :ok <- deps.set_secrets_key_source_from_env.(),
         :ok <- set_hosts_port.() do
      parse_and_configure(args, deps)
    end
  end

  @spec maybe_configure_packaged_runtime() :: :ok
  def maybe_configure_packaged_runtime do
    case packaged_args() do
      :not_packaged ->
        :ok

      [command | _args] = args when command in ["check", "config", "dashboard", "host", "report", "vm"] ->
        args |> evaluate() |> halt()

      args ->
        with {:error, message} <- configure_service(args) do
          halt({:error, message})
        end
    end
  end

  # Only the service takes the node name; `check`, `config`, `dashboard`, `host` and `report` above
  # run undistributed so they work next to a running Symphony.
  defp configure_service(args) do
    with :ok <- configure(args), do: ReleaseNode.start(ReleaseNode.runtime_deps())
  end

  defp parse_and_configure(args, deps) do
    case OptionParser.parse(args, strict: @service_switches) do
      {opts, [], []} ->
        with :ok <- set_symphony_config(opts, deps),
             :ok <- migrate_at_start(opts),
             :ok <- maybe_set_state_root(opts, deps),
             :ok <- maybe_set_logs_root(opts, deps),
             :ok <- maybe_set_server_host(opts, deps),
             :ok <- maybe_set_root(opts, :qa_seed, &deps.set_qa_seed_dir.(&1)) do
          maybe_set_server_port(opts, deps)
        end

      _ ->
        {:error, usage_message()}
    end
  end

  defp evaluate_run(args, deps) do
    with {:ok, issue_identifier, opts} <- parse_run_args(args),
         :ok <- validate_run_timeout(opts),
         :ok <- configure_run(opts, deps) do
      announce_run_start(issue_identifier)

      issue_identifier
      |> deps.run_one_shot.(run_options(opts))
      |> tap(&announce_run_result(issue_identifier, &1))
      |> one_shot_result()
    end
  end

  defp announce_run_start(issue_identifier) do
    IO.puts(:stderr, "▶ Running #{issue_identifier}  (logs: #{Paths.log_file()})")
  end

  defp announce_run_result(issue_identifier, {:ok, _result}),
    do: IO.puts(:stderr, "✓ #{issue_identifier} completed")

  defp announce_run_result(issue_identifier, {:timeout, _reason}),
    do: IO.puts(:stderr, "✗ #{issue_identifier} timed out")

  defp announce_run_result(_issue_identifier, _other), do: :ok

  defp parse_run_args(args) do
    case OptionParser.parse(args, strict: @run_switches) do
      {opts, [issue_identifier], []} ->
        case String.trim(issue_identifier) do
          "" -> {:error, run_usage_message(), 2}
          issue_identifier -> {:ok, issue_identifier, opts}
        end

      _ ->
        {:error, run_usage_message(), 2}
    end
  end

  defp configure_run(opts, deps) do
    with :ok <- deps.set_state_root_from_env.(),
         :ok <- deps.set_logs_root_from_env.(),
         :ok <- deps.set_secrets_key_source_from_env.(),
         :ok <- set_symphony_config(opts, deps),
         :ok <- migrate_at_start(opts),
         :ok <- maybe_set_state_root(opts, deps) do
      maybe_set_logs_root(opts, deps)
    else
      {:error, message} -> {:error, message, 2}
    end
  end

  defp run_options(opts) do
    [
      timeout_ms: parse_timeout_ms(Keyword.get(opts, :timeout)),
      no_retry: Keyword.get(opts, :no_retry, false)
    ]
  end

  defp validate_run_timeout(opts) do
    case parse_timeout_ms(Keyword.get(opts, :timeout)) do
      :invalid -> {:error, "Invalid --timeout value. Use an integer optionally followed by ms, s, m, or h.", 2}
      _timeout_ms -> :ok
    end
  end

  defp parse_timeout_ms(nil), do: nil

  defp parse_timeout_ms(raw) when is_binary(raw) do
    raw = String.trim(raw)

    case Regex.run(~r/^(\d+)(ms|s|m|h)?$/, raw) do
      [_, amount, unit] ->
        amount = String.to_integer(amount)

        case unit do
          "ms" -> amount
          "s" -> amount * 1_000
          "m" -> amount * 60_000
          "h" -> amount * 3_600_000
          "" -> amount
        end

      _ ->
        :invalid
    end
  end

  defp parse_timeout_ms(_raw), do: :invalid

  defp one_shot_result({:ok, _result}), do: {:halt, 0}
  defp one_shot_result({:timeout, _reason}), do: {:halt, 124}
  defp one_shot_result({:config_error, reason}), do: {:error, "Configuration error: #{inspect(reason)}", 2}
  defp one_shot_result({:error, reason}), do: {:error, "One-shot run failed: #{inspect(reason)}", 1}
  defp one_shot_result(other), do: {:error, "One-shot run failed: #{inspect(other)}", 1}

  defp start_runtime(deps) do
    case deps.ensure_all_started.() do
      {:ok, _started_apps} ->
        :ok

      {:error, reason} ->
        {:error, "Failed to start Symphony: #{startup_error(reason)}"}
    end
  end

  # An exception raised while the application starts comes back wrapped in the
  # application master's `:bad_return`; its message is what a person needs.
  defp startup_error({_app, {:bad_return, {_start, {:EXIT, {exception, _stacktrace}}}}}) when is_exception(exception),
    do: Exception.message(exception)

  defp startup_error(reason), do: inspect(reason)

  @spec usage_message() :: String.t()
  defp usage_message do
    "Usage: symphony init [--force]\n" <>
      "       symphony check [--migrate] [--config <path-to-symphony.yml>]\n" <>
      "       symphony config migrate [--config <path-to-symphony.yml>]\n" <>
      "       symphony config migrations\n" <>
      "       symphony dashboard [--url <control-url>]\n" <>
      "       symphony openrouter-stub [--port <port>]\n" <>
      "       symphony [--config <path-to-symphony.yml>] [--state-root <path>] [--logs-root <path>] [--host <host>|unix:<socket>] [--port <port>] [--qa-seed <dir>]\n" <>
      "       symphony pr <url-or-number> [--intent \"address review comments\"]\n" <>
      "       symphony host ssh <host name or id> [--timeout 45m] [-- command...]\n" <>
      "       symphony host screenshot <host name or id> [file.png]\n" <>
      "       symphony report --from <time> [--to <time>]\n" <>
      "       symphony run <issue-identifier> [--config <path-to-symphony.yml>] [--timeout <duration>] [--no-retry] [--state-root <path>] [--logs-root <path>]\n" <>
      "       symphony workflow preview [--file WORKFLOW.md] [--agent codex|claude] [--repo REPO_KEY] [--kind RUN_KIND]"
  end

  defp check_usage_message do
    "Usage: symphony check [--migrate] [--config <path-to-symphony.yml>]"
  end

  defp config_usage_message do
    "Usage: symphony config migrate [--config <path-to-symphony.yml>]\n" <>
      "       symphony config migrations"
  end

  defp dashboard_usage_message do
    "Usage: symphony dashboard [--url <control-url>]"
  end

  defp openrouter_stub_usage_message do
    "Usage: symphony openrouter-stub [--port <port>]"
  end

  @spec run_usage_message() :: String.t()
  defp run_usage_message do
    "Usage: symphony run <issue-identifier> [--config <path-to-symphony.yml>] [--timeout <duration>] [--no-retry] [--state-root <path>] [--logs-root <path>]"
  end

  @spec runtime_deps() :: deps()
  defp runtime_deps do
    %{
      check_config: &Config.check_repo_workflows/0,
      check_findings: &Config.check_findings/0,
      file_regular?: &File.regular?/1,
      init: &SymphonyElixir.Init.run/1,
      set_symphony_file_path: &SymphonyElixir.Workflow.set_symphony_file_path/1,
      set_state_root: &set_state_root/1,
      set_state_root_from_env: &Paths.set_state_root_from_env/0,
      set_logs_root: &set_logs_root/1,
      set_logs_root_from_env: &Paths.set_logs_root_from_env/0,
      set_secrets_key_source_from_env: &SecretsStore.set_key_source_from_env/0,
      set_hosts_port_from_env: &HostsListener.set_port_from_env/0,
      set_server_host_override: &set_server_host_override/1,
      set_server_port_override: &set_server_port_override/1,
      set_qa_seed_dir: &set_qa_seed_dir/1,
      ensure_all_started: fn -> Application.ensure_all_started(:symphony_elixir) end,
      run_one_shot: &SymphonyElixir.OneShot.run/2,
      control_url: fn -> ControlClient.control_url() end,
      run_dashboard: &run_dashboard/1,
      start_report: &ControlClient.start_report/2,
      host_ssh_handoff_folder: &HostSsh.handoff_folder/0,
      person: &person/0,
      start_operator_session: &ControlClient.start_operator_session/4,
      finish_operator_session: &ControlClient.finish_operator_session/2,
      start_openrouter_stub: &start_openrouter_stub/1
    }
  end

  # The escript has not started the application, so Bandit's own is started here. Bandit also
  # logs a port it can't bind to; the command's own error says it once, so the start logs nothing.
  defp start_openrouter_stub(port) do
    with {:ok, _started} <- Application.ensure_all_started(:bandit),
         {:ok, _pid, port} <- start_openrouter_stub_quietly(port) do
      {:ok, port}
    end
  end

  defp start_openrouter_stub_quietly(port) do
    Logger.put_process_level(self(), :none)

    try do
      OpenRouter.Stub.start_link(port: port, log: &IO.puts/1)
    after
      Logger.delete_process_level(self())
    end
  end

  defp run_dashboard(url_source) do
    TerminalDashboard.run(url_source, TerminalDashboard.runtime_deps(), [])
  end

  defp set_symphony_config(opts, deps) do
    path = symphony_config_path(opts)

    if deps.file_regular?.(path) do
      :ok = deps.set_symphony_file_path.(path)
    else
      {:error, "Symphony config file not found: #{path}"}
    end
  end

  defp symphony_config_path(opts) do
    raw = opts |> Keyword.get_values(:config) |> List.last() || @default_symphony_file
    Path.expand(raw)
  end

  defp maybe_set_state_root(opts, deps),
    do: maybe_set_root(opts, :state_root, deps.set_state_root)

  defp maybe_set_logs_root(opts, deps),
    do: maybe_set_root(opts, :logs_root, deps.set_logs_root)

  defp maybe_set_root(opts, key, setter) do
    with_last_opt(opts, key, fn raw ->
      case String.trim(raw) do
        "" -> {:error, usage_message()}
        root -> :ok = setter.(Path.expand(root))
      end
    end)
  end

  defp set_logs_root(logs_root) do
    Paths.set_logs_root(logs_root)
  end

  defp set_state_root(state_root) do
    Paths.set_state_root(state_root)
  end

  defp maybe_set_server_host(opts, deps) do
    with_last_opt(opts, :host, fn raw ->
      case String.trim(raw) do
        "" -> {:error, usage_message()}
        "unix:" -> {:error, HttpServer.empty_unix_socket_message()}
        host -> :ok = deps.set_server_host_override.(host)
      end
    end)
  end

  defp maybe_set_server_port(opts, deps) do
    with_last_opt(opts, :port, fn port ->
      if is_integer(port) and port >= 0 do
        :ok = deps.set_server_port_override.(port)
      else
        {:error, usage_message()}
      end
    end)
  end

  defp with_last_opt(opts, key, fun) do
    case Keyword.get_values(opts, key) do
      [] -> :ok
      values -> fun.(List.last(values))
    end
  end

  defp set_server_port_override(port) when is_integer(port) and port >= 0 do
    Application.put_env(:symphony_elixir, :server_port_override, port)
    :ok
  end

  # The QA server's seed (`SymphonyElixir.QaSeed`), loaded once the run store starts.
  defp set_qa_seed_dir(dir) do
    Application.put_env(:symphony_elixir, :qa_seed_dir, dir)
    :ok
  end

  defp set_server_host_override(host) when is_binary(host) do
    Application.put_env(:symphony_elixir, :server_host_override, host)
    :ok
  end

  defp packaged_args do
    packaged_args(packaged_marker(), :init.get_plain_arguments())
  end

  defp packaged_marker do
    System.get_env(@release_root_env)
  end

  # The launcher passes its arguments after `-extra`, which the VM exposes as plain
  # arguments. `marker` is the launcher's env var, unset outside a packaged build.
  @doc false
  @spec packaged_args(String.t() | nil, [charlist() | String.t()]) :: [String.t()] | :not_packaged
  def packaged_args(marker, _plain_arguments) when marker in [nil, ""], do: :not_packaged
  def packaged_args(_marker, plain_arguments), do: Enum.map(plain_arguments, &to_string/1)

  # A long-running command such as `openrouter-stub` serves from its own processes until the
  # escript is stopped. `Process.sleep/1` is typed to return, so the halt keeps this `no_return()`.
  @spec serve_until_stopped() :: no_return()
  defp serve_until_stopped do
    Process.sleep(:infinity)
    System.halt(0)
  end

  @spec wait_for_shutdown() :: no_return()
  defp wait_for_shutdown do
    case Process.whereis(SymphonyElixir.Supervisor) do
      nil ->
        IO.puts(:stderr, "Symphony supervisor is not running")
        System.halt(1)

      pid ->
        ref = Process.monitor(pid)

        receive do
          {:DOWN, ^ref, :process, ^pid, reason} ->
            case reason do
              :normal -> System.halt(0)
              _ -> System.halt(1)
            end
        end
    end
  end
end
