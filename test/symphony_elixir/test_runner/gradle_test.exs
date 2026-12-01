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

  test "it knows a build's root and its modules' unit tests", %{root: root} do
    assert Gradle.name() == "Gradle"
    assert Gradle.project?(root)
    refute Gradle.project?(Path.join(root, "app"))
    assert Gradle.test_file?("app/src/test/kotlin/com/tonypine/cycle/ShiftTest.kt")
    refute Gradle.test_file?("app/src/main/kotlin/com/tonypine/cycle/Shift.kt")
  end

  test "one call runs each module's task, Android modules with testDebugUnitTest, each file as its class", %{root: root} do
    files = ["core/model/src/test/kotlin/com/tonypine/cycle/model/DayTest.kt", "app/src/test/kotlin/com/tonypine/cycle/ShiftTest.kt", "src/test/java/RootTest.java"]

    assert Gradle.command(files, %{project_dir: root}) == [
             "./gradlew",
             "--continue",
             ":app:testDebugUnitTest",
             "--rerun",
             "--tests",
             "com.tonypine.cycle.ShiftTest",
             ":core:model:test",
             "--rerun",
             "--tests",
             "com.tonypine.cycle.model.DayTest",
             ":test",
             "--rerun",
             "--tests",
             "RootTest"
           ]

    # A file it cannot read is named by its path under the test sources.
    assert Gradle.test_class(root, "app/src/test/kotlin/com/tonypine/cycle/GoneTest.kt") == "com.tonypine.cycle.GoneTest"
  end

  test "the results are the reports this run wrote in the module's task folder", %{root: root} do
    started_at = System.os_time(:second)
    write!(root, "app/build/test-results/testDebugUnitTest/TEST-com.tonypine.cycle.ShiftTest.xml", @report)
    old = write!(root, "app/build/test-results/testDebugUnitTest/TEST-com.tonypine.cycle.OldTest.xml", @report)
    File.touch!(old, started_at - 100)

    finished = %{project_dir: root, files: ["app/src/test/kotlin/com/tonypine/cycle/ShiftTest.kt"], started_at: started_at}
    assert {:ok, {%{passed: 1, failed: 0}, [], 10}} = Gradle.read_results(finished)
    assert Gradle.read_results(%{finished | started_at: started_at + 100}) == :none
  end
end
