defmodule SymphonyElixir.Runner do
  @moduledoc """
  The runner: the second release of this project (`mix release runner`), which runs one ticket's
  run inside its sandbox on a host VM and reports to Symphony's Run API.

  The host agent starts it as

      symphony_runner start --spec <path> --control <unix socket path>

  (`rel/runner/overlays/bin/symphony_runner`, which calls `main/3`). The spec is the run spec
  (`SymphonyElixir.RemoteRuns.RunSpec`) as JSON; the runner reads it and deletes the file. It
  holds no secret: the run token comes in the environment as `SYMPHONY_RUN_TOKEN`, and every
  credential the spec names (`credentials`, such as `CLAUDE_CODE_OAUTH_TOKEN`) must be set in the
  environment too; a missing one is refused by its name, and no value is ever printed.

  The runner then starts its tree (`SymphonyElixir.Runner.Application`), with its report buffer
  in `<home>/.symphony-runner/<run_id>`, and runs until the run ends: the host agent stops or
  cancels it on the control socket, Symphony refuses its reports, or the runner's own processes
  fail beyond their supervisor's restarts. The exit status is 0 for a
  run stopped or cancelled, 1 for a run that failed or could not start, and 2 for a wrong command
  line. A tree that cannot start (a control socket that cannot be bound, a buffer directory that
  cannot be written) is a run that could not start.
  """

  alias SymphonyElixir.Runner.ReportBuffer

  @usage "usage: symphony_runner start --spec <path> --control <unix socket path>"
  @run_token_variable "SYMPHONY_RUN_TOKEN"

  @typedoc "How a run ends."
  @type outcome :: :stopped | :cancelled | {:reports_refused, term()} | {:crashed, term()}

  @typedoc "What `run/2` answers: how the run ended, or why it could not start."
  @type result :: {:ended, outcome()} | {:usage, String.t()} | {:error, String.t()}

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
  (reads an environment variable) and `req_options` for the Run API client.
  """
  @spec run([String.t()], keyword()) :: result()
  def run(argv, options) do
    env = Keyword.get(options, :env, &System.get_env/1)

    with {:ok, spec_path, control_path} <- parse(argv),
         {:ok, spec} <- read_spec(spec_path),
         {:ok, run_token} <- credentials(spec, env) do
      owner = self()
      reference = make_ref()
      trapping? = Process.flag(:trap_exit, true)

      started =
        SymphonyElixir.Runner.Application.start(:normal,
          directory: Path.join(Keyword.get(options, :directory) || ReportBuffer.default_directory(), spec["run_id"]),
          control_path: control_path,
          api_url: spec["api_url"],
          run_token: fn -> run_token end,
          req_options: Keyword.get(options, :req_options, []),
          on_end: fn outcome -> send(owner, {reference, outcome}) end
        )

      result =
        case started do
          {:ok, supervisor} -> {:ended, await_end(supervisor, reference)}
          {:error, reason} -> {:error, "the runner could not start: #{inspect(reason)}"}
        end

      receive do: ({:EXIT, _supervisor, _reason} -> :ok), after: (0 -> :ok)
      Process.flag(:trap_exit, trapping?)
      result
    end
  end

  defp await_end(supervisor, reference) do
    receive do
      {^reference, outcome} ->
        Supervisor.stop(supervisor)
        outcome

      {:EXIT, ^supervisor, reason} ->
        {:crashed, reason}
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

  defp exit_status({:ended, {:reports_refused, reason}}) do
    IO.puts(:stderr, "symphony_runner: Symphony refused the run's reports (#{inspect(reason)})")
    1
  end

  defp exit_status({:ended, {:crashed, reason}}) do
    IO.puts(:stderr, "symphony_runner: the runner's processes failed (#{inspect(reason)})")
    1
  end

  defp exit_status({:ended, _stopped_or_cancelled}), do: 0

  defp exit_status({:usage, message}) do
    IO.puts(:stderr, message)
    2
  end

  defp exit_status({:error, message}) do
    IO.puts(:stderr, "symphony_runner: #{message}")
    1
  end
end
