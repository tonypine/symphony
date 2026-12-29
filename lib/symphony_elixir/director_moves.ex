defmodule SymphonyElixir.DirectorMoves do
  @moduledoc """
  The Linear moves the Director makes from the Mac app's Inbox, through the control API
  (`POST /api/v1/control/<move>`, decision DD4 in `docs/design/director-app-screens.md`).

  Each move reads the ticket from its record in Symphony (`SymphonyElixir.TicketRecord`; a ticket with
  no record is `:issue_not_found`), refuses one the workflow doesn't allow from its current state
  (`{:error, {:conflict, message}}`, a 409, with the reason `SymphonyElixir.TicketMoves` gives the
  ticket read's `moves`), posts its comment when it has one, makes the Linear
  move, writes a `director_move` audit record and a `person.action` event on the ticket (a Decide's
  event is its `decision.recorded`), and answers with the states it moved between:

  - `:restart`: the full reset, and only a person makes it (design doc D7). A run the ticket has
    is ended first, as `/control/stop` ends it (`SymphonyElixir.Orchestrator.stop_running/2`: the
    stop keeps the workspace and closes no pull request), and the reset waits for its
    agent to exit before it touches the workspace. It closes the ticket's
    pull requests, removes its workspaces — so the next dispatch branches fresh from the configured
    base branch — then moves the ticket to `In Progress`
    (`SymphonyElixir.Restart`). The question a dispatch loop paused the ticket on
    is answered "Start it over from main" (`SymphonyElixir.DispatchLoop`), since the attempt it held
    is the one thrown away, and an operator's stop is released (`SymphonyElixir.Pauses.stop/2`).
    Every other open question nobody needs any more is withdrawn with the reason
    (`SymphonyElixir.Questions.withdraw_lapsed/3`). Its `director_move` audit record and its
    `person.action` event say whether a run was ended (`run_stopped`). A reset that fails after
    the run was ended leaves the ticket stopped, as Stop does, until Restart or Unblock;
  - `:backlog`: an open ticket gets the note as a comment when there is one, then moves to `Backlog`;
    the questions its run asked are withdrawn with the reason (`SymphonyElixir.Questions.withdraw_lapsed/3`);
  - `:cancel`: an open ticket is dropped for good, a person's decision (principle 6) that a hand
    move to Canceled in Linear can't make, since no change made in Linear reaches the record. The
    record's phase becomes the team's canceled state first, then Linear follows, through the guard
    (`SymphonyElixir.DecisionMove.perform/4`, which tries `Canceled`, then `Cancelled`). A running
    turn is stopped as `/control/stop` stops it, without the stop's pause; the ticket's open
    pull request is closed with the Director's note as its comment; every open question is withdrawn
    (`SymphonyElixir.Questions.withdraw_lapsed/3`, "The ticket was cancelled."), and every pause
    reason is cleared. The ticket's events get one `ticket.cancelled` with the note, the stop
    and the pull requests closed; its workspace goes on the usual cleanup of a terminal ticket. A
    ticket other open tickets hold a stored dependency on
    is refused, naming them ("TP-976 can't be cancelled: TP-977 and TP-978 depend on it. Remove those
    dependencies first."), until those dependencies are removed. Undo puts the record and Linear back to the phase before;
    the pull request it closed, the run it stopped and the questions it withdrew stay as they are;
  - `:unblock`: a ticket whose pause has a reason the Director may release (an operator's stop, a
    wait for CI, a broken environment, a block nobody named) or a question Unblock answers
    (`SymphonyElixir.Questions.held/1`: an agent's block report, answered "Unblock and run again",
    `SymphonyElixir.TransitionGuard.block_report_question/1`; a dispatch loop,
    answered "Run it again", `SymphonyElixir.DispatchLoop`) has the question answered and those
    reasons released, and continues in place, with no state move. So does one waiting on its
    competing pull requests (`SymphonyElixir.PrWatch.Competitors`): its landing reasons go, and it no
    longer waits on those pull requests. A ticket an idle run parked in Backlog
    (`SymphonyElixir.IdlePark`) goes back to the phase it was parked from first, with its workspace
    and branch as they are, then its question is answered "Run it again", and it is dispatched at
    once. A wait on a self-heal fix ticket is released too (`SymphonyElixir.Pauses.person_releasable?/1`),
    so the ticket page's Unblock is the Director's way past a self-heal hold; a wait on a blocker lifts on
    its own and stays; a ticket with nothing to release is refused;
  - `:decide`: a ticket waiting on a decision request's Question (`SymphonyElixir.Questions.deciding/1`,
    or the open one `question_id` names) has the Director's answer written to that Question first
    (`SymphonyElixir.Questions.answer/4`: `question_id`, the Inbox row's, else the Question the row
    of `request_comment_id` names, else the one it waits on), before any Linear request: the ticket
    is read from its record, so a Decide answers with Linear down. The answer ends the Question's
    pause reason, so the ticket continues in its phase. Then come its projections: a reply under the
    request comment; the answer is recorded among the ticket's decisions on its record
    (`SymphonyElixir.Decisions`), never in the description. A reply
    Linear refuses is marked pending on the record, and the reconciler posts it and records the
    section once Linear answers (`project_answer/5`). The optional `:move` names a state the
    decision directs — `rework` or `done` — and the move goes through
    `SymphonyElixir.TransitionGuard`. Without one, a pick of an option that carries its own move
    (`SymphonyElixir.DecisionMove`, QA's "Merge without a QA result") makes that move. A ticket
    with no such Question whose pause waits on the Question `question_id` that Unblock answers
    (`SymphonyElixir.Questions.held/1`: a dispatch loop's, a park's, a block
    report's) is answered with the first pick, as `answer_held_question/4` says; any other is
    refused. A Question a step asked (a machine step's, such as the End-to-end tests step's "Run
    it again" or "Send it back to the code") is never one Unblock answers, whatever its options are
    called (`SymphonyElixir.Questions.held_question?/1`): Decide answers it as any Question, which
    ends its pause reason and writes no other, so the run waiting on it resumes as the answer says
    (`SymphonyElixir.PhaseSteps.machine_resume/1`) with no separate Unblock (TP-1569). A pick's `:option` is the option it picked when its `:answer` is the person's own
    words given with it: the option decides what the answer does, the words are its text. A
    Decide naming a Question already answered is a no-op that says so: `already_decided: true`
    with the recorded `answer` and `option`, never a second outcome (a replayed request, a second
    tap).

  - `:move`: the free move. A ticket Symphony holds a record of goes to `:to`, whoever set its
    phase, any phase the repo's workflow names
    (`phases/1`), keeping its workspace, branch and pull request: nothing is reset. The record's
    phase is written first, then Linear (`SymphonyElixir.TransitionGuard`), so the phase is
    Symphony's from then on (`phase_owner: :symphony`) and Linear never moves it back; a move Linear
    refuses stands on the record for the reconciler to project, as a Cancel's does. A dispatch
    loop's or a park's pause lifts with it (a person moving the ticket answers
    "it looks stuck": its question is answered "Run it again"), and so does the wait on the
    Conductor reading a person's answer (`SymphonyElixir.Conductor.Message.reading_reason/1`);
    every other pause reason stays. A
    person's move stops a running turn as Stop does, without the stop's pause, as the turn works on
    the phase the ticket left; the Conductor's does so into `Backlog` or a closed phase. The refresh `finish/6` asks for starts a phase that dispatches at once. The ticket's
    events get one `ticket.moved` with the note. A move to the phase the ticket is in answers
    `moved: false` and writes nothing; one to a phase the repo doesn't name, or of a ticket in no
    configured repository, is refused, and so is one into `Merging` or `Done` that the plan's open
    checks hold back (`SymphonyElixir.TransitionGuard`): nothing is stopped or recorded. Undo puts the record and Linear back to the phase before.
    The Conductor makes its own moves through this one (`SymphonyElixir.Conductor`, TP-1656), with
    the option `by: {:conductor, run_id}`: everything is the same but who moved, so its
    `ticket.moved` is the Conductor turn's (an agent of run kind `conductor`, its `run_id`) with its
    reason as the note, and the audit record names it (`by`, `run_id`).

  `answer_held_question/4` answers the question a dispatch loop or a block report
  paused the ticket on, and does what the picked option asks: Unblock, Restart, or nothing; an
  answer in the Director's own words goes to the ticket's Conductor, which acts on it.
  `run_again/2` is the Unblock the Conductor's answer to those words makes.

  `recover_host/3` is the Director's Restart or Recreate of a host VM (Settings › Infrastructure):
  the step Symphony takes for a silent one (`SymphonyElixir.Infrastructure.HostVm.recover/5`), on the
  host and its ledger, then sent to its machine. It is recorded as the moves on tickets are: a
  `director_move` audit record (`move` `restart_host` or `recreate_host`, with the `host_id`) and a
  `person.action` event, on the infrastructure's own stream since a host is no ticket, written in
  the step's own transaction.

  Every move's target becomes the phase of the ticket's record
  (`SymphonyElixir.TicketSignals.record_phase/3`) before Linear's state move, so the record never
  lags the Director's move. A move that posts its comment with the move (`:restart`, `:backlog`)
  writes the record before that comment, and `:restart` after its reset; `:decide`
  writes it after its reply.

  When Linear takes the first of a move's two writes and refuses the second, the move answers
  `{:error, {:partial, message}}` saying what was already done, and still writes the audit record of
  what changed (with `failed` naming the write that didn't happen). The ticket's record keeps the
  move, which the reconciler projects to Linear again (`SymphonyElixir.TransitionGuard`), so the
  move is not sent again: its ticket is already where it went.

  `undo/2` takes back the last move on a ticket within 10 s of it, and only while
  the ticket is still in the state the move put it in. A Decide that answered a Question is taken back whether or not it moved
  the ticket: its Question is reopened (`SymphonyElixir.Questions.reopen/3`), pausing the ticket on
  it again. The last move per ticket is kept in this module's Agent, so a restart
  forgets it.
  """

  use Agent

  require Logger

  alias SymphonyElixir.{
    AuditLog,
    Config,
    DecisionMove,
    Decisions,
    DispatchLoop,
    ErrorSentence,
    GitHubRunners,
    Handoff,
    IdlePark,
    Infrastructure,
    MergeConfirmation,
    Messages,
    Orchestrator,
    PathUnlock,
    Pauses,
    PrWatch,
    Questions,
    ReleaseBuild,
    Restart,
    RunStore,
    SignInHold,
    StateMachine,
    SubIssueWait,
    TicketEvents,
    TicketMoves,
    TicketPlan,
    TicketPullRequest,
    TicketRecord,
    TicketSignals,
    TicketState,
    Tracker,
    TransitionGuard,
    WorkspaceRemoval
  }

  alias SymphonyElixir.Conductor.Message, as: ConductorMessage
  alias SymphonyElixir.Conductor.{PlanTrace, Tree}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.Dispatch.DependsOn
  alias SymphonyElixir.GitHub.PullRequest
  alias SymphonyElixir.HumanActions.Request
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.Pauses.Projector
  alias SymphonyElixir.PrWatch.Competitors
  alias SymphonyElixir.RemoteRuns.RunQuestions

  @undo_window_ms 10_000
  @in_progress_state "In Progress"
  @merging_state "Merging"
  @rework_state "Rework"
  @done_state "Done"
  @backlog_state "Backlog"
  @todo_state "Todo"
  @canceled_state "Canceled"
  @comment_preview_chars 500
  @director {:person, "the Director"}

  @type move ::
          :restart
          | :backlog
          | :cancel
          | :unblock
          | :decide
          | :move
  @type pick :: %{
          required(:question) => String.t(),
          required(:answer) => String.t(),
          optional(:option) => String.t() | nil,
          optional(:question_id) => String.t() | nil,
          optional(:request_comment_id) => String.t() | nil
        }
  @type input :: %{
          optional(:reason) => String.t() | nil,
          optional(:note) => String.t() | nil,
          optional(:picks) => [pick()],
          optional(:question_id) => String.t() | nil,
          optional(:request_comment_id) => String.t() | nil,
          optional(:move) => String.t() | nil,
          optional(:to) => String.t() | nil
        }
  @type error ::
          {:invalid, String.t()}
          | {:conflict, String.t()}
          | {:restart, String.t()}
          | {:store, String.t()}
          | :issue_not_found
          | {:linear, term()}
          | {:partial, String.t()}
  @type result :: {:ok, map()} | {:error, error()}

  @moves [:restart, :backlog, :cancel, :unblock, :decide, :move]
  @decide_targets %{"rework" => @rework_state, "done" => @done_state, "merging" => @merging_state, "todo" => @todo_state}

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    Agent.start_link(fn -> %{} end, name: Keyword.get(opts, :name, __MODULE__))
  end

  @doc """
  The Director's Restart (`:restart`) or Recreate (`:recreate`) of host VM `host_id` (see the
  moduledoc). `opts`: `:audit_log`, the audit log's options; `:confirmed`, the digest of
  what the Recreate erases, as the Director was shown it.
  """
  @spec recover_host(String.t(), :restart | :recreate, keyword()) :: {:ok, map()} | {:error, term()}
  def recover_host(host_id, step, opts) when is_binary(host_id) and step in [:restart, :recreate] do
    move = "#{step}_host"

    with {:ok, host} <- Infrastructure.recover_host_vm(host_id, step, "director", [host_action(move, host_id)], Keyword.get(opts, :confirmed)) do
      record_host_audit(move, host, opts)
      {:ok, host}
    end
  end

  @doc """
  A person's Replace… of host VM `host_id` (`SymphonyElixir.Infrastructure.replace_host_vm/4`), recorded as
  `recover_host/3` is. `opts`: `:by`, the person's name, `:confirmed`, the digest of what they were shown, and `:audit_log`.
  """
  @spec replace_host(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def replace_host(host_id, opts) when is_binary(host_id) do
    events = [host_action("replace_host", host_id)]

    with {:ok, host} <- Infrastructure.replace_host_vm(host_id, person_name(opts), events, opts[:confirmed]) do
      record_host_audit("replace_host", host, opts)
      {:ok, host}
    end
  end

  @doc """
  A person's Stop of host VM `host_id` (`SymphonyElixir.Infrastructure.stop_host_vm/5`), recorded as `recover_host/3` is.
  `opts`: `:by`, the person's name ("the Director" when nil), `:why`, `:confirmed`, the digest of what goes offline as they
  were shown it, and `:audit_log`.
  """
  @spec stop_host(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def stop_host(host_id, opts) when is_binary(host_id) do
    events = [host_action("stop_host", host_id)]

    with {:ok, host} <- Infrastructure.stop_host_vm(host_id, person_name(opts), opts[:why], events, opts[:confirmed]) do
      record_host_audit("stop_host", host, opts)
      {:ok, host}
    end
  end

  @doc """
  A person's Delete of host VM `host_id` (`SymphonyElixir.Infrastructure.delete_host_vm/4`), recorded as `recover_host/3` is.
  `opts`: `:by`, the person's name, `:confirmed`, the digest of what they were shown, and `:audit_log`.
  """
  @spec delete_host(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def delete_host(host_id, opts) when is_binary(host_id) do
    action = host_action("delete_host", host_id)

    with {:ok, host} <- Infrastructure.delete_host_vm(host_id, person_name(opts), [action], opts[:confirmed]) do
      record_host_audit("delete_host", host, opts)
      {:ok, host}
    end
  end

  @doc """
  A person's Delete of VM `name` of the Mac `machine_id`, a ticket's or a job VM
  (`SymphonyElixir.Infrastructure.delete_macos_vm/5`), recorded as `delete_host/2` is, with its `opts`.
  """
  @spec delete_macos_vm(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def delete_macos_vm(machine_id, name, opts) when is_binary(machine_id) and is_binary(name) do
    action = host_action("delete_macos_vm", machine_id)
    deleted = Infrastructure.delete_macos_vm(machine_id, name, person_name(opts), [action], opts[:confirmed])

    with {:ok, machine} <- deleted do
      record_host_audit("delete_macos_vm", machine, opts)
      {:ok, machine}
    end
  end

  @doc "A person's Start of host VM `host_id`, which they stopped, recorded as `stop_host/2` is. `opts`: `:by` and `:audit_log`."
  @spec start_host(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def start_host(host_id, opts) when is_binary(host_id) do
    with {:ok, host} <- Infrastructure.start_host_vm(host_id, person_name(opts), [host_action("start_host", host_id)]) do
      record_host_audit("start_host", host, opts)
      {:ok, host}
    end
  end

  @doc """
  Gives host `host_id`, a machine or a VM, the name a person chose (`SymphonyElixir.Infrastructure.rename_host/4`), recorded
  as `stop_host/2` is. `opts`: `:by` and `:audit_log`.
  """
  @spec rename_host(String.t(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def rename_host(host_id, name, opts) when is_binary(host_id) and is_binary(name) do
    with {:ok, host} <- Infrastructure.rename_host(host_id, name, person_name(opts), [host_action("rename_host", host_id)]) do
      record_host_audit("rename_host", host, opts)
      {:ok, host}
    end
  end

  defp person_name(opts), do: opts[:by] || elem(@director, 1)

  defp host_action(action, host_id) do
    {repo_key, stream_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, stream_id, "person.action", %{action: action, host_id: host_id}, actor: @director)
    event
  end

  @doc """
  The Director's word that the VM machine `machine_id` holds, which an earlier pairing made, is its own
  (`SymphonyElixir.Infrastructure.attach_host_vm/2`): recorded as `recover_host/3` is. `opts`: `:audit_log`.
  """
  @spec attach_host_vm(String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def attach_host_vm(machine_id, opts \\ []) when is_binary(machine_id) do
    with {:ok, host} <- Infrastructure.attach_host_vm(machine_id, [host_action("attach_host_vm", machine_id)]) do
      record_host_audit("attach_host_vm", host, opts)
      {:ok, host}
    end
  end

  @doc """
  Changes the settings of a host VM (`host_id`: the VM, or a machine for its only one) to `settings`
  (`cpu_cores`, `memory_gb`, `disk_gb`), as `by` asks: `mac_app` (Settings › Infrastructure) or
  `machine_page` (the agent's page on the machine). Both go through here: the change and its
  `person.action` (`SymphonyElixir.Infrastructure.change_host_vm_settings/3`), then a
  `director_move` audit record. `opts`: `:audit_log`, the audit log's options.
  """
  @spec change_host_vm_settings(String.t(), map(), String.t(), keyword()) :: {:ok, map()} | {:error, term()}
  def change_host_vm_settings(host_id, settings, by, opts \\ []) when is_binary(host_id) and is_map(settings) do
    with {:ok, machine} <- Infrastructure.change_host_vm_settings(host_id, settings, by) do
      record_host_audit("change_host_vm_settings", machine, opts)
      {:ok, machine}
    end
  end

  @doc """
  Adds a VM to machine `machine_id` (`SymphonyElixir.Infrastructure.create_vm/3`), recorded as `recover_host/3` is.
  `opts`: `:audit_log`.
  """
  @spec create_vm(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def create_vm(machine_id, wanted, opts \\ []) when is_binary(machine_id) and is_map(wanted) do
    with {:ok, host} <- Infrastructure.create_vm(machine_id, wanted, [host_action("create_vm", machine_id)]) do
      record_host_audit("create_vm", host, opts)
      {:ok, host}
    end
  end

  @doc """
  Changes how much work host `host_id` takes at once (`SymphonyElixir.Infrastructure.change_host_limits/2`), recorded as
  `change_host_vm_settings/4` is.
  """
  @spec change_host_limits(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def change_host_limits(host_id, limits, opts \\ []) when is_binary(host_id) and is_map(limits) do
    with {:ok, host} <- Infrastructure.change_host_limits(host_id, limits) do
      record_host_audit("change_host_limits", host, opts)
      {:ok, host}
    end
  end

  @doc """
  Changes what a Mac's job VM is made with (`SymphonyElixir.Infrastructure.change_job_vm/2`), recorded as
  `change_host_limits/3` is.
  """
  @spec change_job_vm(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def change_job_vm(host_id, settings, opts \\ []) when is_binary(host_id) and is_map(settings) do
    with {:ok, host} <- Infrastructure.change_job_vm(host_id, settings) do
      record_host_audit("change_job_vm", host, opts)
      {:ok, host}
    end
  end

  @doc """
  Changes what a Mac's ticket VMs are made with (`SymphonyElixir.Infrastructure.change_ticket_vm/2`), recorded as
  `change_job_vm/3` is.
  """
  @spec change_ticket_vm(String.t(), map(), keyword()) :: {:ok, map()} | {:error, term()}
  def change_ticket_vm(host_id, settings, opts \\ []) when is_binary(host_id) and is_map(settings) do
    with {:ok, host} <- Infrastructure.change_ticket_vm(host_id, settings) do
      record_host_audit("change_ticket_vm", host, opts)
      {:ok, host}
    end
  end

  defp record_host_audit(move, host, opts) do
    %{event_type: "director_move", move: move, host_id: host.id, machine_id: host.machine_id, host: host.name}
    |> AuditLog.record(Keyword.get(opts, :audit_log, []))
    |> case do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Failed to record director_move audit event: host_id=#{host.id} reason=#{inspect(reason)}")
    end
  end

  @doc "The moves `move/4` makes."
  @spec moves() :: [move()]
  def moves, do: @moves

  @doc "How long after a move `undo/2` takes it back, in milliseconds."
  @spec undo_window_ms() :: pos_integer()
  def undo_window_ms, do: @undo_window_ms

  @doc """
  Makes `move` on the ticket `identifier` (its identifier or id). `input` carries the restart
  `:reason` (required), the backlog, cancel or move `:note` (optional), the move's `:to` (required) or the
  decision's `:picks` (required) with the `:request_comment_id` they answer (required) and the
  optional `:move` the decision directs.

  Options: `:server` (the Agent, default this module), `:clock` (monotonic milliseconds, for the undo
  window), `:orchestrator` (asked to poll again after the move, and to stop a cancelled ticket's run,
  default `SymphonyElixir.Orchestrator`), `:store` (the run store read and written, default
  `SymphonyElixir.RunStore`), `:github` (the pull request module a restart or a cancel closes
  with, default `SymphonyElixir.GitHub.PullRequest`), the free move's `:by` (the Conductor's turn
  that makes it, `{:conductor, run_id}`; default the Director), a cancel's `:by` (`:symphony`, for a ticket Symphony
  filed and no longer needs, `SymphonyElixir.FailingTests.FixTicket`), and Unblock's `:release_competitors` (the PR
  watcher's release of a wait on competing pull requests) and `:release` (the release of the
  ticket's question and the reasons the Director may release).
  """
  @spec move(move(), String.t(), input(), keyword()) :: result()
  def move(move, identifier, input, opts \\ []) when move in @moves and is_binary(identifier) and is_map(input) do
    with :ok <- validate_input(move, input),
         {:ok, issue} <- fetch_issue(identifier, opts) do
      do_move(move, issue, input, opts)
    end
  end

  # Unblock is not a Linear move: it lifts a hold in place, so no state is resolved.
  defp do_move(:unblock, issue, _input, opts), do: unblock(issue, opts, false)

  # Decide is a decision, not a state: it answers the request and clears the hold, and only moves
  # when the decision directs one.
  defp do_move(:decide, issue, input, opts), do: decide(issue, input, opts)

  # Cancel moves through the team's canceled state under either spelling, so its target is the one
  # Linear took.
  defp do_move(:cancel, issue, input, opts), do: cancel(issue, blank_to_nil(input[:note]), opts)

  # Restart ends the ticket's live run first, as Stop does, so the reset never pulls the workspace
  # from under it and the next dispatch starts a fresh run; whether one was ended goes on the
  # move's records.
  defp do_move(:restart, issue, input, opts) do
    with {:ok, to_state} <- target(:restart, issue, Config.settings!()),
         run_stopped? = stop_restarted_run(issue, opts),
         {:ok, comment} <- apply_move(:restart, issue, to_state, Map.put(input, :run_stopped, run_stopped?), opts) do
      finish(:restart, issue, to_state, comment, opts, %{}, %{run_stopped: run_stopped?})
    end
  end

  # The free move names its own target, any phase of the repo.
  defp do_move(:move, issue, input, opts), do: free_move(issue, String.trim(input.to), blank_to_nil(input[:note]), opts)

  defp do_move(move, issue, input, opts) do
    settings = Config.settings!()

    with {:ok, to_state} <- target(move, issue, settings),
         {:ok, comment} <- apply_move(move, issue, to_state, input, opts) do
      finish(move, issue, to_state, comment, opts)
    end
  end

  @doc """
  The Director's Decide on a Question with no ticket: one asked on Symphony itself or on a
  repository (`SymphonyElixir.Questions.open_on_subjects/0`), named by `input`'s `:question_id`.
  The first pick's answer answers it as the Director (`SymphonyElixir.Questions.answer/4`), which
  records `question.answered` on the subject's own stream and lifts its pause reason; then whoever
  asked acts on the answer at once: a release build's question (`step` `release_build:<sha>`) has
  `SymphonyElixir.ReleaseBuild.delivered/2` check that build again, which reruns it when the answer
  says so, and a question about agents that can't sign in (`step` `sign_in:…`,
  `SymphonyElixir.SignInHold`) answered "I signed in again" checks that hold at once, as Try Now
  does. No ticket moves and nothing is posted to Linear.

  `opts`: `:release_build` (the module told of a release build's answer, default
  `SymphonyElixir.ReleaseBuild`), `:release_build_opts` (the options it is told with, default
  none), `:try_usage_limit_now` (what checks a hold at once, default
  `SymphonyElixir.Orchestrator.try_usage_limit_now/1`) and `:questions` (the Question service the answer is written with, default
  `SymphonyElixir.Questions`). `{:error, :question_not_found}` when no subject has the open Question.
  """
  @spec decide_subject(input(), keyword()) :: {:ok, map()} | {:error, error() | :question_not_found}
  def decide_subject(input, opts \\ []) when is_map(input) do
    with :ok <- validate_input(:decide, input),
         id when is_binary(id) <- blank_to_nil(input[:question_id]) || {:error, {:invalid, "question_id is required"}},
         {:ok, subject, question} <- open_on_subject(id),
         [%{answer: answer} | _picks] = input.picks,
         {:ok, answered} <- answer_subject(subject, question, String.trim(answer), opts) do
      act_on_answer(answered, opts)
      Logger.info("Director move decide subject=#{inspect(subject)} question_id=#{id} option=#{inspect(answered.answer.option)}")
      {:ok, %{move: "decide", subject: subject_name(subject), repo_key: subject_repo_key(subject), question_id: id, option: answered.answer.option, answered: true}}
    end
  end

  defp open_on_subject(id) do
    case Questions.find_open_on_subjects(String.trim(id)) do
      {subject, question} -> {:ok, subject, question}
      nil -> {:error, :question_not_found}
    end
  end

  # Answered by someone else since it was read, or refused by the store: a conflict to read again.
  defp answer_subject(subject, question, answer, opts) do
    case Keyword.get(opts, :questions, Questions).answer(subject, question.id, answer, by: Pauses.director()) do
      {:ok, answered} -> {:ok, answered}
      {:error, reason} -> conflict(ErrorSentence.describe_failure("Symphony could not answer the question.", reason))
    end
  end

  defp act_on_answer(%{step: "release_build:" <> sha}, opts),
    do: Keyword.get(opts, :release_build, ReleaseBuild).delivered(sha, Keyword.get(opts, :release_build_opts, []))

  # "I signed in again" on a question about agents that can't sign in checks the hold at once.
  defp act_on_answer(%{step: "sign_in:" <> _hold} = question, opts) do
    try_now = Keyword.get(opts, :try_usage_limit_now, &Orchestrator.try_usage_limit_now/1)
    SignInHold.answered(question, try_now)
    :ok
  end

  defp act_on_answer(%{step: "github_job:" <> _id}, _opts), do: GitHubRunners.wake()
  defp act_on_answer(_question, _opts), do: :ok

  defp subject_name(:symphony), do: "symphony"
  defp subject_name({:repository, _repo_key}), do: "repository"

  defp subject_repo_key({:repository, repo_key}), do: repo_key
  defp subject_repo_key(:symphony), do: nil

  @doc """
  Answers the question `question_id` the ticket `identifier` is paused on (a dispatch loop's, `SymphonyElixir.DispatchLoop.question_attrs/2`, or a run's
  block report's, `SymphonyElixir.TransitionGuard.block_report_question/1`) with `answer`, as the
  Director, then does what the answer's option asks (`SymphonyElixir.DispatchLoop.answer_move/1`):
  "Run it again" and "Unblock and run again" are `:unblock`, "Start it over from main" is
  `:restart`, its comment naming the question, and "Keep it paused" (or another option) leaves the
  ticket where it is, held: the answered question no longer pauses it, so a reason the Director
  releases with Unblock does, written with the answer so the ticket is never free to dispatch in
  between ("You kept it paused: …", or "You answered "<label>": …"; a loop's goes with a Restart
  too, as its question would have).

  An answer in the Director's own words, no option picked, goes to the ticket's Conductor when its
  messages are the Conductor's (`SymphonyElixir.Conductor.Message.due?/2`, `opts[:conductor]` its
  options): the words are recorded as the person's message naming the question (`question_id`),
  whose turn starts at once and acts on them (a move, a run again, its own question, or the
  question asked again: `SymphonyElixir.Conductor.Message.settle/5`). Until the turn ended the
  ticket waits on it (`SymphonyElixir.Conductor.Message.reading_reason/1`), written with the answer.
  A ticket whose messages are not the Conductor's (the Conductor or its `message` junction off, a
  ticket not groomed) is held as for "Keep it paused", "You answered in your own words: …", since
  nobody else acts on the words. `opts[:send_message]` records the message (default
  `SymphonyElixir.Messages.send_message/4`).

  `opts[:option]` names the option picked when `answer` is the Director's words given with it.
  A question already answered is not answered again: the result says `already_decided: true`
  with the recorded pick. Takes the options of `move/4`.
  """
  @spec answer_held_question(String.t(), String.t(), String.t(), keyword()) :: result()
  def answer_held_question(identifier, question_id, answer, opts) when is_binary(identifier) and is_binary(question_id) do
    with {:ok, issue} <- fetch_issue(identifier, opts), do: answer_and_act(issue, question_id, answer, Keyword.get(opts, :option), opts)
  end

  @doc """
  Runs the ticket `identifier` again where it stands, as "Run it again" does once its held question
  is answered: every reason the Director may release goes, and a ticket an idle run parked goes back
  to the phase it was parked from first. The Conductor's answer to a person's words on a held
  question makes it (`SymphonyElixir.Conductor.Message.settle/5`). Takes the options of `move/4`.
  """
  @spec run_again(String.t(), keyword()) :: result()
  def run_again(identifier, opts) when is_binary(identifier) do
    with {:ok, issue} <- fetch_issue(identifier, opts), do: unblock(issue, opts, true)
  end

  defp answer_and_act(issue, question_id, answer, option, opts) when is_binary(answer) do
    conductor? = ConductorMessage.due?(issue.id, Keyword.get(opts, :conductor, []))

    case answer_question(issue, question_id, answer, option, conductor?) do
      {:ok, question} -> act_on_held_answer(issue, question, conductor?, opts)
      {:already_decided, question} -> already_decided(issue, question)
      {:error, _reason} = error -> error
    end
  end

  defp act_on_held_answer(issue, question, conductor?, opts) do
    case held_answer_move(question) do
      :unblock -> unblock(issue, opts, true)
      :restart -> do_move(:restart, issue, %{reason: "You answered \"#{DispatchLoop.option_label(:restart)}\" to: #{question.title}"}, opts)
      :keep -> keep_or_conduct(issue, question, conductor?, opts)
    end
  end

  defp keep_or_conduct(issue, question, conductor?, opts) do
    if to_conductor?(question, conductor?) do
      to_conductor(issue, question, opts)
    else
      finish(:decide, issue, nil, nil, opts)
    end
  end

  # An answer in the person's own words, no option picked, goes to the ticket's Conductor when the
  # ticket's messages are its own (`SymphonyElixir.Conductor.Message.due?/2`).
  defp to_conductor?(question, conductor?), do: conductor? and picked_label(question) == nil

  # The words go to the Conductor as the person's message naming the question they answer, and its
  # turn starts at once. A message that can't be recorded has the question asked again, so the
  # ticket never waits on a turn that will not come.
  defp to_conductor(issue, question, opts) do
    conduct_answer(issue, question, opts)
    with {:ok, result} <- finish(:decide, issue, nil, nil, opts), do: {:ok, Map.put(result, :conductor, true)}
  end

  # The answer is recorded as the person's message naming the question it answers, and the turn
  # that reads it starts at once. When the message can't be recorded the ticket stops waiting on
  # the turn: a held question is asked again, and a run's goes on with its answer.
  defp conduct_answer(issue, question, opts) do
    send = Keyword.get(opts, :send_message, &Messages.send_message/4)

    case send.(issue.repo_key, issue.id, question.answer.text, answers: question.id) do
      {:ok, message} ->
        ConductorMessage.start(%{issue_id: issue.id}, message, Keyword.get(opts, :conductor, []))

      {:error, reason} ->
        Logger.warning("Couldn't give #{issue.identifier}'s answer to its Conductor, which no longer reads it: #{inspect(reason)}")
        ConductorMessage.ask_again(issue.repo_key, issue.id, [question.id])
    end
  end

  # The answer to a question a run asked (`ConductorMessage.run_question?/1`) goes to the ticket's
  # Conductor when the ticket's messages are its own and the decision itself moves nothing: the
  # ticket waits on that turn (`ConductorMessage.reading_reason/1`, written with the answer), so
  # what the answer promises (a waiver, the plan written again) is carried out before the run goes
  # on, and the same question is never asked twice.
  # A pick that pauses the ticket is Symphony's to carry out (`stop_asking_run/3`), not the Conductor's.
  defp read_by_conductor(question, conductor?) do
    if conductor? and ConductorMessage.run_question?(question) and not Questions.paused_by_pick?(question),
      do: ConductorMessage.reading_reason(question)
  end

  # The pause an answer that keeps the ticket held leaves, written with the answer itself
  # (`SymphonyElixir.Questions.answer/4`'s `then_pause`): nil for one that runs it or restarts it,
  # the Conductor's reading of it for words it reads.
  defp kept_pause(question, conductor?) do
    cond do
      held_answer_move(question) != :keep -> nil
      to_conductor?(question, conductor?) -> ConductorMessage.reading_reason(question)
      true -> kept_reason(question)
    end
  end

  defp kept_reason(question) do
    condition = if loop_question?(question), do: DispatchLoop.hold_type(), else: "block_report"
    %{kind: :environment, waits_on: %{condition: condition}, text: String.slice(kept_text(question), 0, 300), releasable: true}
  end

  # What the Director did, in their words: the option they picked, or that they answered in words.
  defp kept_text(question) do
    case picked_label(question) do
      nil -> "You answered in your own words: #{question.title}"
      label -> if label == DispatchLoop.option_label(:keep), do: "You kept it paused: #{question.title}", else: "You answered \"#{label}\": #{question.title}"
    end
  end

  # A Decide on a Question already answered changes nothing and says what was decided.
  defp already_decided(issue, question) do
    answer = Map.get(question, :answer) || %{}

    {:ok,
     %{
       move: "decide",
       issue_id: issue.id,
       issue_identifier: issue.identifier,
       question_id: question.id,
       already_decided: true,
       answer: Map.get(answer, :text),
       option: picked_label(question),
       moved: false,
       commented: false
     }}
  end

  # A dispatch loop's question, which Restart answers: one with its option.
  defp loop_question?(%{options: options}), do: Enum.any?(options, &(&1.label == DispatchLoop.option_label(:restart)))

  defp held_answer_move(question) do
    if picked_label(question) == TransitionGuard.unblock_option(),
      do: :unblock,
      else: DispatchLoop.answer_move(question)
  end

  defp picked_label(%{state: :answered, answer: %{option: number}, options: options}) when is_integer(number) do
    with %{label: label} <- Enum.at(options, number - 1), do: label
  end

  defp picked_label(_question), do: nil

  defp answer_question(issue, question_id, answer, option, conductor?) do
    ticket = ticket(issue)

    case Questions.answer(ticket, question_id, answer, by: Pauses.director(), option: option, then_pause: &kept_pause(&1, conductor?)) do
      {:ok, question} -> {:ok, question}
      {:error, {:question_not_open, :answered}} -> {:already_decided, Questions.find(ticket, question_id)}
      {:error, reason} -> answer_refused(issue, question_id, reason)
    end
  end

  # Why the Question store refused an answer, in the words a move answers with.
  defp answer_refused(issue, id, :question_not_found), do: conflict("#{issue.identifier} has no question #{id}")
  defp answer_refused(issue, id, {:question_not_open, state}), do: conflict("#{issue.identifier}'s question #{id} is #{state}, not open")
  defp answer_refused(issue, _id, reason), do: {:error, {:store, ErrorSentence.describe_failure("Symphony could not answer the question on #{issue.identifier}.", reason)}}

  @doc """
  Takes back the last move on the ticket `identifier`: moves it back to the state it came from,
  within #{div(@undo_window_ms, 1000)} s of the move and only while it is still where the move put
  it. A comment the move posted stays. Takes the options of `move/4`.

  `:restart` is never taken back: it closed the pull request and removed the workspace, so the
  ticket stays in `In Progress`.
  """
  @spec undo(String.t(), keyword()) :: result()
  def undo(identifier, opts \\ []) when is_binary(identifier) do
    with {:ok, issue} <- fetch_issue(identifier, opts),
         {:ok, last} <- undoable(issue, opts),
         :ok <- undo_state(issue, last),
         :ok <- reopen(issue, last) do
      Agent.update(server(opts), &Map.delete(&1, issue.id))
      record_audit("undo", issue, issue.state, last.from_state, nil)
      Logger.info("Director undid #{last.move} issue_id=#{issue.id} issue_identifier=#{issue.identifier} state=#{last.from_state}")
      request_refresh(issue, opts)

      {:ok,
       %{
         move: "undo",
         undone: Atom.to_string(last.move),
         issue_id: issue.id,
         issue_identifier: issue.identifier,
         from_state: issue.state,
         to_state: last.from_state
       }}
    end
  end

  # A Decide that moved nothing takes no state back.
  defp undo_state(issue, %{from_state: from_state, to_state: to_state}) do
    if same_state?(from_state, to_state), do: :ok, else: update_state(issue, from_state, :undo)
  end

  # A Decide's answer is taken back with it: the Question is open again, pausing the ticket on it,
  # and its label follows (`SymphonyElixir.Pauses.Projector`). The reply and the
  # Decisions entry stay, as the comment a move posted does, but the answer no longer counts: the
  # Question keeps it as taken back, so the PR watcher's read drops its entry
  # (`SymphonyElixir.Questions.answers/2`). The Inbox lists the Question open again.
  defp reopen(issue, %{question_id: id}) do
    if plan_published?(issue, id), do: :ok, else: reopen_question(issue, id)
  end

  defp reopen(_issue, _last), do: :ok

  # The answer let the ticket's plan be published (`SymphonyElixir.Conductor.PlanTrace`): nothing waits
  # on it any more, so the question stays answered and pauses nothing.
  defp plan_published?(issue, id) do
    asked = Questions.answered({:ticket, issue.repo_key, issue.id})
    Enum.any?(asked, &(&1.id == id and PlanTrace.loop_question?(&1))) and TicketPlan.groomed?(issue.id)
  end

  defp reopen_question(issue, id) do
    with {:ok, _question} <- reopened(Questions.reopen({:ticket, issue.repo_key, issue.id}, id, by: Pauses.director()), issue), do: :ok
  end

  defp reopened({:ok, question}, _issue), do: {:ok, question}
  defp reopened({:error, reason}, issue), do: {:error, {:store, ErrorSentence.describe_failure("Symphony could not reopen the question on #{issue.identifier}.", reason)}}

  @doc "The comment `:restart` posts: what the full reset did, then the Director's reason."
  @spec restart_comment(String.t(), String.t()) :: String.t()
  def restart_comment(identifier, reason) when is_binary(identifier) and is_binary(reason) do
    "Restarted by the Director: #{identifier} starts again from main — its pull requests are closed and its workspace is gone.\n\n#{reason}"
  end

  @doc "The comment `:backlog` posts with the Director's note."
  @spec backlog_comment(String.t()) :: String.t()
  def backlog_comment(note) when is_binary(note), do: "Moved to Backlog by the Director:\n\n#{note}"

  @doc "The comment `:cancel` posts on the pull request it closes: the cancel, then the Director's note."
  @spec cancel_pr_comment(String.t(), String.t() | nil) :: String.t()
  def cancel_pr_comment(identifier, nil) when is_binary(identifier), do: "Closed: the Director cancelled #{identifier}."
  def cancel_pr_comment(identifier, note) when is_binary(identifier) and is_binary(note), do: cancel_pr_comment(identifier, nil) <> "\n\n" <> note

  @doc "The comment `:unblock` posts: the hold is cleared and the ticket continues in place."
  @spec unblock_comment(String.t()) :: String.t()
  def unblock_comment(identifier) when is_binary(identifier),
    do: "Unblocked by the Director: #{identifier} continues in place."

  @doc "The reply `:decide` posts under the request: each question with the option the Director picked."
  @spec decide_comment([pick()]) :: String.t()
  def decide_comment(picks) when is_list(picks), do: Request.render_decision(picks)

  defp validate_input(:restart, input) do
    if present?(input[:reason]), do: :ok, else: {:error, {:invalid, "reason is required"}}
  end

  defp validate_input(:move, input) do
    if present?(input[:to]), do: :ok, else: {:error, {:invalid, "to is required"}}
  end

  defp validate_input(:decide, input) do
    cond do
      not (is_list(input[:picks]) and input[:picks] != [] and Enum.all?(input.picks, &valid_pick?/1)) -> invalid_picks()
      not (present?(input[:question_id]) or present?(input[:request_comment_id])) -> {:error, {:invalid, "question_id or request_comment_id is required"}}
      not valid_decide_move?(input[:move]) -> {:error, {:invalid, "move must be one of #{@decide_targets |> Map.keys() |> Enum.map_join(", ", &to_string/1)}, or left out"}}
      true -> :ok
    end
  end

  defp validate_input(_move, _input), do: :ok

  defp invalid_picks, do: {:error, {:invalid, "picks must list each decision's question and answer"}}

  defp valid_decide_move?(nil), do: true
  defp valid_decide_move?(move) when is_binary(move), do: Map.has_key?(@decide_targets, String.downcase(String.trim(move)))
  defp valid_decide_move?(_move), do: false

  defp valid_pick?(%{question: question, answer: answer}), do: present?(question) and present?(answer)
  defp valid_pick?(_pick), do: false

  # The ticket as Symphony's record holds it (`SymphonyElixir.TicketRecord`), under its record's repo:
  # its holds, signals and guard moves live there (TP-1566). A ticket with no record is not found.
  defp fetch_issue(identifier, opts) do
    case TicketRecord.fetch(identifier, Keyword.take(opts, [:store])) do
      {:ok, %Issue{} = issue} -> {:ok, issue}
      {:error, :ticket_record_not_found} -> {:error, :issue_not_found}
      {:error, reason} -> {:error, {:store, ErrorSentence.describe_failure("Symphony could not read #{identifier}'s record.", reason)}}
    end
  end

  # The state a move takes the ticket to (nil when it stays), or why the workflow doesn't allow it.
  defp target(:restart, issue, _settings) do
    with :ok <- guard(:restart, issue), do: {:ok, @in_progress_state}
  end

  defp target(:backlog, issue, _settings) do
    with :ok <- guard(:backlog, issue), do: {:ok, @backlog_state}
  end

  # The one guard (`SymphonyElixir.TicketMoves`), which the ticket read's `moves` also answers from.
  defp guard(move, issue) do
    case TicketMoves.check(move, TicketMoves.issue_facts(issue)) do
      :ok -> :ok
      {:error, reason} -> conflict(reason)
    end
  end

  defp conflict(message), do: {:error, {:conflict, message}}

  # The reset runs before the comment and the move, so a failure stops the move: the Inbox shows
  # what GitHub or Linear refused, and the ticket stays where it is until the person tries again.
  defp apply_move(:restart, issue, to_state, input, opts) do
    case Restart.perform(issue, restart_opts(opts)) do
      :ok ->
        clear_restarted_hold(issue)
        withdraw_lapsed(issue, :restart, opts)
        comment_then_move(:restart, issue, restart_comment(issue.identifier, String.trim(input[:reason])), to_state, opts)

      {:error, {:restart, message}} ->
        {:error, {:restart, "#{issue.identifier} was not restarted: #{message}" <> stopped_note(input[:run_stopped])}}
    end
  end

  # The move stops the ticket's run, so the questions it asked are withdrawn once the move is made.
  defp apply_move(:backlog, issue, to_state, input, opts) do
    comment = if present?(input[:note]), do: backlog_comment(String.trim(input.note))

    with {:ok, _comment} = moved <- comment_then_move(:backlog, issue, comment, to_state, opts) do
      withdraw_lapsed(issue, :backlog, opts)
      moved
    end
  end

  defp stopped_note(true), do: "; its run was ended, so it stays stopped until you restart or unblock it"
  defp stopped_note(_stopped), do: ""

  # The questions the move ends are withdrawn with its reason (`Questions.withdraw_lapsed/3`), their
  # requests answered `## Action withdrawn`.
  defp withdraw_lapsed(issue, lapse, opts) do
    {:ok, _withdrawn} = Questions.withdraw_lapsed({:ticket, issue.repo_key, issue.id}, lapse, Keyword.take(opts, [:store, :inbox]))
    :ok
  end

  # The attempt a dispatch loop held is the one Restart throws away, so the
  # question it paused the ticket on is answered "Start it over from main" (a reason set when that
  # question could not be asked goes too), and the ticket starts again with its count at zero; an
  # operator's stop is released by the Restart that starts the ticket over. A block report's question
  # has no such option and stays, as it always has. A write the store refuses is reported; the
  # restart stands, and Unblock still lifts it.
  defp clear_restarted_hold(issue) do
    ticket = ticket(issue)

    ticket |> Pauses.release_stop(by: Pauses.director()) |> log_failed("Restarted #{issue.identifier} but couldn't clear its stop")
    ticket |> answer_held(Questions.held(ticket), DispatchLoop.option_label(:restart)) |> log_failed("Restarted #{issue.identifier} but couldn't answer its question")
    ticket |> Pauses.clear_reasons(&loop_reason?/1, by: Pauses.director()) |> log_failed("Restarted #{issue.identifier} but couldn't clear its pause")
  end

  # The reason a dispatch loop or a park paused the ticket on when its question could
  # not be asked (`SymphonyElixir.Orchestrator`, `SymphonyElixir.AgentRunner`).
  defp loop_reason?(%{kind: :environment, waits_on: %{condition: condition}}), do: condition in [DispatchLoop.hold_type(), Handoff.missing_signal(), IdlePark.signal_reason()]
  defp loop_reason?(_reason), do: false

  # The held question answered with its option labelled `label`; one without it, or none, is left.
  # The question was read open just before, so a refused answer is the store's failure.
  defp answer_held(ticket, %{id: id, options: options}, label) do
    if Enum.any?(options, &(&1.label == label)),
      do: with({:ok, _question} <- Questions.answer(ticket, id, label, by: Pauses.director()), do: :ok),
      else: :ok
  end

  defp answer_held(_ticket, nil, _label), do: :ok

  defp ticket(issue), do: {:ticket, issue.repo_key, issue.id}

  defp clear_stop(issue), do: Pauses.release_stop(ticket(issue), by: Pauses.director())

  # The record takes the canceled state first and Linear follows (`DecisionMove.perform/4`); a team
  # with neither spelling leaves the record where it was and refuses the move. A move Linear refuses
  # otherwise stands on the record, marked for the reconciler to project, so the rest of the cancel
  # goes on: the run is stopped, the pull request closed, the workspace removed (the ticket ended),
  # the questions, holds and pauses cleared.
  defp cancel(issue, note, opts) do
    with :ok <- guard(:cancel, issue),
         :ok <- refute_dependents(issue),
         {:ok, to_state} <- cancel_in_linear(issue) do
      stopped? = stop_run(issue, opts)
      closed = close_cancelled_pull_requests(issue, note, opts)
      remove_cancelled_workspace(issue, to_state, opts)
      clear_cancelled(issue, to_state, opts)

      TicketSignals.record_event(
        issue.repo_key,
        issue.id,
        "ticket.cancelled",
        %{from: issue.state, to: to_state, note: note, run_stopped: stopped?, pull_requests_closed: closed},
        actor: mover(opts)
      )

      finish(:cancel, issue, to_state, nil, opts, %{}, moved_by(opts))
    end
  end

  # A ticket other open tickets depend on is not cancelled until those dependencies are removed
  # (`TicketMoves.check(:cancel)` with its `dependents`, read from every record of the run store).
  defp refute_dependents(issue) do
    records = List.wrap(with({:error, _reason} <- RunStore.list_all_ticket_states(), do: []))
    terminal = MapSet.new(Config.settings!().tracker.terminal_states, &(&1 |> String.trim() |> String.downcase()))
    facts = issue |> TicketMoves.issue_facts() |> Map.put(:dependents, DependsOn.dependents(issue.id, records, terminal))

    case TicketMoves.check(:cancel, facts) do
      :ok -> :ok
      {:error, reason} -> conflict(reason)
    end
  end

  defp cancel_in_linear(issue) do
    case DecisionMove.perform(issue.repo_key, issue.id, %{to: @canceled_state}, issue_identifier: issue.identifier) do
      {:ok, to_state} ->
        record_move_signal(issue, :cancel, to_state)
        {:ok, to_state}

      {:error, :state_not_found} ->
        conflict("#{issue.identifier}'s team has no Canceled state, so it can't be cancelled")

      {:error, reason} ->
        Logger.warning("Cancelled #{issue.identifier} on its record; Linear refused the move, projected again by the reconciler: #{inspect(reason)}")
        {:ok, @canceled_state}
    end
  end

  # The run is stopped as `/control/stop` stops it, and the stop's pause stays until the reset is
  # done: Restart's `clear_restarted_hold/1` releases it, and a failed reset leaves the ticket
  # stopped rather than dispatched onto a half-reset workspace. True when a run was stopped.
  defp stop_restarted_run(issue, opts),
    do: match?({:ok, %{stopped: true}}, Orchestrator.stop_running(Keyword.get(opts, :orchestrator, Orchestrator), issue.id))

  # The run is stopped as `/control/stop` stops it, then the stop's pause and hold are lifted: the
  # ticket is cancelled, not stopped. The hold the stop writes in a task finds no pause when it lands,
  # so the orchestrator clears it again. True when a run was stopped.
  defp stop_run(issue, opts) do
    case Orchestrator.stop_running(Keyword.get(opts, :orchestrator, Orchestrator), issue.id) do
      {:ok, %{stopped: true}} ->
        _ = clear_stop(issue)
        true

      _nothing_stopped ->
        false
    end
  end

  # A cancelled ticket ended, so its workspace goes (`WorkspaceRemoval`'s `:terminal`), whether a run
  # was working in it or not: the stop keeps a workspace, and no reconcile sees a ticket no run holds.
  # It is queued after the stop, so the removal waits for the run's teardown, and after the pull
  # requests closed, so the `before_remove` hook finds none open to close again.
  defp remove_cancelled_workspace(issue, to_state, opts) do
    remove = Keyword.get(opts, :remove_workspace, &WorkspaceRemoval.remove/3)
    workspace = %{id: issue.id, identifier: issue.identifier, repo_key: issue.repo_key, labels: issue.labels, state: to_state}
    _ = remove.(workspace, nil, :terminal)
    :ok
  end

  # Each open pull request of the ticket closes with the Director's note as its comment. A pull
  # request GitHub won't read or close is logged: the ticket is cancelled whatever GitHub says, and
  # the PR watcher sees the PR of a terminal ticket. Returns the pull requests closed.
  defp close_cancelled_pull_requests(issue, note, opts) do
    github = Keyword.get(opts, :github, PullRequest)
    comment = cancel_pr_comment(issue.identifier, note)

    for pr_url <- TicketPullRequest.current_urls(issue),
        close_open_pull_request(github, issue, pr_url, comment) == :ok,
        do: pr_url
  end

  defp close_open_pull_request(github, issue, pr_url, comment) do
    with {:ok, activity} <- github.fetch_activity(pr_url, []),
         true <- same_state?(activity[:state], "OPEN"),
         :ok <- github.close(pr_url, comment: comment) do
      Logger.info("Cancel closed pull request issue_id=#{issue.id} issue_identifier=#{issue.identifier} pr_url=#{pr_url}")
      :ok
    else
      false ->
        :not_open

      {:error, reason} ->
        Logger.warning("Cancelled #{issue.identifier} but couldn't close #{pr_url}: #{inspect(reason)}")
        :error
    end
  end

  # Nothing waits on a cancelled ticket: its open questions are withdrawn with the cancel's reason,
  # then every pause reason left is cleared. Best-effort: a clear the store refuses is logged, and
  # the ticket is terminal whatever it still carries.
  defp clear_cancelled(issue, to_state, opts) do
    withdraw_lapsed(issue, {:terminal, to_state}, opts)
    issue |> ticket() |> Pauses.clear_reasons(fn _reason -> true end, by: Pauses.director()) |> log_failed("Cancelled #{issue.identifier} but couldn't clear its pause")
  end

  @doc """
  The phases a free move (`:move`) may put a ticket in, as the workflow `settings` name them: the
  machine's phases in board order (`SymphonyElixir.StateMachine.phases/1`), each once.
  """
  @spec phases(Schema.t()) :: [String.t()]
  def phases(%Schema{} = settings), do: for(%{name: name} <- StateMachine.phases(settings), do: name)

  # The free move: the target is checked, then the record and Linear move. The phase the ticket
  # leaves is the record's (the ticket was read from it), not the one Linear shows: the two part when
  # Linear refused a move, and the record is the truth. A move to where the record is answers it
  # without writing anything.
  defp free_move(issue, to, note, opts) do
    settings = Config.settings!()

    with {:ok, to_state} <- repo_phase(issue, to, settings),
         {:moves?, true} <- {:moves?, not same_state?(issue.state, to_state)},
         :ok <- waits_on_sub_tickets(issue, to_state, settings) do
      make_free_move(issue, to_state, note, settings, opts)
    else
      {:moves?, false} -> {:ok, unmoved(issue)}
      {:error, _reason} = error -> error
    end
  end

  # A ticket waits on its sub-tickets only when it has them all: with none, it would close with
  # nothing built, and one whose split is half made would close without the rest (MA-21).
  defp waits_on_sub_tickets(%Issue{} = issue, to_state, settings) do
    waiting = SubIssueWait.state(settings)

    cond do
      is_nil(waiting) or not same_state?(to_state, waiting) -> :ok
      issue.sub_issues in [[], nil] -> conflict("#{issue.identifier} has no sub-tickets, so it can't move to #{to_state}")
      not Tree.split_made?(issue.id) -> conflict("#{issue.identifier}'s plan splits it into sub-tickets that don't all exist yet, so it can't move to #{to_state}")
      true -> :ok
    end
  end

  defp repo_phase(issue, to, settings) do
    phases = phases(settings)

    case Enum.find(phases, &same_state?(&1, to)) do
      nil -> conflict("#{to} is not a phase of #{issue.identifier}'s workflow; it names #{Enum.join(phases, ", ")}")
      phase -> {:ok, phase}
    end
  end

  defp unmoved(issue) do
    %{
      move: "move",
      issue_id: issue.id,
      issue_identifier: issue.identifier,
      from_state: issue.state,
      to_state: issue.state,
      moved: false,
      commented: false,
      undo_window_ms: nil
    }
  end

  defp make_free_move(issue, to_state, note, settings, opts) do
    with :ok <- free_move_in_linear(issue, to_state) do
      release_loop(issue)
      if mover(opts) == @director, do: release_moved_stop(issue)
      stopped? = stop_moved_run(issue, to_state, settings, opts)

      TicketSignals.record_event(issue.repo_key, issue.id, "ticket.moved", %{from: issue.state, to: to_state, note: note, run_stopped: stopped?}, actor: mover(opts))

      finish(:move, issue, to_state, nil, opts, %{}, moved_by(opts))
    end
  end

  # A person's move ends the run that works on the phase the ticket left; the Conductor's own move of a
  # ticket ends one only into Backlog or a closed phase, as its turns stop a run themselves. A phase that
  # dispatches starts its own run.
  defp stop_moved_run(issue, to_state, settings, opts) do
    cond do
      stops_run?(to_state, settings) -> stop_run(issue, opts)
      mover(opts) == @director -> match?({:ok, %{stopped: true}}, Orchestrator.stop_running(Keyword.get(opts, :orchestrator, Orchestrator), issue.id, by: :move))
      true -> false
    end
  end

  # Who made a free move or a cancel (`by:`): the Director, the Conductor's turn that ruled it, or Symphony itself.
  defp mover(opts) do
    case Keyword.get(opts, :by) do
      {:conductor, run_id} -> {:agent, run_id, "conductor"}
      :symphony -> :machine
      nil -> @director
    end
  end

  defp moved_by(opts) do
    case Keyword.get(opts, :by) do
      {:conductor, run_id} -> %{by: "Conductor", run_id: run_id}
      :symphony -> %{by: "Symphony"}
      nil -> %{}
    end
  end

  # The record takes the phase first (`TransitionGuard.perform/4`); a refused Linear write stands on
  # it, marked for the reconciler. A state the team doesn't have leaves the record where it was, and
  # so does the guard's refusal of a plan with open checks, made before the record is written: both
  # are conflicts, and nothing is stopped or recorded. (The guard's other refusals, a retired state
  # and an unresolved target, can't reach here: `repo_phase/3` takes only the workflow's phases.)
  defp free_move_in_linear(issue, to_state) do
    case update_state(issue, to_state, :move) do
      :ok ->
        :ok

      {:error, {:linear, :state_not_found}} ->
        conflict("#{issue.identifier}'s team has no #{to_state} state, so it can't move there")

      {:error, {:linear, {:open_checks, ids}}} ->
        conflict("#{issue.identifier}'s plan has open checks #{Enum.join(ids, ", ")}, so it can't move to #{to_state}")

      {:error, {:linear, reason}} ->
        Logger.warning("Moved #{issue.identifier} to #{to_state} on its record; Linear refused the move, projected again by the reconciler: #{inspect(reason)}")
        :ok
    end
  end

  # A person moving the ticket is the answer to a dispatch loop's or a park's
  # "it looks stuck": the question is answered "Run it again", which empties the counted runs, and
  # the reason set when it couldn't be asked goes. A block report's question and every other reason
  # stay. Best-effort: the move stands, and Unblock still lifts what is left.
  defp release_loop(issue) do
    ticket = ticket(issue)

    held = Questions.held(ticket)
    ticket |> answer_held(held, loop_unblock_label(held)) |> log_failed("Moved #{issue.identifier} but couldn't answer its question")
    ticket |> Pauses.clear_reasons(&released_by_move?/1, by: Pauses.director()) |> log_failed("Moved #{issue.identifier} but couldn't clear its pause")
    # An answer the Conductor was reading for a run on a host goes down to it now.
    RunQuestions.release(ticket)
  end

  # A person who moves a stopped ticket has it go on from there.
  defp release_moved_stop(issue), do: issue |> clear_stop() |> log_failed("Moved #{issue.identifier} but couldn't clear its stop")

  # A move releases a loop's reasons, and the wait on the Conductor reading an answer: the move is
  # what the answer asked for.
  defp released_by_move?(reason), do: loop_reason?(reason) or ConductorMessage.reading_reason?(reason)

  defp stops_run?(to_state, settings), do: same_state?(to_state, @backlog_state) or Enum.any?(settings.tracker.terminal_states, &same_state?(&1, to_state))

  # A best-effort write that failed is reported with what it was for; the move stands.
  defp log_failed(written, what), do: with({:error, reason} <- written, do: Logger.warning("#{what}: #{inspect(reason)}"))

  # Unblock lifts the ticket in place: the question it is paused on is answered with its Unblock
  # option, then every reason the Director may release is cleared (`SymphonyElixir.Pauses`, which
  # projects the `Blocked` label), so the ticket keeps its phase and the next poll dispatches it
  # again — for a loop, with its count started again. A wait on competing pull requests first has the
  # PR watcher release its competitors, so the next read doesn't wait on them again. A wait on a
  # self-heal fix ticket is released too (`Pauses.person_releasable?/1`); a wait on a blocker lifts on
  # its own and stays. A ticket with nothing to release is refused,
  # unless the Director has just answered its question (`answered?`). A ticket an idle run parked
  # goes back to its phase first (`resume_parked/4`).
  defp unblock(%Issue{} = issue, opts, answered?) do
    case IdlePark.parked_from(issue.state, ticket_signals(issue, opts)) do
      {:ok, from_state} -> resume_parked(issue, from_state, opts)
      :none -> unblock_in_place(issue, opts, answered?)
    end
  end

  defp unblock_in_place(issue, opts, answered?) do
    ticket = ticket(issue)
    reasons = pause_reasons(ticket)
    held = Questions.held(ticket)
    landing? = Enum.any?(reasons, &Competitors.landing_reason?/1)

    if answered? or TicketMoves.unblockable?(reasons, held != nil) do
      if landing?, do: release_competitors(issue, opts)
      release = Keyword.get(opts, :release, &release/2)
      lift(issue, fn -> release.(ticket, held) end, opts)
    else
      guard(:unblock, issue)
    end
  end

  # A block report's question is answered with its own option, "Unblock and run again"
  # (`TransitionGuard.block_report_question/1`); a dispatch loop's with "Run it
  # again", and a spent token budget's with "Give it another budget" (`SymphonyElixir.TokenBudget`).
  defp unblock_label(%{options: options}) do
    labels = Enum.map(options, & &1.label)
    Enum.find([TransitionGuard.unblock_option() | DispatchLoop.unblock_labels()], &(&1 in labels))
  end

  defp unblock_label(nil), do: nil

  # The Unblock option of a loop's, a park's or a spent budget's question, never a block report's.
  defp loop_unblock_label(%{options: options}), do: Enum.find_value(options, &(&1.label in DispatchLoop.unblock_labels() && &1.label))
  defp loop_unblock_label(nil), do: nil

  defp pause_reasons(ticket) do
    case Pauses.get(ticket) do
      {:ok, %{reasons: reasons}} -> reasons
      _none -> []
    end
  end

  # The held question first: its answer is what the Director picked, then the reasons they release.
  defp release(ticket, held) do
    with :ok <- answer_held(ticket, held, unblock_label(held)),
         {:ok, _pause} <- Pauses.clear_reasons(ticket, &Pauses.person_releasable?/1, by: Pauses.director()),
         # An answer the Conductor was reading for a run on a host goes down to it now.
         do: RunQuestions.release(ticket)
  end

  # A release that fails is reported: the hold still clears, and the watcher unlinks what it can on
  # its next read.
  defp release_competitors(issue, opts) do
    release = Keyword.get(opts, :release_competitors, &PrWatch.release_competitors/3)

    case release.(issue.repo_key, issue.id, store_opts(opts)) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Unblocked #{issue.identifier} but couldn't release its competing pull requests: #{inspect(reason)}")
    end
  end

  # A ticket an idle run parked (`SymphonyElixir.IdlePark`) goes back to the phase it was parked
  # from, its workspace and branch as they are, before its pause lifts, so no dispatch sees it
  # released in Backlog. Lifting it answers its question "Run it again", which empties the record's
  # counted runs; the refresh `finish/6` asks for dispatches it at once.
  defp resume_parked(issue, from_state, opts) do
    ticket = ticket(issue)
    held = Questions.held(ticket)
    release = Keyword.get(opts, :release, &release/2)

    with :ok <- update_state(issue, from_state, :unblock) do
      lift(issue, fn -> release.(ticket, held) end, resume_comment(issue.identifier, from_state), from_state, opts)
    end
  end

  defp resume_comment(identifier, from_state),
    do: "Unblocked by the Director: #{identifier} goes back to #{from_state} with its workspace and branch as they are."

  defp ticket_signals(issue, opts) do
    record = Keyword.get(opts, :store, RunStore).get_ticket_state(issue.id)
    if is_map(record), do: TicketState.signals(record), else: []
  end

  defp lift(issue, clear, opts), do: lift(issue, clear, unblock_comment(issue.identifier), nil, opts)

  defp lift(issue, clear, comment, to_state, opts) do
    case clear.() do
      :ok ->
        TicketSignals.record(issue.repo_key, issue.id, "unblocked", %{by: "the Director"})
        post_unblock_comment(issue, comment, to_state, opts)

      {:error, reason} ->
        {:error, {:store, ErrorSentence.describe_failure("Symphony could not lift the pause on #{issue.identifier}.", reason)}}
    end
  end

  # The hold is already cleared, so a comment Linear refuses is reported and does not undo it.
  defp post_unblock_comment(issue, comment, to_state, opts) do
    case post_comment(issue, comment) do
      :ok ->
        :ok

      {:error, {:linear, reason}} ->
        Logger.warning("Unblocked #{issue.identifier} but Linear refused the comment: #{inspect(reason)}")
        :ok
    end

    finish(:unblock, issue, to_state, comment, opts)
  end

  # Decide answers a decision request's Question, which ends its pause reason, so the ticket
  # continues at once; the reply under the request comment and the Decisions entry are its
  # projections. The move the decision directs — when it directs one — goes through the guard.
  #
  # A merge confirmation's Question carries the move confirming performs (`SymphonyElixir.MergeConfirmation`),
  # as a Code Review escalation's carries its QA state, so an answer that picks that option moves
  # the ticket exactly as it would with manual review off, and one that picks nothing moves nothing.
  # Any other decision moves the ticket when the picked option carries a move
  # (`SymphonyElixir.DecisionMove`); an explicit `:move` (the Inbox's Send to Rework) directs its
  # own move instead.
  defp decide(%Issue{} = issue, input, opts) do
    case deciding(issue, input) do
      {:held, question} -> decide_held_question(issue, question, input, opts)
      {:already_decided, question} -> already_decided(issue, question)
      %{} = question -> answer(issue, input, question, decide_target(input[:move], picked_move(question, input.picks)), opts)
      {:error, _reason} = error -> error
    end
  end

  # The Question the Director answers: the one `question_id` names, open, whatever asked it and
  # whether or not anything pauses the ticket on it (one Unblock answers, `Questions.held/1`, does
  # what its option asks); else the newest decision request the ticket waits on
  # (`Questions.deciding/1`). An unknown or closed Question is refused, naming which.
  defp deciding(issue, input) do
    ticket = ticket(issue)

    case blank_to_nil(input[:question_id]) do
      nil -> Questions.deciding(ticket) || guard(:answer, issue)
      id -> named_question(issue, ticket, String.trim(id))
    end
  end

  defp named_question(issue, ticket, id) do
    case Questions.find(ticket, id) do
      nil -> conflict("#{issue.identifier} has no question #{id}")
      %{state: :open} = question -> if Questions.held_question?(question), do: {:held, question}, else: question
      %{state: :answered} = question -> {:already_decided, question}
      %{state: state} -> conflict("#{issue.identifier}'s question #{id} is #{state}, not open")
    end
  end

  # The Inbox answers a question Unblock answers (a dispatch loop's, a park's, a
  # block report's) with Decide, as it answers any question: its first pick is the answer, and the
  # option it picked does what `answer_held_question/4` says.
  defp decide_held_question(issue, question, %{picks: [%{answer: answer} = pick | _picks]}, opts),
    do: answer_and_act(issue, question.id, String.trim(answer), blank_to_nil(Map.get(pick, :option)), opts)

  # The move a decision makes: the Director's explicit move, else the one the Question or the picked
  # option carries (a merge confirmation's `Merging`, a Code Review escalation's QA state, QA's
  # merge without a result). nil when the decision moves nothing.
  defp decide_target(nil, carried), do: carried
  defp decide_target(move, _carried), do: %{to: Map.fetch!(@decide_targets, String.downcase(String.trim(move)))}

  # The target is resolved before anything is written: a decision directing a move into a state the
  # repo has not configured is refused while the Question is still open, rather than answered and
  # the move left to fail with the ticket in place.
  #
  # The answer is the Question's first (`SymphonyElixir.Questions.answer/4`), before any Linear
  # request; the reply, the recorded decision and the move follow from it. A reply Linear
  # refuses is marked pending on the record, and the reconciler posts it and records the decision
  # once Linear answers (`project_answer/5`).
  defp answer(issue, input, deciding, directed, opts) do
    if match?(%{to: to} when is_binary(to), directed) and String.trim(directed.to) == "" do
      {:error, {:invalid, "#{issue.identifier}'s decision moves it to a state not configured for repo #{issue.repo_key}; the question stays open"}}
    else
      picks = Enum.map(input.picks, &%{question: String.trim(&1.question), answer: String.trim(&1.answer), option: blank_to_nil(Map.get(&1, :option))})

      with {:ok, question} <- answer_deciding(issue, input, deciding, picks, directed, opts) do
        stop_asking_run(issue, question, opts)
        project_decision(issue, input, question, recorded_option(picks, question), directed, opts)
      end
    end
  end

  # A pick of an option that pauses the ticket (`pause`, a run's question) stops the run as the
  # Director's Stop does: the ticket waits on their Unblock, its workspace kept, and the run that
  # asked is handed no answer (`SymphonyElixir.Questions.answer/4`). A pick that sends its pull request
  # back to review stops it as a move of theirs does, with no pause.
  defp stop_asking_run(issue, question, opts) do
    orchestrator = Keyword.get(opts, :orchestrator, Orchestrator)

    cond do
      Questions.paused_by_pick?(question) -> Orchestrator.stop_running(orchestrator, issue.id, free_slot: true)
      Questions.returned_by_pick?(question) and ConductorMessage.run_question?(question) -> Orchestrator.stop_running(orchestrator, issue.id, by: :move)
      true -> :ok
    end
  end

  # While the pause projector owns the replies, the answered Question's reply is its projection,
  # posted when the answer committed (`SymphonyElixir.Pauses.Projector`): nothing is posted here.
  defp project_decision(issue, input, question, picks, directed, opts) do
    if Projector.owns?(),
      do: projected_decision(issue, input, question, picks, directed, opts),
      else: reply_decision(issue, input, question, picks, directed, opts)
  end

  defp projected_decision(issue, input, question, picks, directed, opts) do
    record_decision(issue, request_comment_id(issue, input, question) || question.id, question, picks)
    decision_move(issue, directed, decide_comment(picks), %{question_id: question.id}, opts)
  end

  defp reply_decision(issue, input, question, picks, directed, opts) do
    comment = decide_comment(picks)
    comment_id = request_comment_id(issue, input, question)

    case reply(issue, comment_id, comment) do
      :ok ->
        record_decision(issue, comment_id || question.id, question, picks)
        decision_move(issue, directed, comment, %{question_id: question.id}, opts)

      {:error, reason} ->
        Logger.warning("Answered #{issue.identifier}'s question; Linear refused the reply, posted once Linear answers: #{inspect(reason)}")
        TicketSignals.mark_projection(issue.repo_key, issue.id, {:question_answer, question.id, comment_id}, reason)
        decision_move(issue, directed, nil, %{question_id: question.id}, opts)
    end
  end

  # The Question the request asks, answered with the Director's picks: the one the Inbox row names
  # (`question_id`), else the one the row of the request comment names, else the one the ticket
  # waits on. A Question the record doesn't hold is refused, never answered as nothing.
  # The answer to a question a run asked then goes to the ticket's Conductor (`read_by_conductor/2`).
  defp answer_deciding(issue, input, deciding, picks, directed, opts) do
    id = blank_to_nil(input[:question_id]) || row_question_id(issue, input[:request_comment_id]) || deciding.id
    conductor? = is_nil(directed) and ConductorMessage.due?(issue.id, Keyword.get(opts, :conductor, []))

    with {:ok, question} <- answer_decision(issue, id, Enum.map_join(picks, " / ", & &1.answer), picked_option(input.picks), conductor?) do
      if read_by_conductor(question, conductor?), do: conduct_answer(issue, question, opts)
      {:ok, question}
    end
  end

  # The reply names the option the answered Question recorded (its label, whether the pick named it
  # by label or number); several picks keep what each named.
  defp recorded_option([pick], question), do: [%{pick | option: Questions.option_label(question) || pick.option}]
  defp recorded_option(picks, _question), do: picks

  # The option one pick names beside its own words; nil for several picks or none named.
  defp picked_option(picks), do: if(match?([_pick], picks), do: blank_to_nil(Map.get(hd(picks), :option)))

  defp answer_decision(issue, id, text, option, conductor?) do
    case Questions.answer({:ticket, issue.repo_key, issue.id}, id, text, by: Pauses.director(), option: option, then_pause: &read_by_conductor(&1, conductor?)) do
      {:ok, question} -> {:ok, question}
      {:error, reason} -> answer_refused(issue, id, reason)
    end
  end

  # The request comment the reply goes under: the one the Director answered, else the one the Inbox
  # row of the Question lists. nil when neither is known: the reply is then a comment on the ticket.
  defp request_comment_id(issue, input, question) do
    blank_to_nil(input[:request_comment_id]) || row_comment_id(issue, question.id)
  end

  defp reply(issue, nil, comment), do: with({:error, {:linear, reason}} <- post_comment(issue, comment), do: {:error, reason})
  defp reply(issue, comment_id, comment), do: reply_to_request(issue, comment_id, comment)

  # The ticket's request comments, each with the Question it asks, as its record keeps them (the pause
  # projector wrote or found each one): what the Inbox row of the Question names. No Linear read.
  # A Decide names its Question or the request comment (`validate_input/2`), so a comment id is here.
  defp row_question_id(issue, comment_id) when is_binary(comment_id), do: issue |> rows() |> Enum.find_value(&(&1.comment_id == comment_id && &1.question_id))

  defp row_comment_id(issue, question_id), do: issue |> rows() |> Enum.find_value(&(&1.question_id == question_id && &1.comment_id))

  defp rows(issue) do
    case RunStore.get_ticket_state(issue.id) do
      %{projected: %{comments: %{} = comments}} ->
        for {question_id, %{comment: comment_id}} <- comments,
            is_binary(comment_id),
            do: %{comment_id: comment_id, question_id: question_id}

      _none ->
        []
    end
  end

  @doc """
  Projects the answer to the question `question_id` on the ticket `issue_id` that Linear refused when
  the Director gave it (`move/4`'s `:decide`, marked pending as `{:question_answer, id, comment_id}`):
  the reply under the request comment `comment_id` (a comment on the ticket when nil), then the
  answer among the ticket's recorded decisions. Called by the reconciler
  (`SymphonyElixir.TicketObservation`) once Linear answers. `opts[:tracker]` overrides the tracker.
  Returns `{:error, reason}` when Linear refuses the reply again. While the pause projector owns the
  replies (`SymphonyElixir.Pauses.Projector.owns?/0`), the ticket's projection is applied instead,
  which posts the reply once.
  """
  @spec project_answer(String.t(), String.t(), String.t(), String.t() | nil, keyword()) :: :ok | {:error, term()}
  def project_answer(repo_key, issue_id, question_id, comment_id, opts \\ []) do
    if Projector.owns?(),
      do: Projector.project_now({:ticket, repo_key, issue_id}, Keyword.take(opts, [:tracker])),
      else: reply_answer(repo_key, issue_id, question_id, comment_id, opts)
  end

  defp reply_answer(repo_key, issue_id, question_id, comment_id, opts) do
    case Questions.find({:ticket, repo_key, issue_id}, question_id) do
      %{state: :answered, answer: %{text: text}} = question ->
        tracker = Keyword.get(opts, :tracker, Tracker)
        picks = [%{question: question.question, answer: text, option: Questions.option_label(question)}]
        comment = decide_comment(picks)
        issue = %Issue{id: issue_id, repo_key: repo_key}

        with :ok <- projected_reply(tracker, issue_id, comment_id, comment) do
          record_decision(issue, comment_id || question.id, question, picks, tracker: tracker)
        end

      _not_answered ->
        :ok
    end
  end

  defp projected_reply(tracker, issue_id, nil, comment), do: tracker.create_comment(issue_id, comment)
  defp projected_reply(tracker, issue_id, comment_id, comment), do: tracker.create_reply(issue_id, comment_id, comment)

  # The answer goes into the ticket's scope now, so the run the answer lets through reads it.
  # Best-effort: the answer is already on the Question. A pick of an option that unlocks protected
  # paths records them, read from the Question (`SymphonyElixir.PathUnlock.picked_paths/2`).
  # The answer to the plan's own loop (`SymphonyElixir.Conductor.PlanTrace`) is no decision: it says how the loop
  # goes on, and a reviewer that read it as one would let the gaps it speaks of pass.
  defp record_decision(issue, request_comment_id, decision, picks, opts \\ []) do
    if PlanTrace.loop_question?(decision),
      do: :ok,
      else: write_decision(issue, request_comment_id, decision, picks, opts)
  end

  defp write_decision(issue, request_comment_id, decision, picks, opts) do
    title = Map.get(decision, :title)
    question = Map.get(decision, :question) || Enum.map_join(picks, " / ", & &1.question)
    answers = Enum.map(picks, & &1.answer)
    # The option picked beside the person's words unlocks its paths, never the words.
    unlocks = PathUnlock.picked_paths(decision, Enum.map(picks, &(blank_to_nil(Map.get(&1, :option)) || &1.answer)))
    entry = Decisions.entry(request_comment_id, Date.utc_today(), title, question, Enum.join(answers, " / "), unlocks)
    _ = Decisions.record(issue.id, [entry], [repo_key: issue.repo_key] ++ opts)
    :ok
  end

  defp picked_move(question, picks) do
    answers = Enum.map(picks, &(blank_to_nil(Map.get(&1, :option)) || &1.answer))

    case MergeConfirmation.confirm_target(question) && MergeConfirmation.picked(question, answers) do
      {:ok, target} when is_binary(target) -> %{to: target}
      nil -> DecisionMove.picked(question, answers)
      _moves_nothing -> nil
    end
  end

  defp reply_to_request(issue, comment_id, comment) do
    case Tracker.create_reply(issue.id, comment_id, comment) do
      :ok -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # With nothing to move, the ticket continues in its phase: the Question is answered, so its pause
  # reason is gone and the next poll dispatches it again.
  defp decision_move(issue, nil, comment, undo, opts) do
    TicketSignals.record(issue.repo_key, issue.id, "decision returned", %{move: "decide", from: issue.state, to: issue.state})
    finish(:decide, issue, nil, comment, opts, undo)
  end

  # The decision is recorded, so a refused move is reported without taking it back: the ticket
  # continues in place, with the decision on it.
  defp decision_move(issue, directed, comment, undo, opts) do
    case DecisionMove.perform(issue.repo_key, issue.id, directed, issue_identifier: issue.identifier) do
      {:ok, to_state} ->
        release_moved_stop(issue)
        record_move_signal(issue, :decide, to_state)
        finish(:decide, issue, to_state, comment, opts, undo)

      {:error, reason} ->
        decision_move_refused(issue, directed.to, reason, comment, opts)
    end
  end

  defp decision_move_refused(issue, to_state, reason, comment, opts) do
    record_audit("decide", issue, issue.state, issue.state, comment, %{failed: "move", directed: to_state})
    request_refresh(issue, opts)

    partial(
      "recorded the decision on #{issue.identifier}, but Linear refused the move to " <>
        "#{to_state}; #{issue.identifier} continues in place. #{ErrorSentence.describe(reason)}"
    )
  end

  # The record takes the move before Linear's first write, the comment: Linear is its projection, so
  # a write Linear refuses leaves the record moved, is logged and is marked for the reconciler. Its
  # targets (Restart's In Progress, Backlog) end no ticket; a move that does goes through the guard.
  defp comment_then_move(move, issue, comment, to_state, opts) do
    :ok = TicketSignals.record_phase(issue.repo_key, issue.id, to_state)

    case maybe_post_comment(issue, comment, opts) do
      :ok -> move_after_comment(move, issue, comment, to_state, opts)
      error -> projection_refused(issue, to_state, error)
    end
  end

  defp move_after_comment(move, issue, comment, to_state, opts) do
    case update_state(issue, to_state, move) do
      :ok ->
        {:ok, comment}

      {:error, {:linear, reason}} when is_binary(comment) ->
        commented_without_move(move, issue, comment, to_state, reason, opts)

      error ->
        error
    end
  end

  defp projection_refused(issue, to_state, {:error, {:linear, reason}} = error) do
    Logger.warning(
      "Linear refused the Director move's comment; the record keeps the move issue_id=#{issue.id} " <>
        "issue_identifier=#{issue.identifier} to=#{to_state} reason=#{inspect(reason)}"
    )

    :ok = TicketSignals.mark_projection(issue.repo_key, issue.id, :phase, reason)
    error
  end

  defp maybe_post_comment(_issue, nil, _opts), do: :ok
  defp maybe_post_comment(issue, comment, _opts), do: post_comment(issue, comment)

  # Linear took the comment and refused the move: the record keeps the move, which the reconciler
  # projects to Linear again.
  defp commented_without_move(move, issue, comment, to_state, reason, _opts) do
    record_audit(Atom.to_string(move), issue, issue.state, issue.state, comment, %{failed: "move"})

    partial(
      "posted the comment on #{issue.identifier} and moved it to #{to_state} in Symphony, but Linear refused the move; " <>
        "Symphony moves it in Linear again on its own. #{ErrorSentence.describe(reason)}"
    )
  end

  defp partial(message), do: {:error, {:partial, message}}

  defp post_comment(issue, comment) do
    case Tracker.create_comment(issue.id, comment) do
      :ok -> :ok
      {:error, reason} -> {:error, {:linear, reason}}
    end
  end

  defp store_opts(opts), do: Keyword.take(opts, [:store])

  # Restart moves through its own signal, whose target the edge table owns (`In Progress`),
  # rather than a requested one: the ledger then names the move `restart`, as the design doc's
  # signal vocabulary does.
  defp update_state(issue, to_state, :restart) do
    case TransitionGuard.perform(issue.id, :restart, %{repo_key: issue.repo_key, issue_identifier: issue.identifier, settings: Config.settings!()}) do
      :ok ->
        record_move_signal(issue, :restart, to_state)
        :ok

      {:error, reason} ->
        {:error, {:linear, reason}}
    end
  end

  defp update_state(issue, to_state, move) do
    case TransitionGuard.perform(issue.id, :director_move, %{target: to_state, repo_key: issue.repo_key, issue_identifier: issue.identifier}) do
      :ok ->
        record_move_signal(issue, move, to_state)
        :ok

      {:error, reason} ->
        {:error, {:linear, reason}}
    end
  end

  # Best-effort recording of a Director move into the ticket's signals ledger (inert; a store
  # failure never changes the move). Runs only after the move has succeeded.
  defp record_move_signal(issue, move, to_state) do
    TicketSignals.record(issue.repo_key, issue.id, signal_name(move), %{
      move: Atom.to_string(move),
      from: issue.state,
      to: to_state
    })
  end

  defp signal_name(:restart), do: "restart"
  defp signal_name(_move), do: "decision returned"

  defp restart_opts(opts), do: Keyword.take(opts, [:github, :workspace, :agent_processes, :workspace_cleanup, :settings, :linear_client, :now, :linear_retry_opts])

  # A Decide that answered a Question is remembered whether or not it moved the ticket (`undo`):
  # Undo reopens the Question.
  # `extra` goes on the audit record and the `person.action` event (a restart's `run_stopped`).
  defp finish(move, issue, to_state, comment, opts, undo \\ %{}, extra \\ %{}) do
    name = Atom.to_string(move)
    record_audit(name, issue, issue.state, to_state || issue.state, comment, extra)
    Logger.info("Director move #{name} issue_id=#{issue.id} issue_identifier=#{issue.identifier} from=#{issue.state} to=#{to_state || issue.state}")
    undoable? = undoable_move?(move, to_state, undo)

    if undoable?, do: remember_move(move, issue, to_state || issue.state, undo, opts)
    request_refresh(issue, opts)

    {:ok,
     %{
       move: name,
       issue_id: issue.id,
       issue_identifier: issue.identifier,
       from_state: issue.state,
       to_state: to_state || issue.state,
       moved: to_state != nil,
       commented: comment != nil,
       undo_window_ms: if(undoable? and move != :restart, do: @undo_window_ms)
     }}
  end

  # An Unblock is not taken back: a parked ticket it moved back is dispatched at once.
  defp undoable_move?(move, to_state, undo), do: (to_state != nil or undo != %{}) and move != :unblock

  defp remember_move(move, issue, to_state, undo, opts) do
    entry = %{move: move, from_state: issue.state, to_state: to_state, at_ms: now_ms(opts)}
    Agent.update(server(opts), &Map.put(&1, issue.id, Map.merge(entry, undo)))
  end

  defp undoable(issue, opts) do
    case Agent.get(server(opts), &Map.get(&1, issue.id)) do
      nil ->
        conflict("there is no move on #{issue.identifier} to undo")

      # A restart closed the pull request and deleted the workspace; neither
      # comes back, so moving the ticket to its previous phase would strand it without its work.
      %{move: :restart} ->
        conflict("#{issue.identifier} was restarted; the pull request is closed and the workspace is gone, so it can't be undone")

      last ->
        cond do
          now_ms(opts) - last.at_ms > @undo_window_ms ->
            conflict("the move on #{issue.identifier} is more than #{div(@undo_window_ms, 1000)} s old; use Move to… on the ticket page instead")

          not same_state?(issue.state, last.to_state) ->
            conflict("#{issue.identifier} moved on to #{issue.state} since; use Move to… on the ticket page instead")

          true ->
            {:ok, last}
        end
    end
  end

  defp record_audit(move, issue, from_state, to_state, comment, extra \\ %{}) do
    %{
      event_type: "director_move",
      move: move,
      repo_key: issue.repo_key,
      issue_id: issue.id,
      issue_identifier: issue.identifier,
      from_state: from_state,
      to_state: to_state,
      comment: comment && String.slice(comment, 0, @comment_preview_chars)
    }
    |> Map.merge(extra)
    |> AuditLog.record()
    |> case do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Failed to record director_move audit event: issue_id=#{issue.id} reason=#{inspect(reason)}")
    end

    record_person_action(move, issue, from_state, to_state, Map.take(extra, [:run_stopped, :reason]))
  end

  # Each move the audit records is also the Director's action on the ticket's events, best effort.
  # A Decide records none: its answer is the `decision.recorded` that `SymphonyElixir.Decisions`
  # writes, a Cancel's is its `ticket.cancelled` and a free move's its `ticket.moved`. The control API authenticates one shared
  # token, so the actor is the Director.
  # A restart's also says whether it ended a run (`run_stopped`), and an Ask for Changes' or a
  # Rework's carries the person's `reason`.
  defp record_person_action(move, _issue, _from_state, _to_state, _details) when move in ["decide", "cancel", "move"], do: :ok

  # The ticket was read from its record, so it names the record's repo.
  defp record_person_action(move, %Issue{repo_key: repo_key, id: issue_id}, from_state, to_state, details) do
    payload = if move in ["unblock", "restart"], do: %{action: move}, else: %{action: "move", move: move}
    payload = payload |> Map.merge(%{from: from_state, to: to_state}) |> Map.merge(details)
    TicketSignals.record_event(repo_key, issue_id, "person.action", payload, actor: @director)
  end

  # The orchestrator polls the ticket's repo at once, so the Inbox and the dashboard follow the move
  # and what it unblocks dispatches on the next cycle. The
  # request is a cast: an orchestrator busy with a poll never holds up the move's answer.
  defp request_refresh(%Issue{repo_key: repo_key}, opts) do
    Orchestrator.request_refresh(Keyword.get(opts, :orchestrator, Orchestrator), repo_key, due: :now)
  end

  defp server(opts), do: Keyword.get(opts, :server, __MODULE__)
  defp now_ms(opts), do: Keyword.get(opts, :clock, fn -> System.monotonic_time(:millisecond) end).()

  defp same_state?(left, right) when is_binary(left) and is_binary(right),
    do: String.downcase(String.trim(left)) == String.downcase(String.trim(right))

  defp same_state?(_left, _right), do: false

  defp present?(value) when is_binary(value), do: String.trim(value) != ""
  defp present?(_value), do: false

  defp blank_to_nil(value), do: if(present?(value), do: String.trim(value))
end
