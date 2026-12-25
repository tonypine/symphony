defmodule SymphonyElixir.DependencyGate do
  @moduledoc """
  Pre-PR dependency audit gate shared by the Codex and Claude (MCP) agent paths.

  Both paths must block `github_create_pull_request` (and the equivalent
  `gh pr create` shell approval) when the dependency audit reports a hold or
  fails. The gate also pauses the Linear issue in its phase on a Needs Decision
  hold (`pause/4`) and emits an operator-visible notification so dependency
  holds are surfaced before any PR is opened.
  """

  require Logger

  alias SymphonyElixir.AgentTools.{FailureAnswer, TicketRepo}
  alias SymphonyElixir.{Config, DecisionRequest, DependencyAudit, ErrorSentence, Notifications, TicketRecord}
  alias SymphonyElixir.HumanActions.PlainWords
  alias SymphonyElixir.TicketSignals

  @type gate :: %{
          workspace: Path.t(),
          issue: term() | nil,
          settings: term() | nil,
          repo_key: String.t() | nil,
          repo_error: TicketRepo.error() | nil,
          audit_module: module(),
          base_ref: String.t() | nil,
          command_runner: term() | nil
        }

  @type evaluation ::
          :allow
          | {:hold, [map()], map()}
          | {:audit_error, term(), map()}
          | {:refused, TicketRepo.error(), map()}

  @doc """
  Build a gate map from the standard agent options keyword list.

  Defaults `:audit_module` to `SymphonyElixir.DependencyAudit` so callers don't
  have to know the production module. The gate's repository is the one the ticket's record belongs
  to (`SymphonyElixir.AgentTools.TicketRepo`), never a repo key handed over in `opts` or carried on
  the issue copy. A ticket whose record names no configured repository keeps the resolver's error
  (`repo_error`), and the gate refuses the pull request with it.
  """
  @spec build(Path.t(), term() | nil, term() | nil, keyword()) :: gate()
  def build(workspace, issue, settings, opts \\ []) do
    {repo_key, repo_error} = ticket_repo(issue)

    %{
      workspace: workspace,
      issue: issue,
      settings: settings,
      repo_key: repo_key,
      repo_error: repo_error,
      audit_module: Keyword.get(opts, :dependency_audit_module) || DependencyAudit,
      base_ref: Keyword.get(opts, :dependency_audit_base_ref),
      command_runner: Keyword.get(opts, :dependency_audit_command_runner)
    }
  end

  defp ticket_repo(nil), do: {nil, nil}

  defp ticket_repo(issue) do
    case TicketRepo.resolve(%{issue: issue}) do
      {:ok, repo_key} -> {repo_key, nil}
      {:error, reason} -> {nil, reason}
    end
  end

  @doc """
  Evaluate a tool name against the gate without performing any side effects.

  Returns `:allow` for non-PR-create tools, when the gate is missing, or when
  the audit reports no holds. Returns `{:hold, items, failure}` or
  `{:audit_error, reason, failure}` otherwise. Callers are responsible for
  wiring side effects with `react_to_hold/2` and `react_to_audit_error/2`.
  A ticket whose repository could not be resolved returns `{:refused, reason, failure}`: the
  pull request is not opened, and nothing is held or audited.
  """
  @spec evaluate_pr_create_tool(term(), gate() | nil) :: evaluation()
  def evaluate_pr_create_tool(_tool, nil), do: :allow

  def evaluate_pr_create_tool(tool, %{} = gate) do
    if github_create_pull_request_tool?(tool), do: evaluate_resolved(gate), else: :allow
  end

  defp evaluate_resolved(%{repo_error: reason}) when not is_nil(reason), do: refuse(reason)
  defp evaluate_resolved(gate), do: evaluate_audit(gate)

  defp refuse(reason) do
    {:refused, reason,
     failure_response(
       "ticket_repo_unresolved",
       "Pull request creation is refused because the ticket's record names no configured repository.",
       %{"reason" => FailureAnswer.words(reason)}
     )}
  end

  @doc """
  Evaluates `tool` against `gate` (`evaluate_pr_create_tool/2`) and carries out what a block needs:
  a hold pauses the ticket (`react_to_hold/2`); a failed audit is logged with `source`, the path
  the call came by, and pauses the ticket (`react_to_audit_error/2`); a refusal does nothing more.
  `:allow`, or the failure response the caller returns as the tool's result.
  """
  @spec enforce_pr_create(term(), gate() | nil, String.t()) :: :allow | {:blocked, map()}
  def enforce_pr_create(tool, gate, source) do
    case evaluate_pr_create_tool(tool, gate) do
      :allow ->
        :allow

      {:hold, items, failure} ->
        react_to_hold(gate, items)
        {:blocked, failure}

      {:refused, _reason, failure} ->
        {:blocked, failure}

      {:audit_error, reason, failure} ->
        Logger.error("Dependency audit failed during #{source} github_create_pull_request: #{inspect(reason)}")
        react_to_audit_error(gate, reason)
        {:blocked, failure}
    end
  end

  @doc """
  Returns true for the dynamic-tool name used by the GitHub PR-create tool.
  """
  @spec github_create_pull_request_tool?(term()) :: boolean()
  def github_create_pull_request_tool?(tool)
      when tool in ["github_create_pull_request", "github.create_pull_request"],
      do: true

  def github_create_pull_request_tool?(_tool), do: false

  @doc """
  Run the dependency audit configured by the gate.
  """
  @spec audit(gate()) :: {:ok, []} | {:hold, [map()]} | {:error, term()}
  def audit(%{workspace: workspace, audit_module: audit_module} = gate)
      when is_binary(workspace) and is_atom(audit_module) do
    audit_opts =
      [repo_key: gate.repo_key, settings: gate.settings]
      |> maybe_put_option(:base_ref, gate.base_ref)
      |> maybe_put_option(:command_runner, gate.command_runner)

    audit_module.audit(workspace, audit_opts)
  end

  def audit(_gate), do: {:ok, []}

  @doc """
  Returns true when a local workspace no longer exists on disk.

  A workspace removed by cleanup has nothing left to audit, so callers treat it
  as a clean audit rather than a hold. Remote workspaces are never reported
  missing because the audit cannot see them from this host.
  """
  @spec workspace_missing?(term(), String.t() | nil) :: boolean()
  def workspace_missing?(workspace, nil) when is_binary(workspace), do: not File.dir?(workspace)
  def workspace_missing?(_workspace, _worker_host), do: false

  @doc """
  Returns true when the issue's record in Symphony (`SymphonyElixir.TicketRecord`) is in a terminal
  phase.

  Used before any dependency hold moves state, so an issue that already reached
  a terminal state (for example `Done` after its PR merged) is never reopened.
  A ticket with no record, or a store that can't be read, reports false so a hold still applies
  when the state is unknown. `opts[:store]` is the store the record is read from.
  """
  @spec issue_terminal?(term(), keyword()) :: boolean()
  def issue_terminal?(issue, opts \\ []) do
    with %{id: issue_id} when is_binary(issue_id) <- issue,
         {:ok, %{state: state}} when is_binary(state) <- TicketRecord.fetch(issue_id, opts) do
      terminal_state?(state)
    else
      _other -> false
    end
  end

  @doc """
  Pause the gated issue on a Needs Decision hold and emit the
  `dependency_pending_approval` notification with the audit items as metadata.
  """
  @spec react_to_hold(gate(), [map()]) :: :ok
  def react_to_hold(gate, items) do
    hold_issue(gate, {:hold, items})
    emit_hold_event(gate, items)
    :ok
  end

  @doc """
  Pause the gated issue on a Needs Decision hold and emit the
  `dependency_pending_approval` notification with the audit error inspected.
  """
  @spec react_to_audit_error(gate(), term()) :: :ok
  def react_to_audit_error(gate, error) do
    hold_issue(gate, {:error, error})
    emit_audit_failure_event(gate, error)
    :ok
  end

  @doc """
  Pauses `issue` in its phase on a Needs Decision hold for what the dependency audit found: the
  changes it holds for approval (`{:hold, items}`) or the failure that kept it from running
  (`{:error, reason}`). The `## Decision needed:` comment asks whether to allow the changes or drop
  them; the answer ends the question and the ticket continues in place
  (`SymphonyElixir.Questions`). `repo_key` names the repo the question is recorded under when
  the issue carries none; `opts` go to `DecisionRequest.ask/4` (`:tracker`, `:store`).
  """
  @spec pause(map(), {:hold, [map()]} | {:error, term()}, String.t() | nil, keyword()) :: :ok | {:error, term()}
  def pause(issue, finding, repo_key, opts \\ []) do
    opts = if is_binary(repo_key), do: Keyword.put(opts, :repo_key, repo_key), else: opts
    DecisionRequest.ask(issue, decision_request(issue, finding), opts)
  end

  defp decision_request(issue, finding) do
    label = Map.get(issue, :identifier) || Map.get(issue, :id)

    %{
      title: "Approve the dependency changes on #{label}",
      question: "#{label} adds or changes outside packages that Symphony's package check keeps out until a person approves them. How should it continue?",
      why: finding_why(finding),
      if_unanswered: "#{label} stays where it is and its pull request is not opened.",
      options: [
        %{
          label: "Allow them",
          effect: "you add these package sources to the repository's allowed list in Symphony's settings; the ticket continues and its next run opens the pull request",
          recommended: false
        },
        %{label: "Drop them", effect: "the ticket continues and its next run removes the package changes before it opens the pull request", recommended: true}
      ],
      recommendation_reason: "The ticket can usually do without a new package, and nothing new enters the code without a review."
    }
  end

  # The package names and reasons come from the audit, so their code is said in plain words.
  defp finding_why({:hold, items}) do
    changes = Enum.map_join(items, ", ", &PlainWords.scrub("#{Map.get(&1, :package)} (#{Map.get(&1, :reason)})"))
    "The package check keeps the pull request closed until a person approves these changes: #{changes}."
  end

  defp finding_why({:error, _reason}), do: "The package check could not run, so the pull request waits until a person decides."

  @doc """
  Build the structured failure response that mirrors `Codex.DynamicTool`
  failures so MCP and Codex paths render identically.
  """
  @spec failure_response(String.t(), String.t(), map()) :: map()
  def failure_response(code, message, details) do
    output =
      %{"error" => Map.merge(%{"code" => code, "message" => message}, details)}
      |> Jason.encode!(pretty: true)

    %{
      "success" => false,
      "output" => output,
      "contentItems" => [
        %{
          "type" => "inputText",
          "text" => output
        }
      ]
    }
  end

  defp evaluate_audit(gate) do
    case audit(gate) do
      {:ok, []} ->
        :allow

      {:hold, items} ->
        {:hold, items,
         failure_response(
           "dependency_source_requires_approval",
           "Pull request creation is blocked because dependency changes require approval.",
           %{"dependency_changes" => items}
         )}

      {:error, reason} ->
        {:audit_error, reason,
         failure_response(
           "dependency_audit_failed",
           "Pull request creation is blocked because dependency audit failed.",
           %{"reason" => FailureAnswer.words(reason)}
         )}
    end
  end

  defp maybe_put_option(opts, _key, nil), do: opts
  defp maybe_put_option(opts, key, value), do: Keyword.put(opts, key, value)

  defp hold_issue(%{issue: %{id: issue_id} = issue} = gate, finding) when is_binary(issue_id) do
    if issue_terminal?(issue) do
      Logger.info("Skipping dependency hold for terminal issue issue_id=#{issue_id}")
    else
      pause_issue(issue, finding, Map.get(gate, :repo_key))
    end
  end

  defp hold_issue(_gate, _finding), do: :ok

  defp pause_issue(%{id: issue_id} = issue, finding, repo_key) do
    case pause(issue, finding, repo_key) do
      :ok ->
        record_hold_signal(issue_id, repo_key)
        :ok

      {:error, reason} ->
        Logger.warning("Failed to hold dependency issue issue_id=#{issue_id} on a Needs Decision hold: #{inspect(reason)}")
        :ok
    end
  end

  # Best-effort recording of the dependency hold into the ticket's signals ledger (inert; a store
  # failure never changes the hold). Runs only after the hold is set.
  defp record_hold_signal(issue_id, repo_key) do
    TicketSignals.record(repo_key, issue_id, "decision requested", %{
      question: true,
      reason: "dependency_source_requires_approval"
    })
  end

  defp terminal_state?(state) do
    normalized_state = normalize_state(state)

    Enum.any?(Config.settings!().tracker.terminal_states, &(normalize_state(&1) == normalized_state))
  end

  defp normalize_state(state), do: state |> String.trim() |> String.downcase()

  defp emit_hold_event(%{issue: issue} = gate, items) do
    Notifications.emit_issue_event(
      :dependency_pending_approval,
      issue,
      %{
        repo_key: gate.repo_key,
        state: issue_state(issue),
        reason: "dependency_source_requires_approval",
        metadata: DependencyAudit.approval_metadata(items)
      }
    )
  end

  # The hold pauses the issue in place, so the event names the state it stays in (none without an
  # issue).
  defp issue_state(%{state: state}), do: state
  defp issue_state(_issue), do: nil

  defp emit_audit_failure_event(%{issue: issue} = gate, error) do
    Notifications.emit_issue_event(
      :dependency_pending_approval,
      issue,
      %{
        repo_key: gate.repo_key,
        state: issue_state(issue),
        reason: "dependency_audit_failed",
        metadata: %{audit_error: ErrorSentence.describe_failure("The dependency audit failed.", error)}
      }
    )
  end
end
