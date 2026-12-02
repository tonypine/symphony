defmodule SymphonyElixir.StaticChecks.MixProjectTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.StaticChecks.MixProject

  @not_formatted """
  ** (Mix) mix format failed due to --check-formatted.
  The following files are not formatted:

  lib/app.ex

       |
     1 |-defmodule  App do
     1 |+defmodule App do
       |

  test/app_test.exs
  """

  @compiler_output """
  Compiling 2 files (.ex)
      warning: variable "x" is unused (if the variable is not meant to be used, prefix it with an underscore)
      │
    3 │   def a(x), do: 1
      │         ~
      │
      └─ lib/app.ex:3:9: App.a/1

      error: undefined variable "y"
      │
    7 │   def b, do: y
      │
      └─ lib/app.ex:7: App.b/0

      └─ lib/stray.ex:1
  == Compilation error in file lib/app.ex ==
  """

  setup do
    dir = Path.join(System.tmp_dir!(), "mix-project-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "lib/mix/tasks"))
    File.write!(Path.join(dir, "mix.exs"), "defp deps, do: []")
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir, setup: %{workspace: dir, project_dir: dir}}
  end

  test "an Elixir project formats by its own formatter inputs, when an Elixir file changed", ctx do
    assert MixProject.name() == "Elixir"
    assert MixProject.project?(ctx.dir)
    refute MixProject.project?(Path.join(ctx.dir, "lib"))

    assert [%{name: "mix format", command: command, check: check, parse: parse}] = MixProject.fixers(["lib/app.ex", "test/app_test.exs", "lib/page.html.heex", "README.md"], ctx.setup)
    assert command == ["mix", "format"]
    assert check == ["mix", "format", "--check-formatted"]
    assert [%{command: ["mix", "format"]}] = MixProject.fixers(["lib/page.html.heex"], ctx.setup)

    assert parse.(@not_formatted) == [%{file: "lib/app.ex", line: nil, message: "not formatted"}, %{file: "test/app_test.exs", line: nil, message: "not formatted"}]
    assert MixProject.fixers(["README.md", "mix.lock"], ctx.setup) == []
  end

  test "it compiles, and runs credo and specs.check only when the project has them", ctx do
    assert [%{name: "mix compile", command: ["mix", "compile", "--warnings-as-errors"]}] = MixProject.checks(["lib/app.ex", "test/app_test.exs"], ctx.setup)
    assert [%{name: "mix compile"}] = MixProject.checks(["lib/page.html.heex"], ctx.setup)
    assert MixProject.checks(["README.md"], ctx.setup) == []

    File.write!(Path.join(ctx.dir, "mix.exs"), "{:credo, \"~> 1.7\", only: [:dev, :test]}")
    File.write!(Path.join(ctx.dir, "lib/mix/tasks/specs.check.ex"), "")

    assert [_compile, credo, specs] = MixProject.checks(["lib/app.ex", "test/app_test.exs", "README.md"], ctx.setup)
    assert credo.command == ["mix", "credo", "--strict", "--format", "oneline", "lib/app.ex", "test/app_test.exs"]
    assert specs.command == ["mix", "specs.check"]

    # A test file alone has no public function to give a spec.
    assert [%{name: "mix compile"}, %{name: "credo"}] = MixProject.checks(["test/app_test.exs"], ctx.setup)

    assert credo.parse.("[R] ↗ lib/app.ex:12:201 Line is too long (max is 200, was 234).\n[F] → test/app_test.exs:4 Nested too deep.\nChecking 2 source files ...\n") == [
             %{file: "lib/app.ex", line: 12, message: "Line is too long (max is 200, was 234)."},
             %{file: "test/app_test.exs", line: 4, message: "Nested too deep."}
           ]

    assert specs.parse.("lib/app.ex:3 missing @spec for App.a/1\n** (Mix) specs.check failed with 1 missing @spec declaration(s)\n") ==
             [%{file: "lib/app.ex", line: 3, message: "missing @spec for App.a/1"}]
  end

  test "the compiler's diagnostics are its warning and error lines with the file and line under them" do
    assert MixProject.diagnostics(@compiler_output) == [
             %{file: "lib/app.ex", line: 3, message: ~s(variable "x" is unused (if the variable is not meant to be used, prefix it with an underscore\))},
             %{file: "lib/app.ex", line: 7, message: ~s(undefined variable "y")}
           ]

    assert MixProject.diagnostics("** (CompileError) boom\n") == []

    # A compiler whose output is not UTF-8 writes the location's box characters as escapes.
    escaped = "      error: undefined function on_record/2\n      \\x{2502}\n      \\x{2514}\\x{2500} lib/app.ex:1218:81: App.tracked/2\n"
    assert MixProject.diagnostics(escaped) == [%{file: "lib/app.ex", line: 1218, message: "undefined function on_record/2"}]
  end
end
