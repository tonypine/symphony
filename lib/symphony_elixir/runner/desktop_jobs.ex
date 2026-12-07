defmodule SymphonyElixir.Runner.DesktopJobs do
  @moduledoc """
  A remote run's Window tests on a macOS host (`SymphonyElixir.PhaseSteps.WindowTests`): the
  sandbox cannot reach the desktop, so each test runs as a desktop job of the host agent, which runs
  it as the desktop user `symphony-desktop` (and refuses while anyone else is at the desktop), under
  the sandbox's profile, while it holds the host's desktop lock (the one a QA pass on that host
  takes too).

  The runner knows a step must run this way by its kind: the Window tests step
  (`SymphonyElixir.Config.Schema.Phases.window_tests_command/0`), on a macOS host whose agent
  serves the desktop socket beside the runner's control socket (`socket_path/1`). Nothing in the
  repository's manifest marks it. The walk hands `run/4` to the step as its way to run the tests
  (`SymphonyElixir.Runner.Walk`).

  Each selected test's `run` line is split into its words and sent to `POST /run/desktop` on the
  socket as `{argv, cwd, timeout}`, with the workspace's `macos/` as `cwd` and what is left of the
  step's time as `timeout`; the job's output and exit status are the test's. The host runs only
  what a window test is, `xcodebuild test -project <a project in the sandbox's repo>` (the XCUITest
  project the manifest's prepare makes with XcodeGen, `macos/UITests`): a test whose line it
  refuses (422), or a socket that does not answer, could not run, and the step stops on its
  question rather than pass. With no `SYMPHONY_QA_APP` the Director's window tests launch the
  Symphony.app their scheme builds in `macos/build`.
  """

  @socket "desktop.sock"
  @output_limit 16_000
  @slack_ms 30_000

  @typedoc "How the tests ended, as `WindowTests` reads a run of them."
  @type result ::
          {:done, String.t(), non_neg_integer()} | {:timeout, String.t()} | {:could_not_run, String.t(), String.t()}

  @doc "The desktop socket the host agent serves beside the runner's control socket `control_path`."
  @spec socket_path(Path.t()) :: Path.t()
  def socket_path(control_path), do: Path.join(Path.dirname(control_path), @socket)

  @doc """
  Runs `tests` (`t:SymphonyElixir.PhaseSteps.WindowTests.entry/0`) one after the other as desktop
  jobs through `socket`, from the workspace's `macos/`, until `deadline` (monotonic milliseconds),
  and answers with every test's output: `{:done, output, 0}` when all passed, the first failing
  test's status otherwise. `options`: `req_options` (more options for `Req`, for tests).
  """
  @spec run(Path.t(), map(), [map()], integer(), keyword()) :: result()
  def run(socket, context, tests, deadline, options \\ []) do
    cwd = Path.join(context.workspace, "macos")
    run_each(socket, cwd, tests, deadline, options, "Window tests as desktop jobs of this host, from macos/\n", 0)
  end

  defp run_each(_socket, _cwd, [], _deadline, _options, output, status), do: {:done, output, status}

  defp run_each(socket, cwd, [test | rest], deadline, options, output, status) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 1_000)
    output = output <> "\n== #{test.script} (in macos/: #{test.run})\n"

    case post(socket, %{argv: OptionParser.split(test.run), cwd: cwd, timeout: div(remaining + 999, 1_000)}, remaining + @slack_ms, options) do
      {:ok, 200, %{"timed_out" => true} = result} ->
        {:timeout, output <> printed(result) <> "(#{test.script} gave no result before the step's timeout)\n"}

      {:ok, 200, %{"status" => test_status} = result} when is_integer(test_status) ->
        output = output <> printed(result) <> status_line(test_status)
        run_each(socket, cwd, rest, deadline, options, output, if(status == 0, do: test_status, else: status))

      {:ok, 422, body} ->
        {:could_not_run, "the host does not run the #{test.title} as a desktop job: #{error(body)}", output}

      {:ok, code, body} ->
        {:could_not_run, "the host's desktop jobs could not run the #{test.title} (HTTP #{code}): #{error(body)}", output}

      {:error, reason} ->
        {:could_not_run, "the host's desktop jobs could not be reached to run the #{test.title}: #{reason}", output}
    end
  end

  defp post(socket, body, timeout_ms, options) do
    request =
      [url: "http://localhost/run/desktop", unix_socket: socket, json: body, receive_timeout: timeout_ms, retry: false]
      |> Keyword.merge(Keyword.get(options, :req_options, []))

    case Req.post(request) do
      {:ok, %Req.Response{status: status, body: body}} -> {:ok, status, body}
      {:error, exception} -> {:error, Exception.message(exception)}
    end
  end

  defp printed(%{"output" => output}) when is_binary(output), do: output |> limit() |> line_ended()
  defp printed(_result), do: ""

  defp limit(output) when byte_size(output) > @output_limit, do: "…" <> binary_part(output, byte_size(output) - @output_limit, @output_limit)
  defp limit(output), do: output

  defp line_ended(""), do: ""
  defp line_ended(output), do: if(String.ends_with?(output, "\n"), do: output, else: output <> "\n")

  defp status_line(0), do: "(passed)\n"
  defp status_line(status), do: "(failed: exit status #{status})\n"

  defp error(%{"error" => error}) when is_binary(error), do: error
  defp error(body), do: inspect(body)
end
