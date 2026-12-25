defmodule SymphonyElixir.PlaywrightRun do
  @moduledoc """
  Stands for `playwright test` in the tests: writes a report the real Playwright 1.66.1 wrote
  (`test/fixtures/playwright/report.json`, of `stories.spec.ts` beside it), with only the tests the command's
  `--grep` matches, matched as Playwright does, where the environment says.
  """

  @fixtures Path.expand("../fixtures/playwright", __DIR__)

  @spec source() :: String.t()
  def source, do: File.read!(Path.join(@fixtures, "stories.spec.ts"))

  @doc "The report `name`, of a run in `project_dir`."
  @spec report(Path.t(), String.t()) :: map()
  def report(project_dir, name \\ "report.json"),
    do: @fixtures |> Path.join(name) |> File.read!() |> String.replace("/private/work/site", project_dir) |> Jason.decode!()

  @doc "Runs `command` in `project_dir`; the tests `mended` names (a part of their title) pass."
  @spec run(String.t(), Path.t(), map(), [String.t()]) :: {String.t(), integer()}
  def run(command, project_dir, env, mended \\ []) do
    ["--reporter=list,json" | _rest] = Regex.run(~r/--reporter=\S+/, command)
    report = project_dir |> report() |> Map.update!("suites", fn suites -> Enum.map(suites, &selected(&1, [], grep(command), mended)) end)
    outcomes = report["suites"] |> Enum.flat_map(&tests/1) |> Enum.frequencies_by(& &1["status"])
    report = if outcomes == %{}, do: Map.put(report, "errors", [%{"message" => "Error: No tests found."}]), else: report
    File.write!(Map.fetch!(env, "PLAYWRIGHT_JSON_OUTPUT_FILE"), Jason.encode!(report))

    cond do
      outcomes == %{} -> {"Error: No tests found.\n", 1}
      is_map_key(outcomes, "unexpected") -> {"  #{outcomes["unexpected"]} failed\n", 1}
      true -> {"  passed\n", 0}
    end
  end

  defp grep(command) do
    case OptionParser.split(command) |> Enum.find(&String.starts_with?(&1, "--grep=/")) do
      nil -> ~r//
      "--grep=/" <> pattern -> pattern |> String.trim_trailing("/") |> Regex.compile!("u")
    end
  end

  defp selected(suite, titles, grep, mended) do
    titles = titles ++ [suite["title"]]

    specs =
      for spec <- suite["specs"] do
        named = titles ++ [spec["title"]] ++ Enum.map(spec["tags"], &"@#{&1}")
        tests = Enum.filter(spec["tests"], &Regex.match?(grep, Enum.join(["", &1["projectName"] | named], " ")))
        mended? = Enum.any?(mended, &(spec["title"] =~ &1))
        %{spec | "tests" => if(mended?, do: Enum.map(tests, &passed/1), else: tests)}
      end

    suite |> Map.put("specs", specs) |> Map.update("suites", [], fn suites -> Enum.map(suites, &selected(&1, titles, grep, mended)) end)
  end

  defp passed(test), do: Map.merge(test, %{"status" => "expected", "results" => [%{"status" => "passed", "errors" => []}]})
  defp tests(suite), do: Enum.flat_map(suite["specs"], & &1["tests"]) ++ Enum.flat_map(suite["suites"], &tests/1)
end
