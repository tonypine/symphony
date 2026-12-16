defmodule SymphonyElixir.TestRunner.PythonUnittest do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of Python's `unittest` (`tool: unittest`): a reader of the
  text it prints, since it writes no report. A failure is the block after `FAIL: ` or `ERROR: `, kept
  to its last #{20} lines; a subtest's is its test's. The counts are the `Ran N tests` line's and
  the ones of the `OK` or `FAILED` line after it; what failed in a `setUpClass` or an import is a
  failure with no test of its own.

  Some tests of a file run with `-p <file name> -k "*.<class>.<method>"` after the manifest's command,
  which must be a `unittest discover`: each option given last is the one that counts.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{Adapter, PythonTests}

  @failure_line_limit 20
  @header ~r/^(?:FAIL|ERROR): (?<test>.+)$/
  @ran ~r/^Ran (\d+) tests? in ([\d.]+)s$/m
  @ended ~r/^(?:OK|FAILED|NO TESTS RAN)(?: \((.*)\))?$/m
  @failfast ~r/\s(?:-[a-z]*f[a-z]*|--failfast)(?:\s|$)/
  @location ~r/^\s*File "(?<file>[^"]+)", line (?<line>\d+)/

  @impl true
  def name, do: "unittest"

  @impl true
  def test_commands, do: ["python3 -m unittest", "python -m unittest"]

  @impl true
  def tests_in(file, source), do: PythonTests.read(file, source)

  @impl true
  def pick(%{"run" => run}, file, %{tests: tests}) do
    if Regex.match?(~r/\bunittest\s+discover\b/, run) do
      patterns = Enum.flat_map(tests, &["-k", "*." <> &1.name])
      {:ok, %{template: run, files: [file], names: :none, arguments: ["-p", Path.basename(file) | patterns]}}
    else
      {:error, "its command is no `unittest discover`, the one form that takes a file and some of its tests"}
    end
  end

  # `test_a (test_x.ATests.test_a) (i=1)`; before Python 3.11, `test_a (test_x.ATests)`. `discover` runs
  # every file, so the module must be this one's.
  @impl true
  def failed_test(%{test: failed}, file, tests) do
    with [method, path] <- Regex.run(~r/^(\w+) \(([\w.]+)\)/, failed, capture: :all_but_first) do
      path = if String.ends_with?(path, "." <> method), do: path, else: "#{path}.#{method}"
      module = Path.basename(file, ".py")
      Enum.find(tests, &String.ends_with?("." <> path, ".#{module}.#{&1.name}"))
    end
  end

  # The module of the test's class: a class may inherit its tests from one of another test file.
  @impl true
  def test_of?(%{test: failed}, file, _read), do: of_module?(file, failed)

  # `test_a (pkg.test_x.ATests.test_a)`, `setUpClass (pkg.test_x.ATests)`, and a file that did not load,
  # `pkg.test_x (unittest.loader._FailedTest.pkg.test_x)`. A module is named from the folder `discover` starts in.
  defp of_module?(file, failed) do
    module = file |> Path.rootname() |> Path.split()
    named = named_in(failed)

    # What follows the module is the class and the test.
    Enum.any?(1..length(named)//1, fn length ->
      prefix = Enum.take(named, length)
      List.last(prefix) == List.last(module) and (ends_with?(module, prefix) or ends_with?(prefix, module))
    end)
  end

  defp named_in(failed) do
    case Regex.run(~r/^([\w.]+) \(([\w.]+)\)/, failed, capture: :all_but_first) do
      [name, path] -> String.split(if(String.contains?(path, "._FailedTest"), do: name, else: path), ".")
      nil -> []
    end
  end

  defp ends_with?(list, ending), do: Enum.take(list, -length(ending)) == ending

  @impl true
  def read_results(%{output: output} = finished) do
    case Regex.run(@ran, output, capture: :all_but_first) do
      nil -> :none
      [ran, seconds] -> {:ok, results(String.to_integer(ran), seconds, output, finished)}
    end
  end

  # It prints `Ran N tests` once, at the end, and ends with status 1 when one failed; `--failfast` ends there too.
  @impl true
  def reached(%{output: output, exit_status: status, command: command}, _file) do
    if length(Regex.scan(@ran, output)) == 1 and Regex.match?(@ended, output) and status == 1 and not Regex.match?(@failfast, command),
      do: :all,
      else: %{file?: false, tests: []}
  end

  defp results(ran, seconds, output, finished) do
    failures = failures(output, finished)
    skipped = ended_count(output, "skipped")
    # A failed `setUpClass` is no test that ran, and a test fails once however many of its subtests do.
    failed = failures |> Enum.uniq_by(& &1.test) |> length()
    never_ran = failures |> Enum.uniq_by(& &1.test) |> Enum.count(&Regex.match?(~r/^(?:setUp|tearDown)\w+ /, &1.test))
    passed = max(ran - skipped - (failed - never_ran), 0)
    {seconds, _rest} = Float.parse(seconds)
    {%{passed: passed, failed: failed, skipped: skipped, excluded: 0}, failures, round(seconds * 1000)}
  end

  defp ended_count(output, word) do
    with [said] <- Regex.run(@ended, output, capture: :all_but_first),
         [count] <- Regex.run(~r/\b#{word}=(\d+)/, said, capture: :all_but_first) do
      String.to_integer(count)
    else
      _none -> 0
    end
  end

  # Each block runs from its header, after a line of `=`, to the next such line or the summary.
  defp failures(output, finished) do
    output
    |> String.split(~r/^={70}$/m)
    |> Enum.drop(1)
    |> Enum.map(&(&1 |> String.split(~r/^-{70}\nRan \d+ tests? in/m) |> hd() |> String.split("\n", trim: true)))
    |> Enum.flat_map(fn [header | body] ->
      case Regex.named_captures(@header, header) do
        %{"test" => test} -> [failure(test, body, finished)]
        nil -> []
      end
    end)
  end

  # The last frame is the one that failed.
  defp failure(test, body, finished) do
    frames = frames(body, finished.project_dir)
    location = with {file, line} <- List.last(frames), do: "#{file}:#{line}"
    failure = %{test: subtests_test(test), location: location, lines: reason_lines(body)}
    Adapter.in_file(failure, own_file(test, Enum.map(frames, &elem(&1, 0)), finished))
  end

  # The file of the failed test's module: one of the frames, else, for a test the class inherits, the one found by
  # the module's name from a folder above a frame or a file the command was given.
  defp own_file(test, frames, %{project_dir: project_dir, files: files}) do
    found = for path <- module_paths(test), folder <- folders_above(frames ++ files), do: folder |> Path.join(path) |> Path.relative_to(".")
    Enum.find(frames, &of_module?(&1, test)) || Enum.find(found, &File.regular?(Path.join(project_dir, &1)))
  end

  defp module_paths(test) do
    named = named_in(test)
    for length <- 1..length(named)//1, do: Path.join(Enum.take(named, length)) <> ".py"
  end

  defp folders_above(files) do
    folders = for file <- files, Path.type(file) == :relative, segments = file |> Path.dirname() |> Path.split(), length <- length(segments)..1//-1, do: Path.join(Enum.take(segments, length))
    Enum.uniq(folders ++ ["."])
  end

  defp subtests_test(test), do: Regex.replace(~r/^(\w+ \([\w.]+\)).*$/, test, "\\1")

  defp frames(body, project_dir) do
    for line <- body, %{"file" => file, "line" => number} <- [Regex.named_captures(@location, line)] do
      {in_project(file, project_dir), number}
    end
  end

  # Python names the real path, which on a Mac puts /private before a temporary folder's.
  defp in_project(file, project_dir) do
    real_dir = "/private" <> project_dir
    Path.relative_to(file, if(String.starts_with?(file, real_dir), do: real_dir, else: project_dir))
  end

  defp reason_lines(body), do: body |> Enum.reject(&Regex.match?(~r/^-{70}$/, &1)) |> Enum.take(-@failure_line_limit)
end
