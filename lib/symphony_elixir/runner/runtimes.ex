defmodule SymphonyElixir.Runner.Runtimes do
  @moduledoc """
  The `runtime_add` tool the runner answers itself: a runtime the run needs and the repository's
  manifest does not declare (`node 24` in a repository that had no Node yet). The sandbox cannot
  download it (its only way out, the egress proxy, does not reach the runtimes' download hosts), so
  the host agent fills its runtime cache with it (`POST /run/runtime` on the agent socket,
  `SymphonyElixir.Runner.AgentSocket`), as it fills the manifest's runtimes before a run starts.
  The runner then refreshes the sandbox user's copy of the cache's version lists, installs the
  runtime from the cache and makes it the user's global one (`mise use --global`), so the agent's
  shell has it from its next command.

  The answer tells the agent to declare the runtime in the manifest's toolchain in its change, so
  the next run of the repository has it from its start.
  """

  alias SymphonyElixir.Runner.AgentSocket
  alias SymphonyElixir.Workspace

  @tool_name "runtime_add"
  @path "/run/runtime"
  # A fill downloads and unpacks a runtime: as long as prepare's own install may take.
  @fill_timeout_ms 15 * 60_000
  @shared_versions "/usr/local/share/mise/versions"
  @tool_spec %{
    "name" => @tool_name,
    "description" =>
      "Install a runtime this sandbox lacks (the repository's manifest does not declare it), such as node 24 or python 3.12. " <>
        "The host downloads it, since the sandbox cannot; your shell has it from your next command. " <>
        "Then declare it under the toolchain's runtimes in .symphony/manifest.yml in your change, so the next run has it from its start.",
    "inputSchema" => %{
      "type" => "object",
      "additionalProperties" => false,
      "required" => ["tool", "version"],
      "properties" => %{
        "tool" => %{"type" => "string", "description" => "The mise tool name: node, python, go, java, ruby, bun, deno, rust, ..."},
        "version" => %{"type" => "string", "description" => "The version: 24, 3.12, 1.23, latest."}
      }
    }
  }

  @type command_runner :: (String.t(), Path.t(), timeout() -> {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()})

  @doc "The tool's spec, as the runner lists it beside Symphony's tools."
  @spec tool_spec() :: map()
  def tool_spec, do: @tool_spec

  @doc "The tool's name."
  @spec tool_name() :: String.t()
  def tool_name, do: @tool_name

  @doc """
  Answers `runtime_add` with `arguments` in the sandbox whose host agent answers `socket`, for the
  agent working in `workspace`. Option `command_runner` runs a shell command (the workspace's, with
  the agent's environment, by default).
  """
  @spec call(Path.t() | nil, Path.t(), map() | nil, keyword()) :: map()
  def call(socket, workspace, arguments, options \\ []) do
    runner = Keyword.get(options, :command_runner, &run_command/3)
    tool = to_string((arguments || %{})["tool"] || "")
    version = to_string((arguments || %{})["version"] || "")

    with :ok <- fill(socket, tool, version),
         :ok <- activate(runner, workspace, "#{tool}@#{version}") do
      answer(true, %{
        "installed" => "#{tool}@#{version}",
        "next" => ~s(Declare it in .symphony/manifest.yml under the toolchain's runtimes \(#{tool}: "#{version}"\) in your change, so the next run has it from its start.)
      })
    else
      {:error, detail} -> answer(false, %{"error" => %{"code" => "runtime_not_installed", "detail" => detail}})
    end
  end

  defp fill(socket, tool, version) do
    case AgentSocket.request(socket, "POST", @path, %{"tool" => tool, "version" => version}, timeout_ms: @fill_timeout_ms) do
      {:ok, 200, _body} -> :ok
      {:ok, status, body} -> {:error, "The host did not install #{tool}@#{version} (#{status}): #{String.trim(body)}"}
      {:error, reason} -> {:error, "The host agent could not be asked: #{inspect(reason)}"}
    end
  end

  defp activate(runner, workspace, tool) do
    command =
      ~s(mkdir -p "$HOME/.cache/mise" && cp -R #{@shared_versions}/. "$HOME/.cache/mise/" 2>/dev/null; ) <>
        "mise install #{tool} && mise use --global #{tool}"

    case runner.(command, workspace, @fill_timeout_ms) do
      {:ok, {_output, 0}} -> :ok
      {:ok, {output, status}} -> {:error, "mise could not install #{tool} from the host's cache (exit #{status}): #{String.trim(output)}"}
      {:timeout, output} -> {:error, "mise did not install #{tool} in time: #{String.trim(output)}"}
      {:error, reason} -> {:error, "mise could not run: #{inspect(reason)}"}
    end
  end

  defp answer(success, body), do: %{"output" => Jason.encode!(body), "success" => success}

  defp run_command(command, workspace, timeout_ms), do: Workspace.run_step_command(command, workspace, nil, %{}, timeout_ms)
end
