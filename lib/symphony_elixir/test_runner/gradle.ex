defmodule SymphonyElixir.TestRunner.Gradle do
  @moduledoc """
  The `SymphonyElixir.TestRunner.Adapter` of a Gradle build (`tool: gradle`), one module or many.
  A test file's name (`{test_names}`, for `--tests`) is its class: the `package` line of the file
  plus the file's name.

  The results are the JUnit XML of `<module>/build/test-results/<task>/`, only the files this run
  wrote. A file's module is the nearest directory above it holding `build.gradle(.kts)`; a module
  whose build file applies an Android plugin (`com.android.application` or
  `com.android.library`, or a plugin block naming `android`, as a convention plugin such as
  `cycle.android.library` does) writes its unit tests' results under `testDebugUnitTest`, any other
  under `test`.
  """

  @behaviour SymphonyElixir.TestRunner.Adapter

  alias SymphonyElixir.TestRunner.JUnitReport

  @test_source ~r{(?:^|/)src/test/(?:kotlin|java)/(.+)\.(?:kt|java)$}
  @build_files ["build.gradle.kts", "build.gradle"]

  @impl true
  def name, do: "gradle"

  @impl true
  def test_names(files, project_dir), do: files |> Enum.map(&test_class(project_dir, &1)) |> Enum.uniq()

  @impl true
  def read_results(%{project_dir: project_dir, files: files, started_at: started_at}) do
    files
    |> Enum.map(&module_dir(project_dir, &1))
    |> Enum.uniq()
    |> Enum.flat_map(fn module -> Path.wildcard(Path.join([project_dir, module, "build", "test-results", test_task(project_dir, module), "*.xml"])) end)
    |> Enum.filter(&written_since?(&1, started_at))
    |> JUnitReport.read_files()
  end

  @doc "The class `--tests` names for the test file `path`: its `package` line plus its name, else the directories under `src/test/<language>/` (the file's name alone outside them)."
  @spec test_class(Path.t(), String.t()) :: String.t()
  def test_class(project_dir, path) do
    relative =
      case Regex.run(@test_source, path, capture: :all_but_first) do
        [relative] -> relative
        nil -> Path.rootname(Path.basename(path))
      end

    name = Path.basename(relative)

    case project_dir |> Path.join(path) |> File.read() |> package() do
      nil -> String.replace(relative, "/", ".")
      package -> package <> "." <> name
    end
  end

  defp package({:ok, source}) do
    case Regex.run(~r/^\s*package\s+([\w.]+)/m, source, capture: :all_but_first) do
      [package] -> package
      nil -> nil
    end
  end

  defp package({:error, _reason}), do: nil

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
