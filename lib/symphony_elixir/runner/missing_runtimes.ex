defmodule SymphonyElixir.Runner.MissingRuntimes do
  @moduledoc """
  Installs, for the rest of the run, the runtime a command of `run_tests` or `run_checks` needs and
  the run does not have, before the command answers: the agent never sees the missing program.

  Only the programs of an allow list are handled (`runtime/1`): each comes from one of mise's core
  runtimes, which a host fills its cache with by downloading a published build. Any other missing
  program fails its command as before, and is handled once it is added to the list.

  The program is looked for twice. Before the command runs, its first program and the first of each
  command it chains (`programs/1`) are looked up with the run's runtimes (`command -v`). After it
  ran, a shell's "not found" in its output names one it called from inside (a script's); that
  runtime is installed and the command runs once more. The version is the one the repository pins
  for the runtime (`version/2`), else the latest.

  An installed runtime is added to the run's runtimes the way `runtime_add` adds one
  (`SymphonyElixir.Runner.Runtimes.install/4`), so every later command has it, and the answer of the
  tool that ran the command says it is not in the manifest (`undeclared/2`).
  """

  @runtimes %{
    "python" => "python",
    "python3" => "python",
    "pip" => "python",
    "pip3" => "python",
    "node" => "node",
    "npm" => "node",
    "npx" => "node",
    "go" => "go",
    "ruby" => "ruby",
    "gem" => "ruby",
    "bundle" => "ruby",
    "cargo" => "rust",
    "rustc" => "rust",
    "java" => "java",
    "javac" => "java",
    "deno" => "deno",
    "bun" => "bun"
  }
  # The files a repository pins one runtime's version in, besides mise's own and `.tool-versions`.
  @version_files %{
    "python" => [".python-version"],
    "node" => [".nvmrc", ".node-version"],
    "ruby" => [".ruby-version"]
  }
  @version_pattern ~r/\A[A-Za-z0-9._+-]+\z/
  @lookup_timeout_ms 30_000
  # A shell's own words for a program it did not find: dash's `sh: 1: python3: not found`, bash's
  # `python3: command not found`, zsh's `command not found: python3` (looked for first: its line
  # also reads `zsh: command not found`).
  @not_found [~r/command not found: (\S+)/, ~r/([^\s:]+): (?:command )?not found\b/]

  alias SymphonyElixir.TestRunner

  @type install :: ({String.t(), String.t()} -> :ok | {:error, String.t()})

  @doc "The mise runtime the allow list installs for `program`, nil for a program not on it."
  @spec runtime(String.t()) :: String.t() | nil
  def runtime(program), do: Map.get(@runtimes, Path.basename(program))

  @doc """
  A command runner (`t:SymphonyElixir.TestRunner.command_runner/0`) that runs each command with
  `run`, after installing the runtime of any missing program of the allow list (see the moduledoc).
  Options: `runtimes` (`(-> map)`, the run's runtimes now, the manifest's and the added ones),
  `install` (`t:install/0`) and `workspace`, the clone whose files pin versions.
  """
  @spec command_runner(TestRunner.command_runner(), keyword()) :: TestRunner.command_runner()
  def command_runner(run, options), do: &run_with_runtimes(run, options, {&1, &2, &3, &4})

  defp run_with_runtimes(run, options, {command, directory, env, timeout_ms}) do
    installed = install_missing(command, directory, env, run, options)
    result = run.(command, directory, env, timeout_ms)
    tool = result |> not_found_program() |> runtime_to_install(installed, options)
    if tool && install(tool, options) == :ok, do: run.(command, directory, env, timeout_ms), else: result
  end

  @doc """
  The programs `command` starts: the first word of it and of each command it chains (`&&`, `||`,
  `;`, `|`), past the variables it sets; a `cd` starts none.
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
    |> Enum.map(&String.replace(&1, ~r/\A['"]|['"]\z/, ""))
    |> Enum.reject(&(&1 in ["", "cd"]))
    |> Enum.uniq()
  end

  @doc """
  The version of `tool` the repository in `workspace` pins: its `mise.toml` (or `.mise.toml`), its
  `.tool-versions`, or the runtime's own file (`.python-version`, `.nvmrc`, ...), else `latest`.
  """
  @spec version(String.t(), Path.t() | nil) :: String.t()
  def version(tool, workspace) when is_binary(workspace) do
    [&mise_toml(&1, tool), (&tool_versions(&1, tool)) | Enum.map(Map.get(@version_files, tool, []), &plain_file(&1))]
    |> Enum.find_value(fn read -> read.(workspace) end)
    |> case do
      version when is_binary(version) -> if version =~ @version_pattern, do: version, else: "latest"
      nil -> "latest"
    end
  end

  def version(_tool, _workspace), do: "latest"

  @doc """
  The runtimes `added` during the run that the manifest in `workspace` (`.symphony/manifest.yml`, as
  the change has it, read even while it does not validate) does not declare, as `name version`: what the answer asks the agent to declare.
  """
  @spec undeclared(%{optional(String.t()) => String.t()}, Path.t() | nil) :: [String.t()]
  def undeclared(added, workspace) do
    declared = declared_runtimes(workspace)
    for {tool, version} <- Enum.sort(added), not Map.has_key?(declared, tool), do: "#{tool} #{version}"
  end

  @doc """
  `answer`, the one of `run_tests` or `run_checks`, with the runtimes `undeclared` names
  (`undeclared/2`, `(-> [String.t()])`, none by default) and the words that ask to declare them.
  """
  @spec with_undeclared(map(), (-> [String.t()]) | nil) :: map()
  def with_undeclared(answer, nil), do: answer

  def with_undeclared(answer, undeclared) do
    case undeclared.() do
      [] -> answer
      runtimes -> Map.merge(answer, %{"undeclared_runtimes" => runtimes, "undeclared_runtimes_message" => undeclared_message(runtimes)})
    end
  end

  @doc "The words the answer of `run_tests` and `run_checks` says the runtimes `undeclared/2` names in."
  @spec undeclared_message([String.t()]) :: String.t()
  def undeclared_message(runtimes) do
    "This run has #{Enum.join(runtimes, ", ")}, which the repository's manifest does not declare (Symphony installed it for a program a command needed, " <>
      "or runtime_add did). Declare it under toolchain.runtimes in .symphony/manifest.yml in this change, so the next run has it from its start."
  end

  defp install_missing(command, directory, env, run, options) do
    command
    |> programs()
    |> Enum.filter(&(runtime(&1) && not Map.has_key?(runtimes(options), runtime(&1)) && not found?(&1, directory, env, run)))
    |> Enum.map(&runtime/1)
    |> Enum.uniq()
    |> Enum.filter(&(install(&1, options) == :ok))
  end

  defp found?(program, directory, env, run), do: match?({:ok, {_output, 0}}, run.("command -v " <> program, directory, env, @lookup_timeout_ms))

  defp not_found_program({:ok, {output, status}}) when status != 0, do: Enum.find_value(@not_found, &match(&1, output))
  defp not_found_program(_result), do: nil

  defp match(pattern, output) do
    case Regex.run(pattern, output) do
      [_line, program] -> program
      nil -> nil
    end
  end

  defp runtime_to_install(nil, _installed, _options), do: nil

  defp runtime_to_install(program, installed, options) do
    tool = runtime(program)
    if tool && tool not in installed && not Map.has_key?(runtimes(options), tool), do: tool
  end

  defp install(tool, options), do: Keyword.fetch!(options, :install).({tool, version(tool, Keyword.get(options, :workspace))})

  defp runtimes(options), do: Keyword.fetch!(options, :runtimes).()

  defp mise_toml(workspace, tool) do
    Enum.find_value(["mise.toml", ".mise.toml"], fn name ->
      with {:ok, text} <- File.read(Path.join(workspace, name)),
           [_line, version] <- Regex.run(~r/^\s*"?#{Regex.escape(tool)}"?\s*=\s*"([^"]+)"/m, text),
           do: version,
           else: (_none -> nil)
    end)
  end

  defp tool_versions(workspace, tool) do
    with {:ok, text} <- File.read(Path.join(workspace, ".tool-versions")),
         [_line, version] <- Regex.run(~r/^#{Regex.escape(tool)}\s+(\S+)/m, text),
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
