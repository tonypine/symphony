defmodule SymphonyElixir.Runner.Walk do
  @moduledoc """
  Runs a remote run in the sandbox: sets up the workspace (`SymphonyElixir.Runner.Prepare`, the
  list's `prepare` step), then walks the spec's step list (Symphony's central list,
  `SymphonyElixir.StepList`) with the same walker as on the Mac (`SymphonyElixir.PhaseSteps`),
  recording and reading through `SymphonyElixir.PhaseSteps.RemoteSink`.

    * It starts at the step the spec resumes (`spec.resume`: a question a run that is gone asked
      there, answered since, `SymphonyElixir.RemoteRuns.RunSpec.resume/3`), with the answer and
      that run's session, and asks nothing again; else where the ticket's last run stopped
      (`PhaseSteps.restart_point/2`), else at the first step after `prepare`.
    * Machine steps run in the workspace, each command with the manifest's runtimes and the
      agent's environment, as the setup steps' and the agent's `run_tests` and `run_checks` do
      (`SymphonyElixir.Runner.Prepare.command_runner/2`).
    * An agent step is a turn of the harness (Claude Code, `SymphonyElixir.ClaudeCode.AppServer`) in
      a session whose tools the runner serves (`SymphonyElixir.Runner.Mcp`). The session id is
      reported as an `agent.event` of kind `session`, so a later run of the ticket resumes it
      (`spec.session.resume_id`); each turn resumes the run's last session. A session Claude Code cannot
      find to resume (`{:resume_not_found, info}`: saved work restored on another host) gives way, once,
      to a new session on the same workspace, reported as an `agent.event` of kind `session_not_resumed`.
    * The agent's shell refuses the repository's test commands, which its `run_tests` runs
      (`SymphonyElixir.Runner.TestCommandWrappers`); each refusal is reported as an `agent.event` of
      kind `test_command_refused` whose text is the command.
    * A question (a machine step's, or the agent's through the question tool) blocks the walk until
      its answer comes down the control socket (`SymphonyElixir.Runner.Answers`). The step then
      resumes as the answer says.
    * The Conductor's guidance comes down the control socket too (`SymphonyElixir.Runner.Steers`):
      each agent turn's prompt opens with the steers that came since the last one, as a turn on the
      Mac does (`SymphonyElixir.Conductor.Steer.guidance/1`), a stepped QA pass's steps included. What no turn
      was left to read is said in a note as the run ends. Work whose code turn ended with one still
      waiting goes back to that step before it is checked or handed off, unless the steer answers a failed
      step that passed since: the walk goes on, and its next agent turn takes the steer.
    * Symphony being out of reach is never the agent's failure (`SymphonyElixir.Runner.RunApiClient` waits
      for it): a turn whose record could not reach it is run again, not counted, and a run it stays away
      for ends `{:interrupted, step_id, why}`, reported as `stopped` with `ended_because`
      `symphony_unreachable`, its work kept for the ticket's next run.
    * Before a step that checks the agent's work runs, the walk settles two things the checks would else meet late:
        * what the push at the handoff would refuse of the branch goes back to the agent, not after minutes of checks: a
          protected path the ticket's grants of this moment do not let it change, a line that looks like a secret (by its
          file and number, never by what it holds), a manifest Symphony does not take. It is the push's own reading
          (`SymphonyElixir.AgentTools.PushContents`), which the push still makes, and the agent settles it as it settles a
          refused push: a protected path it cannot do without, by its question to the Director;
        * the dependencies are installed again when the files an install reads are not what they were as the last
          one ran (`SymphonyElixir.Runner.Prepare.dependency_files/2`), so the checks run on what the branch
          depends on now. Why they did not install goes to the agent.
    * As the checks of an agent's turn start, a base branch that moved is merged into work that is to be pushed, so
      they run on what the push will hold; one that conflicts goes back to the agent then, not after minutes of checks.
    * A heavy step (a build, the tests, the end-to-end tests), of the walk or a tool of the agent's, waits for its
      turn on the host (`SymphonyElixir.Runner.HeavySteps`), recorded as `heavy_step.waiting` and
      `heavy_step.started`; the wait counts against no time limit.
    * Tests that fail at a step that runs more than the change's own (`tests_wider`, say) may fail for a fault the
      base branch has fixed since the run took it in. When it moved, the walk merges it into the branch as GitHub
      holds it now, and the agent gets the failure at once with what the merge brought in, to run the failed test
      first. The steps run again only after its turn.
    * Each commit's builds are made in the background from the next step on (`SymphonyElixir.Runner.CommitBuilds`), so
      the QA pass after the run finds them made.
    * Before the `handoff` step the walk settles the branch: files left uncommitted, or a conflict with
      GitHub's side of the branch, go back to the agent; GitHub's commits that merge cleanly are taken
      in. A base branch that moved during the checks is merged in too, so the pull request does not open in conflict; one that
      conflicts goes to the agent in the same session, with the files named. A head this run's check steps did not
      pass at goes through them again, where a step runs only when the files changed since it passed are ones it
      reads. It then waits until
      Symphony applied every report, the check steps' passes at the head among them, and pushes the
      branch through Symphony's git endpoint: the push is proved from those passes (`SymphonyElixir.RemoteRuns.GitEndpoint`). The agent's handoff turn
      then opens the pull request.

  A QA run's agent drives the products through the runner's `ui_*` tools and ends the pass with
  `qa_verdict` (`SymphonyElixir.Runner.UiSessions`): an agent step it ends without recording how
  passes once a verdict is held. Its `run.finished` carries the pass (`qa`: the verdict, the gaps,
  the evidence ids, whether an app started), and its clone is left as it is: a QA run commits and
  pushes nothing.

  The services a QA run's products name (`app.services`), and the ones the Conductor attached to
  the ticket's runs (`spec.services`), are started by the host agent beside the sandbox before the
  walk (`SymphonyElixir.Runner.AppServices`); a host that could not start them leaves a QA run's
  products that need them an environment fault. An app started in any run brings up the services
  the manifest of the checkout says it needs and that do not run yet (`with_app_services_starter/1`), as a
  test runner does its own; no other service starts in a code run unasked. Any run's agent reads its
  services and starts the one its work needs with the runner's tools (`services`, `start_service`,
  `SymphonyElixir.Runner.RunServices`). A run's services
  are removed once it ends, stopped or not, and each run starts with its own list.

  A turn the provider's usage limit ended, or one whose agent could not reach the model API, ends
  the walk failed, and its `run.finished` carries the limit as the harness read it (`usage_limit`,
  `SymphonyElixir.UsageLimit.to_report/1`).

  The walk ends `{:done, :handed_off}` once the last step passed, `{:failed, step_id, reason}` when a
  step fails with nowhere to go, and reports `run.finished` either way. `stop/1` ends it
  `{:stopped, step_id}` at the step under way, with the workspace as it is: the next run of the
  ticket goes on from there. A stopped walk reports `run.finished` too, with outcome `stopped`, so
  Symphony ends the run's stay on its host (its token, its spec and the slot it held).
  """

  require Logger

  alias SymphonyElixir.{AgentProcesses, PathUnlock}
  alias SymphonyElixir.AgentTools.{PushContents, ToolCrash, WorkspaceState}
  alias SymphonyElixir.ClaudeCode.AppServer
  alias SymphonyElixir.Conductor.Steer
  alias SymphonyElixir.FailureCause
  alias SymphonyElixir.Harnesses.EventStream
  alias SymphonyElixir.MachinePlatform
  alias SymphonyElixir.PhaseSteps
  alias SymphonyElixir.PhaseSteps.{FailedCheck, RemoteSink, Transcript}
  alias SymphonyElixir.PromptBuilder
  alias SymphonyElixir.RemoteRuns.{GitEndpoint, QaProducts, TicketContext}
  alias SymphonyElixir.RepoManifest
  alias SymphonyElixir.Runner.{Answers, AppServices, CommitBuilds, DesktopJobs, Git, HeavySteps, Mcp, MissingRuntimes}
  alias SymphonyElixir.Runner.{KnownFacts, Prepare, QaEvidence, QaSteps, ReportBuffer, RunApiClient, RunServices}
  alias SymphonyElixir.Runner.{PackageCache, PlaywrightBrowser}
  alias SymphonyElixir.Runner.{Runtimes, SavedWork, SessionTranscripts, Steers, TicketFiles}
  alias SymphonyElixir.Runner.{SecretRedaction, TestCommandWrappers, UiSessions, WorkspaceFacts}
  alias SymphonyElixir.StepList.Step
  alias SymphonyElixir.TestRunner.TestCommands
  alias SymphonyElixir.TicketFiles, as: AttachedFiles
  alias SymphonyElixir.ToolNames
  alias SymphonyElixir.UsageLimit
  alias SymphonyElixir.Workspace

  @session_event_kind "session"
  # The most of one message or tool result a run on a host forwards as its activity.
  @activity_text_max 4_000
  @usage_keys ~w(input_tokens uncached_input_tokens cached_input_tokens cache_creation_input_tokens output_tokens total_tokens usage_series)a
  @prepare_step "prepare"
  # The runs that write code, which may look at a web product's pages with the web adapter.
  @coding_kinds ~w(implementation rework)
  @handoff_step "handoff"
  # What a push may not carry (`SymphonyElixir.AgentTools.PushContents`).
  @content_refusals [:protected_paths_changed, :secret_lines_added, :manifest_invalid]
  @protected_paths_words "When it changes protected paths, do the work without changing any of them when there is a way, and drop those " <>
                           "changes. When there is none, ask the Director with your question tool, an option whose `unlocks` names them; " <>
                           "the Director's pick lets the push through. Never leave it only said in the step's summary."
  @push_refusals_max 2
  # How often a run's handoffs take in a base branch that moved, or ask the agent about one that conflicts: a base
  # that moves faster than the steps run is left to GitHub, and a conflict it brings to the watcher's fix run (R14).
  @base_takes_max 2
  @base_merged_signal "base_merged_before_push"
  @base_conflict_signal "base_conflict_before_push"
  # The most of a failed install's output the agent is given.
  @install_output_max 4_000
  # The steps that run tests the change did not write.
  @tests_beyond_the_change ~w(tests_last_failures tests_related tests_wider e2e_tests)
  # The files of a base branch a note about it names.
  @base_files_named_max 30
  # The most files, uncommitted or changed, the agent is named.
  @files_named_max 10
  # Every turn: the agent's shell has no way to push, and a turn that tries spends itself on it.
  @push_words "\n\nCommit your work; never run git push. This run's shell cannot push: Symphony pushes the branch itself at the handoff step."
  @error_max 2_000
  # The most of the guidance no turn read that the run's note carries, under what a note may hold.
  @unread_guidance_max 3_500
  @unread_guidance "The Conductor's guidance came too late in this run, so its agent never read it: "

  @typedoc "How a walk ends."
  @type result ::
          {:done, :handed_off}
          | {:stopped, String.t()}
          | {:failed, String.t(), String.t()}
          | {:interrupted, String.t(), String.t()}

  @doc """
  Prepares and walks `spec` (the run spec as the runner reads it, string keys) and answers how it
  ended. Options: `workspace` (`Prepare.default_workspace/0` by default), `prepare` (sets up the
  workspace: spec, options; `Prepare.run/2` by default), `harness` (a module with
  `start_session/2`, `run_turn/4` and `stop_session/1`, `SymphonyElixir.ClaudeCode.AppServer` by
  default), `agent_processes` (the server tracking the harness's OS processes, which a stop waits
  on, `SymphonyElixir.AgentProcesses` by default, for up to `harness_exit_ms`, 10 seconds by
  default), `session_options` (more options for its sessions), `run_token` (reads the token,
  `t:SymphonyElixir.Runner.Git.run_token/0`: the walk holds no token itself), `desktop_socket`
  (the host agent's desktop socket, `SymphonyElixir.Runner.DesktopJobs.socket_path/1`: when it
  exists, the End-to-end tests step runs the suites that need the desktop as desktop jobs, and the
  agent's `run_e2e_tests` tool some of their tests, `SymphonyElixir.AgentTools.RunEndToEndTests`),
  `agent_socket` (the host agent's socket, `SymphonyElixir.Runner.UiSessions.agent_socket_path/1`,
  which relays a run's UI sessions the sandbox cannot open itself and starts its app services),
  `app_services` (a module with `start/3`, `add/3` and `stop/2`, `SymphonyElixir.Runner.AppServices` by
  default), `ui_sessions_options` (more options for the `UiSessions` of a QA run, or of a coding run
  whose spec carries the web adapter, ahead of the
  walk's own: a test's `open_session` or `app_options`), `commit_builds_options` (more options for
  `SymphonyElixir.Runner.CommitBuilds`, a test's), `run_services` (options for `SymphonyElixir.Runner.RunServices`, the sandbox user's
  `home` among them), `run_command`, `added_runtimes` and `install_runtime` (how a machine step's
  command runs and installs a missing runtime, `SymphonyElixir.Runner.MissingRuntimes.workspace_runner/2`),
  and the runner's processes:
  `report_buffer`, `run_api`, `answers` and `steers`.
  """
  @spec run(map(), keyword()) :: result()
  def run(spec, options) do
    # A walk that crashes is ended here as any other is, its pass closed, before this process ends as it did.
    trapping? = Process.flag(:trap_exit, true)

    try do
      walk(spec, options)
    after
      Process.flag(:trap_exit, trapping?)
    end
  end

  # A run that only saves its ticket's work, for its VM's replace (`SymphonyElixir.RemoteRuns.Dispatcher.save_work/3`):
  # the clone is as the ticket's last run left it, and the save's own report says how it went.
  defp walk(%{"kind" => "save_work"} = spec, options) do
    context = context(spec, options)
    :ok = save_work(context, "passed")
    # Its ticket may have ended, and its sandbox go once this run does: the sessions only it holds go to the ticket.
    :ok = SessionTranscripts.send_earlier(context)
    _seq = ReportBuffer.append("run.finished", %{run_id: context.run_id, outcome: "passed"}, nil, server: context.report_buffer)
    {:done, :handed_off}
  end

  defp walk(spec, options) do
    context = context(spec, options)
    walker = self()
    prepare = Keyword.get(options, :prepare, &Prepare.run/2)

    task =
      Task.async(fn ->
        tell_short_secrets(context)

        with {:ok, steps} <- decode_steps(spec["steps"]),
             {:ok, manifest} <- decode_manifest(spec["manifest"]),
             :ok <- harness_named(spec),
             {:ok, context} <- prepared(prepare.(spec, options), context),
             context = playwright_browser(context, manifest, options),
             :ok <- clear_evidence(context) do
          send(walker, {__MODULE__, :start_head, head(context)})
          :ok = SessionTranscripts.send_earlier(context)
          manifest = driven_manifest(manifest, context.kind, spec)

          context =
            context
            |> Map.merge(%{manifest: manifest, walker: walker, services_asked: services_asked(walker)})
            |> with_installed_files()
            |> with_app_services_starter()
            |> start_services()
            |> start_ui_sessions()
            |> start_commit_builds()
            |> tell_conflict()

          walk_run(context, steps)
        end
      end)

    supervise(task, @prepare_step, context)
  end

  # Before anything the run starts is given a secret: what prints a value this short puts it on the ticket.
  defp tell_short_secrets(%{spec: spec} = context) do
    case SecretRedaction.too_short(RepoManifest.secret_names(spec["manifest"]), Mcp.secret_reader(spec)) do
      [] ->
        :ok

      names ->
        text = "These secrets are too short to be taken out of what this run puts on the ticket, so a file or a message may show their values: #{Enum.join(names, ", ")}"
        RemoteSink.record_event(context, "note", %{text: text}, [])
    end
  end

  # A pass starts with its evidence folder empty, but one that resumes a lost runner's agent session
  # goes on with the files that session wrote. A stepped pass knows itself whether it goes on
  # (`SymphonyElixir.QaAgent.Steps`).
  defp clear_evidence(%{kind: "qa", spec: spec, evidence_folder: folder}) do
    if is_map(spec["resume"]) or get_in(spec, ["qa", "stepped"]) != nil, do: :ok, else: QaEvidence.clear(folder)
  end

  defp clear_evidence(_context), do: :ok

  # The pass ended and what it names is on the ticket, so its folder goes. A pass that can go on (its
  # run stopped, lost, or ended by a usage limit) keeps it, until the ticket's next pass clears it.
  defp remove_evidence(%{kind: "qa", ui_sessions: _ended, evidence_folder: folder} = context) when not is_map_key(context, :usage_limit), do: QaEvidence.remove(folder)
  defp remove_evidence(_context), do: :ok

  # A QA pass drives each client on the platform of its pass.
  defp driven_manifest(manifest, "qa", spec), do: QaSteps.drive_on_pass_platforms(manifest, QaSteps.passes(spec))
  defp driven_manifest(manifest, _kind, _spec), do: manifest

  @doc "Stops the walk running in `walker` (the process that called `run/2`) at the step under way."
  @spec stop(pid()) :: :ok
  def stop(walker) when is_pid(walker) do
    send(walker, {__MODULE__, :stop})
    :ok
  end

  # The walk runs in a task, so a stop ends it wherever it is: in a turn, a command or a wait.
  defp supervise(%Task{ref: ref, pid: walk} = task, step_id, context) do
    receive do
      {__MODULE__, :at_step, id} ->
        supervise(task, id, context)

      {__MODULE__, :start_head, start_head} ->
        supervise(task, step_id, Map.put(context, :start_head, start_head))

      {__MODULE__, :ui_sessions, ui_sessions} ->
        supervise(task, step_id, Map.put(context, :ui_sessions, ui_sessions))

      {__MODULE__, :base_sessions, base_sessions} ->
        supervise(task, step_id, Map.put(context, :base_sessions, base_sessions))

      {__MODULE__, :stepped_qa, stepped} ->
        supervise(task, step_id, Map.put(context, :stepped_qa, stepped))

      {__MODULE__, :usage_limit, usage_limit} ->
        supervise(task, step_id, Map.put(context, :usage_limit, usage_limit))

      # The session the agent is in now, whose file the run's saved work carries (`save_work/1`).
      {__MODULE__, :session_now, session_id} ->
        supervise(task, step_id, %{context | session_id: session_id})

      {__MODULE__, :app_services_asked} ->
        supervise(task, step_id, Map.put(context, :app_services_asked, true))

      {__MODULE__, :stop} ->
        Task.shutdown(task, :brutal_kill)
        _told_on_the_ticket = context |> told_sessions() |> close_passes()
        await_harness_exit(context)
        stop_app_services(context)
        Logger.info("Runner walk of run #{context.run_id} stopped at step #{step_id}")
        report_finished(context, "stopped", nil)
        {:stopped, step_id}

      {^ref, result} ->
        context = close_passes(context)
        remove_evidence(context)
        stop_app_services(context)
        ended = finish(result, context)
        # The walk ends with its answer: both messages of its end, which this process monitors and traps, go with it.
        receive do: ({:DOWN, ^ref, :process, ^walk, _reason} -> :ok)
        receive do: ({:EXIT, ^walk, _reason} -> ended)

      {:DOWN, ^ref, :process, _pid, reason} ->
        context = context |> told_sessions() |> close_passes()
        await_harness_exit(context)
        stop_app_services(context)
        report_finished(context, "failed", "The runner's walk crashed: " <> Exception.format_exit(reason))
        exit(reason)

      # Whoever this process is linked to (the runner) ended, and it ends with it, as it would untrapped.
      {:EXIT, pid, reason} when pid != walk and reason != :normal ->
        exit(reason)
    end
  end

  # Killing the walk closes the harness's pipes; its process group is stopped after
  # (`SymphonyElixir.AgentProcesses`). The stopped run's work is committed once it is gone, so the
  # agent writes nothing after the commit.
  defp await_harness_exit(context) do
    workspace = Path.basename(context.workspace)
    exited = AgentProcesses.await_exit(workspace, server: context.agent_processes, timeout_ms: context.harness_exit_ms)

    with {:error, {:still_running, groups}} <- exited do
      Logger.warning("Runner walk of run #{context.run_id} stopped while its agent process groups still ran pgids=#{inspect(groups)}")
    end
  end

  # A step that failed while Symphony was out of reach met that, not a fault of its own: the run is
  # interrupted, and its next run goes on from here.
  defp finish({:failed, step_id, reason}, context) do
    if symphony_away?(context) do
      why = unreachable_words() <> " What the #{step_id} step ended on meanwhile: #{reason}"
      report_finished(context, "interrupted", why)
      {:interrupted, step_id, why}
    else
      report_finished(context, "failed", reason)
      {:failed, step_id, reason}
    end
  end

  defp finish({:interrupted, _step_id, why} = result, context) do
    report_finished(context, "interrupted", why)
    result
  end

  defp finish({:done, :handed_off} = result, context) do
    report_finished(context, "passed", nil)
    result
  end

  defp unreachable_words do
    minutes = div(RunApiClient.unreachable_wait_ms(), 60_000)
    "The run's host could not reach Symphony for more than #{minutes} minutes, so the run was interrupted. The agent did not fail: its work is kept, and the ticket's next run goes on from it."
  end

  defp symphony_away?(context), do: RunApiClient.away?(context.run_api)

  # A run ends once: its clone is left as the outcome asks (`WorkspaceFacts`), and `run.finished`
  # carries the facts Symphony decides from. A run whose end is already reported reports nothing more.
  defp report_finished(context, outcome, error) do
    if ReportBuffer.reported?("run.finished", context.report_buffer) do
      :ok
    else
      note_unread_guidance(context)
      facts = end_facts(context, outcome)
      save_work(context, outcome)
      :ok = SessionTranscripts.send_own(context)

      payload =
        %{run_id: context.run_id, error: error && SecretRedaction.first_characters(error, @error_max), usage_limit: Map.get(context, :usage_limit)}
        |> Map.merge(outcome_facts(outcome))
        |> Map.merge(facts)

      _seq = ReportBuffer.append("run.finished", Map.reject(payload, fn {_key, value} -> is_nil(value) end), nil, server: context.report_buffer)
      :ok
    end
  end

  # The host acknowledged guidance as it came; what no turn was left to read is said on the ticket.
  defp note_unread_guidance(context) do
    with [_ | _] = steers <- take_steers(context) do
      guidance = steers |> Enum.map_join("\n\n", & &1.text) |> SecretRedaction.first_characters(@unread_guidance_max)
      RemoteSink.record_event(context, "note", %{text: @unread_guidance <> guidance}, [])
    end

    :ok
  end

  # An interrupted run stopped where it was, as one a person stops; why it did tells the two apart.
  defp outcome_facts("interrupted"), do: %{outcome: "stopped", ended_because: "symphony_unreachable"}
  defp outcome_facts(outcome), do: %{outcome: outcome}

  # A ticket's run saves its work once its clone is left as its outcome asks, before its end is reported, so
  # a VM that is replaced loses none of it (`SavedWork`). A QA run changes nothing to save, and a pull
  # request's run has no ticket to go on. A save Symphony was out of reach for waits for it to come back,
  # as the run's end does after it (`SymphonyElixir.Runner`): the clone holds the work meanwhile. A run
  # a person or its host stopped waits for nothing.
  defp save_work(%{kind: kind, spec: %{"subject" => %{"type" => "ticket"}}} = context, outcome) when kind != "qa" do
    waited = if outcome == "interrupted", do: await_symphony(context)
    stopped? = outcome == "stopped" or waited == :stopped
    saved = save_clone(context, if(stopped?, do: 0))
    lost? = match?({"work.save_failed", _why}, saved) and not stopped? and symphony_away?(context)

    {type, payload} = if lost? and await_symphony(context) == :back, do: save_clone(context, nil), else: saved

    _seq = ReportBuffer.append(type, Map.reject(payload, fn {_key, value} -> is_nil(value) end), nil, server: context.report_buffer)
    :ok
  end

  defp save_work(_context, _outcome), do: :ok

  defp save_clone(context, wait_ms) do
    clone = %{workspace: context.workspace, branch: context.branch, base: context.base_branch, session_id: Map.get(context, :session_id)}
    upload = Map.get(context, :save_upload) || fn name, path, sha256 -> RunApiClient.put_saved_work(name, path, sha256, context.run_api, wait_ms) end

    case SavedWork.save(clone, upload) do
      {:ok, saved} -> {"work.saved", Map.put(saved, :run_id, context.run_id)}
      {:error, why} -> {"work.save_failed", %{run_id: context.run_id, error: SecretRedaction.first_characters(why, @error_max)}}
    end
  end

  # For as long as Symphony is out of reach; a stop of the run ends the wait.
  defp await_symphony(context) do
    {waiting, monitor} = spawn_monitor(fn -> RunApiClient.await_reachable(context.run_api, :infinity) end)

    receive do
      {:DOWN, ^monitor, :process, ^waiting, _reason} ->
        :back

      {__MODULE__, :stop} ->
        Process.demonitor(monitor, [:flush])
        Process.exit(waiting, :kill)
        :stopped
    end
  end

  # A QA run's clone is left as it is (it commits and pushes nothing), and its end carries the pass;
  # any other run's clone is saved as its outcome asks (`WorkspaceFacts`).
  defp end_facts(%{kind: "qa"} = context, _outcome), do: %{head: head(context), qa: qa_facts(context)}

  # An interrupted run pushes nothing: it goes on from its clone, or from its saved work.
  defp end_facts(context, "interrupted"), do: end_facts(context, "stopped")

  defp end_facts(context, outcome) do
    clone = Map.take(context, [:workspace, :branch, :base_branch, :run_token])
    workspace = WorkspaceFacts.leave(clone, outcome, Map.get(context, :start_head))
    %{head: Map.get(workspace, :head), workspace: workspace}
  end

  # A stepped pass's end rides with the pass (`SymphonyElixir.RemoteRuns.SteppedQa.result/1`).
  defp qa_facts(%{qa_pass: %{} = pass, stepped_qa: stepped}), do: Map.put(pass, :stepped, stepped)
  defp qa_facts(context), do: Map.get(context, :qa_pass)

  # A QA run whose spec carries a stepped pass walks Symphony's QA steps (`QaSteps`); any other run
  # walks the spec's step list.
  defp walk_run(%{kind: "qa", spec: %{"qa" => %{"stepped" => _stepped}}} = context, _steps), do: QaSteps.walk(context)
  defp walk_run(context, steps), do: walk_from(steps, entry(steps, context), context)

  # A QA pass's sessions close before its end is reported, whatever ended it (its result, a stop, a
  # crash): every app they started is stopped and the host asked whether it is gone, each app
  # environment's process groups killed, before `run.finished` is sent and before the runner exits. What
  # the pass came to is read after, so an app that may still run is told with it. This process alone
  # closes it, so a stop that comes meanwhile waits for its end. The base's the stepped pass closes itself,
  # and says so (`{Walk, :base_sessions, nil}`), unless it was ended before it could.
  defp close_passes(context) do
    base = if pid = context[:base_sessions], do: Task.async(fn -> UiSessions.close(pid, QaSteps.base_pass(context)) end)
    qa_pass = if pid = context[:ui_sessions], do: UiSessions.close(pid, pass_end(context))
    if base, do: end_task(base)
    remove_private_files(context)
    Map.put(context, :qa_pass, qa_pass)
  end

  # What no pass that goes on reads: the base's pictures, and what the apps printed, which may hold their secrets.
  defp remove_private_files(%{kind: "qa"} = context) do
    QaSteps.remove_base_evidence(context)
    QaEvidence.remove_logs(context.evidence_folder)
  end

  # A coding run's pictures are on the ticket, and no later run reads them: its folder goes at any end.
  defp remove_private_files(%{kind: kind, coding_evidence_folder: folder}) when kind in @coding_kinds, do: QaEvidence.remove(folder)
  defp remove_private_files(_context), do: :ok

  defp end_task(%Task{pid: pid} = task) do
    Task.await(task, :infinity)
    receive do: ({:EXIT, ^pid, _reason} -> :ok)
  end

  # What the pass's sessions are ended with, by themselves and by their closer.
  defp pass_end(context) do
    Keyword.take(context.ui_sessions_options, [:end_pass, :close_waits_ms]) ++
      [
        agent_socket: context.agent_socket,
        pass_id: context.run_id,
        keep_evidence: &RemoteSink.keep_ui_evidence(context, &1)
      ]
  end

  # A task ended as it started sessions left their pids in this process's mailbox.
  defp told_sessions(context) do
    receive do
      {__MODULE__, kind, sessions} when kind in [:ui_sessions, :base_sessions] -> context |> Map.put(kind, sessions) |> told_sessions()
    after
      0 -> context
    end
  end

  defp decode_steps(encoded) when is_list(encoded) do
    Enum.reduce_while(encoded, {:ok, []}, fn step, {:ok, steps} ->
      case Step.decode(step) do
        {:ok, decoded} -> {:cont, {:ok, steps ++ [decoded]}}
        {:error, reason} -> {:halt, {:failed, @prepare_step, "The spec's step list could not be read: #{FailureCause.describe(reason)}"}}
      end
    end)
  end

  defp decode_steps(_none), do: {:failed, @prepare_step, "The spec carries no step list."}

  defp decode_manifest(document) do
    case RepoManifest.from_document(document || %{}) do
      {:ok, manifest} -> {:ok, manifest}
      {:error, {:invalid, problems}} -> {:failed, @prepare_step, "The spec's manifest could not be read: #{Enum.join(problems, "; ")}"}
    end
  end

  # The runner starts Claude Code: a spec whose `agent` names another harness cannot run here.
  defp harness_named(spec) do
    case get_in(spec, ["agent", "harness"]) do
      harness when harness in [nil, "claude"] -> :ok
      harness -> {:failed, @prepare_step, "The runner runs Claude Code only, and the run's agent is #{harness}: set runs.#{spec["kind"]}.harness to claude."}
    end
  end

  # A coding run on a web product runs the repository's Playwright tests with the web adapter's headless
  # Chromium, which its host fetched (the spec's `browser_adapter`), or the ones its repository's Playwright
  # versions need, downloaded: once the dependencies are installed, every later command is pointed at them, the
  # agent is told what they serve, and the test entries they cannot serve are left to CI, each with a note. Option
  # `playwright_browser`: `PlaywrightBrowser.check/4`'s options, a test's.
  defp playwright_browser(%{spec: %{"browser_adapter" => %{} = adapter}} = context, manifest, options) do
    opts = Keyword.merge([downloads: browser_downloads(context, manifest)], Keyword.get(options, :playwright_browser, []))
    check = PlaywrightBrowser.check(adapter, manifest, context.workspace, opts)
    :ok = PlaywrightBrowser.apply(check)
    for note <- PlaywrightBrowser.notes(check), do: RemoteSink.record_event(context, "note", %{text: note}, [])
    %{context | prompt: context.prompt <> PlaywrightBrowser.words(check)} |> Map.put(:playwright_browser, check)
  end

  defp playwright_browser(context, _manifest, _options), do: context

  # A run whose egress names Playwright's download site may download the browsers its repository's
  # Playwright versions need, through its host's package cache.
  defp browser_downloads(%{spec: spec, workspace: workspace}, %RepoManifest{toolchains: toolchains}) do
    if PlaywrightBrowser.download_site() in List.wrap(spec["egress"]) do
      %{
        folder: Prepare.beside_workspace(workspace, "playwright-browsers"),
        cache: PackageCache.source_address("playwright"),
        run: Prepare.command_runner(List.first(toolchains))
      }
    end
  end

  defp prepared(:ok, context), do: {:ok, context}

  # The dependencies that don't install may be the ticket's own to fix (a lockfile its branch left behind),
  # which only the agent can: a coding run goes on and tells it. A QA run changes nothing, so it ends.
  defp prepared({:error, step, output}, %{kind: kind} = context) when kind != "qa" and step in ["install", "prepare"] do
    _seq = ReportBuffer.append("run.prepared", %{run_id: context.run_id}, nil, server: context.report_buffer)
    {:ok, %{context | prompt: context.prompt <> install_failed_words(output)}}
  end

  defp prepared({:error, step, output}, _context), do: {:failed, step, output}

  defp install_failed_words(output),
    do:
      "\n\nInstalling the repository's dependencies failed before this run's first step, so they may be missing. When the branch is " <>
        "what is wrong (a lockfile that does not match its manifest, say), fix it; then run the repository's own install command " <>
        "until it passes, and commit what it changes. The end of its output:\n#{SecretRedaction.last_characters(output, @install_output_max)}"

  defp context(spec, options) do
    workspace = Keyword.get(options, :workspace) || Prepare.default_workspace()
    report_buffer = Keyword.get(options, :report_buffer, ReportBuffer)
    # A machine step's command gets a missing runtime of the allow list installed, as the agent's
    # run_tests does (`SymphonyElixir.Runner.MissingRuntimes`).
    {run_command, _attempts} =
      MissingRuntimes.workspace_runner(Prepare.toolchain(spec["manifest"]),
        workspace: workspace,
        run_command: Keyword.get(options, :run_command, &Workspace.run_step_command/5),
        added_runtimes: Keyword.get(options, :added_runtimes, &Runtimes.added/0),
        install: Keyword.get(options, :install_runtime),
        agent_socket: Keyword.get(options, :agent_socket),
        report_buffer: report_buffer
      )

    ticket = spec["ticket"] || %{}
    evidence_folder = QaEvidence.folder(workspace, ticket["issue_id"])
    ticket_files_folder = TicketFiles.folder(workspace, ticket["issue_id"])

    %{
      repo_key: ticket["repo_key"],
      issue_id: ticket["issue_id"],
      identifier: ticket["identifier"],
      run_id: spec["run_id"],
      kind: spec["kind"],
      workspace: workspace,
      base_branch: get_in(spec, ["repo", "base_branch"]) || "main",
      branch: get_in(spec, ["repo", "branch"]),
      manifest: nil,
      host: MachinePlatform.current(),
      sink: RemoteSink,
      # The id of the agent's harness, which spells Symphony's tools in what a machine step tells it to do next.
      harness_id: Mcp.agent_harness(spec),
      ticket_context: TicketContext.decode(spec["context"]),
      command_runner: &run_command.(&1, workspace, &2, &3),
      answer_dir: ReportBuffer.directory(report_buffer),
      report_buffer: report_buffer,
      run_api: Keyword.get(options, :run_api, RunApiClient),
      answers: Keyword.get(options, :answers, Answers),
      # What each machine step that went back to the agent failed on (`back_to_agent/5`), by its id.
      failed_inputs: %{},
      steers: Keyword.get(options, :steers, Steers),
      harness: Keyword.get(options, :harness, AppServer),
      agent_processes: Keyword.get(options, :agent_processes, AgentProcesses),
      harness_exit_ms: Keyword.get(options, :harness_exit_ms, 10_000),
      session_options: Keyword.get(options, :session_options, []),
      run_token: Keyword.get(options, :run_token, &Git.run_token_from_environment/0),
      evidence_folder: evidence_folder,
      coding_evidence_folder: QaEvidence.coding_folder(workspace, ticket["issue_id"]),
      ticket_files_folder: ticket_files_folder,
      prompt: spec |> prompt(evidence_folder) |> AttachedFiles.fill_marker(ticket_files_folder),
      path_unlocks: path_unlocks(spec["path_unlocks"]),
      session_id: get_in(spec, ["session", "resume_id"]),
      e2e_tests_opts: e2e_tests_opts(Keyword.get(options, :desktop_socket)),
      agent_socket: Keyword.get(options, :agent_socket),
      ui_sessions_options: Keyword.get(options, :ui_sessions_options, []),
      commit_builds_options: Keyword.get(options, :commit_builds_options, []),
      app_services: Keyword.get(options, :app_services, AppServices),
      run_services: Keyword.put(Keyword.get(options, :run_services, []), :report_buffer, report_buffer),
      save_upload: Keyword.get(options, :save_upload),
      prepare_options: Keyword.put(options, :report_buffer, report_buffer),
      pr_conflict: spec["pr_conflict"],
      spec: spec
    }
    |> Map.merge(FailedCheck.host_context(spec["ci_failure"]))
    |> then(&Map.put(&1, :heavy_steps, heavy_steps(&1, fn _notice -> :ok end)))
  end

  # How a heavy step of the run waits for its turn on the host (`HeavySteps`): the wait is told on the ticket, and
  # `on_wait` hears it too.
  defp heavy_steps(context, on_wait), do: &HeavySteps.run(&1, heavy_asker(context, on_wait), &2)

  defp heavy_asker(context, on_wait) do
    %{
      agent_socket: context.agent_socket,
      ticket: context.identifier,
      on_wait: fn notice ->
        on_wait.(notice)
        tell_heavy_step(notice, context)
      end
    }
  end

  defp tell_heavy_step({:waiting, name, waiting_for}, context),
    do: ReportBuffer.append("heavy_step.waiting", %{name: name, waiting_for: waiting_for}, nil, server: context.report_buffer)

  defp tell_heavy_step({:started, name, waited_ms}, context),
    do: ReportBuffer.append("heavy_step.started", %{name: name, waited_ms: waited_ms}, nil, server: context.report_buffer)

  defp tell_heavy_step({:started, name, waited_ms, without_turn}, context),
    do: ReportBuffer.append("heavy_step.started", %{name: name, waited_ms: waited_ms, without_turn: without_turn}, nil, server: context.report_buffer)

  # A wait inside an agent's turn is not the turn's time: `reader` reads the turn.
  defp hold_turn_clock(reader, run_id) do
    fn
      {:waiting, _name, _waiting_for} -> EventStream.hold_clock(reader, run_id)
      {:started, _name, _waited_ms} -> EventStream.release_clock(reader, run_id)
      {:started, _name, _waited_ms, _without_turn} -> EventStream.release_clock(reader, run_id)
    end
  end

  # A QA pass's prompt names its evidence folder and its tools by markers: the folder, and each tool
  # as the run's harness calls it.
  defp prompt(%{"kind" => "qa", "prompt" => prompt} = spec, evidence_folder) when is_binary(prompt),
    do: prompt |> QaEvidence.fill_prompt(evidence_folder) |> ToolNames.fill_markers(Mcp.agent_harness(spec))

  defp prompt(spec, _evidence_folder), do: spec["prompt"] || ""

  # A QA run's agent drives the product's UI through the `ui_*` tools, which the runner answers
  # itself: one pass of UI sessions for the whole walk, its evidence kept as it comes. The walker is
  # told of them, and closes them, every app they started stopped, before the walk reports its end
  # (`close_passes/1`).
  defp start_ui_sessions(%{kind: "qa", services_faults: services_faults, service_env: service_env, walker: walker} = context) do
    context = Map.put(context, :heavy_asker, heavy_asker(context, hold_turn_clock(self(), context.run_id)))

    {:ok, ui_sessions} =
      UiSessions.start(
        context.ui_sessions_options ++
          [
            owner: walker,
            announce: &send(walker, {__MODULE__, :ui_sessions, &1}),
            manifest: context.manifest,
            host: context.host,
            subjects: QaSteps.subjects(QaSteps.passes(context.spec)),
            workspace: context.workspace,
            evidence_directory: context.evidence_folder,
            adapters: List.wrap(context.spec["adapters"]),
            secrets: Mcp.secret_reader(context.spec),
            toolchain: Prepare.toolchain(context.spec["manifest"]),
            services_faults: services_faults,
            service_env: service_env,
            start_services: context.start_app_services,
            heavy_asker: context.heavy_asker,
            on_crash: &ToolCrash.record(context, &1, &2, &3)
          ] ++ pass_end(context)
      )

    Map.put(context, :ui_sessions, ui_sessions)
  end

  # A coding run of a web product looks at its pages with the same tools: one set of UI sessions for
  # the whole walk, which drives the manifest's web products alone, named. Nothing starts before the
  # agent's first ask: its services then (`with_app_services_starter/1`), and the app, built from the workspace
  # as it is and built again once it changed. What its tools could not start is the agent's to fix,
  # never the host's fault: its end reports no pass.
  defp start_ui_sessions(%{kind: kind, walker: walker} = context) when kind in @coding_kinds do
    case coding_subjects(context) do
      [] -> context
      subjects -> start_coding_ui_sessions(context, walker, subjects)
    end
  end

  defp start_ui_sessions(context), do: context

  defp start_coding_ui_sessions(context, walker, subjects) do
    context = Map.put(context, :heavy_asker, heavy_asker(context, hold_turn_clock(self(), context.run_id)))
    folder = context.coding_evidence_folder
    QaEvidence.clear(folder)

    {:ok, ui_sessions} =
      UiSessions.start(
        context.ui_sessions_options ++
          [
            owner: walker,
            announce: &send(walker, {__MODULE__, :ui_sessions, &1}),
            manifest: context.manifest,
            host: context.host,
            subjects: subjects,
            workspace: context.workspace,
            evidence_directory: folder,
            adapters: List.wrap(context.spec["adapters"]),
            secrets: Mcp.secret_reader(context.spec),
            toolchain: Prepare.toolchain(context.spec["manifest"]),
            head_tree: &WorkspaceState.tree/1,
            rebuild_on_change: true,
            read_software: &read_software(context, &1),
            verdict: false,
            start_services: context.start_app_services,
            heavy_asker: context.heavy_asker,
            on_crash: &ToolCrash.record(context, &1, &2, &3)
          ] ++ pass_end(context)
      )

    Map.put(context, :ui_sessions, ui_sessions)
  end

  # The apps of a coding run as its workspace's manifest says them now, under the rules of the run's
  # own (`RepoManifest.with_software_of/2`). A manifest the agent broke is its tools' answer, to fix.
  @manifest_path ".symphony/manifest.yml"
  defp read_software(context, workspace) do
    with {:ok, yaml} <- File.read(Path.join(workspace, @manifest_path)),
         {:ok, branch} <- RepoManifest.parse(yaml),
         {:ok, manifest} <- RepoManifest.with_software_of(context.manifest, branch) do
      manifest = RepoManifest.for_platform(manifest, context.host)
      {:ok, %{manifest: manifest, subjects: manifest |> QaProducts.web_products() |> Enum.map(& &1.name)}}
    else
      {:error, {:invalid, problems}} -> {:error, "#{@manifest_path} of the workspace is not a manifest Symphony takes: #{Enum.join(problems, "; ")}"}
      {:error, _no_manifest} -> :unchanged
    end
  end

  # The web products a coding run's spec carries the web adapter for, by name: never none, which
  # the UI sessions would read as every product.
  defp coding_subjects(context) do
    if Enum.any?(List.wrap(context.spec["adapters"]), &(&1["name"] == QaProducts.web_adapter())),
      do: context.manifest |> QaProducts.web_products() |> Enum.map(& &1.name),
      else: []
  end

  # What an app needs starts as the app does: the services the manifest it is started from says, beside those
  # already running. The walker is told first, so the run's end removes them.
  defp with_app_services_starter(context) do
    options = Keyword.merge([on_asked: context.services_asked, app_services: context.app_services], context.run_services)
    Map.put(context, :start_app_services, &RunServices.start_for_app(context.agent_socket, context.run_id, &1, &2, options))
  end

  # A run that writes code has each commit's builds made while it goes on, for the QA pass after it.
  defp start_commit_builds(%{kind: "qa"} = context), do: context

  defp start_commit_builds(context) do
    options = [
      workspace: context.workspace,
      base_branch: context.base_branch,
      manifest: context.manifest,
      host: context.host,
      log_directory: QaEvidence.log_folder(context.evidence_folder),
      app_options: [secrets: Mcp.secret_reader(context.spec), toolchain: Prepare.toolchain(context.spec["manifest"])],
      in_turn: &context.heavy_steps.("build of a commit", &1)
    ]

    case CommitBuilds.start_link(options ++ context.commit_builds_options) do
      {:ok, commit_builds} -> Map.put(context, :commit_builds, commit_builds)
      :ignore -> context
    end
  end

  # The services of the products a QA run's passes drive and of what they connect to (all of the
  # manifest's when the spec names no pass), and the ones attached to the ticket's runs, are started before
  # the walk; a code run with none attached starts with none. Either way the run's list of
  # services is its own, never an earlier run's. The connection variables of the ones that started
  # go to a QA run's UI sessions, so every command of a product's app gets them.
  defp start_services(context) do
    declared = if context.kind == "qa", do: AppServices.needed(context.manifest, QaSteps.subjects(QaSteps.passes(context.spec))), else: []
    attached = Enum.reject(RunServices.attached(context.spec), fn service -> Enum.any?(declared, &(&1.name == service.name)) end)
    wanted = Enum.map(declared, &%{service: &1, by: "manifest"}) ++ Enum.map(attached, &%{service: &1, by: "conductor"})
    options = [on_asked: context.services_asked, app_services: context.app_services]
    {running, faults} = RunServices.start_before_walk(context.agent_socket, context.run_id, wanted, options)
    Enum.each(faults, &tell_unstarted_service(&1, context))
    RunServices.provisioned(running, context.run_services)
    Map.merge(context, %{services_faults: faults, service_env: RunServices.variables(running)})
  end

  # Tells the walker a service was asked of the host, so the run's end removes what started.
  defp services_asked(walker), do: fn -> send(walker, {__MODULE__, :app_services_asked}) end

  # The run goes on without it: what needs it says so when it is asked for, and the ticket says why now.
  defp tell_unstarted_service({name, why}, context) do
    Logger.warning("Runner walk of run #{context.run_id} could not start its service #{name}: #{why}")
    RemoteSink.record_event(context, "note", %{text: "The service #{name} did not start for this run, which goes on without it: #{why}"}, [])
  end

  defp stop_app_services(%{app_services_asked: true} = context) do
    with {:error, detail} <- context.app_services.stop(context.agent_socket, context.run_id) do
      Logger.warning("Runner walk of run #{context.run_id} could not remove its app services: #{detail}")
    end
  end

  defp stop_app_services(_context), do: :ok

  # On a macOS host the agent serves the desktop socket, and the end-to-end suites that need the
  # desktop run as its desktop jobs.
  defp e2e_tests_opts(socket) when is_binary(socket) do
    if File.exists?(socket) do
      [desktop_jobs: &DesktopJobs.run(socket, &1, &2, &3)]
    else
      []
    end
  end

  defp e2e_tests_opts(nil), do: []

  # The step the spec resumes at with its question's answer (`spec.resume`, read by Symphony at
  # dispatch), else where the ticket's last run stopped, else the first step after `prepare`.
  defp entry(steps, %{spec: %{"resume" => %{"entry_step" => step_id} = resume}} = context) do
    case Enum.find(steps, &(&1.id == step_id)) do
      nil ->
        stopped_at(steps, context)

      step ->
        answers = resumed_answers(resume)
        :ok = Answers.took(answers, context.answers)
        record_taken(context, answers)
        {:resume, step, answers, List.wrap(resume["awaiting"]), Map.get(resume, "session_id")}
    end
  end

  defp entry(steps, context), do: stopped_at(steps, context)

  # The answers a spec resumes with, oldest first; a spec from before it carried them all has the one.
  defp resumed_answers(%{"answers" => [_ | _] = answers}), do: answers
  defp resumed_answers(resume), do: [Map.get(resume, "answer") || %{}]

  defp stopped_at(steps, context) do
    case PhaseSteps.restart_point(steps, context) do
      %{step: step, carry: carry, session_id: session_id, mid_step: mid_step?} ->
        notes = %{restarted: if(mid_step?, do: :mid_step, else: :between_steps)}
        {step, carry, notes, session_id}

      nil ->
        {Enum.find(steps, &(&1.id != @prepare_step)), nil, %{}, nil}
    end
  end

  defp walk_from(_steps, {nil, _carry, _notes, _session_id}, _context), do: {:done, :handed_off}

  # The questions were asked by a run that is gone: once the ones still open are answered too, the
  # step goes on as the answers say, in the session of the run that asked them, and nothing is
  # asked again.
  defp walk_from(steps, {:resume, step, answers, awaiting, session_id}, context) do
    context = if is_binary(session_id), do: %{context | session_id: session_id}, else: context

    # The spec's answers stand as they are now too: one taken back since is waited on again.
    with_answers(
      step,
      awaiting,
      context,
      fn answers, context ->
        if PhaseSteps.machine?(step),
          do: resume_machine(steps, step, List.last(answers), record_pending(context)),
          else: walk(steps, step, nil, %{resume: resume_note(step, answers)}, context)
      end,
      answers
    )
  end

  defp walk_from(steps, {step, carry, notes, session_id}, context) do
    context = if session_id, do: %{context | session_id: session_id}, else: context
    walk(steps, step, carry, notes, context)
  end

  defp walk(steps, step, carry, notes, context) do
    at_step(context, step.id)

    cond do
      code_step = step_guidance_waits_for(steps, step, context) -> walk(steps, code_step, carry, %{}, context)
      checks_work?(steps, step, context) -> check_work(steps, step, context)
      PhaseSteps.machine?(step) -> walk_machine(steps, step, context)
      true -> walk_agent(steps, step, carry, notes, context)
    end
  end

  # Guidance that came while the code was written, or while the checks ran, may change what is asked: the
  # step that writes the code takes it before its work is checked or handed off, where no turn that could
  # follow it is left. Guidance on a failed step that passed since asks for a fix the work has, so it holds
  # nothing: the walk's next agent turn, at the latest the handoff's, reads it and may still send the work back.
  defp step_guidance_waits_for(steps, %{id: id} = step, context) do
    settles? = id == @handoff_step or match?(%{id: ^id}, first_check_step(steps))

    with true <- settles? and Enum.any?(Steers.waiting(context.steers), &(not answers_passed_step?(&1, context))),
         {:ok, %{mode: mode} = code_step} when mode != "machine" <- PhaseSteps.next(steps, step, :failed) do
      code_step
    else
      _none -> nil
    end
  end

  defp answers_passed_step?(%{failed_step: step_id}, context), do: last_end(step_id, context).payload[:outcome] in ["passed", "skipped"]

  # A machine step that goes back, when it fails, to an agent step before it. A QA run pushes no work of its own.
  defp checks_work?(_steps, _step, %{kind: "qa"}), do: false

  defp checks_work?(steps, %{on_fail: on_fail} = step, _context),
    do: PhaseSteps.machine?(step) and steps |> Enum.take_while(&(&1.id != step.id)) |> Enum.any?(&(&1.id == on_fail))

  defp check_work(steps, step, context) do
    case take_base_before_checks(steps, step, context) do
      :ok -> check_contents(steps, step, context)
      {:base_conflict, conflict} -> ask_about_base_conflict(steps, step, conflict, took_base(context))
    end
  end

  # The base branch may have moved while the agent worked. Merged in now, the checks run once, on what the push will
  # hold; the handoff takes in only what came during them. Merges here do not count as the handoff's (`takes_base?/2`):
  # each follows an agent's turn. Dependencies the merge changed are installed as the agent's own are.
  defp take_base_before_checks(steps, %{id: id} = step, context) do
    with %{id: ^id} <- first_check_step(steps),
         {:ok, _output} <- fetch(context),
         {:base_taken, merge} <- take_base_branch(context) do
      text = "#{merge.branch} had moved since this run took it in, so Symphony merged it into #{context.branch} before its checks."
      note_base(@base_merged_signal, text, merge, step, context)
      :ok
    else
      {:base_conflict, _conflict} = conflict -> conflict
      _not_first_or_nothing_to_take -> :ok
    end
  end

  defp check_contents(steps, step, context) do
    case refused_contents(context) do
      {nil, context} ->
        case install_changed_dependencies(context) do
          {context, ""} -> walk_machine(steps, step, context)
          {context, failure} -> hold_step(steps, step, String.trim(failure), context)
        end

      {refusal, context} ->
        push_would_be_refused(steps, step, refusal, context)
    end
  end

  # The step waits until the agent has settled what its work has.
  defp hold_step(steps, step, output, context) do
    {:ok, back} = PhaseSteps.next(steps, step, :failed)
    walk(steps, back, %{step: step, output: output, held: true}, %{}, context)
  end

  # What the push would refuse of the branch as it is committed now, nil for nothing. The push reads the
  # ticket's grants as it is made, so a branch that changes a protected path is judged by the grants of
  # this moment; one that changes none needs no grant, and Symphony is not asked.
  defp refused_contents(context) do
    case verify_contents(context, []) do
      {:protected_paths_changed, _files} ->
        context = live_grants(context)
        {verify_contents(context, PathUnlock.paths(context.path_unlocks)), context}

      refusal ->
        {refusal, context}
    end
  end

  # A branch git cannot compare is left to the push.
  defp verify_contents(%{workspace: workspace} = context, unlocked_paths) do
    branch = %{
      base: "refs/remotes/origin/#{context.base_branch}",
      head: "HEAD",
      pushed: pushed_head(context),
      unlocked_paths: unlocked_paths
    }

    case PushContents.verify(&Git.run(&1, workspace, nil), branch) do
      {:error, {kind, _found} = refusal} when kind in @content_refusals -> refusal
      _accepted_or_not_compared -> nil
    end
  end

  # The branch's copy on GitHub, as the workspace last fetched it.
  defp pushed_head(context) do
    case Git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{context.branch}"], context.workspace, nil) do
      {:ok, sha} -> String.trim(sha)
      {:error, _not_pushed} -> nil
    end
  end

  # It counts as the refusal the push would have been. Files left uncommitted are named with it: the agent may have
  # taken out what is refused and not committed that.
  defp push_would_be_refused(steps, step, refusal, context) do
    refused = PushContents.refusal(refusal)

    output =
      case committed(context) do
        :ok -> refused
        {:refused, uncommitted} -> "#{refused}\n#{uncommitted}"
      end

    case count_push_refusal(output, context) do
      {:ok, context} ->
        text = "#{context.branch} can't be pushed as it is: #{PushContents.reason(refusal)}. This run's agent settles that before the checks run."
        RemoteSink.record_event(context, "note", %{text: SecretRedaction.first_characters(text, @activity_text_max)}, [])
        hold_step(steps, step, would_be_refused_words(refusal, output), context)

      :spent ->
        {:failed, step.id, "The branch could not be pushed: #{output}"}
    end
  end

  defp would_be_refused_words(refusal, output),
    do: "Symphony's push of the branch to GitHub would be refused: #{output}\n" <> settling_words(refusal)

  defp settling_words({:protected_paths_changed, _files}),
    do: "Change the branch so the push is accepted, with a new commit (never rewrite the branch's history). " <> @protected_paths_words

  defp settling_words({:secret_lines_added, _secret_lines}),
    do:
      "Take what looks like a secret out with a new commit (never rewrite the branch's history). In a test, a value that " <>
        "does not have the shape of a real key serves as well."

  defp settling_words({:manifest_invalid, _problems}),
    do: "Fix the manifest with a new commit (never rewrite the branch's history)."

  defp walk_machine(steps, step, context) do
    # The test steps run without the Playwright tests the run's browser cannot serve (`PlaywrightBrowser`).
    browser = context[:playwright_browser] && PlaywrightBrowser.refresh()

    machine_context =
      Map.merge(context, %{
        changes: PhaseSteps.changes(context),
        conflicted_files: conflicted_files(context),
        on_step: &machine_notice(context, &1),
        failure_ends_run?: &failure_ends_run?(&1, context),
        start_test_services: &start_test_services(context, &1, &2, &3),
        manifest: PlaywrightBrowser.without_left_to_ci(context.manifest, browser)
      })

    case PhaseSteps.run_machine_steps(steps, step, machine_context) do
      {:turn, next_step, carry} ->
        # What a step read while Symphony was out of reach past its wait is no answer to send an agent back with.
        if symphony_away?(context),
          do: {:interrupted, step.id, unreachable_words()},
          else: after_machine_steps(steps, next_step, carry, context)

      {:paused, paused, question_id} ->
        with_answers(paused, [question_id], context, &resume_machine(steps, paused, hd(&1), record_pending(&2)))

      {:end, nil} ->
        {:done, :handed_off}

      {:end, %{step: failed, output: output}} ->
        {:failed, failed.id, PhaseSteps.failure_reason(output)}
    end
  end

  # The files that conflicted in the merge a CI Fix run was sent to make, read from the merges on its branch since
  # the head the conflict was found on. Another kind's run tests its change as ever, whatever conflict is open.
  defp conflicted_files(%{kind: "ci_fix", pr_conflict: %{"head_sha" => head}, workspace: workspace}), do: Git.conflicted_files(workspace, head)
  defp conflicted_files(_context), do: nil

  # With the options the `start_service` tool of the run's agent has (`Mcp.session_options/3`).
  defp start_test_services(context, runner, files, timeout_ms) do
    own = [manifest: context.manifest, workspace: context.workspace, on_asked: context.services_asked]
    options = Keyword.merge(own, context.run_services)
    RunServices.start_for_tests(context.agent_socket, context.run_id, runner, files, timeout_ms, options)
  end

  defp after_machine_steps(steps, next_step, %{step: failed} = carry, context) when not is_map_key(carry, :asked_by_review) do
    context = Map.put(context, :changes, PhaseSteps.changes(context))

    if last_end(failed.id, context).payload[:returns_to] == PhaseSteps.ended(),
      do: {:failed, failed.id, same_failure_words(failed, next_step, context)},
      else: back_to_agent(steps, next_step, carry, context)
  end

  defp after_machine_steps(steps, next_step, carry, context), do: walk(steps, next_step, carry, %{}, context)

  # A step that failed goes back to the agent, once on the same inputs (`failed_inputs/2`): when the agent's
  # step changed nothing the step reads and it failed again, one more round would only say it a third time, so
  # the run ends with both, for whoever can act on what the agent cannot. The second try is what tells a failure
  # that comes and goes, or that the agent settled outside the workspace, from one that stays. It is decided as
  # the step's end is recorded, which says so (`returns_to`), so nobody steers a run that is ending.
  # Tests beyond the change go back all the same when the base branch moved: it is merged in first.
  defp failure_ends_run?(%{id: id} = failed, context) do
    with %{} = earlier <- context.failed_inputs[id],
         context = Map.put(context, :changes, PhaseSteps.changes(context)),
         %{} = inputs <- failed_inputs(failed, context) do
      same_inputs?(earlier, inputs, failed, context) and not (id in @tests_beyond_the_change and base_moved?(context))
    else
      _none -> false
    end
  end

  defp base_moved?(context), do: match?({:ok, _output}, fetch(context)) and Git.takes_origin_branch?(context.workspace, context.base_branch)

  # Tests the change did not write may fail for a fault the base branch has fixed since this run took it in: a base
  # that moved goes into the branch, and the agent gets the failure with what the merge brought in. Nothing runs again
  # before its turn: it sees by the failed test alone whether the merge fixed it, where every check would take minutes.
  # The failure is kept against what the step ran on, the branch before the merge. A base that conflicts is left out,
  # and the agent is told with the failure.
  defp back_to_agent(steps, next_step, %{step: %{id: id} = failed} = carry, context) when id in @tests_beyond_the_change do
    inputs = failed_inputs(failed, context)
    head_before = head(context)

    case fetch_and_take(context, context.base_branch) do
      :taken ->
        text =
          "#{failed.title} failed, and #{context.base_branch} had moved since this run took it in. Symphony " <>
            "merged it into #{context.branch} and gave the failure to the agent with the files the merge brought in."

        # Recorded before anything else is done, so a run that takes over here tells the agent too.
        files = files_changed_since(head_before, context)
        merge = %{branch: context.base_branch, files: files, head_before: head_before}
        merged = PhaseSteps.record_base_merged(failed, merge, text, context)
        {context, install_failure} = install_after_merge(context)
        carry = carry |> Map.put(:merged_base, merged) |> Map.update!(:output, &(&1 <> install_failure))
        walk(steps, next_step, carry, %{}, put_in(context.failed_inputs[failed.id], inputs))

      {:conflict, [_ | _] = files} ->
        carry = %{carry | output: carry.output <> "\n\n" <> conflict_words(context.base_branch, files)}
        walk(steps, next_step, carry, %{}, put_in(context.failed_inputs[failed.id], inputs))

      _current_or_not_taken ->
        walk(steps, next_step, carry, %{}, put_in(context.failed_inputs[failed.id], inputs))
    end
  end

  defp back_to_agent(steps, next_step, %{step: failed} = carry, context),
    do: walk(steps, next_step, carry, %{}, put_in(context.failed_inputs[failed.id], failed_inputs(failed, context)))

  defp files_changed_since(head, context) do
    {read, files} = Git.run(["diff", "--name-only", "--no-renames", head, "HEAD"], context.workspace, nil)
    if read == :ok, do: String.split(files, "\n", trim: true), else: []
  end

  # What the merge brought in may need other dependencies.
  defp install_after_merge(context), do: install_again(context, "#{context.base_branch} was merged in")

  # What the last install read is what it installed from. An agent that added a dependency may have linked it into one
  # package while the lockfile it wrote moved the others too (MA-58, 2026-12-25: 30 type errors not in the code).
  defp install_changed_dependencies(%{installed_files: installed_files} = context) do
    files = Prepare.dependency_files(context.manifest, context.workspace)

    case for({file, _digest} <- Map.merge(installed_files, files), files[file] != installed_files[file], do: file) do
      [] -> {context, ""}
      changed -> install_again(context, "#{changed |> Enum.sort() |> named_files()} changed")
    end
  end

  # The run's context after the install, and why the dependencies did not install, as the agent is told it: `""` when
  # they did. One that failed is not tried again on the same files: the agent settles it with the repository's command.
  defp install_again(context, occasion) do
    failure =
      case Prepare.install_dependencies(context.spec, context.workspace, context.prepare_options) do
        :ok ->
          ""

        {:error, _step, output} ->
          "\n\nAfter #{occasion}, installing the repository's dependencies " <>
            "failed, so they may be missing. Run the repository's own install command until it passes. " <>
            "The end of its output:\n" <>
            SecretRedaction.last_characters(output, @install_output_max)
      end

    {with_installed_files(context), failure}
  end

  defp with_installed_files(context), do: Map.put(context, :installed_files, Prepare.dependency_files(context.manifest, context.workspace))

  # What a step failed on: the workspace's files and the services started (`WorkspaceState`), and its head
  # when nothing was uncommitted. None for a step that reads the ticket's state, or files git cannot read.
  defp failed_inputs(step, context) do
    started? = &(&1.type == "service.started" and &1.run_id == context.run_id)
    services = context |> RemoteSink.step_events() |> Enum.count(started?)
    clean_head = if context.changes[:clean], do: context.changes[:head]
    state = if PhaseSteps.rests_on_workspace?(step, context), do: WorkspaceState.read(context.workspace, services)
    if state, do: %{state: state, services: services, clean_head: clean_head}
  end

  defp same_inputs?(%{state: state}, %{state: state}, _step, _context), do: true

  defp same_inputs?(%{services: services, clean_head: head}, %{services: services}, step, context) when is_binary(head),
    do: PhaseSteps.reads_nothing_changed_since?(step, head, context)

  defp same_inputs?(_earlier, _inputs, _step, _context), do: false

  defp same_failure_words(failed, agent_step, context) do
    ~s(The "#{failed.title}" step failed twice on the same inputs: the "#{agent_step.title}" step changed nothing it reads. ) <>
      "How it failed: #{recorded_reason(failed, context)} What the agent said: #{recorded_reason(agent_step, context)}"
  end

  # Why the step's last end in this run says it ended so.
  defp recorded_reason(step, context) do
    reason = last_end(step.id, context).payload[:reason] || "nothing"
    String.trim_trailing(reason, ".") <> "."
  end

  # The step's last end in this run; one with an empty payload when it has not ended in it.
  defp last_end(step_id, context) do
    context
    |> RemoteSink.step_events()
    |> Enum.filter(&(&1.type == "step.completed" and &1.run_id == context.run_id and &1.payload.step_id == step_id))
    |> List.last(%{payload: %{}})
  end

  defp machine_notice(context, {:started, step, _deadline}), do: at_step(context, step.id)
  defp machine_notice(_context, _notice), do: :ok

  # A machine step's question: go on past it, run it again, or the person's words to the agent step
  # it fails to.
  defp resume_machine(steps, step, answer, context) do
    case {PhaseSteps.machine_resume(answered_question(answer)), PhaseSteps.next(steps, step, :failed)} do
      {:go_on, _on_fail} ->
        :ok = PhaseSteps.record_gone_past(step, Map.put(context, :changes, PhaseSteps.changes(context)))

        case PhaseSteps.next(steps, step, :passed) do
          {:ok, next_step} -> walk(steps, next_step, nil, %{}, context)
          :end -> {:done, :handed_off}
        end

      {:words, {:ok, %{mode: mode} = on_fail}} when mode != "machine" ->
        walk(steps, on_fail, PhaseSteps.paused_carry(step, context), %{resume: resume_note(step, answer)}, context)

      _again ->
        walk(steps, step, nil, %{}, context)
    end
  end

  defp answered_question(%{"label" => label, "option" => option}) when is_binary(label) and is_integer(option),
    do: %{answer: %{option: 1}, options: [%{label: label}]}

  defp answered_question(_words), do: %{}

  defp walk_agent(steps, %{id: @handoff_step} = step, carry, notes, context) do
    case hand_over_branch(steps, context) do
      :ok -> agent_turn(steps, step, carry, notes, %{context | prompt: context.prompt <> pushed_words(context)})
      {:check_again, check_step} -> walk(steps, check_step, nil, %{}, Map.put(context, :checked_again_at, head(context)))
      {:base_taken, merge} -> check_merged_base(steps, step, merge, took_base(context))
      {:base_conflict, conflict} -> ask_about_base_conflict(steps, step, conflict, took_base(context))
      {:refused, output} -> push_refused(steps, step, output, context)
      {:error, output} -> {:failed, step.id, "The branch could not be pushed: #{output}"}
    end
  end

  defp walk_agent(steps, step, carry, notes, context), do: agent_turn(steps, step, carry, notes, context)

  # Settles the branch, then pushes it, so the push gate has nothing left to refuse that the run could
  # have settled itself: everything is committed, GitHub's side of the branch and the base branch are in
  # it, and this run's check steps passed at its head. A head they did not (GitHub's commits were just
  # taken in, or the run resumed past the checks of the run before it) goes through them again, once; a
  # check whose inputs did not change is skipped there. A push refused because the branch moved on GitHub just
  # then is settled the same way.
  defp hand_over_branch(steps, context) do
    with :ok <- committed(context),
         :ok <- take_github_branch(context),
         :ok <- take_base_branch(context),
         :ok <- checked(steps, context),
         {:refused, output} <- push_branch(context) do
      taken = fetch_and_take(context, context.branch)
      check_step = if taken == :taken, do: first_check_step(steps)
      if check_step, do: {:check_again, check_step}, else: {:refused, output}
    end
  end

  # The agent is told of files it left uncommitted as often as of any refusal; after that the push
  # goes as it is, and the push gate judges the head.
  defp committed(context) do
    with true <- Map.get(context, :push_refusals, 0) < @push_refusals_max,
         {:ok, status} <- Git.run(["status", "--porcelain=v1", "--untracked-files=all"], context.workspace, nil),
         [_ | _] = lines <- String.split(status, "\n", trim: true) do
      files = lines |> Enum.map(&String.slice(&1, 3..-1//1)) |> named_files()
      {:refused, "These files are not committed, so the checks did not run on what would be pushed: #{files}. Commit the ones that are part of the change, and delete or ignore the rest."}
    else
      _clean_or_told -> :ok
    end
  end

  defp named_files(files) do
    more = if length(files) > @files_named_max, do: " and #{length(files) - @files_named_max} more", else: ""
    (files |> Enum.take(@files_named_max) |> Enum.join(", ")) <> more
  end

  defp take_github_branch(context) do
    case fetch_and_take(context, context.branch) do
      {:conflict, files} -> {:refused, conflict_words(context.branch, files)}
      _current_or_taken -> :ok
    end
  end

  # The base branch, as it was just fetched, goes into work that is about to be pushed. A run
  # with nothing to push leaves the branch alone: the merge alone would send its pull request through CI again.
  defp take_base_branch(context) do
    head = head(context)
    if takes_base?(head, context), do: merge_base_branch(head, context), else: :ok
  end

  defp merge_base_branch(head_before, %{base_branch: base_branch} = context) do
    case Git.take_origin_branch(context.workspace, base_branch) do
      :taken ->
        files = files_changed_since(head_before, context)
        {:base_taken, %{branch: base_branch, files: files, head_before: head_before}}

      {:conflict, [_ | _] = files} ->
        {:base_conflict, %{branch: base_branch, files: files, base_files: files_changed_on_base(context)}}

      _current_or_not_taken ->
        :ok
    end
  end

  # Never over files the agent left uncommitted, told of them as often as it is (`committed/1`): an undone merge
  # would take one of its own with it.
  defp takes_base?(head, context) do
    base_takes(context) < @base_takes_max and head != origin_head(context) and Map.get(context, :conflict_asked_at) != base_head(context) and
      Git.run(["status", "--porcelain"], context.workspace, nil) == {:ok, ""}
  end

  defp base_takes(context), do: Map.get(context, :base_takes, 0)
  defp took_base(context), do: Map.put(context, :base_takes, base_takes(context) + 1)

  defp base_head(context), do: Git.run(["rev-parse", "refs/remotes/origin/#{context.base_branch}"], context.workspace, nil)

  # What the merge brought in is untested with the change: the steps that read any of it run again
  # (`PhaseSteps`, by their inputs), and the rest are skipped. The walk then comes back to the handoff.
  defp check_merged_base(steps, step, merge, context) do
    text =
      "#{merge.branch} had moved since this run took it in, so Symphony merged it into #{context.branch} before the push. " <>
        "The steps that read what the merge brought in run again."

    note_base(@base_merged_signal, text, merge, step, context)
    check_step = first_check_step(steps) || step
    {context, install_failure} = context |> Map.put(:checked_again_at, head(context)) |> install_after_merge()

    case {install_failure, PhaseSteps.next(steps, step, :failed)} do
      {failure, {:ok, back}} when failure != "" -> walk(steps, back, %{step: step, output: String.trim(failure)}, %{}, context)
      _installed -> walk(steps, check_step, nil, %{}, context)
    end
  end

  # The agent that wrote this side of the conflict resolves it, in the session it wrote it in. A list whose handoff
  # goes back nowhere pushes the branch as it is.
  defp ask_about_base_conflict(steps, step, conflict, context) do
    # Asked about one commit of the base branch once: an agent that left the conflict had its say.
    context = Map.put(context, :conflict_asked_at, base_head(context))

    case PhaseSteps.next(steps, step, :failed) do
      {:ok, back} ->
        text =
          "#{conflict.branch} had moved since this run took it in, and it conflicts with #{context.branch} in " <>
            "#{Enum.join(conflict.files, ", ")}. Nothing was pushed yet: this run's agent resolves the conflict first."

        note_base(@base_conflict_signal, text, conflict, step, context)
        walk(steps, back, %{step: step, output: "", base_conflict: conflict}, %{}, context)

      _nowhere ->
        walk(steps, step, nil, %{}, context)
    end
  end

  defp note_base(signal, text, merge, step, context) do
    named = Map.new(merge, fn {key, value} -> {key, if(is_list(value), do: Enum.take(value, @base_files_named_max), else: value)} end)
    text = SecretRedaction.first_characters(text, @activity_text_max)
    details = Map.merge(named, %{step_id: step.id, reason: text})
    RemoteSink.record_event(context, "note", %{text: text, signal: signal, signal_details: details}, [])
  end

  # What the base branch gained since this branch took it in.
  defp files_changed_on_base(context) do
    {read, files} = Git.run(["diff", "--name-only", "--no-renames", "HEAD...refs/remotes/origin/#{context.base_branch}"], context.workspace, nil)
    if read == :ok, do: String.split(files, "\n", trim: true), else: []
  end

  # A fetch that fails takes nothing: the push then says what is wrong.
  defp fetch_and_take(context, branch) do
    case fetch(context) do
      {:ok, _output} -> Git.take_origin_branch(context.workspace, branch)
      {:error, _output} -> :current
    end
  end

  defp fetch(context), do: Git.run(["fetch", "--quiet", "origin"], context.workspace, context.run_token)

  defp checked(steps, context) do
    head = head(context)

    with false <- head == Map.get(context, :checked_again_at),
         false <- head == origin_head(context),
         %{} = check_step <- first_check_step(steps),
         required = for(%{id: id} <- steps, id in GitEndpoint.check_steps(), do: id),
         own = Enum.filter(RemoteSink.step_events(context), &(&1.type == "step.completed" and &1.run_id == context.run_id)),
         false <- head in GitEndpoint.checked_heads(own, required) do
      {:check_again, check_step}
    else
      _checked_or_nothing_to_check -> :ok
    end
  end

  defp first_check_step(steps), do: Enum.find(steps, &(&1.id in GitEndpoint.check_steps()))

  defp origin_head(context) do
    case Git.run(["rev-parse", "--verify", "--quiet", "refs/remotes/origin/#{context.branch}"], context.workspace, nil) do
      {:ok, sha} -> String.trim(sha)
      {:error, _none} -> nil
    end
  end

  defp conflict_words(branch, files) do
    named = if files == [], do: "", else: " in #{Enum.join(files, ", ")}"

    "GitHub's #{branch} has commits this branch does not, and they conflict with it#{named}. Run `git merge origin/#{branch}`, " <>
      "resolve the conflict keeping both sides' work, and commit the merge."
  end

  # Told before its first turn too, when GitHub's branch could not be taken in as the run started.
  defp tell_conflict(%{kind: "qa"} = context), do: context

  defp tell_conflict(context) do
    case Git.take_origin_branch(context.workspace, context.branch) do
      {:conflict, files} -> %{context | prompt: context.prompt <> "\n\n" <> conflict_words(context.branch, files)}
      _current_or_taken -> context
    end
  end

  # A push GitHub or Symphony's guards refused (a protected file, a line that looks like a secret)
  # is the agent's to fix: the walk goes back to the step the handoff fails to, with the refusal as
  # the handoff's output, up to twice; the next refusal fails the run. So does the same refusal of the
  # same head: the agent had nothing to change, and nothing would be different a third time.
  defp push_refused(steps, step, output, context) do
    with {:ok, back} <- PhaseSteps.next(steps, step, :failed),
         {:ok, context} <- count_push_refusal(output, context) do
      walk(steps, back, %{step: step, output: refused_words(output)}, %{}, context)
    else
      _end -> {:failed, step.id, "The branch could not be pushed: #{output}"}
    end
  end

  defp count_push_refusal(output, context) do
    refusals = Map.get(context, :push_refusals, 0)
    refused = {head(context), output}

    if refusals < @push_refusals_max and Map.get(context, :push_refused) != refused,
      do: {:ok, Map.merge(context, %{push_refusals: refusals + 1, push_refused: refused})},
      else: :spent
  end

  # Of a protected path, as the refusal itself says it (`SymphonyElixir.RemoteRuns.GitEndpoint`).
  defp refused_words(output),
    do:
      "Symphony's push of the branch to GitHub was refused, so nothing was pushed. Change the branch so the push is accepted, " <>
        "with a new commit (never rewrite the branch's history). " <> @protected_paths_words <> " The refusal:\n#{output}"

  # The agent's shell has no way to push, and needs none: the walk pushed the branch before the turn.
  defp pushed_words(context),
    do: "\n\nSymphony has already pushed the branch #{context.branch} to GitHub with your commits. Do not run git push: this run cannot push, and nothing is left to push."

  defp agent_turn(steps, step, carry, notes, context) do
    started_at = DateTime.utc_now()
    turn_began = System.monotonic_time()
    :ok = PhaseSteps.record_turn_started(step, context)

    case run_turn(step, carry, notes, context) do
      {:ok, context, asked} ->
        context = with_turn_lines(context, step)
        recorded = step |> PhaseSteps.agent_outcome(context, started_at) |> with_qa_verdict(context)
        outcome = or_unreached(recorded, turn_began, context)
        :ok = PhaseSteps.keep_agent_transcript(step, context, started_at)
        outcome |> paused_on(asked, step, context, started_at) |> after_agent(steps, step, notes, context)

      {:error, reason} ->
        tell_usage_limit(reason, context)
        {:failed, step.id, "The agent's turn failed: #{FailureCause.describe(reason)}"}
    end
  end

  # What the turn said joins its step's lines (a retry of the step adds to them), read from the
  # session's transcript in the sandbox as the Mac reads its own (`AgentRunner`): the agent's
  # `step.completed` carries them once the turn is over (`PhaseSteps.keep_agent_transcript/3`).
  defp with_turn_lines(context, step) do
    earlier = if Map.get(context, :transcript_step) == step.id, do: Map.get(context, :transcript_lines, []), else: []
    {lines, offsets} = Transcript.read_session(context.workspace, context.session_id, Map.get(context, :transcript_offsets, %{}))
    Map.merge(context, %{transcript_lines: earlier ++ lines, transcript_offsets: offsets, transcript_step: step.id})
  end

  @doc """
  Tells the walk a turn ended on the provider's usage limit, or on a model API it could not reach
  (`reason`, the harness's error): the run's end carries it (`usage_limit`), so Symphony holds the
  run as it holds one on the Mac. Any other reason is not told. `context` is the walk's.
  """
  @spec tell_usage_limit(term(), map()) :: :ok
  def tell_usage_limit({held, %{} = info}, %{walker: walker}) when held in [:usage_limited, :model_api_unreachable] do
    send(walker, {__MODULE__, :usage_limit, UsageLimit.to_report(info)})
    :ok
  end

  def tell_usage_limit(_reason, _context), do: :ok

  # A QA pass's agent ends its step with `qa_verdict`, not the step tool.
  defp with_qa_verdict(:none, %{ui_sessions: ui_sessions}) do
    if UiSessions.pass_result(ui_sessions).verdict, do: {:passed, nil}, else: :none
  end

  defp with_qa_verdict(outcome, _context), do: outcome

  # A turn that recorded no end while a call of its agent's gave up on reaching Symphony is not a turn
  # without one: the record may be what was lost.
  defp or_unreached(:none, turn_began, context), do: if(RunApiClient.gave_up_since?(turn_began, context.run_api), do: :unreached, else: :none)
  defp or_unreached(outcome, _turn_began, _context), do: outcome

  # The questions a step waits on are the ones the runner saw the agent ask in the turn (`asked`, the
  # question tool's results, oldest first), never an id the agent typed. A turn that asked any pauses
  # its step on all of them, as on the Mac, recording the paused end when the agent's own names none
  # of them; a paused end with no question asked fails the step, since no answer could ever come.
  defp paused_on({:paused, _recorded}, [], step, _context, _started_at), do: {:unasked, step.id}

  defp paused_on(outcome, [_ | _] = asked, step, context, started_at) do
    if not Enum.any?(asked, &(outcome == {:paused, &1})) do
      duration_ms = DateTime.diff(DateTime.utc_now(), started_at, :millisecond)
      :ok = PhaseSteps.record_turn_completed(step, context, %{outcome: "paused", question_id: List.last(asked)}, duration_ms)
    end

    {:paused_on, asked}
  end

  defp paused_on(outcome, [], _step, _context, _started_at), do: outcome

  defp after_agent({:unasked, _step_id}, _steps, step, _notes, _context),
    do: {:failed, step.id, "The agent ended the #{step.title} step paused on a question, but asked none in its turn, so no answer could come."}

  defp after_agent({outcome, _reason}, steps, step, _notes, context) when outcome in [:passed, :skipped] do
    case PhaseSteps.next(steps, step, :passed) do
      {:ok, next_step} -> walk(steps, next_step, nil, %{}, context)
      :end -> {:done, :handed_off}
    end
  end

  defp after_agent({:failed, returns_to}, steps, step, _notes, context) do
    case Enum.find(steps, &(&1.id == returns_to)) do
      nil -> {:failed, step.id, "The agent failed the #{step.id} step back to #{inspect(returns_to)}, which the list does not have."}
      back -> walk(steps, back, nil, %{}, context)
    end
  end

  defp after_agent({:paused_on, question_ids}, steps, step, _notes, context),
    do: with_answers(step, question_ids, context, &walk(steps, step, nil, %{resume: resume_note(step, &1)}, &2))

  # The step's turn runs again once Symphony answers, not counted as one that recorded nothing.
  defp after_agent(:unreached, steps, step, notes, context) do
    case RunApiClient.await_reachable(context.run_api) do
      {:ok, _reached} -> walk(steps, step, nil, Map.put(notes, :unreached, true), context)
      {:error, _away} -> {:interrupted, step.id, unreachable_words()}
    end
  end

  defp after_agent(:none, steps, step, notes, context) when not is_map_key(notes, :reminder),
    do: walk(steps, step, nil, %{reminder: true}, context)

  defp after_agent(:none, _steps, step, _notes, _context),
    do: {:failed, step.id, "The agent ended two turns of the #{step.title} step without recording how it ended."}

  # One harness session for the turn, resuming the run's last one; its id is reported as it starts.
  defp run_turn(step, carry, notes, context) do
    context = live_grants(context)
    harness = context.harness
    owner = self()

    session_options =
      Keyword.merge(
        Mcp.session_options(context.spec, step.id,
          run_api: context.run_api,
          report_buffer: context.report_buffer,
          ui_sessions: context[:ui_sessions],
          agent_socket: context.agent_socket,
          workspace: context.workspace,
          host: context.host,
          evidence_folder: evidence_folder(context),
          run_services: Keyword.put(context.run_services, :on_asked, context.services_asked),
          on_question: &asked(owner, &1, &2, context.answers),
          path_unlocks: context.path_unlocks,
          desktop_jobs: Keyword.get(context.e2e_tests_opts, :desktop_jobs),
          heavy_steps: heavy_steps(context, hold_turn_clock(owner, context.run_id)),
          take_guidance: &waiting_guidance(context, &1)
        ),
        context.session_options
      )
      |> with_test_command_wrappers(context)

    {corrections, from_spec} = corrections(context)
    # Symphony hears the run took the answers that resume it only now: the turn already read the
    # ticket's grants and the corrections owed, so an Undo after that reaches the next turn, never a
    # gap before this one.
    context = record_pending(context)

    prompt =
      PromptBuilder.open_message(
        Enum.join([
          context.prompt <> "\n\n",
          known_facts(context),
          attached_files(context),
          unlocked_words(context),
          @push_words <> "\n\n",
          PhaseSteps.prompt_section(step, carry, notes, agent_harness(context))
        ]),
        waiting_guidance(context) <> correction_section(step, corrections)
      )

    with {:ok, session} <- harness.start_session(context.workspace, session_options) do
      context = took_corrections(context, corrections, from_spec)

      case turn_in(session, prompt, session_options, corrections, context) do
        {:error, {:resume_not_found, info}} when is_binary(context.session_id) ->
          report_agent_event("session_not_resumed", not_resumed_text(context.session_id, info), context)
          new_session_turn(prompt, session_options, corrections, %{context | session_id: nil})

        result ->
          result
      end
    end
  end

  # The session to resume is not on this host (saved work restored on another one): the turn runs
  # once more in a new session on the same workspace, with the same prompt. Its failure is the turn's.
  defp new_session_turn(prompt, session_options, corrections, context) do
    with {:ok, session} <- context.harness.start_session(context.workspace, session_options),
         do: turn_in(session, prompt, session_options, corrections, context)
  end

  defp turn_in(session, prompt, session_options, corrections, context) do
    owner = self()
    on_message = &on_message(&1, owner, context)
    # The turn launches with the session's settings, the runner's own: it reads no Symphony config.
    turn_options = [
      on_message: on_message,
      resume_session_id: context.session_id,
      run_id: context.run_id,
      settings: session_options[:settings]
    ]

    issue = %{id: context.issue_id, identifier: context.identifier}

    try do
      # A turn told an answer was taken back pauses its step on that question, as on one it asked.
      with {:ok, _turn} <- context.harness.run_turn(session, prompt, issue, turn_options),
           do: {:ok, %{context | session_id: last_session_id(context.session_id)}, Enum.uniq(asked_questions([]) ++ PhaseSteps.taken_back_questions(corrections))}
    after
      context.harness.stop_session(session)
      record_refused_test_commands(context)
    end
  end

  defp not_resumed_text(session_id, info) do
    message = if is_map(info) and is_binary(info[:message]), do: " (#{info.message})", else: ""
    "Started a new session: saved session #{session_id} could not be resumed#{message}."
  end

  # The folder the agent may attach files from: a QA pass's, or a coding run's when it looks at its app.
  defp evidence_folder(%{kind: "qa"} = context), do: context.evidence_folder
  defp evidence_folder(%{ui_sessions: _sessions} = context), do: context.coding_evidence_folder
  defp evidence_folder(_context), do: nil

  # An agent that has `run_tests` runs no test in its shell: the repository's test commands are
  # refused there (`TestCommandWrappers`). The runner's own commands never get this environment.
  defp with_test_command_wrappers(session_options, context) do
    commands = if session_options[:tool_scope] == nil, do: test_commands(context.manifest), else: []

    with [_ | _] <- commands, :ok <- TestCommandWrappers.place(test_command_wrappers(context), commands, context.workspace, agent_harness(context)) do
      env = TestCommandWrappers.session_env(test_command_wrappers(context), System.get_env("PATH", ""))
      Keyword.update(session_options, :extra_env, env, &Map.merge(&1, env))
    else
      [] ->
        session_options

      {:error, why} ->
        report_agent_event("test_commands_not_wrapped", "The agent's shell refuses no test command in this turn: its wrappers could not be written (#{why}).", context)
        session_options
    end
  end

  defp test_commands(%RepoManifest{toolchains: [toolchain | _rest]}), do: TestCommands.list(toolchain)
  defp test_commands(%RepoManifest{toolchains: []}), do: []

  defp test_command_wrappers(context), do: Path.join(context.answer_dir, "test-commands")

  # Each test command the agent's shell refused, on the ticket as it happened.
  defp record_refused_test_commands(context) do
    refused = context |> test_command_wrappers() |> TestCommandWrappers.take_refusals()
    Enum.each(refused, &report_agent_event("test_command_refused", &1, context))
  end

  defp report_agent_event(kind, text, context) do
    payload = %{run_id: context.run_id, kind: kind, text: SecretRedaction.first_characters(text, @error_max)}
    _seq = ReportBuffer.append("agent.event", payload, nil, server: context.report_buffer)
    :ok
  end

  # The answers the person changed after the walk went on from them, which open this turn: the ones
  # a run before this one never took (the spec's `corrections`, until a turn's session started) and
  # the ones that came since (`Answers.corrections/1`).
  defp corrections(context) do
    from_spec = List.wrap(context.spec["corrections"])
    {from_spec ++ Answers.corrections(context.answers), from_spec}
  end

  defp correction_section(step, corrections), do: corrections |> Enum.map(&correction(step, &1)) |> PhaseSteps.correction_section()

  defp correction(_step, %{"taken_back" => true} = notice), do: %{question: notice["question"], was: notice["was"], taken_back: true}
  defp correction(step, answer), do: Map.put(resume_note(step, answer), :was, Map.get(answer, "was"))

  # The turn's session started with `corrections`: each is recorded on the ticket as taken
  # (`question.answer_corrected`) and as the answer the walk goes on from now, and none is owed again.
  defp took_corrections(context, [], _from_spec), do: context

  defp took_corrections(context, corrections, from_spec) do
    for %{"question_id" => question_id, "delivery_id" => delivery_id} <- corrections do
      :ok = context.sink.record_event(context, "question.answer_corrected", %{question_id: question_id, delivery_id: delivery_id}, [])
    end

    record_taken(context, corrections)
    :ok = Answers.took_corrections(corrections -- from_spec, context.answers)
    :ok = Answers.took(corrections, context.answers)
    %{context | spec: Map.delete(context.spec, "corrections")}
  end

  # The ticket's grants as the turn starts, read from Symphony: a grant any decision made since the
  # run started (not only an answer the walk waited on) reaches this session's settings and prompt.
  # Symphony unreachable keeps the grants the run has.
  defp live_grants(context) do
    case RunApiClient.path_unlocks(context.run_api) do
      {:ok, %{"path_unlocks" => grants}} when is_list(grants) -> %{context | path_unlocks: path_unlocks(grants)}
      _unread -> context
    end
  end

  # The protected paths a person's decision lets this ticket change (`SymphonyElixir.PathUnlock`), as
  # a run on the Mac's prompt names them.
  defp unlocked_words(context) do
    case PathUnlock.prompt_section(context.path_unlocks, agent_harness(context)) do
      nil -> ""
      section -> "\n\n" <> section
    end
  end

  # The grants a spec or an answer carries (`SymphonyElixir.PathUnlock.for_run/2`), as
  # `SymphonyElixir.PathUnlock` reads them; nil (none sent) keeps none.
  defp path_unlocks(grants) when is_list(grants) do
    for %{"path" => path} = grant <- grants, is_binary(path) do
      %{id: grant["id"] || path, decision: grant["decision"] || "a decision", path: path, answer: grant["answer"] || ""}
    end
  end

  defp path_unlocks(_none), do: []

  # The files attached to the ticket, where the runner put them. A QA pass's prompt names them itself,
  # as the design it judges by (`SymphonyElixir.QaAgent`).
  defp attached_files(%{kind: "qa"}), do: ""

  defp attached_files(context) do
    case AttachedFiles.prompt_section(AttachedFiles.from_spec(context.spec["ticket_files"]), context.ticket_files_folder) do
      nil -> ""
      section -> "\n\n" <> section
    end
  end

  # What Symphony already knows of the workspace, so the agent never probes for it.
  defp known_facts(context),
    do:
      KnownFacts.section(
        context.spec,
        Prepare.toolchain(context.spec["manifest"]),
        context.ticket_context[:pull_request],
        context.ticket_context[:pull_request_owed] == true,
        agent_harness(context),
        context.host
      )

  defp agent_harness(context), do: context.harness_id

  @doc """
  The Conductor's guidance that came since the run's last agent turn, taken off the queue, as the words the
  next turn's prompt opens with: a step of the walk's, or of a stepped QA pass (`SymphonyElixir.Runner.QaSteps`).
  Empty when none waits. A tool the agent calls in the meantime takes it with its answer (`SymphonyElixir.McpServer`).
  Guidance of more than `longest` characters stays on the queue.
  """
  @spec waiting_guidance(map(), pos_integer() | :infinity) :: String.t()
  def waiting_guidance(context, longest \\ :infinity) do
    if context |> read_steers(&Steers.waiting/1) |> guidance_words(context) |> Steer.fits?(longest),
      do: context |> take_steers() |> guidance_words(context),
      else: ""
  end

  defp take_steers(context), do: read_steers(context, &Steers.take/1)

  # A queue that is gone holds nothing: neither a run's end nor a tool's answer fails for it.
  defp read_steers(context, read) do
    case GenServer.whereis(context.steers) do
      pid when is_pid(pid) -> read.(pid)
      _gone -> []
    end
  end

  defp guidance_words([], _context), do: ""
  defp guidance_words(steers, context), do: Steer.guidance(steers) <> "\n\n" <> passed_since_words(steers, context)

  # Which failed steps the guidance answers that passed since, so the agent does not fix them again.
  defp passed_since_words(steers, context) do
    case for(%{failed_step: id} = steer <- steers, answers_passed_step?(steer, context), uniq: true, do: "`#{id}`") do
      [] -> ""
      ids -> "Since that guidance was written, what it answers has passed: #{Enum.join(ids, ", ")}.\n\n"
    end
  end

  # What the harness streams, as the orchestrator reads it on the Mac (`AgentRunner.codex_message_handler/2`).
  defp on_message(message, owner, context), do: report_update(AppServer.event_to_update(message) || message, owner, context)

  @doc """
  Reports what the harness streamed in a turn of the walk (`context`) outside its step list (a
  stepped QA pass's, `SymphonyElixir.Runner.QaSteps`): the session it started and the tokens it spent.
  """
  @spec report_agent_message(term(), map()) :: :ok
  def report_agent_message(message, context), do: report_update(AppServer.event_to_update(message) || message, nil, context)

  defp report_update(%{event: :session_started, session_id: session_id} = update, owner, context) when is_binary(session_id) do
    if owner, do: send(owner, {__MODULE__, :session, session_id})
    if walker = Map.get(context, :walker), do: send(walker, {__MODULE__, :session_now, session_id})
    payload = %{run_id: context.run_id, kind: @session_event_kind, data: %{session_id: session_id}}
    _seq = ReportBuffer.append("agent.event", payload, nil, server: context.report_buffer)
    report_activity(update, %{session_id: session_id}, context)
  end

  # What the agent says and does, as the Mac's orchestrator reads it from its harness: Symphony gives
  # it to the run's entry (`RemoteRuns.HostRun.notify_activity/2`), so a run on a host shows its turns,
  # its last message and its live lines as a run on the Mac does.
  defp report_update(%{event: :agent_text, payload: %{params: %{msg: %{content: text}}}} = update, _owner, context) when is_binary(text),
    do: report_activity(update, %{text: SecretRedaction.first_characters(text, @activity_text_max)}, context)

  defp report_update(%{event: :tool_use, payload: %{params: %{tool: tool} = params}} = update, _owner, context) when is_binary(tool),
    do: report_activity(update, Map.merge(%{tool: tool}, Map.take(params, [:summary, :file | Transcript.row_keys()])), context)

  defp report_update(%{event: :tool_result, payload: %{params: %{text: text} = params}} = update, _owner, context) when is_binary(text) do
    record_refused_test_commands(context)
    fields = %{text: SecretRedaction.first_characters(text, @activity_text_max)}
    report_activity(update, if(Map.get(params, :failed) == true, do: Map.put(fields, :failed, true), else: fields), context)
  end

  # The agent's token usage, as the harness counts it: Symphony records it on the run as it does
  # the Mac's (`RemoteRuns.HostRun.notify_usage/3`), so a run on a host shows the tokens it spent.
  defp report_update(%{event: event, usage: %{} = usage}, _owner, context) when event in [:token_count, :turn_completed] do
    payload = %{event: Atom.to_string(event), usage: Map.take(usage, @usage_keys)}
    _seq = ReportBuffer.append("agent.usage", payload, nil, server: context.report_buffer)
    :ok
  end

  defp report_update(_update, _owner, _context), do: :ok

  defp report_activity(%{event: event} = update, fields, context) do
    at = Map.get(update, :timestamp) || DateTime.utc_now()
    payload = Map.merge(fields, %{event: Atom.to_string(event), at: DateTime.to_iso8601(at)})
    _seq = ReportBuffer.append("agent.activity", payload, nil, server: context.report_buffer)
    :ok
  end

  defp last_session_id(known) do
    receive do
      {__MODULE__, :session, session_id} -> last_session_id(session_id)
    after
      0 -> known
    end
  end

  # The ids of the questions the agent asked in the turn that just ended, oldest first.
  # The walk pauses on a question the agent asked; one Symphony answered already is kept for the
  # wait, which then returns at once.
  defp asked(owner, question_id, answer, answers) do
    if is_map(answer), do: :ok = Answers.deliver(question_id, Map.put_new(answer, "question_id", question_id), answers)
    send(owner, {__MODULE__, :asked, question_id})
  end

  defp asked_questions(asked) do
    receive do
      {__MODULE__, :asked, question_id} -> asked_questions(asked ++ [question_id])
    after
      0 -> asked
    end
  end

  # The answers to every question `step` paused on, in turn, after the ones it already has (`known`,
  # a spec's), handed to `go_on` with the context the last answer's grants of protected paths updated
  # (a pick may unlock a path); a question withdrawn meanwhile fails the step with why, since nobody
  # answers it now. The answers it did not already go on from are recorded as taken
  # (`record_pending/1`) once the next turn read its grants and corrections, or by a machine step's
  # resume at once.
  defp with_answers(step, question_ids, context, go_on, known \\ []) do
    question_ids
    |> Enum.reduce_while(known, fn question_id, answers ->
      case await_answer(question_id, context) do
        {:ok, answer} -> {:cont, answers ++ [named(answer, question_id)]}
        {:ended, reason} -> {:halt, {:ended, reason}}
      end
    end)
    |> case do
      {:ended, reason} ->
        {:failed, step.id, "The question the #{step.title} step waited on was withdrawn, so nobody answers it: #{reason}"}

      awaited ->
        case current_answers(awaited, context) do
          {:ended, reason} ->
            {:failed, step.id, "The question the #{step.title} step waited on was withdrawn, so nobody answers it: #{reason}"}

          {:ok, answers} ->
            # What the person did or said may be what a failed step lacked.
            go_on.(answers, context |> granted(answers) |> Map.merge(%{taken_pending: answers -- known, failed_inputs: %{}}))
        end
    end
  end

  # The answers as they stand now: one taken back and given again while the walk waited on the next
  # goes on as given again; one taken back with none given yet is waited on again.
  defp current_answers(awaited, context) do
    current = Answers.current(awaited, context.answers)

    case for(%{"taken_back" => true, "question_id" => id} <- current, do: id) do
      [] ->
        {:ok, current}

      taken_back ->
        case Enum.reduce_while(taken_back, {:ok, current}, &await_again(&1, &2, context)) do
          {:ok, answers} -> current_answers(answers, context)
          ended -> ended
        end
    end
  end

  defp await_again(question_id, {:ok, answers}, context) do
    case await_answer(question_id, context) do
      {:ok, answer} -> {:cont, {:ok, Enum.map(answers, &if(&1["question_id"] == question_id, do: named(answer, question_id), else: &1))}}
      {:ended, reason} -> {:halt, {:ended, reason}}
    end
  end

  defp record_pending(context) do
    {pending, context} = Map.pop(context, :taken_pending, [])
    :ok = record_taken(context, pending)
    context
  end

  # The walk went on from `answers`: Symphony records that the run took each
  # (`question.answer_delivered`), so a later change to one is owed as a correction.
  defp record_taken(context, answers) do
    # The notice of an answer taken back is no answer the walk goes on from.
    for %{"question_id" => question_id} = answer <- answers, answer["taken_back"] != true do
      payload = %{question_id: question_id, delivery_id: Map.get(answer, "delivery_id") || question_id, kind: context.spec["kind"]}
      :ok = context.sink.record_event(context, "question.answer_delivered", Map.reject(payload, &is_nil(elem(&1, 1))), [])
    end

    :ok
  end

  # The answer names its question, as Symphony's do; one that is no map (a bare word) stays as it came.
  defp named(answer, question_id), do: if(is_map(answer), do: Map.put_new(answer, "question_id", question_id), else: answer)

  defp granted(context, answers) do
    case for(%{"path_unlocks" => grants} <- answers, is_list(grants), do: grants) do
      [] -> context
      sent -> %{context | path_unlocks: path_unlocks(List.last(sent))}
    end
  end

  defp await_answer(question_id, context) do
    Logger.info("Runner walk of run #{context.run_id} waits on the answer to question #{question_id}")
    Answers.await(question_id, server: context.answers)
  end

  # The questions and their answers as the resumed turn's prompt gives them: each question's own
  # text, the option picked and the person's words.
  defp resume_note(step, answers) when is_list(answers), do: Enum.map(answers, &resume_note(step, &1))

  defp resume_note(step, answer) do
    %{
      question: Map.get(answer, "question") || "The question asked at the #{step.id} step",
      answer: %{text: Map.get(answer, "text", ""), label: Map.get(answer, "label")}
    }
  end

  # The check steps' passes at the head reach Symphony before the push it proves from them. The
  # push runs no hook of the repository's: they are what the check steps ran, and a hook would run
  # the repository's code with the runner's own environment, its run token among it.
  defp push_branch(context) do
    with :ok <- delivered(RunApiClient.await_delivered(context.run_api)) do
      case Git.push_branch(context.workspace, context.branch, context.run_token) do
        {:ok, _output} -> :ok
        {:error, output} -> {:refused, output}
      end
    end
  end

  defp delivered(:ok), do: :ok
  defp delivered({:error, reason}), do: {:error, "Symphony did not take the run's reports: #{FailureCause.describe(reason)}"}

  defp head(context) do
    with true <- File.dir?(context.workspace),
         {:ok, output} <- Git.run(["rev-parse", "HEAD"], context.workspace, nil) do
      String.trim(output)
    else
      _none -> nil
    end
  end

  defp at_step(%{walker: walker} = context, step_id) do
    CommitBuilds.step_started(context[:commit_builds])
    send(walker, {__MODULE__, :at_step, step_id})
  end
end
