defmodule SymphonyElixir.ChangedCoverageTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{ChangedCoverage, CoverageReport}
  alias SymphonyElixir.TestRunner.ExUnit, as: ExUnitResults

  @tests %{
    "test/symphony_elixir/foo_test.exs" => "defmodule FooTest do\nend\n",
    "test/symphony_elixir/bar_test.exs" => "alias SymphonyElixir.Bar\n",
    "test/symphony_elixir/other_test.exs" => "alias SymphonyElixir.Other\n"
  }

  defp deps(overrides \\ %{}) do
    test_pid = self()

    %{
      git: fn
        ["merge-base", "HEAD", "origin/main"] -> {:ok, "abc123\n"}
        ["diff", "--name-only", "--diff-filter=ACMR", "abc123"] -> {:ok, "lib/symphony_elixir/foo.ex\nlib/symphony_elixir/bar.ex\nREADME.md\n"}
        ["diff", "--name-only", "--diff-filter=D", "abc123"] -> {:ok, "lib/symphony_elixir/gone.ex\n"}
        ["ls-files", "--others", "--exclude-standard"] -> {:ok, ""}
      end,
      modules: fn ->
        [
          {SymphonyElixir.Foo, Path.expand("lib/symphony_elixir/foo.ex")},
          {SymphonyElixir.Foo.Helper, Path.expand("lib/symphony_elixir/foo.ex")},
          {SymphonyElixir.Bar, Path.expand("lib/symphony_elixir/bar.ex")},
          {SymphonyElixir.Other, Path.expand("lib/symphony_elixir/other.ex")}
        ]
      end,
      test_files: fn -> Map.keys(@tests) end,
      read_file: &Map.fetch!(@tests, &1),
      weights: fn -> %{} end,
      failed_tests: fn -> [] end,
      save_failed: &send(test_pid, {:save_failed, &1}),
      run_parts: fn parts, modules ->
        send(test_pid, {:run_parts, parts, modules})
        Enum.map(parts, fn {name, _tests} -> %{name: name, status: 0, output: "Running ExUnit\n...\nFinished in 0.1 seconds\n3 tests, 0 failures\n"} end)
      end,
      coverage: fn modules, exports ->
        send(test_pid, {:coverage, modules, exports})
        Map.new(modules, &{&1, {:ok, [{{&1, 0}, {0, 1}}, {{&1, 3}, {1, 0}}]}})
      end,
      info: &send(test_pid, {:info, &1})
    }
    |> Map.merge(overrides)
  end

  # `mix test` output with one numbered failure for each of `specs` (`test/file_test.exs:line`).
  defp failed_output(specs, last_line \\ "") do
    numbered =
      specs
      |> Enum.with_index(1)
      |> Enum.map_join("\n", fn {spec, number} -> "  #{number}) test fails (SymphonyElixir.FooTest)\n     #{spec}\n     Assertion with == failed\n" end)

    "Running ExUnit\n..\n\n" <> numbered <> "\n.*.\nFinished in 0.1 seconds\n5 tests, #{length(specs)} failures\n" <> last_line
  end

  # A `run_parts` whose runs answer by name: `outputs` maps a name to `{status, output}`.
  defp run_parts(outputs) do
    test_pid = self()

    fn parts, modules ->
      send(test_pid, {:run_parts, parts, modules})

      Enum.map(parts, fn {name, _tests} ->
        {status, output} = Map.get(outputs, name, {0, "2 tests, 0 failures\n"})
        %{name: name, status: status, output: output}
      end)
    end
  end

  defp infos do
    receive do
      {:info, line} -> [line | infos()]
    after
      0 -> []
    end
  end

  test "runs the tests for the changed modules and passes when each is fully covered" do
    assert :ok = ChangedCoverage.run([], deps())

    modules = [SymphonyElixir.Bar, SymphonyElixir.Foo, SymphonyElixir.Foo.Helper]
    assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/bar_test.exs", "test/symphony_elixir/foo_test.exs"]}], ^modules}
    assert_received {:coverage, ^modules, ["part-1"]}
    refute_received {:run_parts, _parts, _modules}
    refute_received {:save_failed, _specs}

    assert [running | rest] = infos()
    assert running == "running 2 test file(s) in 1 part(s), coverage of 3 module(s):\n  test/symphony_elixir/bar_test.exs\n  test/symphony_elixir/foo_test.exs"

    assert rest == [
             "3 tests passed in 1 part(s)\n3 tests, 0 failures",
             "SymphonyElixir.Bar 100.00% (lib/symphony_elixir/bar.ex)",
             "SymphonyElixir.Foo 100.00% (lib/symphony_elixir/foo.ex)",
             "SymphonyElixir.Foo.Helper 100.00% (lib/symphony_elixir/foo.ex)",
             "every changed module is at 100.00%"
           ]
  end

  test "fails naming the uncovered lines of a module below 100%" do
    coverage = fn modules, _exports ->
      Map.new(modules, fn
        SymphonyElixir.Foo = module ->
          {module, {:ok, [{{module, 3}, {1, 0}}, {{module, 7}, {0, 1}}, {{module, 7}, {0, 1}}, {{module, 9}, {0, 1}}]}}

        SymphonyElixir.Foo.Helper = module ->
          {module, {:error, {:not_cover_compiled, module}}}

        module ->
          {module, {:ok, []}}
      end)
    end

    assert {:error, message} = ChangedCoverage.run([], deps(%{coverage: coverage}))
    assert message =~ "2 changed module(s) below 100% coverage: SymphonyElixir.Foo, SymphonyElixir.Foo.Helper."
    # SY-60: the lever a coding run holds is the lasting map in mix.exs, not a command-line argument.
    assert message =~ "mix.exs `cover_changed` `covering_tests`"

    lines = infos()
    assert "SymphonyElixir.Bar 100.00% (lib/symphony_elixir/bar.ex)" in lines
    assert "SymphonyElixir.Foo 33.33%, uncovered: lib/symphony_elixir/foo.ex:7, lib/symphony_elixir/foo.ex:9" in lines

    assert "SymphonyElixir.Foo.Helper (lib/symphony_elixir/foo.ex): no coverage data, {:not_cover_compiled, SymphonyElixir.Foo.Helper}" in lines
  end

  test "reports a module the coverage data misses" do
    assert {:error, message} = ChangedCoverage.run([], deps(%{coverage: fn _modules, _exports -> %{} end}))
    assert message =~ "3 changed module(s) below 100% coverage"
    assert "SymphonyElixir.Bar (lib/symphony_elixir/bar.ex): no coverage data, :no_coverage_data" in infos()
  end

  test "skips ignored modules, adds extra and changed test files, and uses the given base" do
    git = fn
      ["merge-base", "HEAD", "origin/dev"] -> {:ok, "def456\n"}
      ["diff", "--name-only", "--diff-filter=ACMR", "def456"] -> {:ok, "lib/symphony_elixir/foo.ex\nlib/symphony_elixir/bar.ex\n"}
      ["diff", "--name-only", "--diff-filter=D", "def456"] -> {:ok, ""}
      ["ls-files", "--others", "--exclude-standard"] -> {:ok, "test/symphony_elixir/other_test.exs\nlib/symphony_elixir/foo.ex\n"}
    end

    opts = [base: "origin/dev", ignore_modules: [SymphonyElixir.Bar, ~r/Helper$/], extra_tests: ["test/extra_test.exs"]]
    assert :ok = ChangedCoverage.run(opts, deps(%{git: git}))

    # `bar.ex` changed too: its test runs, as a plain `mix test` of the change would run it.
    tests = ["test/extra_test.exs", "test/symphony_elixir/bar_test.exs", "test/symphony_elixir/foo_test.exs", "test/symphony_elixir/other_test.exs"]
    assert_received {:run_parts, [{"part-1", ^tests}], [SymphonyElixir.Foo, SymphonyElixir.Other]}
    assert_received {:coverage, [SymphonyElixir.Foo, SymphonyElixir.Other], ["part-1"]}

    assert [
             "checking SymphonyElixir.Other: named by edited test/symphony_elixir/other_test.exs",
             "skipped SymphonyElixir.Bar: in mix.exs test_coverage ignore_modules",
             "skipped SymphonyElixir.Foo.Helper: in mix.exs test_coverage ignore_modules" | _rest
           ] = infos()
  end

  test "checks the files it is given in place of the changed ones" do
    assert :ok = ChangedCoverage.run([files: ["lib/symphony_elixir/other.ex", "lib/symphony_elixir/other.ex"]], deps())

    assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/other_test.exs"]}], [SymphonyElixir.Other]}
    assert_received {:coverage, [SymphonyElixir.Other], ["part-1"]}
  end

  test "runs the covering tests of a changed file, and not those of an unchanged one" do
    covering = %{
      "lib/symphony_elixir/foo.ex" => ["test/symphony_elixir/foo_reach_test.exs"],
      "lib/symphony_elixir/other.ex" => ["test/symphony_elixir/other_reach_test.exs"]
    }

    assert :ok = ChangedCoverage.run([covering_tests: covering], deps())

    assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/bar_test.exs", "test/symphony_elixir/foo_reach_test.exs", "test/symphony_elixir/foo_test.exs"]}], _modules}
  end

  test "runs the covering tests of an unchanged file whose module an edited test names" do
    source = fn
      "test/symphony_elixir/foo_test.exs" -> "SymphonyElixir.Other.run()"
      _other_file -> ""
    end

    covering = %{"lib/symphony_elixir/other.ex" => ["test/symphony_elixir/other_reach_test.exs"]}

    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff", "--name-only", "--diff-filter=ACMR", "abc123"] -> {:ok, "test/symphony_elixir/foo_test.exs\n"}
      ["diff", "--name-only", "--diff-filter=D", "abc123"] -> {:ok, ""}
      ["ls-files" | _] -> {:ok, ""}
    end

    assert :ok = ChangedCoverage.run([covering_tests: covering], deps(%{git: git, read_file: source}))

    assert_received {:run_parts, [{"part-1", files}], [SymphonyElixir.Other]}
    assert "test/symphony_elixir/other_reach_test.exs" in files
  end

  test "checks the unchanged modules a deleted test named, with the tests left that name them" do
    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff", "--name-only", "--diff-filter=ACMR", "abc123"] -> {:ok, "test/symphony_elixir/foo_test.exs\n"}
      ["diff", "--name-only", "--diff-filter=D", "abc123"] -> {:ok, "test/symphony_elixir/gone_test.exs\ntest/support/gone.ex\n"}
      ["show", "abc123:test/symphony_elixir/gone_test.exs"] -> {:ok, "alias SymphonyElixir.{Bar, Other}\nSymphonyElixir.Foo.Helper.run()\n"}
      ["ls-files" | _] -> {:ok, ""}
    end

    coverage = fn modules, _exports ->
      Map.new(modules, fn
        SymphonyElixir.Other = module -> {module, {:ok, [{{module, 3}, {1, 0}}, {{module, 552}, {0, 1}}]}}
        module -> {module, {:ok, []}}
      end)
    end

    assert {:error, message} = ChangedCoverage.run([ignore_modules: [SymphonyElixir.Bar]], deps(%{git: git, coverage: coverage}))
    assert message =~ "1 changed module(s) below 100% coverage: SymphonyElixir.Other."

    assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/foo_test.exs", "test/symphony_elixir/other_test.exs"]}], [SymphonyElixir.Foo.Helper, SymphonyElixir.Other]}
    lines = infos()
    assert "SymphonyElixir.Foo.Helper 100.00% (lib/symphony_elixir/foo.ex)" in lines
    assert "checking SymphonyElixir.Foo.Helper: named by deleted test/symphony_elixir/gone_test.exs" in lines
    assert "checking SymphonyElixir.Other: named by deleted test/symphony_elixir/gone_test.exs" in lines
    assert "skipped SymphonyElixir.Bar: in mix.exs test_coverage ignore_modules" in lines
    assert "SymphonyElixir.Other 50.00%, uncovered: lib/symphony_elixir/other.ex:552" in lines
  end

  test "checks the unchanged modules an edited test names, the ones CI's report blames on the change, with --all too" do
    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff", "--name-only", "--diff-filter=ACMR", "abc123"] -> {:ok, "test/symphony_elixir/other_test.exs\n"}
      ["diff", "--name-only", "--diff-filter=D", "abc123"] -> {:ok, ""}
      ["ls-files" | _] -> {:ok, ""}
    end

    lines = fn module -> [{{module, 3}, {1, 0}}, {{module, 158}, {0, 1}}] end
    fakes = deps(%{git: git, coverage: fn modules, _exports -> Map.new(modules, &{&1, {:ok, lines.(&1)}}) end})

    for opts <- [[], [all: true]] do
      assert {:error, message} = ChangedCoverage.run(opts, fakes)
      assert message =~ "1 changed module(s) below 100% coverage: SymphonyElixir.Other."
      assert_received {:run_parts, _parts, [SymphonyElixir.Other]}
      assert "checking SymphonyElixir.Other: named by edited test/symphony_elixir/other_test.exs" in infos()
    end

    # CI's report, of the whole app's coverage, fails the same module and no other.
    report = %{
      git: git,
      modules: fakes.modules,
      coverage: fn -> Map.new(fakes.modules.(), fn {module, _source} -> {module, lines.(module)} end) end,
      read_file: fn
        "baseline" -> {:ok, Jason.encode!(%{modules: Map.new(fakes.modules.(), fn {module, _source} -> {inspect(module), %{uncovered: []}} end)})}
        file -> {:ok, Map.fetch!(@tests, file)}
      end,
      write_file: fn _path, _text -> :ok end,
      info: fn _line -> :ok end,
      print: fn _line -> :ok end
    }

    assert {:error, "1 module(s) below 100% coverage, their uncovered lines above: SymphonyElixir.Other"} = CoverageReport.run([base: "origin/main", baseline: "baseline"], report)
  end

  test "fails naming a deleted test git could not read" do
    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff", "--name-only", "--diff-filter=ACMR", _base] -> {:ok, ""}
      ["diff", "--name-only", "--diff-filter=D", _base] -> {:ok, "test/a_test.exs\ntest/b_test.exs\n"}
      ["show", "abc123:test/a_test.exs"] -> {:ok, ""}
      ["show", "abc123:test/b_test.exs"] -> {:error, "fatal: bad object"}
      ["ls-files" | _] -> {:ok, ""}
    end

    assert {:error, "git could not read deleted test/b_test.exs (git show abc123:test/b_test.exs): fatal: bad object"} =
             ChangedCoverage.run([], deps(%{git: git}))
  end

  test "a run that passes ends with one summary of its parts, after the tests they skipped or excluded" do
    part = fn [{"part-1", _tests}], _modules ->
      [
        %{name: "part-1", status: 0, output: "5 tests, 0 failures, 1 skipped (2 excluded)\n", not_run: ["not run: test/a_test.exs:3: adds"]},
        %{name: "part-2", status: 0, output: "3 tests, 0 failures (1 excluded)\n", not_run: []}
      ]
    end

    assert :ok = ChangedCoverage.run([], deps(%{run_parts: part}))
    assert "8 tests passed in 2 part(s)\nnot run: test/a_test.exs:3: adds\n8 tests, 0 failures, 1 skipped (3 excluded)" in infos()
  end

  test "passes without running tests when no lib/ module changed" do
    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff" | _] -> {:ok, "README.md\nlib/symphony_elixir/notes.txt\n"}
      ["ls-files" | _] -> {:ok, ""}
    end

    assert :ok = ChangedCoverage.run([], deps(%{git: git}))
    refute_received {:run_parts, _parts, _modules}
    assert infos() == ["no changed lib/ module to check\n0 tests, 0 failures"]
  end

  test "with nothing to run, says so in ExUnit's summary, which reads as zero tests run" do
    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff" | _] -> {:ok, "macos/Sources/App.swift\n"}
      ["ls-files" | _] -> {:ok, ""}
    end

    assert :ok = ChangedCoverage.run([], deps(%{git: git}))
    output = Enum.map_join(infos(), "\n", &("cover.changed: " <> &1))

    read = ExUnitResults.read_results(%{output: output, exit_status: 0})
    assert {:ok, {%{passed: 0, failed: 0}, [], _duration}} = read
  end

  test "with no module to check, runs the changed tests and the tests of the changed lib/ files without coverage" do
    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff", "--name-only", "--diff-filter=ACMR", _base] -> {:ok, "lib/symphony_elixir/bar.ex\ntest/symphony_elixir/other_test.exs\n"}
      ["diff" | _] -> {:ok, ""}
      ["ls-files" | _] -> {:ok, ""}
    end

    # Read for the modules it names, and no other test to find the tests that name a module.
    read_file = fn "test/symphony_elixir/other_test.exs" -> "alias SymphonyElixir.Other\n" end

    assert :ok = ChangedCoverage.run([ignore_modules: [SymphonyElixir.Bar, SymphonyElixir.Other]], deps(%{git: git, read_file: read_file}))

    assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/bar_test.exs", "test/symphony_elixir/other_test.exs"]}], []}
    refute_received {:coverage, _modules, _exports}

    assert infos() == [
             "skipped SymphonyElixir.Bar: in mix.exs test_coverage ignore_modules",
             "skipped SymphonyElixir.Other: in mix.exs test_coverage ignore_modules",
             "running 2 test file(s) in 1 part(s), no coverage:\n  test/symphony_elixir/bar_test.exs\n  test/symphony_elixir/other_test.exs",
             "3 tests passed in 1 part(s)\n3 tests, 0 failures",
             "no changed lib/ module to check"
           ]
  end

  test "fails when a changed test fails, with no module to check" do
    git = fn
      ["merge-base" | _] -> {:ok, "abc123\n"}
      ["diff", "--name-only", "--diff-filter=ACMR", _base] -> {:ok, "test/symphony_elixir/other_test.exs\n"}
      ["diff" | _] -> {:ok, ""}
      ["ls-files" | _] -> {:ok, ""}
    end

    spec = "test/symphony_elixir/other_test.exs:4"
    outputs = %{"part-1" => {2, failed_output([spec])}, "retry" => {2, failed_output([spec])}}

    assert {:error, "1 test(s) fail: " <> _rest} = ChangedCoverage.run([ignore_modules: [SymphonyElixir.Other]], deps(%{git: git, run_parts: run_parts(outputs)}))
    assert_received {:run_parts, [{"retry", [^spec]}], []}
    refute "no changed lib/ module to check" in infos()
  end

  test "fails when no test file covers the changed modules" do
    assert {:error, message} = ChangedCoverage.run([], deps(%{test_files: fn -> [] end}))
    assert message =~ "no test file found for SymphonyElixir.Bar, SymphonyElixir.Foo, SymphonyElixir.Foo.Helper."
    assert message =~ "mix.exs `cover_changed` `covering_tests`"
    refute_received {:run_parts, _parts, _modules}
  end

  describe "the parts" do
    test "run at once, by the weights, and the report reads every part's coverage" do
      weights = fn -> %{"test/symphony_elixir/bar_test.exs" => 12.0, "test/symphony_elixir/foo_test.exs" => 9.5} end

      assert :ok = ChangedCoverage.run([], deps(%{weights: weights}))

      assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/bar_test.exs"]}, {"part-2", ["test/symphony_elixir/foo_test.exs"]}], _modules}
      assert_received {:coverage, _modules, ["part-1", "part-2"]}
      assert "6 tests passed in 2 part(s)\n6 tests, 0 failures" in infos()
    end

    test "are as many as asked for" do
      assert :ok = ChangedCoverage.run([parts: 2], deps())
      assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/bar_test.exs"]}, {"part-2", ["test/symphony_elixir/foo_test.exs"]}], _modules}

      weights = fn -> %{"test/symphony_elixir/bar_test.exs" => 12.0, "test/symphony_elixir/foo_test.exs" => 9.5} end
      assert :ok = ChangedCoverage.run([max_parts: 1], deps(%{weights: weights}))
      assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/bar_test.exs", "test/symphony_elixir/foo_test.exs"]}], _modules}
    end
  end

  describe "with :all" do
    test "runs every test file of the suite in one pass, in the ceiling of parts, and checks the changed modules" do
      assert :ok = ChangedCoverage.run([all: true, max_parts: 2, extra_tests: ["test/symphony_elixir/foo_test.exs"]], deps())

      modules = [SymphonyElixir.Bar, SymphonyElixir.Foo, SymphonyElixir.Foo.Helper]
      # other_test.exs names no changed module: only :all runs it.
      assert_received {:run_parts, [{"part-1", ["test/symphony_elixir/bar_test.exs", "test/symphony_elixir/other_test.exs"]}, {"part-2", ["test/symphony_elixir/foo_test.exs"]}], ^modules}
      assert_received {:coverage, ^modules, ["part-1", "part-2"]}
      refute_received {:run_parts, _parts, _modules}

      assert ["running every test file (3) in 2 part(s), coverage of 3 module(s)", "6 tests passed in 2 part(s)\n6 tests, 0 failures" | coverage] = infos()
      assert List.last(coverage) == "every changed module is at 100.00%"
    end

    test "runs them in as many parts as asked for, 8 at most by default" do
      many = for number <- 10..29, do: "test/symphony_elixir/t#{number}_test.exs"

      assert :ok = ChangedCoverage.run([all: true], deps(%{test_files: fn -> many end}))
      assert_received {:run_parts, parts, _modules}
      assert length(parts) == 8
      assert parts |> Enum.flat_map(&elem(&1, 1)) |> Enum.sort() == many

      assert :ok = ChangedCoverage.run([all: true, parts: 3, max_parts: 2], deps(%{test_files: fn -> many end}))
      assert_received {:run_parts, [_one, _two, _three], _modules}
    end

    test "runs every test without coverage when no module is to check" do
      git = fn
        ["merge-base" | _] -> {:ok, "abc123\n"}
        ["diff" | _] -> {:ok, "README.md\n"}
        ["ls-files" | _] -> {:ok, ""}
      end

      assert :ok = ChangedCoverage.run([all: true], deps(%{git: git}))

      assert_received {:run_parts, [{"part-1", [_bar]}, {"part-2", [_foo]}, {"part-3", [_other]}], []}
      refute_received {:coverage, _modules, _exports}
      assert infos() == ["running every test file (3) in 3 part(s), no coverage", "9 tests passed in 3 part(s)\n9 tests, 0 failures", "no changed lib/ module to check"]
    end

    test "fails naming the uncovered lines when every test leaves a changed module below 100%" do
      coverage = fn modules, _exports -> Map.new(modules, &{&1, {:ok, [{{&1, 3}, {1, 0}}, {{&1, 8}, {0, 1}}]}}) end

      assert {:error, "3 changed module(s) below 100% coverage: " <> _rest} = ChangedCoverage.run([all: true], deps(%{coverage: coverage}))
      assert "SymphonyElixir.Bar 50.00%, uncovered: lib/symphony_elixir/bar.ex:8" in infos()
    end

    test "runs the tests that failed last time first, whatever their file, and a test that fails beside the others alone" do
      other_3 = "test/symphony_elixir/other_test.exs:3"
      outputs = %{"part-3" => {2, failed_output([other_3])}}

      assert :ok = ChangedCoverage.run([all: true], deps(%{failed_tests: fn -> [other_3] end, run_parts: run_parts(outputs)}))

      assert_received {:run_parts, [{"failed-first", [^other_3]}], []}
      assert_received {:run_parts, [{"part-1", _bar}, {"part-2", _foo}, {"part-3", ["test/symphony_elixir/other_test.exs"]}], [_ | _]}
      assert_received {:run_parts, [{"retry", [^other_3]}], [_ | _]}
      assert_received {:coverage, _modules, ["part-1", "part-2", "part-3", "retry"]}
    end

    test "fails naming the part that stopped at --max-failures, though the other parts passed" do
      other_3 = "test/symphony_elixir/other_test.exs:3"
      outputs = %{"part-3" => {2, failed_output([other_3], "--max-failures reached, aborting test suite\n")}}

      assert {:error, message} = ChangedCoverage.run([all: true], deps(%{run_parts: run_parts(outputs)}))

      assert message ==
               "1 test(s) fail: #{other_3}. Fix the failing tests first; they run first next time. " <>
                 "Tests did not run: part-3 stopped at --max-failures after 5 tests, the rest of its tests did not run"

      refute_received {:run_parts, [{"retry", _specs}], _modules}
      refute_received {:coverage, _modules, _exports}
    end
  end

  describe "a failing test" do
    @foo_12 "test/symphony_elixir/foo_test.exs:12"
    @bar_7 "test/symphony_elixir/bar_test.exs:7"

    test "SY-108: is printed when its output is not valid UTF-8, each stray byte as its Latin-1 character" do
      # What `mix test` writes under the C locale: `é` as the byte 0xE9, here also cut at the output's end.
      output = String.replace(failed_output([@foo_12]), "test fails", "test caf\xE9 fails") <> "\xE9"
      assert {:error, "1 test(s) fail: #{@foo_12}." <> _rest} = ChangedCoverage.run([], deps(%{run_parts: run_parts(%{"part-1" => {2, output}, "retry" => {2, output}})}))

      lines = infos()
      assert Enum.all?(lines, &String.valid?/1)
      assert Enum.any?(lines, &(&1 =~ "test café fails"))
    end

    test "runs once more, alone, and fails the run when it fails again" do
      outputs = %{"part-1" => {2, failed_output([@foo_12, @bar_7])}, "retry" => {2, failed_output([@foo_12])}}

      assert {:error, message} = ChangedCoverage.run([], deps(%{run_parts: run_parts(outputs)}))
      assert message == "1 test(s) fail: #{@foo_12}. Fix the failing tests first; they run first next time"

      assert_received {:run_parts, [{"part-1", _tests}], modules}
      assert_received {:run_parts, [{"retry", [@bar_7, @foo_12]}], ^modules}
      assert_received {:save_failed, [@foo_12]}
      refute_received {:coverage, _modules, _exports}

      assert [_running, failure, result] = infos()
      # `bar_test.exs:7` passed alone: one failure is left, and both files ran whole.
      assert result == "the result\nran: every test file\n5 tests, 1 failure"
      assert failure == "failed again, alone:\n  1) test fails (SymphonyElixir.FooTest)\n     #{@foo_12}\n     Assertion with == failed"
    end

    test "that passes alone is named and does not fail the run, and its coverage counts" do
      outputs = %{"part-1" => {2, failed_output([@foo_12])}}

      assert :ok = ChangedCoverage.run([], deps(%{run_parts: run_parts(outputs)}))

      assert_received {:run_parts, [{"retry", [@foo_12]}], [_ | _]}
      assert_received {:save_failed, []}
      assert_received {:coverage, _modules, ["part-1", "retry"]}

      lines = infos()
      assert "1 test(s) failed beside the others and passed alone:\n  #{@foo_12}" in lines
      assert "5 tests ran in 1 part(s)\n5 tests, 0 failures" in lines
      assert "every changed module is at 100.00%" in lines
    end

    test "fails the run with the tests it named when the run alone names none" do
      outputs = %{"part-1" => {2, failed_output([@foo_12])}, "retry" => {1, "** (CompileError) test/symphony_elixir/foo_test.exs:3\n"}}

      assert {:error, "1 test(s) fail: #{@foo_12}." <> _rest} = ChangedCoverage.run([], deps(%{run_parts: run_parts(outputs)}))
      assert_received {:save_failed, [@foo_12]}
      assert "run again, alone, the 1 failed test(s) did not all end (exit status 1), so each stays failed:\n** (CompileError) test/symphony_elixir/foo_test.exs:3" in infos()
    end

    test "is not run again when its part stopped at --max-failures, which left tests that never ran" do
      outputs = %{"part-1" => {2, failed_output([@foo_12], "--max-failures reached, aborting test suite\n")}}

      assert {:error, "1 test(s) fail: #{@foo_12}." <> rest} = ChangedCoverage.run([], deps(%{run_parts: run_parts(outputs)}))
      assert rest =~ "Tests did not run: part-1 stopped at --max-failures after 5 tests, the rest of its tests did not run"
      assert_received {:run_parts, [{"part-1", _tests}], _modules}
      refute_received {:run_parts, _parts, _modules}
      assert_received {:save_failed, [@foo_12]}
    end

    test "fails naming the part in which a setup_all failed, with and without a failed test beside it" do
      setup_all = "  1) SymphonyElixir.BarTest: failure on setup_all callback, all tests have been invalidated\n     ** (RuntimeError) boom\n\n"
      beside = setup_all <> String.replace(failed_output([@foo_12]), "5 tests, 1 failures\n", "5 tests, 1 failure, 3 invalid\n")

      assert {:error, message} = ChangedCoverage.run([], deps(%{run_parts: run_parts(%{"part-1" => {2, beside}})}))
      assert message =~ "1 test(s) fail: #{@foo_12}."
      assert message =~ "Tests did not run: part-1 did not run 3 tests, a setup_all failed (SymphonyElixir.BarTest)"

      # ExUnit counts the invalid tests as failures and numbers no test.
      alone = setup_all <> "Finished in 0.1 seconds\n4 tests, 4 failures, 4 invalid\n"
      stopped = alone <> "--max-failures reached, aborting test suite\n"
      weights = fn -> %{"test/symphony_elixir/bar_test.exs" => 12.0, "test/symphony_elixir/foo_test.exs" => 9.5} end
      outputs = %{"part-1" => {2, alone}, "part-2" => {2, String.replace(stopped, "BarTest: failure", "FooTest (a note): failure")}}

      assert {:error, message} = ChangedCoverage.run([], deps(%{weights: weights, run_parts: run_parts(outputs)}))

      assert message ==
               "tests did not run: part-1 did not run 4 tests, a setup_all failed (SymphonyElixir.BarTest); " <>
                 "part-2 stopped at --max-failures after 4 tests, the rest of its tests did not run; " <>
                 "part-2 did not run 4 tests, a setup_all failed (SymphonyElixir.FooTest (a note))"

      assert_received {:save_failed, []}
      refute_received {:run_parts, [{"retry", _specs}], _modules}

      # An output that counts invalid tests and prints no setup_all line names no module.
      assert {:error, "tests did not run: part-1 did not run 2 tests, a setup_all failed"} =
               ChangedCoverage.run([], deps(%{run_parts: run_parts(%{"part-1" => {2, "2 tests, 2 failures, 2 invalid\n"}})}))
    end

    test "is not run again when its part counts a failure that names no test, or an invalid test" do
      setup_all = "  1) SymphonyElixir.BarTest: failure on setup_all callback, all tests have been invalidated\n     ** (RuntimeError) boom\n\n"
      invalid = String.replace(failed_output([@foo_12]), "5 tests, 1 failures\n", "5 tests, 1 failure, 3 invalid\n")
      doctest = String.replace(failed_output([@foo_12]), "5 tests, 1 failures\n", "1 doctest, 5 tests, 2 failures\n")

      for output <- [setup_all <> invalid, doctest] do
        assert {:error, "1 test(s) fail: #{@foo_12}." <> _rest} = ChangedCoverage.run([], deps(%{run_parts: run_parts(%{"part-1" => {2, output}})}))
        assert_received {:run_parts, [{"part-1", _tests}], _modules}
        refute_received {:run_parts, _parts, _modules}
      end
    end

    test "is not run again with more failures than load explains" do
      specs = for line <- 10..40, do: "test/symphony_elixir/foo_test.exs:#{line}"
      outputs = %{"part-1" => {2, failed_output(specs)}}

      assert {:error, "31 test(s) fail: " <> _rest} = ChangedCoverage.run([], deps(%{run_parts: run_parts(outputs)}))
      assert_received {:run_parts, [{"part-1", _tests}], _modules}
      refute_received {:run_parts, _parts, _modules}
    end

    test "is not run again beside a part that ended without running its tests" do
      weights = fn -> %{"test/symphony_elixir/bar_test.exs" => 12.0, "test/symphony_elixir/foo_test.exs" => 9.5} end
      outputs = %{"part-1" => {1, "== Compilation error in file test/symphony_elixir/bar_test.exs ==\n"}, "part-2" => {2, failed_output([@foo_12])}}

      assert {:error, message} = ChangedCoverage.run([], deps(%{weights: weights, run_parts: run_parts(outputs)}))
      assert message =~ "1 test(s) fail: #{@foo_12}."
      refute_received {:run_parts, [{"retry", _specs}], _modules}
      assert "part-1:\n== Compilation error in file test/symphony_elixir/bar_test.exs ==" in infos()
    end

    test "fails the run naming the parts when none ran its tests" do
      outputs = %{"part-1" => {1, "** (Mix) Could not compile\n"}}

      assert {:error, "mix test ended without running its tests (part-1); fix what it printed first"} =
               ChangedCoverage.run([], deps(%{run_parts: run_parts(outputs)}))

      assert_received {:save_failed, []}
      assert "part-1:\n** (Mix) Could not compile" in infos()
    end
  end

  describe "the tests that failed last time" do
    @foo_12 "test/symphony_elixir/foo_test.exs:12"
    @foo_30 "test/symphony_elixir/foo_test.exs:30"

    test "run first, alone and without coverage, then every test runs" do
      # A failure of a test file this run does not select is left alone.
      failed_tests = fn -> [@foo_12, "test/symphony_elixir/other_test.exs:3"] end

      assert :ok = ChangedCoverage.run([], deps(%{failed_tests: failed_tests}))

      assert_received {:run_parts, [{"failed-first", [@foo_12]}], []}
      assert_received {:save_failed, []}
      assert_received {:run_parts, [{"part-1", _tests}], [_ | _]}
      assert_received {:coverage, _modules, ["part-1"]}
      assert ["running the 1 test(s) that failed last time first" | _rest] = infos()
    end

    test "stop the run while one still fails" do
      failed_tests = fn -> [@foo_12, @foo_30] end
      outputs = %{"failed-first" => {2, failed_output([@foo_30])}}

      assert {:error, message} = ChangedCoverage.run([], deps(%{failed_tests: failed_tests, run_parts: run_parts(outputs)}))
      assert message == "1 of the 2 test(s) that failed last time still fail: #{@foo_30}. The other tests did not run"

      assert_received {:run_parts, [{"failed-first", [@foo_12, @foo_30]}], []}
      refute_received {:run_parts, _parts, _modules}
      assert_received {:save_failed, [@foo_30]}
      assert [_first, failure, "the result\n5 tests, 1 failure"] = infos()
      assert failure == "failed again:\n  1) test fails (SymphonyElixir.FooTest)\n     #{@foo_30}\n     Assertion with == failed"
    end

    test "stay recorded when their run names no failure" do
      failed_tests = fn -> [@foo_12] end
      outputs = %{"failed-first" => {1, "** (Mix) Could not compile\n"}}

      assert {:error, "1 of the 1 test(s) that failed last time still fail: " <> _rest} =
               ChangedCoverage.run([], deps(%{failed_tests: failed_tests, run_parts: run_parts(outputs)}))

      assert_received {:save_failed, [@foo_12]}
      assert "failed again:\n** (Mix) Could not compile" in infos()
    end
  end

  describe "parts/3" do
    test "puts the heaviest file first onto the lightest part" do
      weights = %{"a" => 10.0, "b" => 6.0, "c" => 5.0, "d" => 4.0, "e" => 1.0}

      assert ChangedCoverage.parts(~w(e d c b a), weights, parts: 2) == [~w(a d), ~w(b c e)]
      assert ChangedCoverage.parts(~w(a b c d e), weights, parts: 1) == [~w(a b c d e)]
      # 29 s of tests, the heaviest file 10 s: parts of about 5 s, half of it.
      more = Map.merge(weights, %{"f" => 1.0, "g" => 1.0, "h" => 1.0})
      assert ChangedCoverage.parts(~w(a b c d e f g h), more) == [~w(a), ~w(b), ~w(c), ~w(d), ~w(e g), ~w(f h)]
      assert ChangedCoverage.parts(~w(a b c d e), weights, max_parts: 2) == [~w(a d), ~w(b c e)]
    end

    test "counts a file the weights don't list as an average one, and as one second without weights" do
      assert ChangedCoverage.parts(~w(new a b), %{"a" => 9.0, "b" => 1.0, "other" => 5.0}, parts: 2) == [~w(a), ~w(new b)]
      assert ChangedCoverage.parts(~w(b a), %{}, parts: 2) == [~w(a), ~w(b)]
    end

    test "never makes more parts than there are files, and at least one" do
      assert ChangedCoverage.parts(~w(a b), %{}, parts: 8) == [~w(a), ~w(b)]
      assert ChangedCoverage.parts(~w(a b), %{}, parts: 0) == [~w(a b)]
      assert ChangedCoverage.parts([], %{}) == []
    end
  end

  test "part_count/2 aims the parts at half the heaviest file, and at 5 s or more, up to the ceiling" do
    assert ChangedCoverage.part_count([], 8) == 1
    # Light files: a `mix test` start is not worth less than 5 s of tests.
    assert ChangedCoverage.part_count([1.0, 1.0, 1.0], 8) == 1
    assert ChangedCoverage.part_count(List.duplicate(1.0, 11), 8) == 3
    assert ChangedCoverage.part_count([8.8, 2.0, 2.0, 1.3], 8) == 3
    # One heavy file: the run ends no sooner than it, so the others go into parts half as long.
    assert ChangedCoverage.part_count([47.4, 20.0, 20.0, 10.0], 8) == 5
    assert ChangedCoverage.part_count(List.duplicate(2.0, 200), 8) == 8
    assert ChangedCoverage.part_count(List.duplicate(2.0, 200), 4) == 4
  end

  test "failures/1 lists each numbered failure once, as file:line" do
    output = failed_output(["test/a_test.exs:3", "test/sub/b_test.exs:40", "test/a_test.exs:3"])

    assert ChangedCoverage.failures(output) == ["test/a_test.exs:3", "test/sub/b_test.exs:40"]
    assert ChangedCoverage.failures("3 tests, 0 failures\n") == []
  end

  describe "a run that fails reads as ExUnit's own text" do
    alias SymphonyElixir.TestRunner.ExUnit, as: Reader

    @bar "test/symphony_elixir/bar_test.exs"
    @foo "test/symphony_elixir/foo_test.exs"

    # The run's output as `run_tests` reads it: each file it reached, and the results.
    defp read(outputs, opts \\ [], overrides \\ %{}) do
      weights = fn -> %{@bar => 12.0, @foo => 9.5} end
      assert {:error, message} = ChangedCoverage.run(opts, deps(Map.merge(%{weights: weights, run_parts: run_parts(outputs)}, overrides)))
      output = Enum.map_join(infos(), &"cover.changed: #{&1}\n") <> "** (Mix) cover.changed: #{message}\n"
      finished = %{output: output, exit_status: 1}
      assert {:ok, {counts, failures, _duration}} = Reader.read_results(finished)
      %{counts: counts, failed: Enum.map(failures, & &1.location), reached: Map.new([@bar, @foo], &{&1, Reader.reached(finished, &1)}), failures: failures}
    end

    test "a test that failed again alone, with the counts and the files of every part, also with :all" do
      outputs = %{"part-2" => {2, failed_output([@foo_12])}, "retry" => {2, failed_output([@foo_12])}}

      assert %{counts: counts, failed: [@foo_12], reached: reached, failures: [failure]} = read(outputs)
      assert %{passed: 6, failed: 1} = counts
      assert reached == %{@bar => :all, @foo => :all}
      assert %{test: "test fails (SymphonyElixir.FooTest)", lines: ["Assertion with == failed"]} = failure
      all = read(%{"part-1" => outputs["part-2"], "retry" => outputs["retry"]}, all: true, parts: 2)
      assert %{counts: %{passed: 6, failed: 1}, failed: [@foo_12]} = all
    end

    test "a part that ended without its tests is one failure at the file that stopped it; another part's files ran" do
      output = """
          warning: unused variable
          └─ #{@foo}:2
          error: undefined function nope/0
          └─ #{@bar}:4:5: BarTest

      == Compilation error in file #{@bar} ==
      ** (CompileError) #{@bar}: cannot compile module BarTest
      """

      none = %{file?: false, tests: []}
      assert %{counts: counts, failed: [place], reached: reached, failures: [failure]} = read(%{"part-1" => {1, output}})
      assert %{passed: 2, failed: 1} = counts
      assert %{@bar => ^none, @foo => %{file?: true}} = reached
      assert place == @bar <> ":4"
      assert failure.test == "part-1 ended with exit status 1 before its tests: none of its 1 test file(s) ran"
      assert ["error: undefined function nope/0", "** (CompileError)" <> _file] = failure.lines

      # One that gives its line, one that gives none, and an end that names no test file.
      assert %{failed: [@bar <> ":3"]} = read(%{"part-1" => {1, "** (SyntaxError) invalid syntax found on #{@bar}:3:1\n"}})
      assert %{failed: [@bar <> ":1"]} = read(%{"part-1" => {1, "** (CompileError) #{@bar}: no\n"}})
      assert %{failed: [nil], failures: [%{lines: ["killed"]}]} = read(%{"part-1" => {137, "killed\n"}})
    end

    test "a retry that ended without its tests keeps what failed beside the others" do
      outputs = %{"part-2" => {2, failed_output([@foo_12])}, "retry" => {1, "** (CompileError) #{@foo}:3\n"}}
      assert %{counts: %{passed: 6, failed: 1}, failed: [@foo_12]} = read(outputs)
    end

    test "a retry that stops at --max-failures, crashes or leaves a test unrun keeps every one of them failed, with its first failure" do
      specs = for line <- 11..14, do: "#{@foo}:#{line}"
      first = {2, String.replace(failed_output(specs), "5 tests", "18 tests")}
      again = specs |> Enum.take(2) |> failed_output() |> String.replace("Assertion with ==", "Second")

      for retry <- [
            {2, again <> "--max-failures reached, aborting test suite\n"},
            {137, again |> String.split("Finished in") |> hd()},
            {2, String.replace(again, "5 tests", "3 tests")}
          ] do
        result = read(%{"part-2" => first, "retry" => retry})
        assert_received {:save_failed, ^specs}
        assert %{counts: %{failed: 4, passed: 16}, failed: ^specs, reached: %{@bar => :all, @foo => :all}} = result
        assert Enum.all?(result.failures, &(&1.lines == ["Assertion with == failed"]))
      end
    end

    test "a first run of last time's failures that stops early forgets none of them" do
      specs = for line <- 11..14, do: "#{@foo}:#{line}"
      [first | _later] = specs
      stopped = failed_output([first], "--max-failures reached, aborting test suite\n")

      assert {:error, message} = ChangedCoverage.run([], deps(%{failed_tests: fn -> specs end, run_parts: run_parts(%{"failed-first" => {2, stopped}})}))
      assert message =~ "1 of the 4 test(s) that failed last time still fail: #{first}. That run stopped before its end, so all 4 run first again."
      assert_received {:save_failed, ^specs}
    end

    test "a part that stopped at --max-failures ran none of its files whole; a setup_all failure has its file" do
      none = %{file?: false, tests: []}
      stopped = {2, failed_output([@foo_12], "--max-failures reached, aborting test suite\n")}
      assert %{failed: [@foo_12], reached: %{@foo => ^none, @bar => %{file?: true}}} = read(%{"part-2" => stopped})

      setup_all = "  1) BarTest: failure on setup_all callback, all tests have been invalidated\n     ** (RuntimeError) boom\n     stacktrace:\n       #{@bar}:5: BarTest.__ex_unit_setup_all/1\n\n"
      assert %{failed: [@bar <> ":5"], reached: %{@foo => :all}} = read(%{"part-1" => {2, setup_all <> "Finished in 0.1 seconds\n3 tests, 0 failures, 3 invalid\n"}})
    end

    test "when a test that failed last time still fails, no file ran whole" do
      none = %{file?: false, tests: []}
      output = String.replace(failed_output([@foo_12]), "1 failures", "1 failure (3 excluded)")
      result = read(%{"failed-first" => {2, output}}, [], %{failed_tests: fn -> [@foo_12] end})
      # The tests this first run leaves out are neither skipped nor excluded.
      assert %{failed: [@foo_12], reached: reached, counts: %{failed: 1, excluded: 0}} = result
      assert reached == %{@bar => none, @foo => none}
    end

    test "a summary of more failures than are printed reaches no file for certain" do
      finished = %{output: "ran: every test file\n" <> String.replace(failed_output([@foo_12]), "1 failures", "2 failures"), exit_status: 1}
      assert Reader.reached(finished, @bar) == %{file?: false, tests: []}
    end
  end

  describe "failure_text/1" do
    test "keeps the numbered failures, without the lines before, the progress dots and the summary" do
      assert ChangedCoverage.failure_text(failed_output(["test/a_test.exs:3"])) == "  1) test fails (SymphonyElixir.FooTest)\n     test/a_test.exs:3\n     Assertion with == failed"
    end

    test "keeps every failure, each at most 40 lines" do
      specs = for line <- 1..150, do: "test/a_test.exs:#{line}"
      long = specs |> failed_output() |> String.replace("     Assertion with == failed\n", Enum.map_join(1..60, &"     line #{&1}\n"))
      text = ChangedCoverage.failure_text(long)

      assert length(String.split(text, "\n")) == 150 * 40
      for spec <- specs, do: assert(text =~ spec <> "\n")
      refute text =~ "line 39"
    end

    test "is the end of an output with no numbered failure" do
      lines = for number <- 1..80, do: "line #{number}"
      text = ChangedCoverage.failure_text(Enum.join(lines, "\n") <> "\n")

      assert String.starts_with?(text, "line 22\n")
      assert String.ends_with?(text, "line 80")
    end
  end

  test "test_count/1 reads the number of tests a run printed" do
    assert ChangedCoverage.test_count("Finished in 0.1 seconds\n12 tests, 0 failures\n") == 12
    assert ChangedCoverage.test_count("3 doctests, 1 test, 1 failure, 2 excluded\n") == 1
    assert ChangedCoverage.test_count("** (Mix) Could not compile\n") == 0
  end

  @tag :tmp_dir
  test "test_weights/1 reads the seconds of each test file, and nothing without the file", %{tmp_dir: tmp_dir} do
    path = Path.join(tmp_dir, "weights.tsv")
    File.write!(path, "test/a_test.exs\t12.5\ntest/b_test.exs\t0.0\nnot a line\ntest/c_test.exs\tslow\n")

    assert ChangedCoverage.test_weights(path) == %{"test/a_test.exs" => 12.5, "test/b_test.exs" => 0.0}
    assert ChangedCoverage.test_weights(Path.join(tmp_dir, "none.tsv")) == %{}
    assert %{"test/symphony_elixir/changed_coverage_test.exs" => _seconds} = ChangedCoverage.test_weights()
  end

  test "fails naming the git step that failed" do
    git = fn
      ["merge-base" | _] -> {:error, "exit status 128"}
    end

    assert {:error, message} = ChangedCoverage.run([], deps(%{git: git}))

    assert message ==
             "git could not find the merge-base with origin/main; fetch it first (git merge-base HEAD origin/main): exit status 128"
  end

  describe "names?/2" do
    test "matches the full module name, not a longer one" do
      assert ChangedCoverage.names?("alias SymphonyElixir.Foo\n", "SymphonyElixir.Foo")
      assert ChangedCoverage.names?("SymphonyElixir.Foo.run()", "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("alias SymphonyElixir.Foo.Helper\n", "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("alias SymphonyElixir.FooBar\n", "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("alias Other.SymphonyElixir.Foo\n", "SymphonyElixir.Foo")
    end

    test "matches a member of a multi-alias" do
      assert ChangedCoverage.names?("alias SymphonyElixir.{Bar, Foo}\n", "SymphonyElixir.Foo")
      assert ChangedCoverage.names?("alias SymphonyElixir.{\n  Foo,\n  Bar\n}\n", "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("alias SymphonyElixir.{Bar, FooBar}\n", "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("alias SymphonyElixir.{Bar, Foo.Helper}\n", "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("alias Other.{Foo}\n", "SymphonyElixir.Foo")
    end

    test "matches a top-level module by its name only" do
      assert ChangedCoverage.names?("Foo.run()", "Foo")
      refute ChangedCoverage.names?("Bar.Foo.run()", "Foo")
    end

    test "does not match the head of a multi-alias, which names its members only" do
      refute ChangedCoverage.names?("alias SymphonyElixir.{Bar, Foo}\n", "SymphonyElixir")
      refute ChangedCoverage.names?("alias SymphonyElixir.Foo.{Helper, Other}\n", "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("alias SymphonyElixir.{\n  Bar,\n  Foo\n}\n", "SymphonyElixir")
      assert ChangedCoverage.names?("alias SymphonyElixir.Foo.{Helper, Other}\n", "SymphonyElixir.Foo.Helper")
      # The module itself among the members of its parent's group still names it.
      assert ChangedCoverage.names?("alias SymphonyElixir.{Foo, Foo.Helper}\n", "SymphonyElixir.Foo")
    end

    test "matches an alias of the module itself, and a mention in a string, an atom or a comment" do
      assert ChangedCoverage.names?("alias SymphonyElixir\n", "SymphonyElixir")
      assert ChangedCoverage.names?("alias SymphonyElixir.Foo, as: F\n", "SymphonyElixir.Foo")
      assert ChangedCoverage.names?("assert SymphonyElixir.start(:normal, []) == :ok\n", "SymphonyElixir")
      assert ChangedCoverage.names?("@moduletag capture_log: SymphonyElixir\n", "SymphonyElixir")
      # The source is read as text: a name in a string or a comment counts, as it always did.
      assert ChangedCoverage.names?(~s(assert message =~ "SymphonyElixir.Foo is down"\n), "SymphonyElixir.Foo")
      assert ChangedCoverage.names?("# covers SymphonyElixir.Foo through the web layer\n", "SymphonyElixir.Foo")
      assert ChangedCoverage.names?("# see SymphonyElixir.\n", "SymphonyElixir")
      refute ChangedCoverage.names?(~s("SymphonyElixir.Foo.Helper is down"), "SymphonyElixir.Foo")
      refute ChangedCoverage.names?("# covers SymphonyElixir.Foo\n", "SymphonyElixir")
    end

    test "selects for the top-level module only the test files that name it" do
      tests = %{
        "test/exact_test.exs" => "assert SymphonyElixir.version() =~ \".\"\n",
        "test/alias_test.exs" => "alias SymphonyElixir\n",
        "test/comment_test.exs" => "# SymphonyElixir starts the app\n",
        "test/longer_test.exs" => "alias SymphonyElixir.Foo\nSymphonyElixirWeb.Endpoint.url()\n",
        "test/group_test.exs" => "alias SymphonyElixir.{Bar, Foo}\n"
      }

      modules = fn -> [{SymphonyElixir, Path.expand("lib/symphony_elixir.ex")}, {SymphonyElixir.Foo, Path.expand("lib/symphony_elixir/foo.ex")}] end
      deps = deps(%{modules: modules, test_files: fn -> Map.keys(tests) end, read_file: &Map.fetch!(tests, &1)})

      assert :ok = ChangedCoverage.run([files: ["lib/symphony_elixir.ex"]], deps)
      assert_received {:run_parts, [{"part-1", ["test/alias_test.exs", "test/comment_test.exs", "test/exact_test.exs"]}], [SymphonyElixir]}

      assert :ok = ChangedCoverage.run([files: ["lib/symphony_elixir/foo.ex"]], deps)
      assert_received {:run_parts, [{"part-1", ["test/group_test.exs", "test/longer_test.exs"]}], [SymphonyElixir.Foo]}
    end
  end

  test "summarize/1 counts each line once and skips line 0" do
    module = SymphonyElixir.Foo

    assert ChangedCoverage.summarize([
             {{module, 0}, {0, 1}},
             {{module, 2}, {0, 1}},
             {{module, 2}, {1, 0}},
             {{module, 5}, {0, 1}}
           ]) == %{covered: 1, lines: 2, uncovered: [5]}

    assert ChangedCoverage.summarize([]) == %{covered: 0, lines: 0, uncovered: []}
  end

  test "app_modules/1 lists the app's modules with their source files" do
    modules = ChangedCoverage.app_modules()

    assert {ChangedCoverage, Path.expand("lib/symphony_elixir/changed_coverage.ex")} in modules
  end

  test "all_test_files/0 lists the repo's test files" do
    assert "test/symphony_elixir/changed_coverage_test.exs" in ChangedCoverage.all_test_files()
  end
end
