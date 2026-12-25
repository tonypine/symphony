defmodule SymphonyElixir.Runner do
  @moduledoc """
  The runner: the second release of this project (`mix release runner`), which runs one ticket's
  run inside its sandbox on a host VM and reports to Symphony's Run API.

  The host agent starts it as

      symphony_runner start --spec <path> --control <unix socket path>

  and `symphony_runner version` prints the runner tree it was built from
  (`SymphonyElixir.BuildInfo.runner_tree/0`), the tree its host fetched it by.

  (`rel/runner/overlays/bin/symphony_runner`, which calls `main/3`). The spec is the run spec
  (`SymphonyElixir.RemoteRuns.RunSpec`) as JSON; the runner reads it and deletes the file. It
  holds no secret: the run token comes in the environment as `SYMPHONY_RUN_TOKEN`, and every
  credential the spec names (`credentials`, such as `CLAUDE_CODE_OAUTH_TOKEN`) must be set in the
  environment too; a missing one is refused by its name, and no value is ever printed. In a
  sandbox every call to Symphony goes through the sandbox's egress proxy
  (`SymphonyElixir.Runner.EgressProxy`, read from `https_proxy` / `HTTPS_PROXY`), which tunnels
  HTTPS only: a runner with a proxy whose spec's `api_url` is not `https://` does not start
  ("Symphony's address is not HTTPS; a sandbox reaches Symphony only over HTTPS"), nor does one
  whose proxy variable is not a usable proxy address, rather than call Symphony directly. Its git commands
  inherit the same variables, which git reads itself.

  The certificates those calls trust are the file `SSL_CERT_FILE` names when it is set, as git and
  curl read it: a macOS sandbox reaches no keychain, so OTP finds no system certificate there
  (`:public_key.cacerts_get/0` fails) and every call to Symphony would raise. The host agent names
  the system's bundle in that variable. A runner whose `SSL_CERT_FILE` names no readable file does
  not start; one with no such variable trusts what OTP finds, as on a Linux host.

  Before any command runs, the runner points the tools' per-user state (Mix, Hex, rebar, Go, npm,
  RubyGems) at the sandbox user's home (`SymphonyElixir.Runner.ToolHomes`): mise would point some
  of them into the host's read-only runtime cache. It also writes the env file of the agent's shell
  (`SymphonyElixir.Runner.Runtimes.write_env_file/1`), which gives that shell alone its own `python3`.

  The runner then starts its tree (`SymphonyElixir.Runner.Application`), with its report buffer
  in `<home>/.symphony-runner/<run_id>`, and walks the run (`SymphonyElixir.Runner.Walk`: prepare
  the workspace, then the step list) until the run ends: the walk ends (`{:walked, result}`, once
  Symphony has its reports, `run.finished` among them, or refused them for good: a runner whose
  Symphony is down, for an update or longer, waits for it to come back, so a run that ended
  meanwhile is recorded with its own end and never as lost; a stop from the host agent bounds that
  wait, a cancel ends it), the host agent stops
  it (the walk stops at its step and keeps the workspace) or cancels it on the control socket,
  Symphony refuses its reports, or the runner's own processes fail beyond their supervisor's
  restarts. A stopped run reports `run.finished` as `stopped` before it exits, so Symphony frees
  what the run held on the host, and a walk that crashed reports it `failed`, with why. A walk that was killed or crashed left the agent's sessions unsent: the
  runner sends them before that report (`SymphonyElixir.Runner.SessionTranscripts.send_after_walk/2`). The exit status is 0 for a run handed off, stopped or cancelled, 1
  for a run that failed or could not start, and 2 for a wrong command line. A tree that cannot start (a control socket that cannot be bound, a buffer directory that
  cannot be written) is a run that could not start.
  """

  alias SymphonyElixir.BuildInfo
  alias SymphonyElixir.Runner.AppEnvironment
  alias SymphonyElixir.Runner.{DesktopJobs, EgressProxy, Mcp, ReportBuffer, RunApiClient}
  alias SymphonyElixir.Runner.{Runtimes, SecretRedaction, SessionTranscripts, ToolHomes, UiSessions, Walk}

  @usage "usage: symphony_runner start --spec <path> --control <unix socket path> | symphony_runner version"
  @run_token_variable "SYMPHONY_RUN_TOKEN"
  @ca_bundle_variable "SSL_CERT_FILE"
  @symphony_not_https "Symphony's address is not HTTPS; a sandbox reaches Symphony only over HTTPS"
  # A stopped walk closes its QA pass (`UiSessions.longest_close_ms/0`), then waits for its harness (10 s)
  # and for its app services' removal (30 s), and reports its end: what it has for all but the first.
  @stop_wait_past_close_ms 60_000
  @stop_delivery_wait_ms 30_000
  # An ended run's reports are awaited until Symphony takes or refuses them, never a timer: a stop
  # from the host agent bounds the wait to @stop_delivery_wait_ms, a cancel ends it.
  @delivery_wait_ms :infinity

  @typedoc "How a run ends."
  @type outcome :: {:walked, Walk.result()} | :stopped | :cancelled | {:reports_refused, term()} | {:crashed, term()}

  @typedoc "What `run/2` answers: how the run ended, or why it could not start, or the runner tree `version` asks for."
  @type result :: {:ended, outcome()} | {:usage, String.t()} | {:error, String.t()} | {:version, String.t() | nil}

  @doc """
  The release's entry point (`bin/symphony_runner` calls it with the command line's arguments and
  `erlang:halt/1`): runs with `argv` (`run/2` with `options`), says on stderr why when the run did
  not end cleanly, and calls `halt` with the exit status.
  """
  @spec main([String.t()], (non_neg_integer() -> term()), keyword()) :: term()
  def main(argv, halt, options \\ []) do
    argv |> run(options) |> exit_status() |> halt.()
  end

  @doc """
  Reads the spec `argv` names, starts the runner's tree and waits until the run ends. Options, for
  tests: `directory` (where run buffers go, `ReportBuffer.default_directory/0` by default), `env`
  (reads an environment variable, the egress proxy's among them), `req_options` for the Run API
  client (after the egress proxy's), `walk` (walks the spec
  in the calling process, `Walk.run/2` by default), `walk_options` (more options for `Walk.run/2`),
  `stop_wait_ms`, how long a stopped walk may
  take to end before it is killed (by default longer than all it closes may take: `UiSessions.longest_close_ms/0` and a minute),
  `stop_delivery_wait_ms`, how long a stopped run's last reports may take to reach Symphony (30 seconds
  by default, `stop_wait_ms` when that is shorter), and `delivery_wait_ms`, how long an ended walk's last reports may
  take to reach Symphony before the run ends without them (until Symphony takes or refuses them by
  default; a stop meanwhile bounds the wait to `stop_delivery_wait_ms`, a cancel ends it), and
  `set_tool_homes`, which points the run's tools at folders of the sandbox user's home
  (`ToolHomes.set/0` by default), and `write_agent_env`, which writes the env file of the agent's
  shell (`Runtimes.write_env_file/0` by default; the run does not start without it). `close_apps` stops the apps of the QA pass a walk that was killed (a
  cancel, a crash, a stop that did not end in time) may have left running, before the runner
  reports or exits (`AppEnvironment.close_owned/1` by default): a walk that ends closes its own. `version` answers the runner tree (`runner_tree`, a function, `BuildInfo.runner_tree/0`
  by default).
  """
  @spec run([String.t()], keyword()) :: result()
  def run(["version"], options), do: {:version, Keyword.get(options, :runner_tree, &BuildInfo.runner_tree/0).()}

  def run(argv, options) do
    env = Keyword.get(options, :env, &System.get_env/1)

    with {:ok, spec_path, control_path} <- parse(argv),
         {:ok, spec} <- read_spec(spec_path),
         {:ok, run_token} <- credentials(spec, env),
         {:ok, proxy_options} <- proxy_options(spec, env),
         {:ok, connection_options} <- trusting(proxy_options, env),
         :ok <- Keyword.get(options, :write_agent_env, &Runtimes.write_env_file/0).() do
      # Before any command runs: the tools' homes are the sandbox user's, never the runtime cache's.
      Keyword.get(options, :set_tool_homes, &ToolHomes.set/0).()
      read_run_token = fn -> run_token end
      # Before anything is sent: no request carries one.
      :ok = SecretRedaction.hold(Mcp.secret_values(spec))
      owner = self()
      reference = make_ref()
      trapping? = Process.flag(:trap_exit, true)

      started =
        SymphonyElixir.Runner.Application.start(:normal,
          directory: Path.join(Keyword.get(options, :directory) || ReportBuffer.default_directory(), spec["run_id"]),
          control_path: control_path,
          api_url: spec["api_url"],
          run_token: read_run_token,
          req_options: connection_options ++ Keyword.get(options, :req_options, []),
          on_end: fn outcome -> send(owner, {reference, outcome}) end
        )

      walk_options =
        [run_token: read_run_token, desktop_socket: DesktopJobs.socket_path(control_path), agent_socket: UiSessions.agent_socket_path(control_path)] ++ Keyword.get(options, :walk_options, [])

      walk = Keyword.get(options, :walk, fn spec -> Walk.run(spec, walk_options) end)
      run_walk = fn -> walk.(spec) end
      send_sessions = fn -> SessionTranscripts.send_after_walk(spec, walk_options) end

      result =
        case started do
          {:ok, supervisor} ->
            {:ended, walk_to_the_end(supervisor, {owner, reference}, spec["run_id"], run_walk, options, send_sessions)}

          {:error, reason} ->
            {:error, "the runner could not start: #{inspect(reason)}"}
        end

      flush_exits()
      Process.flag(:trap_exit, trapping?)
      result
    end
  end

  # The walk runs in a process of its own, so a stop or a cancel can end it while it works.
  # `send_sessions` sends what a walk that did not end by itself left unsent of the agent's sessions.
  defp walk_to_the_end(supervisor, {owner, reference}, run_id, walk, options, send_sessions) do
    walker = spawn_link(fn -> send(owner, {reference, {:walked, walk.()}}) end)

    waits = options |> waits() |> Map.merge(%{close_apps: Keyword.get(options, :close_apps, &AppEnvironment.close_owned/0), send_sessions: send_sessions})
    await_end(supervisor, reference, walker, waits, run_id)
  end

  @doc """
  How long the runner waits, in ms, `options` over the defaults (`run/2`): for a stopped walk to end
  (`stop_ms`, longer than all it closes may take), then for its last reports (`stop_delivery_ms`), and for
  an ended walk's (`delivery_ms`).
  """
  @spec waits(keyword()) :: %{stop_ms: timeout(), stop_delivery_ms: timeout(), delivery_ms: timeout()}
  def waits(options) do
    stop_ms = Keyword.get(options, :stop_wait_ms, UiSessions.longest_close_ms() + @stop_wait_past_close_ms)

    %{
      stop_ms: stop_ms,
      stop_delivery_ms: Keyword.get(options, :stop_delivery_wait_ms, min(stop_ms, @stop_delivery_wait_ms)),
      delivery_ms: Keyword.get(options, :delivery_wait_ms, @delivery_wait_ms)
    }
  end

  defp await_end(supervisor, reference, walker, waits, run_id) do
    outcome =
      receive do
        {^reference, {:walked, _result} = walked} ->
          await_delivered(reference, waits.delivery_ms, waits)
          walked

        {^reference, :stopped} ->
          await_stopped_walk(reference, walker, waits, run_id)

        {^reference, outcome} ->
          kill(walker)
          waits.close_apps.()
          outcome

        {:EXIT, ^walker, reason} ->
          waits.close_apps.()
          report_crashed(run_id, reason, waits.send_sessions)
          await_delivered(reference, waits.delivery_ms, waits)
          {:crashed, reason}

        {:EXIT, ^supervisor, reason} ->
          kill(walker)
          waits.close_apps.()
          {:crashed, reason}
      end

    if Process.alive?(supervisor), do: Supervisor.stop(supervisor)
    outcome
  end

  # A stopped walk ends at its step, keeps the workspace and reports `run.finished` as `stopped`; one
  # that does not stop in time is killed, and the runner reports it stopped in its place. Either way
  # that last report reaches Symphony before the runner exits, as an ended walk's does.
  defp await_stopped_walk(reference, walker, waits, run_id) do
    Walk.stop(walker)

    receive do
      {^reference, {:walked, _result}} -> :ok
    after
      waits.stop_ms ->
        kill(walker)
        waits.close_apps.()
        report_stopped(run_id, waits.send_sessions)
    end

    await_delivered(reference, min(waits.delivery_ms, waits.stop_delivery_ms), waits)
    :stopped
  end

  # The walk may have reported its end just before it was killed: the run's end is reported once.
  defp report_stopped(run_id, send_sessions) do
    unless ReportBuffer.reported?("run.finished") do
      send_sessions.()
      ReportBuffer.append("run.finished", %{run_id: run_id, outcome: "stopped"}, nil)
    end

    :ok
  end

  # A walk that crashed reported no end: the runner reports it failed, with why, so Symphony ends the
  # run now rather than once its host reports the runner gone. The reason is the crash's as the
  # runner prints it, which never holds the run token (`Runner.main/3`), cut to a bounded length.
  defp report_crashed(run_id, reason, send_sessions) do
    unless ReportBuffer.reported?("run.finished") do
      send_sessions.()
      error = "The runner's walk crashed: " <> (reason |> Exception.format_exit() |> SecretRedaction.first_characters(2_000))
      ReportBuffer.append("run.finished", %{run_id: run_id, outcome: "failed", error: error}, nil)
    end

    :ok
  end

  # The walker's exit is awaited, so it never reaches this process once it stops trapping exits.
  defp kill(walker) do
    Process.exit(walker, :kill)

    receive do
      {:EXIT, ^walker, _reason} -> :ok
    end
  end

  # The walk's last reports, `run.finished` among them, reach Symphony before the runner exits, for
  # up to `wait_ms`. The host agent is heard meanwhile: a stop leaves them `stop_delivery_ms` more at most,
  # a cancel ends the wait, so a run whose reports Symphony does not take still ends when told to.
  defp await_delivered(reference, wait_ms, waits) do
    runner = self()
    delivery = Process.spawn(fn -> send(runner, {:delivered, self(), delivered()}) end, [:link, :monitor])
    await_delivery(reference, delivery, wait_ms, waits)
  end

  # A client that is gone delivers nothing more: the wait is over.
  defp delivered do
    RunApiClient.await_delivered(RunApiClient, :infinity)
  catch
    :exit, _gone -> :gone
  end

  defp await_delivery(reference, {delivery_pid, delivery_monitor} = delivery, wait_ms, waits) do
    receive do
      {:delivered, ^delivery_pid, _delivered_or_refused} ->
        Process.demonitor(delivery_monitor, [:flush])
        Process.unlink(delivery_pid)
        :ok

      {^reference, :stopped} ->
        await_delivery(reference, delivery, min(wait_ms, waits.stop_delivery_ms), waits)

      {^reference, :cancelled} ->
        end_delivery(delivery)
    after
      wait_ms ->
        end_delivery(delivery)
    end
  end

  defp end_delivery({delivery_pid, delivery_monitor}) do
    Process.unlink(delivery_pid)
    Process.exit(delivery_pid, :kill)
    Process.demonitor(delivery_monitor, [:flush])
    :ok
  end

  defp flush_exits do
    receive do
      {:EXIT, _pid, _reason} -> flush_exits()
    after
      0 -> :ok
    end
  end

  defp parse(["start" | rest]) do
    with {parsed, [], []} <- OptionParser.parse(rest, strict: [spec: :string, control: :string]),
         spec when is_binary(spec) <- parsed[:spec],
         control when is_binary(control) <- parsed[:control] do
      {:ok, spec, control}
    else
      _wrong -> {:usage, @usage}
    end
  end

  defp parse(_argv), do: {:usage, @usage}

  # The spec is deleted once read, whatever it holds.
  defp read_spec(path) do
    case File.read(path) do
      {:ok, contents} ->
        File.rm(path)
        decode_spec(contents)

      {:error, reason} ->
        {:error, "could not read the spec #{path}: #{:file.format_error(reason)}"}
    end
  end

  defp decode_spec(contents) do
    case Jason.decode(contents) do
      {:ok, %{"run_id" => run_id, "api_url" => api_url} = spec} when is_binary(run_id) and is_binary(api_url) -> {:ok, spec}
      {:ok, _other} -> {:error, "the spec names no run_id or api_url"}
      {:error, _reason} -> {:error, "the spec is not JSON"}
    end
  end

  defp credentials(spec, env) do
    missing = spec |> Map.get("credentials", []) |> Enum.reject(&env.(&1))

    cond do
      is_nil(env.(@run_token_variable)) -> {:error, "#{@run_token_variable} is not set"}
      missing != [] -> {:error, "credentials named in the spec are not set: #{Enum.join(missing, ", ")}"}
      true -> {:ok, env.(@run_token_variable)}
    end
  end

  # Behind its sandbox's egress proxy the runner reaches Symphony only over HTTPS: the proxy
  # tunnels CONNECT and nothing else (`SymphonyElixir.Runner.EgressProxy`).
  defp proxy_options(spec, env) do
    case EgressProxy.req_options(env) do
      {:ok, []} -> {:ok, []}
      {:ok, proxy_options} -> if URI.parse(spec["api_url"]).scheme == "https", do: {:ok, proxy_options}, else: {:error, @symphony_not_https}
      {:error, reason} -> {:error, reason}
    end
  end

  # The CA bundle the environment names (`SSL_CERT_FILE`) is what the calls to Symphony trust: in a
  # macOS sandbox OTP finds no system certificate, and Mint raises on every call.
  defp trusting(req_options, env) do
    case env.(@ca_bundle_variable) do
      unset when unset in [nil, ""] ->
        {:ok, req_options}

      path ->
        if File.regular?(path) do
          connect_options = Keyword.get(req_options, :connect_options, []) ++ [transport_opts: [cacertfile: path]]
          {:ok, Keyword.put(req_options, :connect_options, connect_options)}
        else
          {:error, "the CA bundle #{@ca_bundle_variable} names is not a file: the runner could not verify Symphony's certificate"}
        end
    end
  end

  defp exit_status({:ended, {:reports_refused, reason}}) do
    IO.puts(:stderr, "symphony_runner: Symphony refused the run's reports (#{inspect(reason)})")
    1
  end

  defp exit_status({:ended, {:crashed, reason}}) do
    IO.puts(:stderr, "symphony_runner: the runner's processes failed (#{inspect(reason)})")
    1
  end

  defp exit_status({:ended, {:walked, {:failed, step_id, _reason}}}) do
    IO.puts(:stderr, "symphony_runner: the run failed at its #{step_id} step")
    1
  end

  defp exit_status({:ended, _handed_off_stopped_or_cancelled}), do: 0

  defp exit_status({:version, nil}) do
    IO.puts(:stderr, "symphony_runner: this build records no runner tree")
    1
  end

  defp exit_status({:version, tree}) do
    IO.puts(tree)
    0
  end

  defp exit_status({:usage, message}) do
    IO.puts(:stderr, message)
    2
  end

  defp exit_status({:error, message}) do
    IO.puts(:stderr, "symphony_runner: #{message}")
    1
  end
end
