defmodule SymphonyElixir.TestRunner.GoTest do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of `go test` (`tool: go`): a test file's names
  (`{test_names}`, for `-run`) are the test functions it declares (`SymphonyElixir.TestRunner.GoTests`).
  `-json` is added to the command, and `parse/1` reads its event stream.

  A test counts once, as its top-level `pass`, `fail` or `skip` event (a subtest is part of its
  test). A failure's lines are the test's own output and its subtests', without the `=== RUN` and
  `--- FAIL` markers, at most #{20}. A package that failed with no test of its own (it did not
  build) is a failure named after the package.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{Adapter, GoTests}

  @failure_line_limit 20
  @marker ~r/^\s*(?:=== (?:RUN|PAUSE|CONT|NAME)|--- (?:FAIL|PASS|SKIP)|FAIL|PASS|ok\s)/
  @location ~r/(\S+_test\.go:\d+)/

  @impl true
  def name, do: "go"

  @impl true
  def test_commands, do: ["go test"]

  @impl true
  def report_arguments(_setup), do: ["-json"]

  @impl true
  def tests_in(_file, source), do: GoTests.read(source)

  @impl true
  def pick(entry, file, %{tests: tests}) do
    case Enum.reject(tests, &String.starts_with?(&1.name, ["Test", "Fuzz", "Example"])) do
      [] -> {:ok, Adapter.pick_by_filter(entry, file, names(tests), ["-run", "^(#{Enum.join(names(tests), "|")})$"])}
      [benchmark | _rest] -> {:error, "`go test -run` runs no benchmark (#{benchmark.name})"}
    end
  end

  defp names(tests), do: Enum.map(tests, & &1.name)

  # `<package>.<test>`: a package's path has dots, a test's name none, and it ends with the file's folder.
  @impl true
  def failed_test(%{test: failed}, file, tests) do
    test = failed |> String.split(".") |> List.last()
    package = String.replace_suffix(failed, "." <> test, "")
    folder = file |> Path.dirname() |> Path.basename()
    if folder == "." or Path.basename(package) == folder, do: Enum.find(tests, &(&1.name == test))
  end

  # A package that did not build ran none of its files.
  @impl true
  def test_of?(%{test: failed} = failure, file, %{tests: tests}) do
    case String.split(failed, " (did not build)") do
      [package, ""] -> Path.basename(package) == file |> Path.dirname() |> Path.basename()
      [_test] -> failed_test(failure, file, tests) != nil
    end
  end

  @impl true
  def built_source(file, source, machine) do
    case GoTests.built_on?(file, source, machine) do
      true -> source
      false -> nil
      nil -> :unknown
    end
  end

  @impl true
  def read_results(%{output: output} = finished) do
    case parse(output) do
      nil -> :none
      {counts, failures, duration_ms} -> {:ok, {counts, Enum.map(failures, &Adapter.in_file(&1, declaring_file(&1, finished))), duration_ms}}
    end
  end

  # The one file of the failed test's package that declares it. A package is named in full, by its module: the
  # nearest one above a file the command was given, or the project's own.
  defp declaring_file(%{test: failed}, %{project_dir: project_dir, files: files}) do
    test = failed |> String.split(".") |> List.last()
    package = String.replace_suffix(failed, "." <> test, "")

    folders =
      for folder <- ["." | Enum.map(files, &Path.dirname/1)],
          module_folder <- module_folders(folder),
          module = module_name(Path.join([project_dir, module_folder, "go.mod"])),
          package == module or String.starts_with?(package, module <> "/"),
          uniq: true,
          do: Path.join(module_folder, String.trim_leading(String.replace_prefix(package, module, ""), "/"))

    declaring =
      for folder <- folders,
          path <- [project_dir, folder, "*_test.go"] |> Path.join() |> Path.wildcard(),
          {:ok, source} <- [File.read(path)],
          {:ok, %{tests: tests}} <- [GoTests.read(source)],
          Enum.any?(tests, &(&1.name == test)),
          do: Path.relative_to(path, project_dir)

    case declaring do
      [file] -> file
      _none_or_unsure -> nil
    end
  end

  defp module_folders(folder), do: folder |> Stream.iterate(&Path.dirname/1) |> Enum.reduce_while([], fn above, folders -> {if(above in [".", "/"], do: :halt, else: :cont), [above | folders]} end)

  # A panic ends its whole package: only the tests with an end of their own ran. Two packages may have
  # the same folder name, so the file's is named in full, by its module.
  @impl true
  def reached(%{output: output, project_dir: project_dir}, file) do
    package = package(project_dir, Path.dirname(file))

    tests =
      for %{"Package" => ^package, "Test" => test, "Action" => action} <- events(output),
          action in ["pass", "fail", "skip"],
          top_level_test?(test),
          do: "#{package}.#{test}"

    %{file?: false, tests: tests}
  end

  defp package(project_dir, folder) do
    folder
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.reduce_while(nil, fn module_folder, nil ->
      case {module_name(Path.join([project_dir, module_folder, "go.mod"])), module_folder} do
        {nil, "."} -> {:halt, nil}
        {nil, _folder} -> {:cont, nil}
        {module, ^folder} -> {:halt, module}
        {module, _above} -> {:halt, Path.join(module, Path.relative_to(folder, module_folder))}
      end
    end)
  end

  defp module_name(go_mod) do
    with {:ok, text} <- File.read(go_mod), [module] <- Regex.run(~r/^module\s+"?([^\s"]+)/m, text, capture: :all_but_first), do: module, else: (_none -> nil)
  end

  # A skipped test is named with the file its `t.Skip` line is in, in its package's folder under
  # `project_dir`, which holds the module's go.mod. When the output does not place every skip (a
  # `t.SkipNow`, a package outside the module), it names none: one left out could be any file's.
  @impl true
  def tests_not_run(output, project_dir) do
    events = events(output)
    module = module_name(Path.join(project_dir, "go.mod"))
    skips = for %{"Action" => "skip", "Package" => package, "Test" => test} <- events, top_level_test?(test), do: {package, test}
    named = for {package, test} <- skips, skipped = skipped_test(events, module, package, test), do: skipped
    if length(named) == length(skips), do: named, else: []
  end

  defp skipped_test(events, module, package, test) do
    with folder when is_binary(folder) <- package_folder(module, package),
         [file, line] <- skip_location(events, package, test),
         do: %{file: if(folder == ".", do: file, else: Path.join(folder, file)), line: String.to_integer(line), name: test},
         else: (_unplaced -> nil)
  end

  defp package_folder(module, module), do: "."
  defp package_folder(nil, _package), do: nil

  defp package_folder(module, package) do
    if String.starts_with?(package, module <> "/"), do: String.replace_prefix(package, module <> "/", "")
  end

  defp skip_location(events, package, test) do
    events
    |> output_lines(&(&1["Package"] == package and &1["Test"] == test))
    |> Enum.find_value(&Regex.run(~r/^(\w+_test\.go):(\d+):/, &1, capture: :all_but_first))
  end

  @doc "What `go test -json`'s `output` says, or nil when it holds no test or package result (a build error printed as text)."
  @spec parse(String.t()) :: SymphonyElixir.TestRunner.Adapter.results() | nil
  def parse(output) when is_binary(output) do
    events = events(output)
    tests = Enum.filter(events, &(&1["Action"] in ["pass", "fail", "skip"] and top_level_test?(&1["Test"])))
    tested = MapSet.new(tests, & &1["Package"])
    broken = Enum.filter(events, &(package_end?(&1) and &1["Action"] == "fail" and not MapSet.member?(tested, &1["Package"])))

    if tests == [] and broken == [] do
      nil
    else
      outcomes = Enum.frequencies_by(tests, & &1["Action"])
      counts = %{passed: Map.get(outcomes, "pass", 0), failed: Map.get(outcomes, "fail", 0) + length(broken), skipped: Map.get(outcomes, "skip", 0), excluded: 0}
      failures = for(%{"Action" => "fail"} = test <- tests, do: test_failure(test, events)) ++ Enum.map(broken, &package_failure(&1, events))
      {counts, failures, duration_ms(events)}
    end
  end

  defp events(output), do: output |> String.split("\n") |> Enum.flat_map(&decode/1)

  defp decode(line) do
    case Jason.decode(line) do
      {:ok, %{"Action" => _action} = event} -> [event]
      _not_an_event -> []
    end
  end

  # A subtest (`TestA/case`) is part of its test.
  defp top_level_test?(test), do: is_binary(test) and not String.contains?(test, "/")

  # A package's own end, with no test: `pass` or `fail` and its elapsed time.
  defp package_end?(event), do: event["Action"] in ["pass", "fail"] and not Map.has_key?(event, "Test")

  defp test_failure(%{"Package" => package, "Test" => test}, events) do
    lines = output_lines(events, &(&1["Package"] == package and test_or_subtest?(&1["Test"], test)))
    %{test: package <> "." <> test, location: Enum.find_value(lines, &location/1), lines: lines}
  end

  defp test_or_subtest?(name, test) when is_binary(name), do: name == test or String.starts_with?(name, test <> "/")
  defp test_or_subtest?(_name, _test), do: false

  defp package_failure(%{"Package" => package}, events) do
    lines = output_lines(events, &(package_output?(&1, package) and not Map.has_key?(&1, "Test")))
    %{test: package <> " (did not build)", location: Enum.find_value(lines, &location/1), lines: lines}
  end

  # A build error comes as `build-output` of the package's test binary (`ImportPath`: `pkg [pkg.test]`).
  defp package_output?(event, package), do: event["Package"] == package or String.starts_with?(event["ImportPath"] || "", package)

  defp output_lines(events, belongs?) do
    events
    |> Enum.filter(&(&1["Action"] in ["output", "build-output"] and belongs?.(&1)))
    |> Enum.map(&String.trim_trailing(&1["Output"] || ""))
    |> Enum.reject(&(String.trim(&1) == "" or Regex.match?(@marker, &1)))
    |> Enum.map(&String.trim_leading/1)
    |> Enum.take(@failure_line_limit)
  end

  defp location(line) do
    case Regex.run(@location, line, capture: :all_but_first) do
      [location] -> location
      nil -> nil
    end
  end

  # The packages' own elapsed times, in seconds.
  defp duration_ms(events) do
    case for(%{"Elapsed" => elapsed} = event <- events, package_end?(event), do: elapsed) do
      [] -> nil
      elapsed -> round(Enum.sum(elapsed) * 1000)
    end
  end
end
