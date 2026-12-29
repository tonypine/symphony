defmodule SymphonyElixir.TestRunner.Playwright do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of Playwright's own test runner (`tool: playwright`): its
  `json` reporter writes to the report path, beside the `list` reporter, which stays on the terminal.
  What it printed is never read for results.

  A test runs once in each project (`desktop`, `phone`), and its title is often made in a loop (one test
  for each story and theme), so a test is named as the report names it: `[desktop] › states › opens`, its
  project, its describes and its title. The name `list_tests` reads in the file, a title alone, runs every
  test with that title, in every project and describe.

  A test that failed and then passed on Playwright's own second try (`retries`) is `flaky`: it counts as
  passed, as Playwright counts it, and the run names it (`c:SymphonyElixir.TestRunner.Adapter.flaky_tests/1`).
  With `failOnFlakyTests` it is a failure, as Playwright has it.

  A command that wrote no report is one test, told by its exit status (`SymphonyElixir.TestRunner.ExitStatus`).

  It has no `test_commands/0`: an agent's shell keeps running `npx playwright test`, which also opens a
  page to look at or takes a screenshot.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.ProjectFiles
  alias SymphonyElixir.TestRunner.{Adapter, ExitStatus, JavaScriptTests, JUnitReport}

  @separator " › "
  @project ~r/^\[(.+?)\] › (.+)$/su
  # The file Playwright prints between a test's project and its describes, with or without its place.
  @file_in_title ~r/^(\[.+?\] › )?[^›]*?\.[cm]?[jt]sx?(?::\d+){0,2} › /u
  # The same in a name copied from the terminal: with its place or its folder, since a describe may be named after
  # a file.
  @file_in_name ~r/^(\[.+?\] › )?(?:[^›]*?\.[cm]?[jt]sx?(?::\d+){1,2}|[^›]*\/[^›]*?\.[cm]?[jt]sx?) › /u
  # A value a template literal puts in a title: `${story.id}`, `${names.map((name) => { ... })}`.
  @title_value ~r/\$\{[^{}]*(?:\{[^{}]*\}[^{}]*)*\}/
  @tags "(?: @\\S+)*"

  @impl true
  def name, do: "playwright"

  @impl true
  def report_arguments(_setup), do: ["--reporter=list,json"]

  # Playwright takes the report's path only from the environment; its older versions (1.32) read the second name.
  @impl true
  def report_environment(%{report_path: report_path}),
    do: %{"PLAYWRIGHT_JSON_OUTPUT_FILE" => report_path, "PLAYWRIGHT_JSON_OUTPUT_NAME" => report_path}

  @impl true
  def tests_in(file, source), do: {:ok, %{select: [file], tests: JavaScriptTests.read_playwright(source)}}

  # By `--grep`, on the whole of what Playwright matches it against: the project, the file, the describes
  # and the title, with their tags. A `file:line`, its other filter, is not exact: every test made in a loop
  # shares its line, and so does a test in each project. The `/…/` form keeps upper and lower case apart. The
  # file is anchored by its name alone, since Playwright writes its path from its own `testDir`.
  @impl true
  def pick(%{"run" => run}, file, %{tests: tests}) do
    case Enum.find(tests, &(&1[:computed] == true and not String.contains?(&1.name, "${"))) do
      nil ->
        titles = tests |> Enum.map(&pattern(&1, Path.basename(file))) |> Enum.uniq() |> Enum.join("|")
        files = if ProjectFiles.uses?(run, :files), do: [], else: [file]
        {:ok, %{template: run, files: [file], names: :none, arguments: files ++ ["--grep=/^(?:#{titles})$/"]}}

      test ->
        {:error, "the title of #{inspect(test.name)} is made as the tests run, so it is several tests: name the one you want as the runner prints it"}
    end
  end

  defp pattern(test, file_name) do
    {project, path} = split_project(test.name)
    in_project = if project, do: " ?" <> escape(project) <> " (?:.*\\/)?", else: "(?:.*[ \\/])?"
    describes = if any_describes?(project, path), do: "(?: .*)? ", else: @tags <> " "
    titles = path |> String.split(@separator) |> Enum.map_join(@tags <> " ", &title_pattern(&1, test))
    in_project <> escape(file_name) <> describes <> titles <> @tags
  end

  defp title_pattern(title, %{computed: true}), do: @title_value |> Regex.split(title) |> Enum.map_join(".*", &escape/1)
  defp title_pattern(title, _written_out), do: escape(title)

  defp escape(text), do: String.replace(text, ~r{[\\^$.*+?()\[\]\{\}|/]}, "\\\\\\0")

  # A title alone, as the file writes it, may be of a test in any describe; a name with its project is whole.
  defp any_describes?(project, path), do: project == nil and not String.contains?(path, @separator)

  defp split_project(name) do
    case Regex.run(@project, name, capture: :all_but_first) do
      [project, path] -> {project, path}
      nil -> {nil, name}
    end
  end

  @impl true
  def named_test(name, tests) do
    name = Regex.replace(@file_in_name, name, "\\1")

    case listed(name, tests) do
      %{name: ^name} = test -> test
      %{line: line} -> %{name: name, line: line}
      nil -> nil
    end
  end

  @impl true
  def failed_test(%{test: title}, _file, tests) do
    # A title with no file is the runner's name, of a run told by its exit status.
    name = without_file(title)
    if name != title, do: listed(name, tests)
  end

  @impl true
  def reported_name(%{test: title}), do: without_file(title)

  defp without_file(title), do: Regex.replace(@file_in_title, title, "\\1")

  # The test of the file a report's `name` is of: the one with that title first, then one
  # whose title is made as the tests run.
  defp listed(name, tests) do
    {written_out, computed} = Enum.split_with(tests, &(&1[:computed] != true))
    {template, expression} = Enum.split_with(computed, &String.contains?(&1.name, "${"))
    Enum.find(written_out ++ template, &names?(&1, name)) || List.first(expression)
  end

  defp names?(%{name: name}, name), do: true

  defp names?(test, reported) do
    {project, path} = split_project(test.name)
    {reported_project, reported_path} = split_project(reported)

    cond do
      project != nil -> project == reported_project and path == reported_path
      test[:computed] -> Regex.match?(~r/^(?:.* › )?#{title_pattern(path, test)}$/su, reported_path)
      any_describes?(project, path) -> reported_path == path or String.ends_with?(reported_path, @separator <> path)
      true -> reported_path == path
    end
  end

  # A command that wrote no report, as a script that drops what follows it does, is told by its exit status.
  @impl true
  def read_results(%{output: output, exit_status: exit_status} = finished) do
    case read_report(finished) do
      {:ok, report} -> results(report, finished)
      :none -> if ProjectFiles.tool_missing?(output, exit_status), do: :none, else: ExitStatus.read_results(finished)
    end
  end

  defp results(%{"stats" => stats} = report, finished) do
    tests = reported_tests(report, finished)
    by_outcome = Enum.frequencies_by(tests, & &1.outcome)
    passed = Map.get(by_outcome, :passed, 0) + Map.get(by_outcome, :flaky, 0)
    counts = %{passed: passed, failed: Map.get(by_outcome, :failed, 0), skipped: Map.get(by_outcome, :skipped, 0), excluded: 0}
    {:ok, {counts, for(%{outcome: :failed} = test <- tests, do: failure(test, finished)), duration_ms(stats)}}
  end

  defp duration_ms(%{"duration" => duration}) when is_number(duration), do: round(duration)
  defp duration_ms(_unsaid), do: nil

  @impl true
  def flaky_tests(finished), do: for(%{outcome: :flaky} = test <- reported_tests(finished), do: failure(test, finished))

  @impl true
  def tests_run(finished), do: for(%{outcome: outcome} = test <- reported_tests(finished), outcome != :skipped, do: test.title)

  # A test the run stopped before (`maxFailures`, a crash) has no result of its own, and counts as skipped.
  @impl true
  def reached(finished, file) do
    {started, not_started} = finished |> reported_tests() |> Enum.filter(&(&1.file == file)) |> Enum.split_with(& &1.reached?)
    %{file?: started != [] and not_started == [], tests: Enum.map(started, & &1.title)}
  end

  defp read_report(%{report_path: report_path}) do
    with {:ok, json} <- File.read(report_path), {:ok, %{"suites" => suites} = report} when is_list(suites) <- Jason.decode(json) do
      {:ok, Map.put_new(report, "stats", %{})}
    else
      _unreadable -> :none
    end
  end

  defp reported_tests(finished) do
    case read_report(finished) do
      {:ok, report} -> reported_tests(report, finished)
      :none -> []
    end
  end

  # Each test of the report, once for each project it ran in. A file is its first level of suites, a describe each
  # one below.
  defp reported_tests(%{"suites" => files} = report, finished) do
    config = Map.get(report, "config", %{})

    for file <- files, {describes, spec} <- specs(file, []), test <- spec["tests"] do
      path = config |> Map.get("rootDir", finished.project_dir) |> Path.join(spec["file"]) |> in_project(finished.project_dir)
      project = if test["projectName"] in [nil, ""], do: "", else: "[#{test["projectName"]}] › "
      results = Map.get(test, "results", [])

      %{
        title: project <> Enum.join([path | describes] ++ [spec["title"]], @separator),
        file: path,
        line: spec["line"],
        expected: test["expectedStatus"],
        outcome: outcome(test["status"], config["failOnFlakyTests"] == true),
        reached?: results != [] or test["expectedStatus"] == "skipped",
        results: results
      }
    end
  end

  defp specs(suite, describes) do
    own = for spec <- Map.get(suite, "specs", []), do: {describes, spec}
    own ++ Enum.flat_map(Map.get(suite, "suites", []), &specs(&1, describes ++ [&1["title"]]))
  end

  defp outcome("expected", _fail_on_flaky?), do: :passed
  defp outcome("skipped", _fail_on_flaky?), do: :skipped
  defp outcome("flaky", false), do: :flaky
  defp outcome(_unexpected, _fail_on_flaky?), do: :failed

  # The path as the project's own; Playwright follows links, so the report may write the directory in a longer
  # form (`/private/tmp` for `/tmp`).
  defp in_project(path, project_dir) do
    case String.split(path, project_dir <> "/", parts: 2) do
      [_before, relative] -> relative
      [_elsewhere] -> path
    end
  end

  # The last try that failed says why. Its place may be a helper's, or one every test of a loop shares.
  defp failure(test, finished) do
    result = test.results |> Enum.filter(&(&1["status"] not in ["passed", "skipped"])) |> List.last(%{})
    errors = Map.get(result, "errors", [])
    place = result["errorLocation"] || Enum.find_value(errors, & &1["location"])

    location =
      if place, do: "#{in_project(place["file"], finished.project_dir)}:#{place["line"]}", else: "#{test.file}:#{test.line}"

    lines =
      case for(%{"message" => message} <- errors, do: message) do
        [] -> ["The test is expected to be #{test.expected}, and it was #{Map.get(List.last(test.results, %{}), "status", "not run")}."]
        messages -> messages |> Enum.join("\n") |> JUnitReport.failure_lines()
      end

    Adapter.in_file(%{test: test.title, location: location, lines: lines, place_shared: true}, test.file)
  end
end
