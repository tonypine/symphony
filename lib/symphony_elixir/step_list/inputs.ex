defmodule SymphonyElixir.StepList.Inputs do
  @moduledoc """
  What a machine step of the central list (`SymphonyElixir.StepList`) reads, as the repository's
  manifest states it: the step runner reuses a step's pass on a later head of the same run when none
  of the files changed since are among them (`SymphonyElixir.PhaseSteps`). A result belongs to its
  inputs: the same inputs never pay twice.

  The rule, one for every step:

    * Every step reads the shared inputs: the manifest itself (`.symphony/manifest.yml`), a lockfile
      anywhere (`lockfile_names/0`) and a tool versions file anywhere
      (`@tool_versions_files`). A change to one of them reads as a change to every step's inputs.
    * A box step reads what its box's entries read (`SymphonyElixir.StepList.manifest_entries/2`,
      on any host). An entry reads the files its globs name (`files`, `test_files`, `when`); every
      file directly in its `dir`, not in a folder of it, since a tool reads its configuration from
      where it runs (`.credo.exs`, `.formatter.exs`, `mix.exs`, `Package.swift`, a `Makefile`) and
      the manifest names no such file; and, unless the manifest states its scope (the `files` of a
      check whose command is given them, `{files}` or `{sources}`; a generated step's `when`),
      every file under its `dir` (the repository's root by default; all of it when the `dir` can't
      be read) that is no end-to-end scenario's file (`scenarios[].test_files`): a test runner reads
      the code its tests exercise, and a check run on the whole project (`mix format
      --check-formatted`, `mix compile`) what its tool's configuration names, which no glob names.
    * Files the toolchain ignores (`toolchain.ignore`) are no step's inputs.
    * The End-to-end tests step reads the paths that reach the scenarios it runs
      (`SymphonyElixir.StepList.e2e_scenarios/2`).
    * A step whose inputs no file states reads everything (`stated?/1`): the tests that failed last
      (its work is the last failures, which are not a file), Symphony's own steps that read the
      ticket's state (`findings`, `plan_checks`, `failed_check`), an agent step, and a step of
      `phases`.
  """

  alias SymphonyElixir.{ProjectFiles, RepoManifest, StepList}
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.StepList.Step

  @manifest_path ".symphony/manifest.yml"
  # Each package manager's files: the ones that say what a repository depends on, and the lockfiles it resolves them to.
  @package_managers [
    # npm, pnpm, yarn and bun
    %{
      manifests: ~w(package.json pnpm-workspace.yaml .npmrc .yarnrc .yarnrc.yml bunfig.toml),
      lockfiles: ~w(pnpm-lock.yaml package-lock.json yarn.lock bun.lockb bun.lock)
    },
    # Mix
    %{manifests: ~w(mix.exs), lockfiles: ~w(mix.lock)},
    # Swift Package Manager and CocoaPods
    %{manifests: ~w(Package.swift Podfile), lockfiles: ~w(Package.resolved Podfile.lock)},
    # Go
    %{manifests: ~w(go.mod go.work), lockfiles: ~w(go.sum)},
    # Cargo
    %{manifests: ~w(Cargo.toml), lockfiles: ~w(Cargo.lock)},
    # Bundler
    %{manifests: ~w(Gemfile), lockfiles: ~w(Gemfile.lock)},
    # pip, Poetry, uv and Pipenv
    %{manifests: ~w(pyproject.toml requirements.txt Pipfile), lockfiles: ~w(poetry.lock uv.lock Pipfile.lock)},
    # Composer
    %{manifests: ~w(composer.json), lockfiles: ~w(composer.lock)},
    # Gradle
    %{
      manifests: ~w(build.gradle build.gradle.kts settings.gradle settings.gradle.kts libs.versions.toml),
      lockfiles: ~w(gradle.lockfile)
    }
  ]
  @lockfile_names Enum.flat_map(@package_managers, & &1.lockfiles)
  @dependency_file_names Enum.flat_map(@package_managers, &(&1.manifests ++ &1.lockfiles))
  # The files that pin the versions of the tools a step runs with.
  @tool_versions_files ~w(mise.toml .mise.toml .tool-versions .xcode-version .nvmrc .node-version .python-version .ruby-version .java-version)

  @doc "The names of the package managers' lockfiles."
  @spec lockfile_names() :: [String.t()]
  def lockfile_names, do: @lockfile_names

  @doc """
  The ones of `files` (relative to the workspace) that the manifest's `install` commands read: each package
  manager's dependency manifests and lockfiles, anywhere, but those the toolchain ignores. The repository's
  manifest has no place to state what an install reads, so its package manager's own files stand for it.
  """
  @spec dependency_files(RepoManifest.t(), [String.t()]) :: [String.t()]
  def dependency_files(%RepoManifest{} = manifest, files),
    do: Enum.filter(files, &(Path.basename(&1) in @dependency_file_names and not matches?(&1, ignored(manifest))))

  @doc """
  Whether the manifest states what `step` reads, so that a change can be told to miss it: the
  End-to-end tests step, and a step bound to a box of the manifest other than the tests that failed
  last.
  """
  @spec stated?(Step.t()) :: boolean()
  def stated?(%Step{id: "e2e_tests"}), do: true
  def stated?(%Step{tier: :last_failures}), do: false
  def stated?(%Step{} = step), do: StepList.manifest_step?(step)

  @doc """
  Whether any of `files` (relative to the workspace) is an input of `step` in `manifest` (see the
  moduledoc). Always true for a step whose inputs are not stated (`stated?/1`).
  """
  @spec reads_any?(Step.t(), RepoManifest.t(), [String.t()]) :: boolean()
  def reads_any?(%Step{} = step, %RepoManifest{} = manifest, files) do
    files = Enum.reject(files, &matches?(&1, ignored(manifest)))

    cond do
      not stated?(step) -> true
      Enum.any?(files, &shared?/1) -> true
      step.id == "e2e_tests" -> StepList.e2e_scenarios(manifest, files) != []
      true -> box_reads_any?(step, manifest, files)
    end
  end

  defp ignored(%RepoManifest{toolchains: [%Toolchain{ignore: ignore} | _rest]}), do: ignore
  defp ignored(%RepoManifest{}), do: []

  @doc "Whether `file` (relative to the workspace) is an input every step reads: the manifest, a lockfile or a tool versions file."
  @spec shared?(String.t()) :: boolean()
  def shared?(file), do: file == @manifest_path or Path.basename(file) in @lockfile_names or Path.basename(file) in @tool_versions_files

  defp box_reads_any?(step, manifest, files) do
    suite_files = StepList.e2e_test_files(manifest)
    entries = StepList.manifest_entries(step, manifest)
    Enum.any?(files, fn file -> Enum.any?(entries, &entry_reads?(&1, step, file, suite_files)) end)
  end

  defp entry_reads?(entry, step, file, suite_files) do
    named = Enum.concat([entry["files"] || [], entry["test_files"] || [], entry["when"] || []])
    under_its_dir? = not scope_stated?(entry, step) and under_dir?(entry, file) and not matches?(file, suite_files)
    matches?(file, named) or in_dir_root?(entry, file) or under_its_dir?
  end

  # A generated step names its scope with `when`. A check names it with `files` only when its
  # command is given them (`{files}`, `{sources}`): a check run on the whole project
  # (`mix format --check-formatted`, `mix compile`) reads what its tool's own configuration says,
  # which its `files` only trigger.
  defp scope_stated?(entry, %Step{box: :generated}), do: is_map_key(entry, "when")

  defp scope_stated?(entry, %Step{box: box}) when box in [:fast, :types] do
    command = entry["check"] || entry["fix"]
    is_map_key(entry, "files") and (ProjectFiles.uses?(command, :files) or ProjectFiles.uses?(command, :sources))
  end

  defp scope_stated?(_entry, _step), do: false

  # A tool reads its configuration from the directory it runs in (`.credo.exs`, `mix.exs`,
  # `Package.swift`, a `Makefile`), which the manifest does not name: every file directly in an
  # entry's `dir` is one of its inputs.
  defp in_dir_root?(entry, file) do
    case ProjectFiles.command_dir(entry) do
      {:ok, dir} -> Path.dirname(file) == dir
      {:error, _unreadable} -> true
    end
  end

  defp under_dir?(entry, file) do
    case ProjectFiles.command_dir(entry) do
      {:ok, dir} -> ProjectFiles.under_dir([file], dir) != []
      {:error, _unreadable} -> true
    end
  end

  defp matches?(file, globs), do: Enum.any?(globs, &Selection.glob_match?(file, &1))
end
