defmodule SymphonyElixir.PhaseSteps do
  @moduledoc """
  The step runner: walks a run's step list (`phases.<kind>.steps`,
  `SymphonyElixir.Config.Schema.Phases`, or for a coding run Symphony's central list,
  `SymphonyElixir.StepList`) and runs its **machine** steps itself, between agent turns.

  A step of the central list carries no command. A step bound to a box of the repository's manifest
  (`manifest` in the context, `SymphonyElixir.RepoManifest`) runs that box's entries that apply to
  the changed files on the run's host (`host` in the context): the static-check boxes through
  `SymphonyElixir.StaticChecks`, the tests' tiers through `SymphonyElixir.TestRunner` (the
  `last_failures` tier with the context's `last_failures`). A finding or a failing test fails it.
  The Format and lint step fixes first what the manifest's own fixes can
  (`SymphonyElixir.StaticChecks.run_fixing/4`, the ones `run_checks` runs) and commits the files they rewrote on the
  run's branch, so only what no tool settles goes back to the agent, and the steps after it run on the commit. A file
  that had uncommitted changes is formatted and left uncommitted, since its changes are the agent's to commit. The
  step's end names the files (`signal_details`: `formatted_files`). A `note` keeps what the fixes wrote before the
  commit, so a run cut off in between is resumed with a commit of those files alone (`recorded_fixes/2`).
  It is `skipped` when nothing of its box applies, and `skipped` as `empty: ...` when the manifest
  leaves its box empty, never passed; with no manifest at all it is `skipped` saying so. The
  central list's own steps (`findings`, `plan_checks`, `e2e_tests`, `failed_check`) run the
  commands of Symphony's own below.

  A machine step runs each of its commands (whose `when` is `always`), in order, in the ticket's workspace
  through the workspace command runner (`SymphonyElixir.Workspace.run_step_command/5`): a login
  shell with the step's `timeout_ms` for the whole step and the environment an agent child gets
  (`SymphonyElixir.AgentEnv`'s allow-list), plus the changed files of the workspace
  (`SYMPHONY_CHANGED_ELIXIR_FILES`, the Elixir source files and never `mix.lock`,
  `SYMPHONY_CHANGED_TEST_FILES`, `SYMPHONY_CHANGED_SWIFT_TEST_FILTER`). It records `step.started` and `step.completed` on the
  ticket's ledger through the context's sink (`SymphonyElixir.PhaseSteps.StepSink`), the output kept as a `step_output` artifact. A
  machine step has no agent session, so its output is all of its record.

  The outcome picks the next step (`run_machine_steps/3`):

  - `passed`: the next step in the list;
  - `failed` (a command exited non-zero): the step its `on_fail` names, the output carried to the
    next agent turn's prompt (`prompt_section/2`); a step with no `on_fail` ends the run;
  - no result (the timeout stopped it): the step runs again, up to its `no_result_limit` in a row
    (decision 3 of TP-1085: two); the last one ends the step `paused` on a Question
    (`SymphonyElixir.Questions.ask/3`) carrying the output's last lines and the ways forward: go on
    past the step, run it again, or the person's own words. The Question pauses the ticket, and its
    answer is what lets it run again;
  - a step of the central list with nothing of its box to run, as above, or an End-to-end tests
    step with no suite to run, is `skipped`, with the reason;
  - a step whose last run of the same commands passed on the head the workspace holds now, with
    nothing uncommitted then and now (`changes/1`'s `head` and `clean`), is `skipped` naming that
    pass: a run restarted on the same head goes on past it. A pass records the head it ran on
    (`head_sha`) only from a clean workspace, and so does a step that had nothing to run there
    (`skipped`, `empty`), which the push gate counts (`SymphonyElixir.RemoteRuns.GitEndpoint`); a failure or pause since (a person's "Run it again"
    answers a pause), another head or other commands run it again, and a step of Symphony's own
    commands below always runs;
  - a step of the central list whose last run in the same run, of the same commands, passed on an
    earlier clean head is `skipped` too when none of the files changed since that head (`git diff`
    in the workspace) is one it reads (`SymphonyElixir.StepList.Inputs`): "passed on these inputs at
    <head>; nothing it reads changed since";
  - the related tests, once they passed on a clean head of the ticket's branch, by the same commands, in this run
    or an earlier one, run only for the files changed since that head, and are `skipped` when no
    test relates to those: a small fix after a later step failed never pays for the whole tier again. They run for
    every changed file again once the base branch was merged in, or an input every step reads changed;
  - a step that ends `failed` says why on its `step.completed` (`reason`, `failure_reason/1`): the
    command that ended it, how it ended and the last line it printed. A test or checks step of the
    central list says it from what its runners read (`SymphonyElixir.PhaseSteps.StepSentence`):
    "1 test failed: test/a_test.exs:4", "2 credo issues in lib/x.ex", with its report beside it
    (`reason_detail`), which the app shows when the step unfolds. A command of Symphony's own
    may say more: the End-to-end tests step's `step.completed`, failed, names the suites that
    failed in its `reason` and keeps them, with what each printed, in `failures`
    (`SymphonyElixir.PhaseSteps.EndToEndTests.details/1`);
  - a Question a step paused on is the step's, never one the Director's Unblock answers
    (`SymphonyElixir.Questions.held_question?/1`), even when an option shares a label with one: any
    answer ends its pause and resumes the step as `machine_resume/1` says.

  One command is Symphony's own and runs in this process, not in a shell: the findings command
  (`Phases.findings_command/0`, `SymphonyElixir.PhaseSteps.Findings`) keeps the open findings by class
  as the step's output and, when a failure came back, ends the step `paused` on a Question before
  any code is written. A step that runs only that holds on to the run's slot. The failed-check
  command of a CI Fix run (`Phases.failed_check_command/0`, `SymphonyElixir.PhaseSteps.FailedCheck`)
  runs again what failed on GitHub: the test runners the repository's manifest names for the check
  (`ci[].test_runners`), else what the check's own result names, its shell lines
  through the step's runner; a run sent for no failed check skips it. The End-to-end tests command
  (`Phases.e2e_tests_command/0`, `SymphonyElixir.PhaseSteps.EndToEndTests`) runs the end-to-end
  suites of the products the change touches, those that need the desktop as the host's desktop
  jobs and the others through the step's runner. A walk may bring
  commands of its own the same way (`builtins` in the context): the QA pass's
  (`Phases.qa_commands/0`, `SymphonyElixir.QaAgent.Steps`) run with the QA host the pass holds, one
  step at a time (`run_machine_step/3`).

  A delegated or orchestrated step is an agent turn the agent runner starts
  (`SymphonyElixir.AgentRunner`): this module says which step comes next (`next/3`), what the turn's
  prompt says of its step (`prompt_section/3`), records the step's start (`record_turn_started/2`)
  and reads how it ended once the turn is over, from the ticket's record and never from Linear:

  - a delegated step ends when the agent records `step.completed` for it through `ticket_record`
    (`agent_outcome/3`); a turn that ends without it is retried once with a reminder, then the step
    ends `failed` back to itself with why as its `reason` (`record_turn_completed/4`);
  - an orchestrated step ends with the answer its agent writes to the file the prompt names
    (`answer_path/2`), checked against the step's `answer` (`check_answer/2`); one that misses it
    is retried once, the refused answer still in the file, then the step ends `failed` with why as its `reason`; a good answer is the
    step's `answer` on its `step.completed` (`SymphonyElixir.PhaseSteps.StepAnswer`), never a `note`;
  - either one pauses on the Questions its agent asks through the question tool (`asked_questions/2`):
    the step ends `paused` with a Question's id, the run stops its session and waits for every
    answer, which resume it on the same step with the questions, the options picked and the words
    verbatim in the prompt. A machine step paused at its no-result cap resumes as its answer
    says (`machine_resume/1`). A run that is gone by then leaves the next run to resume the step
    (`resume_point/2`).

  Either agent step's `step.completed` carries its slice of the session transcript as a `transcript`
  artifact (`SymphonyElixir.PhaseSteps.Transcript`): the lines of the turns it ran, which the agent
  runner hands over as `transcript_lines`. Symphony's own record of the step's end carries them as it
  is written; an end the agent recorded mid-turn gets them once the turn is over
  (`keep_agent_transcript/3`).
  """

  require Logger

  alias SymphonyElixir.{Artifacts, CheckProof, CheckSearch, ChecksHold, CommandOutput}
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.PhaseSteps.{EndToEndTests, FailedCheck, Findings, StepAnswer, StepSentence, Transcript}
  alias SymphonyElixir.{ProjectFiles, QaPreCheck, RepoManifest, StaticChecks, StepList}
  alias SymphonyElixir.{PromptSafety, Questions}
  alias SymphonyElixir.RemoteRuns.{Control, TicketContext}
  alias SymphonyElixir.Runner.{MemoryKills, SecretRedaction}
  alias SymphonyElixir.StepList.Inputs
  alias SymphonyElixir.StepList.Step, as: ListStep
  alias SymphonyElixir.{TestRunner, TicketEvents, TicketJourney, ToolNames, WaiverRequests, Workspace}

  @output_max_bytes 512 * 1024
  # What is kept of the command that failed in it: its `$ <command>` line stays in the last half of that.
  @failed_command_max_bytes 192 * 1024
  # The most of a failed step's whole output its artifact holds: a run that takes over reads it with the
  # ticket's context, which is bounded (`SymphonyElixir.RemoteRuns.TicketContext.cap/2`).
  @whole_output_max_bytes 2 * 1024 * 1024
  @prompt_output_bytes 12_000
  # The files of a merged base branch a prompt names.
  @merged_files_named_max 30
  # The signal of the note that says the base branch was merged in after a step failed (`record_base_merged/4`).
  @base_merged_signal "base_merged_after_failure"
  @end_line ~r/^\((exit status \d+|stopped: .*|could not run: .*)\)$/
  @reason_command 80
  @question_lines 6
  @question_chars 400
  @command_max 2_000
  # What Symphony commits the files the repository's own fixes rewrote with, and the most of them a step's end names.
  @format_commit "style: apply the repository's format and lint fixes"
  @formatted_files_max 100
  # The signal of the note that names what those fixes rewrote, before the commit (`record_fixes/3`).
  @fixes_written_signal "fixes_written"
  # The most of a failed box step's report its `step.completed` carries (`reason_detail`).
  @reason_detail_max_bytes 4_000
  @failed_files_max 100
  @failed_tests_max 100
  @failed_test_max 500
  @ended "end"
  @ended_title "the end of the run"
  @go_on "Go on past it"
  @run_again "Run it again"
  @answer_max_bytes 64 * 1024
  # The changed-files script's lines that are not a changed file.
  @listing_statuses ["T", "Y", "H", "C"]
  @no_manifest "the run has no repository manifest (.symphony/manifest.yml) to take the step's commands from"
  # The steps of the central list that run a command of Symphony's own, by id.
  @own_commands %{
    "findings" => Phases.findings_command(),
    "plan_checks" => Phases.checks_command(),
    "e2e_tests" => Phases.e2e_tests_command(),
    "failed_check" => Phases.failed_check_command()
  }
  @back_to_code "Send it back to the code"
  # The files changed between the head a step passed on and the workspace's head, both sides of a rename.
  @changed_since_script ~S(git diff --name-only --no-renames -z "$SYMPHONY_PASSED_HEAD" HEAD)
  # The same, without the ones that are gone, when both heads stand on the same commit of the base branch.
  @changed_on_same_base_script """
  base=$(git merge-base HEAD "origin/$SYMPHONY_BASE_BRANCH") &&
    [ "$(git merge-base "$SYMPHONY_PASSED_HEAD" "origin/$SYMPHONY_BASE_BRANCH")" = "$base" ] &&
    git diff --name-only --no-renames --diff-filter=d -z "$SYMPHONY_PASSED_HEAD" HEAD
  """
  # What the changed-files script prints: one `<status>\t<path>` line a change (`D` a deletion),
  # then `T\t<path>` for each test file the workspace tracks,
  # `Y\t<base64>` with each of its GitHub workflow files, which the failed-check step reads,
  # `H\t<sha>` with the head commit and `C\tclean` when nothing is uncommitted (`git status`).
  # Git escapes no name with `-z`, whose NULs are the line ends here; a line end inside a name is a NUL.
  @changes_script """
  as_lines() { LC_ALL=C tr '\\000\\012' '\\012\\000'; }
  base=$(git merge-base HEAD "origin/$SYMPHONY_BASE_BRANCH" 2>/dev/null || git rev-parse HEAD 2>/dev/null)
  if [ -n "$base" ]; then git diff --name-status --no-renames -z "$base" 2>/dev/null | as_lines | LC_ALL=C paste - -; fi
  git ls-files --others --exclude-standard -z 2>/dev/null | as_lines | LC_ALL=C sed 's/^/A\t/'
  git ls-files -z 'test/*_test.exs' 2>/dev/null | as_lines | LC_ALL=C sed 's/^/T\t/'
  for f in .github/workflows/*.yml .github/workflows/*.yaml; do
    if [ -f "$f" ]; then printf 'Y\t'; base64 < "$f" | tr -d '\r\n'; printf '\n'; fi
  done
  head=$(git rev-parse HEAD 2>/dev/null) && printf 'H\t%s\n' "$head"
  status=$(git status --porcelain 2>/dev/null) && [ -z "$status" ] && printf 'C\tclean\n'
  true
  """

  @typedoc """
  The files a workspace changed against its base branch, and its tracked test files; with
  its GitHub workflow files as YAML reads them (`workflows`) when it has any, its head commit
  (`head`) when git reads one and `clean: true` when nothing is uncommitted.
  """
  @type changes :: %{
          required(:changed) => [String.t()],
          required(:existing) => [String.t()],
          required(:tests) => [String.t()],
          optional(:head) => String.t(),
          optional(:clean) => boolean(),
          optional(:workflows) => [map()]
        }

  @typedoc """
  A step a walk runs: one of `phases` (a QA playbook's, or another kind's,
  `SymphonyElixir.Config.Schema.Phases.Step`) or one of the central list of a coding run
  (`SymphonyElixir.StepList.Step`).
  """
  @type step :: Step.t() | ListStep.t()

  @typedoc """
  What `resume_point/2` reads the ticket's step events with: its `repo_key` and `issue_id` and the
  `sink` it reads through. A run's whole `t:context/0` is one, and so is a dispatch's, which has no
  workspace yet.
  """
  @type ticket_reader :: %{
          required(:repo_key) => String.t(),
          required(:issue_id) => String.t(),
          required(:sink) => module(),
          optional(atom()) => term()
        }

  @typedoc "A step run's notice to its owner: a machine step starting (with its deadline) and ending."
  @type notice :: {:started, step(), DateTime.t()} | {:finished, step()}

  @typedoc """
  What a machine step runs for: the ticket (`repo_key`, `issue_id`, `identifier`, `phase`), the run
  (`run_id`), the workspace and its host, the changed files (`changes/1`), the command runner
  (`command_runner`, default the workspace's), where it records and reads (`sink`, a `SymphonyElixir.PhaseSteps.StepSink`; required), the options its output is kept with (`artifact_opts`), who
  hears the step start and end (`on_step`), on an agent step the lines of its turns so far
  (`transcript_lines`) and where its answer goes (`answer_dir`, `answer_path/2`), the walk's own
  commands (`builtins`), and on a CI Fix run the red head's failure it was sent for (`ci_failure`),
  the merge conflict it was sent for (`pr_conflict`) and the files that conflicted (`conflicted_files`, none when
  they are not known: the related tests are then the whole branch's), how a heavy step waits for its turn on the host
  (`heavy_steps`, given the step's name and what runs it), what starts the services a test runner needs
  (`start_test_services`; a run on a host has one), its pull request (`pr_url`), which the
  failed-check step reads, and whether a step that failed now ends the run instead of going back to an
  agent (`failure_ends_run?`; without it, none with an `on_fail` does). A caller keeps keys of its own in it too (the runner's walk does).
  """
  @type context :: %{
          required(:repo_key) => String.t(),
          required(:issue_id) => String.t(),
          required(:workspace) => Path.t(),
          optional(:identifier) => String.t() | nil,
          optional(:phase) => String.t() | nil,
          optional(:run_id) => String.t() | nil,
          optional(:base_branch) => String.t() | nil,
          optional(:changes) => changes(),
          optional(:steps) => [step()],
          required(:sink) => module(),
          optional(:command_runner) => (String.t(), map(), pos_integer() -> runner_result()),
          optional(:artifact_opts) => [Artifacts.ingest_opt()],
          optional(:on_step) => (notice() -> term()),
          optional(:transcript_lines) => [Transcript.line()],
          optional(:builtins) => %{String.t() => (map() -> runner_result() | {:ok, {String.t(), integer()}, map()})},
          optional(:e2e_tests) => (map(), pos_integer(), EndToEndTests.shell() -> EndToEndTests.run_result()),
          optional(:answer_dir) => Path.t() | nil,
          optional(:ci_failure) => map() | nil,
          optional(:pr_conflict) => map() | nil,
          optional(:conflicted_files) => [String.t()] | nil,
          optional(:pr_url) => String.t() | nil,
          optional(:failed_check_opts) => keyword(),
          optional(:manifest) => RepoManifest.t() | nil,
          optional(:host) => MachinePlatform.t(),
          optional(:last_failures) => [String.t()],
          optional(:start_test_services) => TestRunner.service_starter(),
          optional(:heavy_steps) => (String.t(), (-> term()) -> term()),
          optional(:failure_ends_run?) => (step() -> boolean()),
          optional(:harness_id) => ToolNames.harness(),
          optional(atom()) => term()
        }

  @typedoc "What `changes/1` reads: the workspace, its base branch and the command runner."
  @type changes_context :: %{
          required(:workspace) => Path.t(),
          optional(:base_branch) => String.t() | nil,
          optional(:command_runner) => (String.t(), map(), pos_integer() -> runner_result()),
          optional(atom()) => term()
        }

  @type runner_result :: {:ok, {String.t(), integer()}} | {:timeout, String.t()} | {:error, term()}

  @typedoc """
  A machine step's failure the next agent turn reads: the step and its output, the file that holds all
  its commands printed (`output_path`), and what the base branch brought when it was merged in after
  the failure (`merged_base`). `fixed_files` are the files Symphony's fixes committed after the agent's turn. `base_conflict` is a base branch the handoff could not merge in: no step
  failed, and the output is empty. `paused: true` is a step that ended on a Question instead, whose answer
  sends it to the agent. `held: true` is a step that has not run: the work it would check has what the
  output says, to fix first.
  """
  @type carry ::
          %{
            required(:step) => step(),
            required(:output) => String.t(),
            optional(:asked_by_review) => true,
            optional(:output_path) => Path.t() | nil,
            optional(:merged_base) => merged_base(),
            optional(:fixed_files) => [String.t()],
            optional(:base_conflict) => base_conflict(),
            optional(:paused) => true,
            optional(:held) => true
          }
          | nil

  @typedoc """
  The base branch (`branch`) as it was merged in after a step failed: the files the merge brought in, the
  first #{@merged_files_named_max} of `file_count`, and the commit the branch was at before it.
  """
  @type merged_base :: %{
          branch: String.t(),
          files: [String.t()],
          file_count: non_neg_integer(),
          head_before: String.t()
        }

  @typedoc """
  A base branch (`branch`) that conflicts with the run's work as it is about to be pushed: the `files` both
  sides changed, and every file the base branch changed since this branch took it in (`base_files`).
  """
  @type base_conflict :: %{branch: String.t(), files: [String.t()], base_files: [String.t()]}

  @typedoc """
  Where `run_machine_steps/3` leaves the run: at an agent `{:turn, step, carry}`, `{:paused, step,
  question_id}` on a Question, or `{:end, carry}` past the last step (or a failure that ends it).
  """
  @type walk :: {:turn, step(), carry()} | {:paused, step(), String.t()} | {:end, carry()}

  @doc """
  The steps a run of `kind` follows (`Phases.steps/2`): `symphony.yml`'s `phases.<kind>.steps`
  (`system`, default `Config.system/0`), else the kind's default list, also when there is no
  `symphony.yml`. A kind `phases` doesn't take, or a file Symphony can't read, has none: so does a
  coding kind, whose list is the central one (`SymphonyElixir.StepList.steps/2`).
  """
  @spec steps(atom(), {:ok, map()} | {:error, term()}) :: [step()]
  def steps(kind, system \\ SymphonyElixir.Config.system()) when is_atom(kind) do
    case {Phases.kind(kind), system} do
      {nil, _system} -> []
      {kind, {:ok, %{phases: %Phases{} = phases}}} -> Phases.steps(phases, kind)
      {kind, {:error, {:missing_symphony_file, _path, _reason}}} -> Phases.default_steps(kind)
      {_kind, _unreadable} -> []
    end
  end

  @doc "Whether a run walks `steps`: it does when one of them is a machine step; else it is one agent session."
  @spec walk?([step()]) :: boolean()
  def walk?(steps) when is_list(steps), do: Enum.any?(steps, &machine?/1)

  @doc "Whether `step` is a machine step."
  @spec machine?(step() | term()) :: boolean()
  def machine?(%_{mode: "machine"}), do: true
  def machine?(_step), do: false

  @doc """
  The step after `step` in `steps` once it ended with `outcome`: `:passed` goes to the next one,
  `:failed` to the one its `on_fail` names; `:end` when there is none.
  """
  @spec next([step()], step(), :passed | :failed) :: {:ok, step()} | :end
  def next(steps, %_{on_fail: on_fail}, :failed) do
    case Enum.find(steps, &(&1.id == on_fail)) do
      %_{} = step -> {:ok, step}
      nil -> :end
    end
  end

  def next(steps, %_{id: id}, :passed) do
    case steps |> Enum.drop_while(&(&1.id != id)) |> Enum.drop(1) do
      [step | _rest] -> {:ok, step}
      [] -> :end
    end
  end

  @doc """
  The changed files of `context`'s workspace: what changed against the merge-base with
  `origin/<base_branch>` (else `HEAD`), committed or not, and the files nobody tracks yet, with the
  test files the workspace tracks and its GitHub workflow files (`.github/workflows`), each as YAML
  reads it; one YAML can't read is left out. A workspace git can't read changed nothing.
  """
  @spec changes(changes_context()) :: changes()
  def changes(context) do
    env = %{"SYMPHONY_BASE_BRANCH" => Map.get(context, :base_branch) || "main"}

    case runner(context).(@changes_script, env, 60_000) do
      {:ok, {output, 0}} ->
        parse_changes(output)

      other ->
        Logger.warning("Step runner could not read the changed files of #{context.workspace}: #{inspect(other)}")
        parse_changes("")
    end
  end

  defp parse_changes(output) do
    lines = for line <- String.split(output, "\n", trim: true), [status, path] <- [String.split(line, "\t", parts: 2)], String.valid?(path), do: {status, String.replace(path, <<0>>, "\n")}
    changed = for {status, path} <- lines, status not in @listing_statuses, uniq: true, do: path
    existing = for {status, path} <- lines, status not in ["D" | @listing_statuses], uniq: true, do: path
    changes = %{changed: changed, existing: existing, tests: for({"T", path} <- lines, do: path)}

    changes |> put_workflows(lines) |> put_head(lines)
  end

  defp put_head(changes, lines) do
    case for({"H", head} <- lines, do: head) do
      [head | _rest] -> Map.merge(changes, %{head: head, clean: {"C", "clean"} in lines})
      [] -> changes
    end
  end

  defp put_workflows(changes, lines) do
    case for({"Y", encoded} <- lines, {:ok, workflow} <- [workflow(encoded)], do: workflow) do
      [] -> changes
      workflows -> Map.put(changes, :workflows, workflows)
    end
  end

  defp workflow(encoded) do
    with {:ok, yaml} <- Base.decode64(encoded, ignore: :whitespace),
         {:ok, %{} = workflow} <- YamlElixir.read_from_string(yaml) do
      {:ok, workflow}
    else
      _unreadable -> :error
    end
  end

  @doc """
  Whether `condition` (a step's or a command's `when`) holds for `changes`: `always`, the one
  condition a step of `phases` takes. What a coding step runs for the changed files is the
  repository manifest's to say (`SymphonyElixir.StepList`).
  """
  @spec holds?(String.t(), changes()) :: boolean()
  def holds?("always", _changes), do: true

  defp elixir_source?(path), do: Path.extname(path) in [".ex", ".exs"]

  @doc """
  The environment a machine step gets on top of the agent allow-list, from `changes`: the Elixir
  source files (`.ex`, `.exs`; never a generated file such as `mix.lock`) that changed and still
  exist, the test files to run (the changed ones and those of the
  changed `lib/` files), and the Swift test filter (the test targets of what changed under `macos/`,
  `.` for all of them).
  """
  @spec step_env(changes()) :: %{String.t() => String.t()}
  def step_env(%{existing: existing, tests: tests}) do
    elixir = Enum.filter(existing, &elixir_source?/1)
    tracked = MapSet.new(tests)

    module_tests =
      elixir
      |> Enum.flat_map(fn
        "lib/" <> rest -> if Path.extname(rest) == ".ex", do: ["test/" <> Path.rootname(rest) <> "_test.exs"], else: []
        _other -> []
      end)
      |> Enum.filter(&MapSet.member?(tracked, &1))

    test_files = Enum.uniq(Enum.filter(existing, &(String.starts_with?(&1, "test/") and String.ends_with?(&1, "_test.exs"))) ++ module_tests)

    %{
      "SYMPHONY_CHANGED_ELIXIR_FILES" => Enum.join(elixir, " "),
      "SYMPHONY_CHANGED_TEST_FILES" => Enum.join(test_files, " "),
      "SYMPHONY_CHANGED_SWIFT_TEST_FILTER" => swift_filter(existing)
    }
  end

  defp swift_filter(existing) do
    targets =
      existing
      |> Enum.flat_map(fn
        "macos/Sources/" <> rest -> [(rest |> Path.split() |> hd()) <> "Tests"]
        "macos/Tests/" <> rest -> [rest |> Path.split() |> hd()]
        _other -> []
      end)
      |> Enum.uniq()

    if targets == [], do: ".", else: Enum.join(targets, "|")
  end

  @doc """
  Whether a machine step from `step` on (up to the next agent step) would run a command for
  `context`'s `changes`, rather than be skipped: only then does the agent's session end for it.
  """
  @spec runs_anything?([step()], step(), context()) :: boolean()
  def runs_anything?(steps, %_{id: id}, context) do
    steps
    |> Enum.drop_while(&(&1.id != id))
    |> Enum.take_while(&machine?/1)
    |> Enum.any?(&(skip_reason(&1, context) == nil and shell_command?(&1, context)))
  end

  defp shell_command?(step, context),
    do: Enum.any?(commands(step, context), &(&1 not in [Phases.findings_command(), Phases.checks_command()]))

  @doc """
  The built-in command of the step that guards the handoff of a groomed ticket (`symphony:checks`):
  it fails, naming them, while a `test` or `removed` check of the plan is open
  (`SymphonyElixir.TicketJourney.unproved/1`), and passes at once for a ticket with no plan. When
  the run asked the Conductor to waive every check still open, it waits for the answers instead
  (`SymphonyElixir.WaiverRequests`).
  Symphony runs it itself, not in a shell.
  """
  @spec checks_command() :: String.t()
  def checks_command, do: Phases.checks_command()

  @doc """
  Runs the machine steps of `steps` from `step` on (see the moduledoc) and returns where the run
  goes next. `context` needs `changes` (`changes/1`).
  """
  @spec run_machine_steps([step()], step(), context()) :: walk()
  def run_machine_steps(steps, %_{} = step, context), do: walk(steps, step, Map.put(context, :steps, steps), nil, 1)

  defp walk(steps, %_{} = step, context, carry, attempt) do
    if machine?(step) do
      {outcome, context} = run_machine(step, context, attempt)
      after_machine(outcome, steps, step, context, attempt)
    else
      {:turn, step, carry}
    end
  end

  @typedoc "How one attempt of a machine step ended (`run_machine_step/3`)."
  @type machine_outcome :: :passed | :skipped | {:failed, String.t()} | {:again, String.t()} | {:paused, String.t()}

  @doc """
  Runs one attempt (`attempt`, from 1) of the machine `step` and records it, as a walk does
  (`run_machine_steps/3`), but leaves where to go next to the caller: `:passed`, `:skipped`,
  `{:failed, output}`, `{:again, output}` (no result, under the step's `no_result_limit`) or
  `{:paused, question_id}` (no result at the limit, or a command that asked). `context` needs
  `changes` (`changes/1`).
  """
  @spec run_machine_step(step(), context(), pos_integer()) :: machine_outcome()
  def run_machine_step(%_{} = step, context, attempt \\ 1) do
    case run_machine(step, context, attempt) do
      {{:failed, output, _path}, _context} -> {:failed, output}
      {outcome, _context} -> outcome
    end
  end

  defp after_machine(:passed, steps, step, context, _attempt), do: go_on(steps, step, :passed, context, requested_changes(step, context))
  defp after_machine(:skipped, steps, step, context, _attempt), do: go_on(steps, step, :passed, context, nil)
  defp after_machine({:failed, output, path}, steps, step, context, _attempt), do: go_on(steps, step, :failed, context, step |> failure_carry(output, path) |> tell_fixed_files(context))
  defp after_machine({:again, _output}, steps, step, context, attempt), do: walk(steps, step, context, nil, attempt + 1)
  defp after_machine({:paused, question_id}, _steps, step, _context, _attempt), do: {:paused, step, question_id}

  defp failure_carry(step, output, nil), do: %{step: step, output: output}
  defp failure_carry(step, output, path), do: %{step: step, output: output, output_path: path}

  # The files the run's fixes committed on this way through the steps (`run_box/4`), which the agent that takes a
  # later step's failure last saw as it left them. The Format and lint step's own output says so itself.
  defp put_fixed_files(context, %{signal_details: %{formatted_files: files}}), do: Map.put(context, :fixed_files, files)
  defp put_fixed_files(context, _details), do: context

  defp tell_fixed_files(%{step: %{id: "fast_checks"}} = carry, _context), do: carry
  defp tell_fixed_files(carry, context), do: Map.merge(carry, Map.take(context, [:fixed_files]))

  defp go_on(steps, step, outcome, context, carry) do
    case next(steps, step, outcome) do
      {:ok, next_step} -> walk(steps, next_step, context, carry, 1)
      :end -> {:end, carry}
    end
  end

  # One attempt of a machine step, with the context the steps after it run in (its `changes` read again
  # when the step wrote files): `:passed`, `:skipped`, `{:failed, output, path}` (the file of the
  # whole output, nil when there is none), `{:again, output}` (no result, under the cap)
  # or `{:paused, question_id}` (no result at the cap).
  defp run_machine(%_{} = step, context, attempt) do
    cond do
      reason = empty_reason(step, context) ->
        skip(step, "empty", reason, context)

      reason = skip_reason(step, context) || builtin_skip_reason(step, context) || passed_reason(step, context) ->
        skip(step, "skipped", reason, context)

      true ->
        run_since_pass(step, context, attempt)
    end
  end

  # The related tests that passed before run for what changed since (`changed_since_pass/2`); any other step, whole.
  defp run_since_pass(step, context, attempt) do
    with {:ok, passed_head, files} <- changed_since_pass(step, context),
         since_pass = Map.put(context, :changed_since_pass, %{head: passed_head, files: files}),
         nil <- unrelated_reason(step, since_pass),
         nil <- passed_reason(step, since_pass) do
      {outcome, context} = execute(step, since_pass, attempt)
      {outcome, Map.delete(context, :changed_since_pass)}
    else
      :whole ->
        execute(step, context, attempt)

      reason when is_binary(reason) ->
        skip(step, "skipped", reason, context)
    end
  end

  defp unrelated_reason(step, %{changed_since_pass: %{head: head}} = context),
    do: if(manifest_skip_reason(step, context), do: "passed on #{String.slice(head, 0, 8)}; no test relates to what changed since")

  defp skip(step, outcome, reason, context) do
    record(context, "step.completed", Map.merge(step_payload(step), %{outcome: outcome, reason: reason}), [], head_sha: clean_head(context))
    {:skipped, context}
  end

  # The head the related tests last passed on, by the commands they have now, and the files changed since: that pass,
  # and the one it rested on when it ran for less than every changed file, stand for the others. Not once the base
  # branch was merged in, which changes what the branch's files are tested with, nor when an input every step reads
  # changed.
  defp changed_since_pass(%ListStep{tier: :related} = step, context) when not is_map_key(context, :conflicted_files) or context.conflicted_files in [nil, []] do
    events = Enum.sort_by(step_events(context), &event_order/1)
    command = step |> commands(context) |> command_line()

    pass? = fn event ->
      match?(%{type: "step.completed", head_sha: <<_sha::binary>>, payload: %{outcome: "passed"}}, event) and
        event.payload.step_id == step.id and started_command(events, event) == command
    end

    with head when is_binary(head) <- clean_head(context),
         %{head_sha: passed_head} <- events |> Enum.filter(pass?) |> List.last(),
         {:ok, files} <- changed_files(@changed_on_same_base_script, passed_head, context),
         false <- Enum.any?(files, &Inputs.shared?/1) do
      {:ok, passed_head, files}
    else
      _whole -> :whole
    end
  end

  defp changed_since_pass(_step, _context), do: :whole

  # A step of the central list whose box the repository's manifest leaves empty ends as `empty`:
  # never passed, and not skipped for what changed (`StepList.empty_reason/2`).
  defp empty_reason(%ListStep{} = step, %{manifest: %RepoManifest{} = manifest}), do: StepList.empty_reason(step, manifest)
  defp empty_reason(_step, _context), do: nil

  # A step whose last run, of the same commands, passed on what the workspace holds now would only
  # pass again: on the same head, with nothing uncommitted then and now (a run restarted on that
  # head goes on past it), or, in the same run, on an earlier head none of whose changes since is
  # one the step reads (`SymphonyElixir.StepList.Inputs`). A pass carries its head only from a clean
  # workspace (`clean_head/1`), and a later end that ran the commands (failed, paused: a person's
  # "Run it again" answers a pause) is the step's last result. A skip ran nothing, so it never
  # counts. Symphony's own commands read the ticket's state, which a head does not hold.
  defp passed_reason(step, context) do
    commands = commands(step, context)
    head = clean_head(context)

    if head && Enum.all?(commands, &reusable_command?(&1, context)) do
      events = Enum.sort_by(step_events(context), &{DateTime.to_unix(&1.at, :microsecond), &1.seq})

      case Enum.filter(events, &(&1.type == "step.completed" and &1.payload.step_id == step.id and &1.payload.outcome not in ["skipped", "empty"])) do
        [_ | _] = ends -> ends |> List.last() |> reused(events, head, command_line(commands), step, context)
        [] -> nil
      end
    end
  end

  defp reused(%{payload: %{outcome: "passed"}, head_sha: passed_head} = pass, events, head, command, step, context) when is_binary(passed_head) do
    cond do
      started_command(events, pass) != command ->
        nil

      passed_head == head ->
        "passed on #{String.slice(head, 0, 8)} at #{passed_at(pass)} UTC, with nothing changed since"

      pass.run_id != nil and pass.run_id == Map.get(context, :run_id) and inputs_unchanged?(step, passed_head, context) ->
        "passed on these inputs at #{String.slice(passed_head, 0, 8)} (#{passed_at(pass)} UTC); nothing it reads changed since"

      true ->
        nil
    end
  end

  defp reused(_last, _events, _head, _command, _step, _context), do: nil

  defp passed_at(pass), do: Calendar.strftime(pass.at, "%Y-%m-%d %H:%M")

  @doc """
  Whether what the machine `step` answers rests on the workspace alone: it reads neither the ticket's
  findings nor its plan's checks, which change with no file changed. What failed in CI is the run's own,
  the same from its start to its end.
  """
  @spec rests_on_workspace?(step(), context()) :: boolean()
  def rests_on_workspace?(step, context), do: step |> commands(context) |> Enum.all?(&(&1 not in [Phases.findings_command(), Phases.checks_command()]))

  @doc """
  Whether the workspace is clean now, as it was at the commit `earlier_head`, and none of the files
  changed since is one the machine `step` reads (`SymphonyElixir.StepList.Inputs`). `context` needs
  `changes` (`changes/1`).
  """
  @spec reads_nothing_changed_since?(step(), String.t(), context()) :: boolean()
  def reads_nothing_changed_since?(step, earlier_head, context), do: clean_head(context) != nil and inputs_unchanged?(step, earlier_head, context)

  # Whether none of the files changed since `passed_head` is an input of the step; an input that
  # can't be read (a step the manifest states none for, a head git no longer has) never is.
  defp inputs_unchanged?(%ListStep{} = step, passed_head, %{manifest: %RepoManifest{} = manifest} = context) do
    case Inputs.stated?(step) && changed_files(@changed_since_script, passed_head, context) do
      {:ok, files} -> not Inputs.reads_any?(step, manifest, files)
      _unstated_or_unread -> false
    end
  end

  defp inputs_unchanged?(_step, _passed_head, _context), do: false

  # The files `script` names as changed since `passed_head`.
  defp changed_files(script, passed_head, context) do
    env = %{"SYMPHONY_PASSED_HEAD" => passed_head, "SYMPHONY_BASE_BRANCH" => Map.get(context, :base_branch) || "main"}

    case runner(context).(script, env, 60_000) do
      {:ok, {output, 0}} -> {:ok, String.split(output, <<0>>, trim: true)}
      _unread -> :error
    end
  end

  # The command the step's `step.started` of the run that recorded `pass` names.
  defp started_command(events, %{run_id: run_id, payload: %{step_id: id}} = pass) do
    started = events |> Enum.take_while(&(&1.id != pass.id)) |> Enum.reverse() |> Enum.find(&(&1.type == "step.started" and &1.run_id == run_id and &1.payload.step_id == id))
    started && Map.get(started.payload, :command)
  end

  defp command_line(commands), do: commands |> Enum.join(" && ") |> SecretRedaction.first_characters(@command_max)

  defp step_events(context) do
    Enum.filter(sink(context).step_events(context), &(&1.type in ["step.started", "step.completed"] and &1.actor.kind == :machine))
  end

  defp reusable_command?(command, context),
    do: command not in [Phases.findings_command(), Phases.checks_command(), Phases.failed_check_command()] and not is_map_key(Map.get(context, :builtins, %{}), command)

  defp clean_head(%{changes: %{head: head, clean: true}}) when is_binary(head), do: head
  defp clean_head(_context), do: nil

  # A step of the central list skips when the run kind's list says so or, as the repository's manifest
  # says, when none of its box's entries applies to the changed files (`StepList.skip_reason/4`).
  # With no manifest, a step that runs the manifest's commands has none to run.
  defp skip_reason(step, context) do
    cond do
      reason = manifest_skip_reason(step, context) -> passed_in_failed_check_reason(step, context) || reason
      commands(step, context) == [Phases.e2e_tests_command()] -> EndToEndTests.skip_reason(context)
      true -> nil
    end
  end

  defp passed_in_failed_check_reason(%ListStep{tier: :changed} = step, %{manifest: %RepoManifest{}} = context) do
    if context.changes.existing != files_for(step, context), do: "the test files the branch changes passed in the failed-check step, on this commit"
  end

  defp passed_in_failed_check_reason(_step, _context), do: nil

  defp manifest_skip_reason(%ListStep{} = step, %{manifest: %RepoManifest{} = manifest} = context),
    do: StepList.skip_reason(step, manifest, files_for(step, context), manifest_opts(step, context))

  defp manifest_skip_reason(%ListStep{} = step, context), do: if(commands(step, context) == [], do: @no_manifest)
  defp manifest_skip_reason(_step, _context), do: nil

  defp manifest_opts(%ListStep{tier: :last_failures}, context), do: last_failures(context) ++ manifest_opts(nil, context)
  # Called only with the run's manifest; its end-to-end suites' files are no source of the related tier.
  defp manifest_opts(_step, %{manifest: %RepoManifest{} = manifest} = context),
    do: [host: Map.fetch!(context, :host), workspace: Path.expand(context.workspace), e2e_test_files: StepList.e2e_test_files(manifest)]

  # The files a step of the central list runs for: the ones the branch changes. In a run sent for a merge conflict
  # whose conflicted files are known (`conflicted_files`), the related tests are those files' alone, and the changed
  # tests take in a conflicted test file that ended as the base branch has it, which the branch no longer changes.
  defp files_for(%ListStep{tier: :related}, %{conflicted_files: [_ | _] = files}), do: files
  defp files_for(%ListStep{tier: :related}, %{changed_since_pass: %{files: files}}), do: files
  defp files_for(%ListStep{tier: :changed}, %{conflicted_files: [_ | _] = files, changes: changes}), do: Enum.uniq(changes.existing ++ files)
  defp files_for(%ListStep{tier: :changed}, context), do: context.changes.existing -- passed_as_failed_check(context)
  defp files_for(_step, context), do: context.changes.existing

  # The changed test files the run's failed-check step ran and passed on this very commit, by their own names or with
  # all the tests of their runner.
  defp passed_as_failed_check(context) do
    with head when is_binary(head) <- clean_head(context),
         %{payload: %{outcome: "passed", signal_details: %{} = details}} <- failed_check_end(head, context) do
      passed = TicketContext.with_atom_keys(details)
      files = Map.get(passed, :passed_test_files, [])
      runners = Map.get(passed, :passed_test_runners, [])
      Enum.filter(context.changes.existing, &(&1 in files or (runners != [] and runner_name(&1, context) in runners)))
    else
      _none -> []
    end
  end

  defp failed_check_end(head, context) do
    context
    |> step_events()
    |> Enum.filter(&(&1.type == "step.completed" and &1.payload.step_id == "failed_check" and &1.run_id == Map.get(context, :run_id)))
    |> Enum.max_by(&event_order/1, fn -> nil end)
    |> case do
      %{head_sha: ^head} = ended -> ended
      _none_or_another_commit -> nil
    end
  end

  defp runner_name(file, context) do
    case context |> toolchain() |> TestRunner.entry_of(file) do
      %{"name" => name} -> name
      nil -> nil
    end
  end

  @test_steps ~w(tests_last_failures tests_changed tests_related tests_wider)

  # The test files the last pass through the tests failed: the `failed_files` of the newest test
  # tier that failed on a test, else none once a tier passed after it. A tier that ended with no
  # result, or was skipped, says nothing of them. A context may give them (`:last_failures`). With them, the failed
  # tests that step named (`:failed_tests`, `put_failed_tests/3`), of the files that can run only those.
  defp last_failures(%{last_failures: files}) when is_list(files), do: [last_failures: files]

  defp last_failures(context) do
    context
    |> step_events()
    |> Enum.filter(&(&1.type == "step.completed" and &1.payload.step_id in @test_steps and said_failures?(&1.payload)))
    |> Enum.max_by(&{DateTime.to_unix(&1.at, :microsecond), &1.seq}, fn -> nil end)
    |> case do
      %{payload: %{failed_files: files} = payload} -> [last_failures: files, failed_tests: last_failed_tests(payload)]
      _passed_or_none -> [last_failures: []]
    end
  end

  defp last_failed_tests(payload) do
    case TicketContext.with_atom_keys(Map.get(payload, :signal_details) || %{}) do
      %{failed_tests: tests} -> for test <- tests, [file, name] <- [String.split(test, ": ", parts: 2)], do: {file, name}
      _none_named -> []
    end
  end

  defp said_failures?(%{outcome: "passed"}), do: true
  defp said_failures?(payload), do: is_map_key(payload, :failed_files)

  # The failed-check step of a CI Fix run sent for a merge conflict and no failed check has nothing
  # to run again.
  defp builtin_skip_reason(step, context) do
    if commands(step, context) == [Phases.failed_check_command()], do: FailedCheck.skip_reason(context)
  end

  # The commands a machine step runs, as its `step.started` names them: for a step of `phases`, each
  # command whose `when` holds; for a step of the central list, Symphony's own command for it, or
  # the manifest's commands for its box (`StepList.command_lines/4`).
  defp commands(%Step{command: commands}, context), do: for(command <- commands, holds?(command.when, context.changes), do: command.run)
  defp commands(%ListStep{id: id}, _context) when is_map_key(@own_commands, id), do: [Map.fetch!(@own_commands, id)]

  defp commands(%ListStep{} = step, %{manifest: %RepoManifest{} = manifest} = context),
    do: StepList.command_lines(step, manifest, files_for(step, context), manifest_opts(step, context))

  defp commands(%ListStep{}, _context), do: []

  defp execute(step, context, attempt) do
    commands = commands(step, context)
    record(context, "step.started", Map.put(step_payload(step), :command, command_line(commands)), [])
    in_its_turn(step, context, fn -> execute(step, commands, context, attempt) end)
  end

  # A heavy step waits for its turn on its host first (`heavy_steps`), so its time starts with its turn.
  defp in_its_turn(step, context, run) do
    case {StepList.heavy_name(step), Map.get(context, :heavy_steps)} do
      {name, heavy_steps} when is_binary(name) and is_function(heavy_steps, 2) -> heavy_steps.(name, run)
      _runs_beside_others -> run.()
    end
  end

  defp execute(step, commands, context, attempt) do
    started_ms = System.monotonic_time(:millisecond)
    deadline = DateTime.add(DateTime.utc_now(), step.timeout_ms, :millisecond)
    if shell_command?(step, context), do: notify(context, {:started, step, deadline})

    deadline_ms = started_ms + step.timeout_ms
    {outcome, output, details} = run_step(step, commands, context, step_env(context.changes), deadline_ms)
    {changes, details} = Map.pop(details, :changes, context.changes)
    context = context |> Map.put(:changes, changes) |> put_fixed_files(details)
    if shell_command?(step, context), do: notify(context, {:finished, step})

    duration_ms = System.monotonic_time(:millisecond) - started_ms
    {complete({outcome, output, details}, step, context, attempt, duration_ms), context}
  end

  # A box step of the central list runs its box through the manifest's runners, which bind each
  # command's files and directory; any other step runs its commands one after the other.
  defp run_step(%ListStep{box: box} = step, commands, context, env, deadline_ms) when box != nil do
    {outcome, text, details} = run_box(step, context, env, deadline_ms)
    started = ["$ ", command_line(commands), "\n"]
    ended = [text, box_end(outcome)]
    {outcome, [started, ended], put_around_whole_output(details, started, ended)}
  end

  defp run_step(_step, commands, context, env, deadline_ms), do: run_commands(commands, context, env, deadline_ms, [])

  # The tests' own output comes before what Symphony read in it.
  defp put_around_whole_output(%{whole_output: whole} = details, started, ended),
    do: %{details | whole_output: [started, whole, "\n", ended]}

  defp put_around_whole_output(details, _started, _ended), do: details

  defp box_end(:failed), do: "\n(exit status 1)\n"
  defp box_end(_outcome), do: ""

  defp run_commands(commands, context, env, deadline_ms, output, passed \\ %{})

  defp run_commands([], _context, _env, _deadline_ms, output, passed), do: {:passed, output, passed}

  defp run_commands([command | rest], context, env, deadline_ms, output, passed) do
    output = [output, "$ ", command, "\n"]
    remaining_ms = max(deadline_ms - System.monotonic_time(:millisecond), 1)
    {result, details} = details(run_command(command, context, env, remaining_ms))

    case result do
      {:ok, {text, 0}} ->
        run_commands(rest, context, env, deadline_ms, [output, text], Map.merge(passed, Map.take(details, [:reason, :plan_version, :signal_details])))

      {:ask, text, request} ->
        {{:ask, request}, [output, text], details}

      {:ok, {text, status}} ->
        ended = [if(details == %{}, do: failed_tests(text), else: ""), "\n(exit status #{status})\n"]
        {:failed, [output, kept(text), ended], put_whole_output(details, [output, text, ended], command, context)}

      {:timeout, text} ->
        {:no_result, [output, text, "\n(stopped: no result before the step's timeout)\n"], %{}}

      {:error, reason} ->
        {:failed, [output, "(could not run: #{FailureCause.describe(reason)})\n"], %{}}
    end
  end

  # The tests a failed command's output names, as the test adapters read their framework's output
  # (`SymphonyElixir.TestRunner.failures_in_output/1`), put after it: a framework that prints a
  # failure as it happens, then thousands of lines, leaves none in the last lines, which are what
  # the step's reason, the next turn's prompt and a cut output keep. A command of Symphony's own that
  # says more of how it ended (`details/1`) ends its output with the failures itself.
  defp failed_tests(text) do
    printed = text |> IO.iodata_to_binary() |> String.replace_invalid()
    TestRunner.failures_block(TestRunner.failures_in_output(printed))
  end

  # A failed command's output, cut before what is put after it, so the `$ ` line of the command that failed is
  # still in the output the step returns (`@output_max_bytes`).
  defp kept(text), do: text |> IO.iodata_to_binary() |> String.replace_invalid() |> CommandOutput.keep_head_and_tail(@failed_command_max_bytes)

  # What Symphony's own commands say is short, and all of it in the prompt. One that kept a test runner's
  # whole output says so itself (`FailedCheck`).
  defp put_whole_output(details, output, command, context) do
    if command in [Phases.findings_command(), Phases.checks_command()] or is_map_key(Map.get(context, :builtins, %{}), command),
      do: details,
      else: Map.put_new(details, :whole_output, output)
  end

  # A command of Symphony's own may say more of how it ended than its output (the End-to-end tests
  # step's failing suites, `EndToEndTests.details/1`, or what a passed QA Gallery step drew): fields
  # its `step.completed` carries.
  defp details({:ok, done, %{} = details}), do: {{:ok, done}, details}
  defp details(result), do: {result, %{}}

  defp run_command(command, context, env, timeout_ms) do
    cond do
      command == Phases.findings_command() -> read_findings(context)
      command == Phases.checks_command() -> read_checks(context)
      command == Phases.e2e_tests_command() -> Map.get(context, :e2e_tests, &EndToEndTests.run/3).(context, timeout_ms, &runner(context).(&1, env, &2))
      command == Phases.failed_check_command() -> FailedCheck.run(context, timeout_ms, &runner(context).(&1, env, &2), &run_test_runner(&1, &2, context, env, &3))
      builtin = Map.get(Map.get(context, :builtins, %{}), command) -> builtin.(context)
      true -> runner(context).(command, env, timeout_ms)
    end
  end

  # The `files` of the manifest's test runner `name`, or all its tests that the workspace holds, for the
  # failed-check step (`t:FailedCheck.run_test_runner/0`).
  defp run_test_runner(name, files, context, env, timeout_ms) do
    toolchain = toolchain(context)
    only_runner = %{toolchain | tests: Enum.filter(toolchain.tests, &(&1["name"] == name))}
    deadline_ms = System.monotonic_time(:millisecond) + timeout_ms
    opts = [start_services: Map.get(context, :start_test_services)] ++ box_opts(nil, context, env, deadline_ms)

    with {:ok, files} <- runner_files(files, context),
         {:ok, outcome} <- TestRunner.run(only_runner, :changed, files, opts) do
      case tests_result(outcome) do
        {:passed, report, details} -> {:passed, report <> Map.get(details, :reason, "")}
        {:failed, report, details} -> {:failed, report, details}
        {:no_result, report, _whole} -> {:no_result, report, StepSentence.tests(outcome)}
      end
    else
      {:empty, _tier} -> {:no_result, "", "no test of it runs on this host"}
      {:error, said} -> {:no_result, "", "git could not list the test files: #{said}"}
    end
  end

  defp runner_files(:all, context) do
    with {:ok, listed} <- git(~w(ls-files --cached --others --exclude-standard -z), context), do: {:ok, String.split(listed, <<0>>, trim: true)}
  end

  defp runner_files(files, _context), do: {:ok, files}

  # The manifest's commands of a box step, each run from its entry's directory through the step's
  # runner, which runs in the workspace, within the step's timeout for all of them. A finding or a
  # failing test fails the step; a check that did not run (the host lacks its tool, the time ran
  # out) with no finding ends it with no result: the code is not at fault.
  defp run_box(%ListStep{box: box, tier: tier} = step, context, env, deadline_ms) when box in [:tests, :wider] do
    opts = [start_services: Map.get(context, :start_test_services)] ++ box_opts(step, context, env, deadline_ms)
    {:ok, outcome} = TestRunner.run(toolchain(context), tier, files_for(step, context), opts)

    case tests_result(outcome) do
      {:failed, report, %{failed_files: _} = details} -> {:failed, report, put_failed_tests(details, outcome, context)}
      {:passed, report, details} -> {:passed, report, put_since_pass(details, context)}
      no_result -> no_result
    end
  end

  defp run_box(%ListStep{box: :fast} = step, context, env, deadline_ms) do
    recorded = recorded_fixes(step, context)

    case commit_files(recorded, context) do
      {:ok, committed} ->
        opts = [on_fixed: &record_fixes(step, &1, context)] ++ box_opts(step, context, env, deadline_ms)
        fixed = StaticChecks.run_fixing(toolchain(context), StepList.checks(step), context.changes.existing, opts)
        result = with {:ok, files} <- commit_files(fixed.formatted -- fixed.uncommitted, context), do: {:ok, Enum.uniq(committed ++ files)}
        fixed.outcomes |> checks_result() |> with_fixes(%{fixed | formatted: Enum.uniq(committed ++ fixed.formatted)}, result, context)

      {:error, said} ->
        with_fixes({:failed, "", %{}}, %{formatted: recorded}, {:error, said}, context)
    end
  end

  defp run_box(%ListStep{} = step, context, env, deadline_ms) do
    outcomes =
      for {box, cost} <- StepList.checks(step),
          do: StaticChecks.run(toolchain(context), box, context.changes.existing, [cost: cost] ++ box_opts(step, context, env, deadline_ms))

    checks_result(outcomes)
  end

  defp checks_result(outcomes) do
    report = StaticChecks.report(outcomes)

    cond do
      StaticChecks.findings_count(outcomes) > 0 -> {:failed, report, said(StepSentence.checks(outcomes), report)}
      Enum.any?(outcomes, &(&1.unrun != [])) -> {:no_result, report, %{}}
      true -> {:passed, report, %{}}
    end
  end

  # The files the fixes rewrote, committed on the branch by path, so nothing else the agent left staged or
  # changed goes with them: the ones committed, or what git said when it took none. One git does not track is no
  # file of the branch (a tool's cache), and one with uncommitted changes of the agent's stays as it is.
  defp commit_files([], _context), do: {:ok, []}

  defp commit_files(files, context) do
    with {:ok, listed} <- git(["--literal-pathspecs", "diff", "--name-only", "--no-renames", "-z", "HEAD", "--" | files], context),
         [_ | _] = tracked <- listed |> String.split(<<0>>, trim: true) |> Enum.filter(&(&1 in files)),
         {:ok, _said} <- git(["--literal-pathspecs", "commit", "--quiet", "--no-verify", "-m", @format_commit, "--" | tracked], context) do
      {:ok, tracked}
    else
      [] -> {:ok, []}
      {:error, said} -> {:error, said}
    end
  end

  # Records what the fixes of the step rewrote, each file with the digest of what they wrote, before it is
  # committed: a run cut off in between leaves them uncommitted, and its next one finds nothing left to fix.
  defp record_fixes(%_{id: id}, files, context) do
    text = StepSentence.fixes_written(files)
    written = Enum.map(files, &%{path: &1, digest: file_digest(&1, context)})
    details = %{step_id: id, written: written}
    record(context, "note", %{text: text, signal: @fixes_written_signal, signal_details: details}, [])
  end

  # The files a run cut off before their commit had fixed (`record_fixes/3`, with no end of the step since) that still
  # hold what the fixes wrote. One changed meanwhile is whoever changed it's to commit.
  defp recorded_fixes(%_{id: id}, context) do
    since_the_end =
      sink(context).step_events(context)
      |> Enum.sort_by(&event_order/1, :desc)
      |> Enum.take_while(&(not match?(%{type: "step.completed", payload: %{step_id: ^id}}, &1)))

    notes = Enum.filter(since_the_end, &match?(%{type: "note", payload: %{signal: @fixes_written_signal}}, &1))

    with [%{payload: %{signal_details: details}} | _older] <- notes,
         %{step_id: ^id, written: written} <- TicketContext.with_atom_keys(details) do
      for %{path: path, digest: digest} <- written, file_digest(path, context) == digest, do: path
    else
      _none -> []
    end
  end

  defp file_digest(path, context) do
    case context.workspace |> Path.join(path) |> File.read() do
      {:ok, contents} -> :sha256 |> :crypto.hash(contents) |> Base.encode16(case: :lower)
      {:error, _gone} -> nil
    end
  end

  @doc "The signal of the note that names what the Format and lint step's fixes rewrote, before their commit."
  @spec fixes_written_signal() :: String.t()
  def fixes_written_signal, do: @fixes_written_signal

  defp git(arguments, context) do
    case runner(context).(ProjectFiles.command_line(["git" | arguments]), %{}, 60_000) do
      {:ok, {output, 0}} -> {:ok, output}
      {:ok, {output, _status}} -> {:error, output |> text() |> String.trim()}
      {:timeout, _output} -> {:error, "git did not answer in time"}
      {:error, reason} -> {:error, FailureCause.describe(reason)}
    end
  end

  # What the step says of the files its fixes rewrote, over its checks' own result; the changed files are
  # read again, so the step's end and the steps after it stand on the commit.
  defp with_fixes(result, %{formatted: []}, _committed, _context), do: result

  defp with_fixes({_outcome, report, _details}, %{formatted: formatted}, {:error, said}, context) do
    sentence = StepSentence.fixes_not_committed(formatted)
    report = "#{sentence}. Commit them. What git said: #{said}\n#{report}"
    {:failed, report, sentence |> said(report) |> Map.put(:changes, changes(context))}
  end

  defp with_fixes({outcome, report, details}, %{formatted: formatted, uncommitted: uncommitted}, {:ok, committed}, context) do
    left = Enum.uniq(uncommitted ++ Enum.filter(formatted, &(&1 in context.changes.existing))) -- committed
    sentence = StepSentence.fixed(committed, left)
    report = if sentence, do: "#{sentence}\n#{report}", else: report

    said =
      case outcome do
        :failed -> said(details[:reason], report)
        :passed when sentence != nil -> %{reason: sentence}
        _nothing_to_say -> %{}
      end

    named = if committed == [], do: %{}, else: %{signal_details: %{formatted_files: Enum.take(committed, @formatted_files_max)}}
    {outcome, report, said |> Map.merge(named) |> Map.put(:changes, changes(context))}
  end

  defp toolchain(%{manifest: %RepoManifest{toolchains: [toolchain | _rest]}}), do: toolchain

  defp box_opts(step, context, env, deadline_ms) do
    workspace = Path.expand(context.workspace)
    run = runner(context)
    command_runner = fn command, dir, entry_env, ms -> run.(in_dir(Path.relative_to(dir, workspace), command), Map.merge(env, entry_env), ms) end
    timeout_ms = max(deadline_ms - System.monotonic_time(:millisecond), 1)

    [command_runner: command_runner, deadline: deadline_ms, timeout_ms: timeout_ms, report_dir: Map.get(context, :answer_dir)] ++
      manifest_opts(step, context)
  end

  # A failing test, or a command that ended non-zero with none read, fails the step; a command that
  # reached no result through no fault of the code (timed out, its tool missing) ends it with none.
  # A failed tier's `step.completed` names the test files that failed (`failed_files`), which the
  # next pass's last failures' tier runs first.
  defp tests_result(%{failures: failures, errors: errors} = outcome) do
    report = tests_report(outcome)

    said = said(StepSentence.tests(outcome), report)
    failed? = Enum.any?(errors, &(&1.ended == :failed))

    whole = if output = TestRunner.whole_failed_output(outcome), do: %{whole_output: output}, else: %{}

    cond do
      failures != [] or (outcome.failed_files != [] and failed?) ->
        {:failed, report, said |> Map.merge(whole) |> Map.put(:failed_files, Enum.take(outcome.failed_files, @failed_files_max))}

      failed? ->
        {:failed, report, Map.merge(said, whole)}

      errors != [] ->
        {:no_result, report, whole}

      true ->
        {:passed, report, passed_reason(StepSentence.tests_passed(outcome))}
    end
  end

  # The failed tests of a tier, as `run_tests` writes a test (`file: name`), for the next last failures' tier. They
  # ride in the event's free map: a Symphony of the build before refuses a field it does not know. A file all of
  # whose names do not fit has none, since it must then run whole.
  defp put_failed_tests(details, outcome, context) do
    by_file = context |> toolchain() |> TestRunner.failed_tests(outcome, Path.expand(context.workspace)) |> Enum.group_by(&elem(&1, 0), fn {file, name} -> "#{file}: #{name}" end)

    kept =
      Enum.reduce(by_file, [], fn {_file, tests}, kept ->
        if length(kept) + length(tests) <= @failed_tests_max and Enum.all?(tests, &(String.length(&1) <= @failed_test_max)), do: kept ++ tests, else: kept
      end)

    if kept == [], do: details, else: Map.put(details, :signal_details, %{failed_tests: kept})
  end

  defp passed_reason(nil), do: %{}
  defp passed_reason(reason), do: %{reason: reason}

  # A pass of what changed since the tier passed says so: its tests are not the whole tier's.
  defp put_since_pass(details, %{changed_since_pass: %{head: head}}),
    do: Map.put_new(details, :reason, "what changed since #{String.slice(head, 0, 8)}, where the rest passed")

  defp put_since_pass(details, _context), do: details

  defp tests_report(%{counts: counts, failures: failures, errors: errors}) do
    counted = if counts, do: "#{counts.passed} passed, #{counts.failed} failed, #{counts.skipped} skipped\n", else: ""
    errored = for error <- errors, do: ["#{error.runner}: #{error.reason}\n", Enum.map(error.lines, &[&1, "\n"])]
    IO.iodata_to_binary([counted, TestRunner.failures_block(failures), errored])
  end

  # Why a box step failed, as the runner's outcome says it (`StepSentence`), over the last line it printed;
  # the report it kept goes with it, for the person who opens the step.
  defp said(nil, _report), do: %{}
  defp said(sentence, report), do: %{reason: sentence, reason_detail: CommandOutput.keep_head_and_tail(report, @reason_detail_max_bytes)}

  defp in_dir(".", command), do: command
  defp in_dir(dir, command), do: "cd #{ProjectFiles.command_line([dir])} && #{command}"

  # A refusal is recorded, and the second run in a row that meets one asks the person
  # (`SymphonyElixir.ChecksHold`): a check nobody can prove must not send the ticket around for good.
  # A proved check counts only while what its proof rests on holds (`SymphonyElixir.CheckProof`):
  # a test the checkout holds, whoever runs it, an attached file the checkout still holds, or
  # a search that still finds nothing. An open `removed` check is Symphony's own to prove here: it
  # runs the check's search (`SymphonyElixir.CheckSearch`) and records the proof when the text is gone.
  # A pass names the plan version whose checks it read (`plan_version`): the run's code stands for it
  # (`SymphonyElixir.TicketJourney.outdated/1`).
  defp read_checks(context) do
    version = sink(context).plan_version(context)
    # Read before the checks too: one waived in between is then no longer open, and never taken for one nobody asked about.
    requests = Map.new(sink(context).waiver_requests(context), &{&1.check_id, &1})

    case searched(sink(context).unproved_checks(context), context) ++ failed_proofs(context) do
      [] ->
        {:ok, {"No check of the plan waits on the coding work.\n", 0}, if(version, do: %{plan_version: version}, else: %{})}

      checks ->
        case Enum.reject(checks, &is_map_key(requests, &1.id)) do
          [] -> await_waivers(checks, context)
          unasked -> unproved_checks(unasked, context, refusals(checks, Map.values(requests)))
        end
    end
  end

  defp unproved_checks(checks, context, refusals \\ ""),
    do: refused_checks(checks, context, TicketJourney.unproved_message(checks, Map.fetch!(context, :harness_id)) <> "\n" <> refusals)

  # What the Conductor said of the checks it did not waive, given back with the ones the run did not ask about.
  defp refusals(checks, requests) do
    case for %{check_id: id, refusal: refusal} <- requests, is_binary(refusal), do: %{check_id: id, reason: refusal} do
      [] -> ""
      refused -> WaiverRequests.refused_message(checks, refused) <> "\n"
    end
  end

  # The run asked the Conductor to waive every check still open, so the step waits for its answers
  # (`SymphonyElixir.WaiverRequests`): one it refused goes back to the code with its words, one no
  # Conductor can answer is the person's, and with neither the checks are read again.
  defp await_waivers(checks, context) do
    case sink(context).await_waiver_answers(context, Enum.map(checks, & &1.id)) do
      {:ok, %{refused: [_ | _] = refused}} ->
        {:ok, {WaiverRequests.refused_message(checks, refused) <> "\n", 1}}

      {:ok, %{unanswered: [_ | _] = unanswered}} ->
        checks = Enum.filter(checks, &(&1.id in unanswered))
        to = sink(context).handoff_state(context)
        question = ChecksHold.question(ticket_name(context), checks, to, :no_waiver_answer)
        {:ask, "The Conductor gave no answer on waiving #{Enum.join(unanswered, ", ")}, so Symphony asks the person.\n", question}

      {:ok, _waived} ->
        read_checks(context)

      {:error, reason} ->
        Logger.warning("The plan's checks step of #{ticket_name(context)} could not wait for the Conductor's answers: #{inspect(reason)}")
        unproved_checks(checks, context)
    end
  end

  # The open checks without the `removed` ones whose text is gone, which are recorded as proved;
  # one whose text is still there says where (`found`).
  defp searched(open, context) do
    {removed, others} = Enum.split_with(open, &(Map.get(&1, :type) == "removed"))
    faults = Enum.map(removed, &{&1, CheckSearch.fault(context.workspace, &1)})
    gone = for {check, nil} <- faults, do: check
    if gone != [], do: sink(context).prove_searched(context, gone)
    others ++ for({check, fault} <- faults, is_binary(fault), do: Map.put(check, :found, fault))
  end

  defp failed_proofs(context) do
    case sink(context).proof_claims(context) do
      [] -> []
      claims -> CheckProof.unproved(claims, &in_checkout?(context, &1), &CheckSearch.fault(context.workspace, &1), &test_fault(context, &1.rests_on.tests))
    end
  end

  defp test_fault(context, tests), do: QaPreCheck.test_fault(tests, Path.expand(context.workspace), manifest: Map.get(context, :manifest))

  defp in_checkout?(context, path), do: File.regular?(Path.join(Path.expand(context.workspace), path))

  defp refused_checks(checks, context, output) do
    case sink(context).refuse_checks(context, checks) do
      :retry -> {:ok, {output, 1}}
      :ask -> {:ask, output, ChecksHold.question(ticket_name(context), checks, sink(context).handoff_state(context))}
    end
  end

  # What Code Review asked for, which a findings step that passed carries to the code step after it:
  # its output is otherwise kept, and shown to nobody who writes the code.
  defp requested_changes(step, context) do
    with true <- Phases.findings_command() in commands(step, context),
         {:ok, events} <- sink(context).read_ticket_events(context),
         requested when is_binary(requested) <- Findings.requested_changes(events) do
      %{step: step, output: requested, asked_by_review: true}
    else
      _none -> nil
    end
  end

  defp read_findings(context) do
    with {:ok, events} <- sink(context).read_ticket_events(context) do
      answered = sink(context).answered_questions(context)

      case Findings.read(events, answered) do
        %{output: output, repeats: []} -> {:ok, {output, 0}}
        %{output: output, repeats: repeats} -> {:ask, output, Findings.question(ticket_name(context), repeats)}
      end
    end
  end

  defp complete({outcome, output, details}, step, context, attempt, duration_ms) do
    {whole, details} = Map.pop(details, :whole_output)
    output = output |> text() |> CommandOutput.keep_head_and_tail(@output_max_bytes)
    whole = whole && text(whole)
    kept = if whole, do: CommandOutput.keep_head_and_tail(whole, @whole_output_max_bytes), else: output
    artifacts = output_artifact(kept, step, context)
    timed = Map.put(step_payload(step), :duration_ms, duration_ms)

    case outcome do
      :passed ->
        passed = timed |> Map.put(:outcome, "passed") |> Map.merge(Map.take(details, [:reason, :plan_version, :signal_details]))
        record(context, "step.completed", passed, artifacts, head_sha: clean_head(context))
        :passed

      :failed ->
        record(context, "step.completed", failed_payload(timed, context, step, output, details), artifacts)
        {:failed, output, write_whole(whole, step, context)}

      :no_result when attempt < step.no_result_limit ->
        again = %{outcome: "failed", returns_to: step.id, returns_to_title: step.title, reason: failure_reason(output)}
        record(context, "step.completed", timed |> Map.merge(details) |> Map.merge(again), artifacts)
        {:again, output}

      :no_result ->
        pause(question(step, context, output), step, context, {output, whole, details}, timed, artifacts)

      {:ask, request} ->
        pause(request, step, context, {output, whole, details}, timed, artifacts)
    end
  end

  # A failed step's `step.completed`: where it returns to and why, from its output, or as the command
  # said it (`details`, which may carry more, such as the End-to-end tests step's failing suites).
  defp failed_payload(timed, context, step, output, details) do
    timed
    |> Map.merge(failed_to(context, step))
    |> Map.put(:reason, failure_reason(output))
    |> Map.merge(details, fn key, ours, theirs -> if key == :signal_details, do: Map.merge(ours, theirs), else: theirs end)
  end

  @doc """
  Why a machine step failed, in the one line its `step.completed` carries (`reason`): the command
  that ended it, how it ended (its exit status, or that it gave no result or could not run) and the
  last line it printed, or the one that says a process of it was killed for memory. Read from
  `output` as `run_commands/5` writes it, never guessed from what a tool prints: the whole output
  stays the step's artifact.
  """
  @spec failure_reason(String.t()) :: String.t()
  def failure_reason(output) when is_binary(output) do
    lines = output |> String.replace(~r/\e\[[0-9;]*[A-Za-z]/, "") |> String.split("\n") |> Enum.map(&String.trim/1) |> Enum.reject(&(&1 == ""))
    {last_command, after_it} = last_command(lines)
    {ends, printed} = Enum.split_with(after_it, &Regex.match?(@end_line, &1))

    [command_part(last_command, List.last(ends)), Enum.find(printed, &MemoryKills.memory_line?/1) || List.last(printed)]
    |> Enum.reject(&is_nil/1)
    |> Enum.join(": ")
    |> StepAnswer.reason()
  end

  defp last_command(lines) do
    case lines |> Enum.reverse() |> Enum.split_while(&(not String.starts_with?(&1, "$ "))) do
      {after_it, ["$ " <> command | _earlier]} -> {command, Enum.reverse(after_it)}
      {all, []} -> {nil, Enum.reverse(all)}
    end
  end

  defp command_part(nil, nil), do: nil
  defp command_part(nil, how), do: how_ended(how)
  defp command_part(command, nil), do: "`#{SecretRedaction.first_characters(command, @reason_command)}`"
  defp command_part(command, how), do: "`#{SecretRedaction.first_characters(command, @reason_command)}` #{how_ended(how)}"

  defp how_ended("(exit status " <> status), do: "exited " <> String.trim_trailing(status, ")")
  defp how_ended(how), do: how |> String.trim_leading("(") |> String.trim_trailing(")")

  defp failed_to(context, %_{on_fail: on_fail} = step) do
    ends_run? = Map.get(context, :failure_ends_run?, fn _step -> false end)

    with %_{id: id, title: title} <- Enum.find(Map.get(context, :steps, []), &(&1.id == on_fail)),
         {:ends_run, false} <- {:ends_run, ends_run?.(step)} do
      %{outcome: "failed", returns_to: id, returns_to_title: title}
    else
      # Why it ends rides in the event's free map: a Symphony of the build before refuses a field it does not know.
      {:ends_run, true} -> Map.put(failed_to_the_end(), :signal_details, %{failed_on_same_inputs: true})
      _no_step -> failed_to_the_end()
    end
  end

  defp failed_to_the_end, do: %{outcome: "failed", returns_to: @ended, returns_to_title: @ended_title}

  # At the no-result cap, or on a failure that came back, the step asks the person; a Question the
  # store refuses fails the step to its `on_fail` instead, so the run never runs it a third time on
  # its own.
  defp pause(request, step, context, {output, whole, details}, timed, artifacts) do
    case sink(context).ask_question(context, request, step.id) do
      {:ok, question_id} ->
        record(context, "step.completed", timed |> Map.merge(%{outcome: "paused", question_id: question_id}) |> Map.merge(details), artifacts)
        {:paused, question_id}

      {:error, reason} ->
        Logger.warning("Step runner could not ask about step #{step.id} of #{ticket_name(context)}: #{inspect(reason)}")
        record(context, "step.completed", failed_payload(timed, context, step, output, details), artifacts)
        {:failed, output, write_whole(whole, step, context)}
    end
  end

  defp text(output), do: output |> IO.iodata_to_binary() |> String.replace_invalid()

  # Where the agent reads the whole output of the step's last failure.
  defp write_whole(nil, _step, _context), do: nil
  defp write_whole(output, %_{id: id}, context), do: CommandOutput.write_whole(context, "symphony-step-output-#{id}.log", output)

  @doc """
  The Question a machine step asks once it ended with no result `no_result_limit` times in a row:
  the last lines of its output, and the ways forward (go on past the step, run it again; the Inbox
  takes the person's own words too). The End-to-end tests step's offers no way past it: it never
  passes by default (`EndToEndTests.timeout_question/3`).
  """
  @spec question(step(), context(), String.t()) :: map()
  def question(%_{id: "e2e_tests"} = step, context, output),
    do: EndToEndTests.timeout_question(context, step.no_result_limit, output_excerpt(output))

  def question(%_{} = step, context, output) do
    name = ticket_name(context)
    title = PlainWords.scrub(step.title)
    times = step.no_result_limit

    %{
      title: String.slice("#{name}: #{title} gave no result #{times} times", 0, 120),
      question: "#{title} on #{name} stopped at its time limit #{times} times in a row. Should Symphony go on past it, or run it again?",
      why:
        "Symphony ran #{title} on #{name} #{times} times and each time it ran out of time before it finished, so it does not run it a third time on its own. " <>
          "The last lines it printed: #{output_excerpt(output)}. The full output is on the ticket's timeline.",
      if_unanswered: "#{name} stays paused on this step and Symphony starts nothing on it.",
      recommendation_reason: "A step that hangs twice is likely to hang again, so the run is better off moving on and leaving the check to review.",
      options: [
        %{
          label: @go_on,
          effect: "Symphony counts #{title} as done on #{name} and runs the next step.",
          recommended: true,
          tradeoffs: [%{kind: "risk", text: "What this step checks is not checked on this run."}]
        },
        %{
          label: @run_again,
          effect: "Symphony runs #{title} on #{name} again, with the same time limit.",
          recommended: false,
          tradeoffs: [%{kind: "cost", text: "It may run out of time again."}]
        }
      ]
    }
  end

  defp output_excerpt(output) do
    excerpt =
      output
      |> String.split(["\r\n", "\n"], trim: true)
      |> Enum.reject(&(String.trim(&1) == ""))
      |> Enum.take(-@question_lines)
      |> Enum.join("; ")
      |> PlainWords.scrub()

    case excerpt do
      "" -> "nothing"
      text -> SecretRedaction.last_characters(text, @question_chars)
    end
  end

  defp ticket_name(context), do: Map.get(context, :identifier) || "this ticket"

  @typedoc """
  What else a turn's prompt says of its step (`prompt_section/3`): that the turn before ended without
  the step's end (`reminder`), or while Symphony could not be reached (`unreached`), where an orchestrated step's answer goes (`answer_path`) and why the
  last one was refused (`answer_error`), the Question the step paused on with its answer (`resume`),
  and the answers earlier orchestrated steps of the run gave (`answers`).
  """
  @type turn_notes :: %{
          optional(:reminder) => boolean(),
          optional(:unreached) => boolean(),
          optional(:answer_path) => Path.t(),
          optional(:answer_error) => String.t(),
          optional(:resume) => Questions.question() | [Questions.question()] | map() | [map()],
          optional(:restarted) => :mid_step | :between_steps,
          optional(:answers) => [{step(), map()}]
        }

  @doc """
  The section a turn's prompt carries for the step it is on: the step and how it ends, and when a
  machine step failed before it, which one, the start and the end of its output (#{@prompt_output_bytes} bytes), the file that holds all of it,
  and what the base branch brought when it was merged in since;
  each tool named as `harness`'s agent calls it (`SymphonyElixir.ToolNames`);
  with `notes` (`t:turn_notes/0`), the reminder, the answer file, the Question it resumes from and
  the earlier steps' answers.
  """
  @spec prompt_section(step(), carry(), turn_notes(), ToolNames.harness()) :: String.t()
  def prompt_section(%_{} = step, carry, notes, harness) do
    [
      "Step runner:",
      "",
      "- This turn is the `#{step.id}` step (#{step.title}) of the run's step list. Symphony runs the list's machine steps (a build, checks, tests) itself " <>
        "between turns, with this session closed, and a machine step that fails brings the run back to the step it names, with its output."
    ]
    |> Kernel.++(what_waits_for_the_handoff(step))
    |> Kernel.++(how_it_ends(step, notes, harness))
    |> Kernel.++(reminder(step, notes))
    |> Kernel.++(resumed(Map.get(notes, :resume)))
    |> Kernel.++(restarted(Map.get(notes, :restarted)))
    |> Kernel.++(earlier_answers(Map.get(notes, :answers, [])))
    |> Kernel.++(step_prompt(step))
    |> Kernel.++(failure(carry))
    |> Enum.join("\n")
  end

  # The rest of the prompt speaks of pushing and of the pull request to every turn of the run.
  defp what_waits_for_the_handoff(%_{id: "code"}) do
    ["- The run's `handoff` step pushes the branch and opens the pull request, after the checks: in this step, commit your work and end the step."]
  end

  defp what_waits_for_the_handoff(%_{id: "fix"}) do
    ["- The run's `handoff` step pushes the fix, after the checks: in this step, commit your work and end the step."]
  end

  defp what_waits_for_the_handoff(_step), do: []

  defp how_it_ends(%_{mode: "delegated", id: id}, _notes, harness) do
    [
      ~s(- End this step by recording `step.completed` for it with `#{ToolNames.call_name(harness, "ticket_record")}` (payload `step_id: "#{id}"`, `mode: "delegated"`, its title and an ) <>
        "`outcome`): `passed` when its work is done; `failed` with the step it `returns_to`; `skipped` with a `reason`. If only a person can settle " <>
        "what the step needs, ask them with the question tool and end the turn: the step pauses on the question and the answer resumes it here."
    ]
  end

  defp how_it_ends(%_{mode: "orchestrated", answer: answer} = step, notes, _harness) when map_size(answer) > 0 do
    fields = answer |> Enum.sort() |> Enum.map_join(", ", fn {name, type} -> "`#{name}` (#{type})" end)

    [
      "- End this step by writing your answer as one JSON object to `#{Map.get(notes, :answer_path, "the answer file")}`, with the fields #{fields}. " <>
        "Symphony reads it once the turn ends and checks it before the `#{step.id}` step passes. If only a person can settle it, ask them with the " <>
        "question tool and end the turn: the step pauses on the question and the answer resumes it here."
    ]
  end

  defp how_it_ends(_step, _notes, _harness), do: []

  defp reminder(%_{mode: "delegated", id: id}, %{unreached: true}) do
    ["- Symphony could not be reached in the last turn, and holds no record of how the `#{id}` step ended. It answers again now: finish what is left of the step, and record its `step.completed`."]
  end

  defp reminder(%_{mode: "delegated", id: id}, %{reminder: true}) do
    ["- Reminder: the last turn ended without recording `step.completed` for the `#{id}` step. Record it now; a second turn without it fails the step."]
  end

  defp reminder(%_{mode: "orchestrated"}, %{answer_error: error}) when is_binary(error) do
    [
      "- Your last answer was refused: #{error}. The file is as you left it: read it and correct it there, or write the whole answer again, " <>
        "before you end this turn; a second refused answer fails the step."
    ]
  end

  defp reminder(_step, _notes), do: []

  # The questions the step paused on, each with the person's answer: the option they picked, when
  # they picked one, and their words.
  defp resumed(%{question: _question, answer: %{text: _answer}} = question), do: resumed([question])

  defp resumed([_ | _] = questions) do
    intro =
      case questions do
        [_one] -> "- Symphony paused this step on a question, and the person answered it. Go on with the step as the answer says. The question and the answer, verbatim:"
        _many -> "- Symphony paused this step on #{length(questions)} questions, and the person answered them all. Go on with the step as the answers say. The questions and the answers, verbatim:"
      end

    text = Enum.map_join(questions, "\n\n", &answered/1)
    [intro, "", PromptSafety.linear_block(text, "step_question", @prompt_output_bytes * 8)]
  end

  defp resumed(_none), do: []

  @doc """
  The section that opens a turn with the answers the person changed after the run went on from
  them (an Undo and a new answer, `SymphonyElixir.Runner.Answers.take_corrections/1`): each
  question, the answer taken back (`was`) and the new one, and what to do about it; and with the
  ones they took back and gave none for yet (`taken_back: true`): the run stops what depends on
  them, and its step waits for the new answer. Empty for none.
  """
  @type changed_answer ::
          %{question: String.t(), was: String.t() | nil, answer: %{text: String.t(), label: String.t() | nil}}
          | %{question: String.t(), was: String.t() | nil, taken_back: true}
  @spec correction_section([changed_answer()]) :: String.t()
  def correction_section(corrections) when is_list(corrections) do
    {taken_back, changed} = Enum.split_with(corrections, &Map.get(&1, :taken_back))
    changed_section(changed) <> taken_back_section(taken_back)
  end

  defp taken_back_section([]), do: ""

  defp taken_back_section(taken_back) do
    text = Enum.map_join(taken_back, "\n\n", &"Question: #{&1.question}\n\nAnswer taken back: #{&1.was || "(not kept)"}")

    Enum.join(
      [
        "The person took back an answer this run may have gone on from, and gave no new one yet. Stop any work that depends on it " <>
          "and undo what it made you change; do not act on it again. End this turn: the step waits for the person's new answer. " <>
          "The question and the answer taken back, verbatim:",
        "",
        PromptSafety.linear_block(text, "taken_back_answer", @prompt_output_bytes * 8)
      ],
      "\n"
    ) <> "\n\n"
  end

  defp changed_section([]), do: ""

  defp changed_section(corrections) do
    text = Enum.map_join(corrections, "\n\n", &(answered(&1) <> "\n\nAnswer taken back: #{&1.was || "(not kept)"}"))

    Enum.join(
      [
        "The person changed an answer this run already went on from. Redo what depended on the earlier answer, then go on with this step as the new answer says. The question, the new answer and the one taken back, verbatim:",
        "",
        PromptSafety.linear_block(text, "changed_answer", @prompt_output_bytes * 8)
      ],
      "\n"
    ) <> "\n\n"
  end

  @doc """
  The step run `run_id` walks on the ticket `issue_id` now: the step of its newest step event when
  that is a `step.started`, nil when it walks none (no step event, or its last step ended) or the
  ticket's history cannot be read. A question the run's agent asks is asked at it, so its answer,
  and a change to it, go back to that step.
  """
  @spec walking_step(String.t(), String.t() | nil) :: String.t() | nil
  def walking_step(issue_id, run_id) when is_binary(issue_id) and is_binary(run_id) do
    events = with {:error, _reason} <- TicketEvents.query(issue_id, types: ["step.started", "step.completed"], limit: :all), do: []

    case events |> Enum.filter(&(&1.run_id == run_id)) |> Enum.max_by(&event_order/1, fn -> nil end) do
      %{type: "step.started", payload: %{step_id: step_id}} -> step_id
      _ended_or_none -> nil
    end
  end

  def walking_step(_issue_id, _run_id), do: nil

  @doc """
  The changed answers the ticket of `context` owes its run of `kind`
  (`SymphonyElixir.RemoteRuns.Control.corrections/2`), for its next turn to open with
  (`correction_section/1`); the run takes them once its session started with them
  (`record_corrections/3`). A run with no id could not record taking them, so it is given none,
  and says so.
  """
  @spec owed_corrections(ticket_reader(), String.t() | nil) :: [Control.answer()]
  def owed_corrections(%{run_id: run_id} = context, kind) when is_binary(run_id),
    do: Control.corrections(%{repo_key: context.repo_key, issue_id: context.issue_id}, kind)

  def owed_corrections(context, kind) do
    case Control.corrections(%{repo_key: context.repo_key, issue_id: context.issue_id}, kind) do
      [] ->
        []

      owed ->
        Logger.warning("Changed answers not given to a run with no id issue_id=#{context.issue_id} questions=#{Enum.map_join(owed, ",", & &1.question_id)}")
        []
    end
  end

  @doc """
  The section a turn opens with for the changed answers `owed` (`owed_corrections/2`, or on a host
  the runner's), as `correction_section/1` gives it. Each answer carries `question`, `was`, `text`
  and `label`, by atom or string key.
  """
  @spec corrections_section([map()]) :: String.t()
  def corrections_section(owed) do
    owed
    |> Enum.map(&section_entry/1)
    |> correction_section()
  end

  defp section_entry(owed) do
    entry = %{question: field(owed, :question), was: field(owed, :was)}

    if field(owed, :taken_back),
      do: Map.put(entry, :taken_back, true),
      else: Map.put(entry, :answer, %{text: field(owed, :text) || "", label: field(owed, :label)})
  end

  @doc """
  The questions on `context`'s ticket whose answer the run of `context` took (`record_taken/3`) and
  a person took back since (Undo), with none given yet: open again, oldest first. Its step waits on
  them, and the new answer reaches it as a changed answer.
  """
  @spec taken_back_questions_of_run(context()) :: [String.t()]
  def taken_back_questions_of_run(%{run_id: run_id} = context) when is_binary(run_id) do
    events = with {:error, _reason} <- TicketEvents.query(context.issue_id, types: ["question.answer_delivered"], limit: :all), do: []
    taken = MapSet.new(for %{payload: %{run_id: ^run_id, question_id: id}} <- events, do: id)

    for %{taken_back: [_ | _], id: id} <- Questions.open({:ticket, context.repo_key, context.issue_id}), MapSet.member?(taken, id), do: id
  end

  def taken_back_questions_of_run(_context), do: []

  @doc "The questions in `owed` (as `owed_corrections/2` gives them) whose answer was taken back with none given yet: the step waits on them."
  @spec taken_back_questions([map()]) :: [String.t()]
  def taken_back_questions(owed), do: for(entry <- owed, field(entry, :taken_back), do: field(entry, :question_id))

  defp field(map, key), do: Map.get(map, key, Map.get(map, Atom.to_string(key)))

  @doc """
  Records that the run of `context`, of `kind`, took the answers `taken` (each `{question_id,
  delivery_id}`): its walk went on from them (`question.answer_delivered`). A later change to one is
  then owed to a run of its kind as a correction (`SymphonyElixir.RemoteRuns.Control.corrections/2`).
  """
  @spec record_taken(ticket_reader(), String.t() | nil, [{String.t(), String.t()}]) :: :ok
  def record_taken(context, kind, taken) do
    # The notice of an answer taken back is no answer the run goes on from.
    for {question_id, delivery_id} <- taken, not String.ends_with?(delivery_id || "", ":back") do
      payload = Map.reject(%{question_id: question_id, delivery_id: delivery_id, run_id: context.run_id, kind: kind}, fn {_key, value} -> is_nil(value) end)
      :ok = sink(context).record_event(context, "question.answer_delivered", payload, [])
    end

    :ok
  end

  @doc """
  Records that the run of `context`, of `kind`, took the changed answers `owed` (as
  `owed_corrections/2` gives them, by atom or string key): its session started with them
  (`question.answer_corrected`), and it took each as the answer it now goes on from (`record_taken/3`).
  """
  @spec record_corrections(ticket_reader(), String.t() | nil, [map()]) :: :ok
  def record_corrections(context, kind, owed) do
    taken = Enum.map(owed, &{field(&1, :question_id), field(&1, :delivery_id)})

    for {question_id, delivery_id} <- taken do
      payload = %{question_id: question_id, delivery_id: delivery_id, run_id: context.run_id}
      :ok = sink(context).record_event(context, "question.answer_corrected", payload, [])
    end

    record_taken(context, kind, taken)
  end

  defp answered(%{question: question, answer: %{text: words} = answer} = asked) do
    case Map.get(answer, :label) || Questions.option_label(asked) do
      label when is_binary(label) and label != words -> "Question: #{question}\n\nPicked: #{label}\n\nAnswer: #{words}"
      _words_only -> "Question: #{question}\n\nAnswer: #{words}"
    end
  end

  defp restarted(:mid_step) do
    [
      "- This run was cut off while this step's turn was under way (Symphony, or the machine it ran on, restarted, or that machine ran out of memory), and it goes on from where it stopped. " <>
        "What the turn had running (servers, commands) is gone. " <>
        "When this session remembers the turn, go on from where it was; otherwise read the workspace and the ticket's history first. " <>
        "Do not redo what is already done: the steps before this one are done, and your changes in the workspace are kept."
    ]
  end

  defp restarted(:between_steps) do
    [
      "- This run was cut off between its steps (Symphony, or the machine it ran on, restarted, or that machine ran out of memory), and it goes on from this step. " <>
        "The steps before it are done (the ticket's history holds them), and the workspace is kept: do not redo them."
    ]
  end

  defp restarted(_none), do: []

  defp earlier_answers([]), do: []

  defp earlier_answers(answers) do
    ["- Earlier steps of this run answered:" | Enum.map(answers, fn {%_{id: id, title: title}, answer} -> "  - `#{id}` (#{title}): #{Jason.encode!(answer)}" end)]
  end

  defp step_prompt(%_{mode: "orchestrated", prompt: prompt}) when is_binary(prompt), do: ["", prompt]
  defp step_prompt(_step), do: []

  defp failure(nil), do: []

  defp failure(%{asked_by_review: true, output: output}) do
    [
      "- Code Review asked for these changes. Make each one; the next review checks them by id.",
      "",
      output_block(output, "code_review_changes")
    ]
  end

  defp failure(%{step: %_{id: id}, base_conflict: %{branch: branch, files: files, base_files: base_files}}) do
    {done, next} =
      if id == "handoff",
        do: {"done and checked", "runs again the steps that read what changed"},
        else: {"done", "runs the checks"}

    changed = named_files(base_files, "`git diff --name-only HEAD...origin/#{branch}` lists them")

    [
      "- Your work is #{done}, but #{branch} moved while you worked, and the two conflict in #{Enum.join(files, ", ")}. " <>
        "Nothing is pushed yet. Run `git merge origin/#{branch}`, resolve the conflict keeping both sides' work, and commit the merge.",
      "- #{branch} changed #{changed}. `git diff HEAD...origin/#{branch} -- #{Enum.join(files, " ")}` shows its side of the conflict.",
      "- After this turn Symphony #{next}, then pushes the branch."
    ]
  end

  defp failure(%{held: true, step: %_{} = step, output: output}) do
    ["- The `#{step.id}` step (#{step.title}) has not run on your work yet: fix what is below first. Symphony runs it after this turn.", "", output_block(output, "step_output")]
  end

  defp failure(%{step: %_{} = step, output: output} = carry) do
    where = if path = carry[:output_path], do: " " <> CommandOutput.say_where_whole_output_is(path), else: ""
    ended = if carry[:paused], do: "paused on that question. Its output is below; ", else: "failed. Fix what its output shows; "

    ["- The `#{step.id}` step (#{step.title}) #{ended}Symphony runs it again after this turn.#{where}"] ++
      fixed_files(carry[:fixed_files]) ++
      merged_base(carry[:merged_base]) ++
      ["", output_block(output, "step_output")]
  end

  defp output_block(output, tag) do
    output
    |> CommandOutput.keep_head_and_tail(@prompt_output_bytes)
    |> PromptSafety.linear_block(tag, @prompt_output_bytes * 8)
  end

  defp fixed_files(nil), do: []

  defp fixed_files(files),
    do: [
      "- Before that, Symphony applied the repository's format and lint fixes to #{named_files(files, "`git log --stat` lists them")}, and committed them. Read such a file again before you edit it."
    ]

  defp merged_base(nil), do: []

  # The failure is of the branch before the merge, which may have fixed it.
  defp merged_base(%{branch: branch} = merged) do
    [
      "- After that failure Symphony merged #{branch} into this branch: #{branch} had moved since the run took it in, and the step has not run since. " <>
        brought_in(merged) <>
        "Run the failed test first: it may pass now, and then there is nothing to fix."
    ]
  end

  # A merge may bring in commits and no file.
  defp brought_in(%{files: []}), do: ""

  defp brought_in(%{files: files, file_count: count, head_before: head}),
    do: "The merge brought in #{named_files(files, count, "`git diff --name-only #{head} HEAD` lists them")}. "

  defp named_files(files, how_to_list), do: files |> Enum.take(@merged_files_named_max) |> named_files(length(files), how_to_list)

  defp named_files(named, count, how_to_list) do
    more = if count > length(named), do: " and #{count - length(named)} more (#{how_to_list})", else: ""
    Enum.join(named, ", ") <> more
  end

  @doc """
  Records with `text` that the base branch was merged in after the machine step `step` failed (`merge`: the
  `branch`, all the `files` it brought in and `head_before`, where this branch was until then), and answers it as the step's carry has it (`t:merged_base/0`). It is
  a `note` with a signal, so a run that takes over before the agent's turn reads it back
  (`restart_point/2`).
  """
  @spec record_base_merged(step(), map(), String.t(), context()) :: merged_base()
  def record_base_merged(%_{id: id}, %{files: files} = merge, text, context) do
    named = Enum.take(files, @merged_files_named_max)
    merged = Map.merge(merge, %{files: named, file_count: length(files)})
    details = Map.merge(merged, %{step_id: id, reason: text})
    record(context, "note", %{text: text, signal: @base_merged_signal, signal_details: details}, [])
    merged
  end

  # The base branch as it was merged in after `completed`, the failure of the step, by the same run; nil when not.
  defp read_base_merged(%{payload: %{step_id: id}} = completed, context) do
    events = sink(context).step_events(context)

    merges =
      for %{type: "note", payload: %{signal: @base_merged_signal, signal_details: details}} = note <- events,
          note.run_id == completed.run_id and event_order(note) > event_order(completed),
          %{step_id: ^id} = merge <- [TicketContext.with_atom_keys(details)],
          do: merge

    if merge = List.last(merges), do: Map.take(merge, [:branch, :files, :file_count, :head_before])
  end

  @typedoc "How an agent step ended, as the agent recorded it (`agent_outcome/3`), or `:none`."
  @type outcome :: {:passed, nil} | {:skipped, String.t()} | {:failed, String.t()} | {:paused, String.t()} | :none

  @doc """
  How the agent ended the delegated `step` it worked on since `since`: the last `step.completed` it
  recorded for the step in this run (`context.run_id`), read from the ticket's ledger; `:none` when
  it recorded none.
  """
  @spec agent_outcome(step(), context(), DateTime.t()) :: outcome()
  def agent_outcome(%_{id: id}, context, %DateTime{} = since) do
    id |> agent_completion(context, since) |> outcome()
  end

  defp agent_completion(id, context, since), do: sink(context).find_agent_completion(context, id, since)

  @doc """
  Puts the step's `transcript_lines` on the `step.completed` the agent recorded for `step` since
  `since`, once its turn is over. No such event, or no lines, leaves the ledger as it is.
  """
  @spec keep_agent_transcript(step(), context(), DateTime.t()) :: :ok
  def keep_agent_transcript(%_{id: id} = step, context, %DateTime{} = since) do
    with %{} = event <- agent_completion(id, context, since),
         [_ | _] = artifacts <- transcript_artifact(step, context) do
      sink(context).attach_artifacts(context, event, artifacts) |> attach_logged(id, context)
    end

    :ok
  end

  defp attach_logged(result, id, context),
    do: with({:error, reason} <- result, do: Logger.warning("Step runner could not put the transcript of #{id} on its end for #{ticket_name(context)}: #{inspect(reason)}"))

  defp outcome(nil), do: :none
  defp outcome(%{payload: %{outcome: "passed"}}), do: {:passed, nil}
  defp outcome(%{payload: %{outcome: "skipped"} = payload}), do: {:skipped, payload.reason}
  defp outcome(%{payload: %{outcome: "failed"} = payload}), do: {:failed, payload.returns_to}
  defp outcome(%{payload: %{outcome: "paused"} = payload}), do: {:paused, payload.question_id}

  @doc """
  The ids of the Questions the run of `context` (its `run_id`) asked on its ticket since `since`
  (the question tool), open or answered already, oldest first: the questions a step pauses on, all of which it waits for. One
  answered during the turn resumes the step at once on its answer, which the turn never read.
  """
  @spec asked_questions(context(), DateTime.t()) :: [String.t()]
  def asked_questions(context, %DateTime{} = since) do
    ticket = {:ticket, context.repo_key, context.issue_id}

    (Questions.open(ticket) ++ Questions.answered(ticket))
    |> Enum.filter(&(asked_by_run?(&1, context.run_id) and DateTime.compare(&1.asked_at, since) != :lt))
    |> Enum.sort_by(& &1.asked_at, DateTime)
    |> Enum.map(& &1.id)
  end

  defp asked_by_run?(%{asked_by: %{kind: :run} = asked_by}, run_id), do: Map.get(asked_by, :run_id) == run_id
  defp asked_by_run?(_question, _run_id), do: false

  @doc """
  Where the agent of the orchestrated `step` writes its answer: a file named after the step in
  `context`'s `answer_dir` (the run's private temp folder), else the system's temp folder.
  """
  @spec answer_path(step(), context()) :: Path.t()
  def answer_path(%_{id: id}, context), do: Path.join(Map.get(context, :answer_dir) || System.tmp_dir!(), "symphony-step-answer-#{id}.json")

  @doc """
  Removes the answer an earlier start of `step` left, so only one written since this start counts. It is
  for a step's start alone: a turn that asks for a refused answer again leaves it for the agent to correct.
  """
  @spec clear_answer(step(), context()) :: :ok
  def clear_answer(%_{} = step, context) do
    _result = runner(context).("rm -f #{shell_quote(answer_path(step, context))}", %{}, 30_000)
    :ok
  end

  @doc """
  The answer the agent of the orchestrated `step` wrote (`answer_path/2`), checked against the step's
  `answer` (`check_answer/2`): `{:ok, answer}`, or `{:error, why}` in plain words. A step with no
  `answer` passes with an empty one.
  """
  @spec read_answer(step(), context()) :: {:ok, map()} | {:error, String.t()}
  def read_answer(%_{answer: answer}, _context) when map_size(answer) == 0, do: {:ok, %{}}

  def read_answer(%_{} = step, context) do
    path = answer_path(step, context)

    case runner(context).("cat #{shell_quote(path)}", %{}, 30_000) do
      {:ok, {text, 0}} -> check_answer(step, text)
      _missing -> {:error, "no answer was written to #{path}"}
    end
  end

  @doc """
  Checks `text` against `step`'s `answer`: a JSON object holding each field with its type
  (`string`, `number`, `boolean`, `list`, `object`). Other fields are kept.
  """
  @spec check_answer(step(), String.t()) :: {:ok, map()} | {:error, String.t()}
  def check_answer(%_{answer: schema}, text) when is_binary(text) do
    with true <- byte_size(text) <= @answer_max_bytes || {:error, "the answer is over #{div(@answer_max_bytes, 1024)} KB"},
         {:ok, %{} = answer} <- decode_answer(text),
         [] <- missed(schema, answer) do
      {:ok, answer}
    else
      [_ | _] = missed -> {:error, "the answer lacks #{Enum.join(missed, ", ")}"}
      {:error, why} -> {:error, why}
    end
  end

  defp missed(schema, answer), do: for({name, type} <- Enum.sort(schema), not typed?(Map.get(answer, name), type), do: "`#{name}` (#{type})")

  defp decode_answer(text) do
    case Jason.decode(text) do
      {:ok, %{} = answer} -> {:ok, answer}
      {:ok, _other} -> {:error, "the answer is not a JSON object"}
      {:error, _reason} -> {:error, "the answer is not JSON"}
    end
  end

  defp typed?(value, "string"), do: is_binary(value)
  defp typed?(value, "number"), do: is_number(value)
  defp typed?(value, "boolean"), do: is_boolean(value)
  defp typed?(value, "list"), do: is_list(value)
  defp typed?(value, "object"), do: is_map(value)

  defp shell_quote(text), do: "'" <> String.replace(text, "'", "'\\''") <> "'"

  @doc """
  The step a new run of `context`'s ticket resumes at: when the ticket's last step event is a
  `step.completed` paused on a Question that is now answered, that step of `steps` with every
  Question the run that paused it asked at it and nobody withdrew, oldest first: the answered ones,
  and the ones still open, which the new run waits for before the step goes on; else nil, and nil
  when the answer picked the option that paused the ticket (`Questions.paused_by_pick?/1`): the
  run after the Director's Unblock walks from the start, as after their Stop. It is how
  a step paused by a run that is gone (Symphony restarted while it waited, its runner was lost)
  resumes on its answers.
  """
  @spec resume_point([step()], ticket_reader()) :: {step(), [Questions.question()]} | nil
  def resume_point(steps, context) when is_list(steps) do
    with [_ | _] = events <- sink(context).step_events(context),
         [_ | _] = step_events <- Enum.filter(events, &(&1.type in ["step.started", "step.completed"])),
         %{type: "step.completed", payload: %{outcome: "paused", step_id: id, question_id: question_id}} = paused <-
           Enum.max_by(step_events, &event_order/1),
         %_{} = step <- Enum.find(steps, &(&1.id == id)),
         ticket = {:ticket, context.repo_key, context.issue_id},
         %{state: :answered} = question <- Questions.find(ticket, question_id),
         false <- Questions.paused_by_pick?(question) do
      {step, step_questions(ticket, step.id, question, pause_started(step_events, paused))}
    else
      _none -> nil
    end
  end

  # Every question the run that asked `question` asked at the step in its last pause (since the step
  # last started), answered or open, oldest first: an earlier pause's questions were gone on from.
  defp step_questions(ticket, step_id, %{asked_by: %{run_id: run_id}} = question, since) when is_binary(run_id) do
    asked =
      for %{step: ^step_id, asked_by: %{run_id: ^run_id}} = asked <- Questions.answered(ticket) ++ Questions.open(ticket),
          since == nil or DateTime.compare(asked.asked_at, since) != :lt,
          do: asked

    [question | asked] |> Enum.uniq_by(& &1.id) |> Enum.sort_by(& &1.asked_at, DateTime)
  end

  defp step_questions(_ticket, _step_id, question, _since), do: [question]

  defp event_order(event), do: {DateTime.to_unix(event.at, :microsecond), event.seq}

  # When the paused step last started before it paused; nil when no start of it was recorded.
  defp pause_started(step_events, %{payload: %{step_id: id}} = paused) do
    started =
      for %{type: "step.started", payload: %{step_id: ^id}} = event <- step_events,
          event_order(event) < event_order(paused),
          do: event

    case started do
      [] -> nil
      _some -> Enum.max_by(started, &event_order/1).at
    end
  end

  @typedoc """
  Where a run goes on after a restart cut it off (`restart_point/2`): the step, what a
  machine step that failed before it carries to its turn, the agent session to resume (the
  interrupted turn's, for a step stopped mid-turn) and whether the step was stopped mid-turn.
  """
  @type restart :: %{step: step(), carry: carry(), session_id: String.t() | nil, mid_step: boolean()}

  @doc """
  The step a new run of `context`'s ticket goes on at because the ticket's last run was cut off while
  it was under way: Symphony restarted (an update's restart, a plain Restart, or Update Now Anyway;
  TP-1590), or the host it ran on did (a power cut) or stopped it for memory, and the new run goes to the same host. The
  ticket's newest step event (`step.started`, `step.completed`), with no phase change since
  (`phase.entered`, `ticket.moved`), must be a run's that the restart interrupted
  (`c:SymphonyElixir.PhaseSteps.StepSink.find_interrupted_run/2`) in the phase the ticket is in now; else nil,
  and the run walks its list from the start.

    * a step started and not ended (the restart stopped its turn, or its machine commands): the run
      goes on at that step. An agent step resumes the interrupted turn's session
      (`session_id`, the run's), so its conversation goes on; a machine step runs again;
    * a step that ended `passed` or `skipped` (the run waited between steps: for a slot or for the
      pause to lift): the run goes on at the step after it, and `:end` past the last one is nil;
    * a machine step that `failed`: the run goes on at the step its `on_fail` names, carrying the
      failed step's kept output and, when the run had merged the base branch in since the failure
      (`record_base_merged/4`), that it did, as the run would have; an agent step that failed goes on at the
      step it returns to;
    * a step `paused` on a Question is `resume_point/2`'s.

  No step that ended runs again, and the workspace the run worked in is kept.
  """
  @spec restart_point([step()], context()) :: restart() | nil
  def restart_point(steps, context) when is_list(steps) do
    with [_ | _] = events <- sink(context).step_events(context),
         %{type: type, run_id: run_id} = last when type in ["step.started", "step.completed"] and is_binary(run_id) <- newest_mark(events),
         %{} = run <- sink(context).find_interrupted_run(context, run_id),
         %_{} = step <- Enum.find(steps, &(&1.id == Map.get(last.payload, :step_id))),
         {:ok, point} <- point_after(steps, step, last, run, context) do
      point
    else
      _none -> nil
    end
  end

  defp newest_mark(events) do
    case Enum.filter(events, &(&1.type in ["step.started", "step.completed", "phase.entered", "ticket.moved"])) do
      [] -> nil
      marks -> Enum.max_by(marks, &{DateTime.to_unix(&1.at, :microsecond), &1.seq})
    end
  end

  defp point_after(_steps, step, %{type: "step.started"}, run, _context) do
    session_id = if machine?(step), do: nil, else: Map.get(run, :session_id)
    {:ok, %{step: step, carry: nil, session_id: if(is_binary(session_id), do: session_id), mid_step: true}}
  end

  defp point_after(steps, step, %{payload: %{outcome: outcome}}, _run, context) when outcome in ["passed", "skipped", "empty"] do
    # A step's commands are read from the changed files, which a run that has walked no step yet has not read.
    context = context |> Map.put(:steps, steps) |> Map.put_new_lazy(:changes, fn -> changes(context) end)

    with {:ok, next_step} <- next(steps, step, :passed),
         do: {:ok, %{step: next_step, carry: requested_changes(step, context), session_id: nil, mid_step: false}}
  end

  defp point_after(steps, %_{mode: "machine"} = step, %{payload: %{outcome: "failed"}} = completed, _run, context) do
    with {:ok, next_step} <- next(steps, step, :failed),
         do: {:ok, %{step: next_step, carry: carried(step, completed, context), session_id: nil, mid_step: false}}
  end

  # An agent step that failed goes back to the step it names, as `return_walk` takes it.
  defp point_after(steps, _step, %{payload: %{outcome: "failed", returns_to: returns_to}}, _run, _context) do
    with %_{} = next_step <- Enum.find(steps, &(&1.id == returns_to)),
         do: {:ok, %{step: next_step, carry: nil, session_id: nil, mid_step: false}}
  end

  defp point_after(_steps, _step, _completed, _run, _context), do: nil

  # The file of the whole output went with the run that wrote it.
  defp carried(step, completed, context) do
    output = kept_output(completed, context)
    path = if output != "" and keeps_whole_output?(step), do: write_whole(output, step, context)
    carry = failure_carry(step, output, path)

    if merged = read_base_merged(completed, context), do: Map.put(carry, :merged_base, merged), else: carry
  end

  @doc """
  What the machine step `step`, whose last end paused on a Question, carries to the agent step an answer
  sends it to: its output as it was kept, and the file that holds the whole of it. Nil when no output of it
  is kept.
  """
  @spec paused_carry(step(), context()) :: carry()
  def paused_carry(%_{id: id} = step, context) do
    ends = for %{type: "step.completed", payload: %{step_id: ^id}} = ended <- sink(context).step_events(context), do: ended

    with [_ | _] <- ends,
         %{output: output} = carry when output != "" <- carried(step, Enum.max_by(ends, &event_order/1), context) do
      Map.put(carry, :paused, true)
    else
      _none -> nil
    end
  end

  # Any step but one whose output is Symphony's own report: a static check's, the findings, the plan's checks.
  defp keeps_whole_output?(%ListStep{box: box}) when box != nil, do: box in [:tests, :wider]
  defp keeps_whole_output?(%_{id: id}), do: id not in ["findings", "plan_checks"]

  # What a failed machine step printed, from the output its `step.completed` kept; nothing when it
  # is gone.
  defp kept_output(completed, context) do
    with [id | _rest] <- completed.artifacts,
         {:ok, output} <- sink(context).read_artifact(context, id) do
      output
    else
      _gone -> ""
    end
  end

  @doc "The signal of the note `record_base_merged/4` writes."
  @spec base_merged_signal() :: String.t()
  def base_merged_signal, do: @base_merged_signal

  @doc "What a failed step's `returns_to` says when the run ends there."
  @spec ended() :: String.t()
  def ended, do: @ended

  @doc "The label of the option that sends a machine step's Question to the agent step it fails to."
  @spec back_to_code() :: String.t()
  def back_to_code, do: @back_to_code

  @doc "The label of the option that goes on past a machine step's Question, counting the step done."
  @spec go_on_past() :: String.t()
  def go_on_past, do: @go_on

  @doc """
  Records that a person's answer took the run on past the machine step `step` (`go_on_past/0`): it
  ends `skipped`, saying so, on the clean head it was decided on, so the push gate counts it as it
  does any skip of Symphony's. `context` needs `changes` (`changes/1`).
  """
  @spec record_gone_past(step(), context()) :: :ok
  def record_gone_past(step, context) do
    reason = "a person's answer went on past it"
    record(context, "step.completed", Map.merge(step_payload(step), %{outcome: "skipped", reason: reason}), [], head_sha: clean_head(context))
    :ok
  end

  @doc "The label of the option that runs a machine step again."
  @spec run_again() :: String.t()
  def run_again, do: @run_again

  @doc """
  What the answer to a machine step's Question says to do. On a no-result Question (`question/3`):
  go on past the step (`:go_on`), run it again (`:again`), or, in the person's own words, hand them
  to the agent step it returns to on failure (`:words`). The End-to-end tests step's Questions
  (`EndToEndTests`) run it again, send the answer to that agent step (`:words`), or, only when its
  tests fail where the ticket branched too, go on past it. Every answer to the findings step's Question
  (`Findings.question/2`) goes to that agent step (`:words`), and so does "Send it back for the
  checks" at the plan's checks step (`SymphonyElixir.ChecksHold.question/4`). It reads only the answer and the
  options, so the runner, which holds no Question, passes those alone.
  """
  @spec machine_resume(Questions.question() | map()) :: :go_on | :again | :words
  def machine_resume(%{answer: %{option: number}, options: options}) when is_integer(number) do
    case Enum.at(options, number - 1) do
      %{label: @go_on} -> :go_on
      %{label: @back_to_code} -> :words
      _again -> if Enum.any?([Findings, ChecksHold], & &1.asked_here?(%{options: options})), do: :words, else: :again
    end
  end

  def machine_resume(_question), do: :words

  @doc """
  Records a delegated or orchestrated step's start, as the turn for it starts, with `extra` fields
  on its payload (what the turn runs with: its `model`, `effort` and `session`).
  """
  @spec record_turn_started(step(), context(), map()) :: :ok
  def record_turn_started(%_{} = step, context, extra \\ %{}), do: record(context, "step.started", Map.merge(extra, step_payload(step)), [])

  @doc "Records a delegated or orchestrated step `passed` after `duration_ms`, as its turn ended."
  @spec record_turn_passed(step(), context(), non_neg_integer()) :: :ok
  def record_turn_passed(%_{} = step, context, duration_ms), do: record_turn_completed(step, context, %{outcome: "passed"}, duration_ms)

  @doc """
  Records the end of `step`'s turn Symphony saw, after `duration_ms`: `fields` say how
  (`outcome: "passed"`; `"failed"` with `returns_to`, whose title it fills; `"paused"` with
  `question_id`).
  """
  @spec record_turn_completed(step(), context(), map(), non_neg_integer()) :: :ok
  def record_turn_completed(%_{} = step, context, fields, duration_ms) do
    fields =
      case fields do
        %{returns_to: returns_to} -> Map.put(fields, :returns_to_title, title_of(context, returns_to))
        _other -> fields
      end

    record(context, "step.completed", step_payload(step) |> Map.merge(fields) |> Map.put(:duration_ms, duration_ms), transcript_artifact(step, context))
  end

  defp title_of(context, id) do
    case Enum.find(Map.get(context, :steps, []), &(&1.id == id)) do
      %_{title: title} -> title
      nil -> id
    end
  end

  defp step_payload(%_{id: id, title: title, mode: mode}), do: %{step_id: id, title: title, mode: mode}

  defp record(context, type, payload, artifacts, opts \\ []) do
    sink(context).record_event(context, type, payload, [artifacts: artifacts] ++ opts)
  end

  defp output_artifact(output, step, context), do: keep_artifact(output, ".log", "step_output", "output", step, context)

  # A turn that said nothing has no slice to keep.
  defp transcript_artifact(step, context) do
    case Map.get(context, :transcript_lines, []) do
      [] -> []
      lines -> keep_artifact(Transcript.encode(lines), ".ndjson", "transcript", "transcript", step, context)
    end
  end

  defp keep_artifact(bytes, extension, kind, name, step, context),
    do: sink(context).keep_artifact(context, bytes, %{kind: kind, label: "#{step.title} #{name}", extension: extension})

  defp notify(context, notice) do
    case Map.get(context, :on_step) do
      on_step when is_function(on_step, 1) -> on_step.(notice)
      nil -> :ok
    end
  end

  defp sink(%{sink: sink}), do: sink

  defp runner(context) do
    case Map.get(context, :command_runner) do
      runner when is_function(runner, 3) -> runner
      nil -> &Workspace.run_step_command(&1, context.workspace, nil, &2, &3)
    end
  end
end
