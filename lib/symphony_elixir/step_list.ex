defmodule SymphonyElixir.StepList do
  @moduledoc """
  The step list an Implementation, Rework, CI Fix or Review Feedback run follows (`kinds/0`):
  Symphony's own, the same for every repository, which no repository and no `symphony.yml` can
  change. A repository supplies only the commands, through its manifest's boxes
  (`SymphonyElixir.RepoManifest`).

  An Implementation run prepares the workspace (`prepare`: the toolchain's `install` and `prepare`
  commands), writes the code (`code`, delegated), runs the code loop's fast checks on the changed
  files (`fast_checks`: the `format` and `lint` entries whose `cost` is `fast`, whose own fixes Symphony applies and
  commits), then the plan's checks (`plan_checks`, which reads the ticket's record and the checkout, never whether a
  test ran, so what it finds missing is said before minutes of tests, not after), then the end gate:
  the `types` box with the slow `format` and `lint` entries (`types`), the build
  (`build`: the `generated` box) and the tests in four tiers (`tests_last_failures`,
  `tests_changed`, `tests_related`, `tests_wider`, `SymphonyElixir.TestRunner`), the end-to-end
  scenarios of a repository whose manifest has one with a `run` line (`e2e_tests`, `e2e_scenarios/1`) and
  the handoff (`handoff`, delegated). Every machine step returns
  to `code` on failure, as the handoff does when GitHub refuses the branch Symphony pushes there. A Rework run reads the open findings first (`findings`) and enters at
  `code`, as a Review Feedback run does, which answers its pull request's review comments; a CI
  Fix run enters at its own agent step (`fix`), runs again what failed on GitHub (`failed_check`)
  before its changed tests, and hands off with no plan check. A Rework and a CI Fix run skip the related
  and the wider tests, saying so (`skip_reason/4`): CI runs them on the head they push. A CI Fix run sent
  for a merge conflict runs the related tests, for the files that conflicted (`SymphonyElixir.PhaseSteps`).

  A step bound to a box runs when an entry of that box applies to the changed files on the run's
  host (`skip_reason/4`, through `SymphonyElixir.StaticChecks.entries/4` and
  `SymphonyElixir.TestRunner.planned_commands/4`); a box the manifest leaves empty keeps its step,
  which the walker ends as empty (`empty_reason/2`), never as passed or skipped.
  """

  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.{RepoManifest, RunKind, StaticChecks, TestRunner}
  alias SymphonyElixir.RepoManifest.{Scenario, Toolchain}
  alias SymphonyElixir.StepList.Step

  @static_checks %{
    fast: [format: "fast", lint: "fast"],
    types: [types: nil, format: "slow", lint: "slow"],
    generated: [generated: nil]
  }
  @empty_words %{
    fast: "fast format or lint check",
    types: "types or slow format or lint check",
    generated: "generated check",
    tests: "test runner",
    wider: "wider test run"
  }
  @rework_left_to_ci "a Rework run tests only what failed last and the test files the branch changes; CI runs the rest on the pushed head"
  @left_to_ci "a CI Fix run tests only what failed on GitHub and the test files the branch changes; CI runs the rest on the pushed head"
  @conflict_left_to_ci "a CI Fix run for a merge conflict tests only the files that conflicted and the test files the branch changes; CI runs the rest on the pushed head"
  @tier_words %{last_failures: "last failures", changed: "changed tests", related: "related tests"}

  @doc "The run kinds that follow the central list: Implementation, Rework, CI Fix and Review Feedback."
  @spec kinds() :: [RunKind.t()]
  def kinds, do: RunKind.coding_kinds()

  @doc "Whether a run of `kind` follows the central list."
  @spec coding_kind?(term()) :: boolean()
  def coding_kind?(kind), do: kind in kinds()

  @doc """
  The steps a run of `kind` follows for a repository with `manifest`, in order (see the
  moduledoc). The End-to-end tests step is in the list only when a product of the manifest declares
  an end-to-end suite. `conflict?` says a CI Fix run was sent for a merge conflict, whose list runs
  the related tests.
  """
  @spec steps(RunKind.t(), RepoManifest.t(), conflict?: boolean()) :: [Step.t()]
  def steps(kind, %RepoManifest{} = manifest, opts \\ []) do
    case kind do
      :implementation -> [prepare() | coding_steps(manifest, "code")]
      :ci_fix -> ci_fix_steps(manifest, Keyword.get(opts, :conflict?, false))
      :rework -> [findings() | manifest |> coding_steps("code") |> Enum.map(&leave_to_ci(&1, [:related, :wider], @rework_left_to_ci))]
      :review_feedback -> [findings() | coding_steps(manifest, "code")]
    end
  end

  @doc "The scenarios of `manifest` with a `run` line, whose suites the End-to-end tests step runs."
  @spec e2e_scenarios(RepoManifest.t()) :: [Scenario.t()]
  def e2e_scenarios(%RepoManifest{scenarios: scenarios}), do: Enum.filter(scenarios, & &1.run)

  @doc """
  The globs of those scenarios' own files (`scenarios[].test_files`), which only their suites
  read: no test runner takes them as sources (`SymphonyElixir.TestRunner`'s related tier) and no
  toolchain entry counts them among the files under its `dir` (`SymphonyElixir.StepList.Inputs`).
  """
  @spec e2e_test_files(RepoManifest.t()) :: [String.t()]
  def e2e_test_files(%RepoManifest{} = manifest), do: Enum.flat_map(e2e_scenarios(manifest), & &1.test_files)

  @doc """
  The scenarios whose whole suite a change to `files` (relative to the workspace) runs: those with
  a `run` line the change reaches (`SymphonyElixir.RepoManifest.reached_scenarios/2`); a change to
  the manifest reaches none. One with only a `workflow` runs in CI alone.
  """
  @spec e2e_scenarios(RepoManifest.t(), [String.t()]) :: [Scenario.t()]
  def e2e_scenarios(%RepoManifest{} = manifest, files), do: manifest |> RepoManifest.reached_scenarios(files) |> Enum.filter(& &1.run)

  @doc """
  The static checks of the manifest a step runs (`SymphonyElixir.StaticChecks`): each box with the
  `cost` of its entries that run (nil for any); none for any other step.
  """
  @spec checks(Step.t()) :: [{StaticChecks.box(), String.t() | nil}]
  def checks(%Step{box: box}), do: Map.get(@static_checks, box, [])

  @doc """
  Whether `step` has nothing to run in `manifest` at all, whatever changed: a box step whose box
  the manifest leaves empty, or `prepare` with no `install` or `prepare` command. Its run is
  empty, never passed.
  """
  @spec empty?(Step.t(), RepoManifest.t()) :: boolean()
  def empty?(%Step{} = step, %RepoManifest{} = manifest) do
    if manifest_step?(step) do
      case toolchain(manifest) do
        nil -> true
        toolchain -> entries(step, toolchain) == []
      end
    else
      false
    end
  end

  @doc "Why `step` is empty in `manifest` (`empty?/2`): what the manifest lacks; nil when it is not."
  @spec empty_reason(Step.t(), RepoManifest.t()) :: String.t() | nil
  def empty_reason(%Step{} = step, %RepoManifest{} = manifest) do
    if empty?(step, manifest), do: "the repository's manifest has no #{empty_words(step)}"
  end

  @doc """
  Why `step`, not empty (`empty_reason/2`), does not run for `files` (the changed files, relative
  to the workspace) on the run's host: the run kind's list skips it (its `skip_reason`), or no entry
  of its box applies to them; nil when it runs or is empty. `opts`: `:host` (required: the run's host, `:linux` or `:macos`), `:workspace` (whose test
  files are read, `SymphonyElixir.TestRunner.planned_commands/4`) and `:last_failures` (the test
  files the last run failed). A step of Symphony's own or an agent step is never the
  manifest's to skip. It is cut to what the step's event takes (`StepAnswer.reason/1`).
  """
  @spec skip_reason(Step.t(), RepoManifest.t(), [String.t()], keyword()) :: String.t() | nil
  def skip_reason(%Step{} = step, %RepoManifest{} = manifest, files, opts) do
    cond do
      not manifest_step?(step) or empty?(step, manifest) -> nil
      step.skip_reason != nil -> step.skip_reason
      command_lines(step, manifest, files, opts) == [] -> StepAnswer.reason(not_applying(step) <> not_run_here(step, manifest, files, opts))
      true -> nil
    end
  end

  # The test files the step picked and this host does not build, which is why it has none left.
  defp not_run_here(%Step{box: :tests, tier: tier}, %RepoManifest{} = manifest, files, opts) do
    case TestRunner.not_built_here(toolchain(manifest), tier, files, opts) do
      [] -> ""
      not_built -> "; not run on this host, which does not build them: #{Enum.join(not_built, ", ")}"
    end
  end

  defp not_run_here(_step, _manifest, _files, _opts), do: ""

  @doc """
  The manifest's commands `step` runs for `files` on the run's host, as the manifest writes them
  (`opts` as `skip_reason/4`'s): each applying check's `check` (else its `fix`), a `generated`
  entry's `run`, each planned test command, or `prepare`'s `install` and `prepare` commands. None
  for a step of Symphony's own or an agent step.
  """
  @spec command_lines(Step.t(), RepoManifest.t(), [String.t()], keyword()) :: [String.t()]
  def command_lines(%Step{} = step, %RepoManifest{} = manifest, files, opts) do
    case {manifest_step?(step), toolchain(manifest)} do
      {true, %Toolchain{} = toolchain} -> applying_commands(step, toolchain, files, opts)
      _none -> []
    end
  end

  defp applying_commands(%Step{id: "prepare"} = step, toolchain, _files, _opts), do: Enum.map(entries(step, toolchain), & &1["run"])

  defp applying_commands(%Step{box: box, tier: tier}, toolchain, files, opts) when box in [:tests, :wider],
    do: TestRunner.planned_commands(toolchain, tier, files, opts)

  defp applying_commands(%Step{} = step, toolchain, files, opts) do
    for {box, cost} <- checks(step),
        entry <- StaticChecks.entries(toolchain, box, files, host: Keyword.fetch!(opts, :host), cost: cost),
        do: entry["check"] || entry["fix"] || entry["run"]
  end

  @doc """
  What `step` is to the runs that wait for it, when it loads its whole host (a build, the tests, the end-to-end tests,
  a failed check run again); nil for a step that runs beside others. A heavy step waits for its turn on its host
  (`SymphonyElixir.Runner.HeavySteps`).
  """
  @spec heavy_name(struct()) :: String.t() | nil
  def heavy_name(%Step{box: :generated}), do: "build"
  def heavy_name(%Step{box: box}) when box in [:tests, :wider], do: "tests"
  def heavy_name(%Step{id: "e2e_tests"}), do: "end-to-end tests"
  def heavy_name(%Step{id: "failed_check"}), do: "failed check"
  def heavy_name(_step), do: nil

  @doc "Whether `step` runs commands the manifest names: `prepare`, or a step bound to one of its boxes."
  @spec manifest_step?(Step.t()) :: boolean()
  def manifest_step?(%Step{id: "prepare"}), do: true
  def manifest_step?(%Step{box: box}), do: box != nil

  @doc """
  Every entry of `manifest` that `step` may run, on any host and whatever changed, as the manifest
  writes it: `prepare`'s `install` and `prepare` commands, the checks of the step's boxes at its
  cost, the test runners or the wider runs. None for a step of Symphony's own, an agent step or a
  manifest with no toolchain.
  """
  @spec manifest_entries(Step.t(), RepoManifest.t()) :: [map()]
  def manifest_entries(%Step{} = step, %RepoManifest{} = manifest) do
    case {manifest_step?(step), toolchain(manifest)} do
      {true, %Toolchain{} = toolchain} -> entries(step, toolchain)
      _none -> []
    end
  end

  defp toolchain(%RepoManifest{toolchains: [toolchain | _rest]}), do: toolchain
  defp toolchain(%RepoManifest{}), do: nil

  # Every entry of the step's box, on any host.
  defp entries(%Step{id: "prepare"}, toolchain), do: toolchain.install ++ toolchain.prepare
  defp entries(%Step{box: :tests}, toolchain), do: toolchain.tests
  defp entries(%Step{box: :wider}, toolchain), do: toolchain.wider

  defp entries(%Step{} = step, toolchain) do
    for {box, cost} <- checks(step), entry <- Map.fetch!(toolchain, box), cost in [nil, entry["cost"]], do: entry
  end

  defp empty_words(%Step{id: "prepare"}), do: "install or prepare command"
  defp empty_words(%Step{box: box}), do: Map.fetch!(@empty_words, box)

  defp not_applying(%Step{box: :tests, tier: tier}), do: "no test of the repository's manifest runs in the #{Map.fetch!(@tier_words, tier)} tier"
  defp not_applying(%Step{box: :wider}), do: "no wider test run of the repository's manifest applies to the changed files"
  defp not_applying(%Step{box: box}), do: "no #{box} check of the repository's manifest applies to the changed files"

  defp coding_steps(manifest, agent_step) do
    [fast_checks | later_checks] = check_steps(agent_step)

    [code_step(agent_step), fast_checks, plan_checks(agent_step) | later_checks] ++
      e2e_tests(manifest, agent_step) ++
      [handoff("Hand off: push and open the pull request", agent_step)]
  end

  # What failed on GitHub runs before the changed tests, after the tests the run itself failed in its last round.
  defp ci_fix_steps(manifest, conflict?) do
    {left_tiers, reason} = if conflict?, do: {[:wider], @conflict_left_to_ci}, else: {[:related, :wider], @left_to_ci}
    {before_changed_tests, changed_tests_on} = "fix" |> check_steps() |> Enum.split_while(&(&1.id != "tests_changed"))

    [%Step{id: "fix", title: if(conflict?, do: "Resolve the merge conflict", else: "Fix the failed check"), mode: "delegated"} | before_changed_tests] ++
      [%Step{id: "failed_check", title: "The failed check", mode: "machine", timeout_ms: 3_600_000, on_fail: "fix"}] ++
      Enum.map(changed_tests_on, &leave_to_ci(&1, left_tiers, reason)) ++
      e2e_tests(manifest, "fix") ++ [handoff("Hand off: push the fix", "fix")]
  end

  defp leave_to_ci(%Step{tier: tier} = step, left_tiers, reason), do: if(tier in left_tiers, do: %{step | skip_reason: reason}, else: step)

  defp code_step(agent_step), do: %Step{id: agent_step, title: "Write the code", mode: "delegated"}

  defp handoff(title, agent_step), do: %Step{id: "handoff", title: title, mode: "delegated", on_fail: agent_step}

  defp prepare, do: %Step{id: "prepare", title: "Prepare the workspace", mode: "machine", timeout_ms: 1_800_000}

  defp findings, do: %Step{id: "findings", title: "Read the open findings", mode: "machine", timeout_ms: 60_000, on_fail: "code"}

  defp check_steps(agent_step) do
    [
      %Step{id: "fast_checks", title: "Format and lint", mode: "machine", box: :fast, timeout_ms: 600_000},
      %Step{id: "types", title: "Types and slow checks", mode: "machine", box: :types, timeout_ms: 1_800_000},
      %Step{id: "build", title: "Build", mode: "machine", box: :generated, timeout_ms: 900_000},
      %Step{id: "tests_last_failures", title: "Tests that failed last", mode: "machine", box: :tests, tier: :last_failures, timeout_ms: 1_800_000},
      %Step{id: "tests_changed", title: "Changed tests", mode: "machine", box: :tests, tier: :changed, timeout_ms: 1_800_000},
      %Step{id: "tests_related", title: "Related tests", mode: "machine", box: :tests, tier: :related, timeout_ms: 1_800_000},
      %Step{id: "tests_wider", title: "Wider tests", mode: "machine", box: :wider, tier: :wider, timeout_ms: 3_600_000}
    ]
    |> Enum.map(&Map.put(&1, :on_fail, agent_step))
  end

  # A suite on the host's desktop waits for the desktop lock while a QA pass holds it, within the step's time.
  defp e2e_tests(manifest, agent_step) do
    if e2e_scenarios(manifest) == [],
      do: [],
      else: [%Step{id: "e2e_tests", title: "End-to-end tests", mode: "machine", timeout_ms: 7_200_000, on_fail: agent_step}]
  end

  # The guard reads the ticket's events and runs no shell: a ticket with no plan passes it at once.
  defp plan_checks(agent_step), do: %Step{id: "plan_checks", title: "The plan's checks are proved", mode: "machine", timeout_ms: 60_000, on_fail: agent_step}
end
