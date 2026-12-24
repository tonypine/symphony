defmodule SymphonyElixir.FirstTurnPrompt do
  @moduledoc """
  The prompt a run's first agent turn opens with: the workflow's instructions rendered for the ticket
  (`SymphonyElixir.PromptBuilder.build_prompt/2`) with what is pending on it (the PR's review comments,
  its red CI, its merge conflict, the open pull requests that touch the same files), its store record
  and the decisions recorded on it.

  One builder for every run that has one: a run on this Mac sends it as its first turn
  (`SymphonyElixir.AgentRunner`), and a run on a host carries it in its spec
  (`SymphonyElixir.RemoteRuns.HostRun`), whose runner opens its first turn with it.

  Instructions that fail to render while the running build is behind its base branch on the files
  the rendering must agree with were written for the build that has them: the caller exits as
  `{:instructions_behind, behind}`, which the orchestrator holds for the update instead of retrying
  (`SymphonyElixir.InstructionsHold`). On a current build, or when the compare fails, the fault is the
  repository's `WORKFLOW.md`'s: the caller exits as `{:workflow_unrenderable, fault}`, which names
  what is unknown, and the orchestrator holds the ticket until the workflow or the build changes
  (`SymphonyElixir.WorkflowRenderHold`). Any other error is raised, and stays the run's failure.
  `opts[:instructions_check]` replaces `InstructionsHold.check/1`.
  """

  require Logger

  alias SymphonyElixir.{Decisions, InstructionsHold, PromptBuilder, PrReviewPoller, PrWatch, RunStore}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.WorkflowRenderHold

  # Fallback when settings are unavailable; the effective value comes from
  # `agent.codex_stdio_prompt_soft_limit` (see Config.Schema.Execution).
  @codex_stdio_prompt_soft_limit_fallback 65_536

  @doc """
  The first-turn prompt of `issue`'s run. `opts` are `SymphonyElixir.PromptBuilder.build_prompt/2`'s;
  what is pending on the ticket is read from Symphony's stores unless `opts` already hold it
  (`put_prompt_context/2`, and `open_pr_overlap`). A codex run whose prompt is over
  `execution.codex_stdio_prompt_soft_limit` gets the compact one (`PromptBuilder.build_compact_prompt/2`).
  """
  @spec build(map(), keyword()) :: String.t()
  def build(issue, opts) do
    prompt_opts = opts |> put_prompt_context(issue) |> put_open_pr_overlap(issue)

    # Read before the prompt renders: a workflow that changes meanwhile releases the hold it leaves.
    rendering = WorkflowRenderHold.current_rendering(Keyword.get(opts, :repo_key))

    issue
    |> render_prompt(prompt_opts, rendering)
    |> compact_codex_prompt(issue, prompt_opts)
  end

  @doc """
  `opts` with what the first-turn prompt renders of the ticket, read once: its pending review
  comments (`reviewer_comments`), red CI (`ci_failure`), merge conflict (`pr_conflict`), store record
  (`ticket_state`) and decisions (`decisions`). A key `opts` already hold is kept, so a run that read
  them when it started renders every prompt from the same reading.
  """
  @spec put_prompt_context(keyword(), map()) :: keyword()
  def put_prompt_context(opts, issue) when is_list(opts) do
    opts
    |> Keyword.put_new_lazy(:reviewer_comments, fn -> pending_reviewer_comments(issue, opts) end)
    |> Keyword.put_new_lazy(:ci_failure, fn -> pending_ci_failure(issue, opts) end)
    |> Keyword.put_new_lazy(:pr_conflict, fn -> pending_pr_conflict(issue, opts) end)
    |> Keyword.put_new_lazy(:ticket_state, fn -> pending_ticket_state(issue) end)
    |> Keyword.put_new_lazy(:decisions, fn -> Decisions.stored(issue, repo_key: Keyword.get(opts, :repo_key)) end)
  end

  defp render_prompt(issue, opts, rendering) do
    PromptBuilder.build_prompt(issue, opts)
  rescue
    error ->
      case PromptBuilder.render_faults(error) do
        [] -> reraise error, __STACKTRACE__
        faults -> exit(unrendered(issue, opts, rendering, error, faults))
      end
  end

  defp unrendered(issue, opts, rendering, error, faults) do
    check = Keyword.get(opts, :instructions_check, &InstructionsHold.check/1)

    case check.(Keyword.get(opts, :repo_key)) do
      {:ok, %{commit: _commit} = behind} ->
        message = Exception.message(error)
        Logger.warning("Instructions did not render on a build behind main for #{issue_context(issue)}: #{message}")
        {:instructions_behind, Map.put(behind, :error, String.slice(message, 0, 500))}

      _current_or_unknown ->
        message = faults |> Enum.join("; ") |> String.slice(0, 500)
        Logger.warning("The repository's WORKFLOW.md did not render for #{issue_context(issue)}: #{message}")
        {:workflow_unrenderable, %{error: message, rendering: rendering}}
    end
  end

  defp compact_codex_prompt(prompt, issue, opts) when is_binary(prompt) do
    limit = codex_stdio_prompt_soft_limit(opts)

    if codex_harness?(opts) and byte_size(prompt) > limit do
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

  defp codex_harness?(opts) do
    case Keyword.get(opts, :settings) do
      %{execution: %{harness: harness}} -> harness in ["codex", :codex]
      _settings -> false
    end
  end

  defp put_open_pr_overlap(opts, %Issue{id: issue_id} = issue) when is_binary(issue_id) do
    Keyword.put_new_lazy(opts, :open_pr_overlap, fn -> PrWatch.open_pr_overlap(issue_id, lookup_opts(issue, opts)) end)
  end

  defp put_open_pr_overlap(opts, _issue), do: opts

  defp pending_reviewer_comments(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id),
    do: PrReviewPoller.pending_reviewer_comments(issue_id, lookup_opts(issue, opts))

  defp pending_reviewer_comments(_issue, _opts), do: []

  defp pending_ci_failure(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id), do: PrWatch.pending_ci_failure(issue_id, lookup_opts(issue, opts))
  defp pending_ci_failure(_issue, _opts), do: nil

  defp pending_pr_conflict(%Issue{id: issue_id} = issue, opts) when is_binary(issue_id), do: PrWatch.pending_pr_conflict(issue_id, lookup_opts(issue, opts))
  defp pending_pr_conflict(_issue, _opts), do: nil

  defp pending_ticket_state(%Issue{id: issue_id}) when is_binary(issue_id), do: RunStore.get_ticket_state(issue_id)
  defp pending_ticket_state(_issue), do: nil

  defp lookup_opts(_issue, opts) do
    case Keyword.get(opts, :repo_key) do
      repo_key when is_binary(repo_key) and repo_key != "" -> [repo_key: repo_key]
      _repo_key -> []
    end
  end

  defp issue_identifier(issue), do: Map.get(issue, :identifier) || "unknown"

  defp issue_context(issue), do: "issue_id=#{Map.get(issue, :id)} issue_identifier=#{Map.get(issue, :identifier)}"
end
