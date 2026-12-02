defmodule SymphonyElixir.StaticChecksTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{ProjectFiles, StaticChecks}
  alias SymphonyElixir.StaticChecks.{GoModule, MixProject, SwiftPackage}

  # A workspace shaped like Symphony's: Elixir at the root, a Swift package in `macos/`, and a Go
  # module in `tools/`.
  setup do
    workspace = Path.join(System.tmp_dir!(), "static-checks-#{System.unique_integer([:positive])}")

    for {path, text} <- [
          {"mix.exs", "{:credo, \"~> 1.7\"}"},
          {"lib/app.ex", "defmodule App do\nend\n"},
          {"docs/notes.md", ""},
          {"macos/Package.swift", ""},
          {"macos/.swiftlint.yml", ""},
          {"macos/Sources/Core/Shift.swift", ""},
          {"tools/go.mod", ""},
          {"tools/cmd/main.go", ""}
        ] do
      File.mkdir_p!(Path.dirname(Path.join(workspace, path)))
      File.write!(Path.join(workspace, path), text)
    end

    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace, files: ["lib/app.ex", "docs/notes.md", "macos/Sources/Core/Shift.swift", "tools/cmd/main.go", "loose/file.txt"]}
  end

  # A command runner that tells the test what ran and answers from `answers`, the first whose
  # pattern the command holds, else passes.
  defp runner(answers) do
    test_pid = self()

    fn command, dir, env, timeout_ms ->
      send(test_pid, {:ran, command, dir, env, timeout_ms})
      answer(answers, command)
    end
  end

  defp answer(answers, command) do
    case Enum.find(answers, fn {pattern, _answer} -> command =~ pattern end) do
      {_pattern, answer} -> answer
      nil -> {:ok, {"", 0}}
    end
  end

  defp ran(commands \\ []) do
    receive do
      {:ran, command, _dir, _env, _timeout_ms} -> ran([command | commands])
    after
      0 -> commands |> Enum.reverse() |> Enum.reject(&(&1 == "git status --porcelain"))
    end
  end

  test "each file belongs to the nearest project, and only a project with something to run is kept", ctx do
    assert length(StaticChecks.adapters("default")) == 5
    assert StaticChecks.timeout_ms() == 300_000

    groups = StaticChecks.group_by_project("default", ctx.workspace, ctx.files)

    assert Enum.map(groups, &{&1.adapter, &1.project_dir, &1.files}) == [
             {MixProject, ".", ["lib/app.ex", "docs/notes.md", "loose/file.txt"]},
             {SwiftPackage, "macos", ["macos/Sources/Core/Shift.swift"]},
             {GoModule, "tools", ["tools/cmd/main.go"]}
           ]

    assert [elixir, %{fixers: [], checks: [%{name: "swiftlint"}]}, _go] = groups
    assert %{fixers: [%{name: "mix format"}], checks: [%{name: "mix compile"}, %{name: "credo"}]} = elixir

    # Nothing the projects declare covers these files, and one is in no project the adapters know.
    assert StaticChecks.group_by_project("default", ctx.workspace, ["docs/notes.md", "macos/README.md"]) == []
    File.rm!(Path.join(ctx.workspace, "mix.exs"))
    assert StaticChecks.group_by_project("default", ctx.workspace, ["lib/app.ex"]) == []
    assert ProjectFiles.nearest("lib/app.ex", ctx.workspace, StaticChecks.adapters("default")) == nil
  end

  test "fix_and_check runs each project's fixers then its checks in its directory, and names the files a fixer changed", ctx do
    groups = StaticChecks.group_by_project("default", ctx.workspace, ctx.files)
    test_pid = self()
    workspace = ctx.workspace

    formatting = fn command, dir, _env, timeout_ms ->
      send(test_pid, {:ran, command, dir, %{}, timeout_ms})
      if command =~ "mix format", do: File.write!(Path.join(dir, "lib/app.ex"), "defmodule App do\nend\n# formatted\n")
      # `mix format` follows the project's inputs: it also rewrote a file outside the change.
      status = if Process.put(:status_read, true), do: " M lib/app.ex\n M lib/other.ex\nR  a.ex -> lib/moved.ex\n", else: " M lib/app.ex\n"
      {:ok, {if(command =~ "git status", do: status, else: ""), 0}}
    end

    outcome = StaticChecks.fix_and_check(ctx.workspace, groups, command_runner: formatting)

    assert_received {:ran, "git status --porcelain", ^workspace, %{}, _timeout_ms}
    assert_received {:ran, "mix format", ^workspace, %{}, timeout_ms} when timeout_ms <= 300_000
    macos = Path.join(workspace, "macos")
    assert_received {:ran, "swiftlint lint --quiet Sources/Core/Shift.swift", ^macos, %{}, _timeout_ms}

    assert ran() == ["mix compile --warnings-as-errors", "mix credo --strict --format oneline lib/app.ex", "gofmt -w cmd/main.go", "go vet ./cmd"]

    assert outcome.formatted == ["lib/app.ex", "lib/other.ex", "lib/moved.ex"]
    assert Enum.map(outcome.results, &{&1.name, &1.project_dir, &1.status}) == [{"mix compile", ".", :ok}, {"credo", ".", :ok}, {"swiftlint", "macos", :ok}, {"go vet", "tools", :ok}]
    assert StaticChecks.findings_count(outcome) == 0
    refute StaticChecks.timed_out?(outcome)
    assert StaticChecks.report(outcome) =~ "go vet (tools): ok\nNo findings.\n"
  end

  test "a failed compile nothing parses in keeps what failed, without the build's progress lines", ctx do
    groups = StaticChecks.group_by_project("default", ctx.workspace, ctx.files)
    output = "==> finch\nCompiling 23 files (.ex)\nGenerated finch app\n==> symphony_elixir\nCompiling 498 files (.ex)\n** (CompileError) lib/app.ex: cannot compile module App\n"

    outcome = StaticChecks.fix_and_check(ctx.workspace, groups, command_runner: runner([{"mix compile", {:ok, {output, 1}}}]))
    by_name = Map.new(outcome.results, &{&1.name, &1})

    assert by_name["mix compile"].findings == ["** (CompileError) lib/app.ex: cannot compile module App"]
  end

  test "a failed tool's findings are file:line lines relative to the workspace, or its last 30 lines when nothing parses", ctx do
    groups = StaticChecks.group_by_project("default", ctx.workspace, ctx.files)
    macos = Path.join(ctx.workspace, "macos")
    raw = Enum.map_join(1..35, "\n", &"\e[31mline #{&1}\e[0m")

    answers = [
      {"mix format", {:ok, {raw, 1}}},
      {"credo", {:ok, {"[R] ↗ lib/app.ex:3:5 Modules should have a @moduledoc tag.\n[R] ↗ lib/app.ex:3:5 Modules should have a @moduledoc tag.\n", 12}}},
      {"swiftlint", {:ok, {"#{macos}/Sources/Core/Shift.swift:3:1: warning: Line Length Violation: too long (line_length)\n/elsewhere/Other.swift:1: error: gone\n", 2}}},
      {"go vet", {:ok, {"# tools/cmd\n./cmd/main.go:7:2: unreachable code\n", 1}}}
    ]

    outcome = StaticChecks.fix_and_check(ctx.workspace, groups, command_runner: runner(answers))
    by_name = Map.new(outcome.results, &{&1.name, &1})

    assert %{status: :findings, findings: ["line 6" | _rest] = fallback} = by_name["mix format"]
    assert length(fallback) == 30
    assert by_name["credo"].findings == ["lib/app.ex:3: Modules should have a @moduledoc tag."]
    assert by_name["swiftlint"].findings == ["macos/Sources/Core/Shift.swift:3: Line Length Violation: too long (line_length)", "/elsewhere/Other.swift:1: gone"]
    assert by_name["go vet"].findings == ["tools/cmd/main.go:7: unreachable code"]
    assert by_name["mix compile"].status == :ok

    assert outcome.formatted == []
    assert StaticChecks.findings_count(outcome) == 34
    assert StaticChecks.report(outcome) =~ "credo (.): failed\n  lib/app.ex:3: Modules should have a @moduledoc tag.\n"
    assert StaticChecks.report(outcome) =~ "\n34 findings.\n"
  end

  test "a tool the host lacks is unavailable; one that times out or cannot start says so", ctx do
    groups = StaticChecks.group_by_project("default", ctx.workspace, ctx.files)

    answers = [
      {"git status", {:ok, {"fatal: not a git repository\n", 128}}},
      {"mix format", {:ok, {"zsh: command not found: mix\n", 127}}},
      {"mix compile", {:ok, {"ERR_PNPM_RECURSIVE_EXEC_FIRST_FAIL Command \"mix\" not found\n", 1}}},
      {"credo", {:timeout, "linting"}},
      {"swiftlint", {:error, :enoent}}
    ]

    outcome = StaticChecks.fix_and_check(ctx.workspace, groups, command_runner: runner(answers), timeout_ms: 5_000)
    by_name = Map.new(outcome.results, &{&1.name, &1})

    assert %{status: :unavailable, findings: []} = by_name["mix format"]
    assert %{status: :unavailable, findings: []} = by_name["mix compile"]
    assert %{status: :timeout, findings: ["stopped: no result within 5 s"]} = by_name["credo"]
    assert %{status: :findings, findings: ["could not run: :enoent"]} = by_name["swiftlint"]
    assert StaticChecks.timed_out?(outcome)

    report = StaticChecks.report(outcome)
    assert report =~ "mix format (.): unavailable on this host\n"
    assert report =~ "credo (.): no result\n  stopped: no result within 5 s\n"
    assert report =~ "\n2 findings.\n"
  end

  test "check runs each fixer's check variant, then the checks, and changes nothing", ctx do
    groups = StaticChecks.group_by_project("default", ctx.workspace, ctx.files)

    # `gofmt -l` fails by listing a file, with exit status 0.
    outcome = StaticChecks.check(ctx.workspace, groups, command_runner: runner([{"gofmt", {:ok, {"cmd/main.go\n", 0}}}, {"mix format", {:ok, {"lib/app.ex\n", 1}}}]))

    assert ran() == [
             "mix format --check-formatted",
             "mix compile --warnings-as-errors",
             "mix credo --strict --format oneline lib/app.ex",
             "swiftlint lint --quiet Sources/Core/Shift.swift",
             "gofmt -l cmd/main.go",
             "go vet ./cmd"
           ]

    assert outcome.formatted == []

    assert Enum.map(outcome.results, &{&1.name, &1.status, &1.findings}) == [
             {"mix format", :findings, ["lib/app.ex: not formatted"]},
             {"mix compile", :ok, []},
             {"credo", :ok, []},
             {"swiftlint", :ok, []},
             {"gofmt", :findings, ["tools/cmd/main.go: not formatted"]},
             {"go vet", :ok, []}
           ]

    assert StaticChecks.report(outcome) =~ "\n2 findings.\n"
    one = %{name: "gofmt", project_dir: "tools", status: :findings, findings: ["a.go: not formatted"]}
    assert StaticChecks.report(%{formatted: [], results: [one]}) =~ "\n1 finding.\n"
  end

  test "with no command runner given it runs in the workspace's own shell, and a file that is gone is no formatted file", ctx do
    fixer = %{name: "true", command: ["true"], parse: fn _output -> [] end}
    group = %{adapter: GoModule, project_dir: "tools", files: ["tools/gone.go"], fixers: [fixer], checks: []}

    assert StaticChecks.fix_and_check(ctx.workspace, [group]) == %{formatted: [], results: []}
    assert StaticChecks.check(ctx.workspace, [group]) == %{formatted: [], results: []}
  end
end
