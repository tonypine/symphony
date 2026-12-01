defmodule SymphonyElixir.StaticChecks.Gradle do
  @moduledoc """
  The `SymphonyElixir.StaticChecks.Adapter` of a Gradle build (`settings.gradle(.kts)` and `gradlew`,
  as `SymphonyElixir.TestRunner.Gradle` knows it). It has something to run only when a Kotlin file
  changed and a build file names ktlint: the root's `build.gradle(.kts)` or `settings.gradle(.kts)`,
  its version catalog (`gradle/libs.versions.toml`), or the `build.gradle(.kts)` of a changed
  file's module. Then its fixer is `./gradlew ktlintFormat`, which has no check variant, and its
  check is `./gradlew ktlintCheck`. Both are the build's own tasks, so they cover the build, not
  only the changed files.
  """

  @behaviour SymphonyElixir.StaticChecks.Adapter

  alias SymphonyElixir.StaticChecks.Adapter
  alias SymphonyElixir.TestRunner

  @build_files ["build.gradle.kts", "build.gradle"]
  @root_files @build_files ++ ["settings.gradle.kts", "settings.gradle", "gradle/libs.versions.toml"]
  @violation ~r/^(\S+\.kts?):(\d+):\d+:? (.+)$/

  @impl true
  def name, do: "Gradle"

  @impl true
  def project?(dir), do: TestRunner.Gradle.project?(dir)

  @impl true
  def fixers(files, setup) do
    if ktlint?(files, setup), do: [%{name: "ktlintFormat", command: ["./gradlew", "ktlintFormat"], parse: &Adapter.located(&1, @violation)}], else: []
  end

  @impl true
  def checks(files, setup) do
    if ktlint?(files, setup), do: [%{name: "ktlintCheck", command: ["./gradlew", "ktlintCheck"], parse: &Adapter.located(&1, @violation)}], else: []
  end

  defp ktlint?(files, %{project_dir: project_dir}) do
    kotlin = Adapter.with_extension(files, [".kt", ".kts"])
    module_files = for file <- kotlin, dir <- module_dirs(file), build_file <- @build_files, do: Path.join(dir, build_file)

    kotlin != [] and Enum.any?(Enum.uniq(@root_files ++ module_files), &names_ktlint?(Path.join(project_dir, &1)))
  end

  # The directories from a file's own up to, not including, the build's root.
  defp module_dirs(file), do: file |> Path.dirname() |> Stream.iterate(&Path.dirname/1) |> Enum.take_while(&(&1 != "."))

  defp names_ktlint?(path) do
    case File.read(path) do
      {:ok, text} -> text =~ "ktlint"
      {:error, _reason} -> false
    end
  end
end
