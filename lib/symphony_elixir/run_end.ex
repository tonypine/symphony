defmodule SymphonyElixir.RunEnd do
  @moduledoc """
  The rules that decide how a coding run ends, once its run on a host passed
  (`decide_after_remote_run/3`): a handoff to the next phase, a wait on CI, a return to the phase a
  fix came from, or a park on a person's decision. Coding runs run only on hosts
  (`SymphonyElixir.RunKind.host_kinds/0`), so these rules read the run's end as its runner reported
  it, never a workspace on this Mac.
  """

  require Logger

  alias SymphonyElixir.{
    AgentTools.Linear.CommentRegistry,
    ChecksHold,
    CiFix,
    CiPoller,
    Conductor,
    Config,
    DecisionRequest,
    GitHub.PullRequest,
    Handoff,
    IdlePark,
    Linear.Issue,
    Linear.TransientRetry,
    Pauses,
    PrReviewPoller,
    PrWatch,
    PrWatch.HeadSync,
    Questions,
    RuleActions,
    RunStore,
    StateMachine,
    TicketEvents,
    TicketJourney,
    TicketPullRequest,
    TicketSignals,
    Tracker,
    TransitionGuard
  }

  @merging_state "Merging"

  # How the run ends by the rules of a run's last turn, read from `run_context` (the run's `opts` and
  # `progress`), or `:continue` when none of them decides it.
  defp decide_after_turn(%Issue{} = issue, run_context) do
    cond do
      merging_ci_pending?(issue, run_context) ->
        :ok

      answered = answered_rework(issue, run_context) ->
        return_answered_rework(issue, answered, run_context)

      rework_finished?(issue, run_context) ->
        hand_off_finished_rework(issue, run_context)

      ci_action = pushed_head_handoff_ci_action(issue, run_context) ->
        hand_off_pushed_head(issue, ci_action, run_context)

      rerun_follows?(issue, run_context) ->
        Logger.info("Ending the CI Fix run for #{issue_context(issue)}, which changed nothing; the PR watcher reruns the failed check on #{run_context.progress.head}")
        :ok

      ci_wait = ci_fix_ci_wait(issue, run_context) ->
        Logger.info("Ending the CI Fix run for #{issue_context(issue)}; waiting for CI on its PR head #{ci_wait.sha}")
        {:error, {:ci_pending, ci_wait}}

      ci_fix_took_base?(issue, run_context) ->
        end_after_taking_base(issue, run_context)

      true ->
        :continue
    end
  end

  @typedoc """
  A remote run's end as Symphony decides from it: the clone's facts the runner reported
  (`SymphonyElixir.Runner.WorkspaceFacts`: `start_head`, `head`, `pushed_head`, `clean`,
  `unpushed_commits`, `took_base`) and `handed_off`, true when the run walked its list to a last
  `handoff` step.
  """
  @type remote_run_end :: %{
          optional(:start_head) => String.t(),
          optional(:head) => String.t(),
          optional(:pushed_head) => String.t(),
          optional(:clean) => boolean(),
          optional(:unpushed_commits) => non_neg_integer(),
          optional(:took_base) => boolean(),
          required(:handed_off) => boolean()
        }

  @doc """
  Decides the end of a remote run of `issue` that passed (`SymphonyElixir.RemoteRuns.FinishedRun`),
  from the run's end (`t:remote_run_end/0`).

  The run made no progress when its head is the one it started from. Such a run, and a CI Fix run
  that only took the base in, counts as one idle turn: it waits on CI the way an idle turn does. As
  the run has no turn left, what the idle rules decide (a handoff, a wait) is decided at once for
  every run; only a run that made no progress is parked. A run whose list does not end on the
  `handoff` step and whose PR is already on its head hands that head off. A head
  GitHub has not attached to the PR yet is read once, never waited on in process.
  The park commits nothing: the runner committed and pushed a failed run's work in the sandbox, and
  a passed run's commits no remote has stay there.

  Answers `:ok` once decided, `{:continue, cause}` when nothing is decided yet and GitHub's next
  report ends the wait, with what the run's end waits on in plain words (`remote_wait_cause/3`),
  `{:next_run, cause}` when only the ticket's next run ends it (CI passed or failed on the run's
  head, its pull request closed, review comments for it to answer, commits of the run that its push
  left off GitHub), `{:pull_request_owed, cause}`
  when the run pushed its head and opened no pull request, which the ticket's next run does,
  `{:error, {:ci_pending, wait}}` for a wait on CI, or `{:error, reason}`. Options are
  `SymphonyElixir.AgentRunner.run/3`'s, `repo_key` and `run_id` among them, and `pull_request_owed_before`:
  the ticket's run before this one opened no pull request either, so this one is parked rather than
  followed by a third.
  """
  @spec decide_after_remote_run(Issue.t(), remote_run_end(), keyword()) ::
          :ok | {:continue, String.t()} | {:next_run, String.t()} | {:pull_request_owed, String.t()} | {:error, term()}
  def decide_after_remote_run(%Issue{} = issue, run_end, opts) do
    opts = remote_run_opts(issue, run_end, opts)
    run_context = remote_run_context(issue, run_end, opts)

    if waiting_on_hold?(issue, opts) do
      :ok
    else
      case decide_after_turn(issue, run_context) do
        :continue -> issue |> end_remote_walk(run_end, run_context) |> with_wait_cause(issue, run_end, run_context)
        decided -> decided
      end
      |> park_overdue(issue, run_context)
    end
  end

  # A run whose end waited on GitHub past its bound (`park_waiting`) is parked, as a run that changed
  # nothing is, rather than waiting on.
  defp park_overdue({:continue, cause}, %Issue{} = issue, %{opts: opts} = run_context) do
    if Keyword.get(opts, :park_waiting, false), do: park_waited(issue, cause, run_context), else: {:continue, cause}
  end

  defp park_overdue({:error, {:ci_pending, _wait}} = waiting, %Issue{} = issue, %{opts: opts} = run_context) do
    if Keyword.get(opts, :park_waiting, false), do: park_waited(issue, "CI runs on the run's head", run_context), else: waiting
  end

  defp park_overdue({:pull_request_owed, _cause} = owed, %Issue{} = issue, %{opts: opts} = run_context) do
    if Keyword.get(opts, :pull_request_owed_before, false) do
      Logger.info("Parking #{issue_context(issue)}: two runs in a row pushed their head and opened no pull request")
      park_idle_run(issue, %{run_context | parkable: true, park_cause: :no_pull_request})
    else
      owed
    end
  end

  defp park_overdue(decided, _issue, _run_context), do: decided

  defp park_waited(%Issue{} = issue, cause, run_context) do
    Logger.info("Parking #{issue_context(issue)}: its run's end waited on GitHub past its bound (#{cause})")
    park_idle_run(issue, %{run_context | parkable: true, park_cause: {:waited, cause}})
  end

  defp with_wait_cause(:continue, %Issue{} = issue, run_end, run_context), do: remote_wait_cause(issue, run_end, run_context)
  defp with_wait_cause(decided, _issue, _run_end, _run_context), do: decided

  # What a remote run's undecided end waits on, read from its facts and its PR as the rules left
  # them: the ticket's status says it, so it names only what is true. `:continue` is a wait GitHub's
  # next report ends; `:next_run` one only the ticket's next run ends, which its phase dispatches.
  defp remote_wait_cause(%Issue{} = issue, run_end, %{progress: %{head: head}, opts: opts} = run_context) do
    pr_url = ticket_pr_url(issue, opts)

    cond do
      not is_binary(head) -> {:continue, "The run's head could not be read from its clone"}
      # Its push was refused or failed and its runner is gone: nothing pushes them, so no report of GitHub ends this.
      Map.get(run_end, :unpushed_commits, 0) > 0 -> {:next_run, "The run left commits that are not on GitHub, which only the ticket's next run can push"}
      not is_binary(pr_url) -> missing_pr_cause(issue, run_end, run_context)
      pending_reviewer_comments(issue, opts) != [] -> {:next_run, "Review comments on the pull request wait for the ticket's next run"}
      true -> pr_wait_cause(Keyword.get(opts, :github, PullRequest).fetch_ci_status(pr_url, cwd: run_context.workspace), head)
    end
  end

  # The head is pushed and no pull request is open for it. No report of GitHub opens one: the ticket's
  # next run does. One closed or merged with this very head in it was ended on purpose, and what
  # follows that is the PR and CI watcher's.
  defp missing_pr_cause(%Issue{} = issue, run_end, %{progress: %{head: head}, opts: opts} = run_context) do
    ended_pr_url = List.first(TicketPullRequest.recorded_urls(issue, Keyword.get(opts, :repo_key)))

    cond do
      Map.get(run_end, :pushed_head, head) != head -> {:continue, "The ticket has no open pull request"}
      is_nil(ended_pr_url) or pr_ended_on_other_head?(ended_pr_url, run_context) -> {:pull_request_owed, "The run pushed its work and opened no pull request; the ticket's next run opens it"}
      true -> {:continue, "The ticket has no open pull request"}
    end
  end

  defp pr_ended_on_other_head?(pr_url, %{progress: %{head: head}, opts: opts, workspace: workspace}) do
    case Keyword.get(opts, :github, PullRequest).fetch_ci_status(pr_url, cwd: workspace) do
      {:ok, %{commit_sha: ended_head}} when is_binary(ended_head) -> ended_head != head
      _unread -> false
    end
  end

  # GitHub runs no pull_request CI on a head that conflicts with its base, so no report ends that
  # wait: the conflict fix the ticket's phase dispatches does.
  defp pr_wait_cause({:ok, %{commit_sha: head} = ci_status}, head) when is_map_key(ci_status, :mergeable) and ci_status.mergeable == "CONFLICTING",
    do: {:next_run, "The pull request conflicts with its base; CI does not run on it"}

  defp pr_wait_cause({:ok, %{commit_sha: head, checks: [_ | _]} = ci_status}, head) do
    ci_status = CiPoller.settle_runner_failures(ci_status, [])

    case CiPoller.ci_action(ci_status) do
      :pending -> {:continue, pending_cause(ci_status.checks)}
      :success -> {:next_run, "CI passed on the run's head; the ticket waits where it is"}
      :closed -> {:next_run, "The ticket's pull request is closed"}
      {:failure, _checks} -> {:next_run, "CI failed on the run's head"}
    end
  end

  defp pr_wait_cause({:ok, %{commit_sha: head}}, head), do: {:continue, "No CI check has reported on the run's head yet"}
  defp pr_wait_cause({:ok, %{commit_sha: pr_head}}, _head) when is_binary(pr_head), do: {:continue, "GitHub has not attached the run's head to its pull request yet"}
  defp pr_wait_cause(_unread, _head), do: {:continue, "GitHub could not be read for the ticket's pull request"}

  defp pending_cause(checks) do
    if Enum.any?(checks, &is_map_key(&1, :runner_failure)),
      do: "A check failed on the run's head for its runner, not for the code, and has to run again",
      else: "CI runs on the run's head"
  end

  # An idle run's answered Rework hands its head back with the answer as the reason (TP-1596), ahead
  # of the handoff step's own handoff.
  defp end_remote_walk(%Issue{} = issue, run_end, %{progress: progress} = run_context) do
    cond do
      answer = idle_rework_answer(issue, run_context) ->
        hand_off_answered_rework(issue, answer, run_context)

      handed_off_by_step?(issue, run_end, run_context) ->
        hand_off_handed_machine_head(issue, run_context)

      quiet_on_pr_head?(issue, run_end, run_context) ->
        with {:done, _issue} <- hand_off_quiet_pr_head(issue, issue, run_context), do: :ok

      is_binary(progress.head) ->
        end_idle_run(issue, run_context)

      true ->
        forget_rework_base_outside_rework(issue, run_context.opts)
        :continue
    end
  end

  defp idle_rework_answer(%Issue{} = issue, %{progress: progress} = run_context) do
    if progress.empty_turns > 0 and progress.head == progress.start_head, do: rework_answer(issue, run_context)
  end

  defp handed_off_by_step?(%Issue{} = issue, run_end, run_context),
    do: run_end.handed_off and machine_head_handed_off?(issue, run_context)

  defp quiet_on_pr_head?(%Issue{} = issue, run_end, run_context),
    do: not run_end.handed_off and post_pr_quiet_continuation?(issue, issue, run_context)

  # The clone is in the sandbox, so every read of it answers from the run's end.
  defp remote_run_opts(%Issue{} = issue, run_end, opts) do
    head_sync = Keyword.merge(Keyword.get(opts, :head_sync, []), wait_ms: 0, branch_tip_reader: fn _workspace, _host, _branch -> Map.get(run_end, :pushed_head) end)

    # What the run's tools recorded (a decision request, a handed off head) is read from its registry.
    opts
    |> Keyword.put_new_lazy(:settings, fn -> Config.settings_for_repo!(Keyword.get(opts, :repo_key)) end)
    |> Keyword.put_new(:linear_comment_registry, CommentRegistry.for_run(Keyword.get(opts, :run_id)))
    |> Keyword.put(:head_sync, head_sync)
    |> put_ci_failure(issue)
    |> put_pr_conflict(issue)
  end

  defp remote_run_context(%Issue{} = issue, run_end, opts) do
    head = Map.get(run_end, :head)
    start_head = Map.get(run_end, :start_head, head)
    idle? = is_binary(head) and (head == start_head or Map.get(run_end, :took_base) == true)
    tree = if Map.get(run_end, :clean, true), do: nil, else: :uncommitted

    progress = %{
      rework_base: rework_base(issue, start_head, opts),
      start_head: start_head,
      head: head,
      fingerprint: progress_fingerprint(head, tree, issue, opts),
      empty_turns: if(idle?, do: 1, else: 0)
    }

    %{
      opts: opts,
      progress: progress,
      workspace: nil,
      worker_host: nil,
      took_base: Map.get(run_end, :took_base) == true,
      handed_off: run_end.handed_off,
      unpushed: Map.get(run_end, :unpushed_commits, 0) > 0,
      parkable: head == start_head,
      park_cause: :changed_nothing
    }
  end

  defp emit_machine_handoff(%Issue{} = issue, %{opts: opts, progress: %{head: head}}),
    do: Handoff.emit(run_repo_key(issue, opts), issue.id, %{head: head, pr_url: ticket_pr_url(issue, opts), source: "machine_handoff"})

  defp hand_off_handed_machine_head(%Issue{} = issue, %{opts: opts} = run_context) do
    emit_machine_handoff(issue, run_context)

    case move_to_post_pr_state(issue, post_pr_state(run_context), "after its handoff step", run_context) do
      :ok -> forget_rework_base(issue, opts)
      {:error, reason} -> {:error, {:machine_handoff_failed, reason}}
    end
  end

  # A hold, or a person's move to another phase while the step ran, wins over the handoff.
  defp machine_head_handed_off?(%Issue{} = issue, %{opts: opts} = run_context) do
    Handoff.origin?(issue.state) and not waiting_on_hold?(issue, opts) and machine_head_finished?(issue, run_context)
  end

  # In `Rework` nothing may be pending and the PR must be on the head (`rework_finished?/3`): the
  # handoff step's own push hands off a head the rework left unchanged too; any other origin needs
  # nothing pending and the PR on the head
  # (`post_pr_quiet_continuation?/3`).
  defp machine_head_finished?(%Issue{} = issue, %{opts: opts, progress: %{head: head}} = run_context) do
    if rework_state?(issue.state) do
      rework_finished?(issue, run_context, :handoff_step)
    else
      is_binary(head) and attached_pr?(issue, opts) and no_pending_rework_signal?(issue, opts) and
        pr_url_head?(ticket_pr_url(issue, opts), head, run_context)
    end
  end

  # Waits out a rate limit or a dropped connection on a Linear call the run makes (a move, a
  # comment, a pause) instead of failing the run.
  defp with_linear_retry(fun, label, opts) do
    TransientRetry.run(fun, opts |> Keyword.get(:linear_retry_opts, []) |> Keyword.put(:label, label))
  end

  # A decision request (`linear_request_human_action`) or a reported block pauses the ticket in its
  # phase (`SymphonyElixir.Pauses`: a question pauses it too), and the pause, not another turn, says
  # when it continues: a turn would only repeat the wait, and enough of them would park it as idle. A
  # request this run posted counts even before its question is in the store, so a failed write never
  # parks the ticket under its question.
  @doc """
  Whether the ticket waits on a hold or on the decision request this run posted.
  """
  @spec waiting_on_hold?(Issue.t(), keyword()) :: boolean()
  def waiting_on_hold?(%Issue{id: issue_id} = issue, opts) do
    repo_key = run_repo_key(issue, opts)

    CommentRegistry.human_action_requested?(Keyword.get(opts, :linear_comment_registry)) or
      Pauses.paused?({:ticket, repo_key, issue_id})
  end

  # Whether a run on an open PR whose head is the run's head, with nothing pending, ends as a quiet
  # success. CI Fix has its own pending-CI wait and green-fix handoff below: letting it stop here as a
  # quiet success would retry it on the same head and count that wait as a dispatch loop.
  defp post_pr_quiet_continuation?(%Issue{} = previous_issue, %Issue{} = refreshed_issue, run_context) do
    case ticket_pr_url(refreshed_issue, run_context.opts) || ticket_pr_url(previous_issue, run_context.opts) do
      pr_url when is_binary(pr_url) ->
        active_issue_state?(refreshed_issue.state) and
          !rework_state?(refreshed_issue.state) and
          !merging_state?(refreshed_issue.state) and
          !ci_fix_state?(refreshed_issue, run_context) and
          no_pending_rework_signal?(refreshed_issue, run_context.opts) and
          work_on_pr?(pr_url, run_context)

      nil ->
        false
    end
  end

  # A ticket advances only on the handoff signal, which the push and PR tool hooks emit. A
  # run that finds its PR already on the workspace HEAD (an interrupted run's successor, a park and
  # unpark) has nothing to push, so no hook fires and every successor would stop the same way. The
  # ticket is then exactly where a signal for that head would put it, so the signal is recorded for
  # the head and the run hands off. A HEAD or PR head that can't be read hands nothing off: the
  # run's end waits on GitHub.
  # Records the handoff signal for a quiet run's PR head and hands the ticket off, as the push hook would.
  defp hand_off_quiet_pr_head(%Issue{} = previous_issue, %Issue{} = issue, run_context) do
    pr_url = ticket_pr_url(issue, run_context.opts) || ticket_pr_url(previous_issue, run_context.opts)

    with true <- Handoff.origin?(issue.state),
         head when is_binary(head) <- run_context.progress.head,
         true <- pr_url_head?(pr_url, head, run_context) do
      Handoff.emit(run_repo_key(issue, run_context.opts), issue.id, %{head: head, pr_url: pr_url, source: "pushed_pr_head"})

      case move_to_post_pr_state(issue, post_pr_state(run_context), "with its PR already on its head", run_context) do
        :ok -> {:done, issue}
        {:error, reason} -> {:error, {:pushed_pr_head_handoff_failed, reason}}
      end
    else
      _no_handoff -> {:done, issue}
    end
  end

  defp pr_url_head?(pr_url, head, run_context) do
    github = Keyword.get(run_context.opts, :github, PullRequest)

    case github.fetch_ci_status(pr_url, cwd: run_context.workspace) do
      {:ok, %{commit_sha: ^head}} -> true
      _other -> false
    end
  end

  # The run's work is on its PR once the run's head is the PR head. An unreadable head or PR head
  # counts as on its PR.
  defp work_on_pr?(pr_url, run_context) do
    head = run_context.progress.head
    github = Keyword.get(run_context.opts, :github, PullRequest)

    with true <- is_binary(head),
         {:ok, %{commit_sha: pr_head}} when is_binary(pr_head) <-
           github.fetch_ci_status(pr_url, cwd: run_context.workspace) do
      pr_head == head
    else
      _unknown -> true
    end
  end

  defp no_pending_rework_signal?(%Issue{} = issue, opts) do
    pending_reviewer_comments(issue, opts) == [] and
      is_nil(pending_ci_failure(issue, opts)) and
      is_nil(pending_pr_conflict(issue, opts))
  end

  # The head a Rework started from: recorded by the first run dispatched in Rework and reused by
  # re-dispatched runs, so rework an earlier run pushed still counts. A run outside Rework forgets
  # it. When the store is unavailable only this run's own commits count.
  defp rework_base(%Issue{id: issue_id} = issue, head, opts) when is_binary(issue_id) and is_binary(head) do
    repo_key = run_repo_key(issue, opts)

    if rework_state?(issue.state) and attached_pr?(issue, opts) do
      case RunStore.get_rework_base(repo_key, issue_id) do
        base when is_binary(base) ->
          base

        _unrecorded_or_unreadable ->
          _ = RunStore.put_rework_base(repo_key, issue_id, head)
          head
      end
    else
      forget_rework_base(issue, opts)
      head
    end
  end

  defp rework_base(_issue, head, _opts), do: head

  defp forget_rework_base(%Issue{id: issue_id} = issue, opts) do
    _ = RunStore.delete_rework_base(run_repo_key(issue, opts), issue_id)
    :ok
  end

  # Forgets the head the ticket's Rework started from once the ticket is out of `Rework`.
  defp forget_rework_base_outside_rework(issue, opts) do
    if rework_state?(Map.get(issue, :state)), do: :ok, else: forget_rework_base(issue, opts)
  end

  defp progress_fingerprint(head, tree, issue, opts), do: {head, tree, Map.get(issue, :state), ticket_pr_url(issue, opts)}

  # Nothing moves an issue out of `Rework` once its rework is done: the post-PR move skips `Rework`.
  # A rework that answered every finding of the ticket without a code change goes back to QA on the
  # same head instead (`answered_rework/2`), ahead of these rules.
  #
  # The rework is done once the workspace HEAD has moved past the head the Rework started from (by
  # this run or an earlier one), that HEAD is the attached PR's head, and no review, CI, QA or
  # conflict signal is pending.
  #
  # A rework whose fix needs no commit (a walkthrough proof recorded again, a description field)
  # leaves the HEAD where the Rework started. It is done too once the run handed that head off
  # explicitly (TP-1186): its push or PR tool call in this run handed off that head (the ledger keeps
  # one push per head, so only the run's own registry tells this run's push apart), or the step
  # list's machine `handoff` step (`:handoff_step`) pushed it. A run that only goes quiet on the
  # unchanged head stays in Rework.
  defp rework_finished?(issue, run_context, handoff \\ :tool_call)

  defp rework_finished?(%Issue{} = issue, %{progress: %{head: head} = progress} = run_context, handoff) when is_binary(head) do
    rework_state?(issue.state) and attached_pr?(issue, run_context.opts) and
      (head != progress.rework_base or unchanged_head_handed_off?(issue, run_context, handoff)) and
      no_pending_rework_signal?(issue, run_context.opts) and
      pr_head?(issue, head, run_context)
  end

  defp rework_finished?(_issue, _run_context, _handoff), do: false

  defp unchanged_head_handed_off?(_issue, _run_context, :handoff_step), do: true

  defp unchanged_head_handed_off?(_issue, %{opts: opts, progress: %{head: head}}, :tool_call),
    do: CommentRegistry.handed_off?(Keyword.get(opts, :linear_comment_registry), head)

  defp pr_head?(%Issue{} = issue, head, run_context) do
    github = Keyword.get(run_context.opts, :github, PullRequest)

    case github.fetch_ci_status(ticket_pr_url(issue, run_context.opts), cwd: run_context.workspace) do
      {:ok, %{commit_sha: ^head}} ->
        true

      {:ok, _ci_status} ->
        false

      {:error, reason} ->
        Logger.warning("Could not read the PR head for rework #{issue_context(issue)}; continuing reason=#{inspect(reason)}")
        false
    end
  end

  # A Rework answered with no code change leaves the head it started from: there is nothing for Code
  # Review to read, so the ticket moves on to the stage that head is owed (`answered_rework/2`,
  # `:qa` or `:merging`), or nil to keep the rules below. It needs the workspace HEAD still the head
  # the Rework started from, with a clean tree, that HEAD the attached PR's head, and no reviewer
  # comment, CI failure or conflict pending. Then:
  #
  #   * `:merging` (TP-1679): the merge gate sent the ticket to Rework only because plan checks were
  #     open after QA passed (the ticket's newest entry into Rework is QA's `merge_held` move, read
  #     from the ticket's events), no check the move into Merging waits on is open any more
  #     (`TicketJourney.owed_into_merging/1`), no finding is open or reopened, and the repo's manual
  #     review does not ask a person to confirm the step into Merging. The ticket goes to Merging.
  #   * `:qa`: every finding of the ticket is resolved (a proof recorded again, TP-1579; a finding the
  #     rework run ruled needs no change, TP-1655), and there is at least one, no plan check a test
  #     proves is open (`TicketJourney.unproved/1`), and the findings came from QA on that head after
  #     Code Review approved it (`qa_failed_approved_head?/3`) or from Symphony's own check of the QA
  #     state before QA (a `qa_state` finding on that head after the approve, TP-1679). The ticket
  #     goes back to QA, which runs again on that head (only a pass carries over a head).
  #
  # This wins over the Code Review handoff even when the run pushed the unchanged head, called the
  # PR tool or ended on the step list's machine `handoff` step (`hand_off_machine_head/2`), and over
  # the idle park: such a run is never parked for no progress, so no hold and no question. A Rework
  # Code Review sent back (its request-changes posts no finding), with a finding left open or a new
  # head keeps the rules below, and an idle one is parked as before.
  defp answered_rework(%Issue{id: issue_id} = issue, %{progress: %{head: head} = progress} = run_context) do
    with true <- unchanged_clean_rework_head?(issue, head, progress) and attached_pr?(issue, run_context.opts),
         events when is_list(events) <- RunStore.list_ticket_events(issue_id, []),
         target when not is_nil(target) <- answered_target(issue, head, events, run_context.opts),
         true <- no_pending_rework_signal?(issue, run_context.opts) and pr_head?(issue, head, run_context) do
      target
    else
      _not_answered -> nil
    end
  end

  defp answered_target(%Issue{id: issue_id} = issue, head, events, opts) do
    states = events |> TicketEvents.findings() |> Enum.map(& &1.state)
    answered? = Enum.all?(states, &(&1 in [:resolved, :confirmed]))

    cond do
      answered? and held_checks_proved?(issue_id, events, opts) -> :merging
      answered? and states != [] and back_to_qa?(issue, head, events, opts) -> :qa
      true -> nil
    end
  end

  # The merge gate held the ticket on open checks, and none the move into Merging waits on is open.
  defp held_checks_proved?(issue_id, events, opts) do
    entered_rework_on_merge_held?(events) and TicketJourney.owed_before_merge(issue_id) == [] and
      not merge_confirmation?(opts)
  end

  # Every finding answered with QA still owed on the head: QA failed the approved head, or the QA
  # state check sent it here before QA ran.
  defp back_to_qa?(%Issue{id: issue_id} = issue, head, events, opts) do
    repo_key = run_repo_key(issue, opts)

    TicketJourney.unproved(issue_id) == [] and
      (qa_failed_approved_head?(repo_key, issue_id, head) or qa_state_before_qa?(repo_key, issue_id, head, events))
  end

  # The ticket's newest phase entry is QA's `merge_held` move into Rework: the merge gate held a
  # passing QA pass on open checks (`SymphonyElixir.QaVerification`), not the PR watcher's hold on a
  # rewritten plan, which enters under its own signal.
  defp entered_rework_on_merge_held?(events) do
    case events |> Enum.filter(&(Map.get(&1, :type) == "phase.entered")) |> List.last() do
      nil -> false
      entry -> rework_state?(event_payload(entry, :to)) and merge_held_by_qa?(entry)
    end
  end

  defp merge_held_by_qa?(entry), do: event_payload(entry, :via) == "merge_held" and event_payload(entry, :signal) == "qa"

  defp merge_confirmation?(opts), do: TransitionGuard.confirmation_required?(:qa_pass, %{settings: Keyword.fetch!(opts, :settings)})

  # Symphony's own check of the QA state sent the ticket to Rework before QA ran on `head`: Code
  # Review's newest verdict approves `head`, no QA verdict is newer, and a `qa_state` finding was
  # recorded on `head` after the approve.
  defp qa_state_before_qa?(repo_key, issue_id, head, events) do
    with %{outcome: "approve", head_sha: ^head, recorded_at: %DateTime{} = approved_at} <- List.first(Handoff.verdicts(repo_key, issue_id, "code_review")),
         true <- no_qa_verdict_since?(repo_key, issue_id, approved_at) do
      Enum.any?(events, fn event ->
        Map.get(event, :type) == "finding.recorded" and event_payload(event, :class) == "qa_state" and Map.get(event, :head_sha) == head and
          match?(%DateTime{}, Map.get(event, :at)) and DateTime.compare(event.at, approved_at) == :gt
      end)
    else
      _other -> false
    end
  end

  defp no_qa_verdict_since?(repo_key, issue_id, since) do
    case List.first(Handoff.verdicts(repo_key, issue_id, "qa")) do
      %{recorded_at: %DateTime{} = at} -> DateTime.compare(at, since) != :gt
      _none -> true
    end
  end

  defp unchanged_clean_rework_head?(%Issue{state: state}, head, progress) do
    rework_state?(state) and is_binary(head) and head == progress.rework_base and clean_tree?(progress)
  end

  # The Rework came from QA on `head` after Code Review approved it: QA's newest verdict is a fail
  # on `head`, or a `blocked` pass the Conductor routed to Rework with a finding
  # (`QaVerification`'s `:qa_blocked_rework`), Code Review's newest is an approve on `head`, and
  # QA's is the newer. A Rework Code Review sent back (its request-changes posts no finding) or any
  # other order keeps the rules below, so the shortcut never skips the review that rejected the head.
  defp qa_failed_approved_head?(repo_key, issue_id, head) do
    with %{outcome: outcome, head_sha: ^head, recorded_at: %DateTime{} = failed_at} when outcome in ["fail", "blocked"] <-
           List.first(Handoff.verdicts(repo_key, issue_id, "qa")),
         %{outcome: "approve", head_sha: ^head, recorded_at: %DateTime{} = approved_at} <-
           List.first(Handoff.verdicts(repo_key, issue_id, "code_review")) do
      DateTime.compare(failed_at, approved_at) == :gt
    else
      _other -> false
    end
  end

  defp clean_tree?(%{fingerprint: {_head, tree, _state, _pr_url}}), do: is_nil(tree)

  # Checks held the merge and are proved now, with no code change: the ticket goes to Merging through
  # the guard (`:merge_ready`), which still decides.
  defp return_answered_rework(%Issue{id: issue_id} = issue, :merging, %{progress: %{head: head}} = run_context) do
    Logger.info("Rework for #{issue_context(issue)} proved the checks that held its merge on its unchanged PR head #{head}; moving to #{@merging_state}")

    ctx = %{settings: Keyword.fetch!(run_context.opts, :settings), repo_key: run_repo_key(issue, run_context.opts)}
    move = fn -> TransitionGuard.perform(issue_id, :merge_ready, ctx) end

    case with_linear_retry(move, "moving #{issue_context(issue)} to #{@merging_state} after an answered rework", run_context.opts) do
      :ok ->
        record_move_signal(issue, "rework answered", %{to: @merging_state, head: head, move: true}, run_context.opts)
        forget_rework_base(issue, run_context.opts)
        :ok

      {:error, reason} ->
        {:error, {:rework_handoff_failed, reason}}
    end
  end

  defp return_answered_rework(issue, :qa, run_context), do: return_answered_rework_to_qa(issue, run_context)

  defp return_answered_rework_to_qa(%Issue{id: issue_id} = issue, %{progress: %{head: head}} = run_context) do
    settings = Keyword.fetch!(run_context.opts, :settings)
    qa_state = settings.tracker.qa_state
    Logger.info("Rework for #{issue_context(issue)} answered every finding on its unchanged PR head #{head}; moving to #{qa_state}")

    ctx = %{settings: settings, repo_key: run_repo_key(issue, run_context.opts)}
    move = fn -> TransitionGuard.perform(issue_id, :rework_answered, ctx) end

    case with_linear_retry(move, "moving #{issue_context(issue)} to #{qa_state} after an answered rework", run_context.opts) do
      :ok ->
        record_move_signal(issue, "rework answered", %{to: qa_state, head: head, move: true}, run_context.opts)
        forget_rework_base(issue, run_context.opts)
        :ok

      {:error, reason} ->
        {:error, {:rework_handoff_failed, reason}}
    end
  end

  # `rework_finished?/3` already read the workspace HEAD as the PR's head, so the rework is on its PR
  # however it got there. A push outside the tool hooks (a shell push, a step's own command) emits no
  # signal, and the run would fail and retry on a head with nothing left to push, so the signal is
  # recorded for the head here, as `hand_off_quiet_pr_head/3` does outside Rework.
  defp hand_off_finished_rework(%Issue{} = issue, %{progress: %{head: head}} = run_context) do
    post_pr_state = post_pr_state(run_context)
    Logger.info("Rework for #{issue_context(issue)} is pushed to its PR with no rework signal pending; moving to #{post_pr_state}")

    if not handoff_emitted?(issue, run_context) do
      Handoff.emit(run_repo_key(issue, run_context.opts), issue.id, %{head: head, pr_url: ticket_pr_url(issue, run_context.opts), source: "pushed_pr_head"})
    end

    case move_to_post_pr_state(issue, post_pr_state, "after rework", run_context) do
      :ok ->
        forget_rework_base(issue, run_context.opts)
        :ok

      {:error, reason} ->
        {:error, {:rework_handoff_failed, reason}}
    end
  end

  # A run on an issue whose PR is already open (a conflict, CI, QA or review fix) never takes the
  # post-PR stop: the signal that started it stays pending until the run ends. Once it has pushed
  # a new head to that PR and CI on that head is running or green, the PR and CI watcher takes it from
  # there: in the post-PR state it starts the review, and re-runs a flaky failure or dispatches a
  # fix run on red. So the run moves to that state instead of turning while CI runs until the idle
  # check parks it. Gives the CI action (`:pending` or `:success`), or nil for a head with no checks
  # yet, a red head or another PR head. `Rework` and `Merging` keep their own rules (`rework_finished?/3`,
  # `merging_ci_pending?/2`).
  defp pushed_head_handoff_ci_action(%Issue{} = issue, %{progress: %{head: head, start_head: start_head}} = run_context)
       when is_binary(head) and is_binary(start_head) do
    if head != start_head and !rework_state?(issue.state) and !merging_state?(issue.state) and !comments_before_handoff?(issue, run_context) do
      case pushed_head_ci_action(issue, run_context) do
        action when action in [:pending, :success] -> action
        _action -> nil
      end
    end
  end

  defp pushed_head_handoff_ci_action(_issue, _run_context), do: nil

  # A review comment that came while the run worked is the ticket's next run's to answer, unless the run's own
  # tools handed the head off since.
  defp comments_before_handoff?(%Issue{} = issue, %{opts: opts} = run_context),
    do: Handoff.origin?(issue.state) and pending_reviewer_comments(issue, opts) != [] and not handoff_emitted?(issue, run_context)

  defp hand_off_pushed_head(%Issue{} = issue, ci_action, %{progress: %{head: head}} = run_context) do
    post_pr_state = post_pr_state(run_context)
    ci = if ci_action == :success, do: "green", else: "running"
    Logger.info("CI is #{ci} on #{issue_context(issue)}'s pushed head #{head} on its PR; moving to #{post_pr_state}")

    # The step's own push calls no tool of the run, and a pull request already open leaves none to call.
    if run_context.handed_off and Handoff.origin?(issue.state) and not handoff_emitted?(issue, run_context), do: emit_machine_handoff(issue, run_context)

    case move_to_post_pr_state(issue, post_pr_state, "with CI #{ci} on its pushed head", run_context) do
      :ok -> :ok
      {:error, reason} -> {:error, {:pushed_head_handoff_failed, reason}}
    end
  end

  # A finished implementation is handed off to `Code Review`.
  defp post_pr_state(run_context), do: run_context.opts |> Keyword.fetch!(:settings) |> Handoff.target_state()

  # An implementation handoff moves to `Code Review` only on the session's explicit handoff signal,
  # which the push and PR tool hooks emit into the ticket's ledger. Without it the run does not
  # advance: the ticket is left where it is with a `handoff_missing` event recorded,
  # and the run fails so the orchestrator's retry machinery picks it up.
  #
  # A CI Fix ticket takes neither path: a mechanical repair goes back to the phase the red head or
  # conflict found it in, which the poller recorded on the ticket (see `return_from_ci_fix/3`).
  defp move_to_post_pr_state(%Issue{} = issue, post_pr_state, reason, run_context) do
    if ci_fix_state?(issue, run_context) do
      return_from_ci_fix(issue, reason, run_context)
    else
      hand_off_to_state(issue, post_pr_state, reason, run_context)
    end
  end

  # A groomed ticket is not handed off while a `test` or `removed` check of its plan
  # is open (`SymphonyElixir.TicketJourney.unproved/1`): a push is not gated by the step the
  # run is on, so the step list's `symphony:checks` guard alone would not hold it.
  defp hand_off_to_state(%Issue{id: issue_id} = issue, post_pr_state, reason, run_context) do
    case TicketJourney.unproved(issue_id) do
      [] -> hand_off_proved(issue, post_pr_state, reason, run_context)
      checks -> refuse_unproved(issue, checks, post_pr_state, reason, run_context)
    end
  end

  # The refusal is a note on the ticket, once per run and head, so the next run reads which checks
  # it owes. The second run in a row that is refused asks the person (`SymphonyElixir.ChecksHold`),
  # which pauses the ticket: a check nobody can prove must not send it around for good.
  defp refuse_unproved(%Issue{id: issue_id} = issue, checks, post_pr_state, reason, run_context) do
    ids = Enum.map(checks, & &1.id)
    Logger.warning("Not moving #{issue_context(issue)} to #{post_pr_state} #{reason}: its plan's checks #{Enum.join(ids, ", ")} are open")
    repo_key = Keyword.get(run_context.opts, :repo_key)
    run = %{run_id: Keyword.get(run_context.opts, :run_id), head: run_context.progress.head}

    with :ask <- ChecksHold.refused(repo_key, issue_id, checks, run) do
      request = ChecksHold.question(issue.identifier || issue_id, checks, post_pr_state)
      asked = DecisionRequest.ask(issue, request, [repo_key: repo_key] ++ Keyword.take(run_context.opts, [:tracker]))
      Logger.info("Asked the person about the open checks of #{issue_context(issue)}: #{inspect(asked)}")
    end

    {:error, {:checks_unproved, ids}}
  end

  defp hand_off_proved(%Issue{id: issue_id} = issue, post_pr_state, reason, run_context) do
    settings = Keyword.fetch!(run_context.opts, :settings)

    if Handoff.origin?(issue.state) and not handoff_emitted?(issue, run_context) do
      Logger.warning("Not moving #{issue_context(issue)} to #{post_pr_state} #{reason}: no handoff signal for its head")
      record_move_signal(issue, Handoff.missing_signal(), %{to: post_pr_state, reason: reason}, run_context.opts)
      {:error, {:handoff_signal_missing, post_pr_state}}
    else
      # The handoff is the table's explicit `:handoff` edge, whose target resolves from the settings
      # to the configured Code Review state.
      move = fn -> TransitionGuard.perform(issue_id, :handoff, %{settings: settings, repo_key: run_repo_key(issue, run_context.opts)}) end

      case with_linear_retry(move, "moving #{issue_context(issue)} to #{post_pr_state} #{reason}", run_context.opts) do
        :ok ->
          # A record of the completed move, marked as a move so it never stands in for the explicit
          # signal a later run's own head must still emit (`Handoff.emitted?/3`): a workspace HEAD
          # that reads nil, as an SSH worker's does, would otherwise make this head-less record count
          # for any head.
          record_move_signal(
            issue,
            "handoff",
            %{to: post_pr_state, reason: reason, head: run_context.progress.head, move: true},
            run_context.opts
          )

          :ok

        error ->
          error
      end
    end
  end

  defp ci_fix_state?(%Issue{} = issue, run_context),
    do: CiFix.in_state?(issue.state, Keyword.fetch!(run_context.opts, :settings))

  # A mechanical repair returns the ticket to the phase whose red head or conflict put it in the lane,
  # which the poller recorded on the ticket. The prior verdict is not touched — only `Rework`
  # invalidates one — so a phase that already holds a verdict on this head carries the ticket on
  # without a second review or QA run.
  defp return_from_ci_fix(%Issue{id: issue_id} = issue, reason, run_context) do
    case CiFix.origin(issue_id, run_context.opts) do
      origin when is_binary(origin) ->
        do_return_from_ci_fix(issue, origin, reason, run_context)

      nil ->
        # The origin is the whole point of the lane, so a ticket that lost it does not guess: it
        # takes the ordinary post-PR handoff, where review judges its head, rather than returning to
        # a phase nobody recorded.
        post_pr_state = post_pr_state(run_context)

        Logger.warning("No CI Fix origin recorded for #{issue_context(issue)}; moving it to #{post_pr_state} #{reason} instead")

        hand_off_to_state(issue, post_pr_state, reason, run_context)
    end
  end

  defp do_return_from_ci_fix(%Issue{id: issue_id} = issue, origin, reason, run_context) do
    settings = Keyword.fetch!(run_context.opts, :settings)
    head = run_context.progress.head

    # A return to `Merging` starts a new stay there, in which the PR and CI watcher turns
    # auto-merge on again for the head (rule R30): the approval still covers the PR.
    repo_key = run_repo_key(issue, run_context.opts)
    target = CiFix.return_state(repo_key, issue_id, origin, head, settings)
    label = "returning #{issue_context(issue)} to #{target} from CI Fix"
    ctx = %{target: target, settings: settings, repo_key: repo_key}
    move = fn -> TransitionGuard.perform(issue_id, :ci_fix_mechanical, ctx) end

    case with_linear_retry(move, label, run_context.opts) do
      :ok ->
        # A repair that pushed a new head re-binds Code Review's approval to it, so the ticket is not
        # reviewed a second time; QA's pass is the QA state's to carry (`CiFix.return_state/5`).
        CiFix.carry_verdict(repo_key, issue_id, origin, head, settings)
        CiFix.record_origin(repo_key, issue_id, nil, run_context.opts)
        returned = %{to: target, carried: target == origin, head: head, reason: reason}
        CiFix.record_verdict(repo_key, issue_id, "mechanical", returned)
        record_move_signal(issue, "ci fix return", %{to: target, kind: :ci_fix, head: head, move: true}, run_context.opts)
        :ok

      error ->
        error
    end
  end

  defp handoff_emitted?(%Issue{id: issue_id} = issue, run_context) when is_binary(issue_id) do
    Handoff.emitted?(run_repo_key(issue, run_context.opts), issue_id, run_context.progress.head)
  end

  # A CI Fix run sent for tests that failed for the first time on the PR started with no rerun before it.
  # One that changed nothing found no fault of the change, so the check's one rerun is what comes next, and
  # the PR and CI watcher does it once the workflow run finished: passing on the same commit, the test is
  # learnt as one that fails now and then and the ticket returns (R25); red again, a CI Fix run follows
  # (R21), which is parked as any other when it changes nothing. A head already green, or one that can't be
  # read, takes the ways below.
  defp rerun_follows?(%Issue{} = issue, %{progress: %{empty_turns: empty_turns, head: head, start_head: head}} = run_context) when empty_turns > 0 do
    ci_fix_state?(issue, run_context) and is_map(run_context.opts[:ci_failure]) and is_nil(run_context.opts[:pr_conflict]) and
      PrWatch.rerun_after_fix?(issue.id, head, pending_lookup_opts(run_context.opts)) and
      pushed_head_ci_action(issue, run_context) not in [nil, :success]
  end

  defp rerun_follows?(_issue, _run_context), do: false

  # A CI Fix run whose turn changed nothing while checks run on the PR head it started on has nothing
  # to repair yet, and another turn would only find them running again (TP-1175). It ends in a CI
  # wait, which counts towards neither the idle turns nor a dispatch loop (`{:ci_pending, info}`, as an
  # epic review's and a QA pass's), and the watcher's wait keeps the next run from starting until the
  # checks report (`PrWatch.dispatch_reason/2`). Read once a turn was idle, so a run that works makes
  # no extra read of the PR.
  defp ci_fix_ci_wait(%Issue{} = issue, %{progress: %{empty_turns: empty_turns, head: head}} = run_context) when empty_turns > 0 do
    with true <- ci_fix_state?(issue, run_context),
         %{checks: checks} = ci_status <- pushed_head_ci_status(issue, run_context),
         :pending <- ci_action(ci_status) do
      running = Enum.filter(checks, &(Map.get(&1, :status) != "COMPLETED"))
      %{sha: head, runs: Enum.map(running, &%{workflow_name: Map.get(&1, :name), url: Map.get(&1, :url)}), run: "the CI Fix run"}
    else
      _not_waiting -> nil
    end
  end

  defp ci_fix_ci_wait(_issue, _run_context), do: nil

  # A CI Fix run whose work was taking the base branch in (TP-1587): its head moved past the one it
  # started on only by merging the base, nothing is left uncommitted, and its next turn changed
  # nothing. The checks on that head are CI's to read, not another turn's, and GitHub may not list
  # them yet, so `ci_fix_ci_wait/2` can't see them running. Read once a turn was idle, as that one.
  defp ci_fix_took_base?(%Issue{} = issue, %{progress: %{empty_turns: empty_turns, head: head, start_head: start_head}} = run_context)
       when empty_turns > 0 and is_binary(head) and head != start_head do
    ci_fix_state?(issue, run_context) and took_base_only?(run_context)
  end

  defp ci_fix_took_base?(_issue, _run_context), do: false

  defp took_base_only?(%{took_base: took_base}), do: took_base

  # Its head is pushed first, as a park would (`push_parked_work/2`), then the run ends in a wait on
  # CI for it: the PR and CI watcher reads that head's checks, returns the ticket on green (R25) and
  # sends a fix run on red. No park, no question. A push that fails leaves the run to the idle rules.
  defp end_after_taking_base(%Issue{} = issue, %{progress: %{head: head}} = run_context) do
    case push_parked_work(issue, run_context) do
      {:error, _reason} ->
        :continue

      _pushed ->
        Logger.info("Ending the CI Fix run for #{issue_context(issue)}; its work took the base branch in, waiting for CI on its head #{head}")
        {:error, {:ci_pending, %{sha: head, runs: [%{workflow_name: "CI on the head that took the base branch in", url: nil}], run: "the CI Fix run"}}}
    end
  end

  # A Rework run that pushed a new head to its PR, with CI on it running or green, waits on that CI,
  # so it is not idle: it moves to the post-PR state, where the PR and CI watcher takes the head over. That
  # covers what `rework_finished?/3` skips, such as a Rework started by a CI failure, which stays
  # pending until the run ends. A CI-caused Rework that rightly pushes nothing takes the same handoff
  # when its head is green or still running: another run would have nothing to repair. Outside Rework,
  # `pushed_head_handoff_ci_action/2` already handed off such a head. A run whose HEAD is the PR head
  # with checks pending but that is not handed off (a reviewer-driven Rework that started on that head)
  # keeps turning, up to `agent.max_turns`, until CI settles. A CI-fix run that found the red check a
  # flake, or a merge-conflict run that found the PR no longer conflicts, rightly pushes nothing: once
  # CI on its PR head is green, that is its outcome, so it hands the PR back instead of being parked
  # (`hand_off_green_fix/3`). Any other idle run is parked.
  defp end_idle_run(%Issue{} = issue, %{progress: %{head: head}} = run_context) do
    case await_pr_head(issue, run_context) do
      {:lagging, ^head} ->
        Logger.info("Not parking #{issue_context(issue)}; waiting for GitHub to pick up its pushed head #{head} on its PR")
        :continue

      _in_sync_or_not_pushed ->
        end_idle_run_on_pr_head(issue, run_context)
    end
  end

  # A head the run pushed that GitHub has not attached to the PR yet is progress the PR can't show
  # (TP-1422): the branch is ahead of the PR head, so the run waits for GitHub, nudging the PR after
  # a minute (`PrWatch.HeadSync`), instead of reading the PR's older head as "no new commit".
  # Only an idle run gets here, and a turn counts as idle only with a readable HEAD.
  defp await_pr_head(%Issue{} = issue, %{progress: %{head: head}} = run_context) do
    case ticket_pr_url(issue, run_context.opts) do
      pr_url when is_binary(pr_url) ->
        target = %{
          repo_key: run_repo_key(issue, run_context.opts),
          issue_id: issue.id,
          pr_url: pr_url,
          head: head,
          workspace: run_context.workspace,
          worker_host: run_context.worker_host,
          run_id: Keyword.get(run_context.opts, :run_id)
        }

        github = Keyword.get(run_context.opts, :github, PullRequest)
        HeadSync.await(target, Keyword.put_new(Keyword.get(run_context.opts, :head_sync, []), :github, github))

      nil ->
        :unknown
    end
  end

  defp end_idle_run_on_pr_head(%Issue{} = issue, %{progress: %{head: head}} = run_context) do
    ci_status = pushed_head_ci_status(issue, run_context)
    ci_action = ci_action(ci_status)
    green_fix = if ci_action == :success, do: green_fix(issue, ci_status, run_context)

    cond do
      idle_rework_handoff?(issue, ci_action, run_context) ->
        hand_off_idle_rework(issue, ci_action, run_context)

      ci_action == :pending ->
        Logger.info("Not parking #{issue_context(issue)}; waiting for CI on its pushed head #{head}")
        :continue

      green_fix != nil ->
        hand_off_green_fix(issue, green_fix, run_context)

      true ->
        park_idle_run(issue, run_context)
    end
  end

  defp idle_rework_handoff?(%Issue{} = issue, ci_action, run_context) do
    ci_action in [:pending, :success] and rework_state?(issue.state) and
      (pushed_new_head?(run_context) or
         (is_map(run_context.opts[:ci_failure]) and pending_reviewer_comments(issue, run_context.opts) == []))
  end

  # A Rework a person answered a question in, whose run then changed nothing (TP-1596): the answer
  # is why, so its idle run is neither parked for no progress nor asks a second question. Once the
  # workspace HEAD is still the head the Rework started from, with a clean tree, that HEAD is the
  # attached PR's head, no reviewer comment, CI failure or conflict is pending and a question on the
  # ticket was answered since it last entered Rework, the run hands that head back to Code Review
  # with the answer as the move's reason. The newest such answer, or nil. An answered QA rework
  # (`answered_rework/2`) already went back to QA ahead of this; a run with changes, another head,
  # or no answer is parked as before.
  defp rework_answer(%Issue{id: issue_id} = issue, %{progress: %{head: head} = progress} = run_context) do
    with true <- unchanged_clean_rework_head?(issue, head, progress) and attached_pr?(issue, run_context.opts),
         %{} = answer <- answer_since_rework({:ticket, run_repo_key(issue, run_context.opts), issue_id}),
         true <- no_pending_rework_signal?(issue, run_context.opts) and pr_head?(issue, head, run_context) do
      answer
    else
      _no_answer -> nil
    end
  end

  # The newest `question.answered` after the ticket's newest entry into Rework; nil without such an
  # entry, an answer after it or a readable ledger. The answer to a hold's own question (the idle
  # park's "Run it again", a dispatch loop's, a block report's: `Questions.held_question?/1`) says
  # nothing about the work, so it never counts: a run that changes nothing after it parks again.
  defp answer_since_rework({:ticket, _repo_key, issue_id} = ticket) do
    events = with {:error, _reason} <- RunStore.list_ticket_events(issue_id, []), do: []
    {since, entry} = events |> Enum.reverse() |> Enum.split_while(&(not entered_rework?(&1)))
    if entry != [], do: Enum.find(since, &work_answer?(ticket, &1))
  end

  defp work_answer?(ticket, event) do
    Map.get(event, :type) == "question.answered" and not held_answer?(ticket, event_payload(event, :question_id))
  end

  # Whether the answered question `id` is a hold's own (`Questions.held_question?/1`).
  defp held_answer?(ticket, id) do
    question = Questions.find(ticket, id)
    question != nil and Questions.held_question?(question)
  end

  defp entered_rework?(event), do: Map.get(event, :type) == "phase.entered" and rework_state?(event_payload(event, :to))

  defp event_payload(event, key) do
    payload = Map.get(event, :payload) || %{}
    Map.get(payload, key, Map.get(payload, Atom.to_string(key)))
  end

  defp hand_off_answered_rework(%Issue{} = issue, answer, %{progress: %{head: head}} = run_context) do
    post_pr_state = post_pr_state(run_context)
    reason = "after the answer " <> answer_words(answer)
    Logger.info("Rework for #{issue_context(issue)} changed nothing on its PR head #{head} #{reason}; moving to #{post_pr_state}")

    if not handoff_emitted?(issue, run_context) do
      Handoff.emit(run_repo_key(issue, run_context.opts), issue.id, %{head: head, pr_url: ticket_pr_url(issue, run_context.opts), source: "answered_rework"})
    end

    case move_to_post_pr_state(issue, post_pr_state, reason, run_context) do
      :ok ->
        forget_rework_base(issue, run_context.opts)
        :ok

      {:error, reason} ->
        {:error, {:rework_handoff_failed, reason}}
    end
  end

  # The option it picked, else its own words, cut to a line the reason can carry.
  defp answer_words(answer) do
    words = event_payload(answer, :option) || event_payload(answer, :answer) || ""
    "“" <> String.slice(String.trim(to_string(words)), 0, 200) <> "”"
  end

  # The head moved past the one this run started on, or past the head the rework started from, so
  # rework an earlier run pushed counts too.
  defp pushed_new_head?(%{progress: progress}), do: progress.head != progress.start_head or progress.head != progress.rework_base

  defp hand_off_idle_rework(%Issue{} = issue, ci_action, run_context) do
    # A CI-caused Rework can be done without a new commit, so no push hook fired for its head. Record
    # the same handoff a finished Rework records when its push happened outside the tool hooks.
    if not handoff_emitted?(issue, run_context) do
      Handoff.emit(run_repo_key(issue, run_context.opts), issue.id, %{head: run_context.progress.head, pr_url: ticket_pr_url(issue, run_context.opts), source: "pushed_pr_head"})
    end

    with :ok <- hand_off_pushed_head(issue, ci_action, run_context) do
      forget_rework_base(issue, run_context.opts)
    end
  end

  # The fix a run that pushed nothing was dispatched for, given as the kind, whether the PR was
  # approved (in `Merging`) when the signal came, and the head it came on; or nil. A CI-fix run
  # answers a CI failure; a merge-conflict run answers a conflict, and only a PR GitHub now calls
  # `MERGEABLE` shows it needed no commit, so one still conflicting (or not computed yet) is parked
  # as before, whatever else is pending. `Rework` keeps its own rule (`rework_finished?/3`): a
  # rework that adds no commit is done only once the run hands its head off explicitly.
  defp green_fix(%Issue{} = issue, ci_status, %{opts: opts}) do
    cond do
      rework_state?(issue.state) -> nil
      is_map(opts[:pr_conflict]) and Map.get(ci_status, :mergeable) != "MERGEABLE" -> nil
      is_map(opts[:ci_failure]) -> {:ci_fix, opts[:ci_failure][:approved], opts[:ci_failure][:commit_sha]}
      is_map(opts[:pr_conflict]) -> {:conflict_fix, opts[:pr_conflict][:approved], opts[:pr_conflict][:head_sha]}
      true -> nil
    end
  end

  # Before the park asks the person, the Conductor gets a turn (`Conductor.before_park/4`,
  # `opts[:park_conductor]`): one that moved the ticket, asked the person itself or has the stage run
  # again routed it, so the ticket is not paused and the park asks nothing. One that did not route it (no
  # move, a move the guard refused, a failed turn, the Conductor off) leaves the park as it was. One turn per
  # park: a ticket that idles again on the same head after it is parked with the question.
  # A remote run that made progress is never parked: it waits on GitHub instead (`decide_after_remote_run/3`).
  defp park_idle_run(%Issue{} = issue, %{parkable: false} = run_context) do
    forget_rework_base_outside_rework(issue, run_context.opts)
    :continue
  end

  defp park_idle_run(%Issue{} = issue, run_context) do
    case conduct_before_park(issue, run_context) do
      routed when routed in [:moved, :held, :again] ->
        Logger.info("Not parking #{issue_context(issue)}: the Conductor's turn before the park routed it")
        forget_rework_base(issue, run_context.opts)
        :ok

      _not_routed ->
        park_unrouted_idle_run(issue, run_context)
    end
  end

  defp conduct_before_park(%Issue{} = issue, %{opts: opts, progress: progress} = run_context) do
    parking = %{stage: issue.state, head: Map.get(progress, :head), why: park_why(park_cause(run_context))}
    Keyword.get(opts, :park_conductor, &Conductor.before_park/3).(issue, run_repo_key(issue, opts), parking)
  end

  defp park_unrouted_idle_run(%Issue{} = issue, run_context) do
    forget_rework_base(issue, run_context.opts)
    park_idle_issue(issue, park_cause(run_context), push_parked_work(issue, run_context), run_context)
  end

  # Why a run is parked: it changed nothing, its end waited on GitHub past its bound, or it was the
  # second in a row to open no pull request.
  defp park_cause(run_context), do: Map.get(run_context, :park_cause, :changed_nothing)

  defp park_why(:changed_nothing), do: "its run changed nothing"
  defp park_why(:no_pull_request), do: "two runs in a row pushed their work and opened no pull request"
  defp park_why({:waited, wait}), do: "its run's end waited on GitHub past its hour: #{wait}"

  # The head the park leaves on the branch, which the hold reads the PR against. Commits left
  # unpushed changed nothing on origin, so they leave none the watcher could read.
  defp parked_head({:error, _reason}, _run_context), do: nil
  defp parked_head(:nothing, %{progress: %{head: head}}), do: head

  # The runner committed the run's work and pushed what it could in its sandbox: commits it could not
  # push stay there, which the park's note says.
  defp push_parked_work(%Issue{} = issue, %{unpushed: true}) do
    Logger.warning("Could not push #{issue_context(issue)}'s unpushed commits before parking it; they stay in its sandbox")
    {:error, :unpushed_in_sandbox}
  end

  defp push_parked_work(_issue, _run_context), do: :nothing

  # A fix on an approved PR (the CI failure or conflict came from `Merging`) whose PR head is still
  # the commit it came on goes back to `Merging`, where auto-merge turns on again: the approval
  # still covers the PR's diff. Any other green fix, such as a run that started on a fix an earlier
  # run pushed, goes to the post-PR state, where review judges its head.
  defp hand_off_green_fix(%Issue{} = issue, {kind, approved, signal_head}, %{progress: %{head: head, start_head: start_head}} = run_context) do
    if ci_fix_state?(issue, run_context) do
      # A CI Fix ticket that pushed nothing returns to its recorded origin whatever the origin is —
      # `Merging` included, where `return_from_ci_fix/3` releases the auto-merge hold.
      Logger.info("CI is green on #{issue_context(issue)}'s PR head #{head} after a #{fix_run_name(kind)} with no new commit; returning it to its CI Fix origin")

      return_from_ci_fix(issue, "with CI green on its PR head", run_context)
    else
      do_hand_off_green_fix(issue, {kind, approved, signal_head}, head, start_head, run_context)
    end
  end

  defp do_hand_off_green_fix(%Issue{} = issue, {kind, approved, signal_head}, head, start_head, run_context) do
    if approved == true and head == start_head and head == signal_head do
      Logger.info("#{fix_run_name(kind)} for #{issue_context(issue)} pushed nothing and CI on its PR head #{head} is green; moving back to #{@merging_state}")
      return_to_merging(issue, kind, head, run_context)
    else
      post_pr_state = post_pr_state(run_context)
      Logger.info("CI is green on #{issue_context(issue)}'s PR head #{head} after a #{fix_run_name(kind)} with no new commit; moving to #{post_pr_state}")

      case move_to_post_pr_state(issue, post_pr_state, "with CI green on its PR head", run_context) do
        :ok -> :ok
        {:error, reason} -> {:error, {:green_fix_handoff_failed, kind, reason}}
      end
    end
  end

  defp fix_run_name(:ci_fix), do: "CI fix run"
  defp fix_run_name(:conflict_fix), do: "merge conflict run"

  defp return_to_merging(%Issue{id: issue_id} = issue, kind, head, run_context) do
    label = "moving #{issue_context(issue)} back to #{@merging_state} with CI green"
    ctx = %{settings: Keyword.fetch!(run_context.opts, :settings), repo_key: run_repo_key(issue, run_context.opts)}
    move = fn -> TransitionGuard.perform(issue_id, :merge_ready, ctx) end
    comment = fn -> Tracker.create_comment(issue_id, green_fix_note(kind, head)) end

    with :ok <- with_linear_retry(move, label, run_context.opts),
         :ok <- with_linear_retry(comment, label, run_context.opts) do
      record_move_signal(issue, "handoff", %{to: @merging_state, kind: kind, head: head, move: true}, run_context.opts)
      :ok
    else
      {:error, reason} -> {:error, {:green_fix_handoff_failed, kind, reason}}
    end
  end

  defp green_fix_note(:ci_fix, head) do
    """
    Symphony moved this issue back to #{@merging_state}: the CI fix run found nothing to change and pushed no commit, and CI on the PR head `#{head}` is green, so the approval still covers the PR and auto-merge turns back on.
    """
  end

  defp green_fix_note(:conflict_fix, head) do
    """
    Symphony moved this issue back to #{@merging_state}: the merge conflict run found nothing to resolve and pushed no commit, the PR no longer conflicts with the base branch, and CI on the PR head `#{head}` is green, so the approval still covers the PR and auto-merge turns back on.
    """
  end

  # The CI action for the workspace HEAD when it is the attached PR's head, or nil. A PR with no
  # checks reported yet gives nil, so a repo without CI never waits on it and stays parkable. A
  # rerun the PR and CI watcher started on that head reads as running until its checks report again.
  defp pushed_head_ci_action(%Issue{} = issue, run_context), do: issue |> pushed_head_ci_status(run_context) |> ci_action()

  defp ci_action(nil), do: nil
  defp ci_action(ci_status), do: CiPoller.ci_action(ci_status)

  # The PR status `pushed_head_ci_action/2` reads its CI action from, or nil.
  defp pushed_head_ci_status(%Issue{} = issue, %{progress: %{head: head}} = run_context) do
    pr_url = ticket_pr_url(issue, run_context.opts)
    github = Keyword.get(run_context.opts, :github, PullRequest)

    with true <- is_binary(pr_url),
         {:ok, %{commit_sha: ^head, checks: [_ | _]} = ci_status} <-
           github.fetch_ci_status(pr_url, cwd: run_context.workspace) do
      CiPoller.put_rerun_pending(ci_status, issue.id, pending_lookup_opts(run_context.opts))
    else
      _ -> nil
    end
  end

  defp park_idle_issue(%Issue{} = issue, cause, pushed, %{opts: opts} = run_context) do
    left_head = parked_head(pushed, run_context)
    Logger.warning("Parking #{issue_context(issue)} where it is, in #{issue.state}: #{park_why(cause)}" <> idle_park_pr_note(issue, opts))

    repo_key = run_repo_key(issue, opts)
    run_park(fn -> park_issue(issue, {repo_key, left_head}, cause, pushed, opts) end)
  end

  # The park is one unit the run's stop never cuts: a person can stop the run while Linear takes the
  # note. So the park runs in a task of its own, not linked to the run, which the run awaits: a run
  # stopped mid-park leaves the task to finish the park.
  defp run_park(park) do
    metadata = Logger.metadata()

    SymphonyElixir.TaskSupervisor
    |> Task.Supervisor.async_nolink(fn ->
      Logger.metadata(metadata)
      park.()
    end)
    |> Task.await(:infinity)
  end

  # The ticket keeps its phase (TP-1175): a hold, not a move, stops its runs, so the PR and CI watcher
  # keeps it and lifts the hold when its PR changes. The hold is written before Linear is asked, so a
  # note that fails leaves the ticket held.
  defp park_issue(%Issue{id: issue_id} = issue, {repo_key, left_head}, cause, pushed, opts) do
    label = "parking #{issue_context(issue)} where it is"
    ticket = {:ticket, repo_key, issue_id}
    :ok = IdlePark.hold(ticket, issue.identifier || issue_id, issue.state, cause, PrWatch.watch(issue_id), left_head, Keyword.get(opts, :run_id))

    :ok = RuleActions.record(repo_key, issue_id, "Idle park", "paused", "In #{issue.state}, #{park_why(cause)}, so it was held where it is")

    note = idle_park_note(issue.state, cause, pushed)

    # A note Linear refuses is owed: the park stands, and the error carries the note, so whoever
    # decides again posts it (`SymphonyElixir.RemoteRuns.FinishedRun`).
    case with_linear_retry(fn -> Tracker.create_comment(issue_id, note) end, label, opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {:idle_park_failed, {:owed_note, note}, reason}}
    end
  end

  # The CI checks that keep a run that pushed from being parked read the ticket's PR. Saying
  # when there is none shows a lost PR link instead of parking without a trace.
  defp idle_park_pr_note(%Issue{} = issue, opts) do
    if attached_pr?(issue, opts), do: "", else: "; Symphony has no open PR recorded for it, so CI on its head was not checked"
  end

  # The note says whether the run's commits are all on origin, so it never claims work is there when
  # it is not.
  defp idle_park_note(phase, cause, pushed) do
    """
    Symphony parked this issue where it is, in #{phase}: #{parked_cause_note(cause)} #{parked_commit_note()} #{parked_push_note(pushed)} Symphony keeps watching its pull request and continues when the pull request gets a new commit or its checks report. Answer its question in the Inbox, or Unblock it in the Director app, to run it again where it stopped.
    """
  end

  defp parked_cause_note(:changed_nothing),
    do: "its run made no new commit, no change to its files and no state change, so another run would repeat it."

  defp parked_cause_note(:no_pull_request),
    do: "two runs in a row pushed their work and opened no pull request, so another run would likely do the same."

  defp parked_cause_note({:waited, wait}),
    do: "its run's end waited on GitHub for an hour and nothing was decided (#{wait})."

  defp parked_commit_note, do: "The workspace had no uncommitted changes, so nothing was committed."

  defp parked_push_note(:nothing), do: "Nothing was left unpushed, so nothing was pushed."
  defp parked_push_note({:error, _reason}), do: "The push to origin failed; the commits stay in its workspace."

  defp attached_pr?(%Issue{} = issue, opts), do: is_binary(ticket_pr_url(issue, opts))

  # The ticket's in-flight PR, from Symphony's record, under the repository the run resolved from it.
  defp ticket_pr_url(%Issue{} = issue, opts) do
    TicketPullRequest.current_url(%{issue | repo_key: Keyword.get(opts, :repo_key)})
  end

  defp rework_state?(state_name), do: is_binary(state_name) and normalize_issue_state(state_name) == "rework"

  # `Merging` means a human approved the merge. Parking it as post-PR quiet would move it
  # back to review and drop that approval while the landing agent waits for CI.
  defp merging_state?(state_name) when is_binary(state_name) do
    normalize_issue_state(state_name) == "merging"
  end

  # A run whose ticket is in `Merging` (a person moved it there while the run worked) while the PR
  # head's checks are pending ends as decided: the ticket stays in `Merging`, where the CI poller
  # lands it once that head settles. Only the checks the base branch requires count, when it
  # requires any, and none once the poller let the head past them (see `CiPoller.landing_action/1`).
  defp merging_ci_pending?(%Issue{} = issue, run_context) do
    pr_url = ticket_pr_url(issue, run_context.opts)

    if merging_state?(issue.state) and is_binary(pr_url) do
      github = Keyword.get(run_context.opts, :github, PullRequest)

      case github.fetch_ci_status(pr_url, cwd: run_context.workspace, required_checks: true) do
        {:ok, ci_status} ->
          maybe_wait_for_merging_ci(issue, ci_status, run_context)

        {:error, reason} ->
          Logger.warning("Could not read CI status for landing #{issue_context(issue)}; continuing reason=#{inspect(reason)}")
          false
      end
    else
      false
    end
  end

  defp maybe_wait_for_merging_ci(issue, ci_status, run_context) do
    lookup_opts = pending_lookup_opts(run_context.opts)
    ci_status = CiPoller.put_rerun_pending(ci_status, issue.id, lookup_opts)

    if CiPoller.landing_action(ci_status) == :pending do
      commit_sha = Map.get(ci_status, :commit_sha)
      Logger.info("Ending the run of #{issue_context(issue)} in #{@merging_state}; waiting for CI on #{commit_sha}")
      true
    else
      false
    end
  end

  defp put_ci_failure(opts, issue), do: Keyword.put_new_lazy(opts, :ci_failure, fn -> pending_ci_failure(issue, opts) end)

  defp pending_ci_failure(%Issue{id: issue_id}, opts), do: PrWatch.pending_ci_failure(issue_id, pending_lookup_opts(opts))

  defp put_pr_conflict(opts, issue), do: Keyword.put_new_lazy(opts, :pr_conflict, fn -> pending_pr_conflict(issue, opts) end)

  defp pending_pr_conflict(%Issue{id: issue_id}, opts), do: PrWatch.pending_pr_conflict(issue_id, pending_lookup_opts(opts))

  defp pending_reviewer_comments(%Issue{id: issue_id}, opts),
    do: PrReviewPoller.pending_reviewer_comments(issue_id, pending_lookup_opts(opts))

  # The watchers' records of the run's repository (`FinishedRun` always resolves it).
  defp pending_lookup_opts(opts), do: [repo_key: Keyword.get(opts, :repo_key)]

  # The machine's active states: the flow's own and the phase states (`Code Review`, `QA`, the CI
  # Fix lane).
  defp active_issue_state?(state_name) when is_binary(state_name) do
    normalized_state = normalize_issue_state(state_name)

    StateMachine.active_states(Config.settings!())
    |> Enum.any?(fn active_state -> normalize_issue_state(active_state) == normalized_state end)
  end

  # The repository `AgentRunner.run/3` resolved through the run's ticket record
  # (`SymphonyElixir.AgentTools.TicketRepo`): never the issue copy's key or a default.
  defp run_repo_key(_issue, opts), do: Keyword.get(opts, :repo_key)

  # Best-effort recording of a state move into the ticket's signals ledger (inert; a store failure
  # never changes the move). Runs only after the move has succeeded.
  defp record_move_signal(%Issue{id: issue_id}, name, details, opts) do
    TicketSignals.record(Keyword.get(opts, :repo_key), issue_id, name, details)
  end

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    state_name
    |> String.trim()
    |> String.downcase()
  end

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end
end
