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
  file matches its `when`, or always when it has none. An entry whose command takes the changed
  files (`{files}`, `{sources}`) never applies with none of them under its `dir`: an empty list
  would run it on everything. A box with no entry that applies is `empty?`: shown as empty, never
  as passed.

  `run/4` runs each entry that applies, one after the other, in its `dir` (default the workspace)
  with the toolchain's and the entry's `env`, all before one deadline (`:deadline`, a monotonic
  time in milliseconds, else `:timeout_ms` from now, default `timeout_ms/0`). The command is the entry's `check`, or its `fix` with `fix?: true`
  or when it has no `check`; its placeholders are bound (`SymphonyElixir.RepoManifest.Command`):
  `{files}` the changed files in its scope, `{sources}` those that are no test runner's test files,
  both relative to its `dir`. The reader's report arguments are added after it. A command that
  fails is read by its adapter; one that prints nothing the adapter reads is one finding with its last
  #{30} lines (`unread`), and one that printed nothing at all is a finding that says so, with its exit status
  (`silent`): a failure is never a pass. An entry that checked nothing is `unrun`, with why, never a finding: the host lacks
  its tool (exit status 127, or a package manager that finds no such command), it timed out, could
  not start or its placeholders have no value, or the deadline passed before it started (it is not
  reached).

  A `generated` entry runs its `run` and fails on each file of its `paths` the run rewrote
  (`git status`); with `fix?: true` those files are the outcome's `formatted` instead. With
  `fix?: true` the other boxes' `formatted` are the given files whose contents the fixes changed,
  and any other file `git status` lists only afterwards (a formatter may rewrite a file
  outside the change). Without it, an entry that has only a `fix` still runs it: each file it
  rewrote, read the same way, is a finding.

  `run_fixing/4` is what a step that fixes what a tool can does: it checks, and only when that finds
  something applies the entries' own fixes, the ones `fix?: true` runs, and checks again.
  """

  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.{ProjectFiles, TestRunner, Workspace}
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.RepoManifest.{ShellOperators, Toolchain}
  alias SymphonyElixir.Runner.MemoryKills
  alias SymphonyElixir.StaticChecks.{BiomeJson, Credo, Dialyzer, EslintJson, MixCompile, MixFormat}
  alias SymphonyElixir.StaticChecks.{OutputAdapter, PlainLines, Prettier, Tsc}

  @timeout_ms 300_000
  @fallback_lines 30
  @git_status "git status --porcelain --untracked-files=all --no-renames -z 2>/dev/null"
  @git_status_record ~r/\A[ MTADRCU?!]{2} ./s
  @git_timeout_ms 30_000
  @boxes [:format, :lint, :types, :generated]
  @adapters [BiomeJson, EslintJson, Credo, MixFormat, MixCompile, Dialyzer, Prettier, Tsc, PlainLines]
  @ansi ~r/\e\[[0-9;]*[A-Za-z]/

  @typedoc "A box of the toolchain whose entries are static checks."
  @type box :: :format | :lint | :types | :generated

  @typedoc """
  One thing a check found: the `file` (relative to the workspace when the tool named one under it,
  nil when it named none), its `line` (nil when none) and what it says; in an outcome, with the
  `check` that found it. A `silent` one is a command that failed and printed nothing: its message says so.
  A `stopped_for_memory` one is a command the system killed a process of, with what is known of the run's memory
  (`SymphonyElixir.Runner.MemoryKills`).
  A `not_started` one is a command with a shell operator (`SymphonyElixir.RepoManifest.ShellOperators`), which did not run.
  An `unread` one is a command that failed (its exit status) and printed nothing its adapter reads: its message has the
  lines. An `unreadable` one is a file the tool itself could not read (a syntax error). One with `not_printed` stands for
  that many findings the tool counts and did not print, whose files nobody knows.
  """
  @type finding :: %{
          required(:file) => String.t() | nil,
          required(:line) => pos_integer() | nil,
          required(:message) => String.t(),
          optional(:check) => String.t(),
          optional(:silent) => true,
          optional(:stopped_for_memory) => String.t(),
          optional(:not_started) => true,
          optional(:unread) => integer(),
          optional(:unreadable) => true,
          optional(:not_printed) => pos_integer()
        }

  @typedoc """
  What `run/4` says: the box, the entries that ran (by name), every finding, the entries that
  checked nothing and why (`unrun`), whether the box had nothing that applies (`empty?`), and the
  files a fix rewrote (`formatted`, only with `fix?: true`).
  """
  @type outcome :: %{
          box: box(),
          ran: [String.t()],
          findings: [finding()],
          unrun: [%{check: String.t(), reason: String.t()}],
          empty?: boolean(),
          formatted: [String.t()]
        }

  @typedoc """
  What `run_fixing/4` says: the last check's outcomes, the files the fixes rewrote (`formatted`), and
  the ones among those that had uncommitted changes before (`uncommitted`; every one when git could not say).
  """
  @type fixed :: %{outcomes: [outcome()], formatted: [String.t()], uncommitted: [String.t()]}

  @doc "How long one `run/4` may take, in milliseconds."
  @spec timeout_ms() :: pos_integer()
  def timeout_ms, do: @timeout_ms

  @doc "The output adapter of the manifest's `tool`: the one whose `name/0` it is, else `SymphonyElixir.StaticChecks.PlainLines`."
  @spec adapter(String.t() | nil) :: module()
  def adapter(tool), do: Enum.find(@adapters, PlainLines, &(&1.name() == tool))

  @doc """
  The entries of `box` that apply to `files` (relative to the workspace), see the moduledoc.
  `opts`: `:host` (required: the platform of the machine the checks run on,
  `SymphonyElixir.MachinePlatform`), `:cost` (`"fast"` or
  `"slow"`, default any) and `:fix?` (which command of an entry runs, default false).
  """
  @spec entries(Toolchain.t(), box(), [String.t()], keyword()) :: [map()]
  def entries(%Toolchain{} = toolchain, box, files, opts) when box in @boxes do
    host = opts |> Keyword.fetch!(:host) |> Atom.to_string()
    cost = Keyword.get(opts, :cost)
    fix? = Keyword.get(opts, :fix?, false)

    toolchain
    |> Map.fetch!(box)
    |> Enum.filter(fn entry ->
      host in Map.get(entry, "hosts", [host]) and cost in [nil, Map.get(entry, "cost")] and applies?(entry, box, files, toolchain) and
        scoped_binding?(entry, box, files, toolchain, fix?)
    end)
  end

  # A command given the changed files (`{files}`, `{sources}`) never runs with none of them: an
  # empty list would run it on everything. A `dir` it can't read leaves it to the run, which says so.
  defp scoped_binding?(_entry, :generated, _files, _toolchain, _fix?), do: true

  defp scoped_binding?(entry, _box, files, toolchain, fix?) do
    template = template(entry, fix?)

    case ProjectFiles.command_dir(entry) do
      {:ok, dir} -> Enum.all?(bindings(entry, files, toolchain, dir), fn {name, value} -> value != [] or not ProjectFiles.uses?(template, name) end)
      {:error, _why} -> true
    end
  end

  defp template(entry, fix?), do: entry[template_field(entry, fix?)]

  defp template_field(entry, true), do: if(entry["fix"], do: "fix", else: "check")
  defp template_field(entry, false), do: if(entry["check"], do: "check", else: "fix")

  # `{files}`: the changed files in the entry's scope; `{sources}`: those that are no runner's test
  # files; both under its dir.
  defp bindings(entry, files, toolchain, dir) do
    scoped = scoped(entry, files, toolchain)
    sources = Enum.reject(scoped, &TestRunner.test_file?(toolchain, &1, :any))
    %{files: ProjectFiles.under_dir(scoped, dir), sources: ProjectFiles.under_dir(sources, dir)}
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
  (required), `:host` (required) and `:cost` (as `entries/4`), `:fix?` (default false), `:secrets` (reads the
  value of a secret the toolchain or the entry names, bound into its command's environment; a name
  with no value leaves the entry unrun; none by default, `SymphonyElixir.ProjectFiles.secrets_env/2`), `:command_runner`
  (`t:SymphonyElixir.TestRunner.command_runner/0`, default the workspace's step command runner)
  and `:timeout_ms`.
  """
  @spec run(Toolchain.t(), box(), [String.t()], keyword()) :: outcome()
  def run(%Toolchain{} = toolchain, box, files, opts) when box in @boxes do
    case entries(toolchain, box, files, opts) do
      [] -> %{box: box, ran: [], findings: [], unrun: [], empty?: true, formatted: []}
      entries -> run_entries(entries, box, files, setup(toolchain, opts))
    end
  end

  @doc """
  Runs `checks` (each a box with the `cost` of its entries, nil for any) on `files` as `run/4` does. When one
  finds something and an entry has a `fix`, the fixes run, the first box's (the format) last, so what a lint
  fix wrote is formatted too, and every check runs again: what is left is what no fix settles. The entries' `check` is
  always the judge, never what a `fix` printed. `opts` are `run/4`'s, one deadline for all of it, and
  `:on_fixed`, called once the fixes ran and before the checks run again, with the files they rewrote that had no
  uncommitted changes, when there are any.
  """
  @spec run_fixing(Toolchain.t(), [{box(), String.t() | nil}], [String.t()], keyword()) :: fixed()
  def run_fixing(%Toolchain{} = toolchain, checks, files, opts) do
    if Enum.any?(checks, fn {box, cost} -> toolchain |> entries(box, files, [cost: cost] ++ opts) |> Enum.any?(&is_map_key(&1, "fix")) end),
      do: check_and_fix(toolchain, checks, files, opts),
      else: %{outcomes: run_all(toolchain, checks, files, opts), formatted: [], uncommitted: []}
  end

  defp check_and_fix(toolchain, checks, files, opts) do
    setup = setup(toolchain, opts)
    {_digests, dirty} = before = snapshot(files, setup)
    found = run_all(toolchain, checks, files, opts)

    outcomes =
      if findings_count(found) == 0 do
        found
      else
        toolchain |> only_fixes(checks) |> run_all(Enum.reverse(checks), files, [fix?: true] ++ opts)
        fixed = before |> rewritten(files, setup) |> Enum.reject(&uncommitted?(&1, dirty))
        if fixed != [], do: Keyword.get(opts, :on_fixed, fn _files -> :ok end).(fixed)
        run_all(toolchain, checks, files, opts)
      end

    formatted = rewritten(before, files, setup)
    %{outcomes: outcomes, formatted: formatted, uncommitted: Enum.filter(formatted, &uncommitted?(&1, dirty))}
  end

  # Git that could not list the uncommitted files leaves none to be taken for a committed one.
  defp uncommitted?(_file, :unread), do: true
  defp uncommitted?(file, dirty), do: file in dirty

  defp run_all(toolchain, checks, files, opts), do: Enum.map(checks, fn {box, cost} -> run(toolchain, box, files, [cost: cost] ++ opts) end)

  # An entry with only a `fix` ran it as its check.
  defp only_fixes(toolchain, checks) do
    Enum.reduce(checks, toolchain, fn {box, _cost}, toolchain ->
      Map.update!(toolchain, box, &Enum.filter(&1, fn entry -> is_map_key(entry, "fix") and is_map_key(entry, "check") end))
    end)
  end

  defp setup(toolchain, opts) do
    timeout_ms = Keyword.get(opts, :timeout_ms, @timeout_ms)

    %{
      toolchain: toolchain,
      workspace: Path.expand(Keyword.fetch!(opts, :workspace)),
      fix?: Keyword.get(opts, :fix?, false),
      deadline: Keyword.get(opts, :deadline) || System.monotonic_time(:millisecond) + timeout_ms,
      runner: Keyword.get(opts, :command_runner) || (&Workspace.run_step_command(&1, &2, nil, &3, &4)),
      read_secret: Keyword.get(opts, :secrets)
    }
  end

  defp run_entries(entries, :generated, _files, setup) do
    results = Enum.map(entries, &run_generated(&1, setup))
    rewritten = for %{rewritten: files} <- results, file <- files, uniq: true, do: file

    if setup.fix?,
      do: outcome(:generated, results, rewritten),
      else: outcome(:generated, Enum.map(results, &with_rewritten_findings(&1, "regenerate it and commit the result")), [])
  end

  defp run_entries(entries, box, files, setup) do
    before = if setup.fix?, do: snapshot(files, setup)
    results = Enum.map(entries, &run_check(&1, files, setup))
    outcome(box, results, if(setup.fix?, do: rewritten(before, files, setup), else: []))
  end

  defp outcome(box, results, formatted) do
    %{
      box: box,
      ran: for(%{name: name, unrun: nil} <- results, do: name),
      findings: Enum.flat_map(results, & &1.findings),
      unrun: for(%{name: name, unrun: reason} <- results, reason != nil, do: %{check: name, reason: reason}),
      empty?: false,
      formatted: formatted
    }
  end

  # The given files' digests and the files git lists, before a command that may rewrite files.
  defp snapshot(files, setup), do: {Map.new(files, &{&1, digest(setup.workspace, &1)}), dirty_files(setup)}

  # The given files whose contents changed since `snapshot/2`, and any other file git lists only now.
  defp rewritten({digests, dirty}, files, setup) do
    changed = Enum.filter(files, &(digest(setup.workspace, &1) != Map.fetch!(digests, &1)))
    Enum.uniq(changed ++ listed_since(dirty_files(setup), dirty))
  end

  # A name that is not text could be put in no record.
  defp listed_since(now, before) when is_list(now) and is_list(before), do: Enum.filter(now -- before, &String.valid?/1)
  defp listed_since(_now, _before), do: []

  # Without `fix?`, an entry with only a `fix` still rewrites files: each one it rewrote is a finding.
  defp run_check(entry, files, setup) do
    template = template(entry, setup.fix?)
    adapter = adapter(entry["tool"])
    fixes_here? = not setup.fix? and entry["check"] == nil
    before = if fixes_here?, do: snapshot(files, setup)

    result =
      with nil <- ShellOperators.explain(template, template_field(entry, setup.fix?)),
           {:ok, dir} <- ProjectFiles.command_dir(entry),
           {:ok, argv} <- ProjectFiles.expand(template, bindings(entry, files, setup.toolchain, dir)) do
        command_result(argv ++ OutputAdapter.report_arguments(adapter), dir, entry, adapter, setup)
      else
        problem when is_binary(problem) -> not_started(problem)
        {:error, why} -> {:unrun, why}
      end

    rewritten = if fixes_here?, do: rewritten(before, files, setup), else: []
    entry_result = entry_result(entry["name"] || template, result, rewritten)
    if fixes_here?, do: with_rewritten_findings(entry_result, "run it and commit the result"), else: entry_result
  end

  defp run_generated(entry, setup) do
    pathspecs = Enum.map(entry["paths"], &(":(glob)" <> &1))
    before = generated_state(pathspecs, setup)

    result =
      with nil <- ShellOperators.explain(entry["run"], "run"),
           {:ok, dir} <- ProjectFiles.command_dir(entry),
           {:ok, argv} <- ProjectFiles.expand(entry["run"], %{}) do
        command_result(argv, dir, entry, PlainLines, setup)
      else
        problem when is_binary(problem) -> not_started(problem)
        {:error, why} -> {:unrun, why}
      end

    rewritten = for {file, digest} <- generated_state(pathspecs, setup), Map.get(before, file) != digest, do: file
    entry_result(entry["run"], result, rewritten)
  end

  # The manifest's command is at fault, not the host: a finding, never a check that did not run.
  defp not_started(problem), do: {:ran, [%{file: nil, line: nil, message: problem, not_started: true}]}

  defp entry_result(name, {:ran, findings}, rewritten), do: %{name: name, findings: Enum.map(findings, &Map.put(&1, :check, name)), unrun: nil, rewritten: rewritten}

  defp entry_result(name, {:silent, status}, rewritten) do
    finding = %{file: nil, line: nil, message: "`#{name}` ended with status #{status} and printed nothing", silent: true}
    entry_result(name, {:ran, [finding]}, rewritten)
  end

  defp entry_result(name, {:unrun, reason}, rewritten), do: %{name: name, findings: [], unrun: reason, rewritten: rewritten}

  defp with_rewritten_findings(%{name: name, rewritten: rewritten} = result, what_to_do) do
    findings = Enum.map(rewritten, &%{check: name, file: &1, line: nil, message: "rewritten by `#{name}`: #{what_to_do}"})
    %{result | findings: result.findings ++ findings}
  end

  # The files of a generated entry's paths git lists as changed, each with its contents' digest.
  defp generated_state(pathspecs, setup) do
    listed = with :unread <- dirty_files(setup, " " <> ProjectFiles.command_line(["--" | pathspecs])), do: []
    Map.new(listed, &{&1, digest(setup.workspace, &1)})
  end

  # How a command ended: `{:ran, findings}`; `{:silent, status}` when it failed and printed nothing; or
  # `{:unrun, reason}` when it checked nothing (the time was up before it started, it timed out, could
  # not start, or the host lacks the tool).
  defp command_result(argv, dir, entry, adapter, setup) do
    remaining_ms = setup.deadline - System.monotonic_time(:millisecond)

    case ProjectFiles.secrets_env(setup.toolchain.secrets ++ Map.get(entry, "secrets", []), setup.read_secret) do
      {:error, why} -> {:unrun, why}
      {:ok, _secrets} when remaining_ms <= 0 -> {:unrun, "not reached: the time for the checks ran out before it started"}
      {:ok, secrets} -> run_command(argv, {dir, setup.workspace |> Path.join(dir) |> Path.expand()}, Map.merge(entry_env(entry, setup), secrets), adapter, {setup, remaining_ms})
    end
  end

  defp entry_env(entry, setup), do: Map.merge(setup.toolchain.env, Map.get(entry, "env", %{}))

  defp run_command(argv, {_dir, absolute_dir} = dirs, env, adapter, {setup, remaining_ms}) do
    case setup.runner.(ProjectFiles.command_line(argv), absolute_dir, env, remaining_ms) do
      {:ok, {_output, 0}} -> {:ran, []}
      {:ok, {output, status}} -> ended(String.replace(output, @ansi, ""), status, adapter, dirs)
      {:timeout, _output} -> {:unrun, "stopped: no result within #{ceil(remaining_ms / 1000)} s"}
      {:error, reason} -> {:unrun, "could not run: #{FailureCause.describe(reason)}"}
    end
  end

  # What the adapter reads wins: a finding whose text says "command not found" is still a finding.
  # Exit status 127 is the shell's own "no such program", whatever the output says.
  # A process killed for memory is why the command failed, whatever its tool read before.
  defp ended(output, status, adapter, dirs) do
    {output, memory} = MemoryKills.split(output)

    cond do
      memory != nil -> {:ran, [stopped_for_memory(output, memory) | read_findings(output, status, adapter, dirs)]}
      status == 127 -> missing_tool(status)
      (findings = read_findings(output, status, adapter, dirs)) != [] -> {:ran, findings}
      ProjectFiles.tool_missing?(output, status) -> missing_tool(status)
      true -> unparsed(TestRunner.last_error_lines(output), status)
    end
  end

  defp read_findings(output, status, adapter, dirs), do: output |> adapter.read(status) |> Enum.map(&in_workspace(&1, dirs)) |> Enum.uniq()

  defp stopped_for_memory(output, memory) do
    lines = output |> TestRunner.last_error_lines() |> Enum.take(-@fallback_lines) |> Enum.map_join(&"\n    #{&1}")
    printed = if lines == "", do: "", else: ". The last lines it printed:" <> lines
    %{file: nil, line: nil, message: "was stopped for memory: #{memory}#{printed}", stopped_for_memory: memory}
  end

  defp unparsed([], status), do: {:silent, status}
  defp unparsed(lines, status), do: {:ran, lines |> Enum.take(-@fallback_lines) |> OutputAdapter.unread(status)}

  defp missing_tool(status), do: {:unrun, "not installed on this host (exit status #{status})"}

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

  # The files git lists as changed or not tracked, in `pathspecs` alone when given; `:unread` when it can't say. Each
  # is `XY <path>`, ended by a NUL, the one form in which git never quotes or escapes a name.
  defp dirty_files(setup, pathspecs \\ "") do
    case setup.runner.(@git_status <> pathspecs, setup.workspace, %{}, @git_timeout_ms) do
      {:ok, {output, 0}} -> output |> String.split(<<0>>, trim: true) |> listed_paths()
      _unreadable -> :unread
    end
  end

  # Anything else in the output (a warning of the shell's) may hide a file, so the list is not trusted.
  defp listed_paths(records) do
    if Enum.all?(records, &(&1 =~ @git_status_record)),
      do: Enum.map(records, &binary_part(&1, 3, byte_size(&1) - 3)),
      else: :unread
  end

  defp digest(workspace, file) do
    case File.read(Path.join(workspace, file)) do
      {:ok, contents} -> :erlang.md5(contents)
      {:error, reason} -> reason
    end
  end

  @doc "How many findings `outcomes` hold."
  @spec findings_count([outcome()]) :: non_neg_integer()
  def findings_count(outcomes), do: outcomes |> Enum.map(&count(&1.findings)) |> Enum.sum()

  @doc "How many findings `findings` stand for, the ones a tool counted and did not print included."
  @spec count([finding()]) :: non_neg_integer()
  def count(findings), do: findings |> Enum.map(&Map.get(&1, :not_printed, 1)) |> Enum.sum()

  @doc """
  `outcomes` as the text a machine step keeps: a line for each box with what ran and how many
  findings, or that it is empty, its findings under it, and a last line with the count.
  """
  @spec report([outcome()]) :: String.t()
  def report(outcomes) do
    found =
      case findings_count(outcomes) do
        0 -> "No findings."
        count -> "#{count_text(count)}."
      end

    last =
      case outcomes |> Enum.flat_map(& &1.unrun) |> length() do
        0 -> found
        1 -> found <> " 1 check did not run."
        count -> found <> " #{count} checks did not run."
      end

    Enum.join(Enum.flat_map(outcomes, &box_lines/1) ++ [last], "\n") <> "\n"
  end

  defp box_lines(%{empty?: true, box: box}), do: ["#{box}: empty, nothing in the manifest checks these files"]

  defp box_lines(%{box: box, ran: ran, findings: findings, unrun: unrun}) do
    ran_text = if ran == [], do: [], else: ["ran #{Enum.join(ran, ", ")}"]
    count = if findings == [], do: "no findings", else: count_text(count(findings))
    unrun_text = if unrun == [], do: [], else: ["#{length(unrun)} not run"]

    ["#{box}: #{Enum.join(ran_text ++ [count] ++ unrun_text, ", ")}"] ++
      Enum.map(findings, &("  #{&1.check}: " <> finding_text(&1))) ++ Enum.map(unrun, &"  #{&1.check}: not run: #{&1.reason}")
  end

  defp count_text(1), do: "1 finding"
  defp count_text(count), do: "#{count} findings"

  defp finding_text(%{file: nil, message: message}), do: message
  defp finding_text(%{file: file, line: nil, message: message}), do: "#{file}: #{message}"
  defp finding_text(%{file: file, line: line, message: message}), do: "#{file}:#{line}: #{message}"
end
