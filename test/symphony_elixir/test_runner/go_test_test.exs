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
    dir = Path.join(System.tmp_dir!(), "go-#{System.unique_integer([:positive])}")
    File.mkdir_p!(Path.join(dir, "internal/foo"))
    File.write!(Path.join(dir, "internal/foo/foo_test.go"), "func TestA(t *testing.T) {}\nfunc helper() {}\nfunc TestB(t *testing.T) {}\n")
    File.write!(Path.join(dir, "root_test.go"), "func TestRoot(t *testing.T) {}\nfunc TestA(t *testing.T) {}\n")

    assert GoTest.name() == "go"
    assert GoTest.report_arguments(%{}) == ["-json"]
    assert GoTest.test_functions(dir, "missing_test.go") == []
    assert GoTest.test_names(["internal/foo/foo_test.go", "root_test.go"], dir) == ["TestA", "TestB", "TestRoot"]
  end

  test "it reads go test -json: top-level tests count, a package that did not build is a failure" do
    assert {:ok, {counts, [a, bar], 250}} = GoTest.read_results(%{output: @events})
    assert counts == %{passed: 1, failed: 2, skipped: 1, excluded: 0}
    assert a == %{test: "hub/internal/foo.TestA", location: "foo_test.go:12", lines: ["a log line", "foo_test.go:12: got 1, want 2"]}
    assert bar == %{test: "hub/internal/bar (did not build)", location: "internal/bar/bar_test.go:5", lines: ["internal/bar/bar_test.go:5:2: undefined: Thing"]}

    assert GoTest.parse(~s({"Action":"pass","Package":"p","Test":"TestA"})) == {%{passed: 1, failed: 0, skipped: 0, excluded: 0}, [], nil}
    assert GoTest.read_results(%{output: "# hub\n./x.go:1: syntax error\n"}) == :none
  end
end
