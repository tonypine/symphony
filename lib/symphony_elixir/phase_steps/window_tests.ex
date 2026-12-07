defmodule SymphonyElixir.PhaseSteps.WindowTests do
  @moduledoc """
  The Window tests step of an implementation or rework run (TP-1554): Symphony's own machine step
  command (`SymphonyElixir.Config.Schema.Phases.window_tests_command/0`) that runs, in the QA VM, the
  tests that drive an app's window, which no run can launch on Symphony's host.

  Which tests exist, and which paths each covers, is declared in one place: the manifest
  (`manifest_path/0`), never inferred from file names. The tests are XCUITest classes in
  `macos/UITests` (one UI testing bundle, `SymphonyWindowTests`). Each entry names its `script` (the
  class's source file), what it tests in plain words (`title`, which the Inbox shows), the shell
  line that runs it from `macos/` (`run`, `xcodebuild test` on its class, as the Mac CI build runs
  it), the paths it covers (`covers`, globs where `**` spans folders) and, optionally, why it is `off` in the QA VM: an entry
  that does not pass on main there is never run. The step runs (`selected/1`) every entry whose
  script or covered path the change touches, every entry when the manifest itself changed, and is
  skipped with the reason when no entry covers the change (`skip_reason/1`). An entry that is off
  and covers the change (its script or a covered path) is never skipped quietly: the step ends could not run, naming it
  (`off_covering/1`). `SymphonyElixir.PhaseSteps.changes/1`
  reads the manifest with the changed files.

  A run of the step (`run/2`):

  1. builds the workspace's `HEAD` with the QA build (`SymphonyElixir.QaBuild.fetch/4`: the host
     command a QA pass's build uses, cached by tree, so the QA pass of the same head reuses it; a
     build that could not run before is tried again, once per run of the step);
  2. takes the QA VM (`SymphonyElixir.QaDriver.DevServerLease`, key `{worker_host, :desktop}`, which
     every `macos_app` QA pass holds for its whole pass), waiting while a QA pass holds it and
     saying so on the ticket's timeline, with the ticket that holds it;
  3. copies `HEAD` into a run directory of its own on the QA VM (`SymphonyElixir.QaDriver.SafeHost`
     checks the host first), makes the window tests' Xcode project there with XcodeGen
     (`macos/UITests/project.yml`) and runs each selected test's `run` line (`xcodebuild test` on
     its XCUITest class) from `macos/`, with the Mac CI build's environment: the pinned Xcode as
     `DEVELOPER_DIR` (the VM's selected Xcode, said in the output, when it lacks it) and the built
     app's path as `TEST_RUNNER_SYMPHONY_QA_APP`, which `xcodebuild` hands the test runner as
     `SYMPHONY_QA_APP`.

  Every script's output is the step's output. All passing passes the step. A failing test the base
  branch does not run in the QA VM is the change's own (TP-1569): the manifest at the change's
  merge-base with the base branch (read with `git show`) lacks it or has it off, so the change turned
  it on, or changed its script while it is off there. Making it pass is the change's job and the base
  can't judge it, so the step fails back to its `on_fail` (`code`) without asking; when such a test
  fails beside others, it decides. Any other failing script is run again on the merge-base: when one
  of the failing scripts passes there, the change broke it, and the step fails back to its `on_fail`
  with the output, as a failing `swift test` does. When every failing script fails on the base too,
  the fault is the VM's or the base's, not the change's, which is how the step rechecks that a script
  passes on main in the VM before it ever blames a change for it.

  When tests failed, the output ends with what each printed in the QA VM (its last lines, and the
  same on the base when it ran there), which the code step's prompt carries, and the step's
  `step.completed`, failed or paused, names each failing test in its `reason` and keeps them in
  `failures` (`details/1`).

  The step never passes by default. When it could not run (no QA VM is set up, the VM is unreachable
  or refused, the build could not run there, a tool is missing, the scripts fail on the base too, or
  a test the change needs is off), it answers `{:ask, output, question}`: the step ends `paused` on a
  Question the Director's Inbox shows, naming the cause as it is (`question/3`: the VM, the base
  branch, or the off test), and the run stops before Hand off, so nothing is pushed. The answer runs
  it again, or sends the person's words back to the code step. A build that failed
  (`:failed`, the change's) fails the step back to the code step with the build's output.
  """

  require Logger

  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.PhaseSteps.StepAnswer
  alias SymphonyElixir.QaAgent.Selection
  alias SymphonyElixir.{QaBuild, Workspace}
  alias SymphonyElixir.QaDriver.{Checks, DevServerLease, Remote, SafeHost}

  @manifest_path "macos/Tests/window-tests.json"
  @output_limit 400_000
  @use "window tests"
  @printed_lines 12
  @printed_chars 1_200
  @failures_max 10
  @title "Window tests"
  @run_again "Run it again"
  @why_chars 600

  # Runs one test in the commit unpacked in `$1`: from its `macos/` folder, with the pinned Xcode as
  # the Mac CI build has it, once XcodeGen has made the window tests' project (macos/UITests), and
  # says how the test ended. A QA VM that can't run it says why.
  @run_script """
  cd "$1/macos" 2>/dev/null || { printf 'symphony-qa-window-setup:the commit has no macos folder\\n'; exit 0; }
  if dev=$(sh ../scripts/ci/xcode-developer-dir.sh 2>&1); then
    export DEVELOPER_DIR="$dev"
  else
    printf '(the QA VM lacks the pinned Xcode, so the test runs with its selected Xcode: %s)\\n' "$dev"
  fi
  for tool in xcodebuild xcodegen; do
    command -v "$tool" > /dev/null 2>&1 || { printf 'symphony-qa-window-setup:the QA VM has no %s\\n' "$tool"; exit 0; }
  done
  if [ -f UITests/project.yml ]; then
    gen=$(xcodegen generate --spec UITests/project.yml --quiet 2>&1) ||
      { printf 'symphony-qa-window-setup:xcodegen could not make the window tests project: %s\\n' "$(printf '%s' "$gen" | tail -c 300)"; exit 0; }
  fi
  /bin/sh -c "$2" 2>&1
  printf '\\nsymphony-qa-window-exit:%s\\n' "$?"
  """

  @typedoc """
  One declared window test: the script, what it tests in plain words, the shell line that runs it from `macos/`, the globs of the
  paths it covers and, when set, why it is off in the QA VM.
  """
  @type entry :: %{script: String.t(), title: String.t(), run: String.t(), covers: [String.t()], off: String.t() | nil}

  @typedoc "A workspace's manifest, read (`parse/1`): its entries, or why it can't be read."
  @type manifest :: {:ok, [entry()]} | {:error, String.t()}

  @typedoc "What `run_entries/4` answers, as a command's result or a Question to pause on."
  @type result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:ask, String.t(), map()}

  @typedoc """
  One test that failed in the QA VM, as the step's `step.completed` keeps it (`failures`): its
  script and title, its exit status and the last lines it printed, and the same on the base branch
  when it ran there (`base`).
  """
  @type failure :: %{
          required(:script) => String.t(),
          required(:title) => String.t(),
          required(:exit_status) => non_neg_integer(),
          optional(:printed) => String.t(),
          optional(:base) => %{required(:exit_status) => non_neg_integer(), optional(:printed) => String.t()}
        }

  @typedoc """
  What `run/2` answers the step runner: `run_entries/4`'s result, and when tests failed, with what
  the step's `step.completed` says of them (`details/1`: `reason` and `failures`).
  """
  @type run_result :: result() | {:ok, {String.t(), integer()}, map()} | {:ask, String.t(), map(), map()}

  @doc "Where a workspace declares its window tests."
  @spec manifest_path() :: String.t()
  def manifest_path, do: @manifest_path

  @doc """
  Reads the manifest's text: a JSON object whose `tests` list holds one object per test, with
  `script`, `title`, `run` and `covers` (a list), and an optional `off`.
  """
  @spec parse(String.t()) :: manifest()
  def parse(text) when is_binary(text) do
    case Jason.decode(text) do
      {:ok, %{"tests" => tests}} when is_list(tests) -> entries(tests, [])
      {:ok, _other} -> {:error, "#{@manifest_path} has no `tests` list"}
      {:error, _reason} -> {:error, "#{@manifest_path} is not JSON"}
    end
  end

  defp entries([], acc), do: {:ok, Enum.reverse(acc)}

  defp entries([%{"script" => script, "title" => title, "run" => run, "covers" => covers} = test | rest], acc)
       when is_binary(script) and is_binary(title) and is_binary(run) and is_list(covers) do
    off = Map.get(test, "off")

    if Enum.all?(covers, &is_binary/1) and (is_nil(off) or is_binary(off)),
      do: entries(rest, [%{script: script, title: title, run: run, covers: covers, off: off} | acc]),
      else: {:error, "#{@manifest_path}: the test #{script} has a `covers` that is not a list of paths, or an `off` that is not a text"}
  end

  defp entries([_test | _rest], _acc), do: {:error, "#{@manifest_path}: every test needs a `script`, a `title`, a `run` and a `covers` list"}

  @doc """
  The tests `changes` selects: those on in the QA VM whose script, or a path they cover, changed,
  and every one on when the manifest itself changed. None without a readable manifest.
  """
  @spec selected(map()) :: [entry()]
  def selected(%{window_tests: {:ok, entries}, changed: changed}) do
    Enum.filter(entries, &(is_nil(&1.off) and (@manifest_path in changed or covers?(&1, changed))))
  end

  def selected(_changes), do: []

  defp covers?(entry, changed), do: Enum.any?(changed, fn path -> path == entry.script or Enum.any?(entry.covers, &Selection.glob_match?(path, &1)) end)

  @doc """
  The tests that are off in the QA VM and cover `changes` (their script or a path they cover). The
  step never skips them: it can't run them, so it stops and says so. A change to the manifest alone
  is not one of them, so a change that turns one test on runs it without stopping for those still off.
  """
  @spec off_covering(map()) :: [entry()]
  def off_covering(%{window_tests: {:ok, entries}, changed: changed}) do
    Enum.filter(entries, &(is_binary(&1.off) and covers?(&1, changed)))
  end

  def off_covering(_changes), do: []

  @doc """
  Why the step is skipped for `changes`, else nil: the workspace declares no window tests, or
  nothing a test covers changed. A change a test that is off in the QA VM covers is not a skip: the
  step can't run that test, so it ends could not run (`run/2`), and the run never hands off with a
  window test unrun. A manifest that can't be read is not a skip either: the step runs and fails,
  naming why.
  """
  @spec skip_reason(map()) :: String.t() | nil
  def skip_reason(%{window_tests: {:error, _why}}), do: nil

  def skip_reason(%{window_tests: {:ok, _entries}} = changes) do
    if selected(changes) == [] and off_covering(changes) == [], do: "nothing a window test covers changed"
  end

  def skip_reason(_changes), do: "the workspace declares no window tests (#{@manifest_path})"

  @doc """
  Runs the selected tests of `context` (a step runner context with `changes`) in the QA VM, within
  `timeout_ms` (see the moduledoc). `context.window_tests_opts` overrides what it works through:
  `:plan` (`repo_key -> {:ok, plan} | :none`, default `SymphonyElixir.QaBuild.plan/1`), `:fetch`
  (`SymphonyElixir.QaBuild.fetch/4`), `:lease` (the lease manager, default `DevServerLease`), `:host`
  (`worker_host -> host`, default `SymphonyElixir.QaDriver.Remote.host/1`), `:local_uuid` (as
  `SafeHost.open/3`) and `:git` (`fn args, cwd -> {output, status}`).
  """
  @spec run(map(), pos_integer()) :: run_result()
  def run(%{changes: %{window_tests: {:error, why}}}, _timeout_ms), do: {:ok, {"The window tests could not be read: #{why}.\n", 1}}

  def run(context, timeout_ms) do
    case run_judged(context, selected(context.changes), off_covering(context.changes), timeout_ms) do
      {result, []} -> result
      {{:ok, done}, failures} -> {:ok, done, details(failures)}
      {{:ask, output, question}, failures} -> {:ask, output, question, details(failures)}
      {result, _failures} -> result
    end
  end

  @doc """
  Runs `tests` in the QA VM as `run/2` does, and ends could not run, naming them, when `off` (tests
  that are off in the QA VM) is not empty. `run/2` runs the tests the change selects; a CI Fix run's
  failed-check step (`SymphonyElixir.PhaseSteps.FailedCheck`) runs the ones that failed on GitHub.
  """
  @spec run_entries(map(), [entry()], [entry()], pos_integer()) :: result()
  def run_entries(context, tests, off, timeout_ms), do: context |> run_judged(tests, off, timeout_ms) |> elem(0)

  # The result, with the tests that failed in the QA VM (`t:failure/0`), none when none did.
  defp run_judged(context, tests, off, timeout_ms) do
    opts = Map.get(context, :window_tests_opts, [])
    deadline = System.monotonic_time(:millisecond) + timeout_ms

    {result, failures} =
      case if(tests == [], do: {:done, "", 0}, else: run_tests(context, tests, opts, deadline)) do
        {:judged, result, failures} -> {result, failures}
        result -> {result, []}
      end

    {answer(context, result, off), failures}
  end

  defp answer(context, result, off) do
    case {result, off} do
      {{:done, output, 0}, [_ | _]} ->
        ask(context, output, :off, off_why(off))

      {{:done, output, status}, _off} ->
        {:ok, {output, status}}

      {{:timeout, output}, _off} ->
        {:timeout, output}

      {{:base_fault, why, output}, off} ->
        ask(context, output, :base, with_off(why, off))

      {{:could_not_run, why, output}, off} ->
        ask(context, output, :vm, with_off(why, off))
    end
  end

  defp ask(context, output, cause, why), do: {:ask, could_not_run_output(output, why), question(context, cause, why)}

  # A stop for another cause still names the off tests the change needs, so the answer covers both.
  defp with_off(why, []), do: why
  defp with_off(why, off), do: why <> "; and " <> off_why(off)

  # The tests the change needs that the QA VM can't run yet: the run stops rather than hand off
  # with them unrun.
  defp off_why(off) do
    names = Enum.map_join(off, "; ", &"the #{&1.title} (#{&1.off})")
    "the change touches what a window test covers that is off in the QA VM until it passes on main there: #{names}"
  end

  # A remote run on a macOS host runs them as the host's desktop jobs
  # (`SymphonyElixir.Runner.DesktopJobs`); any other, in the QA VM.
  defp run_tests(context, tests, opts, deadline) do
    case Keyword.get(opts, :desktop_jobs) do
      nil -> run_in_vm(context, tests, opts, deadline)
      run -> run.(context, tests, deadline)
    end
  end

  defp run_in_vm(context, tests, opts, deadline) do
    git = Keyword.get(opts, :git, &default_git/2)

    with {:ok, plan} <- plan(context, opts),
         {:ok, head} <- rev(context.workspace, ["rev-parse", "HEAD"], git, "read the commit to test"),
         {:ok, app} <- build(context, head, opts, "this change"),
         job = %{sha: head, app: app, tests: tests, deadline: deadline},
         {:ok, results, output} <- on_vm(plan, context, opts, fn -> scripts(plan, context, job, opts) end) do
      header = "Window tests in the QA VM, on #{short(head)} (the app: #{app})\n"
      judge(context, plan, results, header <> output, opts, deadline)
    end
  end

  defp plan(context, opts) do
    case Keyword.get(opts, :plan, &QaBuild.plan/1).(context.repo_key) do
      {:ok, plan} -> {:ok, plan}
      :none -> {:could_not_run, "no QA VM that builds the app is set up for this repository", ""}
    end
  end

  # The base is the merge-base with `origin/<base_branch>`, as the changed files read it.
  defp base(context, git) do
    rev(context.workspace, ["merge-base", "HEAD", "origin/" <> (Map.get(context, :base_branch) || "main")], git, "read the base branch's commit")
  end

  defp rev(workspace, args, git, doing) do
    case git.(args, workspace) do
      {output, 0} -> {:ok, String.trim(to_string(output))}
      {output, status} -> {:could_not_run, "Symphony could not #{doing} (git exited #{status}: #{String.slice(String.trim(to_string(output)), 0, 200)})", ""}
    end
  end

  # The QA build of `sha`: its app on the QA VM. A build the change broke fails the step back to the
  # code; one the VM could not run, or a builder that is not running, could not run. Each run of the
  # step asks again for a build that could not run before, as a QA pass does.
  defp build(context, sha, opts, what) do
    ticket = %{identifier: Map.get(context, :identifier) || context.issue_id, issue_id: context.issue_id}

    case Keyword.get(opts, :fetch, &QaBuild.fetch/4).(context.repo_key, sha, ticket, ask_again: true) do
      %{status: :ready, app: app} ->
        {:ok, app}

      %{status: :failed} = record ->
        {:done, "The QA build of #{what} (#{short(sha)}) failed: `#{record[:command]}` exited #{record[:exit_status]}.\n#{record[:output]}\n", 1}

      %{status: :unavailable, reason: reason} ->
        {:could_not_run, "the QA build of #{what} could not run in the QA VM: #{reason}", ""}

      _none ->
        {:could_not_run, "Symphony's QA builder is not running, so #{what} was not built in the QA VM", ""}
    end
  end

  # Holds the QA VM while `fun` runs, waiting while a QA pass holds it, and says on the ticket's
  # timeline whom it waits for.
  defp on_vm(plan, context, opts, fun) do
    server = Keyword.get(opts, :lease, DevServerLease)
    key = {plan.worker_host, :desktop}
    me = self()

    case DevServerLease.holder(server, key) do
      %{pid: pid} = holder when pid != me ->
        waits = "Window tests wait for the QA VM: #{holder.ticket || "another ticket"}'s #{DevServerLease.use_of(holder)} is using it."
        Logger.info("#{waits} issue_id=#{context.issue_id} issue_identifier=#{Map.get(context, :identifier)}")
        note(context, waits)

      _free ->
        :ok
    end

    :ok = DevServerLease.acquire(server, key, %{pid: me, issue_id: context.issue_id, ticket: Map.get(context, :identifier), use: @use}, heartbeat_ms: 30_000)

    try do
      hold_desktop(plan, opts, fun)
    after
      DevServerLease.release(server, me)
    end
  end

  # The QA host's own desktop lock too, which a coding run's desktop jobs there take
  # (`Remote.hold_desktop/2`): none on a test's host.
  defp hold_desktop(plan, opts, fun) do
    host = Keyword.get(opts, :host, &Remote.host/1).(plan.worker_host)

    case Map.get(host, :hold_desktop) do
      nil ->
        fun.()

      hold ->
        case hold.() do
          {:ok, desktop} ->
            try do
              fun.()
            after
              Port.close(desktop)
            end

          {:error, reason} ->
            {:could_not_run, "the QA VM's desktop stayed in use by a coding run's desktop job: #{reason}", ""}
        end
    end
  end

  # Through the walker's sink, so a remote run's wait reaches the ticket with its reports.
  defp note(context, text), do: context.sink.record_event(context, "note", %{text: text, status: true}, [])

  # Runs the job's `tests` on its commit `sha` in a run directory of their own on the QA VM, one
  # after the other, with the app built for it (`app`), until `deadline`.
  defp scripts(plan, context, job, opts) do
    host = Keyword.get(opts, :host, &Remote.host/1).(plan.worker_host)
    scratch = Checks.private_dir("window-tests")

    try do
      case SafeHost.open(host, plan.worker_host, [scratch_dir: scratch, user: @title] ++ Keyword.take(opts, [:local_uuid])) do
        {:ok, dir} -> in_dir(host, Map.merge(job, %{dir: dir, scratch: scratch}), context, opts)
        {:error, {code, message}} -> {:could_not_run, "the QA VM could not be used (#{code}): #{message}", ""}
      end
    after
      File.rm_rf(scratch)
    end
  end

  defp in_dir(host, job, context, opts) do
    src = Path.join(job.dir, "src")
    tar = Path.join(job.scratch, "src.tar")

    with :ok <- archive(context.workspace, job.sha, tar, Keyword.get(opts, :git, &default_git/2)),
         :ok <- ship(host, tar, src) do
      run_each(host, %{job | dir: src}, job.tests, [], "")
    end
  after
    host.cleanup.(job.dir)
  end

  defp archive(workspace, sha, tar, git) do
    case git.(["archive", "--format=tar", "-o", tar, sha], workspace) do
      {_output, 0} -> :ok
      {output, status} -> {:could_not_run, "git archive of #{short(sha)} failed (exit #{status}): #{String.slice(to_string(output), 0, 200)}", ""}
    end
  end

  defp ship(host, tar, src) do
    case host.ship.(tar, src) do
      :ok -> :ok
      {:error, reason} -> {:could_not_run, "the commit could not be copied to the QA VM: #{reason}", ""}
    end
  end

  # `job.dir` is the commit's folder on the QA VM.
  defp run_each(_host, _job, [], results, output), do: {:ok, Enum.reverse(results), output}

  defp run_each(host, job, [test | rest], results, output) do
    remaining = max(job.deadline - System.monotonic_time(:millisecond), 1)
    args = ["-c", @run_script, "sh", job.dir, test.run]
    # Not a `$ ` line: the step's reason names the step's own command and the summary line.
    output = output <> "\n== #{test.script} (in macos/: #{test.run})\n"

    case host.cmd.("/bin/sh", args, timeout_ms: remaining, output_limit: @output_limit, remote_env: [{"TEST_RUNNER_SYMPHONY_QA_APP", job.app}]) do
      {:ok, {text, 0}} ->
        case ended(text) do
          {:exit, status, printed} ->
            run_each(host, job, rest, [{test, status, printed} | results], output <> printed <> status_line(status))

          {:setup, why} ->
            {:could_not_run, why, output <> text}

          :unsaid ->
            {:could_not_run, "the QA VM ended the #{test.title} without saying how", output <> text}
        end

      {:ok, {text, status}} ->
        {:could_not_run, "the QA VM could not be reached or could not run the #{test.title} (exit #{status})", output <> text}

      {:error, :timeout} ->
        {:timeout, output <> "(#{test.script} gave no result before the step's timeout)\n"}

      {:error, reason} ->
        {:could_not_run, "the QA VM could not run the #{test.title}: #{inspect(reason)}", output}
    end
  end

  # The exit line comes after a newline of its own, which is not the test's.
  defp ended(text) do
    cond do
      match = Regex.run(~r/^symphony-qa-window-setup:(.+)$/m, text) ->
        {:setup, Enum.at(match, 1)}

      match = Regex.run(~r/\nsymphony-qa-window-exit:(\d+)\n?\z/, text, return: :index) ->
        [{start, _length}, {at, length}] = match
        {:exit, text |> binary_part(at, length) |> String.to_integer(), text |> binary_part(0, start) |> line_ended()}

      true ->
        :unsaid
    end
  end

  defp line_ended(text), do: if(text == "" or String.ends_with?(text, "\n"), do: text, else: text <> "\n")

  defp status_line(0), do: "(passed)\n"
  defp status_line(status), do: "(failed: exit status #{status})\n"

  # Every test passed: the step passes. A failing test that is the change's own (`own?/2`) fails the
  # step back to the code without asking the base. Any other failing test is run again on the base:
  # one that passes there was broken by the change (back to the code); all failing there too is the
  # VM's or the base's fault, so the step could not run. Whatever it ends in, it carries the failing
  # tests and what each printed (`{:judged, result, failures}`).
  defp judge(context, plan, results, output, opts, deadline) do
    case for({test, status, printed} <- results, status != 0, do: failure(test, status, printed)) do
      [] -> {:done, output, 0}
      failing -> judged(failing, judge_failing(context, plan, failing, output, opts, deadline))
    end
  end

  defp judge_failing(context, plan, failing, output, opts, deadline) do
    git = Keyword.get(opts, :git, &default_git/2)

    case base(context, git) do
      {:ok, base} ->
        on_base = base_entries(context.workspace, base, git)

        case Enum.filter(failing, &own?(&1.test, on_base)) do
          [] -> on_base(context, plan, base, failing, output, opts, deadline)
          own -> {:own, output <> own_line(own)}
        end

      {:could_not_run, why, more} ->
        {:could_not_run, why, output <> more}
    end
  end

  # The step's result with the failing tests, their summary at the end of its output, where the
  # code step's prompt (which carries the output's last lines) and the person both read it.
  defp judged(failing, {:own, output}), do: {:judged, {:done, output <> summary(failing), 1}, failures(failing)}
  defp judged(_failing, {:verdict, failing, {:done, output, status}}), do: {:judged, {:done, output <> summary(failing), status}, failures(failing)}
  defp judged(_failing, {:verdict, failing, {:base_fault, why, output}}), do: {:judged, {:base_fault, why, output <> summary(failing)}, failures(failing)}
  defp judged(failing, {:could_not_run, why, more}), do: {:judged, {:could_not_run, why, more}, failures(failing)}
  defp judged(failing, {:base_fault, why, more}), do: {:judged, {:base_fault, why, more <> summary(failing)}, failures(failing)}
  defp judged(failing, {:timeout, more}), do: {:judged, {:timeout, more}, failures(failing)}

  defp failure(test, status, printed), do: %{test: test, status: status, printed: printed}

  # A failing test is the change's own when the base branch does not run it in the QA VM: its
  # manifest there lacks it or has it off, and the change turned it on or changed its script while
  # it is off. The base can't judge a test it doesn't run, and making it pass is the change's job.
  defp own?(test, on_base) do
    case Enum.find(on_base, &(&1.script == test.script)) do
      nil -> true
      base -> is_binary(base.off)
    end
  end

  # The base branch's manifest: none when it has none, or one it can't read (a test it can't name
  # is not one it runs).
  defp base_entries(workspace, base, git) do
    with {text, 0} <- git.(["show", "#{base}:#{@manifest_path}"], workspace),
         {:ok, entries} <- parse(to_string(text)) do
      entries
    else
      _none -> []
    end
  end

  defp own_line(own) do
    names = Enum.map_join(own, ", ", & &1.test.script)
    them = if length(own) == 1, do: "it", else: "them"

    "\nFailed: #{names}. The base branch does not run #{them} in the QA VM (off or not in its list of window tests), " <>
      "so making #{them} pass is this change's own work.\n"
  end

  defp on_base(context, plan, base, failing, output, opts, deadline) do
    tests = Enum.map(failing, & &1.test)

    with {:ok, app} <- base_build(context, base, opts),
         job = %{sha: base, app: app, tests: tests, deadline: deadline},
         {:ok, base_results, base_output} <- on_vm(plan, context, opts, fn -> scripts(plan, context, job, opts) end) do
      failing = with_base(failing, base_results)
      {:verdict, failing, verdict(failing, base_results, output <> "\n-- The failing tests again, on the base branch (#{short(base)}):\n" <> base_output)}
    else
      {:could_not_run, why, more} -> {:could_not_run, why, output <> more}
      {:base_fault, why, more} -> {:base_fault, why, output <> more}
      {:timeout, more} -> {:timeout, output <> "\n-- The failing tests again, on the base branch:\n" <> more}
    end
  end

  defp with_base(failing, base_results) do
    for failure <- failing do
      # The base ran every failing test, or the step could not run.
      {_test, status, printed} = Enum.find(base_results, fn {test, _status, _printed} -> test.script == failure.test.script end)
      Map.put(failure, :base, %{status: status, printed: printed})
    end
  end

  defp verdict(failing, base_results, output) do
    case for({test, 0, _printed} <- base_results, do: test.script) do
      [] ->
        titles = Enum.map_join(failing, ", ", & &1.test.title)
        {:base_fault, "the #{titles} also fails in the QA VM on the base branch, so the fault is the VM's or the base's, not this change's", output}

      passing ->
        names = Enum.map_join(failing, ", ", & &1.test.script)
        {:done, output <> "\nFailed: #{names}. Broken by this change: #{Enum.join(passing, ", ")} passes on the base branch.\n", 1}
    end
  end

  # What each failing test printed, its last lines, for the code step and the person.
  defp summary(failing) do
    tests =
      Enum.map_join(Enum.take(failing, @failures_max), "", fn failure ->
        "- the #{failure.test.title} (#{failure.test.script}), exit status #{failure.status}:\n" <>
          indent(last_lines(failure.printed)) <> base_summary(Map.get(failure, :base))
      end)

    "\nWhat each failing test printed in the QA VM:\n" <> tests
  end

  defp base_summary(nil), do: ""
  defp base_summary(%{status: status, printed: printed}), do: "  on the base branch, exit status #{status}:\n" <> indent(last_lines(printed))

  defp indent(""), do: "    (it printed nothing)\n"
  defp indent(text), do: text |> String.split("\n") |> Enum.map_join("", &"    #{&1}\n")

  # The last lines a test printed, bounded.
  defp last_lines(printed) do
    printed
    |> String.split(["\r\n", "\n"])
    |> Enum.reject(&(String.trim(&1) == ""))
    |> Enum.take(-@printed_lines)
    |> Enum.join("\n")
    |> String.slice(-@printed_chars, @printed_chars)
  end

  defp failures(failing) do
    for failure <- Enum.take(failing, @failures_max) do
      %{script: String.slice(failure.test.script, 0, 500), title: String.slice(failure.test.title, 0, 500), exit_status: failure.status}
      |> put_printed(failure.printed)
      |> put_base(Map.get(failure, :base))
    end
  end

  # A test that printed nothing has no `printed`: the ledger keeps no blank text.
  defp put_printed(failure, printed) do
    case last_lines(printed) do
      "" -> failure
      lines -> Map.put(failure, :printed, lines)
    end
  end

  defp put_base(failure, nil), do: failure
  defp put_base(failure, %{status: status, printed: printed}), do: Map.put(failure, :base, put_printed(%{exit_status: status}, printed))

  @doc """
  What the step's `step.completed` says of the tests that failed in the QA VM, whether it ended
  failed or paused on its Question: `reason`, one line naming each test (its title and script) and
  how it ended, and `failures` (`t:failure/0`), each with the last lines it printed.
  """
  @spec details([failure()]) :: %{reason: String.t(), failures: [failure()]}
  def details(failures) do
    named =
      Enum.map_join(failures, "; ", fn failure ->
        ended = "the #{failure.title} (#{failure.script}) exited #{failure.exit_status}"

        case Map.get(failure, :printed) do
          nil -> ended
          printed -> ended <> ": " <> (printed |> String.split("\n") |> List.last())
        end
      end)

    %{reason: StepAnswer.reason("Failed in the QA VM: " <> named), failures: failures}
  end

  # The base branch that does not build in the QA VM can't tell whose fault the failure is.
  defp base_build(context, base, opts) do
    case build(context, base, opts, "the base branch") do
      {:done, text, _status} -> {:base_fault, "the base branch (#{short(base)}) does not build in the QA VM", text}
      other -> other
    end
  end

  defp could_not_run_output(output, why), do: output <> "\n(could not run: #{why})\n"

  @doc """
  The Question the step pauses on when it could not run, for its `cause`, with `why` in plain
  words. Neither answer passes the step: it runs again, or the person's words go to the code step.

  - `:vm`: the QA VM could not run the tests (unreachable, refused, no builder, a tool missing).
    Running them again, once the VM works, is recommended.
  - `:base`: the failing tests, each one the base branch runs in the QA VM, also fail there, or the
    base does not build there, so the QA VM or the base branch itself is at fault, not the change.
    Running them again, once either is fixed, is recommended. A failing test the base does not run
    is the change's own and never asks it.
  - `:off`: the change touches what a test covers that is off in the QA VM until it passes on main
    there. The VM is not at fault and running again stops again while the test stays off in the
    change's manifest, so sending it to the code step is recommended.
  """
  @spec question(map(), :vm | :base | :off, String.t()) :: map()
  def question(context, cause, why) do
    name = Map.get(context, :identifier) || "this ticket"
    problem = why |> PlainWords.scrub() |> String.slice(0, @why_chars)
    words = wording(cause, name)

    %{
      title: String.slice("#{name}: #{words.title}", 0, 120),
      question: words.question,
      why: words.why <> problem <> ". Symphony never counts a window test as passed without running it, so nothing was pushed.",
      if_unanswered: "#{name} stays paused before its hand off, and nothing is pushed.",
      recommendation_reason: words.reason,
      options: [
        %{
          label: @run_again,
          effect: "Symphony runs the window tests of #{name} again in the QA VM.",
          recommended: cause != :off,
          tradeoffs: [%{kind: "risk", text: words.again_risk}]
        },
        %{
          label: SymphonyElixir.PhaseSteps.back_to_code(),
          effect: "Symphony sends your answer to the run's code step, which works on #{name} again before the tests run.",
          recommended: cause == :off,
          tradeoffs: [%{kind: "cost", text: "The run goes back to writing the code, and the window tests run again after it."}]
        }
      ]
    }
  end

  defp wording(:vm, name) do
    %{
      title: "the window tests could not run in the QA VM",
      question: "The window tests of #{name} could not run in the QA VM, so the run stopped before it pushed anything. Should Symphony run them again?",
      why: "The change touches tests that drive an app window, and those run only in the QA VM. They could not run there: ",
      reason: "Once the QA VM works again, running the tests again lets the run hand off with them passed.",
      again_risk: "It stops here again while the QA VM still has the problem."
    }
  end

  defp wording(:base, name) do
    %{
      title: "the window tests fail without this change too",
      question:
        "The window tests of #{name} failed, and the main branch, without this change, fails them too or does not build in the QA VM, so the run stopped before it pushed anything. Should Symphony run them again?",
      why: "The change touches tests that drive an app window, and those run only in the QA VM. The main branch fails there too, so the QA VM or the main branch itself is broken, not this change: ",
      reason: "The fault is the QA VM's or the main branch's; once either is fixed, running the tests again lets the run hand off with them passed.",
      again_risk: "It stops here again while the QA VM or the main branch is still broken."
    }
  end

  defp wording(:off, name) do
    %{
      title: "a window test this change needs is turned off",
      question:
        "The change of #{name} touches what a window test checks, and that test is turned off in the QA VM until it is seen passing on the main branch there. The run stopped before it pushed anything. What should the run do?",
      why: "The QA VM works; the test is off, so Symphony cannot run it for this change: ",
      reason: "Running again stops again while the test is off; the code step can leave out what the test covers, or bring in the main branch once a later change turned the test on.",
      again_risk: "It stops here again while the test is still off in this change's list of window tests."
    }
  end

  defp short(sha), do: String.slice(sha, 0, 8)

  defp default_git(args, cwd), do: Workspace.safe_git(["-C", cwd | args], stderr_to_stdout: true)
end
