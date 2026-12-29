defmodule SymphonyElixir.QaAgent.Steps do
  @moduledoc """
  A stepped QA pass: with `phases.qa.stepped` on, a pass that runs one playbook with a step list
  (`phases.qa.playbooks.<kind>.steps`, else the playbook's default,
  `SymphonyElixir.Config.Schema.Phases.qa_steps/2`) walks that list instead of handing the agent the
  whole playbook in one session (`list/2`, `run/6`). With the switch off, in an epic review, on a
  pass that runs two playbooks other than `cli`, or for a playbook with no list, the pass is one agent session
  as before (`SymphonyElixir.QaAgent`).

  The `cli` playbook may run beside the playbook whose list the pass walks. The plan is then told
  (`priv/qa_steps/cli/plan.md`) to give each brief a `surface`: `app`, or `cli` for a step commands
  alone can walk. A `cli` brief's walk turn reads `priv/qa_steps/cli/walk.md` and the `cli`
  playbook's rules in place of the app's prompt and the launched app, and runs whether or not the
  app launched.

  Every step is recorded on the ticket's record under the pass's `run_id` (`step.started`,
  `step.completed`, `SymphonyElixir.PhaseSteps`), so the Director's timeline shows the pass as it
  runs.

  **Machine steps** run without a model (`PhaseSteps.run_machine_step/3`), with the QA pass's own
  commands (`Phases.qa_commands/0`) run here, through the QA driver the pass holds:

  - `symphony:qa_pre_checks`: the steps a recorded test proves (`SymphonyElixir.QaPreCheck`),
    proved as recorded, with nothing read from CI;
  - `symphony:qa_build`: `qa_build`, the app Symphony built for the commit; a build that failed
    fails the step;
  - `symphony:qa_launch`: `qa_launch_app` on the data the app starts on by itself, at the QA target's window
    size and in its appearance, then `qa_check_app` once the app had a moment to
    start; an app that is not healthy fails the step, and the agent steps between it
    and the quit step are skipped. It is the pass's health check of the app: each session that
    drives the app gets its own launch (below). It always runs: a pass with nothing on screen to
    judge rests on the app building, starting and checking healthy (the result's `app_check`: `built`
    from the build step, `launched` and `checked` from this one). When the plan answered
    `needs_app: false` and no walkthrough step is walked, the agent steps between the launch and the
    quit (the design check) are skipped, saying the plan found nothing on screen to
    judge, and the review's `pass` is a pass with `scope: none`, which `SymphonyElixir.QaVerification`
    accepts on the app check;
  - `symphony:qa_gallery`: the Component Gallery pictures the change changed
    (the driver's gallery changes): the gallery of the change's app and the gallery of its base's
    app each draw every entry in one run, at the QA target, and the pictures are compared by their
    pixels. The changed and new ones are copied into the pass's evidence folder, put on the ticket's history as
    one `evidence` event, and handed to the design check's session, named in its prompt; a removed
    one is listed and not judged. A step that could not draw or compare (no build of the base, a
    gallery that failed) fails with its reason, and never hands the design check every entry. A base
    whose own manifest has no gallery that draws a list is not drawn: every picture of the change is
    then new and judged, and the step, the plan and the design check are told there was no base. When
    no picture changed and the plan names none of the app's screens to judge (`screens`), the
    design check is skipped, saying so, and no session starts for it;
  - `symphony:qa_places`: each place of the app the change reaches (`SymphonyElixir.RepoManifest.Places`),
    opened and proved with no agent; a step that fails names each place that did not open, or whose proof
    also shows elsewhere, and why;
  - `symphony:qa_quit`: `qa_quit_app` for every app the pass launched;
  - `symphony:qa_attach`: the evidence files in the pass's evidence folder, the ones the steps named kept on the ticket, with
    any named but missing; the pass keeps them with its other files when it ends, as before.

  A failed machine step goes to its `on_fail` step; one with none ends the pass `blocked` with its
  output.

  **Agent steps** are turns of the QA agent, with the `:qa` tool scope, each ending with an answer
  file checked against the step's `answer` (`PhaseSteps.check_answer/2`); a turn that misses it is
  asked once more, its refused answer still in the file, then the step ends `failed` and the pass goes on to its `on_fail` step, else to
  the next one, so the review sees it. A step's turn runs with its `model` (`small` is the run's
  small model) and `effort`, on the run's harness and provider; a run on a fallback provider keeps
  its own model, and the step's `step.started` says so (`model_ignored`). Steps with the same
  `session` continue one conversation (resumed by its id, which Claude supports; another harness
  starts a new one), `fresh` starts one for the step alone, and no `session` is the pass's one
  session. A step with `repeat: walkthrough` runs once per walkthrough step this pass walks (the
  steps no named test proves), as `<id>_<n>`, each with that step's text and the plan's brief for it,
  or once per group of them: the plan's briefs that name the same `group` (and the same `surface` and `product`)
  sit on one screen in one app state, and are walked in one session, as `<id>_<n>_<m>…`, with every
  step's text and brief. Such a step answers `results`, one per walkthrough step with its own
  `status`; an answer that misses one is asked once more, and a step still without one is then not
  judged (`blocked`), never passed. The review, the evidence and the step's `step.completed`
  (`results`) read one answer per walkthrough step. The groups are the plan's: Symphony expands the
  walk steps once it takes the plan, and a brief with no `group` is walked alone.
  The plan, the design check and the review read the Conductor's instructions written for this pass
  alone (`SymphonyElixir.Conductor.prompt_section/2` with `for_run:`): those a turn wrote after the
  newest run before this pass started, so a pass the Conductor sent back to QA reads what it must do
  differently, and never instructions written for Code Review, a coding or rework run or an earlier
  QA pass. A walk reads none: its prompt holds its step, its brief, the app Symphony launched in its
  setting, the servers and QA mode, and the walk rules, and a Conductor message meant for a walk
  reaches it through the plan's brief.

  The plan is handed the app's facts, so it never searches the code for them
  (`SymphonyElixir.QaAgent.PlanFacts`): the launch settings the app declares and its window's sizes, the fixture directories in the worktree and the files each
  holds, the pages the app opens on, the Component Gallery's entries as the built app's gallery lists
  them (`qa_gallery`, once the build step built it), and, in its screen rules, the element names
  (the playbook's "QA names").

  On a ticket QA judged before, the plan, the design check and the review are given what the earlier passes
  decided (`SymphonyElixir.QaAgent.EarlierPasses`), and a walk its step's share in the brief (`earlier`).

  **Each session's app**: before every agent step that drives the app (a walk, a recheck, the
  design check), Symphony gives it the app in the step's setting. The app stays open from one step to
  the next: one that runs on the same build in the same launch settings is handed on, its window and
  its appearance set as it runs, and the prompt says that its page and what it holds are as the last
  step left them. Any other (another setting, an app that ended) is launched anew. A step that does
  not pass on an app another session drove before it runs once more, as `<id>_fresh`, on a fresh
  launch (of a group, only the walkthrough steps that did not pass): the first run's
  `step.completed` says why it runs again, the second run's answer is the one that counts (where the first
  answered `fail`, the review judges both), and the review is told of both. A walk step whose plan check has a `setting` (for a group, its first step's: the group
  shares one screen and state) is launched in it: its source in `environment`, when the app
  declares one, and its fixture in the directory setting that holds the folder, by the app's own name for it
  (`LaunchSettings.for_data/2`; one none of them holds is an environment fault); its `appearance`; its `place`, which Symphony's own code opens and proves
  before the session (`qa_open_place`): no session starts until the place shows, an app another session
  drove is launched anew once when it does not, and a step whose place still does not show ends as an
  environment fault, `blocked` with what was expected, what showed and its picture. What the review raises on it is a finding only when the app failed to show the place (its proof did
  not show, or the app said so, ended or hung as it was opened) and the change reaches it (`qa_reached_places`); else its text is kept with the fault. A
  setting written before places has a `page`, the start as data
  (`SymphonyElixir.QaPages.start/1`: a page of the window as `page`, a ticket as `ticket`,
  both for a ticket's page over a page), opened at launch, and a plan's free text from before it
  read into it, else said not opened;
  and its window size (`window`). Any other session gets the default launch at the QA
  target, and its prompt says to relaunch with its brief's `launch` when that names another state. Then `qa_check_app`, and the session's prompt names the app's PID only when the driver
  reports it running at that moment, with the setting it is in; a launch
  that failed, or an app that is not running, is said with why, and no PID is given. A session in
  a setting is told that setting's window size alone, never the QA target's
  (`SymphonyElixir.QaAgent.opening_rules/1`). The step prompts and the text Symphony adds
  around them take their statuses from `statuses/0` and their QA tools from the runner's
  `SymphonyElixir.Runner.UiTools`, built by `SymphonyElixir.QaAgent.PromptTerms`.

  **Symphony's own check of the plan** (`SymphonyElixir.QaAgent.PlanCheck`): before the plan
  session, a walked step whose plan check's setting is the live server on a pass that does not run
  it, or a fixture directory the worktree lacks, is marked `unprovable` with what it needed; once
  the plan answered, so is a step whose brief `needs` a QA tool the driver does not have, an absent
  fixture, or the live server the pass does not run. A marked step is not briefed, gets no walk
  session (a group that loses every step starts none, and a pass whose steps are all marked walks
  none), and reaches the verdict as Symphony settled it: `unprovable`, with what it needed in its
  `details` and `needs` set, whatever the review wrote for it.

  **What an earlier pass approved** (`job.approved`, `EarlierPasses.approved/4`): the plan lists in `stands` each walked
  step the last verdict passed that nothing changed since, with why, in place of its brief. Symphony takes it only
  for such a step (`PlanCheck.standing/3`), starts no walk session for it and puts it in the verdict as passed, unless the
  review found it failing. The Gallery step hands the design check no picture that is the one judged then.

  Four steps are read by their id:

  - `plan`: its `walk` must hold a brief (`step`: the walkthrough step's number) for every
    walkthrough step the pass walks and does not leave standing, else it is refused and asked again. Its answer is recorded on its `step.completed` (`plan`,
    `SymphonyElixir.QaAgent.StepPayload`), and gives the walk steps their briefs, the design check the app's `screens` to
    judge, and the launch its `needs_app`;
  - `design_check`: the design check, given the Gallery step's changed pictures, and skipped when
    there are none and the plan names no screen of the app;
  - `review` (required in every QA playbook's list): the verdict. It records it with `qa_verdict`
    in today's contract (`SymphonyElixir.QaAgent.Verdict`), or writes it to its answer file, or asks
    for a recheck there (`{"recheck": [brief, ...]}`, at most #{3} sessions of at most #{12} briefs):
    each brief runs as a fresh turn of the list's `repeat` step, or, for the briefs that share a
    `group`, one fresh turn for them all, between the launch and the quit and attach steps run again,
    and the review runs once more. Past two rounds of recheck the pass is `inconclusive`;
  - the `repeat: walkthrough` step, whose prompt and model the rechecks take.

  The mechanical rules stay `SymphonyElixir.QaAgent`'s and `SymphonyElixir.QaVerification`'s: the
  QA host and tunnel checks, each turn's timeout, the per-issue token limit
  (counted across every turn of the pass), and the cleanup of the worktree and its processes.
  """

  require Logger

  alias SymphonyElixir.{
    AgentTelemetry,
    AgentTmpDir,
    PhaseSteps,
    PromptSafety,
    QaAgent
  }

  alias SymphonyElixir.FailureCause

  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Config.Schema.Phases
  alias SymphonyElixir.Config.Schema.Phases.Step
  alias SymphonyElixir.PhaseSteps.{LocalSink, StepAnswer, Transcript}
  alias SymphonyElixir.QaAgent.{EarlierPasses, PlanCheck, PlanFacts, PromptTerms, StepPayload, StepPrompts, Verdict}
  alias SymphonyElixir.QaPreCheck
  alias SymphonyElixir.RepoManifest.{LaunchSettings, Places}
  alias SymphonyElixir.Runner.{QaEvidence, SecretRedaction}
  alias SymphonyElixir.ToolNames
  alias SymphonyElixir.Walkthrough

  @plan "plan"
  @review "review"
  @build "symphony:qa_build"
  @launch "symphony:qa_launch"
  @quit "symphony:qa_quit"
  @attach "symphony:qa_attach"
  @gallery "symphony:qa_gallery"
  @places "symphony:qa_places"
  # The design check: what it judged of the plan's `proof: design` checks rides on the result (`design`).
  @design_check "design_check"
  @design_check_ids [@design_check, @design_check <> "_fresh"]
  @statuses ~w(pass fail blocked unprovable plan_mismatch)
  @why_asked "say in one sentence, in `why`, the defect or what was missing; `actual` stays the whole account"
  @max_rechecks 3
  @max_recheck_briefs 12
  @max_recheck_rounds 2
  @small_model "small"
  # The playbooks a walk turn can run without the app, from a shell in the worktree. A pass that
  # selects one beside the playbook whose list it walks stays stepped: the plan says, brief by brief,
  # which steps are walked on the command line (`surface: "cli"`).
  @command_line_kinds ~w(cli)
  @command_line "cli"
  @run_session "run"
  @fact_bytes 12_000
  @answer_bytes 4_000
  @launch_settle_ms 3_000
  @app_key {__MODULE__, :app}
  @nothing_on_screen "the plan found nothing on screen to judge: it needs no app and no walkthrough step is walked"
  @output_key {__MODULE__, :output}
  @gallery_key {__MODULE__, :gallery}
  # What a session is told of an app no check names an appearance for.
  @no_appearance_named " No check names an appearance, so the app is in the one it opens in by itself. It declares several: " <>
                         "judge what you judge in each of them, naming it in `{{tool:ui_start_app}}`."
  @nothing_changed "no Component Gallery picture changed and the plan names none of the app's screens to judge"
  @screen_rules_lead "The playbook's rules for the app's screens (pass on what applies in each brief):"
  @no_catalog "the app has no Component Gallery to draw"
  # Built from the step statuses and the driver's tools (`PromptTerms`), as the prompts around it are.
  @judged_rule PromptTerms.build!(
                 "lib/symphony_elixir/qa_agent/steps.ex: the judged rule",
                 "A step's answer `status` is {{status:pass}} only when every check in its brief was actually seen and judged. " <>
                   "When any part could not be reached, seen or judged (an empty state, a screenshot not viewed, a harness fault), " <>
                   "the status is {{status:blocked}} and `actual` says what blocked it: never {{status:pass}}, never {{status:fail}}. " <>
                   "When the step needs a QA tool this pass does not have, or data or a server the app cannot be started on here, the status is " <>
                   "{{status:unprovable}} and `actual` says what it needed (Symphony marks the steps it can see so before any session).",
                 PromptTerms.terms(statuses: @statuses)
               )
  @blocked "blocked"
  @environment_fault "environment fault"
  # The codes a start answers when the app cannot take the settings asked: no session can do better.
  @setting_refusals ["setting_not_declared", "invalid_params"]
  # The single statuses the text around the prompts names, refused at compile time when not in the list.
  @blocked_status PromptTerms.build!("lib/symphony_elixir/qa_agent/steps.ex: a step not judged", "{{status:blocked}}", PromptTerms.terms(statuses: @statuses))
  @unprovable_status PromptTerms.build!(
                       "lib/symphony_elixir/qa_agent/steps.ex: the marked steps",
                       "{{status:unprovable}}",
                       PromptTerms.terms(statuses: @statuses)
                     )
  # The fixed texts around the walk, design check and review prompts that name QA tools, built from
  # the runner's `ui_*` tools (`PromptTerms`) so a tool the runner no longer serves does not compile.
  # Symphony starts the app for each session with `ui_start_app` in the step's launch settings, and
  # its `pid` is the runner's count of the starts. Their run-time parts are kept markers, filled by
  # `around_text/3`.
  @around_texts Map.new(
                  [
                    launched:
                      "The app: Symphony started it for this session with `{{tool:ui_start_app}}` (start {{pid}}), running now, {{where}} " <>
                        "{{health}}{{relaunch}}",
                    reused:
                      "The app: it stayed open from the step before (start {{pid}}), running now, {{where}} Its page, its selection, its open sheets and " <>
                        "what it holds are as that step left them, not where a launch puts it: go to the place your step starts at first. " <>
                        "{{health}}{{relaunch}}",
                    placed:
                      "The app: Symphony put it on the place your step starts from (start {{pid}}), running now, {{where}} " <>
                        "{{used}}{{health}}{{relaunch}}",
                    used: "It stayed open from the step before: what that step saved, sent or deleted stays so. ",
                    driven: "You drive {{product}} on {{platform}}, through the `{{tool_family:ui_}}` tools, which its {{adapter}} adapter answers.",
                    places: "Its places, which `{{tool:ui_open}}` opens by name:\n{{places}}",
                    fresh_again:
                      "This is the step's second run. The first drove an app that stayed open from the step before it and did not pass, so Symphony " <>
                        "launched the app anew for this one. Judge it from the start, and end the name of " <>
                        "every file you write under `{{evidence_folder}}/` with `-fresh`, so the first run's files are kept.",
                    fresh_after_person:
                      "This is the step's second run. A person took control of the desktop while the first ran, so what it saw may be the " <>
                        "person's doing: Symphony launched the app anew for this one. Judge it from the start, and end the name of " <>
                        "every file you write under `{{evidence_folder}}/` with `-fresh`, so the first run's files are kept.",
                    launch_failed:
                      "The app: Symphony could not start it for this session ({{why}}), so no app is running for you. " <>
                        "Start it with `{{tool:ui_start_app}}` at the step's window size (`window`) and in its launch settings, when it has any, when the step needs it.",
                    not_launched: "The app: Symphony has not started it for this step; start it with `{{tool:ui_start_app}}` when the step needs it.",
                    relaunch_by_brief:
                      "When your brief's `launch` (in the design check, the briefs') names another state " <>
                        "(another window size, or a launch setting the app declares), stop it with `{{tool:ui_stop_app}}` and call " <>
                        "`{{tool:ui_start_app}}` with that window size (`window`) and those launch settings (`settings`), and the QA target's for what the brief does not name. " <>
                        "Otherwise use it as it is and open the page the step needs.",
                    relaunch_in_setting:
                      "Use it as it is: do not stop and restart it to reach this setting. Restart it only for what the setting does not state " <>
                        "(another launch setting in `also`), with `{{tool:ui_stop_app}}` and then `{{tool:ui_start_app}}` with the step's `window` and its launch settings, when it has any. " <>
                        "Another appearance or size in `also` needs no restart: `{{tool:ui_appearance}}` and `{{tool:ui_resize}}` change them as it runs.",
                    unhealthy: "`{{tool:ui_app_status}}` found it unhealthy at start: {{health}}. ",
                    review_answer: "Write a recheck, or the verdict when `{{tool:qa_verdict}}` is not available, to `{{path}}`.",
                    items_to_plan:
                      "An earlier run recorded points for this QA pass to settle ({{ids}}). Read them now with `{{tool:ticket_items}}`, before you plan: " <>
                        "give each to the brief of the step that can settle it, or plan a step for it.",
                    items_to_answer:
                      "The points recorded for this QA pass ({{ids}}): answer each one still open with `{{tool:ticket_record}}` `item.answered`, from what " <>
                        "the steps found, before the verdict, which is refused while one is open. `{{tool:ticket_items}}` reads them.",
                    no_verdict: "no verdict was recorded with the verdict tool, and {{why}}"
                  ],
                  fn {key, text} ->
                    {key,
                     PromptTerms.build!("lib/symphony_elixir/qa_agent/steps.ex: the #{key} text", text, PromptTerms.terms(statuses: @statuses),
                       keep: [QaEvidence.marker_name() | ~w(pid where used health relaunch why path product platform adapter places ids)]
                     )}
                  end
                )

  @typedoc "What a stepped pass gives back: `QaAgent.run_result/0`'s, with the review's session (`session_id`)."
  @type run_result :: %{result: QaAgent.result(), tokens: map(), session_id: String.t() | nil}

  @doc """
  The step list `job`'s pass walks, or `[]` for a pass that is one agent session: the list of its
  one playbook, beside `cli` or alone, when `phases.qa.stepped` is on (`opts[:qa_system]`, default `Config.system/0`).
  `opts[:qa_step_list]` gives the list outright.
  """
  @spec list(QaAgent.job(), keyword()) :: [Step.t()]
  def list(job, opts) do
    case Keyword.fetch(opts, :qa_step_list) do
      {:ok, steps} -> steps
      :error -> configured(job, Keyword.get_lazy(opts, :qa_system, &SymphonyElixir.Config.system/0))
    end
  end

  defp configured(%{epic_review: true}, _system), do: []

  defp configured(%{playbooks: [_ | _] = playbooks}, {:ok, %{phases: %Phases{} = phases}}) do
    with true <- Phases.qa_stepped?(phases),
         [kind] <- Enum.map(playbooks, &Map.get(&1, :kind)) -- @command_line_kinds,
         true <- is_binary(kind) do
      Phases.qa_steps(phases, kind)
    else
      _one_session -> []
    end
  end

  defp configured(_job, _system), do: []

  @doc """
  The statuses a walk step's answer may give: `unprovable` (`PlanCheck.status/0`) is a step this
  pass cannot do (a QA tool, a fixture page or the live server it lacks), `blocked` one that could
  not be judged, and `plan_mismatch` the app not being where the brief says.
  """
  @spec statuses() :: [String.t()]
  def statuses, do: @statuses

  @doc """
  Walks `steps` for `job`'s pass in `worktree` with the QA agent `agent_module` and the QA session
  settings `qa_settings`, and returns what a pass that is one session returns
  (`QaAgent.run_result/0`): the review's verdict, `inconclusive` past the recheck rounds, `blocked`
  on a machine step that failed with nowhere to go, or `{:error, reason, tokens}` when a turn could
  not run, the token limit stopped it, or the pass ended with no verdict.

  `opts`: `:qa_tmp_dir` (the pass's temp folder, required), `:qa_driver` and `:qa_driver_module`
  (the pass's driver and its module, `SymphonyElixir.Runner.QaStepDriver` in a host's sandbox,
  `SymphonyElixir.Runner.QaSteps`), `:qa_tools` (the driver's tool names the plan checks needs
  against), `:qa_pass_services` (`SymphonyElixir.QaAgent.PassServices`), `:qa_parent` (the parent
  as Symphony's record holds it, `SymphonyElixir.QaAgent.parent/1`), `:on_message` (each agent
  message, as the pass forwards them), `:qa_host` (the platform the pass runs on, `SymphonyElixir.MachinePlatform`), `:qa_launch_settle_ms`, `:qa_step_sink` and `:qa_step_context` (the step sink, `LocalSink` by default, and what
  its context needs besides the pass's) and `:qa_session_options` (added to every agent session's
  options, which name the step as `step_id`).
  """
  @spec run(module(), QaAgent.job(), Path.t(), Schema.t(), [Step.t()], keyword()) :: {:ok, run_result()} | {:error, term(), map()}
  def run(agent_module, job, worktree, %Schema{} = qa_settings, [_ | _] = steps, opts) do
    state = new_state(agent_module, job, worktree, qa_settings, steps, opts)
    Process.delete(@app_key)
    drain_verdicts(nil)

    try do
      {state, start} = restore(state)
      result = state |> walk(start) |> finish()
      forget_pass(state)
      result
    after
      Process.delete(@app_key)
      drain_verdicts(nil)
    end
  end

  defp new_state(agent_module, job, worktree, qa_settings, steps, opts) do
    tmp_dir = Keyword.fetch!(opts, :qa_tmp_dir)
    facts = pass_facts(job, worktree, opts)
    {targets, marked} = job |> walked_steps() |> PlanCheck.settings(facts)
    {expanded, checks} = expand(steps, targets, &{:alone, &1.number})
    # The harness of the pass's sessions, which spells Symphony's tools to them: the one the caller
    # names (a host's runner starts its own), else the run profile's, else the settings'.
    harness = Keyword.get(opts, :qa_harness) || Map.get(Map.get(job, :run_profile) || %{}, :harness) || qa_settings.execution.harness

    context =
      %{
        harness_id: harness,
        repo_key: Map.get(job, :repo_key) || Map.get(job.issue, :repo_key) || "default",
        issue_id: job.issue.id,
        identifier: job.issue.identifier,
        phase: job.issue.state,
        run_id: Map.get(job, :run_id),
        workspace: worktree,
        sink: Keyword.get(opts, :qa_step_sink, LocalSink),
        steps: expanded,
        answer_dir: tmp_dir
      }
      |> Map.merge(for {:qa_step_runner, runner} <- opts, into: %{}, do: {:command_runner, runner})
      |> Map.merge(Keyword.get(opts, :qa_step_context, %{}))

    %{
      agent_module: agent_module,
      services: Keyword.fetch!(opts, :qa_pass_services),
      # `job.app` is the app of the step that runs, this one but in a step walked in a catalog served beside it.
      pass_app: Map.get(job, :app),
      job: job,
      worktree: worktree,
      evidence_folder: Keyword.fetch!(opts, :qa_evidence_folder),
      opts: opts,
      settings: AgentTmpDir.allow_write(qa_settings, tmp_dir),
      harness: harness,
      tmp_dir: tmp_dir,
      steps: expanded,
      listed: steps,
      template: Enum.find(steps, &(&1.repeat == "walkthrough")),
      targets: targets,
      marked: marked,
      standing: [],
      facts: facts,
      checks: checks,
      app_steps: app_steps(expanded),
      context: Map.put(context, :changes, PhaseSteps.changes(context)),
      results: [],
      answers: [],
      plan: nil,
      gallery: nil,
      launch: nil,
      # What the build and launch steps proved of the app, which a pass with nothing on screen to judge rests on.
      app_check: %{built: false, launched: false, checked: false},
      session: nil,
      # The walked steps whose place Symphony could not put the app on, each with why.
      unplaced: [],
      # The start of the launch step's app until a session is given one, what of this step's answer
      # runs again on a fresh launch (`runs_again/3`), and why: the app had stayed open (`:stayed_open`), or a
      # person held the desktop while the step ran (`:person_held`, `person_hold/3`).
      undriven: nil,
      again: nil,
      again_why: nil,
      # What the step's result says of a person's hold that changes nothing it runs: one during a second run, or
      # a hold Symphony could not read (`desktop_note/3`).
      desktop_note: nil,
      sessions: %{},
      offsets: %{},
      tokens: QaAgent.empty_tokens(),
      session_id: nil,
      rounds: 0,
      verdict: nil,
      ended: nil,
      error: nil
    }
  end

  # The walkthrough steps this pass walks: those no recorded test proves (those are proved as recorded).
  defp walked_steps(job) do
    job |> Map.get(:journey, %{}) |> Map.get(:steps, []) |> Enum.reject(&Walkthrough.named_test?/1)
  end

  # What the pass has, for Symphony's own check of its plan (`PlanCheck`): the QA driver's tools,
  # whether it runs the live server (and why not), and the worktree and folders the fixtures are read from. A
  # macOS app has it when the plan asks for it (`SymphonyElixir.QaPolicy`); any other app has no
  # fixtures-only mode, and starts with the server it needs.
  defp pass_facts(job, worktree, opts) do
    app = app_playbook(job) || %{}

    %{
      tools: Keyword.fetch!(opts, :qa_tools),
      live: Map.get(app, :live) == true or Map.get(app, :kind) not in [nil, "macos_app"],
      live_reason: Map.get(app, :live_reason),
      worktree: worktree,
      fixture_settings: job |> declared_settings() |> LaunchSettings.directory_settings()
    }
  end

  # The playbook whose app the pass drives, whatever its platform.
  defp app_playbook(job), do: Enum.find(job.playbooks, &(Map.get(&1, :kind) not in @command_line_kinds))

  # The list with its `repeat: walkthrough` step as one walk step per group of walkthrough steps
  # (`key` names each target's group), in the order of each group's first step, and what each walk
  # step checks: `%{step id => [%{target, brief}]}`.
  defp expand(steps, targets, key) do
    Enum.reduce(steps, {[], %{}}, fn
      %Step{repeat: "walkthrough"} = step, {list, checks} ->
        walks = for group <- in_groups(targets, key), do: {walk_step(step, Enum.map(group, & &1.number)), group}
        {list ++ Enum.map(walks, &elem(&1, 0)), Map.merge(checks, Map.new(walks, fn {walk, group} -> {walk.id, Enum.map(group, &%{number: &1.number, target: &1, brief: nil})} end))}

      step, {list, checks} ->
        {list ++ [step], checks}
    end)
  end

  # `items` in groups by `key`, each group in its items' order, the groups in the order of their first item.
  defp in_groups(items, key) do
    by_key = Enum.group_by(items, key)
    items |> Enum.map(key) |> Enum.uniq() |> Enum.map(&Map.fetch!(by_key, &1))
  end

  defp walk_step(step, [number]), do: repeated(step, "#{step.id}_#{number}", "#{step.title} #{number}")
  defp walk_step(step, numbers), do: grouped(repeated(step, "#{step.id}_#{Enum.join(numbers, "_")}", "#{step.title} #{Enum.join(numbers, ", ")}"))

  defp repeated(%Step{} = step, id, title), do: %Step{step | id: id, title: title, repeat: nil}

  # A walk step of several checks answers one result per check (`check_group/3`).
  defp grouped(%Step{} = step), do: %Step{step | answer: %{"results" => "list"}}

  # Once the plan is taken, the walk steps follow its groups: the briefs that share a `group` (a
  # surface and an app) are walked in one session; a brief with none is walked alone.
  defp regroup(%{template: nil} = state), do: state

  defp regroup(state) do
    {steps, checks} = expand(state.listed, state.targets, &plan_group(state, &1))
    checks = Map.new(checks, fn {id, walked} -> {id, Enum.map(walked, &%{&1 | brief: plan_brief(state, &1.target)})} end)
    %{state | steps: steps, context: %{state.context | steps: steps}, checks: checks, app_steps: app_steps(steps)}
  end

  # The plan's steps that stand as an earlier pass approved them leave the walk, as `check/3` took them.
  defp leave_standing(state) do
    {:ok, {targets, standing}} = PlanCheck.standing(state.targets, state.plan, approved(state, :walk))
    %{state | targets: targets, standing: standing}
  end

  defp approved(state, part), do: state.job |> Map.get(:approved, %{}) |> Map.get(part)

  # The steps whose brief `needs` what the pass lacks (`PlanCheck.briefs/3`) are marked, and leave
  # the walk: a group that loses every step starts no session.
  defp mark_briefs(state) do
    {targets, marked} = PlanCheck.briefs(state.targets, List.wrap(state.plan["walk"]), state.facts)
    %{state | targets: targets, marked: state.marked ++ marked}
  end

  defp plan_group(state, target) do
    brief = plan_brief(state, target)

    case group_name(brief) do
      nil -> {:alone, target.number}
      name -> {:group, command_line?(state, brief), app_name(state, brief), name}
    end
  end

  defp group_name(%{"group" => name}) when is_integer(name), do: Integer.to_string(name)

  defp group_name(%{"group" => name}) when is_binary(name) do
    case String.trim(name) do
      "" -> nil
      name -> name
    end
  end

  defp group_name(_brief), do: nil

  # The agent steps that drive the app Symphony launched: those after the launch, up to the quit.
  defp app_steps(steps) do
    steps
    |> Enum.drop_while(&(not runs?(&1, @launch)))
    |> Enum.drop(1)
    |> Enum.take_while(&(not runs?(&1, @quit)))
    |> Enum.reject(&PhaseSteps.machine?/1)
    |> MapSet.new(& &1.id)
  end

  defp runs?(%Step{command: commands}, command), do: Enum.any?(commands, &(&1.run == command))

  # -- the walk -----------------------------------------------------------------

  defp walk(state, nil), do: state
  defp walk(%{verdict: verdict} = state, _step) when not is_nil(verdict), do: state
  defp walk(%{error: error} = state, _step) when not is_nil(error), do: state

  defp walk(state, {:recheck, briefs, review}), do: state |> recheck_round(briefs) |> step_ended(review) |> walk(review)

  defp walk(state, step) do
    case run_step(state, step) do
      {state, {:recheck, briefs}} -> state |> step_ended({:recheck, briefs, step}) |> walk({:recheck, briefs, step})
      {state, outcome} -> state |> step_ended(next_step(state, step, outcome)) |> walk(next_step(state, step, outcome))
    end
  end

  # -- the step boundary ----------------------------------------------------------
  #
  # Between two steps the pass keeps where it stands (`PassServices.put_pass/2`), so a run that goes
  # on after an interruption begins at the next step. A recheck round (the launch again, the
  # rechecks, the quit and the evidence) is one piece: the pass is kept before it and after it.
  defp step_ended(state, next) do
    if goes_on?(state, next), do: keep_pass(state, next)

    state
  end

  defp goes_on?(%{verdict: nil, error: nil}, %Step{}), do: true
  defp goes_on?(%{verdict: nil, error: nil}, {:recheck, _briefs, _review}), do: true
  defp goes_on?(_state, _next), do: false

  # What a pass that goes on after a restart needs: its list as walked so far (rechecks included),
  # the step it goes on at, and each finished step's result, answer and session.
  defp keep_pass(state, next) do
    {next_id, recheck} =
      case next do
        {:recheck, briefs, review} -> {review.id, briefs}
        %Step{id: id} -> {id, nil}
      end

    pass = %{
      run_id: Map.get(state.job, :run_id),
      sha: Map.get(state.job, :sha),
      listed: Enum.map(state.listed, & &1.id),
      next: next_id,
      recheck: recheck,
      steps: state.steps,
      results: state.results,
      answers: state.answers,
      plan: state.plan,
      gallery: state.gallery,
      targets: state.targets,
      marked: state.marked,
      standing: state.standing,
      unplaced: state.unplaced,
      checks: state.checks,
      app_steps: state.app_steps,
      sessions: state.sessions,
      tokens: state.tokens,
      rounds: state.rounds,
      launched: match?({:launched, _app}, state.launch),
      launch: if(match?({:failed, _output}, state.launch), do: state.launch),
      app_check: state.app_check
    }

    case state.services.put_pass(state.context, pass) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("QA pass of #{state.job.issue.identifier} could not keep where it stands: #{inspect(reason)}")
    end
  end

  defp forget_pass(state), do: state.services.delete_pass(state.context)

  # A pass whose last run a restart stopped, Symphony's or its host's (`PassServices.restart_interrupted?/2`),
  # on the same commit and list, goes on at the step after the last one that ended, with the results of the
  # steps already done; the step the restart stopped mid-step runs again, and no step that ended does.
  # The app the earlier run launched is gone with its QA session, so the build and launch steps run
  # again first when the next step drives the app. Its evidence folder is the ticket's, so its files are
  # there. Anything else starts the list from the top, with that folder empty.
  defp restore(state) do
    with %{} = pass <- state.services.get_pass(state.context),
         true <- pass.sha == Map.get(state.job, :sha) and pass.listed == Enum.map(state.listed, & &1.id),
         true <- state.services.restart_interrupted?(state.context, pass.run_id),
         %Step{} = next <- Enum.find(pass.steps, &(&1.id == pass.next)) do
      Logger.info("QA pass of #{state.job.issue.identifier} goes on at step #{next.id} after a restart")
      state = restored(state, pass)
      state = if pass.launched and (pass.recheck != nil or MapSet.member?(state.app_steps, next.id) or runs?(next, @gallery)), do: relaunch(state), else: state
      {state, if(pass.recheck, do: {:recheck, pass.recheck, next}, else: next)}
    else
      _none ->
        forget_pass(state)
        QaEvidence.clear(state.evidence_folder)
        {state, List.first(state.steps)}
    end
  end

  defp restored(state, pass) do
    %{
      state
      | steps: pass.steps,
        context: %{state.context | steps: pass.steps},
        results: pass.results,
        answers: pass.answers,
        plan: pass.plan,
        gallery: Map.get(pass, :gallery),
        targets: Map.get(pass, :targets, state.targets),
        marked: Map.get(pass, :marked, state.marked),
        standing: Map.get(pass, :standing, []),
        unplaced: Map.get(pass, :unplaced, []),
        checks: pass.checks,
        app_steps: pass.app_steps,
        sessions: pass.sessions,
        tokens: pass.tokens,
        rounds: pass.rounds,
        launch: pass.launch,
        app_check: Map.get(pass, :app_check, state.app_check)
    }
  end

  # The app is launched again, on a QA session that may be new: the build and the launch steps run
  # again. That prepares the app; it walks no step.
  defp relaunch(state) do
    state.listed
    |> Enum.filter(&(runs?(&1, @build) or runs?(&1, @launch)))
    |> Enum.reduce(state, fn step, state -> state |> run_step(step) |> elem(0) end)
  end

  defp next_step(state, step, outcome) do
    case PhaseSteps.next(state.steps, step, outcome) do
      {:ok, next} -> next
      :end -> nil
    end
  end

  # The Gallery step draws nothing for a pass with nothing on screen to judge.
  defp run_step(state, %Step{mode: "machine"} = step) do
    if why = gallery_skip(state, step),
      do: skipped(state, step, why),
      else: machine(state, step, 1)
  end

  defp run_step(state, step), do: agent(state, step)

  # -- machine steps -------------------------------------------------------------

  defp machine(state, step, attempt) do
    step |> PhaseSteps.run_machine_step(machine_context(state), attempt) |> after_machine(state, step, attempt)
  end

  defp after_machine(:passed, state, step, _attempt), do: {state |> machine_passed(step) |> add_result(step, "passed", Process.delete(@output_key)), :passed}
  defp after_machine(:skipped, state, step, _attempt), do: {add_result(state, step, "skipped", nil), :passed}
  defp after_machine({:again, _output}, state, step, attempt), do: machine(state, step, attempt + 1)

  defp after_machine({:failed, output}, state, step, _attempt) do
    state = if runs?(step, @launch), do: %{state | launch: {:failed, tail(output)}}, else: state
    state = check_app(state, step, false)
    state = add_result(state, step, "failed", tail(output))

    if is_binary(step.on_fail),
      do: {state, :failed},
      else: {%{state | ended: "the #{step.title} step failed: #{tail(output)}"}, :failed}
  end

  defp after_machine({:paused, question_id}, state, step, _attempt) do
    reason = "the #{step.title} step gave no result #{step.no_result_limit} times, so Symphony asked a person about it (question #{question_id})"
    {%{add_result(state, step, "paused", reason) | ended: reason}, :failed}
  end

  # What `step` proved of the app, each fact by the step that shows it: the build by the build step,
  # the start and the health check by the launch step, whose app may start and not check healthy.
  defp check_app(state, step, passed?) do
    cond do
      runs?(step, @build) -> put_in(state.app_check.built, passed?)
      runs?(step, @launch) -> update_in(state.app_check, &%{&1 | launched: Process.get(@app_key) != nil, checked: passed?})
      true -> state
    end
  end

  defp machine_passed(state, step) do
    state = check_app(state, step, true)

    cond do
      runs?(step, @launch) -> %{state | launch: {:launched, Process.get(@app_key)}, undriven: Process.get(@app_key)["pid"]}
      runs?(step, @quit) -> forget_app(state)
      runs?(step, @gallery) -> %{state | gallery: Process.delete(@gallery_key)}
      true -> state
    end
  end

  defp forget_app(state) do
    Process.delete(@app_key)
    %{state | session: nil}
  end

  # Nothing on screen to judge: the plan needs no app and no walkthrough step is walked. The launch
  # still runs, since such a pass rests on the app building, starting and checking healthy.
  defp nothing_on_screen?(%{plan: %{"needs_app" => false}, targets: [], marked: []}), do: true
  defp nothing_on_screen?(_state), do: false

  defp machine_context(state) do
    Process.delete(@output_key)
    Map.put(state.context, :builtins, Map.new(builtins(state), fn {command, run} -> {command, kept(run)} end))
  end

  # What the pass's own commands print reaches the review with the step's end.
  defp kept(run) do
    fn context ->
      result = run.(context)
      {output, _status} = elem(result, 1)
      Process.put(@output_key, String.trim(output))
      result
    end
  end

  defp builtins(state) do
    %{
      "symphony:qa_pre_checks" => fn _context -> pre_checks(state) end,
      @build => fn _context -> build(state) end,
      @launch => fn _context -> launch(state) end,
      @gallery => fn _context -> gallery(state) end,
      @places => fn _context -> places(state) end,
      @quit => fn _context -> quit(state) end,
      @attach => fn _context -> attach(state) end
    }
  end

  defp pre_checks(state) do
    case state.job |> Map.get(:proofs, []) |> QaPreCheck.report_checks() do
      [] -> {:ok, {"No walkthrough step is proved by a recorded test: QA walks every step.\n", 0}}
      checks -> {:ok, {Enum.map_join(checks, "", &"#{&1.name}: #{&1.status}: #{&1.detail}\n"), 0}}
    end
  end

  defp build(state) do
    case tool(state, "qa_build", %{}) do
      {:ok, %{"exit_status" => 0} = result} -> {:ok, {Map.get(result, "output", "") <> "\n", 0}}
      {:ok, %{"exit_status" => status} = result} -> failed_with(Map.get(result, "output", "") <> "\n", status)
      {:ok, result} -> {:ok, {Jason.encode!(result) <> "\n", 0}}
      {:error, error} -> error |> tool_error() |> failed_with(1)
    end
  end

  # The app the walk's steps drive, on the data it starts on by itself, at the QA target's size and in its
  # appearance (the driver names both), checked once it had a moment to start.
  defp launch(state) do
    Process.delete(@app_key)

    with {:ok, %{"pid" => pid} = launched} <- tool(state, "qa_launch_app", %{"fresh" => true}),
         :ok <- Process.sleep(Keyword.get(state.opts, :qa_launch_settle_ms, @launch_settle_ms)),
         {:ok, health} <- tool(state, "qa_check_app", %{"pid" => pid, "page" => "launch"}) do
      Process.put(@app_key, Map.take(launched, ["pid", "root", "environment"]))
      output = "Launched: #{Jason.encode!(launched)}\nqa_check_app: #{Jason.encode!(health)}\n"
      {:ok, {output, if(health["healthy"] == true, do: 0, else: 1)}}
    else
      {:error, error} -> error |> tool_error() |> failed_with(1)
    end
  end

  defp places(state) do
    case tool(state, "qa_check_places", %{}) do
      {:ok, %{"checked" => []}} ->
        {:ok, {"The change reaches no place the app declares.\n", 0}}

      {:ok, %{"checked" => checked}} ->
        failed = Enum.filter(checked, &is_map_key(&1, "problem"))
        opened = "Opened #{length(checked)} of the app's places, each from another one: #{Enum.map_join(checked, ", ", & &1["place"])}.\n"
        {:ok, {opened <> Enum.map_join(failed, "", &"- `#{&1["place"]}` failed: #{&1["problem"]}\n"), if(failed == [], do: 0, else: 1)}}

      {:error, error} ->
        error |> tool_error() |> failed_with(1)
    end
  end

  defp quit(state) do
    output =
      for pid <- driver_module(state).launched_pids(Keyword.get(state.opts, :qa_driver)), into: "" do
        case tool(state, "qa_quit_app", %{"pid" => pid}) do
          {:ok, result} -> "Quit #{pid}: #{result |> Map.get("output", "") |> SecretRedaction.last_characters(2_000)}\n"
          {:error, error} -> "Quit #{pid}: #{tool_error(error)}"
        end
      end

    {:ok, {if(output == "", do: "No app was running.\n", else: output), 0}}
  end

  # The Gallery pictures the change changed, drawn and compared by the driver with no agent, and
  # put on the ticket's history; the design check's session gets their paths.
  defp gallery(state) do
    Process.delete(@gallery_key)

    case driver_module(state).gallery_changes(Keyword.get(state.opts, :qa_driver)) do
      {:ok, changes} ->
        Process.put(@gallery_key, changes)
        {:ok, {gallery_output(changes) <> record_pictures(state, changes), 0}, %{reason: StepAnswer.reason(gallery_facts(changes))}}

      {:error, error} ->
        error |> tool_error() |> failed_with(1)
    end
  end

  # What the step's end says on the ticket: what was drawn, what was read, how long each took, what differs, and what
  # Symphony's store was asked for and did not have.
  defp gallery_facts(changes) do
    [changed, new, removed, same] = for key <- ~w(changed new removed same), do: length(changes[key])

    "Change: #{changed + new + same} pictures drawn in #{changes["change_seconds"]} s#{left_out_fact(changes)}. Base: #{base_facts(changes)}. " <>
      "#{changed} changed, #{new} new, #{removed} removed.#{judged_fact(changes)}#{missed_fact(changes)}"
  end

  # The pictures no side drew: what they are drawn from is the same on both.
  defp left_out_fact(%{"left_out" => left_out}) when left_out > 0, do: ", #{left_out} left out, drawn from the same as the base's"
  defp left_out_fact(_changes), do: ""

  # What an earlier pass's design check judged that is the same picture now, or why Symphony could not tell.
  defp judged_fact(%{"judged" => %{"head" => head, "why" => why}}), do: " All to judge: those the pass on #{short(head)} judged could not be read (#{why})."
  defp judged_fact(%{"judged" => %{"head" => head, "files" => files}}), do: " #{length(files)} of them the same as the pass on #{short(head)} judged, not judged again."
  defp judged_fact(_changes), do: ""

  defp base_facts(%{"no_base" => _why}), do: "none to compare with"

  defp base_facts(%{"base_pictures" => base}) do
    said = %{"read" => "read from Symphony's store", "drawn" => "drawn"}
    Enum.join(for(from <- ~w(read drawn), %{"pictures" => pictures, "seconds" => seconds} <- [base[from]], do: "#{pictures} #{said[from]} in #{seconds} s"), ", ")
  end

  defp missed_fact(%{"base_pictures" => %{"drawn" => %{"missed" => missed}}}), do: " Symphony's store was asked for #{missed}."
  defp missed_fact(_changes), do: ""

  # The reason comes last: a step keeps the end of its output.
  defp gallery_output(%{"no_base" => why} = changes) do
    Enum.map_join(changes["files"], "", &"- #{&1}\n") <>
      judged_line(changes) <>
      "Drew the Component Gallery of this change #{drawn_at(changes)}: #{length(changes["new"])} pictures, all new. " <>
      "There was no base to compare with: the base (commit #{String.slice(to_string(changes["base"]), 0, 12)}) cannot be drawn: #{why}.\n"
  end

  defp gallery_output(changes) do
    names = fn key -> Map.get(changes, key, []) end

    "Compared the Component Gallery of this change with its base's (commit #{String.slice(to_string(changes["base"]), 0, 12)}), " <>
      "drawn #{drawn_at(changes)}: #{length(names.("changed"))} changed, " <>
      "#{length(names.("new"))} new, #{length(names.("removed"))} removed, #{length(names.("same"))} the same#{left_out_fact(changes)}.\n" <>
      drawing_times(changes) <>
      Enum.map_join(names.("files"), "", &"- #{&1}\n") <>
      judged_line(changes) <>
      if(names.("removed") == [], do: "", else: "Removed, not judged:\n" <> Enum.map_join(names.("removed"), "", &"- #{&1}\n"))
  end

  defp judged_line(changes), do: with(text when text != "" <- judged_fact(changes), do: String.trim(text) <> "\n")

  # Where the base's pictures came from, and what each side took.
  defp drawing_times(%{"base_pictures" => base, "change_seconds" => change_seconds} = changes) do
    change_said =
      case changes do
        %{"change_not_kept" => why_not} -> "The change's pictures were drawn in #{change_seconds} s and not kept for the passes after it is merged: #{why_not}."
        _kept -> "The change's pictures were drawn in #{change_seconds} s and kept for the passes after it is merged."
      end

    whose = fn facts -> if map_size(base) == 1, do: "The base's pictures", else: "#{facts["pictures"]} of the base's pictures" end
    base_said = for from <- ~w(read drawn), %{} = facts <- [base[from]], do: base_said(from, whose.(facts), facts)
    Enum.join([change_said | base_said], " ") <> "\n"
  end

  defp base_said("read", whose, %{"seconds" => seconds}), do: "#{whose} came from Symphony's store in #{seconds} s: an earlier QA pass drew the same."

  defp base_said("drawn", whose, %{"seconds" => seconds} = facts) do
    missed = if missed = facts["missed"], do: " (Symphony's store was asked for #{missed})", else: ""
    kept = if why_not = facts["not_kept"], do: "not kept for the next pass: #{why_not}", else: "kept for the next pass"
    "#{whose} were drawn in #{seconds} s#{missed} and #{kept}."
  end

  defp drawn_at(changes) do
    appearances = if changes["appearances"] in [nil, []], do: [], else: ["in #{Enum.join(changes["appearances"], " and ")}"]

    case List.wrap(changes["sizes"]) do
      [_first, _second | _rest] = sizes ->
        listed = Enum.map_join(sizes, " and ", &"`#{&1["name"]}` (#{&1["width"]} px wide)")
        Enum.join(["at each size the app declares, #{listed}, named in each picture's file name" | appearances], ", ")

      sizes ->
        Enum.join(["at the QA target" | appearances] ++ for(size <- sizes, do: "#{size["width"]} px wide"), ", ")
    end
  end

  defp record_pictures(_state, %{"files" => []}), do: ""

  defp record_pictures(state, %{"files" => files}) do
    case keep_files(state, files) do
      %{refused: []} -> ""
      %{refused: refused} -> "#{length(refused)} of the pictures could not be kept on the ticket's history; they are in #{state.evidence_folder}/:\n#{refused_lines(refused)}"
    end
  end

  defp keep_files(state, entries), do: driver_module(state).keep_files(Keyword.get(state.opts, :qa_driver), entries)
  defp refused_lines(refused), do: Enum.map_join(refused, "", fn {file, why} -> "- #{file}: #{why}\n" end)

  # -- each session's app ---------------------------------------------------------

  # The catalogs an app of their own serves, which a step may be walked in as in any page.
  defp catalog_apps(%{job: job}), do: Map.get(job, :catalog_apps, [])

  # The app a brief's step is walked in: the catalog its `product` names, else the pass's.
  defp brief_app(state, brief), do: Enum.find(catalog_apps(state), state.pass_app, &(&1.product == brief_product(brief)))

  defp app_name(state, brief), do: with(%{product: product} <- brief_app(state, brief), do: product)

  defp brief_product(%{"product" => product}) when is_binary(product), do: with("" <- String.trim(product), do: nil)
  defp brief_product(_brief), do: nil

  defp in_app(state, app), do: %{state | job: Map.put(state.job, :app, app)}
  defp in_pass_app?(state), do: Map.get(state.job, :app) == state.pass_app

  # A session that drives the app gets it in its step's setting: the one that runs when it is in it,
  # else (and always for a second run, `fresh`) one launched anew. Any other session drives none.
  defp session_app(state, step, launch \\ %{}) do
    brief = walk_brief(state, step)

    if MapSet.member?(state.app_steps, step.id) and not command_line?(state, brief) do
      state = in_app(state, brief_app(state, brief))
      session = launch_session(state, session_setting(state, step), launch)
      %{record_app_failure(state, step, session) | session: session, undriven: nil}
    else
      %{state | session: nil}
    end
  end

  # An app that did not draw the appearance it was switched to as it ran fails, whatever its fresh
  # launch shows: the review reads it as an answer of its own.
  defp record_app_failure(state, step, {:launched, %{app_failure: detail}}) when is_binary(detail) do
    answer = %{
      "status" => "fail",
      "expected" => "the app draws light or dark again when the system is switched while it runs",
      "actual" => detail,
      "details" => "Symphony switched it for #{step.title}, then launched it anew in that appearance for the step",
      "evidence" => []
    }

    %{state | answers: state.answers ++ [{%{step | id: step.id <> "_app", title: "The running app, switched to another appearance"}, answer}]}
  end

  defp record_app_failure(state, _step, _session), do: state

  # The step's setting, from its plan check; a group's is its first step's.
  defp session_setting(state, step) do
    case Map.get(state.checks, step.id) do
      [%{target: %{setting: %{} = setting}} | _] -> if in_pass_app?(state), do: setting, else: setting_in(state.job.app, setting)
      _none -> nil
    end
  end

  # A check's setting is of the pass's app: a catalog takes the window and the data of it, and what else it declares.
  defp setting_in(%{launch_settings: declared, places: places}, setting) do
    undeclared = for name <- ~w(appearance page)a, not is_map_key(declared, Atom.to_string(name)), do: name
    setting = Map.drop(setting, undeclared)
    if is_map_key(places, get_in(setting, [:place, :name])), do: setting, else: Map.delete(setting, :place)
  end

  defp launch_session(state, setting, launch) do
    with {:ok, args, page} <- launch_args(state, setting),
         nil <- place_conflict(state, setting) do
      launch_in(state, setting, {Map.merge(args, launch), page}, launch)
    else
      {:error, why} -> {:unplaced, %{"code" => "invalid_params", "detail" => why}}
      why -> {:unplaced, %{"code" => "invalid_params", "detail" => why}}
    end
  end

  # A check whose data is not the place's own starts on neither: each would be the other's override.
  defp place_conflict(%{job: %{app: %{places: places}} = job} = state, %{place: %{name: name}} = setting) when is_map_key(places, name),
    do: Places.setting_conflict(places[name], Map.put(setting, :page, page_start(state, Map.get(setting, :page))), declared_settings(job))

  defp place_conflict(_state, _setting), do: nil

  defp launch_in(state, setting, {args, page}, launch) do
    with {:ok, %{"pid" => pid} = launched} <- tool(state, "qa_launch_app", args),
         :ok <- Process.sleep(Keyword.get(state.opts, :qa_launch_settle_ms, @launch_settle_ms)),
         {:ok, health} <- tool(state, "qa_check_app", %{"pid" => pid, "page" => "launch"}),
         :ok <- running(state, pid, health),
         :ok <- put_on_place(state, setting, launched["reused"] == true and launch["fresh"] != true) do
      # The launch step's own app, which no session was given yet, is where its launch put it. Any other
      # that ran before this session was driven by one, whoever started it.
      reused? = launched["reused"] == true and pid != state.undriven

      {:launched,
       %{
         pid: pid,
         root: Map.get(launched, "root", 1),
         setting: setting,
         page: start_phrase(state, page),
         health: health,
         reused?: reused?,
         not_reused: launched["not_reused"],
         app_failure: launched["app_failure"]
       }}
    else
      # What an earlier session left in the app may be why it did not get there: one fresh start settles it.
      {:not_there, true, _failed} -> launch_session(state, setting, %{"fresh" => true})
      {:not_there, false, failed} -> {:unplaced, failed}
      {:error, error} -> not_launched(setting, error)
    end
  end

  # A step that starts from a place has its app put there by Symphony, or runs no session.
  # So has one the app could not take the setting of: a session would start it in another.
  defp not_launched(%{}, {:qa_tool, code, why}) when code in @setting_refusals, do: {:unplaced, %{"code" => code, "detail" => why}}
  defp not_launched(%{place: %{}}, error), do: {:unplaced, %{"detail" => String.trim(tool_error(error))}}
  defp not_launched(_setting, error), do: {:failed, String.trim(tool_error(error))}

  defp put_on_place(state, %{place: %{name: name} = place}, reused?) do
    case tool(state, "qa_open_place", %{"place" => name, "params" => Map.get(place, :params, %{})}) do
      {:ok, %{"opened" => _opened}} -> :ok
      {:ok, %{"failed" => failed}} -> {:not_there, reused?, failed}
      {:error, error} -> {:not_there, reused?, %{"detail" => String.trim(tool_error(error))}}
    end
  end

  defp put_on_place(_state, _setting, _reused?), do: :ok

  # Where a start place opens the app, as the session reads it: a page of the window as "its <page>
  # page", a ticket's page by its own text.
  defp start_phrase(_state, nil), do: nil
  defp start_phrase(state, %{view: _view} = start) when not is_map_key(start, :ticket), do: "its #{state.services.page_start_text(state.job, start)} page"
  defp start_phrase(state, start), do: state.services.page_start_text(state.job, start)

  # `qa_launch_app`'s arguments for a setting, and where its page opens the app.
  defp launch_args(state, nil), do: {:ok, product_args(state), nil}

  defp launch_args(state, %{} = setting) do
    with {:ok, data} <- LaunchSettings.for_data(declared_settings(state.job), setting) do
      page = page_start(state, Map.get(setting, :page))
      window = [appearance_args(setting), window_args(setting)]
      others = window ++ [page_args(page), place_settings(state, setting), product_args(state)]
      {:ok, Enum.reduce(others, data, &Map.merge(&2, &1)), page}
    end
  end

  defp product_args(state), do: if(in_pass_app?(state), do: %{}, else: %{"product" => state.job.app.product})

  # Where a setting's page opens the app at launch: only what the app declares a launch setting for.
  defp page_start(state, page) do
    declared = declared_settings(state.job)
    start = for {key, value} <- state.services.page_start(state.job, page) || %{}, [name] = Map.keys(page_args(%{key => value})), is_map_key(declared, name), into: %{}, do: {key, value}
    if start != %{}, do: start
  end

  defp declared_settings(%{app: %{launch_settings: settings}}), do: settings
  defp declared_settings(_job), do: %{}

  # The launch settings the step's place cannot open without: the app starts in them, so opening it
  # starts nothing again. They are no other data than the setting's (`place_conflict/2`).
  defp place_settings(%{job: job}, %{place: %{name: name}}), do: get_in(job, [:app, :places, name, Access.key(:launch_settings)]) || %{}

  defp place_settings(_state, _setting), do: %{}

  # The start place, as data: a page of the window opens that page, a ticket its page, both the
  # ticket's page over that page.
  defp page_args(%{} = start),
    do:
      Map.new(start, fn
        {:view, view} -> {"page", view}
        {:ticket, ticket} -> {"ticket", ticket}
      end)

  defp page_args(nil), do: %{}

  # Each as the pass's app takes it: an app with no window of its own, or no appearance, has none.
  defp window_args(%{window: %{width: width, height: height}}), do: %{"window" => %{"width" => width, "height" => height}}
  defp window_args(_setting), do: %{}

  defp appearance_args(%{appearance: appearance}), do: %{"appearance" => appearance}
  defp appearance_args(_setting), do: %{}

  # Only an app the driver reports running at this moment is handed to the session.
  defp running(state, pid, health) do
    if pid in driver_module(state).running_pids(Keyword.get(state.opts, :qa_driver)) do
      :ok
    else
      problems = health |> Map.get("problems", []) |> List.wrap() |> Enum.map_join("; ", &to_string/1)
      {:error, {:qa_tool, "qa_app_not_running", "the app it launched (PID #{pid}) is not running#{if problems == "", do: "", else: ": " <> problems}"}}
    end
  end

  # The files in the pass's evidence folder, the ones the steps named as evidence kept on the ticket
  # (a file the `ui_*` tools wrote is there already), as the folder goes when the pass ends.
  defp attach(state) do
    written = evidence_files(state.evidence_folder)
    entries = for {_step, answer} <- state.answers, entry <- List.wrap(Map.get(answer, "evidence")), is_binary(entry), do: entry
    %{kept: kept, refused: refused} = keep_files(state, entries)
    named = for entry <- entries, uniq: true, do: {entry, QaEvidence.path_in(state.evidence_folder, entry)}
    there? = fn {entry, path} -> entry in kept or path in written or String.starts_with?(path, "http") end
    missing = for name <- named, not there?.(name), uniq: true, do: elem(name, 1)
    refused = Enum.reject(refused, fn {file, _why} -> file in missing end)

    # A draw of the whole catalog, to compare: the ones to judge are in `gallery/`.
    {drawn, listed} = Enum.split_with(written, &(String.starts_with?(&1, "catalog-") and not List.keymember?(named, &1, 1)))
    {:ok, {attached_text(state.evidence_folder, missing, refused, {listed, length(drawn)}), 0}}
  end

  # What is missing comes first: the review reads a long output's start and end.
  defp attached_text(folder, missing, refused, {listed, drawn_count}) do
    compared = if drawn_count == 0, do: "", else: ", and #{drawn_count} of the Gallery's drawn only to compare"

    listed_under("Named as evidence but not written:", missing) <>
      if(refused == [], do: "", else: "Could not be kept on the ticket's history:\n" <> refused_lines(refused)) <>
      "Evidence under #{folder}/ (#{length(listed)} files#{compared}):\n" <> Enum.map_join(listed, "", &"- #{&1}\n")
  end

  defp listed_under(_title, []), do: ""
  defp listed_under(title, files), do: title <> "\n" <> Enum.map_join(files, "", &"- #{&1}\n")

  # The adapters' logs are theirs, no step's evidence.
  defp evidence_files(folder) do
    folder
    |> Path.join("**")
    |> Path.wildcard(match_dot: false)
    |> Enum.filter(&File.regular?/1)
    |> Enum.map(&Path.relative_to(&1, folder))
    |> Enum.reject(&String.starts_with?(&1, "adapter-logs/"))
    |> Enum.sort()
  end

  defp tool(state, name, args), do: driver_module(state).call_tool(Keyword.get(state.opts, :qa_driver), name, args)

  defp driver_module(state), do: Keyword.fetch!(state.opts, :qa_driver_module)

  defp tool_error({:qa_tool, code, message}), do: "#{code}: #{message}\n"
  defp tool_error(other), do: "#{FailureCause.describe(other)}\n"

  # A failed step's reason is the last line it printed (`PhaseSteps.failure_reason/1`): an error of several lines, such
  # as one that quotes a command's output, says what failed in its first and why at its end, so it says its own.
  defp failed_with(output, status) do
    case StepPayload.failed_command(output) do
      said when said == %{} -> {:ok, {output, status}}
      said -> {:ok, {output, status}, said}
    end
  end

  # -- agent steps ---------------------------------------------------------------

  defp agent(state, step) do
    case agent_skip(state, step) do
      nil ->
        {state, outcome} =
          case session_app(state, step) do
            %{session: {:unplaced, failed}} = state -> end_unplaced(state, step, failed)
            state -> state |> start_agent_step(step) |> again_on_a_fresh_launch(step)
          end

        {in_app(state, state.pass_app), outcome}

      reason ->
        skipped(state, step, reason)
    end
  end

  # The step whose app could not be put on its place, or started in its setting, runs no session: it
  # ends failed on the ticket with the cause, and its checks are not judged (`blocked`). When the place
  # was opened and did not show, and the change reaches it, the review may raise it (`with_unplaced/2`).
  defp end_unplaced(state, step, failed) do
    walked = Map.get(state.checks, step.id, [])
    setting = session_setting(state, step)
    reach = change_reaches(state, setting, failed)
    why = String.trim("#{@environment_fault}: #{failed["code"]} #{failed["detail"]}")
    evidence = List.wrap(failed["picture"])

    answers =
      for check <- walked do
        {%{step | title: "walkthrough step #{check.number}"},
         %{
           "step" => check.number,
           "status" => @blocked,
           "expected" => start_expected(setting),
           "actual" => why,
           "details" => joined(["No session walked it.", reach_text(reach)], " "),
           "evidence" => evidence
         }}
      end

    reason = StepPayload.reason(why)
    PhaseSteps.record_turn_started(step, state.context)
    PhaseSteps.record_turn_completed(step, state.context, Map.merge(%{outcome: "failed", returns_to: returns_to(state, step)}, reason), 0)
    unplaced = for check <- walked, do: %{target: check.target, why: why, evidence: evidence, reach: reach}
    before = Enum.reject(state.unplaced, &walks?(state, step, &1.target))
    state = %{state | answers: state.answers ++ answers, unplaced: before ++ unplaced, again: nil, session: nil}
    {add_result(state, step, "failed", why), :passed}
  end

  defp start_expected(%{place: place}), do: "Symphony to put the app on the place #{place_text(place)}, where the step starts"
  defp start_expected(_setting), do: "Symphony to start the app in the step's setting"

  # Whether the change touches what the step's start place is made of, or what opens it. Asked only when
  # the app failed to show the place: any other cause (the plan, the host, the app's start) is none the
  # change is asked about.
  defp change_reaches(state, %{place: %{name: name}}, failed) do
    if app_failed_to_show?(failed), do: read_reach(state, name), else: :not_asked
  end

  defp change_reaches(_state, _setting, _failed), do: :not_asked

  # It was opened and did not show, the app said it did not show it, ended on its way there, or hung as
  # it was opened. A timeout before that is of the app being made ready.
  defp app_failed_to_show?(%{"code" => code}) when code in ["place_not_shown", "not_shown", "app_crashed"], do: true
  defp app_failed_to_show?(failed), do: match?(%{"code" => "timeout", "opening" => true}, failed)

  defp read_reach(state, name) do
    case tool(state, "qa_reached_places", %{}) do
      {:ok, %{"places" => names}} -> if name in names, do: :reached, else: :not_reached
      {:error, error} -> {:unknown, String.trim(tool_error(error))}
    end
  end

  defp reach_text(:reached), do: "The change reaches this place."
  defp reach_text(:not_reached), do: "The change does not reach this place."
  defp reach_text({:unknown, why}), do: "Whether the change reaches this place could not be read (#{why})."
  defp reach_text(:not_asked), do: nil

  defp place_text(%{name: name} = place) do
    case Map.get(place, :params, %{}) do
      params when params == %{} -> "`#{name}`"
      params -> "`#{name}` #{Jason.encode!(params)}"
    end
  end

  # A step that did not pass on an app another session drove before it: what that session left in the
  # app may be why, so the step runs once more on a fresh launch, and that run's answer counts.
  defp again_on_a_fresh_launch({%{again: nil} = state, outcome}, _step), do: {state, outcome}

  defp again_on_a_fresh_launch({%{again: walked} = state, _outcome}, step) do
    fresh = fresh_step(state, step, walked)
    steps = Enum.flat_map(state.steps, &if(&1.id == step.id, do: [fresh, &1], else: [&1]))
    checks = if walked == [], do: state.checks, else: Map.put(state.checks, fresh.id, walked)
    first = state.answers

    state = %{
      state
      | again: nil,
        answers: [],
        steps: steps,
        context: %{state.context | steps: steps},
        checks: checks,
        app_steps: MapSet.put(state.app_steps, fresh.id)
    }

    {state, outcome} =
      case session_app(state, fresh, %{"fresh" => true}) do
        %{session: {:unplaced, failed}} = state -> end_unplaced(state, fresh, failed)
        state -> start_agent_step(state, fresh)
      end

    answers = both_runs(first, state.answers, step, walked, state.again_why)
    {%{state | answers: answers, again_why: nil}, if(step.on_fail, do: outcome, else: :passed)}
  end

  # The second run of `step`, a conversation of its own. Of a walk, it walks the checks that did not pass.
  defp fresh_step(state, %Step{} = step, walked) do
    next = next_step(state, step, :passed)
    on_fail = step.on_fail || (next && next.id)
    fresh = %Step{step | id: fresh_id(step.id), title: "#{step.title}, again on a fresh launch", session: Step.fresh_session(), on_fail: on_fail}

    case walked do
      [_one] -> %Step{fresh | answer: state.template.answer}
      _several_or_no_walk -> fresh
    end
  end

  defp fresh_id(id), do: id <> "_fresh"

  # Both runs' answers, whole, for the review: the second's count for what it ran again, and the
  # first's of those say so in their title. A second run that gave none leaves the first's as they are,
  # and its step's result says that it gave none.
  defp both_runs(first, [], _step, _walked, _why), do: first

  defp both_runs(first, again, step, walked, why) do
    numbers = Enum.map(walked, & &1.number)
    first_run = if why == :person_held, do: "first run, while a person held the desktop", else: "first run, on an app that stayed open"

    named =
      Enum.map(first, fn {answered, answer} ->
        ran_again? = answered.id == step.id and (walked == [] or not is_map_key(answer, "step") or answer["step"] in numbers)
        if ran_again?, do: {%{answered | title: "#{answered.title}, #{first_run}"}, answer}, else: {answered, answer}
      end)

    named ++ again
  end

  defp fresh_text(%{again_why: :person_held}), do: :fresh_after_person
  defp fresh_text(_state), do: :fresh_again

  # What of the step runs again on a fresh launch, and why: what did not pass on an app that stayed open
  # (`runs_again/3`), else, all it walked when a person held the VM's desktop while it ran (`person_hold/3`). A
  # second run is never run again: one a person held too says so (`desktop_note/3`).
  defp again_after(state, step, run, answer) do
    hold = person_hold(state, step, run)
    second_run? = second_run?(step)
    state = %{state | desktop_note: desktop_note(hold, step)}

    case runs_again(state, step, answer) do
      nil when hold == :held and not second_run? -> %{state | again: Map.get(state.checks, step.id, []), again_why: :person_held}
      nil -> %{state | again: nil}
      again -> %{state | again: again, again_why: :stayed_open}
    end
  end

  # Whether a person held the VM's desktop from a Watch window while the app step ran (`qa_desktop_controlled`):
  # what the step saw may be the person's doing. A host with no desktop to hold says no; a driver that could not
  # read it says why.
  defp person_hold(state, step, run) do
    if MapSet.member?(state.app_steps, step.id) do
      case tool(state, "qa_desktop_controlled", %{"since" => DateTime.to_iso8601(run.started.at)}) do
        {:ok, %{"controlled" => true}} -> :held
        {:ok, _answer} -> :not_held
        {:error, why} -> {:unreadable, String.trim(tool_error(why))}
      end
    else
      :not_held
    end
  end

  defp second_run?(step), do: String.ends_with?(step.id, "_fresh")

  defp desktop_note(:held, step) do
    if second_run?(step), do: "A person held the VM's desktop during this run too: what it saw may be theirs"
  end

  defp desktop_note({:unreadable, why}, _step), do: "Symphony could not tell whether a person held the VM's desktop during this run (#{why})"
  defp desktop_note(:not_held, _step), do: nil

  # What of `answer` (nil: the step gave none Symphony takes) did not pass on an app another session
  # drove before: its checks, `[]` for a step that walks none, nil when nothing runs again. A step
  # that needs what the pass lacks (`unprovable`) lacks it on any launch.
  defp runs_again(%{session: {:launched, %{reused?: true}}} = state, step, answer) do
    walked = Map.get(state.checks, step.id, [])

    cond do
      answer == nil -> walked
      group?(state, step) -> with [] <- walked_not_passed(walked, answer["results"]), do: nil
      not_passed?(answer) -> walked
      true -> nil
    end
  end

  defp runs_again(_state, _step, _answer), do: nil

  defp walked_not_passed(walked, results) do
    for result <- results, not_passed?(result), do: Enum.find(walked, &(&1.number == result["step"]))
  end

  defp not_passed?(answer), do: answer["status"] not in [nil, "pass", PlanCheck.status()]

  # What the ticket and the review are told of the app a step ran on, nil when there is nothing to tell.
  # A second run replaces a first that could not judge; one that failed is judged with it (`review.md`).
  defp app_reason(%{again: again, again_why: :person_held}, _answer) when is_list(again) do
    "A person took control of the VM's desktop while it ran: it runs once more on a fresh launch, and that run counts"
  end

  defp app_reason(%{again: again}, answer) when is_list(again) do
    which = if again == [], do: "", else: " (walkthrough step #{Enum.map_join(again, ", ", & &1.number)})"
    counts = if failed?(answer), do: "the review judges both runs", else: "that run counts"
    "It did not pass on an app that stayed open from the step before#{which}: it runs once more on a fresh launch, and #{counts}"
  end

  defp app_reason(%{session: {:launched, %{not_reused: why}}}, _answer) when is_binary(why), do: "The app that ran could not be handed on, and was started again: #{why}"
  defp app_reason(%{session: {:launched, %{app_failure: detail}}}, _answer) when is_binary(detail), do: "The app failed before this step, and was started again for it: #{detail}"
  defp app_reason(_state, _answer), do: nil

  defp failed?(%{"results" => results}), do: Enum.any?(results, &failed?/1)
  defp failed?(answer), do: answer["status"] == "fail"

  defp with_app_reason(fields, state, answer) do
    case Enum.reject([fields[:reason], app_reason(state, answer), state.desktop_note], &is_nil/1) do
      [] -> fields
      reasons -> Map.merge(fields, reasons |> Enum.join(". ") |> StepPayload.reason())
    end
  end

  defp skipped(state, step, reason) do
    PhaseSteps.record_turn_completed(step, state.context, %{outcome: "skipped", reason: reason}, 0)
    {add_result(state, step, "skipped", reason), :passed}
  end

  # The steps that drive the app run only on an app that launched, and the listed ones only when
  # there is something on screen to judge; a recheck the review asked for runs whatever the plan said.
  defp agent_skip(state, step) do
    cond do
      not MapSet.member?(state.app_steps, step.id) -> nil
      command_line?(state, walk_brief(state, step)) -> nil
      not match?({:launched, _app}, state.launch) -> "the app did not launch"
      state.rounds == 0 and nothing_on_screen?(state) -> @nothing_on_screen
      step.id == @design_check and nothing_changed?(state) -> @nothing_changed
      true -> nil
    end
  end

  defp gallery_skip(state, step) do
    cond do
      not runs?(step, @gallery) -> nil
      not catalog?(state) -> @no_catalog
      nothing_on_screen?(state) -> @nothing_on_screen
      true -> nil
    end
  end

  defp catalog?(%{pass_app: %{catalog?: catalog?}}), do: catalog?
  defp catalog?(_state), do: true

  # The Gallery step found no picture to judge, and the plan names no screen of the app. After a design check that
  # failed, one runs whatever changed: what it failed may be what stayed the same.
  defp nothing_changed?(%{plan: plan} = state) do
    (not catalog?(state) or match?(%{"files" => []}, state.gallery)) and List.wrap(Map.get(plan || %{}, "screens")) == [] and
      not match?(%{status: "fail"}, approved(state, :design))
  end

  defp start_agent_step(state, step) do
    {profile, fields} = turn_profile(state, step)
    PhaseSteps.record_turn_started(step, state.context, Map.merge(fields, prompt_ref(state, step)))
    started = %{at: DateTime.utc_now(), ms: System.monotonic_time(:millisecond)}
    session = session_name(step)
    # Only an answer written since this start counts. The step's second turn (`after_turn/7`) finds the refused
    # one where the agent left it, to read and correct.
    _removed = File.rm(answer_path(state, step))
    turn(state, step, %{profile: profile, started: started, resume: session && Map.get(state.sessions, session), lines: []}, notes(state, step, %{}), 1)
  end

  defp turn(state, step, run, notes, attempt) do
    # The place the pass runs in opens each step's prompt with what waits for the run
    # (`PassServices.turn_prompt/2`): on the Mac, the Conductor's steers and the person's messages no
    # run was given yet, written before the pass started (each step is a turn of the same pass, so
    # each is given the same ones and their read is recorded once, for the pass).
    prompt = state.services.turn_prompt(state.job, fn -> prompt(state, step, notes) end)

    case run_turn(state, step, run.profile, prompt, run.resume) do
      {:ok, state, session_id, lines} ->
        run = %{run | resume: session_id || run.resume, lines: run.lines ++ lines}
        state = remember_session(state, step, session_id)
        step |> read_outcome(state, run.started.at) |> after_turn(state, step, run, notes, attempt)

      {:error, state, reason} ->
        turn_failed(state, step, run, reason)
    end
  end

  # A verdict the review recorded with `qa_verdict` before its turn failed (the token limit stopped
  # it) still stands.
  defp turn_failed(state, step, run, reason) do
    case verdict_before_failure(step) do
      %{} = result ->
        give_verdict(state, step, run, result)

      nil ->
        PhaseSteps.record_turn_completed(step, step_context(state, run), %{outcome: "failed", returns_to: "end"}, duration(run))
        {%{state | error: reason}, :failed}
    end
  end

  defp verdict_before_failure(%Step{id: @review}), do: drain_verdicts(nil)
  defp verdict_before_failure(_step), do: nil

  defp after_turn({:ok, answer}, state, step, run, _notes, _attempt), do: passed(state, step, run, answer)
  defp after_turn({:verdict, result}, state, step, run, _notes, _attempt), do: give_verdict(state, step, run, result)
  defp after_turn({:recheck, briefs}, state, step, run, _notes, _attempt), do: asked_recheck(state, step, run, briefs)

  # A group's answer that misses a check, or gives one a status Symphony does not take, is asked
  # once more; the second time the others keep their results and that check is not judged (`blocked`).
  defp after_turn({:partial, _answer, why}, state, step, run, notes, 1), do: after_turn({:error, why}, state, step, run, notes, 1)

  defp after_turn({:partial, answer, why}, state, step, run, _notes, _attempt) do
    Logger.info("QA step #{step.id} of #{state.job.issue.identifier} answered in part (#{why}); taken as it is, a check with no result blocked")
    passed(state, step, run, answer)
  end

  defp after_turn({:error, why}, state, step, run, notes, 1) do
    Logger.info("QA step #{step.id} of #{state.job.issue.identifier} answered nothing Symphony takes (#{why}); asking once more")
    turn(state, step, run, retry_notes(step, notes, why), 2)
  end

  defp after_turn({:error, why}, state, step, run, _notes, _attempt), do: failed(state, step, run, why)

  defp retry_notes(%Step{mode: "delegated"}, notes, _why), do: Map.put(notes, :reminder, true)
  defp retry_notes(_step, notes, why), do: Map.put(notes, :answer_error, why)

  defp passed(state, step, run, answer) do
    state = %{state | answers: state.answers ++ answer_entries(state, step, answer)}
    state = if step.id == @plan, do: state |> Map.put(:plan, answer) |> leave_standing() |> mark_briefs() |> regroup(), else: state
    state = state |> again_after(step, run, answer) |> Map.put(:unplaced, Enum.reject(state.unplaced, &walks?(state, step, &1.target)))
    fields = state |> answer_fields(step, answer) |> with_app_reason(state, answer)
    PhaseSteps.record_turn_completed(step, step_context(state, run), fields, duration(run))
    {add_result(state, step, "passed", answer_detail(state, step, answer)), :passed}
  end

  defp walks?(state, step, target), do: Enum.any?(Map.get(state.checks, step.id, []), &(&1.number == target.number))

  # What the review reads of an answer: a group's is one answer per check, named after its step.
  defp answer_entries(state, step, answer) do
    if group?(state, step),
      do: for(result <- answer["results"], do: {%{step | title: "walkthrough step #{result["step"]}"}, result}),
      else: [{step, answer}]
  end

  defp answer_detail(state, step, answer) do
    details = [
      if(group?(state, step), do: group_detail(answer)),
      if(state.again, do: not_passed_detail(state, step, answer)),
      app_reason(state, answer),
      state.desktop_note
    ]

    case Enum.reject(details, &is_nil/1) do
      [] -> nil
      details -> Enum.join(details, ". ")
    end
  end

  defp group_detail(answer), do: Enum.map_join(answer["results"], "; ", &"walkthrough step #{&1["step"]}: #{&1["status"]}")

  # What the first run saw, which the second's answer replaces.
  defp not_passed_detail(state, step, answer) do
    results = if group?(state, step), do: Enum.filter(answer["results"], &not_passed?/1), else: [answer]
    Enum.map_join(results, "; ", &"#{&1["status"]}: #{&1["actual"]}")
  end

  defp group?(state, step), do: match?([_, _ | _], Map.get(state.checks, step.id))

  # The step's answer rides on its own `step.completed` (`SymphonyElixir.QaAgent.StepPayload`), where
  # the Director reads it as fields, never as a note.
  defp answer_fields(state, %Step{id: @plan}, answer), do: %{outcome: "passed", plan: StepPayload.plan(answer, plan_skips(state))}

  defp answer_fields(state, step, answer) do
    if group?(state, step),
      do: %{outcome: "passed", results: StepPayload.results(answer["results"])},
      else: single_fields(answer)
  end

  defp single_fields(answer) do
    case StepPayload.result(answer) do
      nil -> %{outcome: "passed"}
      result -> %{outcome: "passed", result: result}
    end
  end

  # The steps a plan that finds nothing on screen leaves unrun, the walked steps Symphony marked, and those that stand.
  defp plan_skips(state) do
    marked = for %{target: target, needs: needs} <- state.marked, do: %{title: PlanCheck.step_name(target), why: PlanCheck.details(needs)}
    standing = for step <- state.standing, do: %{title: PlanCheck.step_name(step.target), why: PlanCheck.standing_details(step)}

    if nothing_on_screen?(state),
      do: for(step <- state.steps, MapSet.member?(state.app_steps, step.id), do: %{title: step.title, why: @nothing_on_screen}) ++ standing,
      else: marked ++ standing
  end

  # A step whose agent gave nothing Symphony takes ends `failed`, and the pass goes on to its
  # `on_fail` step, else to the next one, so the review sees what is missing.
  defp failed(state, step, run, why) do
    returns_to = returns_to(state, step)
    state = again_after(state, step, run, nil)
    fields = with_app_reason(%{outcome: "failed", returns_to: returns_to, reason: "gave no answer Symphony takes: #{why}"}, state, nil)
    PhaseSteps.record_turn_completed(step, step_context(state, run), fields, duration(run))
    detail = Enum.join([why | Enum.reject([app_reason(state, nil), state.desktop_note], &is_nil/1)], ". ")
    {add_result(state, step, "failed", detail), if(step.on_fail, do: :failed, else: :passed)}
  end

  # Where the pass goes after a step that failed and has nowhere of its own to go.
  defp returns_to(state, step) do
    target = Enum.find(state.steps, &(&1.id == step.on_fail)) || next_step(state, step, :passed)
    if target, do: target.id, else: "end"
  end

  defp give_verdict(state, step, run, result) do
    fields =
      case StepPayload.verdict_summary(Map.get(result, :summary)) do
        nil -> %{outcome: "passed"}
        summary -> %{outcome: "passed", verdict_summary: summary}
      end

    PhaseSteps.record_turn_completed(step, step_context(state, run), fields, duration(run))
    {%{add_result(state, step, "passed", nil) | verdict: result, session_id: run.resume}, :passed}
  end

  defp asked_recheck(state, step, run, briefs) do
    fields = %{outcome: "passed", recheck: StepPayload.recheck(briefs)}
    PhaseSteps.record_turn_completed(step, step_context(state, run), fields, duration(run))
    state = %{state | session_id: run.resume}

    if state.rounds >= @max_recheck_rounds,
      do: {%{state | verdict: inconclusive()}, :passed},
      else: {state, {:recheck, briefs}}
  end

  defp inconclusive do
    %{
      verdict: :inconclusive,
      summary: "",
      steps: [],
      findings: [],
      reason: "the QA review asked for a recheck after its #{@max_recheck_rounds} rounds of recheck and gave no verdict"
    }
  end

  # One round of recheck: the launch again, a fresh turn of the list's `repeat` step per session
  # (the briefs that share a `group`, or one brief alone), the quit and the evidence, then the review
  # again (`walk/2`).
  defp recheck_round(state, briefs) do
    round = state.rounds + 1

    sessions =
      for {group, index} <- state |> recheck_sessions(briefs) |> Enum.with_index(1) do
        check = %Step{repeated(state.template, "recheck_#{round}_#{index}", "Recheck #{round}.#{index}") | session: Step.fresh_session(), on_fail: nil}
        {if(match?([_, _ | _], group), do: grouped(check), else: check), Enum.map(group, &%{number: brief_number(&1), target: brief_target(state, &1), brief: &1})}
      end

    rechecks = Enum.map(sessions, &elem(&1, 0))
    launches = Enum.filter(state.listed, &runs?(&1, @launch))
    after_checks = Enum.filter(state.listed, &(runs?(&1, @quit) or runs?(&1, @attach)))
    app_steps = if launches == [], do: state.app_steps, else: Enum.reduce(rechecks, state.app_steps, &MapSet.put(&2, &1.id))

    state = %{
      state
      | rounds: round,
        steps: state.steps ++ rechecks,
        context: %{state.context | steps: state.steps ++ rechecks},
        checks: Map.merge(state.checks, Map.new(sessions, fn {check, walked} -> {check.id, walked} end)),
        app_steps: app_steps
    }

    Enum.reduce(launches ++ rechecks ++ after_checks, state, fn step, state -> state |> run_step(step) |> elem(0) end)
  end

  # The recheck briefs by session: a brief that names a walkthrough step this pass walks and a
  # `group` is rechecked with the others of its group (on the same surface and app); any other is rechecked
  # alone.
  defp recheck_sessions(state, briefs) do
    briefs
    |> Enum.with_index()
    |> in_groups(fn {brief, index} ->
      case {brief_number(brief), group_name(brief)} do
        {number, name} when is_binary(name) and is_integer(number) -> recheck_group(state, brief, number, name, index)
        _alone -> {:alone, index}
      end
    end)
    |> Enum.map(fn group -> Enum.map(group, &elem(&1, 0)) end)
  end

  defp recheck_group(state, brief, number, name, index) do
    if Enum.any?(state.targets, &(&1.number == number)),
      do: {:group, command_line?(state, brief), app_name(state, brief), name},
      else: {:alone, index}
  end

  defp brief_target(state, brief), do: Enum.find(state.targets, &(&1.number == brief_number(brief)))

  # -- reading a turn -------------------------------------------------------------

  defp read_outcome(%Step{mode: "delegated"} = step, state, since) do
    case PhaseSteps.agent_outcome(step, state.context, since) do
      {outcome, _reason} when outcome in [:passed, :skipped] -> {:ok, %{}}
      :none -> {:error, "the turn ended without recording `step.completed` for the step"}
      {outcome, why} -> {:error, "the agent ended the step as #{outcome}: #{why}"}
    end
  end

  defp read_outcome(%Step{id: @review} = step, state, _since) do
    case drain_verdicts(nil) do
      %{} = result -> {:verdict, result}
      nil -> review_answer(state, step)
    end
  end

  defp read_outcome(step, state, _since) do
    path = answer_path(state, step)

    with {:ok, text} <- read_answer(path),
         {:ok, answer} <- PhaseSteps.check_answer(step, text) do
      check(state, step, answer)
    end
  end

  defp read_answer(path) do
    case File.read(path) do
      {:ok, text} -> {:ok, text}
      {:error, _reason} -> {:error, "no answer was written to #{path}"}
    end
  end

  defp review_answer(state, step) do
    path = answer_path(state, step)

    with {:ok, text} <- read_answer(path),
         {:ok, %{} = decoded} <- decode(text) do
      case decoded do
        %{"recheck" => briefs} -> check_recheck(state, briefs)
        verdict -> verdict |> Verdict.from_map() |> verdict_answer()
      end
    else
      {:error, why} -> {:error, around_text(@around_texts, :no_verdict, why: why)}
    end
  end

  defp decode(text) do
    case Jason.decode(text) do
      {:ok, %{} = decoded} -> {:ok, decoded}
      _other -> {:error, "the answer file does not hold a JSON object"}
    end
  end

  defp verdict_answer({:ok, result}), do: {:verdict, result}
  defp verdict_answer({:error, reason}), do: {:error, "the verdict in the answer file was refused: #{Verdict.describe_error(reason)}"}

  defp check_recheck(%{template: nil}, _briefs), do: {:error, "this pass's list has no `repeat: walkthrough` step to recheck with: give the verdict"}

  # At most `@max_rechecks` sessions: the briefs that share a `group` are one session. A brief
  # whose `step` is one Symphony marked is refused: a marked step gets no session, a recheck's either.
  defp check_recheck(state, briefs) do
    with true <- is_list(briefs) and briefs != [] and length(briefs) <= @max_recheck_briefs and Enum.all?(briefs, &is_map/1),
         true <- length(recheck_sessions(state, briefs)) <= @max_rechecks,
         :ok <- products_known(state, briefs),
         [] <- marked_briefs(state, briefs) do
      {:recheck, briefs}
    else
      {:error, _unknown_product} = error ->
        error

      false ->
        {:error, "`recheck` must be a list of one to #{@max_recheck_briefs} briefs, each an object, in at most #{@max_rechecks} sessions (the briefs that share a `group` are one session)"}

      marked ->
        {:error,
         "`recheck` names steps Symphony marked #{@unprovable_status} before any walk session, which get no session: " <>
           Enum.map_join(marked, "; ", &"#{PlanCheck.step_name(&1.target)} (#{PlanCheck.details(&1.needs)})") <>
           ". Leave them out of the recheck; the verdict carries them as Symphony settled them"}
    end
  end

  defp marked_briefs(state, briefs) do
    numbers = briefs |> Enum.map(&brief_number/1) |> MapSet.new()
    Enum.filter(state.marked, &MapSet.member?(numbers, &1.number))
  end

  # The plan must brief every walkthrough step the pass walks, but those it leaves standing; a judged step
  # names its status.
  defp check(state, %Step{id: @plan}, answer) do
    briefed = for brief <- List.wrap(answer["walk"]), number = brief_number(brief), into: MapSet.new(), do: number

    with {:ok, {walked, _standing}} <- PlanCheck.standing(state.targets, answer, approved(state, :walk)),
         [] <- Enum.reject(walked, &MapSet.member?(briefed, &1.number)),
         :ok <- needs_shapes(answer["walk"], declared_settings(state.job)),
         :ok <- products_known(state, answer["walk"]) do
      {:ok, answer}
    else
      [_ | _] = missing -> {:error, "the plan's `walk` has no brief for walkthrough step #{Enum.map_join(missing, ", ", & &1.number)}, which QA walks"}
      {:error, why} -> {:error, why}
    end
  end

  defp check(state, step, answer) do
    checked =
      case Map.get(state.checks, step.id) do
        [_, _ | _] = walked -> check_group(Enum.map(walked, & &1.number), answer)
        _one -> check_one(answer)
      end

    check_evidence(state, checked)
  end

  # Each evidence entry is the path of a file the pass has, or a URL. One that names none is told to the agent
  # while it can still correct it, with what else its answer misses. Asked once more; the second time the answer
  # is taken as it is, and the evidence step says which files are not there.
  defp check_evidence(_state, {:error, _why} = refused), do: refused

  defp check_evidence(state, checked) do
    answer = elem(checked, 1)
    results = if is_list(answer["results"]), do: answer["results"], else: [answer]
    entries = for result <- results, entry <- List.wrap(result["evidence"]), not url?(entry), uniq: true, do: entry

    case {driver_module(state).entries_without_file(Keyword.get(state.opts, :qa_driver), entries), checked} do
      {[], checked} -> checked
      {unnamed, {:ok, answer}} -> {:partial, answer, evidence_asked(state, unnamed)}
      {unnamed, {:partial, answer, why}} -> {:partial, answer, "#{why}; and #{evidence_asked(state, unnamed)}"}
    end
  end

  defp url?(entry), do: is_binary(entry) and String.starts_with?(String.trim(entry), "http")

  defp evidence_asked(state, unnamed) do
    named = Enum.map_join(unnamed, ", ", &"`#{if is_binary(&1), do: &1, else: Jason.encode!(&1)}`")

    "#{named} in `evidence` names no file: each `evidence` entry is one path of a file in #{state.evidence_folder}/, nothing after it; " <>
      "what a picture shows goes in `details`"
  end

  # Each brief's `needs` in the fixed shape (`PlanCheck.needs_shape/2`), else the plan is asked again.
  defp needs_shapes(walk, settings) do
    Enum.find_value(List.wrap(walk), :ok, fn brief ->
      case is_map(brief) && PlanCheck.needs_shape(brief, settings) do
        {:error, _why} = error -> error
        _ok -> nil
      end
    end)
  end

  # A brief names an app this pass opens, or none.
  defp products_known(state, briefs) do
    known = for %{product: product} <- List.wrap(state.pass_app) ++ catalog_apps(state), do: product
    named = for %{"product" => product} = brief <- List.wrap(briefs), product != nil, do: brief_product(brief) || inspect(product)

    case Enum.uniq(named) -- known do
      [] -> :ok
      unknown -> {:error, "a brief's `product` names the app its step is walked in, one of #{Enum.join(known, ", ")}, and #{Enum.join(unknown, ", ")} is none of them"}
    end
  end

  defp check_one(%{"status" => status} = answer) do
    cond do
      status not in @statuses -> {:error, "`status` must be one of #{Enum.join(@statuses, ", ")}"}
      unexplained?(answer) -> {:partial, answer, "`status` is #{status} and `why` is missing: #{@why_asked}"}
      true -> {:ok, answer}
    end
  end

  defp check_one(answer), do: {:ok, answer}

  # A group's answer holds one result per check, each with a status Symphony takes. A check with no
  # such result is asked again, then counts as not judged (`blocked`), never as passed.
  defp check_group(numbers, %{"results" => results} = answer) do
    # The first result of each check counts.
    given =
      for %{} = result <- Enum.reverse(results), number = brief_number(result), number in numbers, into: %{} do
        {number, result}
      end

    judged =
      for {number, %{"status" => status} = result} <- given, status in @statuses, into: %{} do
        {number, Map.put(result, "step", number)}
      end

    unjudged = Enum.reject(numbers, &Map.has_key?(judged, &1))
    answer = Map.put(answer, "results", Enum.map(numbers, &Map.get_lazy(judged, &1, fn -> not_judged(&1) end)))

    unexplained = for number <- numbers, unexplained?(Map.get(judged, number, %{})), do: number

    case {unjudged, unexplained} do
      {[], []} ->
        {:ok, answer}

      {[], unexplained} ->
        {:partial, answer, "the result of walkthrough step #{Enum.join(unexplained, ", ")} is not a pass and has no `why`: #{@why_asked}"}

      {missing, _unexplained} ->
        {:partial, answer,
         "`results` has no result with a `status` of #{Enum.join(@statuses, ", ")} for walkthrough step #{Enum.join(missing, ", ")} of this group: " <>
           "give one result per step, each with its `step`"}
    end
  end

  # A result that is not a pass says why in one sentence (`why`), which is what its row reads: `actual`
  # is the whole account, and often opens with what did pass. Asked once more; the second time the
  # result is taken as it is, since its status is the judgement.
  defp unexplained?(%{"status" => status} = result) when status != "pass" do
    case result["why"] do
      why when is_binary(why) -> String.trim(why) == ""
      _none -> true
    end
  end

  defp unexplained?(_result), do: false

  defp not_judged(number) do
    %{
      "step" => number,
      "status" => "blocked",
      "expected" => "a result for walkthrough step #{number}",
      "actual" => "the walk gave no result Symphony takes for this step, so it was not judged",
      "why" => "The walk gave no result for this step",
      "details" => "",
      "evidence" => []
    }
  end

  defp brief_number(%{"step" => number}) when is_integer(number), do: number

  defp brief_number(%{"step" => number}) when is_binary(number) do
    case Integer.parse(String.trim(number)) do
      {number, _rest} -> number
      :error -> nil
    end
  end

  defp brief_number(_brief), do: nil

  # -- one turn ---------------------------------------------------------------------

  defp run_turn(state, step, profile, prompt, resume) do
    agent_module = state.agent_module
    {:ok, tracker} = Agent.start_link(fn -> %{tokens: QaAgent.empty_tokens(), session_id: nil} end)

    session_opts = session_opts(state, step, profile)
    # The folder and each tool the prompt names, as this session's harness calls it.
    prompt = prompt |> QaEvidence.fill_prompt(state.evidence_folder) |> ToolNames.fill_markers(state.harness)

    try do
      result =
        case agent_module.start_session(state.worktree, session_opts) do
          {:ok, session} -> run_started(state, session, {tracker, session_opts}, prompt, resume)
          {:error, reason} -> {:error, {:qa_agent_failed, reason}}
        end

      %{tokens: tokens, session_id: session_id} = Agent.get(tracker, & &1)
      state = %{state | tokens: add_tokens(state.tokens, tokens)}
      session_id = session_id || turn_session_id(result)
      {lines, offsets} = Transcript.read_session(state.worktree, session_id, state.offsets)
      state = %{state | offsets: offsets}

      case result do
        {:ok, _turn} -> {:ok, state, session_id, lines}
        {:error, reason} -> {:error, state, reason}
      end
    after
      Agent.stop(tracker)
    end
  end

  defp run_started(%{agent_module: agent_module, job: job} = state, session, {tracker, session_opts}, prompt, resume) do
    on_message = on_message(tracker, Map.get(job, :token_limit), state.tokens.total_tokens, self(), Keyword.get(state.opts, :on_message))
    turn_opts = session_opts |> Keyword.put(:on_message, on_message) |> resume_opts(resume)

    case agent_module.run_turn(session, prompt, job.issue, turn_opts) do
      {:ok, turn} -> {:ok, turn}
      {:error, reason} -> {:error, {:qa_agent_failed, reason}}
    end
  catch
    :throw, {:qa_token_limit, total, limit} -> {:error, {:qa_token_limit, total, limit}}
  after
    agent_module.stop_session(session)
  end

  defp session_opts(state, step, profile) do
    %{job: job} = state

    [
      worker_host: nil,
      settings: state.settings,
      issue: job.issue,
      repo_key: Map.get(job, :repo_key),
      run_id: Map.get(job, :run_id),
      run_profile: profile,
      tool_scope: :qa,
      qa_driver: Keyword.get(state.opts, :qa_driver),
      qa_verdict_sink: if(match?(%Step{id: @review}, step), do: self()),
      agent_tmp_dir: state.tmp_dir,
      extra_env: AgentTmpDir.env(state.settings.execution.harness, state.tmp_dir),
      step_id: step.id
    ] ++ Keyword.get(state.opts, :qa_session_options, [])
  end

  defp resume_opts(opts, nil), do: opts
  defp resume_opts(opts, session_id), do: Keyword.put(opts, :resume_session_id, session_id)

  defp turn_session_id({:ok, %{session_id: session_id}}) when is_binary(session_id), do: session_id
  defp turn_session_id(_result), do: nil

  defp run_profile(state), do: Map.get(state.job, :run_profile) || state.settings.execution.run

  # The run's profile with the step's `model` and `effort`; a run on a fallback provider keeps its
  # own model, and the step's start says so.
  defp turn_profile(state, step) do
    profile = run_profile(state)
    fields = %{session: step.session || @run_session}

    case {profile, step.model} do
      {nil, _model} ->
        {nil, fields}

      {%{fallback: fallback} = profile, model} when is_binary(model) and not is_nil(fallback) ->
        profile = with_effort(profile, step.effort)
        {profile, Map.merge(fields, %{model: profile.model, effort: profile.effort, model_ignored: model, model_ignored_reason: "the run started on a fallback provider"})}

      {profile, model} ->
        profile = profile |> with_model(model) |> with_effort(step.effort)
        {profile, Map.merge(fields, %{model: profile.model, effort: profile.effort})}
    end
  end

  defp with_model(profile, nil), do: profile
  defp with_model(profile, @small_model), do: %{profile | model: Map.get(profile, :small_model) || profile.model}
  defp with_model(profile, model), do: %{profile | model: model}

  defp with_effort(profile, nil), do: profile
  defp with_effort(profile, effort), do: %{profile | effort: effort}

  # An orchestrated step's start names where its prompt comes from: the app's playbook, which a command-line one beside
  # it only adds to.
  defp prompt_ref(state, %Step{mode: "orchestrated", id: id}) do
    kind = Map.get(app_playbook(state.job) || List.first(state.job.playbooks, %{}), :kind)
    %{prompt_ref: "phases.qa.playbooks.#{kind}.steps.#{id}"}
  end

  defp prompt_ref(_state, _step), do: %{}

  defp session_name(%Step{session: "fresh"}), do: nil
  defp session_name(%Step{session: nil}), do: @run_session
  defp session_name(%Step{session: name}), do: name

  defp remember_session(state, _step, nil), do: state

  defp remember_session(state, step, session_id) do
    case session_name(step) do
      nil -> state
      name -> %{state | sessions: Map.put(state.sessions, name, session_id)}
    end
  end

  defp on_message(tracker, token_limit, spent, owner, forward) do
    fn message ->
      usage = AgentTelemetry.extract_token_usage(message)

      tokens =
        Agent.get_and_update(tracker, fn tracked ->
          tokens = QaAgent.merge_usage(tracked.tokens, usage)
          {tokens, %{tracked | tokens: tokens, session_id: started_session(message) || tracked.session_id}}
        end)

      if is_function(forward, 1), do: forward.(message)

      if is_integer(token_limit) and spent + tokens.total_tokens >= token_limit and self() == owner do
        throw({:qa_token_limit, spent + tokens.total_tokens, token_limit})
      end

      :ok
    end
  end

  defp started_session({:session_started, session_id}) when is_binary(session_id), do: session_id
  defp started_session(_message), do: nil

  defp add_tokens(spent, tokens), do: Map.merge(spent, tokens, fn _key, left, right -> left + right end)

  # The last verdict a `qa_verdict` call sent this process, or `last`.
  defp drain_verdicts(last) do
    receive do
      {:qa_verdict, result} -> drain_verdicts(result)
    after
      0 -> last
    end
  end

  defp answer_path(state, step), do: PhaseSteps.answer_path(step, state.context)

  defp step_context(state, run), do: Map.put(state.context, :transcript_lines, run.lines)

  defp duration(run), do: System.monotonic_time(:millisecond) - run.started.ms

  defp add_result(state, step, outcome, detail), do: %{state | results: state.results ++ [%{step: step, outcome: outcome, detail: detail}]}

  # -- prompts ------------------------------------------------------------------------

  defp notes(state, %Step{id: @review} = step, notes) do
    answers = for {answered, answer} <- state.answers, do: {answered, cut_answer(answer)}
    Map.merge(notes, %{answers: answers, answer_path: answer_path(state, step)})
  end

  defp notes(state, step, notes), do: Map.put(notes, :answer_path, answer_path(state, step))

  defp cut_answer(answer) do
    if byte_size(Jason.encode!(answer)) > @answer_bytes, do: %{"answer" => answer |> Jason.encode!() |> String.slice(0, @answer_bytes)}, else: answer
  end

  defp prompt(state, step, notes) do
    [
      state.services.prompt_parts(state.job, parent(state), [:intro]),
      general_rules(),
      if(String.ends_with?(step.id, "_fresh"), do: around_text(state, fresh_text(state), [])),
      PhaseSteps.prompt_section(surface_step(state, step), nil, notes, state.harness),
      context_for(state, step)
    ]
    |> Enum.reject(&(&1 in [nil, ""]))
    |> Enum.join("\n\n")
  end

  defp parent(state), do: Keyword.get(state.opts, :qa_parent)

  # A walk turn the plan gave to the command line reads that playbook's walk prompt, not the app's.
  defp surface_step(state, %Step{} = step) do
    with true <- Map.has_key?(state.checks, step.id),
         true <- command_line?(state, walk_brief(state, step)),
         prompt when is_binary(prompt) <- StepPrompts.prompt(@command_line, "walk") do
      %Step{step | prompt: prompt}
    else
      _the_apps -> step
    end
  end

  defp general_rules do
    """
    This turn is one step of a QA pass Symphony runs as a list of steps; other turns run the rest.
    #{@judged_rule}
    Write every file under `{{evidence_folder}}/` or under `$TMPDIR`. Never start an
    emulator, a simulator or a device tool yourself. Ending your turn ends the step: stop every
    process you started, and leave nothing running in the background.\
    """
  end

  defp context_for(state, %Step{id: @plan}) do
    [
      state.services.prompt_parts(state.job, parent(state), [:issue, :design, :servers, :qa_mode]),
      QaAgent.opening_rules(state.job),
      state.services.prompt_parts(state.job, parent(state), [:unprovable]),
      plan_facts(state),
      items(state, :items_to_plan),
      earlier_passes(state, :plan),
      command_line_plan(state),
      screen_rules(state)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp context_for(state, %Step{id: @review}) do
    [
      state.services.prompt_parts(state.job, parent(state), [:issue, :ticket_files, :unprovable]),
      "Symphony's own steps of this pass, and how each step ended:\n" <> Enum.map_join(state.results, "\n", &result_line/1),
      marked_facts(state.marked, :review),
      standing_facts(state.standing),
      environment_rule(state),
      items(state, :items_to_answer),
      earlier_passes(state, :review),
      catalog_apps_fact(state),
      around_text(@around_texts, :review_answer, path: answer_path(state, %Step{id: @review}))
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp context_for(state, %Step{id: id}) when id in @design_check_ids do
    [check_context(state), design_checks_text(state)]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp context_for(state, step) do
    case Map.get(state.checks, step.id) do
      [_, _ | _] = walked -> group_context(state, walked)
      [walked] -> walk_context(state, walked)
      nil -> check_context(state)
    end
  end

  # What the ticket's earlier QA passes decided, as each session reads it; "" on its first.
  defp earlier_passes(state, reader), do: EarlierPasses.section(Map.get(state.job, :earlier_passes), reader)

  # The points an earlier run recorded for this pass are data its lead reads with a tool, never text in its
  # prompt: one line says to, at the plan and at the review, while the pass started with one open.
  defp items(state, text) do
    case Map.get(state.job, :open_items) do
      [_id | _ids] = ids -> around_text(@around_texts, text, ids: Enum.join(ids, ", "))
      _none -> ""
    end
  end

  defp walk_context(state, %{target: target, brief: brief}) do
    [
      target_text(target),
      if(brief, do: "Your brief, from the lead QA agent:\n" <> json(brief), else: "The plan gave no brief for this step: walk it from its text and the ticket."),
      earlier_passes(state, :walk),
      surface_lines(state, brief)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  # Several checks that share a screen and an app state, walked in one session: each step's text and
  # brief, and the answer that holds one result per check.
  defp group_context(state, walked) do
    numbers = Enum.map_join(walked, ", ", & &1.number)

    [
      "You walk #{length(walked)} walkthrough steps in this one session (steps #{numbers}): the lead QA agent grouped them because they share a " <>
        "screen and an app state. Reach the place once, then judge each step in turn, and name in its own `evidence` the pictures that show it. " <>
        "A screenshot already taken in this session serves every step it shows: take another only for what none shows.",
      Enum.map_join(walked, "\n\n", &target_text(&1.target)),
      "Your briefs, from the lead QA agent, one per step:\n" <> json(Enum.map(walked, & &1.brief), @fact_bytes * 2),
      earlier_passes(state, :walk),
      surface_lines(state, hd(walked).brief),
      "Answer with `results`: one object per step above, each with `step` (its number), `status`, `expected`, `actual`, `details` and " <>
        "`evidence`, judged on its own: one step's failure never changes another's status. Symphony refuses an answer that misses a step or " <>
        "gives one a status other than #{PromptTerms.status_list(@statuses)}, and asks once more; a step still without a result is then not judged " <>
        "(#{@blocked_status}), never passed."
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  defp surface_lines(state, brief) do
    [
      if(command_line?(state, brief), do: command_line_rules(state), else: Enum.join([app_line(state), driven_text(state)], "\n\n")),
      state.services.prompt_parts(state.job, nil, [:ticket_files, :servers, :qa_mode]),
      target_rules(state)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  # A session Symphony launched in its step's setting is told that setting's window size alone (its
  # app line), never the QA target's.
  defp target_rules(%{session: {:launched, %{setting: %{}}}}), do: ""
  defp target_rules(state), do: QaAgent.opening_rules(state.job)

  defp walk_brief(state, step) do
    case Map.get(state.checks, step.id) do
      [%{brief: brief} | _] -> brief
      _none -> nil
    end
  end

  # A brief the plan gave to the command line, on a pass that selected a command-line playbook.
  defp command_line?(state, %{"surface" => @command_line}), do: command_line_playbook(state) != nil
  defp command_line?(_state, _brief), do: false

  defp command_line_playbook(state), do: Enum.find(state.job.playbooks, &(Map.get(&1, :kind) in @command_line_kinds))

  defp command_line_rules(state) do
    case command_line_playbook(state) do
      %{prompt: prompt} when is_binary(prompt) -> "The playbook's rules for the command line:\n\n" <> prompt
      _none -> ""
    end
  end

  # What the plan is told when the pass also selected a command-line playbook: which steps it may
  # give to a shell, and what such a brief holds.
  defp command_line_plan(state) do
    case command_line_playbook(state) do
      nil -> ""
      %{kind: kind} -> StepPrompts.prompt(kind, @plan) || ""
    end
  end

  defp target_text(nil), do: ""

  defp target_text(%{check_id: check_id} = target) do
    "The check you walk (check #{check_id} of the ticket's plan):\n" <>
      PromptSafety.linear_block(target.text, "walkthrough_step", @fact_bytes)
  end

  defp target_text(target) do
    "The walkthrough step you walk (step #{target.number} of the ticket's `## User walkthrough`):\n" <>
      PromptSafety.linear_block(target.text, "walkthrough_step", @fact_bytes)
  end

  defp plan_brief(%{plan: plan}, target), do: Enum.find(List.wrap(plan["walk"]), &(brief_number(&1) == target.number))

  defp check_context(state) do
    plan = state.plan || %{}

    [
      app_line(state),
      driven_text(state),
      appearances_text(state),
      "The app's screens the plan names (windows, sheets, panels and menus to judge in the running app):\n" <> json(Map.get(plan, "screens", [])),
      gallery_pictures(state.gallery) <> sheets_text(state),
      "The plan's briefs, for the screens to reach and how each is launched:\n" <> json(Map.get(plan, "walk", [])),
      earlier_passes(state, :design_check),
      state.services.prompt_parts(state.job, parent(state), [:design, :servers, :qa_mode]),
      QaAgent.opening_rules(state.job),
      state.services.prompt_parts(state.job, parent(state), [:conductor])
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n\n")
  end

  # The appearances the design check judges when the app's playbook asks for more than the QA target's.
  defp appearances_text(%{job: job}) do
    case StepPrompts.design_appearances(job) do
      [] ->
        ""

      asked ->
        "Judge every screen in #{Enum.join(asked, " and in ")}, whatever appearance these instructions name." <>
          if(is_map_key(declared_settings(job), "appearance"), do: "", else: " When nothing changes in dark, judge light alone and say so.")
    end
  end

  # The plan's design checks this check judges, by id: its answer's `checks` names those it judged,
  # and a passing design check proves them (`TicketJourney.record_walked/4`).
  defp design_checks_text(state) do
    case state.services.design_checks(state.job) do
      [] ->
        ""

      checks ->
        lines = Enum.map_join(checks, "\n", &"- #{&1.id}: #{one_line(&1.statement)}")

        "The plan's design checks, which you judge with the design:\n" <>
          PromptSafety.linear_block(lines, "design_checks", @fact_bytes) <>
          "\nAdd `checks` to your answer: the ids of those you judged, each one only when you saw and compared all it names. " <>
          "A check you could not judge is left out."
    end
  end

  defp one_line(text), do: text |> to_string() |> String.split() |> Enum.join(" ")

  defp gallery_pictures(%{"no_base" => why, "files" => [_ | _] = files} = changes) do
    "The Component Gallery pictures of the change, every one, drawn by Symphony #{drawn_at(changes)}. There was no base to compare with " <>
      "(the base cannot be drawn: #{why}), so none is known to be unchanged: judge each of these files on its own, by the design:\n" <>
      Enum.map_join(files, "\n", &"- #{&1}") <> judged_pictures(changes)
  end

  defp gallery_pictures(%{"files" => [_ | _] = files} = changes) do
    "The Component Gallery pictures the change changed or added, drawn by Symphony #{drawn_at(changes)}, from the change's app and " <>
      "compared with its base's (#{length(changes["changed"])} changed, #{length(changes["new"])} new, #{count_same(changes)} the same): " <>
      "judge each of these files, and no other entry:\n" <>
      Enum.map_join(files, "\n", &"- #{&1}") <>
      judged_pictures(changes) <> removed_pictures(changes)
  end

  defp gallery_pictures(%{"judged" => %{"files" => [_ | _]}} = changes),
    do: "The Component Gallery: every picture the change changed or added is one an earlier pass judged." <> judged_pictures(changes) <> removed_pictures(changes)

  defp gallery_pictures(%{} = changes) do
    "The Component Gallery: Symphony compared the change's with its base's, #{drawn_at(changes)}, and no picture " <>
      "changed (#{count_same(changes)} the same): there is no Gallery picture to judge." <> removed_pictures(changes)
  end

  defp gallery_pictures(nil), do: "The Component Gallery: this pass's list draws no Gallery pictures for you; judge the app's screens alone."

  # One left out is the same as well: it was not drawn because what it is drawn from is.
  defp count_same(changes), do: length(changes["same"]) + Map.get(changes, "left_out", 0)

  defp judged_pictures(%{"judged" => %{"head" => head, "files" => [_ | _] = files}}) do
    "\nThe same as the design check on #{short(head)} judged, so not judged again. Open one only when an open finding is on it:\n" <>
      Enum.map_join(files, "\n", &"- #{&1}")
  end

  defp judged_pictures(_changes), do: ""

  # Only the run image, which every run on a Linux host is in, has the tools it names.
  defp sheets_text(%{gallery: %{"files" => [_ | _]}, opts: opts}) do
    if opts[:qa_host] == :linux,
      do:
        "\nTo look at many pictures at once, put them on labelled sheets with `montage` or Pillow. A sheet is for finding your way: open each picture you judge in full, since a sheet hides the size, weight and color of its text.",
      else: ""
  end

  defp sheets_text(_state), do: ""

  defp removed_pictures(%{"removed" => [_ | _] = removed}), do: "\nRemoved by the change, not judged: " <> Enum.join(removed, ", ")
  defp removed_pictures(_changes), do: ""

  defp app_line(%{session: {:launched, %{pid: pid} = app}} = state) do
    used = if app.reused?, do: around_text(state, :used, []), else: ""
    fills = [pid: to_string(pid), where: where_text(state, app), used: used, health: health_text(state, app.health), relaunch: relaunch_text(state, app)]
    around_text(state, app_text(app), fills)
  end

  defp app_line(%{session: {:failed, why}} = state), do: around_text(state, :launch_failed, why: why)
  defp app_line(state), do: around_text(state, :not_launched, [])

  # What the session drives and with what, and the places it can open by name.
  defp driven_text(%{job: %{app: %{} = app}} = state) do
    driven = around_text(state, :driven, product: app.product, platform: app.platform, adapter: app.adapter)
    listed = app.places |> Places.describe_all() |> Enum.map_join("\n", &"- #{&1}")
    places = if listed != "", do: around_text(state, :places, places: listed)
    joined([driven, PlanFacts.opening(app), places])
  end

  defp driven_text(_state), do: ""

  defp app_text(%{setting: %{place: %{}}}), do: :placed
  defp app_text(%{reused?: true}), do: :reused
  defp app_text(_app), do: :launched

  defp where_text(%{job: job}, %{setting: nil}) do
    target = Map.get(job, :qa_target, %{})

    data = if LaunchSettings.directory_settings(declared_settings(job)) == [], do: [], else: ["on the default fixtures"]
    several? = is_nil(target[:appearance]) and is_map_key(declared_settings(job), "appearance")

    Enum.join(data ++ ["at the QA target" | opening_texts(target)], ", ") <>
      ". The plan gives this step no setting, so Symphony opened it at the pass's target." <> if(several?, do: @no_appearance_named, else: "")
  end

  defp where_text(state, %{setting: %{place: place} = setting}) do
    where_in_setting(state, setting, "on #{place_text(place)}, ", [])
  end

  defp where_text(state, %{setting: setting, reused?: true}) do
    where_in_setting(state, setting, "", [])
  end

  defp where_text(state, %{setting: setting, page: page}) do
    where_in_setting(state, setting, "", [page_text(page, Map.get(setting, :page))])
  end

  defp where_in_setting(state, setting, place, page) do
    not_applied = fixture_not_applied(state, setting)
    source = if is_nil(not_applied) and chooses_data?(state), do: ": " <> source_text(state, setting), else: ""
    Enum.join(["#{place}in this step's setting#{source}" | page ++ opening_texts(setting)], ", ") <> "." <> if(not_applied, do: " " <> not_applied, else: "")
  end

  # What a session is told of a check's fixture on an app no launch setting puts on one, which is
  # started as it is (`LaunchSettings.for_data/2`); nil when the fixture is applied, or none is named.
  defp fixture_not_applied(%{job: job}, %{source: "fixture", fixture: fixture}) when is_binary(fixture) do
    if LaunchSettings.directory_settings(declared_settings(job)) == [],
      do: "The check names the fixture `#{fixture}`; this app takes none at launch, so none was applied."
  end

  defp fixture_not_applied(_state, _setting), do: nil

  # The appearance and the window's size the app opened in, each said when it has one.
  defp opening_texts(opening) do
    for {key, text} <- [appearance: &"#{&1} appearance", window: &"its window at #{size_text(&1)}"], value = opening[key], do: text.(value)
  end

  # A size, with the name the app declares it by when it does.
  defp size_text(%{width: width, height: height} = window), do: "#{width}×#{height} px" <> if(window[:name], do: " (`#{window.name}`)", else: "")

  # A session with no setting from the plan reaches its state from its brief, as before; a session
  # in a setting uses the app as it is.
  defp relaunch_text(state, %{setting: nil}), do: around_text(state, :relaunch_by_brief, [])
  defp relaunch_text(state, _app), do: around_text(state, :relaunch_in_setting, [])

  defp source_text(state, %{source: "live"} = setting), do: Enum.join(["on the live server" | for(text <- data_settings(state, setting), do: "(#{text})")], " ")
  defp source_text(_state, %{source: "fixture", fixture: fixture}), do: "on the fixture `#{fixture}`"

  defp page_text(start, _page) when is_binary(start), do: "open on #{start}"

  defp page_text(nil, page) when is_binary(page),
    do: "on its first page: the setting's page (#{inspect(page)}) is not one Symphony can open at launch, so navigate there yourself"

  defp page_text(nil, _page), do: "on its first page: the setting names no page to open at launch, so navigate there yourself"

  defp health_text(_state, %{"healthy" => true}), do: ""
  defp health_text(state, health), do: around_text(state, :unhealthy, health: Jason.encode!(health))

  # One of the pass's around texts (`@around_texts`), its kept markers filled with the run's values.
  defp around_text(%{job: _job}, key, fills), do: around_text(@around_texts, key, fills)

  defp around_text(texts, key, fills) do
    Enum.reduce(fills, Map.fetch!(texts, key), fn {marker, value}, text -> String.replace(text, "{{#{marker}}}", to_string(value)) end)
  end

  defp plan_facts(state) do
    gallery = if catalog?(state), do: tool(state, "qa_gallery", %{}), else: :no_catalog

    walked =
      case state.targets do
        [] -> "- none: no walkthrough step is QA's to walk (`walk` is then empty)"
        targets -> Enum.map_join(targets, "\n", &"- Step #{&1.number}: #{String.slice(&1.text, 0, 600)}\n  #{setting_fact(state, &1)}")
      end

    checks = state.job |> Map.get(:proofs, []) |> QaPreCheck.report_checks() |> Enum.map_join("\n", &"- #{&1.name}: #{&1.status}: #{&1.detail}")

    [
      "Facts Symphony has for this pass:",
      "- Playbooks: #{Enum.map_join(state.job.playbooks, ", ", & &1.kind)}",
      "- The PR's diff: `git diff origin/HEAD...HEAD` in this worktree (`origin/HEAD` is the base branch).",
      "Walkthrough steps QA walks (each needs a brief in `walk`):\n" <> walked,
      marked_facts(state.marked, :plan),
      approved_facts(state),
      pass_tools(state),
      if(checks == "", do: "No step is proved by a named test.", else: "Steps a recorded test proves (proved, do not brief them):\n" <> checks),
      "What the app declares and holds, read by Symphony for this pass (use it as given; the element names are the " <>
        "\"QA names\" in the screen rules below):",
      if(app = state.job[:app], do: PlanFacts.opening(app), else: ""),
      PlanFacts.fixtures(state.facts.worktree, state.facts.fixture_settings),
      PlanFacts.needs(declared_settings(state.job)),
      state.services.pages_text(state.job),
      plan_places(state.job),
      catalog_apps_fact(state),
      PlanFacts.gallery(gallery),
      gallery_to_judge(gallery)
    ]
    |> Enum.reject(&(&1 == ""))
    |> Enum.join("\n")
  end

  defp plan_places(%{app: %{places: places}}) when places != %{} do
    "- The app's places, which a brief's `where` names as `{{tool:ui_open}}` opens them:\n" <> Enum.map_join(Places.describe_all(places), "\n", &"  - #{&1}")
  end

  defp plan_places(_job), do: ""

  # The catalogs a brief may be walked in, told to whoever writes one: the plan, and the review for a recheck.
  defp catalog_apps_fact(state) do
    case catalog_apps(state) do
      [] ->
        ""

      apps ->
        names = Enum.map_join(apps, ", ", &"`#{&1.product}`")

        "- Beside #{state.pass_app.product}, this pass opens #{names}, its gallery served as a page of its own. A step about the gallery itself (its list, its " <>
          "toolbar, its theme switch, a story opened by hand) is walked there: name it as the brief's `product`, and Symphony starts it, in the " <>
          "step's window, before the session. No brief starts or serves one by a command."
    end
  end

  defp gallery_to_judge(:no_catalog), do: ""

  defp gallery_to_judge({:ok, %{"no_base" => why}}) do
    "- The design check: Symphony draws the Gallery from the change's app and hands the design check every picture: there is no base to " <>
      "compare with (the base cannot be drawn: #{why}). Name no gallery entry in `screens`."
  end

  defp gallery_to_judge(_listed) do
    "- The design check: Symphony draws the Gallery from the change's app and from its base's, and hands the design check the pictures " <>
      "that changed. Name no gallery entry in `screens`."
  end

  # The steps Symphony marked before this session: the plan briefs none of them, and the review
  # carries each as given.
  defp marked_facts([], _turn), do: ""

  defp marked_facts(marked, turn) do
    lead =
      case turn do
        :plan ->
          "Steps Symphony marked #{@unprovable_status} before this session, from their setting (no brief, no walk):"

        :review ->
          "Steps Symphony marked #{@unprovable_status} before any walk session (no session walked them); carry each in the verdict " <>
            "as given, name, status and details, write no other step for the same walkthrough step, and ask no recheck of one:"
      end

    lead <> "\n" <> Enum.map_join(marked, "\n", &"- #{PlanCheck.step_name(&1.target)}: #{PlanCheck.details(&1.needs)}")
  end

  # The steps the plan may leave standing, told on a pass that is not the first.
  defp approved_facts(state) do
    with %{head: head, numbers: numbers} <- approved(state, :walk),
         [_ | _] = approved <- Enum.filter(state.targets, &(&1.number in numbers)) do
      "Steps the QA pass on #{short(head)} approved: #{Enum.map_join(approved, ", ", &"step #{&1.number}")}. Read what changed since " <>
        "(`git diff #{short(head)} HEAD`), and answer with `stands` too: one object, its `step` and its `why`, for each of them that nothing " <>
        "changed since touches and no open finding is on, `why` one sentence on what did change and why it does not reach the step. Such a step gets no brief and " <>
        "no walk session: it stands as approved. Brief every other one. Name in `screens` only those an open finding is on, a change since " <>
        "touches, or no pass judged."
    else
      _none -> ""
    end
  end

  defp standing_facts([]), do: ""

  defp standing_facts(standing) do
    "Steps that stand as an earlier QA pass approved them (your plan's `stands`: no session walked them). Symphony puts each in the " <>
      "verdict as passed: write no step for one, unless this pass saw it fail:\n" <>
      Enum.map_join(standing, "\n", &"- #{PlanCheck.step_name(&1.target)}: #{PlanCheck.standing_details(&1)}")
  end

  defp short(head), do: String.slice(head, 0, 12)

  # What the plan checks each brief's `needs` against, and what Symphony checks them against itself.
  # An app that is started on no data of the pass's choice has no live server to be told apart from.
  defp pass_tools(%{facts: facts} = state) do
    server = if chooses_data?(state), do: "- The live server: #{if facts.live, do: "this pass runs it", else: "this pass does not run it"}.\n", else: ""
    server <> "- The QA driver's tools: #{Enum.join(facts.tools, ", ")}."
  end

  defp chooses_data?(state), do: state.job |> declared_settings() |> LaunchSettings.chooses_data?()

  # The `environment` each step of the verdict names: the data its app was started on, for one that has the choice.
  defp environment_rule(state), do: "Each step of the verdict names its `environment`: #{state.job |> declared_settings() |> PlanFacts.environment()}."

  # Where the plan walks a step (its check's `setting`, in the fixed shape the Conductor's answer
  # validates), given as facts the plan's briefs use as they are.
  defp setting_fact(state, %{setting: %{source: _source} = setting}) do
    "Setting (from the plan; use it as given): " <>
      setting_facts(state, setting, fixture_not_applied(state, setting))
  end

  defp setting_fact(%{facts: %{fixture_settings: []}}, _step), do: "Setting: none in the plan; work out where it starts and how to launch the app for it."
  defp setting_fact(_state, _step), do: "Setting: none in the plan; work out where and how to launch, on fixtures."

  defp setting_facts(state, setting, nil) do
    source = if chooses_data?(state), do: [source_fact(state, setting)], else: []
    Enum.join(source ++ [start_fact(state, setting) | opening_facts(setting)], "; ")
  end

  defp setting_facts(state, setting, not_applied),
    do: Enum.join(data_settings(state, setting) ++ [start_fact(state, setting) | opening_facts(setting)], "; ") <> ". " <> not_applied

  defp opening_facts(setting) do
    for {key, text} <- [window: &size_text/1, appearance: & &1], value = setting[key], do: "#{key}: #{text.(value)}"
  end

  defp start_fact(_state, %{place: place}), do: "place: #{place_text(place)} (Symphony opens it before the session)"
  defp start_fact(state, setting), do: "page: #{page_fact(state, Map.get(setting, :page))}"

  # Where the walk starts, as a person reads it; a plan's free text that names nowhere, as written.
  defp page_fact(state, page) do
    case page_start(state, page) do
      nil when is_binary(page) -> page
      nil -> "none named"
      start -> state.services.page_start_text(state.job, start)
    end
  end

  defp source_fact(state, %{source: "live"} = setting), do: "source: live (#{Enum.join(["the live server" | data_settings(state, setting)], ", ")})"

  defp source_fact(state, %{source: "fixture", fixture: fixture} = setting) do
    case data_settings(state, setting) do
      [] -> "source: fixture `#{fixture}`"
      settings -> "source: fixture `#{fixture}` (#{Enum.join(settings, ", ")})"
    end
  end

  # The launch settings that start the app on a setting's data, by the names the app declares.
  defp data_settings(%{job: job}, setting) do
    case LaunchSettings.for_data(declared_settings(job), setting) do
      {:ok, data} -> data |> Enum.sort_by(&(elem(&1, 0) != "environment")) |> Enum.map(fn {name, value} -> "`#{name}: #{value}`" end)
      {:error, _why} -> []
    end
  end

  defp screen_rules(state) do
    case app_playbook(state.job) do
      %{prompt: prompt} when is_binary(prompt) -> @screen_rules_lead <> "\n\n" <> StepPrompts.screen_rules(prompt)
      _none -> ""
    end
  end

  defp result_line(%{step: step, outcome: outcome, detail: nil}), do: "- `#{step.id}` (#{step.title}): #{outcome}"
  defp result_line(%{step: step, outcome: outcome, detail: detail}), do: "- `#{step.id}` (#{step.title}): #{outcome}: #{with_cut_told(detail)}"

  # A long one keeps its start and its end, and says how much between them is left out.
  defp with_cut_told(detail) do
    case String.length(detail) - 1_500 do
      over when over > 0 -> "#{String.slice(detail, 0, 1_000)}\n… #{over} characters left out …\n#{String.slice(detail, -500, 500)}"
      _short -> detail
    end
  end

  defp json(value, bytes \\ @fact_bytes) do
    text = Jason.encode!(value, pretty: true)
    if byte_size(text) > bytes, do: String.slice(text, 0, bytes) <> "\n…", else: text
  end

  defp tail(output) when byte_size(output) > 2_000, do: "…" <> SecretRedaction.last_characters(output, 2_000)
  defp tail(output), do: output

  # -- the result -------------------------------------------------------------------

  defp finish(%{verdict: %{verdict: :pass} = verdict} = state) do
    if nothing_on_screen?(state),
      do: {:ok, run_result(state, Map.put(verdict, :scope, :none))},
      else: {:ok, run_result(state, verdict)}
  end

  defp finish(%{verdict: %{} = verdict} = state), do: {:ok, run_result(state, verdict)}
  defp finish(%{error: error} = state) when not is_nil(error), do: {:error, error, state.tokens}

  defp finish(%{ended: reason} = state) when is_binary(reason),
    do: {:ok, run_result(state, %{verdict: :blocked, summary: "", steps: [], findings: [], reason: reason})}

  defp finish(state), do: {:error, {:malformed_qa_response, :no_verdict_object}, state.tokens}

  defp run_result(state, result) do
    result = result |> with_marked(state.marked) |> with_standing(state.standing) |> with_unplaced(state.unplaced) |> with_design(state)
    %{result: Map.put(result, :app_check, state.app_check), tokens: state.tokens, session_id: state.session_id}
  end

  # What the design check judged of the plan's design checks: its status and the ids it named in
  # `checks`, for `SymphonyElixir.QaVerification` to prove (`TicketJourney.record_walked/4`). A
  # design check that gave no answer Symphony took is not there, and proves nothing.
  defp with_design(result, state) do
    # The last: a second run's is the one that counts.
    case Enum.find(Enum.reverse(state.answers), fn {step, _answer} -> step.id in design_check_ids() end) do
      {_step, %{"status" => status} = answer} when is_binary(status) ->
        checks = for id <- List.wrap(answer["checks"]), is_binary(id), do: String.trim(id)
        Map.put(result, :design, %{status: status, checks: checks, details: Map.get(answer, "details")})

      _none ->
        result
    end
  end

  @doc "The ids a pass's design check records its answer under: its own, and its second run's on a fresh launch, the newer."
  @spec design_check_ids() :: [String.t()]
  def design_check_ids, do: @design_check_ids

  # The steps Symphony marked are in the verdict once, as it settled them: whatever the review wrote
  # for the same walkthrough step, under Symphony's name or its own, is dropped.
  defp with_marked(result, []), do: result

  defp with_marked(result, marked) do
    targets = Enum.map(marked, & &1.target)
    review_steps = Enum.reject(Map.get(result, :steps, []), &marked_name?(Map.get(&1, :name), targets))
    Map.put(result, :steps, review_steps ++ Enum.map(marked, &PlanCheck.verdict_step/1))
  end

  # A step that stands is in the verdict as passed, once, whatever the review wrote for it but a failure it saw.
  defp with_standing(result, standing) do
    steps = Map.get(result, :steps, [])
    named = fn step, %{target: target} -> marked_name?(Map.get(step, :name), [target]) end
    standing = Enum.reject(standing, fn stands -> Enum.any?(steps, &(&1.status == "fail" and named.(&1, stands))) end)
    review_steps = Enum.reject(steps, fn step -> Enum.any?(standing, &named.(step, &1)) end)
    if standing == [], do: result, else: Map.put(result, :steps, review_steps ++ Enum.map(standing, &PlanCheck.standing_step/1))
  end

  # A step whose place did not show is in the verdict as Symphony ended it, blocked with the cause. What
  # the review raised on it stands only when the change reaches that place, in the step the review wrote
  # or, when it wrote none, in Symphony's own; else it is no finding about the change, and its text is
  # kept with the fault, where the ticket shows it. A pass that found something wrong, there or elsewhere,
  # stays a fail; any other is blocked.
  defp with_unplaced(result, []), do: result

  defp with_unplaced(result, unplaced) do
    review_steps = Map.get(result, :steps, [])
    {broken, faults} = Enum.split_with(unplaced, &(&1.reach == :reached and raised_on(&1.target, result) != []))
    fault_targets = Enum.map(faults, & &1.target)

    kept_steps = for step <- review_steps, not marked_name?(Map.get(step, :name), fault_targets), do: with_fault(step, broken)
    unwritten = for fault <- broken, not written?(fault, review_steps), do: own_step(fault, "fail", fault.why)
    blocked_steps = for fault <- faults, do: own_step(fault, @blocked, fault_details(fault, result))
    result = result |> Map.put(:steps, kept_steps ++ unwritten ++ blocked_steps) |> without_findings_on(fault_targets)

    if result.verdict == :fail and (result.findings != [] or Enum.any?(kept_steps, &(&1.status == "fail"))),
      do: result,
      else: Map.merge(result, %{verdict: :blocked, reason: hd(unplaced).why})
  end

  defp written?(%{target: target}, steps), do: Enum.any?(steps, &marked_name?(Map.get(&1, :name), [target]))

  defp own_step(fault, status, details), do: %{name: PlanCheck.step_name(fault.target), status: status, details: details, evidence: fault.evidence}

  # The review's step on a place the change broke, with what Symphony saw when it opened it.
  defp with_fault(step, broken) do
    case Enum.find(broken, &marked_name?(Map.get(step, :name), [&1.target])) do
      nil -> step
      fault -> Map.merge(step, %{details: joined([Map.get(step, :details), fault.why]), evidence: Enum.uniq(List.wrap(Map.get(step, :evidence)) ++ fault.evidence)})
    end
  end

  defp fault_details(%{target: target, why: why, reach: reach}, result) do
    case raised_on(target, result) do
      [] -> why
      raised -> joined([why, reach_text(reach), "The review raised this on it, which is not counted as a finding:" | Enum.map(raised, &"- #{&1}")])
    end
  end

  # What the review raised on the step: the failure it gave it, and its findings, as it wrote them.
  defp raised_on(target, result) do
    failed = for %{status: "fail"} = step <- Map.get(result, :steps, []), marked_name?(Map.get(step, :name), [target]), do: step[:details] || "failed, with no details"
    failed ++ for(finding <- finding_details(result), marked_name?(Map.get(finding, :step), [target]), do: finding.line)
  end

  defp joined(texts, separator \\ "\n"), do: texts |> Enum.reject(&(&1 in [nil, ""])) |> Enum.join(separator)

  defp finding_details(result), do: Map.get(result, :finding_details) || []

  defp without_findings_on(result, targets) do
    case Enum.filter(finding_details(result), &marked_name?(Map.get(&1, :step), targets)) do
      [] -> Map.put(result, :findings, Map.get(result, :findings, []))
      on_unplaced -> Map.merge(result, %{findings: result.findings -- Enum.map(on_unplaced, & &1.line), finding_details: finding_details(result) -- on_unplaced})
    end
  end

  defp marked_name?(name, targets), do: Enum.any?(targets, &PlanCheck.names_step?(name, &1))
end
