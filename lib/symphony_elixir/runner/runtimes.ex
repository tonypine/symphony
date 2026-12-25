defmodule SymphonyElixir.Runner.Runtimes do
  @moduledoc """
  The `runtime_add` tool the runner answers itself: a runtime the run needs and the repository's
  manifest does not declare (`node 24` in a repository that had no Node yet). The sandbox cannot
  download it (its only way out, the egress proxy, does not reach the runtimes' download hosts), so
  the host agent fills its runtime cache with it (`POST /run/runtime` on the agent socket,
  `SymphonyElixir.Runner.AgentSocket`), as it fills the manifest's runtimes before a run starts.
  The runner then refreshes the sandbox user's copy of the cache's version lists, installs the
  runtime from the cache and adds it to the agent's runtimes (`activate/1`), so the agent's shell
  has it from its next command.

  The agent's runtimes are the manifest's (`SymphonyElixir.Runner.Prepare` activates them) and the
  ones added: Claude Code sources its env file (`CLAUDE_ENV_FILE`, `env_file/0`) before each of the
  agent's commands, and the file puts them on the command's PATH (`mise env`). Neither mise's shims
  nor its global config serve: both are the image's, root's.

  The file also puts the agent's own Python on that PATH (`agent_python_folder/0`): `python3` for
  the scripts it writes, in every run, whatever the manifest declares. It is on no other PATH. A
  command of the repository's (`run_tests`, `run_checks`, the machine steps, the app environment)
  runs on the runner's PATH and never reads this file, so a Python the repository needs and does not
  declare still counts as missing there (`SymphonyElixir.Runner.MissingRuntimes`). A Python among
  the run's runtimes comes before the agent's own. The runner writes the file before a run's walk
  starts (`write_env_file/1`), so the first command has it.

  A login shell the agent starts (`bash -lc`) loses that PATH: Debian's `/etc/profile` sets it anew, and
  macOS's puts the system's folders first. So the file also exports it as `SYMPHONY_AGENT_PATH`, which
  only the agent's shell has, and the profile sets it back: the run image's
  `/etc/profile.d/symphony-agent-path.sh`, and in a coding run `path.sh`
  (`SymphonyElixir.Runner.TestCommandWrappers`). The runner's own login shells have no such variable.

  The same file exports the run's variables (`set_variables/2`): the addresses of the services
  started for it (`SymphonyElixir.Runner.RunServices`), so each of the agent's commands has them.

  The answer tells the agent to declare the runtime in the manifest's toolchain in its change, so
  the next run of the repository has it from its start.
  """

  alias SymphonyElixir.AgentTools.FailureAnswer
  alias SymphonyElixir.Runner.{AgentSocket, Prepare, ReportBuffer}
  alias SymphonyElixir.Workspace

  @tool_name "runtime_add"
  @path "/run/runtime"
  # A fill downloads and unpacks a runtime: as long as prepare's own install may take.
  @fill_timeout_ms 15 * 60_000
  @shared_versions "/usr/local/share/mise/versions"
  # Off the default PATH of the run image (images/run/Dockerfile) and of a macOS host's VMs
  # (host_agent/internal/sandbox/macuser/vmsetup.go), which install it there.
  @agent_python_folder "/opt/symphony/agent-tools/python/bin"
  @tool_pattern ~r/\A[a-z0-9][a-z0-9-]*\z/
  @version_pattern ~r/\A[A-Za-z0-9][A-Za-z0-9._+-]*\z/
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

  @doc "The file Claude Code sources before each of the agent's commands (`CLAUDE_ENV_FILE`)."
  @spec env_file(Path.t()) :: Path.t()
  def env_file(home \\ System.user_home!()), do: Path.join([home, ".config", "symphony", "runtimes.sh"])

  @doc "The folder of the agent's own Python, on the PATH of its shell alone."
  @spec agent_python_folder() :: Path.t()
  def agent_python_folder, do: @agent_python_folder

  @doc """
  Writes the agent's env file for a run that starts, with the runtimes and variables the sandbox
  user's `home` has so far: a run whose manifest declares no runtime has the agent's Python too.
  """
  @spec write_env_file(Path.t()) :: :ok | {:error, String.t()}
  def write_env_file(home \\ System.user_home!()), do: activate(%{}, home)

  @doc """
  Adds `runtimes` (name -> version) to the agent's runtimes: its env file puts every one of them on
  the PATH of each of its commands from the next. `home` is the sandbox user's home, where the file lives.
  """
  @spec activate(%{optional(String.t()) => String.t()}, Path.t()) :: :ok | {:error, String.t()}
  def activate(runtimes, home) do
    file = env_file(home)
    known = Path.rootname(file) <> ".json"
    all = Map.merge(read_runtimes(known), runtimes)

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(known, Jason.encode!(all)),
         :ok <- write_env_script(file) do
      :ok
    else
      {:error, reason} -> {:error, "the agent's runtimes could not be written: #{:file.format_error(reason)}"}
    end
  end

  @doc """
  The runtimes added during the run (name -> version, `activate/2`): `runtime_add`'s and the ones a
  command's missing program brought (`SymphonyElixir.Runner.MissingRuntimes`). Every command the
  runner runs has them on its PATH beside the manifest's (`SymphonyElixir.Runner.Prepare.in_runtimes/3`).
  The file is the sandbox user's, which the agent can write too: an entry whose name or version is
  not one a runtime has (`runtime?/2`) is left out, so none reaches a command line.
  """
  @spec added(Path.t()) :: %{optional(String.t()) => String.t()}
  def added(home \\ System.user_home!()) do
    recorded = home |> env_file() |> Path.rootname() |> Kernel.<>(".json") |> read_runtimes()
    for {tool, version} <- recorded, runtime?(tool, version), into: %{}, do: {tool, version}
  end

  @doc "Whether `tool` and `version` are a runtime's name (`python`) and version (`3.12`, `latest`): nothing a shell reads otherwise."
  @spec runtime?(term(), term()) :: boolean()
  def runtime?(tool, version) when is_binary(tool) and is_binary(version), do: tool =~ @tool_pattern and version =~ @version_pattern
  def runtime?(_tool, _version), do: false

  @doc """
  Sets the variables the agent's env file exports to each of its commands to `variables`, in place
  of the ones set before: the run's own, such as its services' addresses. A value is exported as
  it is, quoted.
  """
  @spec set_variables(%{optional(String.t()) => String.t()}, Path.t()) :: :ok | {:error, String.t()}
  def set_variables(variables, home) do
    file = env_file(home)

    with :ok <- File.mkdir_p(Path.dirname(file)),
         :ok <- File.write(variables_file(file), Jason.encode!(variables)),
         :ok <- write_env_script(file) do
      :ok
    else
      {:error, reason} -> {:error, "the agent's variables could not be written: #{:file.format_error(reason)}"}
    end
  end

  @doc "The variables the agent's env file exports (`set_variables/2`)."
  @spec variables(Path.t()) :: %{optional(String.t()) => String.t()}
  def variables(home), do: home |> env_file() |> variables_file() |> read_map()

  defp variables_file(file), do: Path.rootname(file) <> ".variables.json"

  defp write_env_script(file), do: File.write(file, env_script(read_map(Path.rootname(file) <> ".json"), file |> variables_file() |> read_map()))

  @doc """
  The text of the agent's env file: `runtimes` on the PATH, when there are any, the agent's own
  Python behind them, then `variables`. On Linux that Python is the last of the PATH, where no other
  is. On a Mac (`os_type`, `:os.type/0`'s answer) it comes before the system's folders: Xcode's
  older `python3` is in `/usr/bin`.
  """
  @spec env_script(%{optional(String.t()) => term()}, %{optional(String.t()) => term()}, {atom(), atom()}) :: String.t()
  def env_script(runtimes, variables, os_type \\ :os.type()) do
    tools = runtimes |> Enum.sort() |> Enum.map_join(" ", fn {tool, version} -> "#{tool}@#{version}" end)
    declared = if tools == "", do: "", else: ~s[eval "$(mise env -s bash #{tools} 2>/dev/null)"\n]

    path =
      case os_type do
        # `mise env` puts the runtimes first on the PATH it finds.
        {:unix, :darwin} -> ~s(export PATH="#{@agent_python_folder}:$PATH"\n) <> declared
        _other -> declared <> ~s(export PATH="$PATH:#{@agent_python_folder}"\n)
      end

    exports =
      for {name, value} <- Enum.sort(variables), name =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*\z/ do
        "export #{name}='#{String.replace(to_string(value), "'", ~S('\''))}'\n"
      end

    IO.iodata_to_binary([path, ~s(export SYMPHONY_AGENT_PATH="$PATH"\n) | exports])
  end

  defp read_runtimes(known), do: read_map(known)

  defp read_map(path) do
    with {:ok, body} <- File.read(path), {:ok, %{} = map} <- Jason.decode(body), do: map, else: (_none -> %{})
  end

  @type command_result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()}
  @type command_runner :: (String.t(), Path.t(), timeout() -> command_result())

  @doc "The tool's spec, as the runner lists it beside Symphony's tools."
  @spec tool_spec() :: map()
  def tool_spec, do: @tool_spec

  @doc "The tool's name."
  @spec tool_name() :: String.t()
  def tool_name, do: @tool_name

  @doc """
  Answers `runtime_add` with `arguments` in the sandbox whose host agent answers `socket`, for the
  agent working in `workspace`. Option `command_runner` runs a shell command (the workspace's, with
  the agent's environment, by default); option `home` is the sandbox user's home; option
  `report_buffer` takes the `runtime.added` report of a runtime it installed.
  """
  @spec call(Path.t() | nil, Path.t(), map() | nil, keyword()) :: map()
  def call(socket, workspace, arguments, options \\ []) do
    home = Keyword.get_lazy(options, :home, &System.user_home!/0)
    runner = Keyword.get(options, :command_runner, &run_command(&1, &2, &3, home))
    tool = to_string((arguments || %{})["tool"] || "")
    version = to_string((arguments || %{})["version"] || "")

    case install(socket, workspace, {tool, version}, Keyword.merge(options, command_runner: runner, home: home)) do
      :ok ->
        answer(true, %{
          "installed" => "#{tool}@#{version}",
          "next" => ~s(Declare it in .symphony/manifest.yml under the toolchain's runtimes \(#{tool}: "#{version}"\) in your change, so the next run has it from its start.)
        })

      {:error, detail} ->
        answer(false, %{"error" => %{"code" => "runtime_not_installed", "detail" => detail}})
    end
  end

  @doc """
  Installs the runtime `{tool, version}` for the rest of the run, as `runtime_add` does: the host
  agent behind `socket` fills its cache with it, mise installs it from there, and it is added to the
  run's runtimes (`added/1`), `latest` as the version it installed, and reported as `runtime.added`;
  one it could not add is reported as `runtime.not_added`, with why. Options as `call/4`'s, and
  `timeout_ms`, the most the fill and the install take together (15 minutes each by default).
  """
  @spec install(Path.t() | nil, Path.t(), {String.t(), String.t()}, keyword()) :: :ok | {:error, String.t()}
  def install(socket, workspace, {tool, version}, options) do
    home = Keyword.get_lazy(options, :home, &System.user_home!/0)
    runner = Keyword.get(options, :command_runner, &run_command(&1, &2, &3, home))
    deadline = deadline(Keyword.get(options, :timeout_ms))

    result =
      with :ok <- known_runtime(tool, version),
           :ok <- fill(socket, tool, version, left(deadline)) do
        activate(runner, workspace, "#{tool}@#{version}", {home, left(deadline)})
      end

    report(result, "#{tool}@#{version}", Keyword.get(options, :report_buffer))
  end

  defp known_runtime(tool, version) do
    if runtime?(tool, version), do: :ok, else: {:error, "#{inspect(tool)} #{inspect(version)} is not a runtime's name and version (python 3.12, node latest)."}
  end

  defp deadline(nil), do: nil
  defp deadline(timeout_ms), do: System.monotonic_time(:millisecond) + timeout_ms

  defp left(nil), do: @fill_timeout_ms
  defp left(deadline), do: min(@fill_timeout_ms, max(deadline - System.monotonic_time(:millisecond), 1))

  defp report(result, _runtime, nil), do: result

  defp report(:ok, runtime, buffer) do
    _seq = ReportBuffer.append("runtime.added", %{runtime: runtime}, nil, server: buffer)
    :ok
  end

  defp report({:error, detail} = failed, runtime, buffer) do
    _seq = ReportBuffer.append("runtime.not_added", %{runtime: String.slice(runtime, 0, 100), error: String.slice(detail, 0, 2_000)}, nil, server: buffer)
    failed
  end

  defp fill(socket, tool, version, timeout_ms) do
    case AgentSocket.request(socket, "POST", @path, %{"tool" => tool, "version" => version}, timeout_ms: timeout_ms) do
      {:ok, 200, _body} -> :ok
      {:ok, status, body} -> {:error, "The host did not install #{tool}@#{version} (#{status}): #{String.trim(body)}"}
      {:error, reason} -> {:error, "The host agent could not be asked: #{FailureAnswer.cause(reason)}"}
    end
  end

  @doc """
  The folder of `home` mise keeps its cache in on the host's OS (`os_type`, `:os.type/0`'s answer):
  where the runner copies the host's runtime cache's version lists, so mise resolves a runtime's
  version to the one the host installed without asking the network.
  """
  @spec mise_cache(String.t(), {atom(), atom()}) :: String.t()
  def mise_cache(home, os_type \\ :os.type()) do
    case os_type do
      {:unix, :darwin} -> Path.join([home, "Library", "Caches", "mise"])
      _other -> Path.join([home, ".cache", "mise"])
    end
  end

  # Installs `tool` and adds it to the agent's runtimes; `latest` is recorded as the version mise
  # installed (the last line `mise where` prints), so a later command never asks the network for it.
  defp activate(runner, workspace, tool, {home, timeout_ms}) do
    cache = mise_cache("$HOME")

    command =
      ~s(mkdir -p "#{cache}" && cp -R #{@shared_versions}/. "#{cache}/" 2>/dev/null; ) <> Prepare.install_command([tool]) <> " && mise where #{tool}"

    case runner.(command, workspace, timeout_ms) do
      {:ok, {output, 0}} ->
        [name, version] = String.split(tool, "@", parts: 2)
        activate(%{name => installed_version(version, output)}, home)

      {:ok, {output, status}} ->
        {:error, "mise could not install #{tool} from the host's cache (exit #{status}): #{String.trim(output)}"}

      {:timeout, output} ->
        {:error, "mise did not install #{tool} in time: #{String.trim(output)}"}

      {:error, reason} ->
        {:error, "mise could not run: #{FailureAnswer.cause(reason)}"}
    end
  end

  defp installed_version("latest", output) do
    installed = output |> String.split("\n", trim: true) |> List.last("") |> String.trim() |> Path.basename()
    if installed =~ @version_pattern and installed != "latest", do: installed, else: "latest"
  end

  defp installed_version(version, _output), do: version

  defp answer(success, body), do: %{"output" => Jason.encode!(body), "success" => success}

  defp run_command(command, workspace, timeout_ms, home), do: Workspace.run_step_command(command, workspace, nil, %{"HOME" => home}, timeout_ms)
end
