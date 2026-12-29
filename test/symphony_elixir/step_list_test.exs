defmodule SymphonyElixir.StepListTest do
  use ExUnit.Case, async: true

  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.RepoManifest.Toolchain
  alias SymphonyElixir.StepList
  alias SymphonyElixir.StepList.Step

  @repo_root Path.expand("../..", __DIR__)
  @fixtures Path.expand("../fixtures/manifests", __DIR__)

  defp manifest!(path) do
    assert {:ok, %RepoManifest{} = manifest} = path |> File.read!() |> RepoManifest.parse()
    manifest
  end

  defp symphony, do: manifest!(Path.join(@repo_root, ".symphony/manifest.yml"))
  defp formbricks, do: manifest!(Path.join(@fixtures, "formbricks.yml"))

  defp ids(steps), do: Enum.map(steps, & &1.id)

  defp step!(steps, id), do: Enum.find(steps, &(&1.id == id)) || flunk("no step #{id}")

  defp with_toolchain(fields), do: %RepoManifest{version: 6, toolchains: [struct!(Toolchain, Keyword.merge([host: :linux], fields))]}

  test "an Implementation run of Symphony's manifest follows the central list, in order" do
    assert ids(StepList.steps(:implementation, symphony())) ==
             ~w(prepare code fast_checks plan_checks types build tests_last_failures tests_changed tests_related tests_wider e2e_tests handoff)
  end

  test "Rework reads the findings before the code; CI Fix starts at the fix and runs the failed check before its changed tests" do
    assert ["findings", "code" | _rest] = ids(StepList.steps(:rework, symphony()))
    assert ids(StepList.steps(:review_feedback, symphony())) == ids(StepList.steps(:rework, symphony()))

    ci_fix = ids(StepList.steps(:ci_fix, symphony()))
    assert hd(ci_fix) == "fix"
    assert ci_fix == ~w(fix fast_checks types build tests_last_failures failed_check tests_changed tests_related tests_wider e2e_tests handoff)
    refute "prepare" in ci_fix
    refute "code" in ci_fix
  end

  test "a Rework and a CI Fix run skip their related and wider tests, which CI runs; no other step of them and no other kind does" do
    runner = %{"name" => "mix", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "related" => "mix test --stale {sources}", "tool" => "exunit"}
    manifest = with_toolchain(tests: [runner], wider: [%{"run" => "mix test", "when" => ["lib/**"]}])

    for {kind, reason} <- [
          ci_fix: "a CI Fix run tests only what failed on GitHub and the test files the branch changes; CI runs the rest on the pushed head",
          rework: "a Rework run tests only what failed last and the test files the branch changes; CI runs the rest on the pushed head"
        ] do
      steps = StepList.steps(kind, manifest)
      for id <- ~w(tests_related tests_wider), do: assert(StepList.skip_reason(step!(steps, id), manifest, ["lib/a.ex"], host: :linux) == reason)

      assert StepList.skip_reason(step!(steps, "tests_changed"), manifest, ["test/a_test.exs"], host: :linux) == nil
      # A box the manifest leaves empty is empty, whatever the kind.
      assert StepList.skip_reason(step!(steps, "tests_wider"), with_toolchain(tests: [runner]), ["lib/a.ex"], host: :linux) == nil
      assert for(step <- steps, step.skip_reason, do: step.id) == ~w(tests_related tests_wider)
    end

    for kind <- [:implementation, :review_feedback], step <- StepList.steps(kind, manifest), do: assert(step.skip_reason == nil)
  end

  test "a CI Fix run sent for a merge conflict runs its related tests, and leaves the wider ones to CI" do
    runner = %{"name" => "mix", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "related" => "mix test --stale {sources}", "tool" => "exunit"}
    manifest = with_toolchain(tests: [runner], wider: [%{"run" => "mix test", "when" => ["lib/**"]}])
    steps = StepList.steps(:ci_fix, manifest, conflict?: true)

    assert ids(steps) == ids(StepList.steps(:ci_fix, manifest))
    assert step!(steps, "fix").title == "Resolve the merge conflict"
    assert step!(StepList.steps(:ci_fix, manifest), "fix").title == "Fix the failed check"
    assert StepList.skip_reason(step!(steps, "tests_related"), manifest, ["lib/a.ex"], host: :linux) == nil

    assert StepList.skip_reason(step!(steps, "tests_wider"), manifest, ["lib/a.ex"], host: :linux) ==
             "a CI Fix run for a merge conflict tests only the files that conflicted and the test files the branch changes; CI runs the rest on the pushed head"
  end

  test "the steps that load a whole host have the name others wait for them by; the rest run beside them" do
    heavy = for step <- StepList.steps(:implementation, symphony()) ++ StepList.steps(:ci_fix, symphony()), name = StepList.heavy_name(step), into: %{}, do: {step.id, name}

    assert heavy == %{
             "build" => "build",
             "tests_last_failures" => "tests",
             "tests_changed" => "tests",
             "tests_related" => "tests",
             "tests_wider" => "tests",
             "e2e_tests" => "end-to-end tests",
             "failed_check" => "failed check"
           }
  end

  test "each machine step returns to the agent step of its kind; the agent steps are delegated" do
    for {kind, agent_step} <- [implementation: "code", rework: "code", ci_fix: "fix"] do
      steps = StepList.steps(kind, symphony())

      for %Step{mode: "machine", id: id} = step <- steps, id != "prepare" do
        assert step.on_fail == agent_step, "#{kind}: #{id}"
      end

      assert %Step{mode: "delegated"} = step!(steps, agent_step)
      assert %Step{mode: "delegated"} = step!(steps, "handoff")
    end
  end

  test "a step bound to a box names it, the test tiers name their tier" do
    steps = StepList.steps(:implementation, symphony())

    assert %Step{box: :fast, tier: nil} = step!(steps, "fast_checks")
    assert %Step{box: :types} = step!(steps, "types")
    assert %Step{box: :generated} = step!(steps, "build")
    assert %Step{box: :tests, tier: :last_failures} = step!(steps, "tests_last_failures")
    assert %Step{box: :tests, tier: :changed} = step!(steps, "tests_changed")
    assert %Step{box: :tests, tier: :related} = step!(steps, "tests_related")
    assert %Step{box: :wider, tier: :wider} = step!(steps, "tests_wider")
    assert %Step{box: nil, tier: nil, title: "End-to-end tests", timeout_ms: 7_200_000} = step!(steps, "e2e_tests")
    assert StepList.checks(step!(steps, "code")) == []
  end

  test "End-to-end tests are a step only for a manifest with a scenario that has a run line" do
    assert "e2e_tests" in ids(StepList.steps(:implementation, symphony()))
    assert [%{id: "mac-home", tool: "xcuitest", needs: [:desktop]}] = StepList.e2e_scenarios(symphony())

    only_in_ci = %{formbricks() | scenarios: Enum.map(formbricks().scenarios, &%{&1 | run: nil, workflow: ".github/workflows/e2e.yml"})}
    assert StepList.e2e_scenarios(only_in_ci) == []

    for kind <- StepList.kinds() do
      assert "e2e_tests" in ids(StepList.steps(kind, formbricks())), "#{kind}"
      refute "e2e_tests" in ids(StepList.steps(kind, only_in_ci)), "#{kind}"
    end
  end

  test "a change runs the scenarios it reaches, and none when only the manifest changed" do
    ids = fn manifest, files -> manifest |> StepList.e2e_scenarios(files) |> Enum.map(& &1.id) end

    assert ids.(symphony(), ["macos/Sources/SymphonyBar/AppDelegate.swift"]) == ["mac-home"]
    assert ids.(symphony(), ["lib/symphony_elixir/orchestrator.ex", "README.md"]) == []
    assert ids.(symphony(), [".symphony/manifest.yml"]) == []
    assert ids.(formbricks(), ["apps/web/app/page.tsx"]) == ["formbricks-web-e2e"]
  end

  test "a box the manifest leaves empty keeps its step, which is empty, never passed" do
    manifest = with_toolchain(lint: [%{"check" => "credo", "files" => ["lib/**"], "cost" => "fast", "tool" => "credo", "source" => "s"}])
    steps = StepList.steps(:implementation, manifest)

    assert "types" in ids(steps)
    assert StepList.empty?(step!(steps, "types"), manifest)
    assert StepList.empty?(step!(steps, "tests_changed"), manifest)
    assert StepList.empty?(step!(steps, "tests_wider"), manifest)
    refute StepList.empty?(step!(steps, "fast_checks"), manifest)
    refute StepList.empty?(step!(steps, "code"), manifest)
    refute StepList.empty?(step!(steps, "plan_checks"), manifest)

    no_toolchain = %RepoManifest{version: 6, toolchains: []}
    assert StepList.empty?(step!(steps, "fast_checks"), no_toolchain)

    assert StepList.empty_reason(step!(steps, "types"), manifest) == "the repository's manifest has no types or slow format or lint check"
    assert StepList.empty_reason(step!(steps, "tests_wider"), manifest) == "the repository's manifest has no wider test run"
    assert StepList.empty_reason(step!(steps, "fast_checks"), manifest) == nil

    # An empty step is the empty reason's, never a skip's.
    assert StepList.skip_reason(step!(steps, "types"), manifest, ["lib/a.ex"], host: :linux) == nil
  end

  test "the code loop runs only the fast format and lint checks; the slow ones run in the types step" do
    slow_lint = %{"check" => "mix credo --strict", "files" => ["lib/**/*.ex"], "cost" => "slow", "tool" => "credo", "source" => "s"}
    manifest = with_toolchain(lint: [slow_lint])
    steps = StepList.steps(:implementation, manifest)
    fast = step!(steps, "fast_checks")
    types = step!(steps, "types")

    assert %Step{title: "Types and slow checks"} = types
    assert StepList.empty?(fast, manifest)
    refute StepList.empty?(types, manifest)
    assert StepList.command_lines(fast, manifest, ["lib/a.ex"], host: :linux) == []
    assert StepList.command_lines(types, manifest, ["lib/a.ex"], host: :linux) == ["mix credo --strict"]
    assert StepList.checks(fast) == [format: "fast", lint: "fast"]
    assert StepList.checks(types) == [types: nil, format: "slow", lint: "slow"]
  end

  test "a box step runs when an entry of its box applies to the changed files on the run's host" do
    manifest =
      with_toolchain(
        format: [%{"check" => "mix format --check-formatted", "files" => ["lib/**/*.ex"], "cost" => "fast", "tool" => "mix-format", "source" => "s"}],
        types: [%{"check" => "swift build", "files" => ["macos/**/*.swift"], "hosts" => ["macos"], "cost" => "slow", "tool" => "swift", "source" => "s"}],
        tests: [%{"name" => "exunit", "test_files" => ["test/**/*_test.exs"], "run" => "mix test {files}", "related" => "mix test", "tool" => "exunit", "source" => "s"}],
        wider: [%{"run" => "scripts/test-parts.sh", "when" => ["lib/core/**"], "source" => "s"}]
      )

    steps = StepList.steps(:implementation, manifest)
    fast = step!(steps, "fast_checks")
    types = step!(steps, "types")

    assert StepList.skip_reason(fast, manifest, ["lib/a.ex"], host: :linux) == nil
    assert StepList.command_lines(fast, manifest, ["lib/a.ex"], host: :linux) == ["mix format --check-formatted"]
    assert StepList.skip_reason(fast, manifest, ["README.md"], host: :linux) == "no fast check of the repository's manifest applies to the changed files"

    assert StepList.skip_reason(types, manifest, ["macos/A.swift"], host: :macos) == nil
    assert StepList.skip_reason(types, manifest, ["macos/A.swift"], host: :linux) == "no types check of the repository's manifest applies to the changed files"

    assert StepList.skip_reason(step!(steps, "tests_changed"), manifest, ["test/a_test.exs"], host: :linux) == nil
    assert StepList.command_lines(step!(steps, "tests_changed"), manifest, ["test/a_test.exs"], host: :linux) == ["mix test {files}"]
    assert StepList.skip_reason(step!(steps, "tests_changed"), manifest, ["lib/a.ex"], host: :linux) == "no test of the repository's manifest runs in the changed tests tier"
    assert StepList.skip_reason(step!(steps, "tests_related"), manifest, ["lib/a.ex"], host: :linux) == nil
    assert StepList.skip_reason(step!(steps, "tests_last_failures"), manifest, ["lib/a.ex"], host: :linux) != nil
    assert StepList.skip_reason(step!(steps, "tests_last_failures"), manifest, ["lib/a.ex"], host: :linux, last_failures: ["test/a_test.exs"]) == nil
    assert StepList.skip_reason(step!(steps, "tests_wider"), manifest, ["lib/core/a.ex"], host: :linux) == nil
    assert StepList.skip_reason(step!(steps, "tests_wider"), manifest, ["lib/a.ex"], host: :linux) != nil

    # A step of Symphony's own, or an agent step, is never the manifest's to skip.
    assert StepList.skip_reason(step!(steps, "plan_checks"), manifest, [], host: :linux) == nil
    assert StepList.command_lines(step!(steps, "plan_checks"), manifest, [], host: :linux) == []
  end

  test "prepare runs the toolchain's install and prepare commands, and is empty without them" do
    steps = StepList.steps(:implementation, symphony())
    prepare = step!(steps, "prepare")

    assert ["mise install" | _rest] = StepList.command_lines(prepare, symphony(), [], host: :linux)
    assert StepList.skip_reason(prepare, symphony(), [], host: :linux) == nil

    bare = with_toolchain([])
    assert StepList.empty?(prepare, bare)
    assert StepList.manifest_entries(prepare, bare) == []
    assert [%{"run" => "mise install"} | _rest] = StepList.manifest_entries(prepare, symphony())
    assert StepList.manifest_step?(prepare)

    # Every entry a step may run, whatever changed; none for a step of Symphony's own or with no toolchain.
    assert Enum.map(StepList.manifest_entries(step!(steps, "fast_checks"), symphony()), & &1["cost"]) |> Enum.uniq() == ["fast"]
    assert StepList.manifest_entries(step!(steps, "plan_checks"), symphony()) == []
    refute StepList.manifest_step?(step!(steps, "plan_checks"))
    assert StepList.manifest_entries(step!(steps, "tests_changed"), %RepoManifest{version: 6, toolchains: []}) == []
    assert StepList.empty_reason(prepare, bare) == "the repository's manifest has no install or prepare command"
  end

  test "a step decodes from a run spec's JSON, and a box, tier or shape it does not know is refused" do
    encoded = %{"id" => "tests_related", "title" => "Related tests", "mode" => "machine", "box" => "tests", "tier" => "related", "no_result_limit" => 2, "unknown" => 1}

    assert {:ok, %Step{id: "tests_related", box: :tests, tier: :related, no_result_limit: 2}} = Step.decode(encoded)
    assert Step.decode(%{encoded | "box" => "nowhere"}) == {:error, {:invalid_step, "nowhere"}}
    assert Step.decode(%{"id" => "x"}) == {:error, {:invalid_step, %{"id" => "x"}}}
  end

  test "only the coding kinds have the central list" do
    assert StepList.kinds() == [:implementation, :rework, :ci_fix, :review_feedback]
    assert StepList.coding_kind?(:rework)
    assert StepList.coding_kind?(:review_feedback)
    refute StepList.coding_kind?(:qa)
  end
end
