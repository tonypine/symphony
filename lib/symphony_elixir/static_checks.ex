defmodule SymphonyElixir.StaticChecks do
  @moduledoc """
  Runs one box of a repository's toolchain (`format`, `lint`, `types` or `generated`, from its
  `.symphony/manifest.yml`, `SymphonyElixir.RepoManifest`) on the files a change touched, and reads
  what each command printed into findings. The manifest names the commands; Symphony keeps only
  the readers of their output (`SymphonyElixir.StaticChecks.OutputAdapter`), picked by each
  entry's `tool` (`adapter/1`).

  An entry applies (`entries/4`) on a host its `hosts` allow (default every host), at the
  `:cost` asked for (default any), when a changed file is in its scope (`files`, default every file
  the toolchain does not `ignore`) or matches its `when`. A `generated` entry applies when a changed
  file matches its `when`, or always when it has none. A box with no entry that applies is
  `empty?`: shown as empty, never as passed.

  `run/4` runs each entry that applies, one after the other, in its `dir` (default the workspace)
  with the toolchain's and the entry's `env`, all within one timeout (`timeout_ms/0` unless
  `:timeout_ms` says otherwise). The command is the entry's `check`, or its `fix` with `fix?: true`
  or when it has no `check`; its placeholders are bound (`SymphonyElixir.RepoManifest.Command`):
  `{files}` the changed files in its scope, `{sources}` those that are no test runner's test files,
  both relative to its `dir`. The reader's report arguments are added after it. A command that
  fails is read by its adapter; one that prints nothing the adapter reads keeps its last
  #{30} lines. A tool the host lacks (exit status 127, or a package manager that finds no such
  command), a timeout, a command that cannot start or whose placeholders have no value are findings
  too: the manifest says the command runs here.

  A `generated` entry runs its `run` and fails on each file of its `paths` the run rewrote
  (`git status`); with `fix?: true` those files are the outcome's `formatted` instead. With
  `fix?: true` the other boxes' `formatted` are the given files whose contents the fixes changed,
  and any other file `git status --porcelain` lists only afterwards (a formatter may rewrite a file
  outside the change).
  """

  alias SymphonyElixir.{ProjectFiles, TestRunner, Workspace}
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.StaticChecks.{BiomeJson, Credo, EslintJson, MixCompile, MixFormat}
  alias SymphonyElixir.StaticChecks.{OutputAdapter, PlainLines, Prettier, Tsc}

  @timeout_ms 300_000
  @fallback_lines 30
  @boxes [:format, :lint, :types, :generated]
  @adapters [BiomeJson, EslintJson, Credo, MixFormat, MixCompile, Prettier, Tsc, PlainLines]
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/
  @not_found ~r/command not found|Command "[^"]+" not found|could not determine executable to run/

  @typedoc "A box of the toolchain whose entries are static checks."
  @type box :: :format | :lint | :types | :generated

  @typedoc """
  One thing a check found: the `file` (relative to the workspace when the tool named one under it,
  nil when it named none), its `line` (nil when none) and what it says; in an outcome, with the
  `check` that found it.
  """
  @type finding :: %{
          required(:file) => String.t() | nil,
          required(:line) => pos_integer() | nil,
          required(:message) => String.t(),
          optional(:check) => String.t()
        }

  @typedoc """
  What `run/4` says: the box, the entries that ran (by name), every finding, whether the box had
  nothing that applies (`empty?`), and the files a fix rewrote (`formatted`, only with `fix?: true`).
  """
  @type outcome :: %{box: box(), ran: [String.t()], findings: [finding()], empty?: boolean(), formatted: [String.t()]}

  @doc "How long one `run/4` may take, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The output adapter of the manifest's `tool`: the one whose `name/0` it is, else `SymphonyElixir.StaticChecks.PlainLines`."
  @spec adapter(String.t() | nil) :: module()
  def adapter(tool), do: Enum.find(@adapters, PlainLines, &(&1.name() == tool))

  @doc """
  The entries of `box` that apply to `files` (relative to the workspace), see the moduledoc.
  `opts`: `:host` (`:linux` or `:macos`, default the toolchain's) and `:cost` (`"fast"` or
  `"slow"`, default any).
  """
  @spec entries(Toolchain.t(), box(), [String.t()], keyword()) :: [map()]
  def entries(%Toolchain{} = toolchain, box, files, opts \\ []) when box in @boxes do
    host = Atom.to_string(Keyword.get(opts, :host) || toolchain.host)
    cost = Keyword.get(opts, :cost)

    toolchain
    |> Map.fetch!(box)
    |> Enum.filter(fn entry ->
      host in Map.get(entry, "hosts", [host]) and cost in [nil, Map.get(entry, "cost")] and applies?(entry, box, files, toolchain)
    end)
  end

  defp applies?(entry, :generated, files, _toolchain), do: entry["when"] == nil or triggered?(entry, files)
  defp applies?(entry, _box, files, toolchain), do: scoped(entry, files, toolchain) != [] or triggered?(entry, files)

  defp triggered?(entry, files), do: Enum.any?(files, &matches?(&1, Map.get(entry, "when", [])))

  # The changed files in an entry's scope: its `files`, else every file the toolchain does not ignore.
  defp scoped(entry, files, toolchain) do
    files
    |> Enum.reject(&matches?(&1, toolchain.ignore))
    |> Enum.filter(&(entry["files"] == nil or matches?(&1, entry["files"])))
  end

  defp matches?(file, globs), do: Enum.any?(globs, &Selection.glob_match?(file, &1))

  @doc """
  Runs the entries of `box` that apply to `files` (see the moduledoc). `opts`: `:workspace`
  (required), `:host` and `:cost` (as `entries/4`), `:fix?` (default false), `:command_runner`
  (`t:SymphonyElixir.TestRunner.command_runner/0`, default the workspace's step command runner)
  and `:timeout_ms`.
  """
  @spec run(Toolchain.t(), box(), [String.t()], keyword()) :: outcome()
  def run(%Toolchain{} = toolchain, box, files, opts) when box in @boxes do
    case entries(toolchain, box, files, opts) do
      [] -> %{box: box, ran: [], findings: [], empty?: true, formatted: []}
      entries -> run_entries(entries, box, files, setup(toolchain, opts))
    end
  end

  defp setup(toolchain, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)

    %{
      toolchain: toolchain,
      workspace: Path.expand(Keyword.fetch!(opts, :workspace)),
      fix?: Keyword.get(opts, :fix?, false),
      timeout_ms: timeout_ms,
      deadline: System.monotonic_time(:millisecond) + timeout_ms,
      runner: Keyword.get(opts, :command_runner) || (&Workspace.run_step_command(&1, &2, nil, &3, &4))
    }
  end

  defp run_entries(entries, :generated, _files, setup) do
    results = Enum.map(entries, &run_generated(&1, setup))
    rewritten = for {_name, _findings, files} <- results, file <- files, uniq: true, do: file

    {findings, formatted} =
      if setup.fix?,
        do: {Enum.flat_map(results, &elem(&1, 1)), rewritten},
        else: {Enum.flat_map(results, &(elem(&1, 1) ++ rewritten_findings(&1))), []}

    %{box: :generated, ran: Enum.map(results, &elem(&1, 0)), findings: findings, empty?: false, formatted: formatted}
  end

  defp run_entries(entries, box, files, setup) do
    before = if setup.fix?, do: {Map.new(files, &{&1, digest(setup.workspace, &1)}), dirty_files(setup)}
    results = Enum.map(entries, &run_check(&1, scoped(&1, files, setup.toolchain), setup))

    %{
      box: box,
      ran: Enum.map(results, &elem(&1, 0)),
      findings: Enum.flat_map(results, &elem(&1, 1)),
      empty?: false,
      formatted: formatted(before, files, setup)
    }
  end

  defp formatted(nil, _files, _setup), do: []

  defp formatted({digests, dirty}, files, setup) do
    rewritten = Enum.filter(files, &(digest(setup.workspace, &1) != Map.fetch!(digests, &1)))
    Enum.uniq(rewritten ++ (dirty_files(setup) -- dirty))
  end

  defp run_check(entry, files, setup) do
    template = if(setup.fix?, do: entry["fix"] || entry["check"], else: entry["check"] || entry["fix"])
    name = entry["name"] || template
    adapter = adapter(entry["tool"])
    sources = Enum.reject(files, &TestRunner.test_file?(setup.toolchain, &1, :any))

    findings =
      with {:ok, dir} <- dir(entry),
           bindings = %{files: ProjectFiles.under_dir(files, dir), sources: ProjectFiles.under_dir(sources, dir)},
           {:ok, argv} <- expand(template, bindings) do
        command_findings(argv ++ OutputAdapter.report_arguments(adapter), dir, entry, adapter, setup)
      else
        {:error, unexpanded} -> [unexpanded]
      end

    {name, Enum.map(findings, &Map.put(&1, :check, name))}
  end

  defp run_generated(entry, setup) do
    pathspecs = Enum.map(entry["paths"], &(":(glob)" <> &1))
    before = generated_state(pathspecs, setup)

    findings =
      with {:ok, dir} <- dir(entry),
           {:ok, argv} <- expand(entry["run"], %{}) do
        command_findings(argv, dir, entry, PlainLines, setup)
      else
        {:error, unexpanded} -> [unexpanded]
      end

    rewritten = for {file, digest} <- generated_state(pathspecs, setup), Map.get(before, file) != digest, do: file
    {entry["run"], Enum.map(findings, &Map.put(&1, :check, entry["run"])), rewritten}
  end

  defp rewritten_findings({name, _findings, rewritten}),
    do: Enum.map(rewritten, &%{check: name, file: &1, line: nil, message: "rewritten by `#{name}`: regenerate it and commit the result"})

  # The files of a generated entry's paths git lists as changed, each with its contents' digest.
  defp generated_state(pathspecs, setup) do
    command = ProjectFiles.command_line(["git", "status", "--porcelain", "--" | pathspecs])
    Map.new(dirty_files(setup, command), &{&1, digest(setup.workspace, &1)})
  end

  defp dir(entry) do
    case ProjectFiles.command_dir(entry) do
      {:ok, dir} -> {:ok, dir}
      {:error, why} -> {:error, unrun(why)}
    end
  end

  defp expand(template, bindings) do
    case ProjectFiles.expand(template, bindings) do
      {:ok, argv} -> {:ok, argv}
      {:error, why} -> {:error, unrun(why)}
    end
  end

  defp command_findings(argv, dir, entry, adapter, setup) do
    env = Map.merge(setup.toolchain.env, Map.get(entry, "env", %{}))
    remaining_ms = max(setup.deadline - System.monotonic_time(:millisecond), 1)
    absolute_dir = setup.workspace |> Path.join(dir) |> Path.expand()

    case setup.runner.(ProjectFiles.command_line(argv), absolute_dir, env, remaining_ms) do
      {:ok, {_output, 0}} -> []
      {:ok, {output, status}} -> ended(String.replace(output, @ansi, ""), status, adapter, {dir, absolute_dir})
      {:timeout, _output} -> [unrun("stopped: no result within #{ceil(setup.timeout_ms / 1000)} s")]
      {:error, reason} -> [unrun("could not run: #{inspect(reason)}")]
    end
  end

  defp ended(output, status, adapter, dirs) do
    cond do
      status == 127 or Regex.match?(@not_found, output) -> [unrun("not installed on this host (exit status #{status})")]
      (read = adapter.read(output, status)) != [] -> read |> Enum.map(&in_workspace(&1, dirs)) |> Enum.uniq()
      true -> output |> TestRunner.error_lines() |> Enum.take(-@fallback_lines) |> Enum.map(&unrun/1)
    end
  end

  defp unrun(message), do: %{file: nil, line: nil, message: message}

  # A tool names a file from its command's directory, or by its absolute path.
  defp in_workspace(%{file: nil} = finding, _dirs), do: finding

  defp in_workspace(%{file: file} = finding, {dir, absolute_dir}) do
    relative =
      case file |> Path.expand(absolute_dir) |> Path.relative_to(absolute_dir) do
        "/" <> _outside -> file
        inside when dir == "." -> inside
        inside -> Path.join(dir, inside)
      end

    %{finding | file: relative}
  end

  # The files `command` lists in the workspace, as `git status --porcelain` does; none when git can't say.
  defp dirty_files(setup, command \\ "git status --porcelain") do
    remaining_ms = max(setup.deadline - System.monotonic_time(:millisecond), 1)

    case setup.runner.(command, setup.workspace, %{}, remaining_ms) do
      {:ok, {output, 0}} -> for line <- String.split(output, "\n", trim: true), do: line |> String.slice(3..-1//1) |> String.split(" -> ") |> List.last()
      _unreadable -> []
    end
  end

  defp digest(workspace, file) do
    case File.read(Path.join(workspace, file)) do
      {:ok, contents} -> :erlang.md5(contents)
      {:error, reason} -> reason
    end
  end

  @doc "How many findings `outcomes` hold."
  @spec findings_count([outcome()]) :: non_neg_integer()
  def findings_count(outcomes), do: outcomes |> Enum.map(&length(&1.findings)) |> Enum.sum()

  @doc """
  `outcomes` as the text a machine step keeps: a line for each box with what ran and how many
  findings, or that it is empty, its findings under it, and a last line with the count.
  """
  @spec report([outcome()]) :: String.t()
  def report(outcomes) do
    last =
      case findings_count(outcomes) do
        0 -> "No findings."
        count -> "#{count_text(count)}."
      end

    Enum.join(Enum.flat_map(outcomes, &box_lines/1) ++ [last], "\n") <> "\n"
  end

  defp box_lines(%{empty?: true, box: box}), do: ["#{box}: empty, nothing in the manifest checks these files"]

  defp box_lines(%{box: box, ran: ran, findings: findings}) do
    count = if findings == [], do: "no findings", else: count_text(length(findings))
    ["#{box}: ran #{Enum.join(ran, ", ")}, #{count}" | Enum.map(findings, &("  #{&1.check}: " <> finding_text(&1)))]
  end

  defp count_text(1), do: "1 finding"
  defp count_text(count), do: "#{count} findings"

  defp finding_text(%{file: nil, message: message}), do: message
  defp finding_text(%{file: file, line: nil, message: message}), do: "#{file}: #{message}"
  defp finding_text(%{file: file, line: line, message: message}), do: "#{file}:#{line}: #{message}"
end
