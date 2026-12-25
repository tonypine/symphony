defmodule SymphonyElixir.GitHub.FailedTestsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.GitHub.FailedTests

  defp annotation(path, title, level \\ "failure"), do: %{"annotation_level" => level, "path" => path, "title" => title, "message" => "expected 1"}

  test "a Vitest and a Playwright annotation name the test by its file's whole path, without the line" do
    vitest = annotation("apps/site/src/List/List.test.tsx", "src/List/List.test.tsx > List > adds a listing")
    playwright = annotation("apps/site/e2e/home.e2e.ts", "[chromium] › e2e/home.e2e.ts:12:3 › home › opens")

    assert FailedTests.from_annotations([vitest, playwright, vitest]) ==
             {:ok,
              [
                %{name: "apps/site/src/List/List.test.tsx > List > adds a listing", file: "apps/site/src/List/List.test.tsx"},
                %{name: "[chromium] › apps/site/e2e/home.e2e.ts › home › opens", file: "apps/site/e2e/home.e2e.ts"}
              ]}
  end

  test "a lint, a compiler, a warning and the runner's exit line name no test" do
    others = [
      annotation(".github", ""),
      annotation("src/a.ts", "@typescript-eslint/no-unused-vars"),
      annotation("src/a.ts", "src/a.ts"),
      annotation("src/a.test.ts", "src/a.test.ts > a > b", "warning"),
      %{"annotation_level" => "failure", "message" => "Process completed with exit code 1."}
    ]

    assert FailedTests.from_annotations(others) == {:ok, []}
  end

  test "a list as long as GitHub keeps may not be whole: it names nothing, and the log is not asked instead" do
    ten = for n <- 1..10, do: annotation("src/a.test.ts", "src/a.test.ts > case #{n}")
    log = "  1) test adds (MyApp.ATest)\n     test/a_test.exs:12\n     boom\n\n1 test, 1 failure\n"
    assert FailedTests.from_annotations(ten) == :not_whole
    assert FailedTests.list(ten, log) == []
    assert FailedTests.list([], log) == [%{name: "test adds (MyApp.ATest)", file: "test/a_test.exs"}]
    assert FailedTests.list(tl(ten), log) |> length() == 9
    assert FailedTests.list([], "all good") == []
  end

  test "a log's reader that gives no place gives no file" do
    assert FailedTests.names([%{test: "TestFlaky", location: nil, lines: []}]) == [%{name: "TestFlaky", file: nil}]
  end
end
