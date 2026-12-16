defmodule SymphonyElixir.TestRunner.GradleTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.TestRunner.Gradle

  @report """
  <testsuite name="com.tonypine.cycle.ShiftTest">
    <testcase name="adds()" classname="com.tonypine.cycle.ShiftTest" time="0.01"/>
  </testsuite>
  """

  # A multi-module build shaped like cycle's: an Android app module, a plain Kotlin one, and tests
  # at the root, which has no build file of its own.
  setup do
    root = Path.join(System.tmp_dir!(), "gradle-#{System.unique_integer([:positive])}")

    files = %{
      "gradlew" => "",
      "settings.gradle.kts" => "",
      "app/build.gradle.kts" => "plugins {\n    alias(libs.plugins.cycle.android.application)\n}\n",
      "core/model/build.gradle.kts" => "plugins {\n    alias(libs.plugins.cycle.jvm.library)\n}\n",
      "app/src/test/kotlin/com/tonypine/cycle/ShiftTest.kt" => "package com.tonypine.cycle\n\nclass ShiftTest\n",
      "core/model/src/test/kotlin/com/tonypine/cycle/model/DayTest.kt" => "class DayTest\n",
      "src/test/java/RootTest.java" => "class RootTest {}\n"
    }

    for {path, text} <- files, do: write!(root, path, text)
    %{root: root}
  end

  defp write!(root, path, text) do
    path = Path.join(root, path)
    File.mkdir_p!(Path.dirname(path))
    File.write!(path, text)
    path
  end

  test "a file's names are its classes of tests, of Kotlin or Java, whatever the file is named" do
    assert Gradle.name() == "gradle"

    kotlin = """
    package com.tonypine.cycle

    // class CommentedTest { @Test fun a() {} }
    @RunWith(AndroidJUnit4::class)
    class ShiftTest(private val scale: Float) {
        private val text = "${if (true) "}" else "{"} @Test"
        private val quote = '"'
        @get:Rule val rule = rule()

        @Test
        fun adds() { listOf(1).map { it + 1 } }

        @Test(timeout = 5)
        fun `é subtracts, and says "why"`() {}

        fun helper() {}
    }

    class MoreShifts {
        @ParameterizedTest @ValueSource(ints = [1])
        fun every(value: Int) {}
    }

    private class FakeClock : Clock
    """

    assert Gradle.tests_in("src/test/kotlin/Shifts.kt", String.replace(kotlin, "private class FakeClock : Clock\n", "private class FakeClock\n")) ==
             {:ok,
              %{
                select: ["com.tonypine.cycle.ShiftTest", "com.tonypine.cycle.MoreShifts"],
                tests: [
                  %{name: "ShiftTest.adds", line: 11},
                  %{name: ~s(ShiftTest.é subtracts, and says "why"), line: 14},
                  %{name: "MoreShifts.every", line: 21}
                ]
              }}

    # Any class that extends another may have its tests from it.
    assert {:ok, %{select: ["com.tonypine.cycle.ShiftTest", "com.tonypine.cycle.MoreShifts", "com.tonypine.cycle.FakeClock"], tests: [_adds, _subtracts, _every], left_out: [left_out]}} =
             Gradle.tests_in("src/test/kotlin/Shifts.kt", kotlin)

    assert left_out == "any tests FakeClock inherits from what it extends or implements"

    java = "class RootTest {\n  @Test\n  public void adds() { int[] a = {1}; }\n}\n"
    assert Gradle.tests_in("src/test/java/RootTest.java", java) == {:ok, %{select: ["RootTest"], tests: [%{name: "RootTest.adds", line: 3}]}}

    assert Gradle.tests_in("src/test/kotlin/Doubles.kt", "package a\n\nobject Doubles {\n  fun clock() = 1\n}\n") == {:ok, %{select: [], tests: []}}
  end

  test "a class that extends another keeps its own tests listed; a file of such classes alone has no sure filter" do
    for source <- ["class ATest : BaseTest() { @Test fun a() {} }", "class ATest extends Base { @Test void a() {} }", "class ATest implements Base { @Test void a() {} }"],
        do:
          assert({:ok, %{select: ["ATest"], tests: [%{name: "ATest.a"}], left_out: ["any tests ATest inherits from what it extends or implements"]}} = Gradle.tests_in("src/test/kotlin/A.kt", source))

    assert {:ok, %{select: :unknown, tests: []}} = Gradle.tests_in("src/test/kotlin/ATest.kt", "class ATest : BaseTest()\n")
  end

  test "some tests of a file are a --tests each by their class's full name, and a failure is one of them" do
    picked = %{select: ["com.a.ATest", "com.a.BTest"], tests: [%{name: "BTest.adds two", line: 1}]}
    assert {:ok, %{names: ["com.a.BTest.adds two"], arguments: []}} = Gradle.pick(%{"run" => "./gradlew test {test_names:--tests %}"}, "src/A.kt", picked)
    assert {:ok, %{names: :none, arguments: ["--tests", "com.a.BTest.adds two"]}} = Gradle.pick(%{"run" => "./gradlew test"}, "src/A.kt", picked)

    for name <- ["com.a.BTest.adds two", "com.a.BTest.adds two()", "com.a.BTest.adds two(int)[1]"],
        do: assert(%{name: "BTest.adds two"} = Gradle.failed_test(%{test: name, location: nil, lines: []}, "src/A.kt", picked.tests))

    assert Gradle.failed_test(%{test: "com.a.CTest.adds two", location: nil, lines: []}, "src/A.kt", picked.tests) == nil
  end

  test "a file whose tests cannot be read is unknown" do
    for {why, source} <- [
          nested: "class ATest { @Nested inner class BTest { @Test fun a() {} } }",
          outside: "@Test fun a() {}",
          another_kind: "class ATest { @Test fun a() {}\n @TestFactory Stream<Test> b() {} }",
          two_on_one: "class ATest { @SmallTest @Test fun a() {} }",
          no_test: "class ATest { fun a() {} }",
          unclosed: "class ATest { @Test fun a() {}"
        ],
        do: assert(Gradle.tests_in("src/test/kotlin/A.kt", source) == :unknown, to_string(why))

    assert Gradle.tests_in("src/test/kotlin/ATest.kt", "val a = 1\n") == :unknown
  end

  test "the results are the reports this run wrote in the module's task folder", %{root: root} do
    started_at = System.os_time(:second)
    write!(root, "app/build/test-results/testDebugUnitTest/TEST-com.tonypine.cycle.ShiftTest.xml", @report)
    old = write!(root, "app/build/test-results/testDebugUnitTest/TEST-com.tonypine.cycle.OldTest.xml", @report)
    File.touch!(old, started_at - 100)

    finished = %{project_dir: root, files: ["app/src/test/kotlin/com/tonypine/cycle/ShiftTest.kt"], started_at: started_at}
    assert {:ok, {%{passed: 1, failed: 0}, [], 10}} = Gradle.read_results(finished)
    assert Gradle.read_results(%{finished | started_at: started_at + 100}) == :none

    # A file under no module's build file is the root project's, whose task with no build file is the plain `test`.
    write!(root, "build/test-results/test/TEST-RootTest.xml", @report)
    assert {:ok, {%{passed: 1}, [], 10}} = Gradle.read_results(%{finished | files: ["src/test/java/RootTest.java"]})
  end
end
