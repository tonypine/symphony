defmodule SymphonyElixir.TestRunner.JavaScriptRunnersTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.{JavaScriptTests, Jest, Vitest}

  @vitest_report ~s(<testsuites><testsuite><testcase classname="src/sum.test.ts" name="adds" time="0.002"/></testsuite></testsuites>)

  setup do
    workspace = Path.join(System.tmp_dir!(), "node-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(workspace, "admin"))
    on_exit(fn -> File.rm_rf(workspace) end)
    %{workspace: workspace}
  end

  test "a file runs by its path, with the titles of its tests" do
    source = """
    import { test, it } from "vitest"
    // test("in a comment", () => {})
    const sample = `it("in a string", () => {})`
    /pattern/.test("not a test", 1)

    test("adds", () => {})
    describe("sum", () => {
      it.only('subtracts \\'one\\'', async () => {})
      it.skipIf(!url)("reaches the server", () => {})
      test.each([[1, 2], [3, f(4)]])("adds %i and %i", (a, b) => {})
      test.each`a | b`("says $a", () => {})
      it(`says ${name}`, () => {})
      it(
        `is plain`, () => {})
      test(title, () => {})
    })
    """

    tests = [
      %{name: "adds", line: 6},
      %{name: "subtracts 'one'", line: 8},
      %{name: "reaches the server", line: 9},
      %{name: "adds %i and %i", line: 10, computed: true},
      %{name: "says $a", line: 11, computed: true},
      %{name: "says ${name}", line: 12, computed: true},
      %{name: "is plain", line: 13},
      %{name: "title", line: 15, computed: true}
    ]

    for adapter <- [Vitest, Jest], do: assert(adapter.tests_in("src/sum.test.ts", source) == {:ok, %{select: ["src/sum.test.ts"], tests: tests}})
  end

  test "a parameterized test is listed whatever its type arguments and values hold" do
    source = """
    it.each<[string, Record<string, () => void>]>([["a", {}]])("answers %s", () => {})
    it.each([["a smile :)", "it's (open"]])("shows %s", () => {})
    it.each([f(/"/)])("quotes %s", () => {})
    """

    assert Enum.map(JavaScriptTests.read(source), & &1.name) == ["answers %s", "shows %s", "quotes %s"]
    # A describe is no test, in any of the lists.
    for read <- [&JavaScriptTests.read/1, &JavaScriptTests.read_playwright/1], do: assert(read.(~s|describe("sum", () => {})|) == [])
  end

  describe "declares_test?/2" do
    test "each placeholder of a parameterized title stands for any text" do
      for {title, name} <- [
            {"adds %s", "adds a > b"},
            {"adds %d", "adds 1"},
            {"adds %i", "adds -1"},
            {"adds %f", "adds 1.5"},
            {"adds %j", ~s(adds {"a":1})},
            {"adds %o", "adds { a: 1 }"},
            {"adds %p", ~s(adds "a")},
            {"case %#: adds", "case 0: adds"},
            {"case %$: adds", "case 1: adds"},
            {"adds 10%% of %s", "adds 10% of 5"},
            {"adds $name", "adds one"},
            {"adds $a.b, once", "adds one, once"},
            {"adds (%s) [a+b]", "adds (1) [a+b]"}
          ] do
        source = "it.each(values)(#{inspect(title)}, () => {})"
        assert JavaScriptTests.declares_test?(source, name), title
        assert JavaScriptTests.declares_test?(source, title), title
        refute JavaScriptTests.declares_test?(source, "removes one"), title
      end

      refute JavaScriptTests.declares_test?(~s|it.each(v)("adds 10%% of %s", () => {})|, "adds 10 kg of 5")
      refute JavaScriptTests.declares_test?(~s|it.each(v)("adds (%s) [a+b]", () => {})|, "adds 1 aab")
    end

    test "a title of placeholders alone, or one that is no string, names no test" do
      for title <- [~s("%s"), ~s("%s: $name"), "title"], do: refute(JavaScriptTests.declares_test?("it.each(v)(#{title}, () => {})", "title: any"), title)
    end

    test "only a parameterized title or a template string has placeholders" do
      refute JavaScriptTests.declares_test?(~s|it("adds %s", () => {})|, "adds one")
      refute JavaScriptTests.declares_test?(~S|it("adds ${name}", () => {})|, "adds one")
      assert JavaScriptTests.declares_test?("it(`adds ${name}`, () => {})", "adds one")
    end

    test "a test is named after the describes it is in, parameterized ones too" do
      source = """
      describe.each(apps)("the %s Dockerfile", (app) => {
        describe("when a > b", () => {
          it("builds", () => {})
        })
      })
      """

      for name <- ["the api Dockerfile", "the api Dockerfile > builds", "the api Dockerfile > when a > b > builds", "the api Dockerfile › builds"],
          do: assert(JavaScriptTests.declares_test?(source, name), name)

      for name <- ["the api image > builds", "builds > the api Dockerfile", "the api Dockerfile > fails"], do: refute(JavaScriptTests.declares_test?(source, name), name)
    end
  end

  test "a test is named by its title, or by the title after its describes, as the runner prints it" do
    tests = JavaScriptTests.read(~s|describe("totals", () => { it("adds", () => {}); it("a > adds", () => {}) })|)
    assert [adds, nested] = tests

    for adapter <- [Vitest, Jest] do
      for name <- ["adds", "totals > adds", "sum › totals › adds"], do: assert(adapter.named_test(name, tests) == adds, name)
      for name <- ["a > adds", "totals > a > adds"], do: assert(adapter.named_test(name, tests) == nested, name)
      for name <- ["totals > subtracts", "readds", "totals"], do: assert(adapter.named_test(name, tests) == nil, name)
    end
  end

  test "a test is found by the full name of the runner's reports: its describes and its title, joined with spaces" do
    source = ~s|describe("/mcp (Postgres)", () => { it("adds", () => {}); it("a row adds", () => {}) })|

    for adapter <- [Vitest, Jest] do
      assert adapter.declared_test("/mcp (Postgres) adds", source) == %{name: "adds", line: 1}
      assert adapter.declared_test("/mcp (Postgres) a row adds", source) == %{name: "a row adds", line: 1}
      # Only after the describes the file has: a name that merely ends as a title does is another test's.
      for name <- ["the user adds", "/mcp (Postgres) readds", "/mcp (Postgres)"], do: assert(adapter.declared_test(name, source) == nil, name)
    end
  end

  test "a test whose title is made as the tests run is found by what the runner prints of it, and runs alone by that" do
    source = """
    describe("every reader's fixtures", () => {
      for (const slug of slugs) it(`${slug}: the same rows`, () => {})
      it.each(cases)("$name keeps %s rows", () => {})
      it(title, () => {})
    })
    """

    for adapter <- [Vitest, Jest] do
      for name <- ["calcadas (a): the same rows", "every reader's fixtures > calcadas (a): the same rows", "every reader's fixtures calcadas (a): the same rows"],
          do: assert(adapter.declared_test(name, source) == %{name: "calcadas (a): the same rows", line: 2}, name)

      assert adapter.declared_test("every reader's fixtures › bus keeps 3 rows", source) == %{name: "bus keeps 3 rows", line: 3}
      for name <- ["calcadas: other rows", "every reader's fixtures > calcadas"], do: assert(adapter.declared_test(name, source) == nil, name)
    end

    assert {:ok, %{arguments: ["a.test.ts", "--testNamePattern=(?:^| )(?:calcadas \\(a\\): the same rows)$"]}} =
             JavaScriptTests.pick(%{"run" => "vitest run"}, "a.test.ts", [JavaScriptTests.declared_test(source, "calcadas (a): the same rows")])
  end

  # MA-79: a memory test's name was refused, and the run ran the whole file, two minutes each time.
  test "a test a helper of another file declares is found by its name, and is not listed" do
    source = """
    describe.skipIf(!databaseUrl)("a ZIP's peak memory", () => {
      // memoryTest("in a comment", f)
      memoryTest(
        "zip_csv: entries of 30 MB, less than 64 MB above",
        async () => { expect("a value", why) },
      );
      log.info("said", "memoryTest(\\"in a string\\", f)");
    })
    describe("the timeouts", () => { it("are 60 s each", () => {}) })
    """

    assert JavaScriptTests.read(source) == [%{name: "are 60 s each", line: 9}]

    for adapter <- [Vitest, Jest] do
      for name <- ["zip_csv: entries of 30 MB, less than 64 MB above", "a ZIP's peak memory > zip_csv: entries of 30 MB, less than 64 MB above"],
          do: assert(adapter.declared_test(name, source) == %{name: "zip_csv: entries of 30 MB, less than 64 MB above", line: 3}, name)

      for name <- ["in a comment", "in a string", "said", "the ZIP > zip_csv: entries of 30 MB, less than 64 MB above", "zip_csv: other entries"],
          do: assert(adapter.declared_test(name, source) == nil, name)
    end
  end

  test "Vitest writes a JUnit report", %{workspace: workspace} do
    report = Path.join(workspace, "r.xml")
    assert Vitest.name() == "vitest"
    assert Vitest.report_arguments(%{report_path: report}) == ["--reporter=default", "--reporter=junit", "--outputFile=" <> report]

    File.write!(report, @vitest_report)
    assert {:ok, {%{passed: 1}, [], 2}} = Vitest.read_results(%{report_path: report})
  end

  test "Jest writes its own JSON report: failed tests, and a file that failed to run", %{workspace: workspace} do
    admin = Path.join(workspace, "admin")
    report = Path.join(workspace, "r.json")
    assert Jest.name() == "jest"
    assert Jest.report_arguments(%{report_path: report, files: []}) == ["--json", "--outputFile=" <> report]
    # Given test files, Jest takes them as paths: as patterns, one that matches nothing runs nothing.
    assert Jest.report_arguments(%{report_path: report, files: ["a[1].test.ts"]}) == ["--runTestsByPath", "--json", "--outputFile=" <> report]

    assert Jest.read_results(%{report_path: report, project_dir: admin}) == :none

    File.write!(
      report,
      Jason.encode!(%{
        "numPassedTests" => 1,
        "numFailedTests" => 2,
        "numPendingTests" => 1,
        "testResults" => [
          %{
            "name" => Path.join(admin, "src/sum.test.ts"),
            "status" => "failed",
            "startTime" => 1000,
            "endTime" => 1250,
            "assertionResults" => [
              %{"fullName" => "sum adds", "status" => "passed", "failureMessages" => []},
              %{"fullName" => "sum fails", "status" => "failed", "failureMessages" => ["Error: expect(received).toBe(expected)\n\nExpected: 4\nReceived: 3"], "location" => %{"line" => 5}},
              %{"fullName" => "sum other", "status" => "failed", "failureMessages" => ["Error: x\n    at src/other.test.ts:9:1"], "location" => nil}
            ]
          },
          %{"name" => Path.join(admin, "src/broken.test.ts"), "status" => "failed", "message" => "SyntaxError: Unexpected token", "assertionResults" => []}
        ]
      })
    )

    assert {:ok, {counts, [fails, other, broken], 250}} = Jest.read_results(%{report_path: report, project_dir: admin})
    assert counts == %{passed: 1, failed: 3, skipped: 1, excluded: 0}
    assert fails == %{test: "sum fails", file: "src/sum.test.ts", location: "src/sum.test.ts:5", lines: ["Error: expect(received).toBe(expected)", "Expected: 4", "Received: 3"]}
    assert other.location == "src/other.test.ts:9"
    assert broken == %{test: "src/broken.test.ts", file: "src/broken.test.ts", location: nil, lines: ["SyntaxError: Unexpected token"]}

    assert Jest.parse(%{"testResults" => []}, admin) == {%{passed: 0, failed: 0, skipped: 0, excluded: 0}, [], nil}
  end

  test "some tests of a file are one name pattern, whatever their describes; a computed title has none" do
    picked = %{select: [], tests: [%{name: "adds (1+1) a/b", line: 1}, %{name: "ends", line: 2}]}
    pattern = "--testNamePattern=(?:^| )(?:adds \\(1\\+1\\) a\\/b|ends)$"

    for adapter <- [Vitest, Jest] do
      assert {:ok, %{files: ["a.test.ts"], names: :none, arguments: [^pattern]}} = adapter.pick(%{"run" => "x {files}"}, "a.test.ts", picked)
      assert {:ok, %{arguments: ["a.test.ts", ^pattern]}} = adapter.pick(%{"run" => "x"}, "a.test.ts", picked)
      assert {:error, why} = adapter.pick(%{"run" => "x {files}"}, "a.test.ts", %{picked | tests: [%{name: "adds %i", line: 1, computed: true}]})
      assert why == ~s(the title of "adds %i" is made as the tests run, so it is several tests: name the one you want as the runner prints it)

      failed = fn name, tests -> adapter.failed_test(%{test: name, location: nil, lines: []}, "a.test.ts", tests) end
      assert %{name: "ends"} = failed.("a.test.ts.math > ends", picked.tests)
      assert %{name: "ends"} = failed.("math ends", picked.tests)
      assert failed.("math bends", picked.tests) == nil
      # Two titles end the name, or a computed one may: which failed is not told.
      assert failed.("math it ends", [%{name: "it ends", line: 3} | picked.tests]) == nil
      assert failed.("math ends", [%{name: "%s ends", line: 3, computed: true} | picked.tests]) == nil
    end
  end

  test "the tests a report says ran are named, skipped ones aside" do
    report = Path.join(System.tmp_dir!(), "tests-run-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm(report) end)
    File.write!(report, ~s(<testsuites><testcase classname="a" name="adds more"/><testcase name="ends"><skipped/></testcase><testcase name="x"><failure/></testcase></testsuites>))
    assert Vitest.tests_run(%{report_path: report}) == ["a.adds more", "x"]

    tests = for {name, status} <- [{"adds more", "passed"}, {"ends", "pending"}, {"x", "failed"}], do: %{"fullName" => name, "status" => status}
    File.write!(report, Jason.encode!(%{"testResults" => [%{"assertionResults" => tests}]}))
    assert Jest.tests_run(%{report_path: report}) == ["adds more", "x"]
    assert Vitest.tests_run(%{report_path: report <> "-none"}) == []
  end
end
