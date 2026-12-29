defmodule SymphonyElixir.TestRunner.PlaywrightTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.PlaywrightRun
  alias SymphonyElixir.TestRunner.Playwright

  @file_path "a11y/stories.spec.ts"

  setup do
    path = Path.join(System.tmp_dir!(), "playwright-#{System.unique_integer([:positive])}.json")
    on_exit(fn -> File.rm(path) end)
    %{path: path, finished: %{report_path: path, project_dir: "/work/site", exit_status: 1, runner: "gallery", output: "boom\n"}}
  end

  # The directory is a link, as `/tmp` is on macOS: Playwright writes the path behind it.
  defp write_report!(ctx, name \\ "report.json", change \\ & &1),
    do: File.write!(ctx.path, "/private/work/site" |> PlaywrightRun.report(name) |> change.() |> Jason.encode!())

  defp declared do
    {:ok, %{select: [@file_path], tests: tests}} = Playwright.tests_in(@file_path, PlaywrightRun.source())
    tests
  end

  test "it asks for the JSON report beside the list on the terminal, by both names Playwright's versions read" do
    assert Playwright.name() == "playwright"
    assert Playwright.report_arguments(%{}) == ["--reporter=list,json"]
    assert Playwright.report_environment(%{report_path: "/tmp/r"}) == %{"PLAYWRIGHT_JSON_OUTPUT_FILE" => "/tmp/r", "PLAYWRIGHT_JSON_OUTPUT_NAME" => "/tmp/r"}
    # With none, an agent's shell keeps running `npx playwright test`.
    refute function_exported?(Playwright, :test_commands, 0)
  end

  test "a file's tests are the calls that declare one, with their titles as written" do
    assert declared() == [
             %{name: "the gallery has stories", line: 4},
             %{name: "${id} in ${theme} renders and passes axe", line: 8, computed: true},
             %{name: "opens", line: 15},
             %{name: "now and then", line: 16},
             %{name: "left out", line: 17},
             %{name: "times out", line: 18},
             %{name: "known fault", line: 19}
           ]

    source = """
    test.skip(browserName === "webkit", "no webkit");
    test.describe.serial("group", () => {
      test.only("one", async () => { await test.step("a step", async () => {}); });
      test.fail.only("two", () => {});
      test(story.title, () => {});
    });
    """

    assert {:ok, %{tests: tests}} = Playwright.tests_in("a.spec.ts", source)
    assert tests == [%{name: "one", line: 3}, %{name: "two", line: 4}, %{name: "story.title", line: 5, computed: true}]
  end

  test "each failed test is told by its project, file, describes and title, with where and why", ctx do
    write_report!(ctx)
    assert {:ok, {counts, failures, 1755}} = Playwright.read_results(ctx.finished)
    assert counts == %{passed: 18, failed: 6, skipped: 2, excluded: 0}
    assert [story, _phone, opens, _phone_opens, timed_out, _phone_timed_out] = failures

    assert %{test: "[desktop] › a11y/stories.spec.ts › button--default in dark renders and passes axe", file: @file_path, place_shared: true} = story
    # Its assertion is a helper's.
    assert story.location == "a11y/story.ts:3"
    assert hd(story.lines) == "Error: button, desktop: axe violations"
    assert Enum.any?(story.lines, &(&1 =~ "color-contrast (serious)")) and length(story.lines) <= 20

    assert %{test: "[desktop] › a11y/stories.spec.ts › states › opens", location: "a11y/stories.spec.ts:15"} = opens
    assert %{location: "a11y/stories.spec.ts:18", lines: ["Test timeout of 200ms exceeded."]} = timed_out

    assert [%{test: "[desktop] › a11y/stories.spec.ts › states › now and then", lines: ["Error:" <> _why | _rest]}, _on_phone] = Playwright.flaky_tests(ctx.finished)
    ran = Playwright.tests_run(ctx.finished)
    assert length(ran) == 24 and "[phone] › a11y/sub/opens.spec.ts › opens" in ran
    assert %{file?: true, tests: tests} = Playwright.reached(ctx.finished, @file_path)
    assert length(tests) == 24
    assert Playwright.reached(ctx.finished, "a11y/other.spec.ts") == %{file?: false, tests: []}
  end

  test "a repository that fails on flaky tests has them as failures", ctx do
    write_report!(ctx, "report.json", &put_in(&1, ["config", "failOnFlakyTests"], true))
    assert {:ok, {%{passed: 16, failed: 8}, _failures, _duration_ms}} = Playwright.read_results(ctx.finished)
    assert Playwright.flaky_tests(ctx.finished) == []
  end

  test "a run stopped at its first failure did not reach the file's other tests", ctx do
    write_report!(ctx, "stopped_report.json")
    assert {:ok, {%{passed: 2, failed: 1}, [_failure], _duration_ms}} = Playwright.read_results(ctx.finished)
    # The two that passed, the one that failed and the one its file skips.
    assert %{file?: false, tests: tests} = Playwright.reached(ctx.finished, @file_path)
    assert length(tests) == 4
  end

  test "a test expected to fail that passed says so; one with no project or place is told by its line", ctx do
    result = %{"status" => "passed", "errors" => []}
    spec = %{"title" => "mended", "file" => "a.spec.ts", "line" => 3, "tests" => [%{"projectName" => "", "expectedStatus" => "failed", "status" => "unexpected", "results" => [result]}]}
    # An older version's report: no `stats`.
    File.write!(ctx.path, Jason.encode!(%{"config" => %{"rootDir" => "/elsewhere"}, "suites" => [%{"title" => "a.spec.ts", "specs" => [spec]}]}))

    assert {:ok, {%{failed: 1}, [failure], nil}} = Playwright.read_results(ctx.finished)

    assert failure == %{
             test: "/elsewhere/a.spec.ts › mended",
             file: "/elsewhere/a.spec.ts",
             location: "/elsewhere/a.spec.ts:3",
             lines: ["The test is expected to be failed, and it was passed."],
             place_shared: true
           }
  end

  test "with no report, as when a script drops the arguments, the exit status is the result; a missing tool is none", ctx do
    assert {:ok, {%{failed: 1}, [%{test: "gallery", lines: ["boom"]} = failure], nil}} = Playwright.read_results(ctx.finished)
    assert {:ok, {%{passed: 1}, [], nil}} = Playwright.read_results(%{ctx.finished | exit_status: 0})
    assert Playwright.read_results(%{ctx.finished | exit_status: 1, output: "sh: playwright: command not found\n"}) == :none
    # Such a failure is no test of the file, even one whose titles are all made as the tests run.
    assert Playwright.failed_test(failure, @file_path, [%{name: "story.title", line: 5, computed: true}]) == nil
    assert Playwright.flaky_tests(ctx.finished) == []
  end

  describe "a test runs alone by its name" do
    defp grep(names, file \\ @file_path, run \\ "pnpm exec playwright test {files}") do
      tests = Enum.map(names, &Playwright.named_test(&1, declared()))
      {:ok, %{template: ^run, files: [^file], names: :none, arguments: arguments}} = Playwright.pick(%{"run" => run}, file, %{tests: tests})
      arguments
    end

    defp matched(names, titles) do
      ["--grep=/" <> pattern] = grep(names)
      Enum.filter(titles, &Regex.match?(Regex.compile!(String.trim_trailing(pattern, "/")), &1))
    end

    test "as a report gives it, exactly: its project, describes and title" do
      story = " desktop stories.spec.ts button--default in dark renders and passes axe"
      opens = " desktop stories.spec.ts states opens @slow"
      others = [" phone stories.spec.ts states opens @slow", " desktop stories.spec.ts states Opens", " desktop stories.spec.ts button--default-wide in dark renders and passes axe"]

      assert matched(["[desktop] › button--default in dark renders and passes axe", "[desktop] › states › opens"], [story, opens | others]) == [story, opens]
      # As the terminal prints it, with its file and place.
      assert matched(["[desktop] › a11y/stories.spec.ts:15:3 › states › opens"], [story, opens | others]) == [opens]
      # A describe may be named after a file.
      assert %{name: "[desktop] › states.ts › opens"} = Playwright.named_test("[desktop] › states.ts › opens", declared())
      # The title's own characters are not a pattern's.
      odd = " phone a11y/stories.spec.ts header--phone (400px) in light renders and passes axe"
      assert matched(["[phone] › header--phone (400px) in light renders and passes axe"], [odd, String.replace(odd, "(400px)", "400px")]) == [odd]
    end

    test "by its title alone, in every project and describe; a title with values in it, every one of them" do
      titles = [" desktop stories.spec.ts states opens @slow", " phone stories.spec.ts states opens", " stories.spec.ts opens", " phone stories.spec.ts states reopens"]
      assert matched(["opens"], titles) == Enum.take(titles, 3)
      assert matched(["states › opens"], titles) == Enum.take(titles, 2)

      stories = [" phone stories.spec.ts a in dark renders and passes axe", " desktop stories.spec.ts b in light renders and passes axe"]
      assert matched(["${id} in ${theme} renders and passes axe"], stories ++ titles) == stories
    end

    test "with its file after a command that takes none; a title that is an expression only by a name of the report" do
      assert [@file_path, "--grep=/^" <> _pattern] = grep(["opens"], @file_path, "npx playwright test")

      expression = %{name: "story.title", line: 5, computed: true}
      assert Playwright.named_test("story.title", [expression]) == expression

      assert {:error, ~s(the title of "story.title" is made as the tests run, so it is several tests: name) <> _how} =
               Playwright.pick(%{"run" => "x {files}"}, @file_path, %{tests: [expression]})

      assert %{name: "[desktop] › any", line: 5} = named = Playwright.named_test("[desktop] › any", [expression])
      assert {:ok, _pick} = Playwright.pick(%{"run" => "x {files}"}, @file_path, %{tests: [named]})
    end

    test "a name no test of the file can have names none" do
      for name <- ["closes", "[desktop] › states › closes", "reopens"], do: assert(Playwright.named_test(name, declared()) == nil)
    end

    test "a failed test is the one of those that ran" do
      failure = %{test: "[desktop] › a11y/stories.spec.ts › states › opens", location: nil, lines: []}
      assert %{name: "opens", line: 15} = Playwright.failed_test(failure, @file_path, declared())
      assert Playwright.reported_name(failure) == "[desktop] › states › opens"

      ran = for name <- ["[phone] › states › opens", "[desktop] › states › opens"], do: %{name: name, line: 15}
      assert Playwright.failed_test(failure, @file_path, ran) == List.last(ran)
      # With no project, a name with its describe is whole.
      assert %{name: "states › opens"} = Playwright.failed_test(failure, @file_path, [%{name: "deep › opens", line: 1}, %{name: "states › opens", line: 2}])
    end
  end
end
