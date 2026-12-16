defmodule SymphonyElixir.TestRunner.Gradle do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of a Gradle build (`tool: gradle`), one module or many.
  A test file's names (`{test_names}`, for `--tests`) are the classes of tests it declares
  (`SymphonyElixir.TestRunner.JvmTests`).

  The results are the JUnit XML of `<module>/build/test-results/<task>/`, only the files this run
  wrote. A file's module is the nearest directory above it holding `build.gradle(.kts)`; a module
  whose build file applies an Android plugin (`com.android.application` or
  `com.android.library`, or a plugin block naming `android`, as a convention plugin such as
  `cycle.android.library` does) writes its unit tests' results under `testDebugUnitTest`, any other
  under `test`.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.{Adapter, JUnitReport, JvmTests}

  @build_files ["build.gradle.kts", "build.gradle"]

  @impl true
  def name, do: "gradle"

  @impl true
  def test_commands, do: ["gradle test"]

  @impl true
  def tests_in(file, source), do: JvmTests.read(file, source)

  @impl true
  def pick(entry, file, %{select: classes, tests: tests}) do
    filters =
      for %{name: name} <- tests, [class, test] = String.split(name, ".", parts: 2) do
        Enum.find(classes, &(List.last(String.split(&1, ".")) == class)) <> "." <> test
      end

    {:ok, Adapter.pick_by_filter(entry, file, filters, Enum.flat_map(filters, &["--tests", &1]))}
  end

  # `<package>.<class>.<test>`, with `()` or a run's `[1]` after it.
  @impl true
  def failed_test(%{test: failed}, _file, tests) do
    named = failed |> String.replace(~r/(?:\([^()]*\))?(?:\[[^\[\]]*\])?$/, "") |> String.split(".") |> Enum.take(-2) |> Enum.join(".")
    Enum.find(tests, &(&1.name == named))
  end

  # By its class: one may inherit its tests from a class of another test file.
  @impl true
  def test_of?(%{test: failed}, _file, %{select: [_ | _] = classes}), do: Enum.any?(classes, &String.starts_with?(failed, [&1 <> ".", &1 <> "$"]))
  def test_of?(_failure, _file, _unread), do: false

  @impl true
  def read_results(%{project_dir: project_dir, files: files, started_at: started_at}) do
    files
    |> Enum.map(&module_dir(project_dir, &1))
    |> Enum.uniq()
    |> Enum.flat_map(&reports(project_dir, &1, started_at))
    |> JUnitReport.read_files()
  end

  # A module that fails ends the build before the next one's tests: only a class with a report ran.
  @impl true
  def reached(%{project_dir: project_dir, started_at: started_at}, file) do
    classes =
      with {:ok, source} <- File.read(Path.join(project_dir, file)), {:ok, %{select: [_ | _] = classes}} <- tests_in(file, source), do: classes, else: (_unread -> [])

    reported = project_dir |> reports(module_dir(project_dir, file), started_at) |> JUnitReport.tests_reported()
    %{file?: false, tests: Enum.filter(reported, fn test -> Enum.any?(classes, &String.starts_with?(test, &1 <> ".")) end)}
  end

  defp reports(project_dir, module, started_at) do
    [project_dir, module, "build", "test-results", test_task(project_dir, module), "*.xml"] |> Path.join() |> Path.wildcard() |> Enum.filter(&written_since?(&1, started_at))
  end

  # The nearest directory above `path`, up to the build's root, holding a build file: "" for the root.
  defp module_dir(project_dir, path) do
    path
    |> Path.dirname()
    |> Stream.iterate(&Path.dirname/1)
    |> Enum.find(".", fn dir -> dir == "." or build_file(project_dir, dir) != nil end)
    |> then(&if(&1 == ".", do: "", else: &1))
  end

  defp build_file(project_dir, module), do: Enum.find_value(@build_files, &(File.regular?(Path.join([project_dir, module, &1])) && Path.join([project_dir, module, &1])))

  defp test_task(project_dir, module), do: if(android_module?(project_dir, module), do: "testDebugUnitTest", else: "test")

  defp android_module?(project_dir, module) do
    case build_file(project_dir, module) do
      nil ->
        false

      path ->
        source = File.read!(path)
        plugins = Regex.run(~r/plugins\s*\{[^}]*\}/s, source) || [""]
        String.contains?(source, ["com.android.application", "com.android.library"]) or String.contains?(String.downcase(hd(plugins)), "android")
    end
  end

  defp written_since?(path, started_at), do: match?({:ok, %{mtime: mtime}} when mtime >= started_at, File.stat(path, time: :posix))
end
