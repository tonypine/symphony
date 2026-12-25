defmodule SymphonyElixir.StaticChecks.OutputAdaptersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.PhaseSteps.StepSentence
  alias SymphonyElixir.StaticChecks
  alias SymphonyElixir.StaticChecks.{BiomeJson, Credo, Dialyzer, EslintJson, MixCompile, MixFormat}
  alias SymphonyElixir.StaticChecks.{OutputAdapter, PlainLines, Prettier, Tsc}

  @biome ~s"""
  The --reporter=json option is unstable.
  {"summary":{"errors":2},"diagnostics":[{"category":"lint/suspicious/noExplicitAny","severity":"error","description":"Unexpected any. Specify a different type.","location":{"path":{"file":"apps/web/a.ts"},"span":[38,41],"sourceCode":"line one\\nline two\\nline three\\nconst x: any = 1;\\n"}},{"category":"format","severity":"error","description":"File content differs from formatting output","location":{"path":"apps/web/b.ts","start":{"line":12,"column":1}}},{"category":"lint/style/useConst","severity":"error","description":"No location here.","location":{"path":{"file":"apps/web/c.ts"}}}],"command":"lint"}
  """

  @eslint ~s"""
  [{"filePath":"/work/apps/web/a.ts","messages":[{"ruleId":"no-unused-vars","severity":2,"message":"'x' is assigned a value but never used.","line":12,"column":7},{"ruleId":null,"severity":2,"message":"Parsing error: Unexpected token","line":30}]},{"filePath":"/work/apps/web/clean.ts","messages":[]}]
  """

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

  @prettier """
  Checking formatting...
  [warn] src/sum.ts
  [warn] README.md
  [error] src/broken.ts: SyntaxError: Unexpected token (3:5)
  [warn] Code style issues found in 2 files. Run Prettier with --write to fix.
  """

  @tsc """
  src/sum.ts(3,5): error TS2322: Type 'string' is not assignable to type 'number'.
  src/App.tsx(10,1): error TS2304: Cannot find name 'x'.
  Found 2 errors.
  """

  test "Biome's JSON report: a diagnostic per finding, its line from the report or counted in the source" do
    assert BiomeJson.name() == "biome"
    assert OutputAdapter.report_arguments(BiomeJson) == ["--reporter=json"]

    assert BiomeJson.read(@biome, 1) == [
             %{file: "apps/web/a.ts", line: 4, message: "lint/suspicious/noExplicitAny: Unexpected any. Specify a different type."},
             %{file: "apps/web/b.ts", line: 12, message: "format: File content differs from formatting output"},
             %{file: "apps/web/c.ts", line: nil, message: "lint/style/useConst: No location here."}
           ]

    assert BiomeJson.read("Error: no configuration\n", 1) == []
    assert BiomeJson.read(~s({"diagnostics": "not a list"}), 1) == []
  end

  test "Biome's report with its notice before and its text and Node's warnings after is the report's diagnostics alone" do
    assert BiomeJson.read(File.read!("test/fixtures/static_checks/biome_format_one_file.txt"), 1) == [
             %{file: "apps/site/src/app/(owner)/entrar/sign-in-page.tsx", line: nil, message: "format: Formatter would have printed the following content:"}
           ]

    # A file it cannot read has two: why, and that it was not formatted for it.
    broken =
      ~s({"diagnostics":[{"category":"parse","message":"expected `,`","location":{"path":"a.ts","start":{"line":3}}},) <>
        ~s({"category":"format","message":"Code formatting aborted due to parsing errors.","location":{"path":"a.ts","start":{"line":0}}}]})

    findings = [%{file: "a.ts", line: 3, message: "parse: expected `,`", unreadable: true}, %{file: "a.ts", line: nil, message: "format: Code formatting aborted due to parsing errors."}]
    assert BiomeJson.read(broken, 1) == findings
    assert StepSentence.checks([%{box: :format, findings: findings, unrun: []}]) == "The formatter could not read a.ts:3: parse: expected `,`"
  end

  test "Biome's report of 23 files counts 23, also when Biome printed 20 of them and only counted the rest" do
    report = File.read!("test/fixtures/static_checks/biome_format_23_files.json")
    sentence = fn output -> StepSentence.checks([%{box: :format, findings: BiomeJson.read(output, 1), unrun: []}]) end
    all = BiomeJson.read(report, 1)
    assert length(all) == 23
    assert sentence.(report) == "23 files not formatted: src/f10.ts, src/f11.ts, src/f12.ts and 20 more"

    # The same report as a Biome that stops printing at 20 gives it.
    {:ok, document} = OutputAdapter.json(report)
    cut = document |> Map.update!("diagnostics", &Enum.take(&1, 20)) |> put_in(["summary", "diagnosticsNotPrinted"], 3) |> Jason.encode!()
    read = BiomeJson.read(cut, 1)
    assert List.last(read) == %{file: nil, line: nil, message: "Biome counted 3 more and did not print them", not_printed: 3}
    assert StaticChecks.count(read) == 23
    assert sentence.(cut) == sentence.(report)
  end

  test "ESLint's JSON report: each message of each file, named by its rule" do
    assert EslintJson.name() == "eslint"
    assert OutputAdapter.report_arguments(EslintJson) == ["-f", "json"]

    assert EslintJson.read(@eslint, 1) == [
             %{file: "/work/apps/web/a.ts", line: 12, message: "no-unused-vars: 'x' is assigned a value but never used."},
             %{file: "/work/apps/web/a.ts", line: 30, message: "Parsing error: Unexpected token"}
           ]

    assert EslintJson.read("Oops! Something went wrong!\n", 2) == []
  end

  test "plain lines: path:line: message, with or without a column, from any tool" do
    assert PlainLines.name() == "other"
    assert OutputAdapter.report_arguments(PlainLines) == []

    output = """
    ./cmd/main.go:12:3: undefined: x
    Sources/Core/Shift.swift:7:1: warning: Trailing whitespace (trailing_whitespace)
    lib/app.ex:3 missing @spec for App.a/1
    ** (Mix) specs.check failed
    Finished in 0.5 seconds
    """

    assert PlainLines.read(output, 1) == [
             %{file: "cmd/main.go", line: 12, message: "undefined: x"},
             %{file: "Sources/Core/Shift.swift", line: 7, message: "warning: Trailing whitespace (trailing_whitespace)"},
             %{file: "lib/app.ex", line: 3, message: "missing @spec for App.a/1"}
           ]
  end

  test "the Elixir tools: mix format's files, the compiler's diagnostics, credo's one-line issues" do
    assert {MixFormat.name(), MixCompile.name(), Credo.name()} == {"mix-format", "mix-compile", "credo"}
    assert OutputAdapter.report_arguments(Credo) == ["--format", "oneline"]
    assert OutputAdapter.report_arguments(MixFormat) == []

    assert MixFormat.read(@not_formatted, 1) == [%{file: "lib/app.ex", line: nil, message: "not formatted"}, %{file: "test/app_test.exs", line: nil, message: "not formatted"}]

    assert MixCompile.read(@compiler_output, 1) == [
             %{file: "lib/app.ex", line: 3, message: ~s(variable "x" is unused (if the variable is not meant to be used, prefix it with an underscore\))},
             %{file: "lib/app.ex", line: 7, message: ~s(undefined variable "y")}
           ]

    # A compiler whose output is not UTF-8 writes the location's box characters as escapes.
    escaped = "      error: undefined function on_record/2\n      \\x{2502}\n      \\x{2514}\\x{2500} lib/app.ex:1218:81: App.tracked/2\n"
    assert MixCompile.read(escaped, 1) == [%{file: "lib/app.ex", line: 1218, message: "undefined function on_record/2"}]

    # Nothing located: the lines that say what failed, without the build's progress lines.
    assert MixCompile.read("==> deps\nCompiling 3 files (.ex)\nGenerated app app\n** (CompileError) boom\n", 1) == [
             %{file: nil, line: nil, message: "ended with status 1, and Symphony could not read a finding in what it printed:\n    ** (CompileError) boom", unread: 1}
           ]

    assert MixCompile.read("Compiling 3 files (.ex)\n", 1) == []

    assert Credo.read("[R] ↗ lib/app.ex:12:201 Line is too long (max is 200, was 234).\n[F] → test/app_test.exs:4 Nested too deep.\nChecking 2 source files ...\n", 2) == [
             %{file: "lib/app.ex", line: 12, message: "Line is too long (max is 200, was 234)."},
             %{file: "test/app_test.exs", line: 4, message: "Nested too deep."}
           ]
  end

  test "the TypeScript tools: Prettier's files and errors, tsc's errors" do
    assert {Prettier.name(), Tsc.name()} == {"prettier", "tsc"}
    assert OutputAdapter.report_arguments(Tsc) == ["--pretty", "false"]

    assert Prettier.read(@prettier, 1) == [
             %{file: "src/sum.ts", line: nil, message: "not formatted"},
             %{file: "README.md", line: nil, message: "not formatted"},
             %{file: "src/broken.ts", line: 3, message: "SyntaxError: Unexpected token", unreadable: true}
           ]

    assert Tsc.read(@tsc, 2) == [
             %{file: "src/sum.ts", line: 3, message: "TS2322: Type 'string' is not assignable to type 'number'."},
             %{file: "src/App.tsx", line: 10, message: "TS2304: Cannot find name 'x'."}
           ]
  end

  test "Dialyzer's short lines are the findings, not what Erlang prints while the types of its own applications are built" do
    building = "Creating PLT\nxmerl_ucs.erl:58: Warning: missing specification for function is_iso10646/1\n"

    short = """
    Total errors: 2, Skipped: 0, Unnecessary Skips: 0
    lib/app.ex:12:7:no_return Function run/1 has no local return.
    lib/app/store.ex:40:unmatched_return The expression produces multiple types, but none are matched.
    done (warnings were emitted)
    """

    assert StaticChecks.adapter("dialyzer") == Dialyzer
    assert OutputAdapter.report_arguments(Dialyzer) == []

    assert Dialyzer.read(building <> short, 2) == [
             %{file: "lib/app.ex", line: 12, message: "no_return Function run/1 has no local return."},
             %{file: "lib/app/store.ex", line: 40, message: "unmatched_return The expression produces multiple types, but none are matched."}
           ]

    assert Dialyzer.read(building, 1) == []
  end

  test "the JSON a tool printed is the first that decodes from a line that opens one" do
    assert OutputAdapter.json("progress\n{not json\n[1, 2]\n") == {:ok, [1, 2]}
    assert OutputAdapter.json("{broken\n") == :none
  end

  test "the manifest's tool picks the adapter by its name; any other tool reads plain lines" do
    assert StaticChecks.adapter("biome") == BiomeJson
    assert StaticChecks.adapter("eslint") == EslintJson
    assert StaticChecks.adapter("swiftlint") == PlainLines
    assert StaticChecks.adapter(nil) == PlainLines
  end
end
