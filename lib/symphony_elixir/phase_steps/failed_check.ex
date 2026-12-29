defmodule SymphonyElixir.PhaseSteps.FailedCheck do
  @moduledoc """
  The failed-check step of a CI Fix run (TP-1555): Symphony's own machine step command
  (`SymphonyElixir.Config.Schema.Phases.failed_check_command/0`) that runs again, on the run's new
  commit, what failed on GitHub, so no run pushes a CI fix it has not seen pass.

  What failed is read from each failed check's own result, as the CI log tool reads it
  (`SymphonyElixir.GitHub.CiLog`: the job's failed steps, its annotations and its log), for the
  checks the PR watcher found red on the head the run was sent for (the run's `ci_failure`), never
  from the agent's reading of them. For each failed check the step plans (`plan/3`):

  - a check, or a step of one, that only CI can prove (`Phases.ci_only_checks/0`): not run, and the
    output says so with the check's name and why; it does not hold the push back;
  - a check that only adds up the results of other jobs (`summary/2`, as backend-ci's "Summarize gate
    results" does), read from the workspace's workflow files (`changes.workflows`), never from its
    log: not run. It counts as proved by the jobs it reports on, which the output names: those of
    them that failed are failed checks of the run too, planned and run as below, so one that fails
    again ends the step failed and one the step has no way to run still asks;
  - the test runners the repository's manifest names for the check (`ci[].test_runners`), through the step
    runner (`t:run_test_runner/0`): the test files the check's job names as failed, each by the test runner it is
    a file of, when they are all known, still there and files of those runners; else all the
    tests of each. One that reaches no result here (its tool or a service missing, no test of it on this host) leaves
    the check to CI. The step's end names what passed (`signal_details`: `passed_test_files`, `passed_test_runners`), so
    the Changed tests step does not run it again on the same commit;
  - the test files a red test job names (`test/..._test.exs` in its failure annotations, else in
    its log): one
    `mix test` of all of them that are still in the workspace;
  - the modules a red coverage report names below 100% (its `Coverage` failure annotations):
    `mix cover.changed --file <lib file>` for each;
  - else each failed step the step knows how to run outside GitHub (`@step_commands`, the shell
    line from the workspace's root);
  - anything else is a check the step has no way to run, a test that drives an app's window
    included: those run in the End-to-end tests step (`SymphonyElixir.PhaseSteps.EndToEndTests`),
    as their product's whole suite.

  It runs the shell lines in the workspace through the step's runner, then the test runners. A command or a
  test runner that fails ends the step failed, back to the fix step, with the output. A failed check the step has no way to run, or
  a run that does not know which check failed (its `ci_failure` names none), is left to CI:
  the step passes, its output and its reason say why, and CI runs the check again on the push.

  A CI Fix run sent for a merge conflict (its `pr_conflict`) and no failed check: the step is
  skipped (`skip_reason/1`).
  """

  require Logger

  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.GitHub.{CiLog, CiRefusal}
  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.TestRunner

  # The checks renamed on `main`, by their old names (as `normalize/1` reads them): a run from before
  # the rename, on a pull request still open, reports a check under its old name, which is read as
  # the new one. Drop the entries one release after the rename.
  @renamed_checks %{
    "make-all" => "backend-ci",
    "macos" => "macos-ci",
    "mac checks" => "macos checks",
    "validate-pr-description" => "pr-description-check",
    "protected paths" => "protected-paths-check",
    "seatbelt tests" => "sandbox-ci tests",
    "appkit dialog" => "macos-dialog-check"
  }
  @test_file ~r{(?<![\w/.-])test/[\w./-]*_test\.exs}
  @coverage_annotation ~r{\Afailure (lib/[^\s:]+\.ex):\d+ Coverage }

  # What a failed step of a check runs outside GitHub, from the workspace's root: the check's name
  # as `normalize/1` reads it and the step's name as GitHub shows it. A step that changes the machine
  # it runs on (its keychain, the apps it runs, what it installs) is never listed: it is CI's
  # (`Phases.ci_only_checks/0`) or has no way to run here.
  @step_commands %{
    {"format", "Check formatting"} => "mix format --check-formatted",
    {"lint", "Run lint"} => "mix lint",
    {"build", "Build escript"} => "mix escript.build",
    {"audit", "Audit dependencies"} => "mix hex.audit",
    {"release launcher", "Test the release launcher's argument contract"} => "scripts/release/launcher_test.sh",
    {"coverage", "Test the apt install retry"} => "sh scripts/ci/apt-install-test.sh",
    {"macos checks", "Test the Xcode selection script"} => "sh scripts/ci/xcode-developer-dir-test.sh",
    {"macos checks", "Test the shared test helpers"} => "make support-test",
    {"macos checks", "Test the build script"} => "bash scripts/ci/build-test.sh",
    {"macos checks", "Build app"} => "cd macos && make app",
    {"macos checks", "Run tests"} => "cd macos && swift test",
    {"macos checks", "Build the gallery"} => "cd macos && make gallery-app"
  }

  @typedoc "One thing the step does for a failed check."
  @type item ::
          {:ci_only, String.t(), String.t()}
          | {:summary, String.t(), [String.t()]}
          | {:test_runners, [String.t()]}
          | {:test_files, %{String.t() => [String.t()]}}
          | {:tests, [String.t()]}
          | {:coverage, [String.t()]}
          | {:shell, String.t()}
          | {:unknown, String.t()}

  @typedoc "A failed check: its `name` and any other fields, such as its `job_id`."
  @type check :: %{required(:name) => String.t(), optional(atom()) => term()}

  @typedoc """
  What the step answers the step runner, as a command's result: with why a check was left to CI
  (`reason`), or what a failed test runner's `step.completed` carries.
  """
  @type result :: {:ok, {String.t(), integer()}} | {:ok, {String.t(), integer()}, map()} | {:timeout, String.t()}

  @typedoc "Runs a shell line in the workspace within a time, as the step runner's runner does."
  @type shell ::
          (String.t(), pos_integer() -> {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()})

  @typedoc """
  Runs the test files given, or all the tests, of a test runner of the manifest, by its name, within a time: what it
  printed, with what the step's end carries when it failed, or with why it reached no result.
  """
  @type run_test_runner ::
          (String.t(), [String.t()] | :all, pos_integer() ->
             {:passed, String.t()} | {:failed, String.t(), map()} | {:no_result, String.t(), String.t()})

  @doc "The shell lines the step runs for a failed step of a check outside GitHub, by check and step."
  @spec step_commands() :: %{{String.t(), String.t()} => String.t()}
  def step_commands, do: @step_commands

  @doc """
  Why the step is skipped for `context`: the run was sent for a merge conflict (its `pr_conflict`)
  and for no failed check. Else nil.
  """
  @spec skip_reason(map()) :: String.t() | nil
  def skip_reason(context) do
    if is_map(Map.get(context, :pr_conflict)) and failed_checks(context) == [],
      do: "the run was sent for a merge conflict, and no check failed on GitHub for it"
  end

  @doc """
  The checks the run was sent for, from its `ci_failure` (the PR watcher's read of the red head):
  each one's `name` and, when GitHub has one, its `job_id`.
  """
  @spec failed_checks(map()) :: [%{name: String.t(), job_id: String.t() | nil}]
  def failed_checks(context) do
    case Map.get(context, :ci_failure) do
      %{} = failure ->
        for check <- List.wrap(field(failure, :failed_checks)), is_map(check), is_binary(field(check, :name)) do
          %{name: field(check, :name), job_id: id(field(check, :job_id))}
        end

      _none ->
        []
    end
  end

  @doc """
  A check's name as the step compares it: the job's own name (after a reusable workflow's
  `caller / `), without a matrix's `(...)`, in lower case. `coverage (2/4)` is `coverage`.
  """
  @spec normalize(String.t()) :: String.t()
  def normalize(name) do
    name |> String.split(" / ") |> List.last() |> String.replace(~r/\s*\([^)]*\)\z/, "") |> String.trim() |> String.downcase()
  end

  @doc """
  A check's name as it is now: its name since a rename when `name` (as `normalize/1` reads it) is
  the old one of a check renamed on `main`, else `name`.
  """
  @spec current(String.t()) :: String.t()
  def current(name), do: Map.get(@renamed_checks, name, name)

  @doc "The declared only-CI entry for `check` (its name) and `step` (nil for the whole check), if any."
  @spec ci_only(String.t(), String.t() | nil) :: %{check: String.t(), step: String.t() | nil, why: String.t()} | nil
  def ci_only(check, step \\ nil) do
    name = current(normalize(check))
    Enum.find(Phases.ci_only_checks(), &(String.downcase(&1.check) == name and &1.step == step))
  end

  @doc """
  The names of the jobs the check `check` (its name, compared as `normalize/1` reads it) only adds up,
  from `workflows` (the workspace's workflow files as YAML reads them); nil when it is not such a check.

  A job only adds up others when it `needs` them and its steps run nothing of the repository: it has
  steps, each a `run` line and none a `uses` (so nothing checks the repository out or runs an
  action). The jobs it reports on are its `needs`, each by its name in the same file (its id when it
  has none). The rule reads the job's shape, never its script. A check renamed on `main` is found
  under its new name too (`make-all`, now `backend-ci`; `current/1`).
  """
  @spec summary(String.t(), [map()]) :: [String.t()] | nil
  def summary(check, workflows) do
    name = normalize(check)

    Enum.find_value([name | List.wrap(Map.get(@renamed_checks, name))], fn name ->
      Enum.find_value(List.wrap(workflows), &summary_in(&1, name))
    end)
  end

  defp summary_in(workflow, name) do
    jobs = jobs(workflow)
    Enum.find_value(jobs, fn {id, job} -> normalize(job_name(id, job)) == name and reported(job, jobs) end)
  end

  defp jobs(%{"jobs" => %{} = jobs}), do: for({id, %{} = job} <- jobs, do: {to_string(id), job})
  defp jobs(_workflow), do: []

  defp job_name(_id, %{"name" => name}) when is_binary(name), do: name
  defp job_name(id, _job), do: id

  defp reported(%{"needs" => needs, "steps" => [_step | _more] = steps} = job, jobs) do
    needs = needs |> List.wrap() |> Enum.filter(&is_binary/1)

    if needs != [] and not Map.has_key?(job, "uses") and Enum.all?(steps, &run_only?/1) do
      names = Map.new(jobs, fn {id, job} -> {id, job_name(id, job)} end)
      Enum.map(needs, &Map.get(names, &1, &1))
    end
  end

  defp reported(_job, _jobs), do: nil

  defp run_only?(%{"run" => run} = step) when is_binary(run), do: not Map.has_key?(step, "uses")
  defp run_only?(_step), do: false

  @doc """
  What the step does for the failed check `check` (a map with its `name`), from `read` (its job as the CI
  log tool read it, or why it could not be read; its `failed_test_files` are the ones it names, all still in the
  workspace) and `changes` (the workspace's files, for which
  test files are still there, and its workflow files, for which checks only add up others), and the
  `manifest`, for the test runners it names for the check. See the moduledoc.
  """
  @spec plan(check(), {:ok, map()} | {:error, term()}, map(), RepoManifest.t() | nil) :: [item()]
  def plan(%{name: name} = _check, read, changes, manifest \\ nil) do
    case {ci_only(name), summary(name, Map.get(changes, :workflows, [])), test_runners(name, manifest), read} do
      {%{why: why}, _summary, _runners, _read} -> [{:ci_only, name, why}]
      {nil, [_job | _more] = reported, _runners, _read} -> [{:summary, name, reported}]
      {nil, nil, [_runner | _others] = runners, read} -> [plan_test_runners(runners, read, manifest)]
      {nil, nil, [], {:error, reason}} -> [{:unknown, "Symphony could not read the result of #{name} on GitHub (#{FailureCause.describe(reason)})"}]
      {nil, nil, [], {:ok, job}} -> plan_job(name, job, changes)
    end
  end

  # The test runners the manifest's `ci` entries of the check name (`ci[].test_runners`).
  defp test_runners(check, %RepoManifest{raw: %{"ci" => entries}}) do
    name = current(normalize(check))
    for entry <- entries, current(normalize(entry["name"])) == name, runner <- entry["test_runners"] || [], uniq: true, do: runner
  end

  defp test_runners(_check, _no_checks), do: []

  # CI runs the rest on the pushed head, so the failed files are enough here once each is known to be one of a
  # runner of the check.
  defp plan_test_runners(runners, {:ok, %{failed_test_files: [_file | _more] = files}}, %RepoManifest{toolchains: [toolchain | _rest]}) do
    by_runner = Enum.group_by(files, &runner_name(toolchain, &1))
    if Enum.all?(Map.keys(by_runner), &(&1 in runners)), do: {:test_files, by_runner}, else: {:test_runners, runners}
  end

  defp plan_test_runners(runners, _read, _manifest), do: {:test_runners, runners}

  defp runner_name(toolchain, file), do: toolchain |> TestRunner.entry_of(file) |> Kernel.||(%{}) |> Map.get("name")

  defp plan_job(name, job, changes) do
    # The failure annotations name only the failed tests; the log, read when they name none, may
    # name others in passing.
    named =
      case test_files(Enum.join(List.wrap(job[:annotations]), "\n")) do
        [] -> test_files(job[:log] || "")
        files -> files
      end

    coverage = for line <- List.wrap(job[:annotations]), [_line, file] <- [Regex.run(@coverage_annotation, line)], uniq: true, do: file

    cond do
      named != [] -> plan_tests(name, named, changes)
      coverage != [] -> [{:coverage, coverage}]
      true -> plan_steps(name, List.wrap(job[:failed_steps]))
    end
  end

  defp plan_tests(name, named, changes) do
    present = MapSet.new(Map.get(changes, :tests, []) ++ Map.get(changes, :existing, []))

    case Enum.filter(named, &MapSet.member?(present, &1)) do
      [] -> [{:unknown, "the test files #{name} failed are no longer in the workspace: #{Enum.join(named, ", ")}"}]
      files -> [{:tests, files}]
    end
  end

  defp test_files(text), do: @test_file |> Regex.scan(text) |> List.flatten() |> Enum.uniq()

  defp plan_steps(name, []), do: [{:unknown, "GitHub names no failed step of #{name}"}]

  defp plan_steps(name, steps) do
    key = current(normalize(name))

    Enum.map(steps, fn step ->
      cond do
        entry = ci_only(name, step) -> {:ci_only, "#{name} › #{step}", entry.why}
        command = Map.get(@step_commands, {key, step}) -> {:shell, command}
        true -> {:unknown, "Symphony has no way to run the step #{step} of #{name} outside GitHub: the repository's manifest names no test runner for this check (`ci[].test_runners`)"}
      end
    end)
  end

  @doc """
  What a host run's failed-check step needs of GitHub, read by Symphony before the dispatch, since
  the host has no GitHub access: `ci_failure`'s head and its failed checks, each with its job as
  `CiLog.read/3` read it (`job`, `failed_steps`, `annotations`, `log` and `failed_tests` only) or why it could not
  be (`error`), and the pull request's `pr_url`. Nil when no check failed. `read` stands in for
  `CiLog.read/3`.
  """
  @spec read_for_host(map() | nil, String.t() | nil, (String.t(), CiLog.target(), keyword() -> {:ok, CiLog.read()} | {:error, term()})) ::
          map() | nil
  def read_for_host(ci_failure, pr_url, read \\ &CiLog.read/3) do
    case failed_checks(%{ci_failure: ci_failure}) do
      [] ->
        nil

      checks ->
        context = %{pr_url: pr_url, changes: %{}, workspace: nil, failed_check_opts: [read: read]}
        %{commit_sha: field(ci_failure, :commit_sha), pr_url: pr_url, failed_checks: Enum.map(checks, &Map.merge(&1, job_read(read(context, &1))))}
    end
  end

  defp job_read({:ok, job}), do: %{job: Map.take(job, [:failed_steps, :annotations, :log, :failed_tests])}

  defp job_read({:error, reason}) do
    Logger.warning("Failed check job read failed reason=#{inspect(reason)}")
    %{error: CiRefusal.describe_failure("Symphony could not read the failed job from GitHub.", reason)}
  end

  @doc """
  The step's context options on a host run from `read_for_host/2`'s result as the spec carries it
  (string keys): its `ci_failure`, `pr_url` and a `read` that answers each job from it.
  """
  @spec host_context(map() | nil) :: map()
  def host_context(%{"failed_checks" => checks} = failure) do
    jobs = Map.new(checks, &{id(&1["job_id"]), &1})

    %{
      ci_failure: failure,
      pr_url: failure["pr_url"],
      failed_check_opts: [read: fn _repo, {:job, job_id}, _opts -> host_job(Map.fetch!(jobs, job_id)) end]
    }
  end

  def host_context(_none), do: %{}

  defp host_job(%{"job" => %{} = job}),
    do: {:ok, %{jobs: [Map.new([:failed_steps, :annotations, :log, :failed_tests], &{&1, field(job, &1) || if(&1 == :log, do: "", else: [])})]}}

  defp host_job(%{"error" => error}), do: {:error, error}

  @doc """
  Runs the step for `context` (a step runner context with `changes`, `ci_failure`, `manifest` and `pr_url`)
  within `timeout_ms`, running shell lines through `shell` and the manifest's test runners through
  `run_test_runner` (see the moduledoc).
  `context.failed_check_opts` overrides `:read` (`repo, target, opts -> CiLog.read/3`'s result).
  """
  @spec run(map(), pos_integer(), shell(), run_test_runner()) :: result()
  def run(context, timeout_ms, shell, run_test_runner) do
    case failed_checks(context) do
      [] -> left_to_ci("", "Symphony does not know which check failed on GitHub for this run")
      checks -> run_checks(context, checks, timeout_ms, shell, run_test_runner)
    end
  end

  defp run_checks(context, checks, timeout_ms, shell, run_test_runner) do
    deadline = System.monotonic_time(:millisecond) + timeout_ms
    planned = Enum.map(checks, &{&1, plan(&1, context |> read(&1) |> put_failed_test_files(context.workspace), context.changes, Map.get(context, :manifest))})
    items = Enum.flat_map(planned, &elem(&1, 1))
    header = header(context, planned)

    case run_shells(commands(items), shell, deadline, header) do
      {:done, output} -> items |> runners() |> run_test_runners(run_test_runner, deadline, output, items, [])
      {:failed, output} -> {:ok, {output, 1}}
      {:timeout, output} -> {:timeout, output}
    end
  end

  # The files the job names as failed, once each, when it names the file of every one and the workspace still has
  # them all: a fix that moved or removed one leaves the check's runners to run whole.
  defp put_failed_test_files({:ok, %{failed_tests: [_test | _more] = tests} = job}, workspace) do
    files = tests |> Enum.map(&field(&1, :file)) |> Enum.uniq()
    there? = Enum.all?(files, &(is_binary(&1) and File.regular?(Path.join(workspace, &1))))
    {:ok, Map.put(job, :failed_test_files, if(there?, do: files, else: []))}
  end

  defp put_failed_test_files(read, _workspace), do: read

  defp finish(items, output, passed) do
    case for({:unknown, why} <- items, do: why) do
      [] -> passed_with({:ok, {output <> passed_line(items), 0}, %{}}, passed)
      unknown -> output |> left_to_ci(Enum.join(unknown, "; ")) |> passed_with(passed)
    end
  end

  # What the test runners passed, on the step's end: the Changed tests step does not run it again on the same commit.
  defp passed_with({:ok, done, details}, passed) do
    files = for {_name, [_file | _more] = files} <- passed, file <- files, do: file
    named = Map.reject(%{passed_test_files: files, passed_test_runners: for({name, :all} <- passed, do: name)}, fn {_key, names} -> names == [] end)

    case if(named == %{}, do: details, else: Map.put(details, :signal_details, named)) do
      none when none == %{} -> {:ok, done}
      details -> {:ok, done, details}
    end
  end

  # A check with no local command is CI's to prove: CI runs it again on the push.
  defp left_to_ci(output, why) do
    left = "left to CI, which runs it again on the push: #{why}"
    {:ok, {output <> "\n(#{left})\n", 0}, %{reason: StepAnswer.reason(left)}}
  end

  # Each test runner once, in turn. One that reached no result proves nothing, so its check is left to CI.
  defp run_test_runners([], _run, _deadline, output, items, passed), do: finish(items, output, Enum.reverse(passed))

  defp run_test_runners([{name, files} = runner | rest], run, deadline, output, items, passed) do
    output = output <> "Test runner #{name}:\n"

    case run.(name, files, remaining(deadline)) do
      {:passed, said} ->
        run_test_runners(rest, run, deadline, output <> line_ended(said), items, [runner | passed])

      {:failed, said, details} ->
        {:ok, {output <> said, 1}, put_output_before(details, output)}

      {:no_result, said, why} ->
        left = {:unknown, "the test runner #{name} reached no result here: #{why}"}
        run_test_runners(rest, run, deadline, output <> line_ended(said), items ++ [left], passed)
    end
  end

  defp put_output_before(%{whole_output: whole} = details, output), do: %{details | whole_output: output <> whole}
  defp put_output_before(details, _output), do: details

  defp read(context, %{name: name, job_id: job_id}) do
    read = Keyword.get(Map.get(context, :failed_check_opts, []), :read, &CiLog.read/3)

    cond do
      ci_only(name) -> {:error, :ci_only}
      summary(name, Map.get(context.changes, :workflows, [])) -> {:error, :summary}
      is_nil(job_id) -> {:error, :no_job}
      repo = CiLog.repo_from_url(Map.get(context, :pr_url)) -> job(read.(repo, {:job, job_id}, failed_only: true, failed_tests: true, cwd: context.workspace))
      true -> {:error, :no_pull_request}
    end
  end

  defp job({:ok, %{jobs: [job | _rest]}}), do: {:ok, job}
  defp job({:ok, _read}), do: {:error, :no_job}
  defp job({:error, reason}), do: {:error, reason}

  defp header(context, planned) do
    head = context.ci_failure |> field(:commit_sha) |> short()
    lines = Enum.map_join(planned, fn {check, items} -> "- #{check.name}: #{Enum.map_join(items, "; ", &item_text/1)}\n" end)
    "What failed on GitHub#{if head, do: " on #{head}"}, run again on this run's commit:\n" <> lines <> "\n"
  end

  defp item_text({:ci_only, _name, why}), do: "can only be proved by CI (#{why})"
  defp item_text({:summary, _name, jobs}), do: "only adds up the results of #{Enum.join(jobs, ", ")}, so it is proved by them"
  defp item_text({:test_runners, names}), do: "all the tests of #{Enum.join(names, ", ")}, which the repository's manifest names for it"
  defp item_text({:test_files, by_runner}), do: Enum.map_join(by_runner, "; ", fn {name, files} -> "its failed test files of #{name}, #{Enum.join(files, ", ")}" end)
  defp item_text({:tests, files}), do: "its failed test files, #{Enum.join(files, ", ")}"
  defp item_text({:coverage, files}), do: "the modules below 100% coverage, in #{Enum.join(files, ", ")}"
  defp item_text({:shell, command}), do: "its failed step, `#{command}`"
  defp item_text({:unknown, why}), do: "no way to run it: #{why}"

  # One `mix test` of every failed test file, one `mix cover.changed` of every module below 100%,
  # then each failed step's line, each once.
  defp commands(items) do
    tests = items |> Enum.flat_map(&match_list(&1, :tests)) |> Enum.uniq()
    coverage = items |> Enum.flat_map(&match_list(&1, :coverage)) |> Enum.uniq()

    [
      if(tests != [], do: "mix test " <> Enum.join(tests, " ")),
      if(coverage != [], do: "mix cover.changed " <> Enum.map_join(coverage, " ", &"--file #{&1}"))
    ]
    |> Enum.reject(&is_nil/1)
    |> Kernel.++(for {:shell, command} <- items, do: command)
    |> Enum.uniq()
  end

  # Each test runner once, with the files it runs or `:all`: all its tests when a check needs them.
  defp runners(items) do
    whole = items |> Enum.flat_map(&match_list(&1, :test_runners)) |> Enum.uniq()
    some = for {:test_files, by_runner} <- items, reduce: %{}, do: (files -> Map.merge(files, by_runner, fn _name, ours, theirs -> Enum.uniq(ours ++ theirs) end))
    Enum.map(whole, &{&1, :all}) ++ Enum.to_list(Map.drop(some, whole))
  end

  defp match_list({kind, names}, kind), do: names
  defp match_list(_item, _kind), do: []

  defp run_shells([], _shell, _deadline, output), do: {:done, output}

  defp run_shells([command | rest], shell, deadline, output) do
    output = output <> "$ " <> command <> "\n"

    case shell.(command, remaining(deadline)) do
      {:ok, {text, 0}} -> run_shells(rest, shell, deadline, output <> line_ended(text))
      {:ok, {text, status}} -> {:failed, output <> line_ended(text) <> "(exit status #{status})\n"}
      {:timeout, text} -> {:timeout, output <> line_ended(text)}
      {:error, reason} -> {:failed, output <> "(could not run: #{FailureCause.describe(reason)})\n"}
    end
  end

  defp passed_line(items) do
    summaries =
      for({:summary, name, jobs} <- items, do: {name, jobs})
      |> Enum.map_join(fn {name, jobs} -> "; #{name} only adds up the results of #{Enum.join(jobs, ", ")}, so it counts as proved by them" end)

    case for({:ci_only, name, _why} <- items, do: name) do
      [] -> "(every failed check passed on this run's commit#{summaries})\n"
      names -> "(every failed check Symphony can run passed#{summaries}; #{Enum.join(names, ", ")} can only be proved by CI, so the push goes ahead and CI proves it)\n"
    end
  end

  defp remaining(deadline), do: max(deadline - System.monotonic_time(:millisecond), 1)

  defp line_ended(text), do: if(text == "" or String.ends_with?(text, "\n"), do: text, else: text <> "\n")

  defp field(%{} = map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  defp id(value) when is_integer(value), do: Integer.to_string(value)
  defp id(value) when is_binary(value) and value != "", do: value
  defp id(_value), do: nil

  defp short(sha) when is_binary(sha), do: String.slice(sha, 0, 8)
  defp short(_sha), do: nil
end
