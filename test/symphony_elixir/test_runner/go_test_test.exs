defmodule SymphonyElixir.TestRunner.GoTestTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.GoTest

  @events """
  {"Action":"start","Package":"hub/internal/foo"}
  {"Action":"run","Package":"hub/internal/foo","Test":"TestA"}
  {"Action":"output","Package":"hub/internal/foo","Test":"TestA","Output":"=== RUN   TestA\\n"}
  {"Action":"output","Package":"hub/internal/foo","Test":"TestA","Output":"    a log line\\n"}
  {"Action":"output","Package":"hub/internal/foo","Test":"TestA","Output":"    foo_test.go:12: got 1, want 2\\n"}
  {"Action":"output","Package":"hub/internal/foo","Test":"TestA","Output":"--- FAIL: TestA (0.00s)\\n"}
  {"Action":"fail","Package":"hub/internal/foo","Test":"TestA","Elapsed":0}
  {"Action":"pass","Package":"hub/internal/foo","Test":"TestB/sub","Elapsed":0}
  {"Action":"pass","Package":"hub/internal/foo","Test":"TestB","Elapsed":0}
  {"Action":"skip","Package":"hub/internal/foo","Test":"TestC","Elapsed":0}
  {"Action":"output","Package":"hub/internal/foo","Output":"FAIL\\n"}
  {"Action":"fail","Package":"hub/internal/foo","Elapsed":0.25}
  {"ImportPath":"hub/internal/bar [hub/internal/bar.test]","Action":"build-output","Output":"internal/bar/bar_test.go:5:2: undefined: Thing\\n"}
  {"Action":"fail","Package":"hub/internal/bar","Elapsed":0,"FailedBuild":"hub/internal/bar [hub/internal/bar.test]"}
  not json
  """

  test "a test file's names are the test functions it declares, and the command reports as JSON" do
    source = """
    package foo

    // func TestInAComment(t *testing.T) {}
    var sample = `
    func TestInAString(t *testing.T) {}
    ` + "/*" + string('"')

    func TestMain(m *testing.M) {}
    func TestA(t *testing.T) { t.Run("sub", func(t *testing.T) {}) }
    func Testify(t *testing.T) {}
    func helper() {}
    func FuzzB(f *testing.F) {}
    func BenchmarkC(b *testing.B) {}
    func ExampleD() {
    \tfmt.Println("d")
    \t// Output: d
    }
    """

    assert GoTest.name() == "go"
    assert GoTest.report_arguments(%{}) == ["-json"]

    assert {:ok, %{select: ["TestA", "FuzzB", "ExampleD"], tests: tests}} = GoTest.tests_in("foo_test.go", source)
    assert Enum.map(tests, &{&1.name, &1.line}) == [{"TestA", 9}, {"FuzzB", 12}, {"BenchmarkC", 13}, {"ExampleD", 14}]

    # A quote of one character, escaped.
    assert {:ok, %{select: ["TestA"]}} = GoTest.tests_in("a_test.go", "func TestA(t *testing.T) { _ = []rune{'\\'', '\"', '\\\\'} }\n")
    # `go test` runs no benchmark, nor an example with no output to check.
    assert {:ok, %{select: [], tests: [_benchmark, _example]}} = GoTest.tests_in("c_test.go", "func BenchmarkC(b *testing.B) {}\nfunc ExampleD() {}\n")
    assert GoTest.tests_in("helper_test.go", "package foo\n\nfunc helper() {}\n") == {:ok, %{select: [], tests: []}}
    # A suite's methods are run by a function of another file; a file that does not parse may hold anything.
    assert {:ok, %{select: :unknown, tests: [%{name: "TestSuite"}], left_out: [left_out]}} = GoTest.tests_in("suite_test.go", "func (s *Suite) TestA() {}\nfunc TestSuite(t *testing.T) {}\n")
    assert left_out =~ "the test methods of its suite"
    assert GoTest.tests_in("broken_test.go", "func TestA(t *testing.T) {\n") == :unknown
  end

  test "some tests of a file are one -run, never a benchmark, and a failure is one of them by its package's folder" do
    picked = %{select: [], tests: [%{name: "TestA", line: 1}, %{name: "FuzzB", line: 2}]}
    assert {:ok, %{names: ["TestA", "FuzzB"], arguments: []}} = GoTest.pick(%{"run" => "go test ./... -run ^({test_names/|})$"}, "x/a_test.go", picked)
    assert {:ok, %{names: :none, arguments: ["-run", "^(TestA|FuzzB)$"]}} = GoTest.pick(%{"run" => "go test ./..."}, "x/a_test.go", picked)
    assert {:error, "`go test -run` runs no benchmark (BenchmarkC)"} = GoTest.pick(%{"run" => "go test"}, "a_test.go", %{select: [], tests: [%{name: "BenchmarkC", line: 1}]})

    failed = fn name, file -> GoTest.failed_test(%{test: name, location: nil, lines: []}, file, picked.tests) end
    assert %{name: "TestA"} = failed.("example.com/m/x.TestA", "x/a_test.go")
    assert %{name: "TestA"} = failed.("example.com/m.TestA", "a_test.go")
    assert failed.("example.com/m/y.TestA", "x/a_test.go") == nil
  end

  test "a file Go does not build on the machine, by its name or its build line, has no source there" do
    mac = %{os: "darwin", architecture: "arm64"}
    built = fn file, source -> GoTest.built_source(file, source, mac) end

    for file <- ~w(a_windows_test.go dir/a_linux_test.go a_amd64_test.go a_windows_arm64_test.go a_darwin_amd64_test.go), do: assert(built.(file, "package a") == nil, file)
    for file <- ~w(windows_test.go a_test.go a_darwin_test.go a_darwin_arm64_test.go a_arm64_test.go), do: assert(built.(file, "package a") == "package a", file)

    for line <- ["windows", "!darwin", "linux || windows", "(linux && amd64) || !unix", "darwin && !arm64", "ignore", "!(darwin || linux)"],
        do: assert(built.("a_test.go", "// a comment\n\n//go:build #{line}\n\npackage a") == nil, line)

    for line <- ["darwin", "unix", "!windows", "darwin || integration"], do: assert(built.("a_test.go", "//go:build #{line}\npackage a") =~ "package a", line)

    # A tag the command may set, or a line Symphony cannot read: not known.
    for line <- ["integration", "!integration", "integration && darwin", "linux || integration", "go1.22", "(darwin", "darwin darwin", "!"],
        do: assert(built.("a_test.go", "//go:build #{line}\npackage a") == :unknown, line)

    assert built.("a_test.go", "package a\n//go:build windows\n")
  end

  test "it reads go test -json: top-level tests count, a package that did not build is a failure" do
    assert {:ok, {counts, [a, bar], 250}} = GoTest.read_results(%{output: @events, project_dir: "/none", files: []})
    assert counts == %{passed: 1, failed: 2, skipped: 1, excluded: 0}
    assert a == %{test: "hub/internal/foo.TestA", location: "foo_test.go:12", lines: ["a log line", "foo_test.go:12: got 1, want 2"]}
    assert bar == %{test: "hub/internal/bar (did not build)", location: "internal/bar/bar_test.go:5", lines: ["internal/bar/bar_test.go:5:2: undefined: Thing"]}

    assert GoTest.parse(~s({"Action":"pass","Package":"p","Test":"TestA"})) == {%{passed: 1, failed: 0, skipped: 0, excluded: 0}, [], nil}
    assert GoTest.read_results(%{output: "# hub\n./x.go:1: syntax error\n", project_dir: "/none", files: []}) == :none
  end

  @tag :tmp_dir
  test "a skipped test is named with the file and line of its t.Skip, in its package's folder, when every skip is placed", %{tmp_dir: project_dir} do
    File.write!(Path.join(project_dir, "go.mod"), "module example.com/agent\n\ngo 1.26\n")

    output = """
    {"Action":"run","Package":"example.com/agent/internal/docker","Test":"TestOrphan"}
    {"Action":"output","Package":"example.com/agent/internal/docker","Test":"TestOrphan","Output":"=== RUN   TestOrphan\\n"}
    {"Action":"output","Package":"example.com/agent/internal/docker","Test":"TestOrphan","Output":"    detached_test.go:83: needs macOS\\n"}
    {"Action":"skip","Package":"example.com/agent/internal/docker","Test":"TestOrphan","Elapsed":0}
    {"Action":"output","Package":"example.com/agent","Test":"TestRoot","Output":"    root_test.go:7: no network\\n"}
    {"Action":"skip","Package":"example.com/agent","Test":"TestRoot","Elapsed":0}
    {"Action":"skip","Package":"example.com/agent","Test":"TestRoot/case","Elapsed":0}
    {"Action":"skip","Package":"example.com/agent","Test":"TestSilent","Elapsed":0}
    {"Action":"output","Package":"other.org/lib","Test":"TestElsewhere","Output":"    lib_test.go:3: skip\\n"}
    {"Action":"skip","Package":"other.org/lib","Test":"TestElsewhere","Elapsed":0}
    {"Action":"pass","Package":"example.com/agent/internal/docker","Test":"TestCreate","Elapsed":0}
    """

    # A skip with no line of its own (t.SkipNow), or of a package outside the module, could be
    # any file's: none is named.
    assert GoTest.tests_not_run(output, project_dir) == []

    placed = output |> String.split("\n") |> Enum.reject(&(&1 =~ "TestSilent" or &1 =~ "other.org")) |> Enum.join("\n")

    assert GoTest.tests_not_run(placed, project_dir) == [
             %{file: "internal/docker/detached_test.go", line: 83, name: "TestOrphan"},
             %{file: "root_test.go", line: 7, name: "TestRoot"}
           ]

    assert GoTest.tests_not_run(output, Path.join(project_dir, "no-module")) == []
  end
end
