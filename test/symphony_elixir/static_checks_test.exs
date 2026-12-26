defmodule SymphonyElixir.StaticChecksTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.PhaseSteps.StepSentence
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.StaticChecks

  @biome ~s({"diagnostics":[{"category":"lint/suspicious/noExplicitAny","description":"Unexpected any.","location":{"path":{"file":"src/a.ts"},"start":{"line":12}}}]})

  @git_status "git status --porcelain --untracked-files=all --no-renames -z 2>/dev/null"

  setup do
    workspace = Path.join(System.tmp_dir!(), "static-checks-#{System.unique_integer([:positive])}")

    for path <- ["apps/web/src/a.ts", "apps/web/src/b.test.ts", "lib/app.ex", "dist/out.js", "README.md"] do
      File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
      File.write!(Path.join(workspace, path), "before")
    end

    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  defp toolchain(fields), do: struct!(Toolchain, Keyword.merge([host: :linux, ignore: ["dist/**"]], fields))

  defp recording(answer) do
    parent = self()

    fn command, dir, env, timeout_ms ->
      send(parent, {:ran, command, dir, env, timeout_ms})
      answer.(command)
    end
  end

  defp ran do
    receive do
      {:ran, command, dir, env, _timeout_ms} -> [{command, dir, env} | ran()]
    after
      0 -> []
    end
  end

  test "a box the manifest leaves empty, or with no entry for these files or this host, is empty, never passed", ctx do
    opts = [host: :linux, workspace: ctx.workspace, command_runner: recording(fn _command -> {:ok, {"", 0}} end)]
    assert StaticChecks.run(toolchain([]), :types, ["lib/app.ex"], opts) == %{box: :types, ran: [], findings: [], unrun: [], empty?: true, formatted: []}

    lint = [%{"name" => "shellcheck", "check" => "shellcheck {files}", "files" => ["**/*.sh"], "cost" => "fast", "tool" => "other", "source" => "s"}]
    assert %{empty?: true} = StaticChecks.run(toolchain(lint: lint), :lint, ["lib/app.ex"], opts)

    on_macos = [%{"check" => "swiftlint", "files" => ["**/*.ex"], "hosts" => ["macos"], "cost" => "fast", "tool" => "swiftlint", "source" => "s"}]
    assert %{empty?: true} = StaticChecks.run(toolchain(lint: on_macos), :lint, ["lib/app.ex"], opts)
    assert %{empty?: false} = StaticChecks.run(toolchain(lint: on_macos), :lint, ["lib/app.ex"], [host: :macos] ++ opts)

    slow = [%{"check" => "mix dialyzer", "cost" => "slow", "tool" => "other", "source" => "s"}]
    assert %{empty?: true} = StaticChecks.run(toolchain(types: slow), :types, ["lib/app.ex"], [cost: "fast"] ++ opts)
    assert StaticChecks.entries(toolchain(types: slow), :types, ["lib/app.ex"], host: :linux, cost: "slow") == slow
    assert StaticChecks.entries(toolchain(types: slow), :types, ["lib/app.ex"], host: :linux) == slow
    assert ran() |> length() == 1

    # A command given the changed files never runs with none: in its scope but outside its dir.
    elsewhere = [%{"name" => "credo", "check" => "mix credo {files}", "dir" => "apps/core", "files" => ["**/*.ex"], "cost" => "fast", "tool" => "credo", "source" => "s"}]
    assert %{empty?: true} = StaticChecks.run(toolchain(lint: elsewhere), :lint, ["lib/app.ex"], opts)
    assert %{empty?: false} = StaticChecks.run(toolchain(lint: elsewhere), :lint, ["apps/core/lib/a.ex"], opts)
    unreadable_dir = [%{"check" => "mix credo {files}", "dir" => "{module_dir}", "cost" => "fast", "tool" => "credo", "source" => "s"}]
    assert StaticChecks.entries(toolchain(lint: unreadable_dir), :lint, ["lib/app.ex"], host: :linux) == unreadable_dir
  end

  test "a command with a shell operator is not started: it is a finding that says why, never a check that did not run", ctx do
    opts = [host: :linux, workspace: ctx.workspace, command_runner: recording(fn _command -> {:ok, {"", 0}} end)]
    lint = [%{"name" => "eslint", "check" => "eslint {files} | tee out", "fix" => "eslint --fix {files} ; true", "cost" => "fast", "tool" => "other", "source" => "s"}]

    assert %{findings: [finding], unrun: []} = StaticChecks.run(toolchain(lint: lint), :lint, ["lib/app.ex"], opts)

    assert finding == %{
             check: "eslint",
             file: nil,
             line: nil,
             message: "`|` in this `check` would be passed to `eslint` as an argument: Symphony runs it without a shell. Write one command per `check`.",
             not_started: true
           }

    assert %{findings: [%{message: "`;` in this `fix`" <> _why}]} = StaticChecks.run(toolchain(lint: lint), :lint, ["lib/app.ex"], [fix?: true] ++ opts)

    generated = [%{"run" => "gen > api.json", "paths" => ["api.json"], "source" => "s"}]
    assert %{findings: [%{message: "`>` in this `run`" <> _why}], unrun: []} = StaticChecks.run(toolchain(generated: generated), :generated, ["lib/app.ex"], opts)
    refute Enum.any?(ran(), fn {command, _dir, _env} -> command =~ ~r/eslint|gen / end)
  end

  test "an entry runs its check in its dir on its files, the tool's report flags added, its findings named from the workspace", ctx do
    lint = [
      %{
        "name" => "biome lint",
        "check" => "yarn biome lint {files}",
        "fix" => "yarn biome lint --write {files}",
        "dir" => "apps/web",
        "files" => ["apps/web/**/*.ts"],
        "env" => %{"CI" => "1"},
        "cost" => "fast",
        "tool" => "biome",
        "source" => "s"
      }
    ]

    runner = recording(fn _command -> {:ok, {@biome, 1}} end)
    files = ["apps/web/src/a.ts", "apps/web/src/b.test.ts", "lib/app.ex", "dist/out.js"]

    assert StaticChecks.run(toolchain(lint: lint, env: %{"NODE_ENV" => "test"}), :lint, files, host: :linux, workspace: ctx.workspace, command_runner: runner) == %{
             box: :lint,
             ran: ["biome lint"],
             findings: [%{check: "biome lint", file: "apps/web/src/a.ts", line: 12, message: "lint/suspicious/noExplicitAny: Unexpected any."}],
             unrun: [],
             empty?: false,
             formatted: []
           }

    web = Path.join(ctx.workspace, "apps/web")
    assert [{"yarn biome lint src/a.ts src/b.test.ts --reporter=json", ^web, %{"CI" => "1", "NODE_ENV" => "test"}}] = ran()
  end

  test "{sources} leaves out the test files of the manifest's test runners; `when` runs an entry for a file outside its scope unless it takes the files", ctx do
    lint = [%{"name" => "typecheck", "check" => "tsc {sources}", "files" => ["apps/**"], "when" => ["README.md"], "cost" => "fast", "tool" => "tsc", "source" => "s"}]
    tests = [%{"test_files" => ["**/*.test.ts"], "run" => "vitest run {files}", "tool" => "vitest", "source" => "s"}]
    runner = recording(fn _command -> {:ok, {"", 0}} end)

    assert %{ran: ["typecheck"], findings: []} =
             StaticChecks.run(toolchain(lint: lint, tests: tests), :lint, ["apps/web/src/a.ts", "apps/web/src/b.test.ts"], host: :linux, workspace: ctx.workspace, command_runner: runner)

    assert [{"tsc apps/web/src/a.ts --pretty false", _dir, _env}] = ran()

    # With no source among the changed files, or only a `when` match, `tsc {sources}` would check
    # everything: it does not run.
    assert %{empty?: true} = StaticChecks.run(toolchain(lint: lint, tests: tests), :lint, ["README.md"], host: :linux, workspace: ctx.workspace, command_runner: runner)
    assert %{empty?: true} = StaticChecks.run(toolchain(lint: lint, tests: tests), :lint, ["apps/web/src/b.test.ts"], host: :linux, workspace: ctx.workspace, command_runner: runner)

    whole = [%{(lint |> hd()) | "check" => "tsc --noEmit"}]
    assert %{ran: ["typecheck"]} = StaticChecks.run(toolchain(lint: whole, tests: tests), :lint, ["README.md"], host: :linux, workspace: ctx.workspace, command_runner: runner)
    assert [{"tsc --noEmit --pretty false", _dir, _env}] = ran()
  end

  test "the secrets the toolchain and the entry name are read into its environment; one with no value leaves it unrun", ctx do
    lint = [%{"name" => "lint", "check" => "./lint.sh {files}", "secrets" => ["API_KEY"], "cost" => "fast", "tool" => "other", "source" => "s"}]
    secrets = %{"API_KEY" => "api-value", "DB_URL" => "db-value"}
    opts = [host: :linux, workspace: ctx.workspace, command_runner: recording(fn _command -> {:ok, {"", 0}} end), secrets: &Map.get(secrets, &1)]

    assert %{ran: ["lint"], unrun: []} = StaticChecks.run(toolchain(lint: lint, secrets: ["DB_URL"]), :lint, ["lib/app.ex"], opts)
    assert [{"./lint.sh lib/app.ex", _dir, %{"API_KEY" => "api-value", "DB_URL" => "db-value"}}] = ran()

    assert %{ran: [], unrun: [%{reason: reason}]} = StaticChecks.run(toolchain(lint: lint, secrets: ["MISSING"]), :lint, ["lib/app.ex"], opts)
    assert reason == "the secret MISSING the manifest names has no value in this run"
    assert ran() == []
  end

  describe "run_fixing/4" do
    # A formatter and a linter whose check finds `before` in a file and whose fix, when it has one, rewrites it.
    defp checked_by_content(ctx, dirty \\ "") do
      file = Path.join(ctx.workspace, "lib/app.ex")

      recording(fn
        "git status" <> _porcelain -> {:ok, {dirty, 0}}
        "fmt --write" <> _files -> {:ok, {to_string(File.write(file, "formatted") == :ok), 0}}
        "fmt" <> _files -> if File.read!(file) == "formatted", do: {:ok, {"", 0}}, else: {:ok, {"lib/app.ex:1: not formatted\n", 1}}
        "lint" <> _files -> {:ok, {"", 0}}
      end)
    end

    defp entry(name, fields), do: Map.merge(%{"name" => name, "check" => name, "cost" => "fast", "tool" => "other", "source" => "s"}, fields)

    defp run_fixing(ctx, runner, fields) do
      opts = [host: :linux, workspace: ctx.workspace, command_runner: runner]
      StaticChecks.run_fixing(toolchain(fields), [{:format, "fast"}, {:lint, "fast"}], ["lib/app.ex"], opts)
    end

    defp commands, do: for({command, _dir, _env} <- ran(), not String.starts_with?(command, "git"), do: command)

    test "a finding a declared fix settles is fixed, lint before format, and checked again", ctx do
      fields = [format: [entry("fmt", %{"fix" => "fmt --write"})], lint: [entry("lint", %{"fix" => "lint --fix"})]]
      assert %{outcomes: outcomes, formatted: ["lib/app.ex"], uncommitted: []} = run_fixing(ctx, checked_by_content(ctx), fields)
      assert StaticChecks.findings_count(outcomes) == 0
      assert commands() == ["fmt", "lint", "lint --fix", "fmt --write", "fmt", "lint"]

      # Nothing found: the checks run once and no fix does.
      assert %{formatted: []} = run_fixing(ctx, checked_by_content(ctx), fields)
      assert commands() == ["fmt", "lint"]
    end

    test "a file with uncommitted changes is said apart, and so is every file when git's list can't be read", ctx do
      fields = [format: [entry("fmt", %{"fix" => "fmt --write"})]]

      for listed <- [" M lib/app.ex\0", "warning: a line of the shell's\n M lib/app.ex\0"] do
        File.write!(Path.join(ctx.workspace, "lib/app.ex"), "before")
        assert %{formatted: ["lib/app.ex"], uncommitted: ["lib/app.ex"]} = run_fixing(ctx, checked_by_content(ctx, listed), fields)
      end
    end

    test "a formatter with no fix is checked once and rewrites nothing; one with only a fix rewrote on the first pass", ctx do
      assert %{outcomes: outcomes, formatted: []} = run_fixing(ctx, checked_by_content(ctx), format: [entry("fmt", %{})])
      assert StaticChecks.findings_count(outcomes) == 1
      assert commands() == ["fmt"]

      only_fix = "fmt" |> entry(%{"fix" => "fmt --write"}) |> Map.delete("check")
      assert %{outcomes: outcomes, formatted: ["lib/app.ex"]} = run_fixing(ctx, checked_by_content(ctx), format: [only_fix])
      assert StaticChecks.findings_count(outcomes) == 0
      assert commands() == ["fmt --write", "fmt --write"]
    end
  end

  test "a failure nothing parses keeps its last lines; a check that checked nothing is unrun, never a finding", ctx do
    entry = %{"check" => "./lint.sh", "cost" => "fast", "tool" => "mystery", "source" => "s"}

    run = fn answer, entry ->
      StaticChecks.run(toolchain(lint: [entry]), :lint, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: fn _c, _d, _e, _t -> answer end, timeout_ms: 5_000)
    end

    unrun = fn answer, entry ->
      assert %{ran: [], findings: [], unrun: [%{reason: reason}]} = run.(answer, entry)
      reason
    end

    assert %{ran: ["./lint.sh"], findings: [finding], unrun: []} = run.({:ok, {"\e[31msomething broke\e[0m\n\n", 1}}, entry)
    assert finding == %{check: "./lint.sh", file: nil, line: nil, message: "ended with status 1, and Symphony could not read a finding in what it printed:\n    something broke", unread: 1}
    assert %{ran: [], findings: [], unrun: [%{check: "./lint.sh", reason: reason}]} = run.({:ok, {"sh: ./lint.sh: not found\n", 127}}, entry)
    assert reason == "not installed on this host (exit status 127)"
    assert unrun.({:ok, {"error Command \"biome\" not found.\n", 1}}, entry) == "not installed on this host (exit status 1)"
    assert unrun.({:timeout, "half"}, entry) == "stopped: no result within 5 s"
    assert unrun.({:error, :enoent}, entry) == "could not run: no such file or directory"
    assert %{ran: ["./lint.sh"], findings: [], unrun: []} = run.({:ok, {"all good", 0}}, entry)
    assert %{ran: ["./lint.sh"], findings: [], unrun: []} = run.({:ok, {"", 0}}, entry)

    # A process killed for memory is why it failed, whatever its tool named before; the exit status alone says nothing.
    memory = "this host ran out of memory for its runs: this one, alone there, used 7,884 MB and is guaranteed 3,072 MB"
    killed = "\n\nThe system stopped a process of this command for memory: #{memory}.\n"
    assert %{findings: [finding]} = outcome = run.({:ok, {"api:typecheck: Killed" <> killed, 137}}, entry)
    assert %{file: nil, stopped_for_memory: ^memory} = finding
    assert StaticChecks.report([outcome]) =~ "  ./lint.sh: was stopped for memory: #{memory}. The last lines it printed:\n    api:typecheck: Killed\n1 finding.\n"
    assert StepSentence.checks([outcome]) == "`./lint.sh` was stopped for memory: #{memory}"
    assert %{findings: [%{message: "was stopped for memory: " <> ^memory}]} = run.({:ok, {killed, 137}}, entry)
    assert %{findings: [%{unread: 137} = unread]} = run.({:ok, {"api:typecheck: Killed", 137}}, entry)
    refute is_map_key(unread, :stopped_for_memory)

    # A failure that says nothing is a failure all the same.
    for nothing <- ["", " \n\e[0m\n"] do
      assert %{ran: ["./lint.sh"], findings: [silent], unrun: []} = outcome = run.({:ok, {nothing, 3}}, entry)
      assert silent == %{check: "./lint.sh", file: nil, line: nil, message: "`./lint.sh` ended with status 3 and printed nothing", silent: true}
      assert StaticChecks.report([outcome]) =~ "  ./lint.sh: `./lint.sh` ended with status 3 and printed nothing\n1 finding.\n"
    end

    modules = %{entry | "check" => "./gradlew {module}:lint"}
    assert unrun.({:ok, {"", 0}}, modules) == "could not expand the command: {module} comes from the repository's facts pack, which Symphony does not build yet"

    braces = Map.put(entry, "dir", "{module_dir}")
    assert unrun.({:ok, {"", 0}}, braces) == "could not expand the command: {module_dir} comes from the repository's facts pack, which Symphony does not build yet"

    # What the adapter reads wins over a "command not found" in the tool's own output.
    plain = %{entry | "tool" => "other"}

    assert %{ran: ["./lint.sh"], findings: [%{file: "lib/app.ex", line: 3, message: "sh: command not found is printed here"}], unrun: []} =
             run.({:ok, {"lib/app.ex:3: sh: command not found is printed here\n", 1}}, plain)

    compile = %{entry | "check" => "mix compile", "tool" => "mix-compile"}
    assert %{findings: [%{file: nil, line: nil, unread: 1, message: "ended with status 1" <> _printed}]} = run.({:ok, {"Compiling 2 files (.ex)\n** (Mix) Could not start the compiler\n", 1}}, compile)

    odd = %{entry | "check" => "./lint.sh {files:}"}
    assert unrun.({:ok, {"", 0}}, odd) == "could not expand the command: {files:} is not a placeholder Symphony knows"
  end

  test "an entry the deadline passed before it started is not reached, not timed out", ctx do
    lint = [
      %{"name" => "slow", "check" => "./slow.sh", "cost" => "fast", "tool" => "other", "source" => "s"},
      %{"name" => "next", "check" => "./next.sh", "cost" => "fast", "tool" => "other", "source" => "s"}
    ]

    runner =
      recording(fn "./slow.sh" ->
        Process.sleep(600)
        {:timeout, ""}
      end)

    deadline = System.monotonic_time(:millisecond) + 500

    assert %{ran: [], findings: [], unrun: [%{check: "slow", reason: "stopped: no result within " <> _}, %{check: "next", reason: "not reached: the time for the checks ran out before it started"}]} =
             StaticChecks.run(toolchain(lint: lint), :lint, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: runner, deadline: deadline)

    assert [{"./slow.sh", _dir, _env}] = ran()
  end

  test "with fix?, an entry's fix runs (its check otherwise), and the outcome names the files it rewrote", ctx do
    format = [
      %{"name" => "mix format", "check" => "mix format --check-formatted", "fix" => "mix format", "files" => ["**/*.ex"], "cost" => "fast", "tool" => "mix-format", "source" => "s"},
      %{"name" => "credo", "check" => "mix credo --strict {files}", "files" => ["**/*.ex"], "cost" => "fast", "tool" => "credo", "source" => "s"}
    ]

    runner =
      recording(fn
        "mix format" ->
          File.write!(Path.join(ctx.workspace, "lib/app.ex"), "after")
          {:ok, {"", 0}}

        @git_status ->
          if File.exists?(Path.join(ctx.workspace, "lib/app.ex.orig")), do: {:ok, {" M lib/app.ex\0?? lib/new.ex\0A  lib/moved.ex\0", 0}}, else: {:ok, {" M lib/app.ex\0", 0}}

        "mix credo" <> _rest ->
          File.write!(Path.join(ctx.workspace, "lib/app.ex.orig"), "")
          {:ok, {"", 0}}
      end)

    assert %{ran: ["mix format", "credo"], findings: [], formatted: ["lib/app.ex", "lib/new.ex", "lib/moved.ex"]} =
             StaticChecks.run(toolchain(format: format), :format, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: runner, fix?: true)

    assert [@git_status, "mix format", "mix credo --strict lib/app.ex --format oneline", @git_status] = Enum.map(ran(), &elem(&1, 0))

    # A fixer with no check mode runs its fix in a check too; git that can't say lists nothing.
    fix_only = [%{"fix" => "gofmt -w {files}", "cost" => "fast", "tool" => "other", "source" => "s"}]
    quiet = recording(fn command -> {:ok, {"", if(command =~ "git status", do: 128, else: 0)}} end)

    assert %{ran: ["gofmt -w {files}"], formatted: []} =
             StaticChecks.run(toolchain(format: fix_only), :format, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: quiet, fix?: true)

    assert %{ran: ["gofmt -w {files}"], findings: [], formatted: []} =
             StaticChecks.run(toolchain(format: fix_only), :format, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: quiet)

    assert [@git_status, "gofmt -w lib/app.ex", @git_status, @git_status, "gofmt -w lib/app.ex", @git_status] = Enum.map(ran(), &elem(&1, 0))
  end

  test "without fix?, each file a fix-only entry rewrites is a finding, and nothing is formatted", ctx do
    fix_only = [%{"name" => "gofmt", "fix" => "gofmt -w {files}", "cost" => "fast", "tool" => "other", "source" => "s"}]

    runner =
      recording(fn
        "gofmt" <> _files ->
          File.write!(Path.join(ctx.workspace, "lib/app.ex"), "after")
          File.write!(Path.join(ctx.workspace, "rewrote"), "")
          {:ok, {"", 0}}

        @git_status ->
          if File.exists?(Path.join(ctx.workspace, "rewrote")), do: {:ok, {" M lib/app.ex\0 M lib/other.ex\0", 0}}, else: {:ok, {"", 0}}
      end)

    assert StaticChecks.run(toolchain(format: fix_only), :format, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: runner) == %{
             box: :format,
             ran: ["gofmt"],
             findings: [
               %{check: "gofmt", file: "lib/app.ex", line: nil, message: "rewritten by `gofmt`: run it and commit the result"},
               %{check: "gofmt", file: "lib/other.ex", line: nil, message: "rewritten by `gofmt`: run it and commit the result"}
             ],
             unrun: [],
             empty?: false,
             formatted: []
           }
  end

  test "a generated entry runs when its inputs change and fails on each path it rewrites", ctx do
    generated = [%{"run" => "mix gen.schema", "paths" => ["priv/*.json"], "when" => ["lib/**/*.ex"], "source" => "s"}]

    runner =
      recording(fn
        @git_status <> " -- " <> _paths ->
          if File.exists?(Path.join(ctx.workspace, "ran")), do: {:ok, {" M priv/schema.json\0 M priv/old.json\0", 0}}, else: {:ok, {" M priv/old.json\0", 0}}

        "mix gen.schema" ->
          File.write!(Path.join(ctx.workspace, "ran"), "")
          {:ok, {"", 0}}
      end)

    assert StaticChecks.run(toolchain(generated: generated), :generated, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: runner) == %{
             box: :generated,
             ran: ["mix gen.schema"],
             findings: [%{check: "mix gen.schema", file: "priv/schema.json", line: nil, message: "rewritten by `mix gen.schema`: regenerate it and commit the result"}],
             unrun: [],
             empty?: false,
             formatted: []
           }

    assert [@git_status <> " -- ':(glob)priv/*.json'", "mix gen.schema", @git_status <> " -- ':(glob)priv/*.json'"] = Enum.map(ran(), &elem(&1, 0))

    File.rm!(Path.join(ctx.workspace, "ran"))

    assert %{findings: [], formatted: ["priv/schema.json"]} =
             StaticChecks.run(toolchain(generated: generated), :generated, ["lib/app.ex"], host: :linux, workspace: ctx.workspace, command_runner: runner, fix?: true)

    assert %{empty?: true} = StaticChecks.run(toolchain(generated: generated), :generated, ["README.md"], host: :linux, workspace: ctx.workspace, command_runner: runner)

    always = [%{"run" => "make gen", "paths" => ["gen/**"], "source" => "s"}]
    failing = recording(fn command -> if command == "make gen", do: {:ok, {"gen/a.go:3: bad input\n", 2}}, else: {:ok, {"", 0}} end)

    assert %{findings: [%{file: "gen/a.go", line: 3, message: "bad input"}]} =
             StaticChecks.run(toolchain(generated: always), :generated, ["README.md"], host: :linux, workspace: ctx.workspace, command_runner: failing)

    unexpandable = [%{"run" => "make gen {module}", "paths" => ["gen/**"], "source" => "s"}]

    assert %{ran: [], unrun: [%{check: "make gen {module}", reason: "could not expand the command: {module} comes from the repository's facts pack, which Symphony does not build yet"}]} =
             StaticChecks.run(toolchain(generated: unexpandable), :generated, ["README.md"], host: :linux, workspace: ctx.workspace, command_runner: failing)
  end

  test "a tool names a file from its dir or by an absolute path; the report lists each box and counts the findings", ctx do
    lint = [%{"name" => "eslint", "check" => "eslint {files}", "dir" => "apps/web", "files" => ["apps/**"], "cost" => "fast", "tool" => "eslint", "source" => "s"}]

    report =
      ~s([{"filePath":"#{ctx.workspace}/apps/web/src/a.ts","messages":[{"ruleId":"no-console","message":"Unexpected console.","line":2}]},{"filePath":"/elsewhere/x.ts","messages":[{"ruleId":"r","message":"m","line":1}]}])

    runner = fn _command, _dir, _env, _timeout -> {:ok, {report, 1}} end

    lint_outcome = StaticChecks.run(toolchain(lint: lint), :lint, ["apps/web/src/a.ts"], host: :linux, workspace: ctx.workspace, command_runner: runner)
    assert [%{file: "apps/web/src/a.ts", line: 2}, %{file: "/elsewhere/x.ts", line: 1}] = lint_outcome.findings

    types = StaticChecks.run(toolchain([]), :types, ["apps/web/src/a.ts"], host: :linux, workspace: ctx.workspace, command_runner: runner)
    format = %{box: :format, ran: ["prettier"], findings: [], unrun: [], empty?: false, formatted: []}

    assert StaticChecks.findings_count([format, lint_outcome, types]) == 2

    assert StaticChecks.report([format, lint_outcome, types]) == """
           format: ran prettier, no findings
           lint: ran eslint, 2 findings
             eslint: apps/web/src/a.ts:2: no-console: Unexpected console.
             eslint: /elsewhere/x.ts:1: r: m
           types: empty, nothing in the manifest checks these files
           2 findings.
           """

    findings = [%{check: "x", file: "a.ex", line: nil, message: "not formatted"}, %{check: "x", file: nil, line: nil, message: "boom"}]
    one = %{lint_outcome | findings: findings}
    assert StaticChecks.report([one]) =~ "  x: a.ex: not formatted\n  x: boom\n2 findings.\n"
    assert StaticChecks.report([%{one | findings: [hd(one.findings)]}]) =~ "lint: ran eslint, 1 finding\n  x: a.ex: not formatted\n1 finding.\n"
    assert StaticChecks.report([format]) =~ "No findings.\n"

    missing = %{format | ran: [], unrun: [%{check: "prettier", reason: "not installed on this host (exit status 127)"}]}
    assert StaticChecks.report([missing]) == "format: no findings, 1 not run\n  prettier: not run: not installed on this host (exit status 127)\nNo findings. 1 check did not run.\n"
    assert StaticChecks.report([missing, %{missing | box: :lint}]) =~ "No findings. 2 checks did not run.\n"
    assert StaticChecks.timeout_ms() == 300_000
  end
end
