defmodule SymphonyElixir.ChangedCoverage.NotRunFormatterTest do
  use ExUnit.Case, async: false

  alias SymphonyElixir.ChangedCoverage.NotRunFormatter
  alias SymphonyElixir.TestRunner.ExUnit, as: ExUnitReader

  setup do
    dir = Path.join(System.tmp_dir!(), "not-run-#{System.unique_integer([:positive])}")
    File.mkdir_p!(dir)
    on_exit(fn -> File.rm_rf(dir) end)
    %{dir: dir}
  end

  test "ExUnit's own run names the tests it skipped or excluded, and the files it ran no test of", %{dir: dir} do
    File.write!(Path.join(dir, "a_test.exs"), ~S"""
    defmodule ATest do
      use ExUnit.Case
      describe "a shift" do
        test "adds", do: :ok
        @tag :skip
        test "needs Redis", do: flunk()
      end
    end
    """)

    File.write!(Path.join(dir, "b_test.exs"), ~S"""
    defmodule BTest do
      use ExUnit.Case
      @moduletag :slow
      test "waits", do: :ok
    end
    """)

    run = """
    ExUnit.start(autorun: false, formatters: [#{inspect(NotRunFormatter)}, ExUnit.CLIFormatter], exclude: [:slow])
    for file <- ["a_test.exs", "b_test.exs"], do: Code.require_file(file)
    ExUnit.run()
    """

    not_run = Path.join(dir, "not-run")
    ebin = Application.app_dir(:symphony_elixir, "ebin")
    {output, 0} = System.cmd("elixir", ["-pa", ebin, "-e", run], cd: dir, env: [{NotRunFormatter.file_env(), not_run}], stderr_to_stdout: true)

    assert ExUnitReader.tests_not_run(File.read!(not_run)) == [
             %{file: "b_test.exs"},
             %{file: "a_test.exs", line: 6, name: "a shift needs Redis"},
             %{file: "b_test.exs", line: 4, name: "waits"}
           ]

    # The summary ExUnit printed, as its reader counts it.
    assert {%{passed: 1, failed: 0, skipped: 1, excluded: 1}, [], _duration} = ExUnitReader.parse(output)
  end

  test "a test that failed ran" do
    test = fn name, state -> %ExUnit.Test{name: name, state: state, tags: %{file: Path.join(File.cwd!(), "test/a_test.exs"), line: 3}} end
    {:ok, tests} = NotRunFormatter.init([])

    failed = {:test_finished, test.(:"test adds", {:failed, []})}
    skipped = {:test_finished, test.(:"doctest A", {:skipped, "why"})}

    tests =
      for event <- [{:suite_started, []}, failed, skipped],
          reduce: tests,
          do: (tests -> tests |> then(&NotRunFormatter.handle_cast(event, &1)) |> elem(1))

    assert %{not_run: [%{file: "test/a_test.exs", line: 3, name: "doctest A"}]} = tests
    assert MapSet.to_list(tests.ran) == ["test/a_test.exs"]
  end

  test "the end of the run writes the tests it did not run", %{dir: dir} do
    not_run = Path.join(dir, "not-run")
    was = System.get_env(NotRunFormatter.file_env())
    System.put_env(NotRunFormatter.file_env(), not_run)
    # `mix cover.changed` runs this suite with the variable set for its own formatter.
    on_exit(fn -> if was, do: System.put_env(NotRunFormatter.file_env(), was), else: System.delete_env(NotRunFormatter.file_env()) end)

    skipped = %{file: "test/a_test.exs", line: 3, name: "adds"}

    assert {:noreply, _tests} = NotRunFormatter.handle_cast({:suite_finished, %{}}, %{not_run: [skipped], ran: MapSet.new()})
    assert ExUnitReader.tests_not_run(File.read!(not_run)) == [%{file: "test/a_test.exs"}, skipped]
  end
end
