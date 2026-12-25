defmodule SymphonyElixir.StepList.InputsTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.{RepoManifest, StepList}
  alias SymphonyElixir.RepoManifest.{Part, Scenario, Toolchain}
  alias SymphonyElixir.StepList.Inputs

  @suite %Scenario{id: "app-home", covers: ["app"], tool: "xcuitest", run: "xcodebuild test", dir: "app", test_files: ["app/UITests/**"]}
  @app %Part{id: "app", kind: :client, platforms: [:macos], paths: ["app"]}
  @manifest %RepoManifest{
    version: 7,
    parts: [@app],
    scenarios: [@suite],
    toolchains: [
      %Toolchain{
        host: :linux,
        ignore: ["_build/**"],
        install: [%{"run" => "mise install", "source" => "s"}],
        format: [%{"name" => "mix format", "check" => "mix format {files}", "files" => ["lib/**/*.ex"], "cost" => "fast", "tool" => "mix-format", "source" => "s"}],
        lint: [%{"name" => "everything", "check" => "lint-all", "cost" => "fast", "dir" => "tools", "tool" => "other", "source" => "s"}],
        types: [%{"name" => "per module", "check" => "check", "dir" => "{module_dir}", "cost" => "fast", "tool" => "other", "source" => "s"}],
        generated: [%{"name" => "schema", "run" => "make schema", "when" => ["schema/**"], "source" => "s"}],
        tests: [
          %{"name" => "unit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "related" => "mix test", "tool" => "exunit", "source" => "s"},
          %{"name" => "app", "test_files" => ["app/Tests/**"], "run" => "swift test", "dir" => "app", "when" => ["fixtures/**"], "tool" => "swift", "source" => "s"}
        ],
        wider: [%{"run" => "scripts/all.sh", "when" => ["lib/core/**"], "source" => "s"}]
      }
    ]
  }

  defp step(id, manifest \\ @manifest), do: :implementation |> StepList.steps(manifest) |> Enum.find(&(&1.id == id))

  defp reads?(id, files, manifest \\ @manifest), do: Inputs.reads_any?(step(id, manifest), manifest, files)

  test "an install reads every package manager's manifests and lockfiles, anywhere, but those the toolchain ignores" do
    read = ~w(package.json apps/api/package.json pnpm-lock.yaml mix.exs mix.lock macos/Package.swift macos/Package.resolved host_agent/go.mod host_agent/go.sum)
    assert Inputs.dependency_files(@manifest, read ++ ~w(lib/package.ex docs/mix.exs.md _build/deps/mix.exs mise.toml)) == read
    assert Inputs.lockfile_names() -- Inputs.dependency_files(@manifest, Inputs.lockfile_names()) == []
  end

  test "the manifest states the inputs of its box steps and of the end-to-end tests, never of the last failures or Symphony's own steps" do
    assert Inputs.stated?(step("fast_checks"))
    assert Inputs.stated?(step("tests_related"))
    assert Inputs.stated?(step("e2e_tests"))
    refute Inputs.stated?(step("tests_last_failures"))
    refute Inputs.stated?(step("plan_checks"))
    refute Inputs.stated?(step("code"))

    # A step whose inputs are not stated reads every change.
    assert reads?("tests_last_failures", ["docs/notes.md"])
    assert reads?("plan_checks", [])
  end

  test "the manifest, a lockfile or a tool versions file anywhere is an input of every step" do
    for file <- [".symphony/manifest.yml", "mix.lock", "app/Package.resolved", "mise.toml", ".xcode-version"],
        id <- ["fast_checks", "build", "tests_changed", "e2e_tests"],
        do: assert(reads?(id, [file]), "#{file} should be an input of #{id}")
  end

  test "a check run on the whole project reads its whole dir: its files only trigger it" do
    format = %{"check" => "mix format --check-formatted", "files" => ["lib/**/*.ex"], "cost" => "fast", "source" => "s"}
    whole = put_in(@manifest.toolchains, [%{hd(@manifest.toolchains) | format: [format]}])
    assert reads?("fast_checks", ["test/support/helper.ex"], whole)
    refute reads?("fast_checks", ["test/support/helper.ex"])
    refute reads?("fast_checks", ["app/UITests/HomeTests.swift"], whole)
  end

  test "a file the toolchain ignores is no step's input, a lockfile or a part's path included" do
    for id <- ["fast_checks", "types", "tests_related", "e2e_tests"], do: refute(reads?(id, ["_build/dev/mix.lock", "_build/app/a.swift"]), id)
  end

  test "a check whose files the manifest names reads those; one that names none reads its dir; one whose dir can't be read reads everything" do
    fast = step("fast_checks")
    assert Inputs.reads_any?(fast, @manifest, ["lib/a.ex"])
    assert Inputs.reads_any?(fast, @manifest, ["tools/x.sh"])
    refute Inputs.reads_any?(fast, @manifest, ["docs/notes.md", "test/a_test.exs"])

    # A suite's own files are no entry's files under its dir.
    refute Inputs.reads_any?(fast, @manifest, ["app/UITests/HomeTests.swift"])

    assert reads?("types", ["anything/at/all.txt"])
  end

  test "a generated step reads its when; tests read their test files, their when and their dir, less the suite's files; the toolchain's ignore is nobody's" do
    assert reads?("build", ["schema/a.json"])
    refute reads?("build", ["lib/a.ex"])

    no_when = put_in(@manifest.toolchains, [%{hd(@manifest.toolchains) | generated: [%{"name" => "all", "run" => "make", "source" => "s"}]}])
    assert reads?("build", ["docs/notes.md"], no_when)

    assert reads?("tests_changed", ["lib/a.ex"])
    assert reads?("tests_related", ["fixtures/a.json"])
    refute reads?("tests_related", ["app/UITests/HomeTests.swift", "_build/test/a.beam"])

    # A wider run reads its dir, as the runners do: its when only calls for it.
    assert reads?("tests_wider", ["lib/other.ex"])
  end

  test "a file directly in an entry's dir is its configuration, an input of the entry's step" do
    assert reads?("fast_checks", [".credo.exs"])
    assert reads?("build", ["Makefile"])
    assert reads?("tests_changed", ["app/Package.swift"])
    refute reads?("fast_checks", ["app/Package.swift"])
    refute reads?("build", ["docs/Makefile"])
  end

  test "the end-to-end tests read the paths that reach their scenarios" do
    assert reads?("e2e_tests", ["app/UITests/HomeTests.swift"])
    assert reads?("e2e_tests", ["app/Sources/View.swift"])
    refute reads?("e2e_tests", ["lib/a.ex"])
  end

  test "a manifest with no toolchain gives a box step nothing to read" do
    manifest = %RepoManifest{version: 7, parts: [@app], scenarios: [@suite], toolchains: []}
    refute Inputs.reads_any?(%StepList.Step{id: "types", title: "Types", mode: "machine", box: :types}, manifest, ["lib/a.ex"])
  end

  test "this repository's manifest: a round that changed only Symphony.app's window tests reruns the end-to-end tests and no check or test runner" do
    {:ok, manifest} = ".symphony/manifest.yml" |> File.read!() |> RepoManifest.parse()
    delta = ["macos/UITests/SymphonyE2ETests/HomeTests.swift"]

    assert reads?("e2e_tests", delta, manifest)

    for id <- ~w(fast_checks types build tests_changed tests_related tests_wider),
        do: refute(reads?(id, delta, manifest), "#{id} should not read #{hd(delta)}")

    # A change to the app's sources is read by the Swift tests and the end-to-end tests.
    assert reads?("tests_related", ["macos/Sources/SymphonyBarCore/QAMode.swift"], manifest)

    # A project the suite's tool generated is ignored: it reruns nothing, whatever its name.
    generated = ["macos/UITests/SymphonyWindowTests.xcodeproj/project.pbxproj", "macos/UITests/SymphonyE2ETests.xcodeproj/project.pbxproj"]
    for id <- ~w(fast_checks types tests_related e2e_tests), do: refute(reads?(id, generated, manifest), id)

    # The whole-project checks read what their tools' configuration names, beyond their files' globs:
    # mix format's inputs (test/**/*.ex) and the templates mix compile embeds (@external_resource).
    assert reads?("fast_checks", ["test/support/foo.ex"], manifest)
    assert reads?("types", ["priv/playbook/x.liquid"], manifest)
    assert reads?("types", ["priv/skills/a/SKILL.md"], manifest)

    # Their configuration is read too: the package's, the Mac app's Makefile, the Elixir checks'.
    assert reads?("tests_related", ["macos/Package.swift"], manifest)
    assert reads?("tests_related", ["macos/Makefile"], manifest)
    assert reads?("fast_checks", [".credo.exs"], manifest)
    assert reads?("types", [".formatter.exs"], manifest)
  end
end
