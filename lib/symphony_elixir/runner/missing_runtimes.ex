defmodule SymphonyElixir.Runner.MissingRuntimes do
  @moduledoc """
  Installs, for the rest of the run, the runtime a command of `run_tests`, `run_checks` or a machine
  step of the step list needs and the run does not have, before the command answers: the agent
  never sees the missing program.

  Only the programs of an allow list are handled (`runtime/1`): each comes from one of mise's core
  runtimes that a host fills its cache with by downloading a published build (python, node, go,
  deno, bun). Any other missing program fails its command as before, and is handled once it is
  added to the list.

  The program is looked for twice. Before the command runs, the program it starts and the first of
  each command it chains (`programs/1`) are looked up with the run's runtimes (`command -v`). After
  it ran, a shell's "not found" in its output names one it called from inside (a script's); that
  runtime is installed and the command runs once more. The version is the one the repository pins
  for the runtime (`version/2`), else the latest.

  An install is tried once per runtime in the run (`start_attempts/0`): one that failed is never
  tried again, unless it ran out of the command's time, which it is taken from (what is left runs
  the command). An installed runtime is added to the run's runtimes the way `runtime_add` adds one
  (`SymphonyElixir.Runner.Runtimes.install/4`), so every later command has it; the answer of the
  tool that ran the command names the runtimes the manifest does not declare and the ones that
  could not be installed, with why (`notes/3`).
  """

  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.Runner.{Prepare, Runtimes}
  alias SymphonyElixir.{TestRunner, Workspace}

  @runtimes %{
    "python" => "python",
    "python3" => "python",
    "pip" => "python",
    "pip3" => "python",
    "node" => "node",
    "npm" => "node",
    "npx" => "node",
    "go" => "go",
    "deno" => "deno",
    "bun" => "bun"
  }
  # The names `.tool-versions` may give a runtime (asdf's), and the files a repository pins one
  # runtime's version in besides mise's own and `.tool-versions`.
  @tool_versions_names %{"node" => ["node", "nodejs"], "go" => ["go", "golang"]}
  @version_files %{"python" => [".python-version"], "node" => [".nvmrc", ".node-version"]}
  @version_pattern ~r/\A\d[A-Za-z0-9._+-]*\z/
  @program_pattern ~r/\A[A-Za-z0-9._+-]+\z/
  @lookup_timeout_ms 30_000
  # A shell's own words for a program it did not find: zsh's `command not found: python3` (looked
  # for first: its line also reads `zsh: command not found`), dash's `sh: 1: python3: not found`,
  # bash's `python3: command not found`.
  @not_found [~r/command not found: (\S+)/, ~r/([^\s:]+): (?:command )?not found\b/]

  @typedoc "Installs `{tool, version}` within a time in milliseconds (`SymphonyElixir.Runner.Runtimes.install/4`)."
  @type install :: ({String.t(), String.t()}, pos_integer() -> :ok | {:error, String.t()})

  @doc "The mise runtime the allow list installs for `program`, nil for a program not on it."
  @spec runtime(String.t()) :: String.t() | nil
  def runtime(program), do: Map.get(@runtimes, program)

  @doc "Starts the record of the run's install attempts: runtime -> `:ok` or `{:error, why}`."
  @spec start_attempts() :: pid()
  def start_attempts do
    {:ok, attempts} = Agent.start(fn -> %{} end)
    attempts
  end

  @doc """
  A command runner (`t:SymphonyElixir.TestRunner.command_runner/0`) that runs each command with
  `run`, after installing the runtime of any missing program of the allow list (see the moduledoc).
  Options: `runtimes` (`(-> map)`, the run's runtimes now, the manifest's and the added ones),
  `install` (`t:install/0`), `attempts` (`start_attempts/0`; one of its own by default) and
  `workspace`, the clone whose files pin versions.
  """
  @spec command_runner(TestRunner.command_runner(), keyword()) :: TestRunner.command_runner()
  def command_runner(run, options) do
    options = Keyword.put_new_lazy(options, :attempts, &start_attempts/0)
    &run_with_runtimes(run, options, {&1, &2, &3, &4})
  end

  defp run_with_runtimes(run, options, {command, directory, env, timeout_ms}) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    tried = install_missing(command, directory, env, run, options, deadline)

    case left(deadline) do
      0 -> {:timeout, "Installing #{Enum.join(tried, ", ")} for the command took its time; the run has it now: run it again."}
      left_ms -> run.(command, directory, env, left_ms) |> after_run(run, options, {command, directory, env, deadline})
    end
  end

  defp after_run(result, run, options, {command, directory, env, deadline}) do
    with tool when is_binary(tool) <- result |> not_found_programs() |> runtime_to_install(options),
         :ok <- install(tool, options, deadline),
         left_ms when left_ms > 0 <- left(deadline) do
      run.(command, directory, env, left_ms)
    else
      _no_rerun -> result
    end
  end

  @doc """
  The command runner of a run's workspace, shared by the agent's tools and the step list's machine
  steps: each command runs with the manifest's `toolchain` runtimes, the ones added during the run
  and the agent's environment (`SymphonyElixir.Runner.Prepare.command_runner/3`), after a missing
  runtime of the allow list is installed (`command_runner/2`). Returns it with its install
  attempts (`notes/3`). Options: `workspace`, `run_command` (`Workspace.run_step_command/5` by
  default), `added_runtimes` (`(-> map)`, `Runtimes.added/0` by default) and `install` (installs
  through the host agent's socket, `agent_socket`, reporting to `report_buffer`, by default).
  """
  @spec workspace_runner(Toolchain.t() | nil, keyword()) :: {TestRunner.command_runner(), pid()}
  def workspace_runner(toolchain, options) do
    workspace = Keyword.get(options, :workspace)
    added = Keyword.get(options, :added_runtimes, &Runtimes.added/0)
    socket = Keyword.get(options, :agent_socket)
    run = Prepare.command_runner(toolchain, Keyword.get(options, :run_command, &Workspace.run_step_command/5), added, socket)
    buffer = Keyword.get(options, :report_buffer)
    install = Keyword.get(options, :install) || (&Runtimes.install(socket, workspace, &1, report_buffer: buffer, timeout_ms: &2))
    runtimes = fn -> Map.merge(Prepare.runtimes_of(toolchain), added.()) end
    attempts = start_attempts()
    {command_runner(run, runtimes: runtimes, install: install, attempts: attempts, workspace: workspace), attempts}
  end

  @doc """
  The programs `command` starts: the first word of it and of each command it chains (`&&`, `||`,
  `;`, `|`), past the variables it sets; only a bare name (no path, no quote, no `$`), and never `cd`.
  """
  @spec programs(String.t()) :: [String.t()]
  def programs(command) do
    command
    |> String.split(~r/&&|\|\||;|\|/)
    |> Enum.flat_map(fn part ->
      part
      |> String.split()
      |> Enum.drop_while(&(&1 =~ ~r/\A[A-Za-z_][A-Za-z0-9_]*=/ or &1 in ["env", "exec", "command"]))
      |> Enum.take(1)
    end)
    |> Enum.filter(&(&1 =~ @program_pattern and &1 != "cd"))
    |> Enum.uniq()
  end

  @doc """
  The version of `tool` the repository in `workspace` pins: the one its manifest declares, as the change
  has it (`.symphony/manifest.yml`, so a runtime declared during the run is the one installed), its `mise.toml` (or `.mise.toml`)
  `[tools]`, its `.tool-versions`, or the runtime's own file (`.python-version`, `.nvmrc`,
  `.node-version`), else `latest`. Only a version number counts: an alias (`lts/*`, `system`) is
  `latest`.
  """
  @spec version(String.t(), Path.t() | nil) :: String.t()
  def version(tool, workspace) when is_binary(workspace) do
    [&declared_version(&1, tool), &mise_toml(&1, tool), (&tool_versions(&1, tool)) | Enum.map(Map.get(@version_files, tool, []), &plain_file/1)]
    |> Enum.find_value(fn read -> read.(workspace) end)
    |> case do
      version when is_binary(version) -> if version =~ @version_pattern, do: version, else: "latest"
      nil -> "latest"
    end
  end

  def version(_tool, _workspace), do: "latest"

  @doc """
  The runtimes `added` during the run that the manifest in `workspace` (`.symphony/manifest.yml`, as
  the change has it, read even while it does not validate) does not declare, as `name version`:
  what the answer asks the agent to declare.
  """
  @spec undeclared(%{optional(String.t()) => String.t()}, Path.t() | nil) :: [String.t()]
  def undeclared(added, workspace) do
    declared = declared_runtimes(workspace)
    for {tool, version} <- Enum.sort(added), not Map.has_key?(declared, tool), do: "#{tool} #{version}"
  end

  @doc """
  What the answer of `run_tests` and `run_checks` adds about the run's runtimes: the ones `added`
  that the manifest in `workspace` does not declare (`undeclared/2`), with the words that ask to
  declare them, and the ones the `attempts` could not install, with why. None when there are none.
  """
  @spec notes(pid(), %{optional(String.t()) => String.t()}, Path.t() | nil) :: map()
  def notes(attempts, added, workspace) do
    failed = for {tool, {:error, why}} <- Agent.get(attempts, & &1) |> Enum.sort(), do: "#{tool}: #{why}"

    case undeclared(added, workspace) do
      [] -> %{}
      runtimes -> %{"undeclared_runtimes" => runtimes, "undeclared_runtimes_message" => undeclared_message(runtimes)}
    end
    |> then(&if(failed == [], do: &1, else: Map.put(&1, "runtimes_not_installed", failed)))
  end

  @doc "`answer`, the one of `run_tests` or `run_checks`, with what `notes` (`(-> map)`, `notes/3`) gives; none without it."
  @spec with_notes(map(), (-> map()) | nil) :: map()
  def with_notes(answer, nil), do: answer
  def with_notes(answer, notes), do: Map.merge(answer, notes.())

  @doc "The words the answer of `run_tests` and `run_checks` says the runtimes `undeclared/2` names in."
  @spec undeclared_message([String.t()]) :: String.t()
  def undeclared_message(runtimes) do
    "This run has #{Enum.join(runtimes, ", ")}, which the repository's manifest does not declare (Symphony installed it for a program a command needed, " <>
      "or {{tool:runtime_add}} did). Declare it under toolchain.runtimes in .symphony/manifest.yml in this change, so the next run has it from its start."
  end

  defp install_missing(command, directory, env, run, options, deadline) do
    command
    |> programs()
    |> Enum.filter(&(runtime(&1) && untried?(runtime(&1), options) && not found?(&1, directory, env, run)))
    |> Enum.map(&runtime/1)
    |> Enum.uniq()
    |> Enum.filter(&(install(&1, options, deadline) == :ok))
  end

  defp found?(program, directory, env, run), do: match?({:ok, {_output, 0}}, run.("command -v " <> program, directory, env, @lookup_timeout_ms))

  # A runtime the run does not have and no install tried yet.
  defp untried?(tool, options), do: not Map.has_key?(Keyword.fetch!(options, :runtimes).(), tool) and not Map.has_key?(Agent.get(Keyword.fetch!(options, :attempts), & &1), tool)

  defp not_found_programs({:ok, {output, status}}) when status != 0, do: Enum.flat_map(@not_found, &Regex.scan(&1, output, capture: :all_but_first)) |> List.flatten()
  defp not_found_programs(_result), do: []

  defp runtime_to_install(programs, options), do: programs |> Enum.map(&runtime/1) |> Enum.find(&(&1 && untried?(&1, options)))

  # An install that failed is never tried again in the run, unless the command's time ran out first.
  defp install(tool, options, deadline) do
    result = Keyword.fetch!(options, :install).({tool, version(tool, Keyword.get(options, :workspace))}, max(left(deadline), 1))
    if result == :ok or left(deadline) > 0, do: Agent.update(Keyword.fetch!(options, :attempts), &Map.put(&1, tool, result))
    result
  end

  defp left(deadline), do: max(deadline - System.monotonic_time(:millisecond), 0)

  defp declared_version(workspace, tool) do
    case declared_runtimes(workspace)[tool] do
      %{"version" => version} when is_binary(version) -> version
      version when is_binary(version) -> version
      _none -> nil
    end
  end

  defp mise_toml(workspace, tool) do
    Enum.find_value(["mise.toml", ".mise.toml"], fn name ->
      with {:ok, text} <- File.read(Path.join(workspace, name)),
           [_whole, tools] <- Regex.run(~r/^\[tools\]\s*$(.*?)(?=^\[|\z)/ms, text),
           [_line, version] <- Regex.run(~r/^\s*"?#{Regex.escape(tool)}"?\s*=\s*"([^"]+)"/m, tools),
           do: version,
           else: (_none -> nil)
    end)
  end

  defp tool_versions(workspace, tool) do
    names = @tool_versions_names |> Map.get(tool, [tool]) |> Enum.map_join("|", &Regex.escape/1)

    with {:ok, text} <- File.read(Path.join(workspace, ".tool-versions")),
         [_line, version] <- Regex.run(~r/^(?:#{names})\s+(\S+)/m, text),
         do: version,
         else: (_none -> nil)
  end

  defp plain_file(name) do
    fn workspace ->
      case File.read(Path.join(workspace, name)) do
        {:ok, text} -> pinned(text)
        _none -> nil
      end
    end
  end

  defp pinned(text) do
    case text |> String.trim() |> String.trim_leading("v") do
      "" -> nil
      version -> version
    end
  end

  defp declared_runtimes(workspace) when is_binary(workspace) do
    with {:ok, yaml} <- File.read(Path.join(workspace, ".symphony/manifest.yml")),
         {:ok, %{"toolchain" => %{"runtimes" => %{} = runtimes}}} <- YamlElixir.read_from_string(yaml) do
      runtimes
    else
      _unread -> %{}
    end
  end

  defp declared_runtimes(_workspace), do: %{}
end
