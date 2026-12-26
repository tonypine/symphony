defmodule SymphonyElixir.AgentRunner do
  @moduledoc """
  Executes a single Linear issue in its workspace with the configured agent.
  """

  require Logger

  alias SymphonyElixir.AgentRunner.RunFailedError
  alias SymphonyElixir.ClaudeCode.AppServer, as: ClaudeAppServer
  alias SymphonyElixir.Harnesses.{EventStream, Launcher}

  alias SymphonyElixir.{
    AgentLabels,
    AgentTmpDir,
    AgentTools,
    AgentTools.Linear.CommentRegistry,
    AgentTools.TicketRepo,
    AuditLog,
    CiPoller,
    ClosedPullRequest,
    CodeReview,
    Conductor.Steer,
    Config,
    DecisionRequest,
    DependencyAudit,
    DependencyGate,
    Dispatch.DependsOn,
    EpicReview,
    FirstTurnPrompt,
    GitHub.PullRequest,
    LeftoverProcesses,
    Linear.Issue,
    Linear.TransientRetry,
    Linear.Usage,
    Notifications,
    PathUnlock,
    Pauses,
    PhaseSteps,
    PhaseSteps.LocalSink,
    PhaseSteps.StepAnswer,
    PhaseSteps.Transcript,
    PromptBuilder,
    PrReviewPoller,
    PrWatch,
    QaVerification,
    Questions,
    RemoteRuns.Control,
    RemoteRuns.HostRun,
    RunClaim,
    RunEnd,
    RunKind,
    RunStore,
    SetupBlock,
    StateMachine,
    SubIssueWait,
    TicketEvents,
    TicketFiles,
    TicketPullRequest,
    TicketSignals,
    TicketState,
    TransitionGuard,
    UsageLimit,
    Verification,
    Workspace,
    WorkspaceCleanup,
    WorkspaceHead,
    WorkspaceRebuild,
    WorkspaceSync
  }

  @dev_server_pid_key {__MODULE__, :verification_dev_server_pid}
  # The agent session the run holds now: a step walk stops it at a machine step and starts another
  # for the next agent turn, so the run's `after` stops whichever one is current.
  @session_key {__MODULE__, :agent_session}
  # The session the current agent turn started, kept for a turn that fails before returning it.
  @turn_session_key {__MODULE__, :turn_session}
  @tmp_dir_prefix "symphony-run-"

  @type worker_host :: String.t() | nil

  @doc """
  The kind of run `issue` is about to start and its model and effort, from `settings`.

  The orchestrator resolves this once per dispatch and passes it as `:run_profile`, so every
  turn of the run, continuations included, starts the agent with the same model and effort.

  A run kind may have fallbacks (`Config.runs/2`). `opts[:available?]` says whether a candidate's
  provider can take a new run; the first one that can is the profile, and the entry's own
  choice when none can, so a run that must wait waits on its first choice.
  """
  @spec run_profile(Issue.t(), Config.Schema.t(), keyword()) :: Config.Runs.Run.t()
  def run_profile(%Issue{} = issue, settings, opts \\ []) do
    [own | _fallbacks] = candidates = run_candidates(issue, settings, opts)
    Enum.find(candidates, own, Keyword.get(opts, :available?, fn _run -> true end))
  end

  @doc "Every run the issue's next run kind may start with: its own choice, then its fallbacks (`Config.runs/2`)."
  @spec run_candidates(Issue.t(), Config.Schema.t(), keyword()) :: [Config.Runs.Run.t(), ...]
  def run_candidates(%Issue{} = issue, settings, opts \\ []) do
    kind =
      RunKind.classify(issue,
        terminal_states: settings.tracker.terminal_states,
        ci_failure: pending_ci_failure(issue, opts),
        reviewer_comments: pending_reviewer_comments(issue, opts),
        settings: settings
      )

    Config.runs(settings, kind)
  end

  @spec run(map(), pid() | nil, keyword()) :: :ok | no_return()
  def run(issue, codex_update_recipient \\ nil, opts \\ []) do
    # A run belongs to its ticket and the ticket to a repository: the run's repository, its settings
    # and its workspace come from the ticket's record (run, then ticket, then repo), never from its
    # options, the issue copy or a default. A ticket whose record names no configured repository is
    # the run's error, logged by the resolver.
    case TicketRepo.resolve(%{issue_id: Map.get(issue, :id)}) do
      {:ok, repo_key} ->
        run_in_repo(issue, codex_update_recipient, opts, repo_key)

      {:error, reason} ->
        raise RunFailedError, issue_context: issue_context(issue), reason: {:ticket_repo, reason}
    end
  end

  defp run_in_repo(issue, codex_update_recipient, opts, repo_key) do
    settings = Config.settings_for_repo!(repo_key)

    opts =
      opts
      |> Keyword.put(:repo_key, repo_key)
      |> Keyword.put(:settings, settings)
      |> put_linear_wait_notice(issue, codex_update_recipient)
      |> put_tool_call_notice(issue, codex_update_recipient)

    # The orchestrator owns host retries so one worker lifetime never hops machines.
    worker_host = selected_worker_host(Keyword.get(opts, :worker_host), settings.worker.ssh_hosts)
    Usage.put_caller({:agent, Map.get(issue, :identifier)})

    Usage.put_context(%{
      run_id: Keyword.get(opts, :run_id),
      run_kind: profile_kind(Keyword.get(opts, :run_profile)),
      issue_id: Map.get(issue, :id),
      issue_identifier: Map.get(issue, :identifier),
      repo_key: repo_key
    })

    Logger.info("Starting agent run for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")

    issue |> guard_closed_pull_request(codex_update_recipient, opts, worker_host) |> end_run(issue)
  end

  @doc """
  Waits again on `kept`, the run of `issue` on a host that Symphony takes back as it starts
  (`SymphonyElixir.RemoteRuns.HostRun.resume/3`), and ends as `run/3` ends on what that wait
  answers: the task the orchestrator holds for the run is the same one as before the restart.
  `recipient` is the orchestrator; `opts` are the wait's.
  """
  @spec resume_on_host(map(), pid() | nil, HostRun.kept(), keyword()) :: :ok | no_return()
  def resume_on_host(issue, recipient, kept, opts \\ []) do
    Usage.put_caller({:agent, Map.get(issue, :identifier)})
    Logger.info("Waiting again on the run of #{issue_context(issue)} on its host run_id=#{kept.run_id} host_id=#{kept.host_id}")
    kept |> HostRun.resume(recipient, opts) |> end_run(issue)
  end

  # How a run's task ends on what its run answered.
  defp end_run(result, issue) do
    case result do
      :ok ->
        :ok

      # A run on a host the dispatch holds, or whose host refused its start for good, did not fail:
      # the orchestrator holds its ticket (`SymphonyElixir.RemoteRuns.HostRun`).
      {:error, {:host_held, hold} = reason} ->
        Logger.info("Agent run held for #{issue_context(issue)}: #{inspect(hold)}")
        exit({:shutdown, reason})

      {:error, reason} ->
        Logger.error("Agent run failed for #{issue_context(issue)}: #{inspect(reason)}")

        cond do
          hold = provider_hold_reason(reason) ->
            exit(hold)

          exits_as_is?(reason) ->
            exit(reason)

          SetupBlock.setup_block?(reason) ->
            exit({:setup_block, reason})

          linear_unavailable?(reason) ->
            exit({:linear_unavailable, reason})

          true ->
            raise RunFailedError, issue_context: issue_context(issue), reason: reason
        end
    end
  end

  # A ticket in a phase that works on its existing pull request (Code Review, QA, CI Fix, Rework,
  # Merging) whose pull request is closed — a Backlog move closes it, and moving the ticket back does
  # not reopen it — pauses on a person's decision before its workspace is built, so no run judges
  # the base branch in place of its change (`SymphonyElixir.ClosedPullRequest`).
  defp guard_closed_pull_request(issue, codex_update_recipient, opts, worker_host) do
    case ClosedPullRequest.guard(issue, Keyword.fetch!(opts, :settings), Keyword.take(opts, [:repo_key, :tracker, :store])) do
      :run -> run_where_its_kind_runs(issue, codex_update_recipient, opts, worker_host)
      :held -> :ok
      {:error, reason} -> {:error, reason}
    end
  end

  # A coding run goes to a host's sandbox (`SymphonyElixir.RunKind.coding_kinds/0`), a ticket's and a
  # pull request's (`prompt_mode: :pr`, whose sandbox is its own), and so does every QA pass; every
  # other kind runs here, in its workspace on this Mac.
  defp run_where_its_kind_runs(issue, codex_update_recipient, opts, worker_host) do
    profile = Keyword.get_lazy(opts, :run_profile, fn -> run_profile(issue, Keyword.fetch!(opts, :settings), opts) end)
    opts = Keyword.put(opts, :run_profile, profile)

    cond do
      profile.kind in RunKind.coding_kinds() -> run_on_host(issue, codex_update_recipient, opts)
      QaVerification.qa_run?(issue, Keyword.fetch!(opts, :settings)) -> run_qa_on_host(issue, codex_update_recipient, opts)
      true -> run_on_worker_host(issue, codex_update_recipient, opts, worker_host)
    end
  end

  # A QA pass claims its ticket as a run here does, then runs its guards on
  # Symphony's clone at the pull request's head (`QaVerification.run_on_host/2`), which send the
  # pass on and wait for its end: no workspace, hook or dev server is built on this Mac.
  defp run_qa_on_host(issue, codex_update_recipient, opts) do
    with {:ok, claimed_issue} <- RunClaim.ensure_in_progress(issue, opts) do
      qa_opts =
        Keyword.merge(opts,
          on_message: codex_message_handler(codex_update_recipient, claimed_issue),
          host_run_recipient: codex_update_recipient
        )

      Keyword.get(opts, :qa_verification, QaVerification).run_on_host(claimed_issue, qa_opts)
    end
  end

  # A run on a host claims its ticket and passes the ticket summary's gate as a run here does, then
  # waits on its host (`SymphonyElixir.RemoteRuns.HostRun`); it builds no workspace on this Mac.
  defp run_on_host(issue, codex_update_recipient, opts) do
    with {:ok, claimed_issue} <- RunClaim.ensure_in_progress(issue, opts) do
      case PromptBuilder.ticket_ledger_gate(claimed_issue, repo_key: run_repo_key(claimed_issue, opts)) do
        :start -> HostRun.run(claimed_issue, codex_update_recipient, opts)
        gate -> stop_for_ticket_summary(gate, claimed_issue, opts)
      end
    end
  end

  # The orchestrator holds the provider's runs until the limit resets instead of failing the run;
  # it does the same, until a probe gets through, for a model API the agent couldn't reach.
  # An epic review's or the QA state's agent reports either one as `{:usage_limited, info}`.
  defp provider_hold_reason({:usage_limited, %{} = info}) do
    if UsageLimit.api_unreachable?(info), do: {:model_api_unreachable, info}, else: {:usage_limited, info}
  end

  defp provider_hold_reason({:model_api_unreachable, %{}} = reason), do: reason
  defp provider_hold_reason(_reason), do: nil

  # The reasons the orchestrator reads as they are: the tool-failure circuit breaker, and a run
  # waiting for CI.
  defp exits_as_is?({cut_off, _error}) when cut_off in [:host_restarted, :out_of_memory, :symphony_unreachable], do: true
  defp exits_as_is?(reason), do: terminal_tool_failure_circuit_breaker?(reason) or ci_pending?(reason)

  # A run that found CI still running, such as an epic review on the commit it reviews: the
  # orchestrator starts it again after a short wait instead of failing the run
  # (`SymphonyElixir.EpicReview`).
  defp ci_pending?({:ci_pending, %{}}), do: true
  defp ci_pending?(_reason), do: false

  defp terminal_tool_failure_circuit_breaker?({:tool_failure_circuit_breaker, _payload}), do: true
  defp terminal_tool_failure_circuit_breaker?(_reason), do: false

  # Tells the orchestrator before each wait on Linear in this run, so its stall check and
  # no-progress watchdog count the wait as activity instead of restarting the run.
  defp put_linear_wait_notice(opts, %{id: issue_id}, recipient) when is_binary(issue_id) and is_pid(recipient) do
    notify = fn _reason, delay_ms -> send(recipient, {:linear_wait, issue_id, delay_ms}) end
    Keyword.update(opts, :linear_retry_opts, [on_wait: notify], &Keyword.put_new(&1, :on_wait, notify))
  end

  defp put_linear_wait_notice(opts, _issue, _recipient), do: opts

  # Tells the orchestrator as each of Symphony's own MCP tool calls in this run starts and ends;
  # see `SymphonyElixir.McpServer`.
  defp put_tool_call_notice(opts, %{id: issue_id}, recipient) when is_binary(issue_id) and is_pid(recipient) do
    Keyword.put_new(opts, :on_tool_call, fn event -> send(recipient, {:mcp_tool_call, issue_id, event}) end)
  end

  defp put_tool_call_notice(opts, _issue, _recipient), do: opts

  # A step that still could not reach Linear once its wait ran out, such as
  # `{:idle_park_failed, {:owed_note, note}, {:linear_rate_limited, until_ms}}`, failed through no fault of the
  # issue; the orchestrator retries the run without counting an attempt.
  defp linear_unavailable?(reason) when is_tuple(reason) and tuple_size(reason) > 1 do
    reason |> elem(tuple_size(reason) - 1) |> TransientRetry.transient?()
  end

  defp linear_unavailable?(_reason), do: false

  defp run_on_worker_host(issue, codex_update_recipient, opts, worker_host) do
    Logger.info("Starting worker attempt for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}")
    settings = Keyword.fetch!(opts, :settings)

    case Verification.context_for_agent(issue, Keyword.put(opts, :worker_host, worker_host)) do
      {:ok, verification} ->
        verification_env = Verification.env(verification)

        case workspace_for_issue(issue, codex_update_recipient, opts, worker_host) do
          {:ok, workspace} ->
            send_worker_runtime_info(codex_update_recipient, issue, worker_host, workspace)
            tmp_dirs = run_tmp_dirs(workspace, worker_host, opts)
            opts = put_agent_tmp_dir(opts, tmp_dirs, issue)

            result =
              try do
                with :ok <-
                       Workspace.run_before_run_hook(workspace, issue, worker_host,
                         env: verification_env,
                         settings: settings,
                         on_hook: workspace_hook_listener(codex_update_recipient, issue)
                       ),
                     {:ok, dev_server_pid} <-
                       Verification.start_dev_server(verification, workspace, settings: settings) do
                  remember_verification_dev_server(dev_server_pid)

                  # The registry of the comments this run owns starts here, so the reviews a run
                  # can turn into (code review, QA, epic review) share it with the agent's turns.
                  with {:ok, linear_comment_registry} <- CommentRegistry.start_link([]),
                       {:ok, claimed_issue} <- RunClaim.ensure_in_progress(issue, opts) do
                    run_issue(
                      workspace,
                      claimed_issue,
                      codex_update_recipient,
                      Keyword.put(opts, :linear_comment_registry, linear_comment_registry),
                      worker_host
                    )
                  end
                end
              after
                Workspace.run_after_run_hook(workspace, issue, worker_host,
                  env: verification_env,
                  settings: settings
                )

                stop_remembered_verification_dev_server()
                stop_leftover_processes(workspace, tmp_dirs, issue, worker_host, opts)
                Verification.release(verification, "after_run completed")
              end

            finish_agent_tmp_dir(result, tmp_dirs, issue)
            result

          {:error, {:branch_already_checked_out_elsewhere, details}} = error ->
            log_branch_collision(issue, worker_host, details)
            Verification.release(verification, "workspace setup failed")
            error

          {:error, reason} ->
            Verification.release(verification, "workspace setup failed")
            {:error, reason}
        end

      {:error, reason} ->
        {:error, reason}
    end
  end

  defp remember_verification_dev_server(pid) when is_pid(pid), do: Process.put(@dev_server_pid_key, pid)
  defp remember_verification_dev_server(_pid), do: :ok

  defp stop_remembered_verification_dev_server do
    case Process.delete(@dev_server_pid_key) do
      pid when is_pid(pid) -> Verification.stop_dev_server(pid)
      _ -> :ok
    end
  end

  @doc """
  The temp folders a local run in `workspace` may use, one under each of `bases`: the run
  takes the first one it can create (see `SymphonyElixir.AgentTmpDir`). Named after a short
  hash of the workspace, so `SymphonyElixir.StrayProcesses` can name the folder of a run in
  flight and the next run of the workspace removes one a failed run kept.
  """
  @spec tmp_dirs(Path.t(), [Path.t()]) :: [Path.t()]
  def tmp_dirs(workspace, bases \\ tmp_bases()), do: AgentTmpDir.paths(@tmp_dir_prefix, workspace, bases)

  # The test suite points runs at a folder of its own, so the folders failed runs keep stay out of `/tmp`.
  defp tmp_bases, do: Application.get_env(:symphony_elixir, :agent_run_tmp_bases) || AgentTmpDir.default_bases()

  # A remote worker's agent keeps its host's temp folder.
  defp run_tmp_dirs(workspace, nil, opts), do: tmp_dirs(workspace, Keyword.get_lazy(opts, :agent_tmp_bases, &tmp_bases/0))
  defp run_tmp_dirs(_workspace, _worker_host, _opts), do: []

  # Every agent session of the run gets the folder as its `$TMPDIR`, writable in its sandbox. A
  # run that can't create one still runs, with the runtime's default temp folder.
  defp put_agent_tmp_dir(opts, [], _issue), do: opts

  defp put_agent_tmp_dir(opts, tmp_dirs, issue) do
    case AgentTmpDir.create(tmp_dirs) do
      {:ok, tmp_dir} ->
        opts
        |> Keyword.put(:agent_tmp_dir, tmp_dir)
        |> Keyword.update!(:settings, &AgentTmpDir.allow_write(&1, tmp_dir))

      :error ->
        Logger.warning("Could not create a temp folder for #{issue_context(issue)}; the agent uses its runtime's default one paths=#{inspect(tmp_dirs)}")
        opts
    end
  end

  # Removed when the run succeeds, kept for debugging when it fails (until the workspace's next run).
  defp finish_agent_tmp_dir(:ok, tmp_dirs, _issue), do: Enum.each(tmp_dirs, &File.rm_rf/1)

  defp finish_agent_tmp_dir(_result, tmp_dirs, issue) do
    for tmp_dir <- tmp_dirs, File.dir?(tmp_dir) do
      Logger.info("Keeping the temp folder of a failed run for debugging #{issue_context(issue)} path=#{tmp_dir}")
    end

    :ok
  end

  # Stops what the agent left running in its workspace or temp folder, detached ones
  # included (see `SymphonyElixir.LeftoverProcesses`). The process table is read on this
  # host, so a remote worker's processes are left alone.
  defp stop_leftover_processes(workspace, tmp_dirs, issue, nil, opts) do
    leftover_opts = opts |> Keyword.get(:leftover_processes, []) |> Keyword.put(:log_context, issue_context(issue))
    claude_task_dirs = LeftoverProcesses.claude_task_dirs(workspace, Keyword.get(opts, :claude_tmp_dir, "/tmp"))
    LeftoverProcesses.stop_under([workspace | tmp_dirs ++ claude_task_dirs], leftover_opts)
    :ok
  end

  defp stop_leftover_processes(_workspace, _tmp_dirs, _issue, _worker_host, _opts), do: :ok

  defp workspace_for_issue(issue, codex_update_recipient, opts, worker_host) do
    # A removal of this issue's workspace may still be running from when it last ended.
    WorkspaceCleanup.await(issue.identifier)

    case Keyword.get(opts, :workspace_path) do
      workspace when is_binary(workspace) and workspace != "" ->
        with :ok <- Workspace.validate(workspace, worker_host) do
          {:ok, workspace}
        end

      _ ->
        issue
        |> sync_workspace_to_pr_head(opts, worker_host)
        |> rebuild_start(issue, opts, worker_host)
        |> Workspace.create_for_issue(worker_host, Keyword.get(opts, :repo_key),
          active_workspace_identifiers: Keyword.get(opts, :active_workspace_identifiers, []),
          on_hook: workspace_hook_listener(codex_update_recipient, issue)
        )
    end
  end

  # Tells the orchestrator a workspace hook is running, and until when, so its stall
  # and watchdog clocks wait out the hook's own timeout rather than end the run.
  defp workspace_hook_listener(recipient, %Issue{id: issue_id}) when is_pid(recipient) and is_binary(issue_id) do
    fn
      {:started, hook_name, timeout_ms} ->
        deadline = DateTime.add(DateTime.utc_now(), timeout_ms, :millisecond)
        send(recipient, {:worker_runtime_info, issue_id, %{workspace_hook: %{name: hook_name, deadline: deadline}}})

      {:finished, _hook_name} ->
        send(recipient, {:worker_runtime_info, issue_id, %{workspace_hook: nil}})
    end
  end

  defp workspace_hook_listener(_recipient, _issue), do: nil

  # When an issue is dispatched to rework an existing PR (resolve a merge
  # conflict or address reviewer comments), the workspace must reflect the
  # latest PR head before the run. A kept local workspace on the PR's branch is
  # brought there by the one newest-known-head rule (`SymphonyElixir.WorkspaceSync`):
  # a person's push is fetched and the workspace reset to it, unpushed work is
  # pushed first, and the workspace is then reused as it is (no base ref, so no
  # second reset). Otherwise (a fresh worktree, an SSH worker, no PR recorded, or
  # a workspace the rule would not reset) the workspace branch/base ref is pinned
  # at the PR head, mirroring the explicit PR-run wiring (`SymphonyElixir.PrRun`):
  # a fresh worktree starts there, and a reused one keeps its local work under
  # refs/symphony/orphaned before the reset. An explicit base ref already on the
  # issue (PR runs) is left untouched. Fork/cross-repo CI reworks deliberately do
  # not pin to origin/<head_ref>, because that ref is not guaranteed to exist in
  # the local origin remote.
  defp sync_workspace_to_pr_head(%Issue{workspace_base_ref: ref} = issue, _opts, _worker_host)
       when is_binary(ref) and ref != "",
       do: issue

  defp sync_workspace_to_pr_head(%Issue{} = issue, opts, worker_host) do
    case resolve_pr_head_ref(issue, opts) do
      head_ref when is_binary(head_ref) and head_ref != "" ->
        if kept_workspace_synced?(issue, head_ref, opts, worker_host),
          do: %Issue{issue | workspace_branch: head_ref},
          else: %Issue{issue | workspace_branch: head_ref, workspace_base_ref: "origin/#{head_ref}"}

      _ ->
        issue
    end
  end

  # The run profile is a `Config.Runs.Run` struct, which has no Access.
  defp profile_kind(%{kind: kind}) when not is_nil(kind), do: to_string(kind)
  defp profile_kind(_profile), do: nil

  defp kept_workspace_synced?(issue, head_ref, opts, nil) do
    repo_key = run_repo_key(issue, opts)
    settings = Keyword.fetch!(opts, :settings)

    with {:ok, workspace} <- Workspace.local_path_for_issue(issue, repo_key),
         true <- File.dir?(workspace),
         {:ok, %{head: head}} <-
           WorkspaceSync.sync(issue, workspace,
             run_kind: RunKind.classify(issue, settings: settings),
             repo_key: repo_key,
             settings: settings,
             expected_branch: head_ref
           ) do
      Logger.info("Reusing #{issue_context(issue)}'s kept workspace on the PR head #{String.slice(head, 0, 12)}")
      true
    else
      _not_synced -> false
    end
  end

  defp kept_workspace_synced?(_issue, _head_ref, _opts, _worker_host), do: false

  # A workspace made again (reclaimed, its folder deleted, the ticket moved host) starts on the newest
  # head Symphony knows of the ticket's branch, never main while a branch exists anywhere
  # (`SymphonyElixir.WorkspaceRebuild`). That choice also replaces the `origin/<head>` pin
  # `sync_workspace_to_pr_head/3` puts on a rework, which misses a newer unpushed head a run recorded;
  # an explicit base ref the issue came with (PR runs) is left untouched.
  defp rebuild_start(issue, %Issue{workspace_base_ref: ref}, _opts, _worker_host) when is_binary(ref) and ref != "", do: issue

  defp rebuild_start(issue, _dispatched, opts, worker_host) do
    WorkspaceRebuild.start(issue,
      repo_key: run_repo_key(issue, opts),
      settings: Keyword.fetch!(opts, :settings),
      worker_host: worker_host,
      run_id: Keyword.get(opts, :run_id)
    )
  end

  # A pending merge conflict wins (its snapshot pins the exact head); otherwise
  # reviewer-comment and same-repo CI reworks target the same PR head branch.
  defp resolve_pr_head_ref(issue, opts) do
    case resolve_pr_conflict(issue, opts) do
      %{head_ref: head_ref} when is_binary(head_ref) and head_ref != "" ->
        head_ref

      _ ->
        pending_reviewer_rework_head_ref(issue, opts) || pending_ci_rework_head_ref(issue, opts) ||
          renamed_issue_pr_head_ref(issue, opts)
    end
  end

  # Workspaces and branches default to `auto/<identifier>`, but the identifier
  # changes when the Linear team key is renamed (TON-218 -> TP-218). Without
  # this, the next dispatch builds a fresh `auto/TP-218` worktree and the scoped
  # GitHub tools, which resolve the PR from the workspace's current branch, no
  # longer see the PR opened on `auto/TON-218`. When the attached PR is still
  # open, same-repo, and its head is this issue's branch under the old key, keep
  # working on that head. Lookup failures fall back to the default branch.
  #
  # Any other head is ignored: Linear links a PR to every issue its body names after
  # a word such as "Part of", so a parent can carry its sub-ticket's PR, and taking
  # that head would put the parent's run on the sub-ticket's branch.
  defp renamed_issue_pr_head_ref(%Issue{identifier: identifier} = issue, opts) when is_binary(identifier) do
    case ticket_pr_url(issue, opts) do
      pr_url when is_binary(pr_url) -> open_own_pr_head_ref(issue, pr_url, opts)
      nil -> nil
    end
  end

  defp renamed_issue_pr_head_ref(_issue, _opts), do: nil

  defp open_own_pr_head_ref(issue, pr_url, opts) do
    github = Keyword.get(opts, :github, PullRequest)

    case github.fetch_ci_status(pr_url, []) do
      {:ok, %{state: "OPEN", is_cross_repository: false, head_ref_name: head_ref}}
      when is_binary(head_ref) and head_ref != "" ->
        renamed_own_head_ref(issue, pr_url, head_ref)

      _status ->
        nil
    end
  end

  defp renamed_own_head_ref(%Issue{identifier: identifier} = issue, pr_url, head_ref) do
    cond do
      head_ref == "auto/" <> identifier ->
        nil

      renamed_issue_branch?(identifier, head_ref) ->
        head_ref

      true ->
        Logger.warning("Ignoring attached PR on another issue's branch #{issue_context(issue)} pr_url=#{pr_url} head_ref=#{head_ref}")
        nil
    end
  end

  # The same issue number under another team key: `auto/TON-218` for `TP-218`.
  defp renamed_issue_branch?(identifier, "auto/" <> branch_identifier) do
    case {issue_number(identifier), issue_number(branch_identifier)} do
      {number, number} when is_binary(number) -> true
      _numbers -> false
    end
  end

  defp renamed_issue_branch?(_identifier, _head_ref), do: false

  defp issue_number(identifier) do
    case Regex.run(~r/\A[A-Za-z][A-Za-z0-9]*-(\d+)\z/, identifier) do
      [_identifier, number] -> number
      nil -> nil
    end
  end

  # Reuse an already-resolved conflict snapshot when the caller supplied one
  # (same precedence as put_pr_conflict/2), otherwise look it up in the store.
  defp resolve_pr_conflict(issue, opts) do
    if Keyword.has_key?(opts, :pr_conflict) do
      Keyword.get(opts, :pr_conflict)
    else
      pending_pr_conflict(issue, opts)
    end
  end

  defp pending_reviewer_rework_head_ref(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    PrReviewPoller.pending_pr_head_ref(issue_id, pending_lookup_opts(issue, opts))
  end

  defp pending_reviewer_rework_head_ref(_issue, _opts), do: nil

  defp pending_ci_rework_head_ref(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    case PrWatch.pending_ci_failure(issue_id, pending_lookup_opts(issue, opts)) do
      %{is_cross_repository: false, head_ref_name: head_ref} when is_binary(head_ref) and head_ref != "" ->
        head_ref

      _ci_failure ->
        nil
    end
  end

  defp pending_ci_rework_head_ref(_issue, _opts), do: nil

  @doc """
  The `on_message` hook of every run kind: it forwards each streamed agent event to the
  orchestrator as `{:codex_worker_update, issue_id, update}`, which records the run's session id
  and activity on its running entry. Code Review and QA chain it after their own collectors.
  """
  @spec codex_message_handler(pid() | nil, Issue.t()) :: (term() -> :ok)
  def codex_message_handler(recipient, issue) do
    fn message ->
      send_codex_update(recipient, issue, message)
    end
  end

  defp send_codex_update(recipient, %Issue{id: issue_id}, message) when is_binary(issue_id) and is_pid(recipient) do
    payload = ClaudeAppServer.event_to_update(message) || message
    send(recipient, {:codex_worker_update, issue_id, payload})
    :ok
  end

  defp send_codex_update(_recipient, _issue, _message), do: :ok

  defp send_worker_runtime_info(recipient, %Issue{id: issue_id}, worker_host, workspace)
       when is_binary(issue_id) and is_pid(recipient) and is_binary(workspace) do
    send(
      recipient,
      {:worker_runtime_info, issue_id,
       %{
         worker_host: worker_host,
         workspace_path: workspace
       }}
    )

    :ok
  end

  defp send_worker_runtime_info(_recipient, _issue, _worker_host, _workspace), do: :ok

  # The head the run's workspace held before its first turn, once its hooks ran: the orchestrator
  # reads what the run changed from it when the run ends (`WorkspaceHead.changes/3`).
  defp send_start_head(recipient, %Issue{id: issue_id}, head) when is_pid(recipient) and is_binary(issue_id) and is_binary(head),
    do: send(recipient, {:worker_runtime_info, issue_id, %{start_head: head}})

  defp send_start_head(_recipient, _issue, _head), do: :ok

  defp send_agent_session_info(recipient, %Issue{id: issue_id}, agent_module, session)
       when is_binary(issue_id) and is_pid(recipient) and is_atom(agent_module) do
    send(
      recipient,
      {:worker_runtime_info, issue_id,
       %{
         agent_module: agent_module,
         agent_session: session
       }}
    )

    :ok
  end

  defp send_agent_session_info(_recipient, _issue, _agent_module, _session), do: :ok

  # Reuse the registry started with the run and merge in ids recovered from Linear; fall back to
  # a fresh registry for callers that start the turns themselves.
  defp ensure_comment_registry(opts, seed_ids) do
    case Keyword.get(opts, :linear_comment_registry) do
      pid when is_pid(pid) ->
        Enum.each(seed_ids, &CommentRegistry.record(pid, &1))
        {:ok, pid}

      nil ->
        CommentRegistry.start_link(seed_ids: seed_ids)
    end
  end

  # A `Code Review` ticket is reviewed rather than executed
  # (`SymphonyElixir.CodeReview`), and its epic parent reviewed once its sub-tickets are terminal
  # (`SymphonyElixir.EpicReview`); its `QA` ticket never runs here (`run_qa_on_host/3`). Anything
  # else is an ordinary run.
  defp run_issue(workspace, issue, codex_update_recipient, opts, worker_host) do
    walkthrough_opts =
      opts
      |> Keyword.put(:worker_host, worker_host)
      |> Keyword.put(:on_message, codex_message_handler(codex_update_recipient, issue))
      |> Keyword.put(:host_run_recipient, codex_update_recipient)

    case Keyword.get(opts, :code_review, CodeReview).run(issue, workspace, walkthrough_opts) do
      :skip -> run_epic_or_parent_run(workspace, issue, codex_update_recipient, opts, walkthrough_opts, worker_host)
      result -> result
    end
  end

  # The epic review is machine-owned and applies to an epic parent
  # (`SymphonyElixir.EpicReview.epic_review_run?/2`), so an epic is never executed turn by turn.
  defp run_epic_or_parent_run(workspace, issue, codex_update_recipient, opts, walkthrough_opts, worker_host) do
    case Keyword.get(opts, :epic_review, EpicReview).run(issue, workspace, walkthrough_opts) do
      :skip -> run_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host)
      result -> result
    end
  end

  # A ticket whose history summary is over its size limit starts no agent until the Director says how
  # it goes on (`PromptBuilder.ticket_ledger_gate/2`).
  defp run_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host) do
    with :ok <- sync_landing_workspace(workspace, issue, opts, worker_host) do
      case PromptBuilder.ticket_ledger_gate(issue, repo_key: run_repo_key(issue, opts)) do
        :start -> start_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host)
        gate -> stop_for_ticket_summary(gate, issue, opts)
      end
    end
  end

  # A landing run in `Merging` stands on the PR's current head, like a review or a QA run
  # (`SymphonyElixir.WorkspaceSync.before_run/3`): it never lands from a stale workspace.
  defp sync_landing_workspace(workspace, issue, opts, worker_host) do
    settings = Keyword.fetch!(opts, :settings)

    case RunKind.classify(issue, settings: settings) do
      :landing ->
        WorkspaceSync.before_run(issue, workspace,
          run_kind: :landing,
          repo_key: run_repo_key(issue, opts),
          settings: settings,
          worker_host: worker_host
        )

      _other ->
        :ok
    end
  end

  # The run ends like any run a hold stopped: not a failure, and the hold, not a retry, says when the
  # ticket runs again. A request that can't be raised fails the run, so the next one asks again.
  defp stop_for_ticket_summary({:ask, request}, issue, opts) do
    case DecisionRequest.ask(issue, request, [repo_key: run_repo_key(issue, opts)] ++ Keyword.take(opts, [:tracker])) do
      :ok ->
        Logger.info("Starting no agent for #{issue_context(issue)}: its ticket summary is over ledger.prompt_brief_max_tokens; asked the Director how it goes on")
        :ok

      {:error, reason} ->
        {:error, {:ticket_summary_request_failed, reason}}
    end
  end

  defp stop_for_ticket_summary(:waiting, issue, _opts) do
    Logger.info("Starting no agent for #{issue_context(issue)}: its ticket summary is over ledger.prompt_brief_max_tokens and the Director's answer is pending")
    :ok
  end

  defp stop_for_ticket_summary(:cancel, issue, opts) do
    case cancel_issue(issue, opts) do
      {:ok, state} ->
        record_move_signal(issue, "decision returned", %{move: "cancel", from: issue.state, to: state}, opts)
        Logger.info("Moved #{issue_context(issue)} to #{state}: the Director canceled it over its ticket summary")
        :ok

      {:error, reason} ->
        {:error, {:ticket_summary_cancel_failed, reason}}
    end
  end

  # The team's canceled state, under either spelling.
  defp cancel_issue(issue, opts) do
    ctx = %{repo_key: run_repo_key(issue, opts)}

    Enum.reduce_while(["Canceled", "Cancelled"], {:error, :state_not_found}, fn state, _result ->
      case TransitionGuard.perform(issue.id, :director_move, Map.put(ctx, :target, state), Keyword.take(opts, [:tracker])) do
        :ok -> {:halt, {:ok, state}}
        {:error, :state_not_found} = error -> {:cont, error}
        error -> {:halt, error}
      end
    end)
  end

  defp start_codex_turns(workspace, issue, codex_update_recipient, opts, worker_host) do
    settings = Keyword.fetch!(opts, :settings)
    max_turns = Keyword.get(opts, :max_turns, settings.execution.max_turns)

    seed_ids = AgentTools.Linear.recover_comment_registry_seeds(issue, settings.tracker.kind, Keyword.take(opts, [:linear_retry_opts]))

    opts =
      opts
      |> Keyword.put_new_lazy(:run_profile, fn -> run_profile(issue, settings, opts) end)
      |> put_path_unlocks(issue)

    # From here on the settings are the run's: its harness, its command and their defaults.
    settings = run_settings(settings, Keyword.fetch!(opts, :run_profile))
    opts = Keyword.put(opts, :settings, settings)

    with {:ok, agent_module} <- agent_module(opts),
         {:ok, linear_comment_registry} <- ensure_comment_registry(opts, seed_ids) do
      opts = Keyword.put(opts, :linear_comment_registry, linear_comment_registry)

      # Capture pending rework context (reviewer comments, CI failure, PR
      # conflict) up front so every turn of the run sees the same snapshot as
      # the first-turn prompt, even if the pending records get completed
      # mid-run.
      run_opts = FirstTurnPrompt.put_prompt_context(opts, issue)

      # The prompt says the run walks a step list only when it does.
      walk = new_walk(Keyword.fetch!(opts, :run_profile))
      run_opts = Keyword.put_new(run_opts, :step_runner, walk != nil)

      run_context = %{
        workspace: workspace,
        issue: issue,
        codex_update_recipient: codex_update_recipient,
        opts: run_opts,
        worker_host: worker_host,
        dispatch_pr_url: ticket_pr_url(issue, run_opts),
        walk: walk
      }

      send_start_head(codex_update_recipient, issue, read_workspace_head(workspace, worker_host, run_opts))

      try do
        start_walk(agent_module, run_context, max_turns)
      after
        stop_current_session(agent_module)
      end
    end
  end

  # A run of a kind whose step list (`phases`) holds a machine step walks it
  # (`SymphonyElixir.PhaseSteps`): each delegated or orchestrated step is an agent turn, each machine
  # step runs between turns with the session stopped and the slot free. Any other run is one agent
  # session, turn after turn. A coding run's central list (`SymphonyElixir.StepList`) is walked by
  # the runner in its sandbox (`SymphonyElixir.Runner.Walk`), never here.
  defp new_walk(%{kind: kind}) do
    steps = PhaseSteps.steps(kind)

    if PhaseSteps.walk?(steps),
      do: %{
        steps: steps,
        step: hd(steps),
        carry: nil,
        started_ms: nil,
        started_at: nil,
        notes: %{},
        answers: [],
        session_id: nil,
        lines: [],
        transcript_offsets: %{}
      }
  end

  defp new_walk(_profile), do: nil

  # A list that opens on machine steps runs them before the first turn. A ticket whose last step
  # paused on a Question that is answered now, by a run that is gone (Symphony restarted while it
  # waited), resumes on that step. A ticket whose last run Symphony's restart interrupted goes on
  # from where that run stopped (`PhaseSteps.restart_point/2`, TP-1590).
  defp start_walk(agent_module, %{walk: %{steps: steps, step: step}} = run_context, max_turns) do
    context = step_context(run_context)

    case PhaseSteps.resume_point(steps, context) do
      {paused, questions} ->
        Logger.info("Resuming step #{paused.id} of #{issue_context(run_context.issue)} on the answers to questions #{Enum.map_join(questions, ", ", & &1.id)}")
        resume_on_answers(agent_module, run_context, paused, questions, max_turns)

      nil ->
        start_walk_at(agent_module, run_context, PhaseSteps.restart_point(steps, context), step, max_turns)
    end
  end

  defp start_walk(agent_module, run_context, max_turns), do: start_turn_session(agent_module, run_context, 1, max_turns)

  defp start_walk_at(agent_module, run_context, %{} = point, _step, max_turns) do
    Logger.info(
      "Going on at step #{point.step.id} of #{issue_context(run_context.issue)} after Symphony restarted mid-run " <>
        "resumed_session=#{is_binary(point.session_id)}"
    )

    go_on_after_restart(agent_module, run_context, point, max_turns)
  end

  defp start_walk_at(agent_module, run_context, nil, step, max_turns) do
    if PhaseSteps.machine?(step),
      do: run_machine_steps(agent_module, nil, run_context, step, 0, max_turns),
      else: start_turn_session(agent_module, run_context, 1, max_turns)
  end

  # A machine step runs (again, when the restart stopped it); an agent step gets its turn with a
  # note of the restart, in the interrupted turn's session when it was stopped mid-turn. A session
  # that can't be resumed is replaced by a new one at the same step (`do_run_codex_turns/5`).
  defp go_on_after_restart(agent_module, %{walk: walk} = run_context, %{step: step} = point, max_turns) do
    if PhaseSteps.machine?(step) do
      run_machine_steps(agent_module, nil, run_context, step, 0, max_turns)
    else
      notes = %{restarted: if(point.mid_step, do: :mid_step, else: :between_steps)}
      run_context = %{run_context | walk: %{walk | step: step, carry: point.carry, notes: notes}}

      run_context =
        if is_binary(point.session_id),
          do: Map.merge(run_context, %{resume_session_id: point.session_id, restart_session: point.session_id}),
          else: run_context

      start_turn_session(agent_module, run_context, 1, max_turns)
    end
  end

  defp start_turn_session(agent_module, run_context, turn_number, max_turns) do
    %{workspace: workspace, worker_host: worker_host, issue: issue, opts: opts} = run_context
    recipient = run_context.codex_update_recipient

    with {:ok, session} <- start_agent_session(agent_module, workspace, worker_host, issue, opts) do
      Process.put(@session_key, session)
      send_agent_session_info(recipient, issue, agent_module, session)
      do_run_codex_turns(agent_module, session, Map.put(run_context, :fresh_session, true), turn_number, max_turns)
    end
  end

  defp stop_current_session(agent_module) do
    case Process.delete(@session_key) do
      nil -> :ok
      session -> agent_module.stop_session(session)
    end
  end

  defp do_run_codex_turns(agent_module, app_session, run_context, turn_number, max_turns) do
    %{
      workspace: workspace,
      issue: issue,
      opts: opts
    } = run_context

    run_id = Keyword.get(opts, :run_id)
    # The Conductor's steers waiting for this run open its prompt (`SymphonyElixir.Conductor.Steer`).
    # An answer the person changed after the run went on from it opens the turn, as on a host; the
    # run takes it once the turn ran with it.
    owed = owed_corrections(run_context)

    prompt =
      run_id
      |> Steer.turn_prompt(Map.get(run_context, :steer_now), fn -> walk_turn_prompt(run_context, turn_number, max_turns) end)
      |> PromptBuilder.open_message(PhaseSteps.corrections_section(owed))

    audit_prompt_sent(issue, run_id, prompt, turn_number, max_turns, agent_module, opts)
    run_context = start_walk_turn(run_context)

    turn_result = Steer.during_turn(run_id, fn -> run_agent_turn(agent_module, app_session, prompt, run_context) end)
    # A resumed step's conversation is resumed once, by its first turn.
    restart_session = Map.get(run_context, :restart_session)
    run_context = run_context |> Map.drop([:resume_session_id, :steer_now, :restart_session]) |> keep_turn_transcript(turn_result)

    case turn_result do
      # The Conductor steered the run now: the same session goes on with its steer as a new turn,
      # which counts as no turn of its own and spends no retry.
      {:error, {:conductor_interrupted, session_id}} ->
        resumed = if is_binary(session_id), do: %{resume_session_id: session_id, steer_now: true}, else: %{}
        do_run_codex_turns(agent_module, app_session, Map.merge(run_context, resumed), turn_number, max_turns)

      {:ok, turn_session} ->
        Logger.info("Completed agent run for #{issue_context(issue)} session_id=#{turn_session[:session_id]} workspace=#{workspace} turn=#{turn_number}/#{max_turns}")
        took_corrections(run_context, opts, owed)

        run_context =
          run_context
          |> Map.put(:taken_back, PhaseSteps.taken_back_questions(owed))
          |> remember_turn_session(turn_session)
          |> remember_background_wait(issue, turn_session)

        case maybe_hold_for_dependency_approval(workspace, issue, turn_session, run_context) do
          :ok ->
            continue_after_turn(issue, opts, run_context, agent_module, app_session, turn_number, max_turns)

          {:hold, _items} ->
            :ok

          {:error, reason} ->
            {:error, reason}
        end

      {:error, reason} = error ->
        if fresh_session_after_restart?(restart_session, reason),
          do: fresh_session_after_restart(agent_module, run_context, restart_session, reason, turn_number, max_turns),
          else: error
    end
  end

  # The session a restart interrupted could not be resumed (its store is gone, or the agent
  # refused it): a new session takes the same step once, with the ticket's history of what is
  # done. A usage limit is the run's, as for any turn.
  defp fresh_session_after_restart?(_restart_session, reason)
       when is_tuple(reason) and elem(reason, 0) in [:usage_limited, :model_api_unreachable],
       do: false

  defp fresh_session_after_restart?(restart_session, _reason), do: is_binary(restart_session)

  defp fresh_session_after_restart(agent_module, run_context, restart_session, reason, turn_number, max_turns) do
    Logger.warning(
      "Could not resume session #{restart_session} of #{issue_context(run_context.issue)} after the restart: " <>
        "#{inspect(reason)}; a new session takes the step"
    )

    stop_current_session(agent_module)
    start_turn_session(agent_module, run_context, turn_number, max_turns)
  end

  # A person's decision may unlock a protected path for the ticket's runs (`SymphonyElixir.PathUnlock`):
  # the run claims the grant before its session starts, and its sandbox, tools and prompt get it.
  defp put_path_unlocks(opts, issue) do
    unlocks = PathUnlock.claim(issue, run_repo_key(issue, opts), Keyword.take(opts, [:run_id, :run_store]))

    opts
    |> Keyword.put(:path_unlocks, unlocks)
    |> Keyword.put(:unlocked_paths, PathUnlock.paths(unlocks))
  end

  defp start_agent_session(agent_module, workspace, worker_host, issue, opts) do
    settings = Keyword.fetch!(opts, :settings)

    agent_module.start_session(workspace,
      worker_host: worker_host,
      settings: settings,
      issue: issue,
      run_id: Keyword.get(opts, :run_id),
      run_profile: Keyword.fetch!(opts, :run_profile),
      linear_comment_registry: Keyword.get(opts, :linear_comment_registry),
      dependency_audit_module: dependency_audit_module(opts),
      dependency_audit_base_ref: Keyword.get(opts, :dependency_audit_base_ref),
      dependency_audit_command_runner: Keyword.get(opts, :dependency_audit_command_runner),
      extra_env: AgentTmpDir.env(settings.execution.harness, Keyword.get(opts, :agent_tmp_dir)),
      on_tool_call: Keyword.get(opts, :on_tool_call),
      unlocked_paths: Keyword.get(opts, :unlocked_paths, []),
      agent_tmp_dir: Keyword.get(opts, :agent_tmp_dir)
    )
  end

  defp run_agent_turn(agent_module, app_session, prompt, run_context) do
    %{issue: issue, codex_update_recipient: codex_update_recipient, opts: opts} = run_context

    agent_module.run_turn(
      app_session,
      PromptBuilder.for_harness(agent_module, prompt),
      issue,
      [
        on_message: remembering_turn_session(codex_message_handler(codex_update_recipient, issue)),
        settings: Keyword.fetch!(opts, :settings),
        run_id: Keyword.get(opts, :run_id),
        run_profile: Keyword.get(opts, :run_profile),
        agent_tmp_dir: Keyword.get(opts, :agent_tmp_dir),
        linear_comment_registry: Keyword.get(opts, :linear_comment_registry),
        dependency_audit_module: dependency_audit_module(opts),
        dependency_audit_base_ref: Keyword.get(opts, :dependency_audit_base_ref),
        dependency_audit_command_runner: Keyword.get(opts, :dependency_audit_command_runner),
        unlocked_paths: Keyword.get(opts, :unlocked_paths, [])
      ] ++ resume_opts(run_context)
    )
  end

  # `claude` takes the part of a prompt that is the same for every ticket as a system prompt
  # (`SymphonyElixir.ClaudeCode.AppServer`); every other harness takes the prompt as one text.
  # A turn that fails returns no session, and what it added to the transcript still belongs to its step.
  defp remembering_turn_session(on_message) do
    fn message ->
      with {:session_started, session_id} <- message, do: Process.put(@turn_session_key, session_id)
      on_message.(message)
    end
  end

  # What a walk's agent turn said joins its step's lines (a retry of the step adds to them). The agent
  # may have recorded the step's end during the turn, before the turn's last lines existed, so its
  # `step.completed` gets them only now; a step's end Symphony records carries them as it is written.
  defp keep_turn_transcript(%{walk: %{} = walk} = run_context, turn_result) do
    {lines, offsets} = turn_lines(run_context, turn_session_id(turn_result), walk.transcript_offsets)
    run_context = %{run_context | walk: %{walk | lines: walk.lines ++ lines, transcript_offsets: offsets}}
    PhaseSteps.keep_agent_transcript(walk.step, step_context(run_context), walk.started_at)
    run_context
  end

  defp keep_turn_transcript(run_context, _turn_result), do: run_context

  # A session on another host keeps its transcript there.
  defp turn_lines(run_context, session_id, offsets) do
    if run_context.worker_host,
      do: {[], offsets},
      else: Transcript.read_session(run_context.workspace, session_id, offsets)
  end

  defp turn_session_id({:ok, %{session_id: session_id}}) when is_binary(session_id), do: session_id
  defp turn_session_id(_failed_turn), do: Process.get(@turn_session_key)

  defp resume_opts(%{resume_session_id: session_id}), do: [resume_session_id: session_id]
  defp resume_opts(_run_context), do: []

  # A run here is never a coding run (those run on hosts, `SymphonyElixir.RunKind.host_kinds/0`), so
  # no coding rule decides its end: it goes on while its ticket is active, up to `agent.max_turns`,
  # and a landing run ends early on its PR head's pending checks (`merging_ci_pending?/2`).
  defp continue_after_completed_turn(issue, opts, run_context, agent_module, app_session, turn_number, max_turns) do
    case continue_with_issue?(issue, opts, run_context) do
      {:continue, refreshed_issue} ->
        cond do
          merging_ci_pending?(refreshed_issue, run_context) ->
            :ok

          turn_number < max_turns ->
            run_context = %{run_context | issue: refreshed_issue}
            continue_active_issue(agent_module, app_session, run_context, refreshed_issue, turn_number, max_turns)

          true ->
            Logger.info("Reached agent.max_turns for #{issue_context(refreshed_issue)} with issue still active; returning control to orchestrator")
            :ok
        end

      {:done, _refreshed_issue} ->
        :ok
    end
  end

  # A landing agent that ends its turn while the PR head's checks are pending would only spend
  # turns finding them still pending. End the run and tell the orchestrator, which holds the
  # issue in `Merging` until the CI poller sees that head settle. Only the checks the base branch
  # requires count, when it requires any, and none once the poller let the head past them (see
  # `CiPoller.landing_action/1`).
  defp merging_ci_pending?(%Issue{} = issue, %{opts: opts} = run_context) do
    pr_url = ticket_pr_url(issue, opts)

    if merging_state?(issue.state) and is_binary(pr_url) do
      github = Keyword.get(opts, :github, PullRequest)

      case github.fetch_ci_status(pr_url, cwd: run_context.workspace, required_checks: true) do
        {:ok, ci_status} ->
          wait_for_merging_ci?(issue, pr_url, ci_status, run_context)

        {:error, reason} ->
          Logger.warning("Could not read CI status for landing #{issue_context(issue)}; continuing reason=#{inspect(reason)}")
          false
      end
    else
      false
    end
  end

  defp wait_for_merging_ci?(issue, pr_url, ci_status, run_context) do
    ci_status = CiPoller.put_rerun_pending(ci_status, issue.id, pending_lookup_opts(issue, run_context.opts))

    if CiPoller.landing_action(ci_status) == :pending do
      commit_sha = Map.get(ci_status, :commit_sha)
      Logger.info("Stopping landing run for #{issue_context(issue)}; waiting for CI on #{commit_sha}")
      send_merging_ci_wait(run_context.codex_update_recipient, issue, %{commit_sha: commit_sha, pr_url: pr_url})
      true
    else
      false
    end
  end

  defp send_merging_ci_wait(recipient, %Issue{id: issue_id}, wait) when is_pid(recipient),
    do: send(recipient, {:merging_ci_wait, issue_id, wait})

  defp send_merging_ci_wait(_recipient, _issue, _wait), do: :ok

  defp merging_state?(state_name), do: normalize_issue_state(state_name) == "merging"

  # The head the run's workspace holds; tests stand in for git with `workspace_head_reader`.
  defp read_workspace_head(workspace, worker_host, opts) do
    reader = Keyword.get(opts, :workspace_head_reader, &WorkspaceHead.read/2)
    reader.(workspace, worker_host)
  end

  # The workspace can be removed mid-turn (for example by PR-merge cleanup) and
  # the agent may already have moved the issue to a terminal state. Neither case
  # should turn into a hold that reopens the issue.
  defp maybe_hold_for_dependency_approval(workspace, issue, turn_session, run_context) do
    if DependencyGate.workspace_missing?(workspace, run_context.worker_host) do
      Logger.info("Skipping dependency audit for #{issue_context(issue)}; workspace is gone workspace=#{workspace}")
      :ok
    else
      audit_dependencies(workspace, issue, turn_session, run_context)
    end
  end

  defp audit_dependencies(workspace, issue, turn_session, %{opts: opts}) do
    audit_module = dependency_audit_module(opts)

    audit_opts =
      opts
      |> Keyword.take([:repo_key, :settings])
      |> maybe_put_option(:base_ref, Keyword.get(opts, :dependency_audit_base_ref))
      |> maybe_put_option(:command_runner, Keyword.get(opts, :dependency_audit_command_runner))

    case audit_module.audit(workspace, audit_opts) do
      {:ok, []} ->
        :ok

      result ->
        if recorded_terminal?(issue) do
          Logger.info("Skipping dependency hold for #{issue_context(issue)}; issue is already terminal")
          :ok
        else
          react_to_dependency_audit(result, issue, turn_session, opts)
        end
    end
  end

  defp react_to_dependency_audit({:hold, items}, issue, turn_session, opts),
    do: hold_dependency_approval(issue, items, turn_session, opts)

  defp react_to_dependency_audit({:error, reason}, _issue, _turn_session, _opts),
    do: {:error, {:dependency_audit_failed, reason}}

  defp dependency_audit_module(opts) do
    Keyword.get(opts, :dependency_audit_module) || DependencyAudit
  end

  # The dependency changes need a person's approval: the ticket pauses in its phase on a question
  # (`DependencyGate.pause/4`), and the answer lifts it so the ticket continues.
  defp hold_dependency_approval(%Issue{id: issue_id} = issue, items, turn_session, opts)
       when is_binary(issue_id) do
    pause = fn -> DependencyGate.pause(issue, {:hold, items}, run_repo_key(issue, opts), Keyword.take(opts, [:tracker])) end

    case with_linear_retry(pause, "holding #{issue_context(issue)} for dependency approval", opts) do
      :ok ->
        record_move_signal(issue, "decision requested", %{question: true, reason: "dependency_source_requires_approval"}, opts)

        Notifications.emit_issue_event(
          :dependency_pending_approval,
          issue,
          dependency_approval_attrs(issue, items, turn_session, opts)
        )

        Logger.warning("Dependency approval required for #{issue_context(issue)} items=#{length(items)}")
        {:hold, items}

      {:error, reason} ->
        {:error, {:dependency_approval_hold_failed, reason}}
    end
  end

  defp dependency_approval_attrs(issue, items, turn_session, opts) do
    %{
      repo_key: Keyword.get(opts, :repo_key),
      run_id: Keyword.get(opts, :run_id),
      session_id: turn_session[:session_id],
      state: Map.get(issue, :state),
      reason: "dependency_source_requires_approval",
      metadata: DependencyAudit.approval_metadata(items)
    }
  end

  defp maybe_put_option(opts, _key, nil), do: opts
  defp maybe_put_option(opts, key, value), do: Keyword.put(opts, key, value)

  # A walk's agent turn that asked a person through the question tool ends its step `paused` on the
  # Question before anything else reads the turn: the run waits for the answer instead of ending.
  # So does a turn told an answer was taken back with none given yet: the step waits for the new one.
  defp continue_after_turn(issue, opts, %{walk: %{step: step} = walk} = run_context, agent_module, app_session, turn, max_turns)
       when step.mode != "machine" do
    {taken_back, run_context} = Map.pop(run_context, :taken_back, [])
    context = step_context(run_context)

    case Enum.uniq(PhaseSteps.asked_questions(context, walk.started_at) ++ taken_back ++ PhaseSteps.taken_back_questions_of_run(context)) do
      [] ->
        continue_after_completed_turn(issue, opts, run_context, agent_module, app_session, turn, max_turns)

      asked ->
        pause_walk(agent_module, run_context, step, asked, turn, max_turns)
    end
  end

  defp continue_after_turn(issue, opts, run_context, agent_module, app_session, turn, max_turns),
    do: continue_after_completed_turn(issue, opts, run_context, agent_module, app_session, turn, max_turns)

  defp remember_turn_session(%{walk: %{} = walk} = run_context, turn_session), do: %{run_context | walk: %{walk | session_id: turn_session[:session_id]}}
  defp remember_turn_session(run_context, _turn_session), do: run_context

  # A turn whose agent ended its message while a background command of its own still ran, and
  # whose harness waited for it to its bound (TP-1570), says so in the ticket's history.
  defp remember_background_wait(run_context, issue, turn_session) do
    wait = Map.get(turn_session, :background_wait)
    if match?(%{outcome: :bound}, wait), do: record_background_wait_bound(issue, run_context, wait)
    run_context
  end

  defp record_background_wait_bound(%Issue{id: issue_id} = issue, %{opts: opts}, wait) when is_binary(issue_id) do
    minutes = div(EventStream.background_wait_ms(), 60_000)
    Logger.warning("Stopped a background command of #{issue_context(issue)} at the wait's bound waited_ms=#{wait.waited_ms}")

    text =
      "The agent ended its turn while a background command it started was still running. Symphony waited #{minutes} minutes for it, " <>
        "the wait's limit, then stopped it; the run goes on, and that turn counts as one that changed nothing if it did."

    _ = TicketEvents.record(run_repo_key(issue, opts), issue_id, "note", %{text: text}, run_id: Keyword.get(opts, :run_id))
    :ok
  end

  defp record_background_wait_bound(_issue, _run_context, _wait), do: :ok

  # How the walk's agent step ended picks what comes next: the step the agent recorded for a
  # delegated one (`PhaseSteps.agent_outcome/3`), the answer of an orchestrated one
  # (`PhaseSteps.read_answer/2`). Neither is ever passed on Symphony's guess: a turn that ends without
  # it is retried once, then the step fails and the run ends.
  defp continue_active_issue(agent_module, app_session, %{walk: %{} = walk} = run_context, issue, turn, max_turns) do
    context = step_context(run_context)

    case step_outcome(walk.step, context, walk) do
      {:passed, answer} -> advance_walk(agent_module, app_session, run_context, issue, answer, turn, max_turns)
      {:returns_to, step_id} -> return_walk(agent_module, app_session, run_context, issue, step_id, turn, max_turns)
      {:retry, notes} -> retry_walk_step(agent_module, app_session, run_context, notes, turn, max_turns)
      {:fail, why} -> fail_walk_step(run_context, context, why)
    end
  end

  defp continue_active_issue(agent_module, app_session, run_context, refreshed_issue, turn_number, max_turns) do
    Logger.info("Continuing agent run for #{issue_context(refreshed_issue)} after normal turn completion turn=#{turn_number}/#{max_turns}")

    do_run_codex_turns(agent_module, app_session, Map.delete(run_context, :fresh_session), turn_number + 1, max_turns)
  end

  defp step_outcome(%{mode: "delegated"} = step, context, walk) do
    case PhaseSteps.agent_outcome(step, context, walk.started_at) do
      {outcome, _reason} when outcome in [:passed, :skipped] -> {:passed, nil}
      {:failed, returns_to} -> {:returns_to, returns_to}
      # A turn that asked a question pauses on it before this reads the turn (`continue_after_turn/7`):
      # a paused end here names no question the run asked, so no answer would ever come.
      {:paused, _question_id} -> {:fail, "The agent ended the #{step.title} step paused on a question, but asked none in its turn, so no answer could come."}
      :none when not is_map_key(walk.notes, :reminder) -> {:retry, %{reminder: true}}
      :none -> {:fail, "The agent ended two turns of the #{step.title} step without recording how it ended."}
    end
  end

  defp step_outcome(step, context, walk) do
    case PhaseSteps.read_answer(step, context) do
      {:ok, answer} when answer == %{} ->
        PhaseSteps.record_turn_passed(step, context, walk_duration_ms(walk))
        {:passed, nil}

      {:ok, answer} ->
        PhaseSteps.record_turn_completed(step, context, %{outcome: "passed", answer: StepAnswer.fields(answer)}, walk_duration_ms(walk))
        {:passed, {step, answer}}

      {:error, why} when not is_map_key(walk.notes, :answer_error) ->
        {:retry, %{answer_error: why}}

      {:error, why} ->
        {:fail, "The #{step.title} step's answer was refused twice: #{why}."}
    end
  end

  defp walk_duration_ms(%{started_ms: started_ms}) when is_integer(started_ms), do: System.monotonic_time(:millisecond) - started_ms
  defp walk_duration_ms(_walk), do: 0

  defp advance_walk(agent_module, app_session, %{walk: walk} = run_context, refreshed_issue, answer, turn_number, max_turns) do
    walk = %{walk | answers: walk.answers ++ List.wrap(answer)}
    run_context = %{run_context | walk: walk}

    case PhaseSteps.next(walk.steps, walk.step, :passed) do
      {:ok, step} ->
        walk_to(agent_module, app_session, run_context, step, turn_number, max_turns)

      # Past the last step the run goes on as one session does.
      :end ->
        run_context = %{run_context | walk: nil}
        continue_active_issue(agent_module, app_session, run_context, refreshed_issue, turn_number, max_turns)
    end
  end

  # The agent recorded its step `failed`, back to the step it names; one the list lacks ends the walk.
  defp return_walk(agent_module, app_session, %{walk: walk} = run_context, issue, step_id, turn, max_turns) do
    case Enum.find(walk.steps, &(&1.id == step_id)) do
      nil -> continue_active_issue(agent_module, app_session, %{run_context | walk: nil}, issue, turn, max_turns)
      step -> walk_to(agent_module, app_session, run_context, step, turn, max_turns)
    end
  end

  defp walk_to(agent_module, app_session, run_context, %{mode: "machine"} = step, turn_number, max_turns),
    do: run_machine_steps(agent_module, app_session, run_context, step, turn_number, max_turns)

  defp walk_to(agent_module, app_session, %{walk: walk} = run_context, step, turn_number, max_turns) do
    run_context = Map.delete(%{run_context | walk: %{walk | step: step, carry: nil, notes: %{}}}, :fresh_session)
    do_run_codex_turns(agent_module, app_session, run_context, turn_number + 1, max_turns)
  end

  # One more turn on the same step, in the same session, with what the last one missed.
  defp retry_walk_step(agent_module, app_session, %{walk: walk} = run_context, notes, turn_number, max_turns) do
    run_context = Map.delete(%{run_context | walk: %{walk | notes: notes}}, :fresh_session)
    do_run_codex_turns(agent_module, app_session, run_context, turn_number + 1, max_turns)
  end

  # The step's second turn missed it too: it ends `failed` back to itself, with why as its `reason`, and
  # the run ends there rather than take the step as passed.
  defp fail_walk_step(%{walk: walk, issue: issue}, context, why) do
    step = walk.step
    returns_to = if step.mode == "orchestrated" and is_binary(step.on_fail), do: step.on_fail, else: step.id
    failed = %{outcome: "failed", returns_to: returns_to, reason: StepAnswer.reason(why)}
    PhaseSteps.record_turn_completed(step, context, failed, walk_duration_ms(walk))
    Logger.warning("Step #{step.id} of #{issue_context(issue)} failed: #{why} Ending the run")
    :ok
  end

  # A step paused on the Questions its turn asked (one, for a machine step): its `step.completed`
  # says so (unless the agent recorded it, naming one of them), the agent's session ends and the run
  # holds no slot while the orchestrator waits for each answer in turn (`{:answer_wanted, ...}`). The
  # last answer resumes the run on the same step at once, with every question and its answer; a
  # Question withdrawn (Cancel) or no orchestrator to wait with ends the run, and the ticket's next
  # run resumes the step once it is answered (`PhaseSteps.resume_point/2`).
  defp pause_walk(agent_module, run_context, step, question_id, turn_number, max_turns) when is_binary(question_id),
    do: pause_walk(agent_module, run_context, step, [question_id], turn_number, max_turns)

  defp pause_walk(agent_module, %{walk: walk} = run_context, step, question_ids, turn_number, max_turns) do
    context = step_context(run_context)
    recorded = PhaseSteps.agent_outcome(step, context, walk.started_at)

    if step.mode != "machine" and not Enum.any?(question_ids, &(recorded == {:paused, &1})) do
      paused = %{outcome: "paused", question_id: List.last(question_ids)}
      PhaseSteps.record_turn_completed(step, context, paused, walk_duration_ms(walk))
    end

    stop_current_session(agent_module)
    Logger.info("Step #{step.id} of #{issue_context(run_context.issue)} paused on questions #{Enum.join(question_ids, ", ")}; waiting for the answers with no session")

    # A question answered while the turn ran is not waited for: the step resumes on its answer at once.
    with :answered <- await_answers(run_context, step, still_open(run_context, question_ids)),
         {:ok, questions} <- resumable(run_context, question_ids) do
      took_answers(run_context, questions)
      resume_walk(agent_module, run_context, step, resumed_on(step, questions), turn_number, max_turns)
    else
      {:error, {:orchestrator_down, _reason}} = error ->
        error

      ended ->
        Logger.info("Step #{step.id} of #{issue_context(run_context.issue)} ends with its run: #{inspect(ended)}")
        :ok
    end
  end

  defp still_open(%{issue: issue, opts: opts}, question_ids) do
    open = {:ticket, run_repo_key(issue, opts), issue.id} |> Questions.open() |> MapSet.new(& &1.id)
    Enum.filter(question_ids, &MapSet.member?(open, &1))
  end

  # A step a run that is gone paused on questions goes on once every one is answered: the ones still
  # open are waited for, as the run that asked them would have.
  defp resume_on_answers(agent_module, run_context, step, questions, max_turns) do
    open = for %{state: :open, id: id} <- questions, do: id
    ids = Enum.map(questions, & &1.id)

    with :answered <- await_answers(run_context, step, open),
         {:ok, answered} <- resumable(run_context, ids) do
      took_answers(run_context, answered)
      resume_walk(agent_module, run_context, step, resumed_on(step, answered), 0, max_turns)
    else
      {:error, {:orchestrator_down, _reason}} = error ->
        error

      ended ->
        Logger.info("Step #{step.id} of #{issue_context(run_context.issue)} ends with its run: #{inspect(ended)}")
        :ok
    end
  end

  # The run took the answers it resumes its step on, recorded as a run on a host's are once its host
  # acks them: a change to one after this is owed to the run as a correction. One given again after
  # the person took back the answer this run went on from is owed as that correction instead, so
  # the resumed turn opens with what to redo.
  defp took_answers(%{opts: opts} = run_context, questions) do
    context = step_context(run_context)
    owed = context |> PhaseSteps.owed_corrections(run_kind(opts)) |> MapSet.new(& &1.question_id)
    taken = for question <- questions, not MapSet.member?(owed, question.id), do: {question.id, Control.delivery_id(question)}
    PhaseSteps.record_taken(context, run_kind(opts), taken)
  end

  # The changed answers a walking run's next turn opens with (`PhaseSteps.owed_corrections/2`).
  defp owed_corrections(%{walk: %{}, opts: opts} = run_context), do: PhaseSteps.owed_corrections(step_context(run_context), run_kind(opts))
  defp owed_corrections(_run_context), do: []

  defp run_kind(opts), do: profile_kind(Keyword.get(opts, :run_profile))

  # The turn ran with the changed answers it opened with: the run took them.
  defp took_corrections(_run_context, _opts, []), do: :ok
  defp took_corrections(run_context, opts, owed), do: PhaseSteps.record_corrections(step_context(run_context), run_kind(opts), owed)

  # A machine step resumes on its one question; an agent step on all of them.
  defp resumed_on(%{mode: "machine"}, [question]), do: question
  defp resumed_on(_step, questions), do: questions

  defp await_answers(run_context, step, question_ids) do
    Enum.reduce_while(question_ids, :answered, fn question_id, :answered ->
      case await_answer(run_context, step, question_id) do
        :answered -> {:cont, :answered}
        ended -> {:halt, ended}
      end
    end)
  end

  defp await_answer(%{codex_update_recipient: recipient, issue: %Issue{id: issue_id}}, step, question_id) when is_pid(recipient) do
    monitor = Process.monitor(recipient)
    send(recipient, {:run_step, issue_id, {:answer_wanted, self(), %{id: step.id, title: step.title, mode: step.mode}, question_id}})

    receive do
      {:run_step_turn, ^issue_id} ->
        Process.demonitor(monitor, [:flush])
        :answered

      {:run_step_question_ended, ^issue_id} ->
        Process.demonitor(monitor, [:flush])
        :question_ended

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, {:orchestrator_down, reason}}
    end
  end

  defp await_answer(_run_context, _step, _question_id), do: :no_orchestrator

  # Between turns the run reads the ticket's record, never Linear: the Question answered, the ticket
  # still in the phase the run works, and nothing else holding it.
  defp resumable(%{issue: issue, opts: opts}, question_ids) do
    ticket = {:ticket, run_repo_key(issue, opts), issue.id}

    with {:ok, questions} <- answered(ticket, question_ids),
         :ok <- same_phase(issue),
         :ok <- unpaused(ticket) do
      {:ok, questions}
    end
  end

  defp answered(ticket, question_ids) do
    questions = Enum.map(question_ids, &Questions.find(ticket, &1))
    if Enum.all?(questions, &match?(%{state: :answered}, &1)), do: {:ok, questions}, else: :question_gone
  end

  defp same_phase(%Issue{id: issue_id, state: state}) do
    case RunStore.get_ticket_state(issue_id) do
      %{phase: phase} when is_binary(phase) and is_binary(state) ->
        if String.downcase(phase) == String.downcase(state), do: :ok, else: {:moved_to, phase}

      _unknown ->
        :ok
    end
  end

  defp unpaused(ticket) do
    case Pauses.get(ticket) do
      {:ok, %{reasons: [_ | _] = reasons}} -> {:held, Enum.map(reasons, & &1.kind)}
      _free -> :ok
    end
  end

  # The step resumes as the answer says. An agent step gets a new turn on it, in a new session that
  # resumes the paused turn's conversation when the agent can (Claude's `--resume`), with the
  # question and the answer verbatim in the prompt; a machine step goes on past the step, runs it
  # again, or hands the person's own words to the agent step it returns to on failure.
  defp resume_walk(agent_module, %{walk: walk} = run_context, %{mode: "machine"} = step, question, turn_number, max_turns) do
    case {PhaseSteps.machine_resume(question), PhaseSteps.next(walk.steps, step, :failed)} do
      {:go_on, _on_fail} ->
        case PhaseSteps.next(walk.steps, step, :passed) do
          {:ok, next_step} -> resume_at(agent_module, run_context, next_step, nil, nil, turn_number, max_turns)
          :end -> :ok
        end

      {:words, {:ok, %{mode: mode} = on_fail}} when mode != "machine" ->
        carry = PhaseSteps.paused_carry(step, step_context(run_context))
        resume_at(agent_module, run_context, on_fail, question, carry, turn_number, max_turns)

      _again ->
        run_machine_steps(agent_module, nil, run_context, step, turn_number, max_turns)
    end
  end

  defp resume_walk(agent_module, run_context, step, question, turn_number, max_turns),
    do: resume_at(agent_module, run_context, step, question, nil, turn_number, max_turns)

  defp resume_at(agent_module, run_context, %{mode: "machine"} = step, _question, _carry, turn_number, max_turns),
    do: run_machine_steps(agent_module, nil, run_context, step, turn_number, max_turns)

  # The answer may grant a protected path (an option with `unlocks`, such as a protected-path
  # request the agent asked mid-step), so the resumed session claims the ticket's grants again and
  # its sandbox, tools and prompt get them, as a run's first session does.
  defp resume_at(agent_module, %{walk: walk} = run_context, step, question, carry, turn_number, max_turns) do
    notes = if question, do: %{resume: question}, else: %{}
    opts = put_path_unlocks(run_context.opts, run_context.issue)
    run_context = %{run_context | opts: opts, walk: %{walk | step: step, carry: carry, notes: notes}}
    run_context = if question && is_binary(walk.session_id), do: Map.put(run_context, :resume_session_id, walk.session_id), else: run_context
    start_turn_session(agent_module, run_context, turn_number + 1, max_turns)
  end

  # The machine steps from `step` on, run by Symphony. When one of them runs a command, the agent's
  # session ends first and the orchestrator frees the run's slot (`{:run_step, ...}`); the next agent
  # turn then waits for the orchestrator to give it a slot again (`await_turn/2`: never while
  # Symphony is paused) and starts in a new session with the whole prompt.
  defp run_machine_steps(agent_module, app_session, %{walk: walk} = run_context, step, turn_number, max_turns) do
    context = step_context(run_context)
    context = Map.put(context, :changes, PhaseSteps.changes(context))
    frees_slot? = PhaseSteps.runs_anything?(walk.steps, step, context)

    if frees_slot?, do: stop_current_session(agent_module)

    case PhaseSteps.run_machine_steps(walk.steps, step, Map.put(context, :on_step, &notify_step(run_context, &1))) do
      {:turn, next_step, carry} ->
        run_context = %{run_context | walk: %{walk | step: next_step, carry: carry}}
        next_walk_turn(agent_module, app_session, run_context, frees_slot?, turn_number, max_turns)

      {:paused, paused, question_id} ->
        pause_walk(agent_module, run_context, paused, question_id, turn_number, max_turns)

      {:end, _carry} ->
        Logger.info("Step list of #{issue_context(run_context.issue)} ended after its machine steps; ending the run")
        :ok
    end
  end

  defp next_walk_turn(agent_module, app_session, run_context, false, turn_number, max_turns) when not is_nil(app_session),
    do: do_run_codex_turns(agent_module, app_session, Map.delete(run_context, :fresh_session), turn_number + 1, max_turns)

  defp next_walk_turn(agent_module, _app_session, run_context, frees_slot?, turn_number, max_turns) do
    with :ok <- if(frees_slot?, do: await_turn(run_context), else: :ok) do
      start_turn_session(agent_module, run_context, turn_number + 1, max_turns)
    end
  end

  # Asks the orchestrator for the next agent turn and waits for it: the orchestrator answers once a
  # slot is free and Symphony isn't paused (decision 1 of TP-1085). A run with no orchestrator goes on.
  defp await_turn(%{codex_update_recipient: recipient, issue: %Issue{id: issue_id}, walk: %{step: step}}) when is_pid(recipient) do
    monitor = Process.monitor(recipient)
    send(recipient, {:run_step, issue_id, {:turn_wanted, self(), %{id: step.id, title: step.title, mode: step.mode}}})

    receive do
      {:run_step_turn, ^issue_id} ->
        Process.demonitor(monitor, [:flush])
        :ok

      {:DOWN, ^monitor, :process, _pid, reason} ->
        {:error, {:orchestrator_down, reason}}
    end
  end

  defp await_turn(_run_context), do: :ok

  defp notify_step(%{codex_update_recipient: recipient, issue: %Issue{id: issue_id}}, {:started, step, deadline}) when is_pid(recipient) do
    send(recipient, {:run_step, issue_id, {:machine, %{id: step.id, title: step.title, mode: step.mode, started_at: DateTime.utc_now(), deadline: deadline}}})
  end

  defp notify_step(_run_context, _notice), do: :ok

  defp step_context(%{issue: issue, opts: opts, workspace: workspace, worker_host: worker_host} = run_context) do
    repo_key = run_repo_key(issue, opts)

    %{
      steps: (Map.get(run_context, :walk) || %{steps: []}).steps,
      transcript_lines: Map.get(Map.get(run_context, :walk) || %{}, :lines, []),
      answer_dir: Keyword.get(opts, :agent_tmp_dir),
      repo_key: repo_key,
      issue_id: issue.id,
      identifier: issue.identifier,
      phase: issue.state,
      run_id: Keyword.get(opts, :run_id),
      workspace: workspace,
      sink: LocalSink,
      # The run's harness, which spells Symphony's tools in what a machine step tells the agent to do next.
      harness_id: opts |> Keyword.get(:settings) |> agent_kind_from_settings(),
      base_branch: Config.base_branch(repo_key),
      ci_failure: Keyword.get(opts, :ci_failure),
      pr_conflict: Keyword.get(opts, :pr_conflict),
      pr_url: Map.get(run_context, :dispatch_pr_url),
      command_runner: Keyword.get(opts, :step_command_runner) || (&Workspace.run_step_command(&1, workspace, worker_host, &2, &3)),
      failed_check_opts: Keyword.get(opts, :failed_check_opts)
    }
    |> Map.reject(fn {key, value} -> key in [:failed_check_opts] and is_nil(value) end)
  end

  # A walk's turn records its step's start, and an orchestrated step's earlier answer is removed;
  # a retry of the step (a reminder, a refused answer) is the same step, started once.
  defp start_walk_turn(%{walk: %{notes: notes} = walk} = run_context) when notes == %{} or is_map_key(notes, :resume) or is_map_key(notes, :restarted) do
    context = step_context(run_context)
    PhaseSteps.record_turn_started(walk.step, context)
    if walk.step.mode == "orchestrated", do: PhaseSteps.clear_answer(walk.step, context)
    walk = %{walk | started_ms: System.monotonic_time(:millisecond), started_at: DateTime.utc_now(), lines: []}
    %{run_context | walk: walk}
  end

  defp start_walk_turn(%{walk: %{step: %{mode: "orchestrated"} = step}} = run_context) do
    PhaseSteps.clear_answer(step, step_context(run_context))
    run_context
  end

  defp start_walk_turn(run_context), do: run_context

  defp walk_turn_prompt(%{issue: issue, opts: opts} = run_context, turn_number, max_turns) do
    prompt =
      if Map.get(run_context, :fresh_session) == true,
        do: build_turn_prompt(issue, opts, 1, max_turns),
        else: build_turn_prompt(issue, opts, turn_number, max_turns)

    case run_context do
      %{walk: %{step: step, carry: carry} = walk} ->
        notes = Map.merge(walk.notes, %{answers: walk.answers, answer_path: PhaseSteps.answer_path(step, step_context(run_context))})
        prompt <> "\n\n" <> PhaseSteps.prompt_section(step, carry, notes, opts |> Keyword.get(:settings) |> agent_kind_from_settings())

      _one_session ->
        prompt
    end
  end

  # A run profile that is not a resolved run (a caller's bare map) leaves the settings to the
  # launcher, which knows its harness.
  defp run_settings(settings, %Config.Runs.Run{} = run), do: Config.for_run(settings, run)
  defp run_settings(settings, _profile), do: settings

  defp agent_module(opts) do
    case Keyword.get(opts, :agent_module) do
      nil -> {:ok, Launcher.module!(Keyword.fetch!(opts, :run_profile).harness)}
      module -> {:ok, module}
    end
  end

  defp build_turn_prompt(issue, opts, 1, _max_turns) do
    issue |> FirstTurnPrompt.build(opts) |> TicketFiles.add_to_prompt(issue.id, Keyword.get(opts, :agent_tmp_dir))
  end

  defp build_turn_prompt(_issue, opts, turn_number, max_turns) do
    agent_name =
      opts
      |> Keyword.get(:settings)
      |> agent_kind_from_settings()
      |> AgentLabels.display_name()

    """
    Continuation guidance:

    - The previous #{agent_name} turn completed normally, but the Linear issue is still in an active state.
    - This is continuation turn ##{turn_number} of #{max_turns} for the current agent run.
    - Resume from the current workspace state instead of restarting from scratch.
    - The original task instructions and prior turn context are already present in this thread, so do not restate them before acting.
    - Focus on the remaining ticket work and do not end the turn while the issue stays active unless you are truly blocked.
    """
  end

  defp agent_kind_from_settings(%{execution: %{harness: harness}}), do: harness
  defp agent_kind_from_settings(_settings), do: nil

  defp audit_prompt_sent(issue, run_id, prompt, turn_number, max_turns, agent_module, opts) do
    issue
    |> AuditLog.record_prompt_sent(
      run_id,
      prompt,
      audit_opts(opts,
        turn_number: turn_number,
        max_turns: max_turns,
        agent: inspect(agent_module)
      )
    )
    |> log_audit_error("record prompt_sent")
  end

  defp audit_opts(opts, extra \\ []) do
    opts
    |> Keyword.take([:repo_key])
    |> Keyword.merge(extra)
  end

  defp pending_reviewer_comments(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    PrReviewPoller.pending_reviewer_comments(issue_id, pending_lookup_opts(issue, opts))
  end

  defp pending_reviewer_comments(_issue, _opts), do: []

  defp pending_ci_failure(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    PrWatch.pending_ci_failure(issue_id, pending_lookup_opts(issue, opts))
  end

  defp pending_ci_failure(_issue, _opts), do: nil

  defp pending_pr_conflict(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    PrWatch.pending_pr_conflict(issue_id, pending_lookup_opts(issue, opts))
  end

  defp pending_pr_conflict(_issue, _opts), do: nil

  defp pending_lookup_opts(%Issue{}, opts) do
    case Keyword.get(opts, :repo_key) do
      repo_key when is_binary(repo_key) and repo_key != "" -> [repo_key: repo_key]
      _repo_key -> []
    end
  end

  defp continue_with_issue?(%Issue{id: issue_id} = issue, opts, run_context) when is_binary(issue_id) do
    case recorded_issue(issue) do
      {:ok, %Issue{} = refreshed_issue} ->
        audit_linear_state_transition(issue, refreshed_issue, Keyword.get(opts, :run_id), opts)
        warn_if_pr_url_lost(refreshed_issue, run_context)

        if RunEnd.waiting_on_hold?(refreshed_issue, opts) do
          Logger.info("Stopping agent run for #{issue_context(refreshed_issue)}; it waits on a hold or on its decision request")
          {:done, refreshed_issue}
        else
          continue_unheld_issue?(refreshed_issue)
        end

      :none ->
        {:done, issue}
    end
  end

  defp continue_with_issue?(issue, _opts, _run_context), do: {:done, issue}

  defp continue_unheld_issue?(%Issue{} = refreshed_issue) do
    cond do
      waiting_on_sub_issues?(refreshed_issue) ->
        Logger.info("Stopping agent run for #{issue_context(refreshed_issue)}; waiting for its open sub-issues")
        {:done, refreshed_issue}

      DependsOn.open_for(refreshed_issue.id) != [] ->
        Logger.info("Stopping agent run for #{issue_context(refreshed_issue)}; it waits on its dependencies")
        {:done, refreshed_issue}

      active_issue_state?(refreshed_issue.state) ->
        {:continue, refreshed_issue}

      true ->
        {:done, refreshed_issue}
    end
  end

  # The checks that hand a run on its PR to CI or review, instead of parking it, read the ticket's
  # PR from Symphony's record. Say so when one the ticket had at dispatch is gone.
  defp warn_if_pr_url_lost(%Issue{} = refreshed_issue, %{dispatch_pr_url: pr_url} = run_context) when is_binary(pr_url) do
    if is_nil(ticket_pr_url(refreshed_issue, run_context.opts)) do
      Logger.warning("#{issue_context(refreshed_issue)} had PR #{pr_url} at dispatch, but Symphony's record of its PR now shows no open PR; checks on its PR will not run")
    end
  end

  defp warn_if_pr_url_lost(_refreshed_issue, _run_context), do: :ok

  # What the run knows of its ticket after a turn, or once its machine steps ran, is Symphony's record
  # of it: the run keeps the ticket it started with (its repo key, its description, its pull request)
  # and takes the record's phase as its state and its sub-tickets as their own records say them
  # (`TicketState.sub_tickets/2`). `:none` for a ticket with
  # no record, such as a pull request's run, one whose record holds no phase, or one whose record
  # can't be read: nothing says it is still active, so the run ends, and the orchestrator dispatches
  # it again from its record.
  defp recorded_issue(%Issue{id: issue_id} = issue) do
    # One read of the store gives the record and the tickets that name it as parent.
    with {%{} = record, sub_tickets} <- SymphonyElixir.TicketRecord.record_and_sub_tickets(issue_id),
         %{phase: phase} when is_binary(phase) <- TicketState.normalize(record) do
      {:ok, %{issue | state: phase, sub_issues: sub_tickets}}
    else
      _no_phase -> :none
    end
  end

  # A dependency hold never reopens a ticket whose record says it already ended (`Done` once its
  # pull request merged, say). A ticket with no record is held, as an unknown state is.
  defp recorded_terminal?(%Issue{} = issue) do
    case recorded_issue(issue) do
      {:ok, %Issue{state: state}} when is_binary(state) -> terminal_issue_state?(state)
      _unknown -> false
    end
  end

  defp terminal_issue_state?(state_name) do
    Enum.any?(Config.settings!().tracker.terminal_states, &(normalize_issue_state(&1) == normalize_issue_state(state_name)))
  end

  defp waiting_on_sub_issues?(%Issue{} = issue) do
    settings = Config.settings!()
    terminal_states = settings.tracker.terminal_states

    Issue.waiting_on_sub_issues?(issue, terminal_states) or SubIssueWait.held?(issue, terminal_states, settings)
  end

  defp audit_linear_state_transition(issue, refreshed_issue, run_id, opts) do
    issue
    |> AuditLog.record_linear_state_transition(refreshed_issue, run_id, audit_opts(opts))
    |> log_audit_error("record linear_state_change")
  end

  # The machine's active states: the flow's own and the phase states (`Code Review`, `QA`, the CI
  # Fix lane).
  defp active_issue_state?(state_name) when is_binary(state_name) do
    normalized_state = normalize_issue_state(state_name)

    StateMachine.active_states(Config.settings!())
    |> Enum.any?(fn active_state -> normalize_issue_state(active_state) == normalized_state end)
  end

  defp selected_worker_host(nil, []), do: nil

  defp selected_worker_host(preferred_host, configured_hosts) when is_list(configured_hosts) do
    hosts =
      configured_hosts
      |> Enum.map(&String.trim/1)
      |> Enum.reject(&(&1 == ""))
      |> Enum.uniq()

    case preferred_host do
      host when is_binary(host) and host != "" -> host
      _ when hosts == [] -> nil
      _ -> List.first(hosts)
    end
  end

  # The repository `run/3` resolved through the run's ticket record (`SymphonyElixir.AgentTools.TicketRepo`):
  # never the issue copy's key or a default.
  defp run_repo_key(_issue, opts), do: Keyword.get(opts, :repo_key)

  # Best-effort recording of a state move into the ticket's signals ledger (inert; a store failure
  # never changes the move). Runs only after the move has succeeded.
  defp record_move_signal(%Issue{id: issue_id}, name, details, opts) when is_binary(issue_id) do
    TicketSignals.record(Keyword.get(opts, :repo_key), issue_id, name, details)
  end

  defp record_move_signal(_issue, _name, _details, _opts), do: :ok

  defp worker_host_for_log(nil), do: "local"
  defp worker_host_for_log(worker_host), do: worker_host

  defp log_branch_collision(issue, worker_host, details) when is_list(details) do
    branch = Keyword.get(details, :branch)
    at = Keyword.get(details, :at)
    requested = Keyword.get(details, :requested)

    Logger.error("Refusing run for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}: branch #{branch} already checked out at #{at} (requested #{requested})")
  end

  defp log_branch_collision(issue, worker_host, details) do
    Logger.error("Refusing run for #{issue_context(issue)} worker_host=#{worker_host_for_log(worker_host)}: branch collision details=#{inspect(details)}")
  end

  defp normalize_issue_state(state_name) when is_binary(state_name) do
    state_name
    |> String.trim()
    |> String.downcase()
  end

  # The ticket's in-flight PR, from Symphony's record, under the repository the run resolved from it.
  defp ticket_pr_url(%Issue{} = issue, opts) do
    TicketPullRequest.current_url(%{issue | repo_key: Keyword.get(opts, :repo_key)})
  end

  # Waits out a rate limit or a dropped connection on a Linear call the run makes (a move, a
  # comment, a pause) instead of failing the run.
  defp with_linear_retry(fun, label, opts) do
    TransientRetry.run(fun, opts |> Keyword.get(:linear_retry_opts, []) |> Keyword.put(:label, label))
  end

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end

  defp log_audit_error(:ok, _action), do: :ok

  defp log_audit_error({:error, reason}, action) do
    Logger.warning("Audit log failed to #{action}: #{inspect(reason)}")
    :ok
  end
end
