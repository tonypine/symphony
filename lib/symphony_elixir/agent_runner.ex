defmodule SymphonyElixir.AgentRunner do
  @moduledoc """
  Executes a single Linear issue in its workspace with the configured agent.
  """

  require Logger

  alias SymphonyElixir.ClaudeCode.AppServer, as: ClaudeAppServer
  alias SymphonyElixir.Harnesses.{EventStream, Launcher}
  alias SymphonyElixir.QaAgent.Steps, as: QaSteps

  alias SymphonyElixir.{
    AgentLabels,
    AgentTmpDir,
    AgentTools,
    AgentTools.Linear.CommentRegistry,
    AgentTools.TicketRepo,
    AuditLog,
    ChecksHold,
    CiFix,
    CiPoller,
    ClosedPullRequest,
    CodeReview,
    Conductor,
    Conductor.Steer,
    Config,
    DecisionRequest,
    Decisions,
    DependencyAudit,
    DependencyGate,
    Dispatch.DependsOn,
    EpicReview,
    GitHub.PullRequest,
    Handoff,
    IdlePark,
    InstructionsHold,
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
    PrWatch.HeadSync,
    QaBuild,
    QaVerification,
    Questions,
    RuleActions,
    RunClaim,
    RunKind,
    RunStore,
    SetupBlock,
    StateMachine,
    SubIssueWait,
    TicketEvents,
    TicketJourney,
    TicketPullRequest,
    TicketSignals,
    TicketState,
    Tracker,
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
  @merging_state "Merging"
  # Consecutive turns with no new commit, no state change and no PR change that end the run.
  @max_empty_turns IdlePark.idle_turns()
  # Fallback when settings are unavailable; the effective value comes from
  # `agent.codex_stdio_prompt_soft_limit` (see Config.Schema.Execution).
  @codex_stdio_prompt_soft_limit_fallback 65_536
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
        raise RuntimeError, "Agent run failed for #{issue_context(issue)}: #{inspect({:ticket_repo, reason})}"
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

    case guard_closed_pull_request(issue, codex_update_recipient, opts, worker_host) do
      :ok ->
        :ok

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
            raise RuntimeError, "Agent run failed for #{issue_context(issue)}: #{inspect(reason)}"
        end
    end
  end

  # A ticket in a phase that works on its existing pull request (Code Review, QA, CI Fix, Rework,
  # Merging) whose pull request is closed — a Backlog move closes it, and moving the ticket back does
  # not reopen it — pauses on a person's decision before its workspace is built, so no run judges
  # the base branch in place of its change (`SymphonyElixir.ClosedPullRequest`).
  defp guard_closed_pull_request(issue, codex_update_recipient, opts, worker_host) do
    case ClosedPullRequest.guard(issue, Keyword.fetch!(opts, :settings), Keyword.take(opts, [:repo_key, :tracker, :store])) do
      :run -> run_on_worker_host(issue, codex_update_recipient, opts, worker_host)
      :held -> :ok
      {:error, reason} -> {:error, reason}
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
  # `{:idle_park_failed, {:linear_rate_limited, until_ms}}`, failed through no fault of the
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
  # (`SymphonyElixir.CodeReview`), its `QA` ticket verified rather than executed
  # (`SymphonyElixir.QaVerification`), and its epic parent reviewed once its sub-tickets are
  # terminal (`SymphonyElixir.EpicReview`). Anything else is an ordinary run.
  defp run_issue(workspace, issue, codex_update_recipient, opts, worker_host) do
    walkthrough_opts =
      opts
      |> Keyword.put(:worker_host, worker_host)
      |> Keyword.put(:on_message, codex_message_handler(codex_update_recipient, issue))
      |> Keyword.put(:qa_boundary, QaSteps.boundary(codex_update_recipient, issue.id))

    case Keyword.get(opts, :code_review, CodeReview).run(issue, workspace, walkthrough_opts) do
      :skip -> run_non_review_issue(workspace, issue, codex_update_recipient, opts, walkthrough_opts, worker_host)
      result -> result
    end
  end

  defp run_non_review_issue(workspace, issue, codex_update_recipient, opts, walkthrough_opts, worker_host) do
    case Keyword.get(opts, :qa_verification, QaVerification).run(issue, workspace, walkthrough_opts) do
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
      run_opts =
        opts
        |> put_reviewer_comments(issue)
        |> put_ci_failure(issue)
        |> put_pr_conflict(issue)
        |> put_ticket_state(issue)
        |> put_decisions(issue)

      # The prompt says the run walks a step list only when it does.
      walk = new_walk(Keyword.fetch!(opts, :run_profile))
      run_opts = Keyword.put_new(run_opts, :step_runner, walk != nil)

      run_context = %{
        workspace: workspace,
        issue: issue,
        codex_update_recipient: codex_update_recipient,
        opts: run_opts,
        worker_host: worker_host,
        progress: initial_progress(workspace, worker_host, issue, run_opts),
        dispatch_pr_url: ticket_pr_url(issue, run_opts),
        walk: walk
      }

      send_start_head(codex_update_recipient, issue, run_context.progress.start_head)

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
      {paused, question} ->
        Logger.info("Resuming step #{paused.id} of #{issue_context(run_context.issue)} on the answer to question #{question.id}")
        resume_walk(agent_module, run_context, paused, question, 0, max_turns)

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
    prompt = Steer.turn_prompt(run_id, Map.get(run_context, :steer_now), fn -> walk_turn_prompt(run_context, turn_number, max_turns) end)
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

        run_context =
          run_context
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

  defp continue_after_completed_turn(issue, opts, run_context, agent_module, app_session, turn_number, max_turns) do
    case continue_with_issue?(issue, opts, run_context) do
      {:continue, refreshed_issue} ->
        run_context = track_turn_progress(run_context, refreshed_issue)

        case end_run_after_turn(refreshed_issue, run_context) do
          :continue when turn_number < max_turns ->
            run_context = %{run_context | issue: refreshed_issue}
            continue_active_issue(agent_module, app_session, run_context, refreshed_issue, turn_number, max_turns)

          :continue ->
            Logger.info("Reached agent.max_turns for #{issue_context(refreshed_issue)} with issue still active; returning control to orchestrator")

            :ok

          result ->
            result
        end

      {:done, refreshed_issue} ->
        forget_rework_base_outside_rework(refreshed_issue, opts)

      {:error, reason} ->
        {:error, reason}
    end
  end

  # How a run whose issue is still active ends after a turn, or `:continue` to take another turn.
  defp end_run_after_turn(%Issue{} = issue, run_context) do
    cond do
      merging_ci_pending?(issue, run_context) ->
        :ok

      answered = answered_rework(issue, run_context) ->
        return_answered_rework(issue, answered, run_context)

      rework_finished?(issue, run_context) ->
        hand_off_finished_rework(issue, run_context)

      ci_action = pushed_head_handoff_ci_action(issue, run_context) ->
        hand_off_pushed_head(issue, ci_action, run_context)

      ci_wait = ci_fix_ci_wait(issue, run_context) ->
        Logger.info("Ending the CI Fix run for #{issue_context(issue)}; waiting for CI on its PR head #{ci_wait.sha}")
        {:error, {:ci_pending, ci_wait}}

      ci_fix_took_base?(issue, run_context) ->
        end_after_taking_base(issue, run_context)

      idle_turn_limit_reached?(issue, run_context) ->
        end_idle_turns(issue, run_context)

      true ->
        :continue
    end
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
  defp continue_after_turn(issue, opts, %{walk: %{step: step} = walk} = run_context, agent_module, app_session, turn, max_turns)
       when step.mode != "machine" do
    case PhaseSteps.asked_question(step_context(run_context), walk.started_at) do
      nil ->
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
  # whose harness waited for it, is not idle (TP-1570): `track_turn_progress/2` does not count it,
  # unless the wait reached its bound, which the ticket's history says.
  defp remember_background_wait(run_context, issue, turn_session) do
    wait = Map.get(turn_session, :background_wait)
    if match?(%{outcome: :bound}, wait), do: record_background_wait_bound(issue, run_context, wait)
    Map.put(run_context, :background_wait, wait)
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
      {:paused, question_id} -> pause_walk(agent_module, run_context, walk.step, question_id, turn, max_turns)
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
      {:paused, question_id} -> {:paused, question_id}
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

  # A step paused on a Question: its `step.completed` says so (unless the agent recorded it), the
  # agent's session ends and the run holds no slot while the orchestrator waits for the answer
  # (`{:answer_wanted, ...}`). The answer resumes the run on the same step at once; a Question
  # withdrawn (Cancel) or no orchestrator to wait with ends the run, and the ticket's next run resumes
  # the step once it is answered (`PhaseSteps.resume_point/2`).
  defp pause_walk(agent_module, %{walk: walk} = run_context, step, question_id, turn_number, max_turns) do
    context = step_context(run_context)

    if step.mode != "machine" and PhaseSteps.agent_outcome(step, context, walk.started_at) != {:paused, question_id} do
      paused = %{outcome: "paused", question_id: question_id}
      PhaseSteps.record_turn_completed(step, context, paused, walk_duration_ms(walk))
    end

    stop_current_session(agent_module)
    Logger.info("Step #{step.id} of #{issue_context(run_context.issue)} paused on question #{question_id}; waiting for the answer with no session")

    with :answered <- await_answer(run_context, step, question_id),
         {:ok, question} <- resumable(run_context, question_id) do
      resume_walk(agent_module, run_context, step, question, turn_number, max_turns)
    else
      {:error, {:orchestrator_down, _reason}} = error ->
        error

      ended ->
        Logger.info("Step #{step.id} of #{issue_context(run_context.issue)} ends with its run: #{inspect(ended)}")
        :ok
    end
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
  defp resumable(%{issue: issue, opts: opts}, question_id) do
    ticket = {:ticket, run_repo_key(issue, opts), issue.id}

    with %{state: :answered} = question <- Questions.find(ticket, question_id) || :question_gone,
         :ok <- same_phase(issue),
         :ok <- unpaused(ticket) do
      {:ok, question}
    end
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
          {:ok, next_step} -> resume_at(agent_module, run_context, next_step, nil, turn_number, max_turns)
          :end -> end_machine_walk(run_context, nil)
        end

      {:words, {:ok, %{mode: mode} = on_fail}} when mode != "machine" ->
        resume_at(agent_module, run_context, on_fail, question, turn_number, max_turns)

      _again ->
        run_machine_steps(agent_module, nil, run_context, step, turn_number, max_turns)
    end
  end

  defp resume_walk(agent_module, run_context, step, question, turn_number, max_turns),
    do: resume_at(agent_module, run_context, step, question, turn_number, max_turns)

  defp resume_at(agent_module, run_context, %{mode: "machine"} = step, _question, turn_number, max_turns),
    do: run_machine_steps(agent_module, nil, run_context, step, turn_number, max_turns)

  # The answer may grant a protected path (an option with `unlocks`, such as a protected-path
  # request the agent asked mid-step), so the resumed session claims the ticket's grants again and
  # its sandbox, tools and prompt get them, as a run's first session does.
  defp resume_at(agent_module, %{walk: walk} = run_context, step, question, turn_number, max_turns) do
    notes = if question, do: %{resume: question}, else: %{}
    opts = put_path_unlocks(run_context.opts, run_context.issue)
    run_context = %{run_context | opts: opts, walk: %{walk | step: step, carry: nil, notes: notes}}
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

      {:end, carry} ->
        Logger.info("Step list of #{issue_context(run_context.issue)} ended after its machine steps; ending the run")
        end_machine_walk(run_context, carry)
    end
  end

  # A list that ends on a machine `handoff` step pushed with its own command, past the tool hooks, and
  # no agent turn follows to reach the post-turn handoff. The run that pushed the head moves the ticket,
  # by the rules a post-turn handoff follows. The step may have run long with the slot free, so the ticket's
  # record is read again first. A step that failed (`carry`) or another last step hands nothing off.
  defp end_machine_walk(%{walk: %{steps: steps}, issue: issue} = run_context, nil) do
    with %{id: "handoff"} <- List.last(steps),
         {:ok, %Issue{} = recorded_issue} <- recorded_issue(issue) do
      hand_off_machine_head(recorded_issue, run_context)
    else
      _no_handoff -> :ok
    end
  end

  defp end_machine_walk(_run_context, _failed_step), do: :ok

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
  The decisions an in-app run makes after its last turn and its handoff step, made once a remote run
  of `issue` passed (`SymphonyElixir.RemoteRuns.FinishedRun`), from the run's end (`t:remote_run_end/0`)
  instead of a workspace: the rules are this module's, so both paths decide alike until the in-app
  path is removed.

  The run made no progress when its head is the one it started from. Such a run, and a CI Fix run
  that only took the base in, counts as one idle turn: it waits on CI the way an idle turn does. As
  the run has no turn left, what the idle rules decide (a handoff, a wait) is decided at once for
  every run; only a run that made no progress is parked. A run whose list does not end on the
  `handoff` step and whose PR is already on its head hands off as a quiet in-app turn does. A head
  GitHub has not attached to the PR yet is read once, never waited on in process.
  The park commits nothing: the runner committed and pushed a failed run's work in the sandbox, and
  a passed run's commits no remote has stay there.

  Answers `:ok` once decided, `{:continue, cause}` when nothing is decided yet, with what the run's
  end waits on in plain words (`remote_wait_cause/3`), `{:error, {:ci_pending, wait}}` for a wait on
  CI, or `{:error, reason}`. Options are `run/3`'s, `repo_key` and `run_id` among them.
  """
  @spec decide_after_remote_run(Issue.t(), remote_run_end(), keyword()) ::
          :ok | {:continue, String.t()} | {:error, term()}
  def decide_after_remote_run(%Issue{} = issue, run_end, opts) do
    opts = remote_run_opts(issue, run_end, opts)
    run_context = remote_run_context(issue, run_end, opts)

    if waiting_on_hold?(issue, opts) do
      :ok
    else
      case end_run_after_turn(issue, run_context) do
        :continue -> issue |> end_remote_walk(run_end, run_context) |> with_wait_cause(issue, run_end, run_context)
        decided -> decided
      end
    end
  end

  defp with_wait_cause(:continue, %Issue{} = issue, run_end, run_context), do: {:continue, remote_wait_cause(issue, run_end, run_context)}
  defp with_wait_cause(decided, _issue, _run_end, _run_context), do: decided

  # What a remote run's undecided end waits on, read from its facts and its PR as the rules left
  # them: the ticket's status says it, so it names only what is true.
  defp remote_wait_cause(%Issue{} = issue, run_end, %{progress: %{head: head}, opts: opts} = run_context) do
    pr_url = ticket_pr_url(issue, opts)

    cond do
      not is_binary(head) -> "The run's head could not be read from its clone"
      Map.get(run_end, :unpushed_commits, 0) > 0 -> "The run's head has commits that are not on GitHub"
      not is_binary(pr_url) -> "The ticket has no open pull request"
      pending_reviewer_comments(issue, opts) != [] -> "Review comments on the pull request wait for the ticket's next run"
      true -> pr_wait_cause(Keyword.get(opts, :github, PullRequest).fetch_ci_status(pr_url, cwd: run_context.workspace), head)
    end
  end

  defp pr_wait_cause({:ok, %{commit_sha: head, checks: [_ | _]} = ci_status}, head) do
    case CiPoller.ci_action(ci_status) do
      :pending -> "CI runs on the run's head"
      :success -> "CI passed on the run's head; the ticket waits where it is"
      :closed -> "The ticket's pull request is closed"
      {:failure, _checks} -> "CI failed on the run's head"
    end
  end

  defp pr_wait_cause({:ok, %{commit_sha: head}}, head), do: "No CI check has reported on the run's head yet"
  defp pr_wait_cause({:ok, %{commit_sha: pr_head}}, _head) when is_binary(pr_head), do: "GitHub has not attached the run's head to its pull request yet"
  defp pr_wait_cause(_unread, _head), do: "GitHub could not be read for the ticket's pull request"

  # An idle run's answered Rework hands its head back with the answer as the reason (TP-1596), ahead
  # of the handoff step's own handoff, as an in-app run idles out before it reaches that step.
  defp end_remote_walk(%Issue{} = issue, run_end, %{progress: progress} = run_context) do
    cond do
      answer = idle_rework_answer(issue, run_context) ->
        hand_off_answered_rework(issue, answer, run_context)

      handed_off_by_step?(issue, run_end, run_context) ->
        hand_off_handed_machine_head(issue, progress.head, run_context)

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
    head = Map.get(run_end, :head)
    unpushed? = Map.get(run_end, :unpushed_commits, 0) > 0
    head_sync = Keyword.merge(Keyword.get(opts, :head_sync, []), wait_ms: 0, branch_tip_reader: fn _workspace, _host, _branch -> Map.get(run_end, :pushed_head) end)

    opts
    |> Keyword.put_new_lazy(:settings, fn -> Config.settings_for_repo!(Keyword.get(opts, :repo_key)) end)
    |> Keyword.merge(
      workspace_head_reader: fn _workspace, _host -> head end,
      workspace_tree_reader: fn _workspace, _host -> if Map.get(run_end, :clean, true), do: nil, else: :uncommitted end,
      workspace_base_reader: fn _workspace, _host, _start_head, _base_ref -> Map.get(run_end, :took_base) == true end,
      workspace_unpushed_head_reader: fn _workspace, _host -> if unpushed?, do: head end,
      workspace_committer: fn _workspace, _host -> :nothing end,
      workspace_pusher: fn _workspace, _host, _repo -> pushed_in_sandbox(unpushed?) end,
      head_sync: head_sync
    )
    |> put_ci_failure(issue)
    |> put_pr_conflict(issue)
  end

  # The runner pushed what it could; commits it could not push stay in the sandbox.
  defp pushed_in_sandbox(true = _unpushed?), do: {:error, :unpushed_in_sandbox}
  defp pushed_in_sandbox(false = _unpushed?), do: :nothing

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
      codex_update_recipient: nil,
      parkable: head == start_head
    }
  end

  defp hand_off_machine_head(%Issue{} = issue, %{opts: opts} = run_context) do
    head = read_workspace_head(run_context.workspace, run_context.worker_host, opts)
    tree = read_workspace_tree(run_context.workspace, run_context.worker_host, opts)
    fingerprint = progress_fingerprint(head, tree, issue, opts)
    run_context = %{run_context | progress: %{run_context.progress | head: head, fingerprint: fingerprint}}

    # An answered rework goes back to QA ahead of the Code Review handoff, as after a turn
    # (`end_run_after_turn/2`); a hold or a person's move while the steps ran wins over both.
    cond do
      answered = if(waiting_on_hold?(issue, opts), do: nil, else: answered_rework(issue, run_context)) ->
        return_answered_rework(issue, answered, run_context)

      machine_head_handed_off?(issue, run_context) ->
        hand_off_handed_machine_head(issue, head, run_context)

      true ->
        forget_rework_base_outside_rework(issue, opts)
    end
  end

  defp hand_off_handed_machine_head(%Issue{} = issue, head, %{opts: opts} = run_context) do
    Handoff.emit(run_repo_key(issue, opts), issue.id, %{head: head, pr_url: ticket_pr_url(issue, opts), source: "machine_handoff"})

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
        prompt <> "\n\n" <> PhaseSteps.prompt_section(step, carry, notes)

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

  # Exposed as a public seam so the agent-kind gating around compact-prompt fallback can be
  # regression-tested without spinning up a full agent runtime. Internal callers go through
  # `build_turn_prompt/4`.
  @doc false
  @spec build_first_turn_prompt(map(), keyword()) :: String.t()
  def build_first_turn_prompt(issue, opts) do
    build_turn_prompt(issue, opts, 1, Keyword.get(opts, :max_turns, 1))
  end

  defp build_turn_prompt(issue, opts, 1, _max_turns) do
    prompt_opts =
      opts
      |> put_reviewer_comments(issue)
      |> put_ci_failure(issue)
      |> put_pr_conflict(issue)
      |> put_open_pr_overlap(issue)
      |> put_ticket_state(issue)
      |> put_decisions(issue)

    prompt = render_prompt(issue, prompt_opts)
    maybe_compact_codex_initial_prompt(prompt, issue, prompt_opts)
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

  # Instructions that fail to render while the running build is behind its base branch on the files
  # the rendering must agree with were written for the build that has them: the run exits as
  # `{:instructions_behind, behind}`, which the orchestrator holds for the update instead of retrying
  # (`SymphonyElixir.InstructionsHold`). On a current build, or when the compare fails, the error
  # stays the run's failure. `opts[:instructions_check]` replaces `InstructionsHold.check/1`.
  defp render_prompt(issue, opts) do
    PromptBuilder.build_prompt(issue, opts)
  rescue
    error ->
      if render_error?(error) do
        check = Keyword.get(opts, :instructions_check, &InstructionsHold.check/1)

        case check.(Keyword.get(opts, :repo_key)) do
          {:ok, %{commit: _commit} = behind} ->
            message = Exception.message(error)
            Logger.warning("Instructions did not render on a build behind main for #{issue_context(issue)}: #{message}")
            exit({:instructions_behind, Map.put(behind, :error, String.slice(message, 0, 500))})

          _current_or_unknown ->
            reraise error, __STACKTRACE__
        end
      else
        reraise error, __STACKTRACE__
      end
  end

  defp render_error?(%Solid.RenderError{}), do: true
  defp render_error?(%RuntimeError{message: "template_" <> _rest}), do: true
  defp render_error?(_error), do: false

  defp agent_kind_from_settings(%{execution: %{harness: harness}}), do: harness
  defp agent_kind_from_settings(_settings), do: nil

  defp maybe_compact_codex_initial_prompt(prompt, issue, opts) when is_binary(prompt) do
    limit = codex_stdio_prompt_soft_limit(opts)

    if codex_agent?(opts) and byte_size(prompt) > limit do
      Logger.warning("Codex initial prompt exceeded stdio soft limit; using compact bootstrap prompt issue_identifier=#{issue_identifier(issue)} bytes=#{byte_size(prompt)} limit=#{limit}")

      PromptBuilder.build_compact_prompt(issue, opts)
    else
      prompt
    end
  end

  defp codex_stdio_prompt_soft_limit(opts) do
    case Keyword.get(opts, :settings) do
      %{execution: %{codex_stdio_prompt_soft_limit: limit}} when is_integer(limit) and limit > 0 -> limit
      _settings -> @codex_stdio_prompt_soft_limit_fallback
    end
  end

  defp codex_agent?(opts) do
    opts
    |> Keyword.get(:settings)
    |> agent_kind_from_settings()
    |> case do
      "codex" -> true
      :codex -> true
      _kind -> false
    end
  end

  defp issue_identifier(%Issue{identifier: identifier}), do: identifier || "unknown"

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

  defp put_reviewer_comments(opts, issue) when is_list(opts) do
    if Keyword.has_key?(opts, :reviewer_comments) do
      opts
    else
      Keyword.put(opts, :reviewer_comments, pending_reviewer_comments(issue, opts))
    end
  end

  defp pending_reviewer_comments(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    PrReviewPoller.pending_reviewer_comments(issue_id, pending_lookup_opts(issue, opts))
  end

  defp pending_reviewer_comments(_issue, _opts), do: []

  defp put_ci_failure(opts, issue) when is_list(opts) do
    if Keyword.has_key?(opts, :ci_failure) do
      opts
    else
      Keyword.put(opts, :ci_failure, pending_ci_failure(issue, opts))
    end
  end

  defp pending_ci_failure(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    PrWatch.pending_ci_failure(issue_id, pending_lookup_opts(issue, opts))
  end

  defp pending_ci_failure(_issue, _opts), do: nil

  defp put_pr_conflict(opts, issue) when is_list(opts) do
    if Keyword.has_key?(opts, :pr_conflict) do
      opts
    else
      Keyword.put(opts, :pr_conflict, pending_pr_conflict(issue, opts))
    end
  end

  defp pending_pr_conflict(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    PrWatch.pending_pr_conflict(issue_id, pending_lookup_opts(issue, opts))
  end

  defp pending_pr_conflict(_issue, _opts), do: nil

  defp put_open_pr_overlap(opts, %Issue{id: issue_id} = issue) when is_binary(issue_id) do
    Keyword.put_new_lazy(opts, :open_pr_overlap, fn ->
      PrWatch.open_pr_overlap(issue_id, pending_lookup_opts(issue, opts))
    end)
  end

  defp put_open_pr_overlap(opts, _issue), do: opts

  defp put_ticket_state(opts, issue) when is_list(opts) do
    if Keyword.has_key?(opts, :ticket_state) do
      opts
    else
      Keyword.put(opts, :ticket_state, pending_ticket_state(issue))
    end
  end

  # The decisions the prompt renders come from the ticket's store record, not from its description.
  defp put_decisions(opts, issue) do
    if Keyword.has_key?(opts, :decisions) do
      opts
    else
      Keyword.put(opts, :decisions, Decisions.stored(issue, repo_key: Keyword.get(opts, :repo_key)))
    end
  end

  defp pending_ticket_state(%Issue{id: issue_id}) when is_binary(issue_id), do: RunStore.get_ticket_state(issue_id)
  defp pending_ticket_state(_issue), do: nil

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

        if waiting_on_hold?(refreshed_issue, opts) do
          Logger.info("Stopping agent run for #{issue_context(refreshed_issue)}; it waits on a hold or on its decision request")
          {:done, refreshed_issue}
        else
          continue_unheld_issue?(issue, refreshed_issue, run_context)
        end

      :none ->
        {:done, issue}
    end
  end

  defp continue_with_issue?(issue, _opts, _run_context), do: {:done, issue}

  defp continue_unheld_issue?(%Issue{} = issue, %Issue{} = refreshed_issue, run_context) do
    cond do
      post_pr_quiet_continuation?(issue, refreshed_issue, run_context) ->
        Logger.info("Stopping agent run for #{issue_context(refreshed_issue)} after PR opened; waiting for review, CI, or manual rework signal")
        hand_off_quiet_pr_head(issue, refreshed_issue, run_context)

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
  defp waiting_on_hold?(%Issue{id: issue_id} = issue, opts) do
    repo_key = run_repo_key(issue, opts)

    CommentRegistry.human_action_requested?(Keyword.get(opts, :linear_comment_registry)) or
      Pauses.paused?({:ticket, repo_key, issue_id})
  end

  defp waiting_on_sub_issues?(%Issue{} = issue) do
    settings = Config.settings!()
    terminal_states = settings.tracker.terminal_states

    Issue.waiting_on_sub_issues?(issue, terminal_states) or SubIssueWait.held?(issue, terminal_states, settings)
  end

  # CI Fix has its own pending-CI wait and green-fix handoff below. Letting it stop here as a quiet
  # success would retry it on the same head and count that wait as a dispatch loop.
  defp post_pr_quiet_continuation?(%Issue{} = previous_issue, %Issue{} = refreshed_issue, run_context) do
    case ticket_pr_url(refreshed_issue, run_context.opts) || ticket_pr_url(previous_issue, run_context.opts) do
      pr_url when is_binary(pr_url) ->
        active_issue_state?(refreshed_issue.state) and
          !rework_state?(refreshed_issue.state) and
          !merging_state?(refreshed_issue.state) and
          !ci_fix_state?(refreshed_issue, run_context) and
          no_pending_rework_signal?(refreshed_issue, run_context.opts) and
          work_on_pr?(refreshed_issue, pr_url, run_context)

      nil ->
        false
    end
  end

  # A ticket advances only on the handoff signal, which the push and PR tool hooks emit. A
  # run that finds its PR already on the workspace HEAD (an interrupted run's successor, a park and
  # unpark) has nothing to push, so no hook fires and every successor would stop the same way. The
  # ticket is then exactly where a signal for that head would put it, so the signal is recorded for
  # the head and the run hands off. A HEAD or PR head that can't be read hands nothing off; the
  # orchestrator caps those quiet runs.
  defp hand_off_quiet_pr_head(%Issue{} = previous_issue, %Issue{} = issue, run_context) do
    pr_url = ticket_pr_url(issue, run_context.opts) || ticket_pr_url(previous_issue, run_context.opts)

    with true <- Handoff.origin?(issue.state),
         head when is_binary(head) <- read_workspace_head(run_context.workspace, run_context.worker_host, run_context.opts),
         true <- pr_url_head?(pr_url, head, run_context) do
      Handoff.emit(run_repo_key(issue, run_context.opts), issue.id, %{head: head, pr_url: pr_url, source: "pushed_pr_head"})
      run_context = put_in(run_context.progress.head, head)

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

  # The run's work is on its PR once the workspace HEAD is the PR head. A commit the run has not
  # pushed keeps the run going, so the agent pushes it. An unreadable HEAD or PR head stops the run
  # as before; the orchestrator checks the workspace for unpushed commits before it moves the issue
  # on.
  defp work_on_pr?(%Issue{} = issue, pr_url, run_context) do
    head = read_workspace_head(run_context.workspace, run_context.worker_host, run_context.opts)
    github = Keyword.get(run_context.opts, :github, PullRequest)

    with true <- is_binary(head),
         {:ok, %{commit_sha: pr_head}} when is_binary(pr_head) <-
           github.fetch_ci_status(pr_url, cwd: run_context.workspace) do
      if pr_head == head do
        true
      else
        Logger.info("Not stopping agent run for #{issue_context(issue)} after PR opened; workspace HEAD #{head} is not its PR head #{pr_head}, continuing so it is pushed")
        false
      end
    else
      _unknown -> true
    end
  end

  defp no_pending_rework_signal?(%Issue{} = issue, opts) do
    pending_reviewer_comments(issue, opts) == [] and
      is_nil(pending_ci_failure(issue, opts)) and
      is_nil(pending_pr_conflict(issue, opts))
  end

  # A turn makes progress when it adds a commit, changes the workspace's uncommitted files, changes
  # the issue state or attaches a PR. Without a
  # readable workspace HEAD (an SSH worker, no git checkout) progress is unknown and no turn
  # counts as empty.
  defp initial_progress(workspace, worker_host, issue, opts) do
    head = read_workspace_head(workspace, worker_host, opts)
    fingerprint = progress_fingerprint(head, read_workspace_tree(workspace, worker_host, opts), issue, opts)
    rework_base = rework_base(issue, head, opts)
    %{rework_base: rework_base, start_head: head, head: head, fingerprint: fingerprint, empty_turns: 0}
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

        nil ->
          _ = RunStore.put_rework_base(repo_key, issue_id, head)
          head

        {:error, reason} ->
          Logger.warning("Could not read the rework base for #{issue_context(issue)}; counting this run's commits only reason=#{inspect(reason)}")
          head
      end
    else
      forget_rework_base(issue, opts)
      head
    end
  end

  defp rework_base(_issue, head, _opts), do: head

  defp forget_rework_base(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id) do
    _ = RunStore.delete_rework_base(run_repo_key(issue, opts), issue_id)
    :ok
  end

  defp forget_rework_base(_issue, _opts), do: :ok

  defp forget_rework_base_outside_rework(issue, opts) do
    if rework_state?(Map.get(issue, :state)), do: :ok, else: forget_rework_base(issue, opts)
  end

  defp track_turn_progress(%{progress: progress} = run_context, %Issue{} = refreshed_issue) do
    head = read_workspace_head(run_context.workspace, run_context.worker_host, run_context.opts)
    tree = read_workspace_tree(run_context.workspace, run_context.worker_host, run_context.opts)
    fingerprint = progress_fingerprint(head, tree, refreshed_issue, run_context.opts)

    empty_turns =
      cond do
        is_nil(head) or fingerprint != progress.fingerprint -> 0
        match?(%{outcome: :ended}, Map.get(run_context, :background_wait)) -> progress.empty_turns
        true -> progress.empty_turns + 1
      end

    %{run_context | progress: %{progress | head: head, fingerprint: fingerprint, empty_turns: empty_turns}}
  end

  defp read_workspace_head(workspace, worker_host, opts) do
    reader = Keyword.get(opts, :workspace_head_reader, &WorkspaceHead.read/2)
    reader.(workspace, worker_host)
  end

  # The uncommitted changes count too: a turn that edited files without committing them (its
  # validation outlasted it) made progress, and only a turn that changed nothing counts toward a park.
  defp read_workspace_tree(workspace, worker_host, opts) do
    reader = Keyword.get(opts, :workspace_tree_reader, &WorkspaceHead.worktree_digest/2)
    reader.(workspace, worker_host)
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
  # there: in the post-PR state it starts QA on green, and re-runs a flaky failure or dispatches a
  # fix run on red. So the run moves to that state instead of turning while CI runs until the idle
  # check parks it. Gives the CI action (`:pending` or `:success`), or nil for a head with no checks
  # yet, a red head or another PR head. `Rework` and `Merging` keep their own rules (`rework_finished?/3`,
  # `merging_ci_pending?/2`).
  defp pushed_head_handoff_ci_action(%Issue{} = issue, %{progress: %{head: head, start_head: start_head}} = run_context)
       when is_binary(head) and is_binary(start_head) do
    if head != start_head and !rework_state?(issue.state) and !merging_state?(issue.state) do
      case pushed_head_ci_action(issue, run_context) do
        action when action in [:pending, :success] -> action
        _action -> nil
      end
    end
  end

  defp pushed_head_handoff_ci_action(_issue, _run_context), do: nil

  defp hand_off_pushed_head(%Issue{} = issue, ci_action, %{progress: %{head: head}} = run_context) do
    post_pr_state = post_pr_state(run_context)
    ci = if ci_action == :success, do: "green", else: "running"
    Logger.info("CI is #{ci} on #{issue_context(issue)}'s pushed head #{head} on its PR; moving to #{post_pr_state}")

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

  # The head a ticket enters Code Review with is built for QA at once (`SymphonyElixir.QaBuild`), so
  # the build runs beside the review, when its QA pass selects the app: the builder reads that from
  # the head with the ticket's issue. A run whose head could not be read asks for none: the PR
  # watcher asks when it records the head.
  defp request_qa_build(%Issue{id: issue_id, identifier: identifier} = issue, %{progress: %{head: head}} = run_context)
       when is_binary(head) and is_binary(identifier) do
    ticket = %{identifier: identifier, issue_id: issue_id, new_head: true, issue: issue}

    case run_repo_key(issue, run_context.opts) do
      repo_key when is_binary(repo_key) -> QaBuild.request(repo_key, head, ticket)
      _none -> :ok
    end
  end

  defp request_qa_build(_issue, _run_context), do: :ok

  # A groomed ticket is not handed off while a check of its plan that a test or an attachment
  # proves is open (`SymphonyElixir.TicketJourney.unproved/1`): a push is not gated by the step the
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

          request_qa_build(issue, run_context)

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
    label = "returning #{issue_context(issue)} to #{origin} from CI Fix"
    ctx = %{target: origin, settings: settings, repo_key: run_repo_key(issue, run_context.opts)}
    move = fn -> TransitionGuard.perform(issue_id, :ci_fix_mechanical, ctx) end

    case with_linear_retry(move, label, run_context.opts) do
      :ok ->
        repo_key = run_repo_key(issue, run_context.opts)
        # A repair that pushed a new head re-binds the origin's verdict to it, so the ticket carries
        # forward rather than being reviewed or verified a second time; a repair that pushed nothing
        # leaves the binding as it was.
        CiFix.carry_verdict(repo_key, issue_id, origin, head, settings)
        CiFix.record_origin(repo_key, issue_id, nil, run_context.opts)
        CiFix.record_verdict(repo_key, issue_id, "mechanical", %{to: origin, carried: true, head: head, reason: reason})
        record_move_signal(issue, "ci fix return", %{to: origin, kind: :ci_fix, head: head, move: true}, run_context.opts)
        :ok

      error ->
        error
    end
  end

  defp handoff_emitted?(%Issue{id: issue_id} = issue, run_context) when is_binary(issue_id) do
    Handoff.emitted?(run_repo_key(issue, run_context.opts), issue_id, run_context.progress.head)
  end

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
    ci_fix_state?(issue, run_context) and took_base_only?(issue, start_head, run_context)
  end

  defp ci_fix_took_base?(_issue, _run_context), do: false

  defp took_base_only?(%Issue{} = issue, start_head, %{workspace: workspace, worker_host: worker_host, opts: opts}) do
    base_ref = "origin/" <> Config.base_branch(run_repo_key(issue, opts))
    reader = Keyword.get(opts, :workspace_base_reader, &WorkspaceHead.took_base_only?/4)
    reader.(workspace, worker_host, start_head, base_ref)
  end

  # Its head is pushed first, as a park would (`push_parked_work/2`), then the run ends in a wait on
  # CI for it: the PR and CI watcher reads that head's checks, returns the ticket on green (R25) and
  # sends a fix run on red. No park, no question. A push that fails leaves the run to the idle rules.
  defp end_after_taking_base(%Issue{} = issue, %{progress: %{head: head}} = run_context) do
    case push_parked_work(issue, run_context) do
      {:error, _reason} ->
        if idle_turn_limit_reached?(issue, run_context), do: end_idle_turns(issue, run_context), else: :continue

      _pushed ->
        Logger.info("Ending the CI Fix run for #{issue_context(issue)}; its work took the base branch in, waiting for CI on its head #{head}")
        {:error, {:ci_pending, %{sha: head, runs: [%{workflow_name: "CI on the head that took the base branch in", url: nil}], run: "the CI Fix run"}}}
    end
  end

  # A landing run waits on CI through `merging_ci_pending?/2`, and parking it would drop the
  # human's merge approval.
  defp idle_turn_limit_reached?(%Issue{} = issue, %{progress: progress}) do
    progress.empty_turns >= @max_empty_turns and !merging_state?(issue.state)
  end

  # A run that walks a step list with steps still after the current one, on a workspace HEAD no
  # remote has, is not idle: its work is committed and only the list's handoff, which pushes it, is
  # left (TP-1568). Its turns change nothing (a run started again on an earlier run's commit has
  # nothing to add), so the step's outcome walks it on instead of a park asking the person; the
  # step's own retry and `agent.max_turns` still bound it. On its last step, with a pushed head or
  # with no list, the run idles out as before, and the park pushes what is left.
  defp end_idle_turns(%Issue{} = issue, %{walk: %{steps: steps, step: step}} = run_context) do
    with {:ok, next_step} <- PhaseSteps.next(steps, step, :passed),
         head when is_binary(head) <- read_unpushed_head(run_context) do
      Logger.info("Not parking #{issue_context(issue)}; its head #{head} was never pushed and its step list goes on from #{step.id} to #{next_step.id}")
      :continue
    else
      _last_step_or_pushed -> end_idle_run(issue, run_context)
    end
  end

  defp end_idle_turns(%Issue{} = issue, run_context), do: end_idle_run(issue, run_context)

  defp read_unpushed_head(%{workspace: workspace, worker_host: worker_host, opts: opts}) do
    reader = Keyword.get(opts, :workspace_unpushed_head_reader, &WorkspaceHead.unpushed_head/2)
    reader.(workspace, worker_host)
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

      answer = rework_answer(issue, run_context) ->
        hand_off_answered_rework(issue, answer, run_context)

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
  # `opts[:park_conductor]`): one that moved the ticket, or asked the person itself, routed it, so
  # the ticket is not paused and the park asks nothing. One that did not route it (no move, a move
  # the guard refused, a failed turn, the Conductor off) leaves the park as it was. One turn per
  # park: a ticket that idles again on the same head after it is parked with the question.
  # A remote run that made progress is never parked: it waits on GitHub instead (`decide_after_remote_run/3`).
  defp park_idle_run(%Issue{} = issue, %{parkable: false} = run_context) do
    forget_rework_base_outside_rework(issue, run_context.opts)
    :continue
  end

  defp park_idle_run(%Issue{} = issue, run_context) do
    case conduct_before_park(issue, run_context) do
      routed when routed in [:moved, :held] ->
        Logger.info("Not parking #{issue_context(issue)}: the Conductor's turn before the park routed it")
        forget_rework_base(issue, run_context.opts)
        :ok

      _not_routed ->
        park_unrouted_idle_run(issue, run_context)
    end
  end

  defp conduct_before_park(%Issue{} = issue, %{opts: opts, progress: progress}) do
    parking = %{stage: issue.state, head: Map.get(progress, :head), why: "its last #{@max_empty_turns} turns changed nothing"}
    Keyword.get(opts, :park_conductor, &Conductor.before_park/3).(issue, run_repo_key(issue, opts), parking)
  end

  defp park_unrouted_idle_run(%Issue{} = issue, run_context) do
    forget_rework_base(issue, run_context.opts)
    committed = commit_parked_work(issue, run_context)
    pushed = push_parked_work(issue, run_context)
    park_idle_issue(issue, {committed, pushed}, parked_head(committed, pushed, run_context), run_context.opts)
  end

  # The head the park leaves on the branch, which the hold reads the PR against, so its own push is
  # no new head. A push that failed changed nothing on origin, so it leaves none the watcher could read.
  defp parked_head(_committed, {:error, _reason}, _run_context), do: nil
  defp parked_head({:committed, sha}, _pushed, _run_context), do: sha
  defp parked_head(_committed, _pushed, %{progress: %{head: head}}), do: head

  # A parked ticket's work is on origin, never only in its workspace: changes the agent left
  # uncommitted are committed on its branch (`WorkspaceHead.commit_worktree/2`), then commits it
  # didn't push are pushed (`push_parked_work/2`). A commit that fails is logged and the park goes
  # on: the changes stay in the workspace, which the park keeps.
  defp commit_parked_work(%Issue{} = issue, %{workspace: workspace, worker_host: worker_host, opts: opts}) do
    committer = Keyword.get(opts, :workspace_committer, &WorkspaceHead.commit_worktree/2)
    result = committer.(workspace, worker_host)

    case result do
      {:committed, sha} -> Logger.info("Committed #{issue_context(issue)}'s uncommitted changes as #{sha} before parking it")
      :nothing -> :ok
      {:error, reason} -> Logger.warning("Could not commit #{issue_context(issue)}'s uncommitted changes before parking it; they stay in its workspace reason=#{inspect(reason)}")
    end

    result
  end

  # Commits the agent made and didn't push are pushed to its branch (`WorkspaceHead.push_unpushed/3`).
  # A push that fails is logged and the park goes on: the commits stay in the workspace.
  defp push_parked_work(%Issue{} = issue, %{workspace: workspace, worker_host: worker_host, opts: opts}) do
    pusher = Keyword.get(opts, :workspace_pusher, &WorkspaceHead.push_unpushed/3)
    result = pusher.(workspace, worker_host, Keyword.fetch!(opts, :settings).workspace.repo)

    case result do
      {:pushed, branch} ->
        Logger.info("Pushed #{issue_context(issue)}'s unpushed commits to origin #{branch} before parking it")

      :nothing ->
        :ok

      {:error, reason} ->
        Logger.warning("Could not push #{issue_context(issue)}'s unpushed commits before parking it; they stay in its workspace reason=#{inspect(reason)}")
    end

    result
  end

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
      CiPoller.put_rerun_pending(ci_status, issue.id, pending_lookup_opts(issue, run_context.opts))
    else
      _ -> nil
    end
  end

  defp park_idle_issue(%Issue{} = issue, saved, left_head, opts) do
    Logger.warning(
      "Parking #{issue_context(issue)} where it is, in #{issue.state}, after #{@max_empty_turns} turns with no new commit, file change or state change" <>
        idle_park_pr_note(issue, opts)
    )

    repo_key = run_repo_key(issue, opts)
    run_park(fn -> park_issue(issue, {repo_key, left_head}, saved, opts) end)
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
  defp park_issue(%Issue{id: issue_id} = issue, {repo_key, left_head}, saved, opts) do
    label = "parking #{issue_context(issue)} where it is"
    ticket = {:ticket, repo_key, issue_id}
    :ok = IdlePark.hold(ticket, issue.identifier || issue_id, issue.state, @max_empty_turns, PrWatch.watch(issue_id), left_head, Keyword.get(opts, :run_id))

    :ok = RuleActions.record(repo_key, issue_id, "Idle park", "paused", "#{@max_empty_turns} turns in #{issue.state} changed nothing, so it was held where it is")

    case with_linear_retry(fn -> Tracker.create_comment(issue_id, idle_park_note(issue.state, saved)) end, label, opts) do
      :ok -> :ok
      {:error, reason} -> {:error, {:idle_park_failed, reason}}
    end
  end

  # The CI checks that keep a run that pushed from being parked read the ticket's PR. Saying
  # when there is none shows a lost PR link instead of parking without a trace.
  defp idle_park_pr_note(%Issue{} = issue, opts) do
    if attached_pr?(issue, opts), do: "", else: "; Symphony has no open PR recorded for it, so CI on its head was not checked"
  end

  # The note says what the park saved: the commit it made of the uncommitted changes and the push
  # of the branch, or that there was nothing to commit or push, so it never claims work is on origin
  # when it is not.
  defp idle_park_note(phase, {committed, pushed}) do
    """
    Symphony parked this issue where it is, in #{phase}: the agent's last #{@max_empty_turns} turns made no new commit, no change to its files and no state change, so another turn would repeat them. #{parked_commit_note(committed)} #{parked_push_note(pushed)} Symphony keeps watching its pull request and continues when the pull request gets a new commit or its checks report. Answer its question in the Inbox, or Unblock it in the Director app, to run it again where it stopped.
    """
  end

  defp parked_commit_note({:committed, sha}), do: "Symphony committed the workspace's uncommitted changes as `#{sha}` (`WIP: parked by Symphony`)."
  defp parked_commit_note(:nothing), do: "The workspace had no uncommitted changes, so nothing was committed."
  defp parked_commit_note({:error, _reason}), do: "Symphony could not commit the workspace's uncommitted changes; they stay in its workspace."

  defp parked_push_note({:pushed, branch}), do: "It pushed the branch `#{branch}` to origin."
  defp parked_push_note(:nothing), do: "Nothing was left unpushed, so nothing was pushed."
  defp parked_push_note({:error, _reason}), do: "The push to origin failed; the commits stay in its workspace."

  defp attached_pr?(%Issue{} = issue, opts), do: is_binary(ticket_pr_url(issue, opts))

  # The ticket's in-flight PR, from Symphony's record, under the repository the run resolved from it.
  defp ticket_pr_url(%Issue{} = issue, opts) do
    TicketPullRequest.current_url(%{issue | repo_key: Keyword.get(opts, :repo_key)})
  end

  defp rework_state?(state_name) when is_binary(state_name) do
    normalize_issue_state(state_name) == "rework"
  end

  defp rework_state?(_state_name), do: false

  # `Merging` means a human approved the merge. Parking it as post-PR quiet would move it
  # back to review and drop that approval while the landing agent waits for CI.
  defp merging_state?(state_name) when is_binary(state_name) do
    normalize_issue_state(state_name) == "merging"
  end

  # A landing agent that ends its turn while the PR head's checks are pending would only spend
  # turns finding them still pending. End the run and tell the orchestrator, which holds the
  # issue in `Merging` until the CI poller sees that head settle. Only the checks the base branch
  # requires count, when it requires any, and none once the poller let the head past them (see
  # `CiPoller.landing_action/1`).
  defp merging_ci_pending?(%Issue{} = issue, run_context) do
    pr_url = ticket_pr_url(issue, run_context.opts)

    if merging_state?(issue.state) and is_binary(pr_url) do
      github = Keyword.get(run_context.opts, :github, PullRequest)

      case github.fetch_ci_status(pr_url, cwd: run_context.workspace, required_checks: true) do
        {:ok, ci_status} ->
          maybe_wait_for_merging_ci(issue, pr_url, ci_status, run_context)

        {:error, reason} ->
          Logger.warning("Could not read CI status for landing #{issue_context(issue)}; continuing reason=#{inspect(reason)}")
          false
      end
    else
      false
    end
  end

  defp maybe_wait_for_merging_ci(issue, pr_url, ci_status, run_context) do
    lookup_opts = pending_lookup_opts(issue, run_context.opts)
    ci_status = CiPoller.put_rerun_pending(ci_status, issue.id, lookup_opts)

    if CiPoller.landing_action(ci_status) == :pending do
      commit_sha = Map.get(ci_status, :commit_sha)
      Logger.info("Stopping landing run for #{issue_context(issue)}; waiting for CI on #{commit_sha}")
      send_merging_ci_wait(run_context.codex_update_recipient, issue, %{commit_sha: commit_sha, pr_url: pr_url})
      true
    else
      false
    end
  end

  defp send_merging_ci_wait(recipient, %Issue{id: issue_id}, wait) when is_pid(recipient) do
    send(recipient, {:merging_ci_wait, issue_id, wait})
    :ok
  end

  defp send_merging_ci_wait(_recipient, _issue, _wait), do: :ok

  defp audit_linear_state_transition(issue, refreshed_issue, run_id, opts) do
    issue
    |> AuditLog.record_linear_state_transition(refreshed_issue, run_id, audit_opts(opts))
    |> log_audit_error("record linear_state_change")
  end

  # The machine's active states, not the raw `tracker.active_states`: tickets are dispatched from
  # the phase states (`Code Review`, `QA`, `Rework`, the CI Fix lane) too, even though the config
  # lists only the base states.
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

  defp issue_context(%Issue{id: issue_id, identifier: identifier}) do
    "issue_id=#{issue_id} issue_identifier=#{identifier}"
  end

  defp log_audit_error(:ok, _action), do: :ok

  defp log_audit_error({:error, reason}, action) do
    Logger.warning("Audit log failed to #{action}: #{inspect(reason)}")
    :ok
  end
end
