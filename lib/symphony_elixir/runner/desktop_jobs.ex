defmodule SymphonyElixir.Runner.DesktopJobs do
  @moduledoc """
  A remote run's end-to-end suites that need the desktop, on a macOS host
  (`SymphonyElixir.PhaseSteps.EndToEndTests`): the sandbox cannot reach the desktop, so each
  product's suite (`products[].e2e` with `needs: [desktop]`) runs as a desktop job of the host agent,
  which builds it (`xcodebuild build-for-testing`) as the sandbox's user under the sandbox's
  profile, then runs its tests (`xcodebuild test-without-building`) as the desktop user
  `symphony-desktop` (and refuses while anyone else is at the desktop) while it holds the host's
  desktop lock (the one a QA pass on that host takes too).

  The runner knows a suite must run this way by its manifest's `needs`, in the End-to-end tests
  step (`SymphonyElixir.Config.Schema.Phases.e2e_tests_command/0`), on a macOS host whose agent
  serves the desktop socket beside the runner's control socket (`socket_path/1`). The walk hands
  `run/5` to the step as its way to run them (`SymphonyElixir.Runner.Walk`).

  Each suite's `run` line is split into its words and sent to `POST /run/desktop` on the socket as
  `{argv, cwd, timeout, grants}`, with the product's path in the workspace as `cwd`, what is left of
  the step's time as `timeout` and the suite's `e2e.grants` (the OS grants its UI test runner needs,
  which the host gives it while the tests run) as `grants`; the job's output and exit status are the suite's. The host runs only
  what an XCUITest suite is, `xcodebuild test -project <a project in the sandbox's repo>` (for
  Symphony.app the project the manifest's prepare makes with XcodeGen, `macos/UITests`): a suite
  whose line it refuses (422), or a socket that does not answer, could not run, and the step stops
  on its question rather than pass. With no `SYMPHONY_QA_APP` the Director's suite launches the
  Symphony.app its scheme builds in `macos/build`.
  """

  alias SymphonyElixir.PhaseSteps.EndToEndTests
  alias SymphonyElixir.RepoManifest.Product

  @socket "desktop.sock"
  # The most of one suite's output the step's output keeps, its end.
  @output_limit 256_000
  @slack_ms 30_000

  @doc "The desktop socket the host agent serves beside the runner's control socket `control_path`."
  @spec socket_path(Path.t()) :: Path.t()
  def socket_path(control_path), do: Path.join(Path.dirname(control_path), @socket)

  @doc """
  Runs the end-to-end suites of `products` (`t:SymphonyElixir.RepoManifest.Product.t/0`, each with
  an `e2e`) one after the other as desktop jobs through `socket`, each from its product's path in the
  workspace, until `deadline` (monotonic milliseconds), and answers each product with its suite's
  exit status and all it printed, and every suite's output, each cut to its last 256,000 bytes
  (`t:SymphonyElixir.PhaseSteps.EndToEndTests.ran/0`). `options`: `req_options` (more options for
  `Req`, for tests).
  """
  @spec run(Path.t(), map(), [Product.t()], integer(), keyword()) :: EndToEndTests.ran()
  def run(socket, context, products, deadline, options \\ []) do
    run_each(socket, context.workspace, products, deadline, options, "End-to-end suites as desktop jobs of this host\n", [])
  end

  defp run_each(_socket, _workspace, [], _deadline, _options, output, results), do: {:ok, Enum.reverse(results), output}

  defp run_each(socket, workspace, [product | rest], deadline, options, output, results) do
    remaining = max(deadline - System.monotonic_time(:millisecond), 1_000)
    output = output <> "\n== #{product.name} (in #{product.path}/: #{product.e2e.run})\n"

    job = %{
      argv: OptionParser.split(product.e2e.run),
      cwd: Path.join(workspace, product.path),
      timeout: div(remaining + 999, 1_000),
      grants: product.e2e.grants
    }

    case post(socket, job, remaining + @slack_ms, options) do
      {:ok, 200, %{"timed_out" => true} = result} ->
        {:timeout, output <> limit(printed(result)) <> "(#{product.name}'s suite gave no result before the step's timeout)\n"}

      {:ok, 200, %{"status" => suite_status} = result} when is_integer(suite_status) ->
        printed = printed(result)
        output = output <> limit(printed) <> status_line(suite_status)
        run_each(socket, workspace, rest, deadline, options, output, [{product, suite_status, printed} | results])

      {:ok, 422, body} ->
        {:could_not_run, "the host does not run the #{product.name} end-to-end suite as a desktop job: #{error(body)}", output}

      {:ok, code, body} ->
        {:could_not_run, "the host's desktop jobs could not run the #{product.name} end-to-end suite (HTTP #{code}): #{error(body)}", output}

      {:error, reason} ->
        {:could_not_run, "the host's desktop jobs could not be reached to run the #{product.name} end-to-end suite: #{reason}", output}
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

  defp printed(%{"output" => output}) when is_binary(output), do: line_ended(output)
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
