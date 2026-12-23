defmodule SymphonyElixir.TestRunner.PythonUnittestTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.TestRunner
  alias SymphonyElixir.TestRunner.PythonUnittest

  defp read(source), do: PythonUnittest.tests_in("t/test_a.py", source)

  test "it lists the test methods of a file's classes of tests, and none of a helper, a string or a comment" do
    source = ~S'''
    """A module.

    class Told(unittest.TestCase):
        def test_in_a_string(self): pass
    """
    import unittest

    class Base(unittest.TestCase):
        """Shared."""
        def open(self):
            def test_inner(): pass

    class OneTests(Base):
        @unittest.skip("no")
        def test_adds(self):
            self.assertEqual(1, 1)  # def test_comment(self):
        async def test_waits(
            self,
        ): pass

    class TwoTests(case.IsolatedAsyncioTestCase, metaclass=M):
        class Inner:
            def test_of_a_helper(self): pass
        def test_ends(self): pass

    class Helper:
        def test_connection(self): pass

    def test_alone(): pass
    '''

    assert {:ok, %{select: ["t/test_a.py"], tests: tests} = read} = read(source)
    assert Enum.map(tests, &{&1.name, &1.line}) == [{"OneTests.test_adds", 15}, {"OneTests.test_waits", 17}, {"TwoTests.test_ends", 24}]
    refute Map.has_key?(read, :left_out)
    assert read("class A(unittest.TestCase):\n    def test_a(self): {\n") == :unknown
  end

  test "what it cannot be sure of is left out and said" do
    source = """
    class ATests(TestCase):
        def test_a(self): pass
        if sys.platform == "darwin":
            def test_mac(self): pass
    class BTests(ATests):
        def test_b(self): pass
    class CTests(BTests): pass
    class DTests(shared.Base):
        def test_d(self): pass
        def test_e(self): pass
    def load_tests(loader, tests, pattern): pass
    """

    assert {:ok, %{tests: tests, left_out: left_out}} = read(source)
    assert Enum.map(tests, & &1.name) == ["ATests.test_a", "BTests.test_b"]

    assert left_out == [
             "test_mac, which is inside a condition or another block",
             "the tests BTests inherits from ATests",
             "the tests CTests inherits from BTests",
             "the tests of DTests, whose base Base is declared in another file",
             "the tests its load_tests makes as they run"
           ]
  end

  test "a base beyond the framework's own may bring tests, which are said to be left out" do
    source = """
    class Plain:
        def open(self): pass
    class Shared:
        def test_shared(self): pass
    class ATests(Shared, unittest.TestCase):
        def test_a(self): pass
    class BTests(unittest.TestCase, helpers.Mixin, metaclass=M):
        def test_b(self): pass
    class CTests(Plain, unittest.TestCase):
        def test_c(self): pass
    class DTests(ATests): pass
    """

    assert {:ok, %{tests: tests, left_out: left_out}} = read(source)
    assert Enum.map(tests, & &1.name) == ["ATests.test_a", "BTests.test_b", "CTests.test_c"]
    assert left_out == ["the tests ATests inherits from Shared", "the tests BTests inherits from Mixin", "the tests DTests inherits from ATests"]
  end

  test "some tests of a file are its name and a pattern each, after a discover command alone" do
    picked = %{select: [], tests: [%{name: "ATests.test_a", line: 1}, %{name: "ATests.test_b", line: 2}]}
    run = "python3 -m unittest discover -s t -p 'test_*.py'"
    assert {:ok, %{template: ^run, arguments: ["-p", "test_a.py", "-k", "*.ATests.test_a", "-k", "*.ATests.test_b"]}} = PythonUnittest.pick(%{"run" => run}, "t/test_a.py", picked)
    assert {:error, why} = PythonUnittest.pick(%{"run" => "python3 -m unittest {files}"}, "t/test_a.py", picked)
    assert why =~ "no `unittest discover`"
  end

  test "its text is read: counts, each failure with its place, and a failure that is no test of the file's has no name" do
    results = fn output -> PythonUnittest.read_results(%{output: output, project_dir: "/w", files: []}) end

    output = """
    .FEs
    ======================================================================
    ERROR: setUpClass (test_b.BTests)
    ----------------------------------------------------------------------
    OSError: gone

    ======================================================================
    FAIL: test_a (test_a.ATests.test_a) (i=1)
    Says what it does.
    ----------------------------------------------------------------------
    Traceback (most recent call last):
      File "/w/t/test_a.py", line 4, in test_a
        helper()
      File "/w/t/helper.py", line 9, in helper
    AssertionError: 1 != 2

    ----------------------------------------------------------------------
    Ran 4 tests in 0.012s

    FAILED (failures=1, errors=1, skipped=1)
    """

    assert {:ok, {%{passed: 2, failed: 2, skipped: 1, excluded: 0}, [set_up, failure], 12}} = results.(output)
    assert %{test: "setUpClass (test_b.BTests)", location: nil, lines: ["OSError: gone"]} = set_up
    assert %{test: "test_a (test_a.ATests.test_a)", location: "t/helper.py:9"} = failure
    assert List.last(failure.lines) == "AssertionError: 1 != 2"

    assert {:ok, {%{passed: 1, failed: 0, skipped: 0}, [], 0}} = results.(".\nRan 1 test in 0.000s\n\nOK\n")
    assert results.("python3: No module named unittest\n") == :none
    # A line of `=` a test prints itself opens no failure.
    assert {:ok, {%{passed: 1, failed: 0}, [], 1}} = results.(String.duplicate("=", 70) <> "\na banner\n.\nRan 1 test in 0.001s\n\nOK\n")

    tests = [%{name: "ATests.test_a", line: 1}]
    failed = fn name, file -> PythonUnittest.failed_test(%{test: name, location: nil, lines: []}, file, tests) end
    assert %{name: "ATests.test_a"} = failed.("test_a (test_a.ATests.test_a)", "t/test_a.py")
    assert %{name: "ATests.test_a"} = failed.("test_a (test_a.ATests)", "t/test_a.py")
    assert failed.("test_a (test_b.ATests)", "t/test_a.py") == nil
    assert failed.("setUpClass (test_a.ATests)", "t/test_a.py") == nil
    assert failed.("made up", "t/test_a.py") == nil
    refute PythonUnittest.test_of?(%{test: "made up", location: nil, lines: []}, "t/test_a.py", %{select: :unknown, tests: []})
  end

  test "python itself runs the one test picked, of the one file" do
    workspace = Path.join(System.tmp_dir!(), "python-unittest-#{System.unique_integer([:positive])}")
    on_exit(fn -> File.rm_rf(workspace) end)
    File.mkdir_p!(Path.join(workspace, "t"))
    source = "import unittest\nclass ATests(unittest.TestCase):\n    def test_a(self): self.fail('no')\n    def test_ab(self): pass\n"
    for name <- ["test_a.py", "test_b.py"], do: File.write!(Path.join([workspace, "t", name]), source)
    runner = %{"name" => "py", "tool" => "unittest", "test_files" => ["t/*.py"], "run" => "#{python3()} -m unittest discover -s t -p 'test_*.py'"}
    toolchain = %Toolchain{host: :linux, tests: [runner]}
    {:ok, %{tests: [test_a | _more]}} = TestRunner.tests_in(toolchain, "t/test_a.py", workspace)

    assert {:ok, outcome} = TestRunner.run_picked(toolchain, [{"t/test_a.py", [test_a]}], workspace: workspace, host: :linux)
    assert %{counts: %{passed: 0, failed: 1, skipped: 0}, failures: [failure]} = outcome
    assert {"t/test_a.py", ^test_a} = TestRunner.failed_test(toolchain, failure, ["t/test_a.py", "t/test_b.py"], workspace)
  end

  # The command runs with the agent's PATH, which may not reach the python3 these tests found
  # (a run image with python from mise only): start the one found.
  defp python3, do: System.find_executable("python3") || "python3"
end
