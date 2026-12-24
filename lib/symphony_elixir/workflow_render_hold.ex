defmodule SymphonyElixir.WorkflowRenderHold do
  @moduledoc """
  Holds a ticket whose repository's `WORKFLOW.md` does not render on the running build (SY-25): it
  names a variable, a filter or a playbook partial Symphony does not know.

  A `WORKFLOW.md` that does not render never replaces one that does (`SymphonyElixir.WorkflowSource`),
  but one that rendered can stop to when Symphony is updated and a name is gone. Trying again cannot
  change that, and it is the repository's fault, not the ticket's. So the run exits as
  `{:workflow_unrenderable, fault}` (`SymphonyElixir.FirstTurnPrompt`) and the orchestrator holds the
  ticket (`hold/3`): an `:environment` reason on its pause, set by the rule "WORKFLOW.md hold", with
  no retry, no count toward the dispatch-loop guard and nothing asked of a person: it is not
  releasable, so the Inbox never lists it.

  The reason waits on the rendering that failed (`current_rendering/1`): the repository's workflow as
  runs read it, on the running build. It is released once either is another, never on a timer:

    * `release_repo/1` when the repository's workflow snapshot changed
      (`SymphonyElixir.WorkflowSource.refresh/2`, as when a push to the base branch lands);
    * `resolve/2` in the orchestrator's cycle, whose first one at startup finds an updated build;
    * `hold/3` itself, when the workflow changed while the run was failing.

  Clearing the pause asks for a dispatch cycle, so the ticket runs at once.
  """

  require Logger

  alias SymphonyElixir.{BuildInfo, Config, Pauses, RunStore, TicketState}
  alias SymphonyElixir.Linear.Issue

  @setter %{kind: :rule, name: "WORKFLOW.md hold"}
  @condition_prefix "workflow_render:"
  # The longest line a pause's reason may have (`SymphonyElixir.Pauses`).
  @max_text 300

  @typedoc "Why a prompt did not render: what the workflow names that Symphony does not know, and the rendering that failed (`current_rendering/1`)."
  @type fault :: %{required(:error) => String.t(), optional(:rendering) => String.t() | nil}

  @doc """
  What a prompt of `repo_key` renders from now: a digest of its workflow, as runs read it, and the
  running build. A build from a checkout has no sha, so each start of it counts as another build. Nil
  when the workflow can't be read.
  """
  @spec current_rendering(String.t() | nil) :: String.t() | nil
  def current_rendering(repo_key) when is_binary(repo_key) do
    case Config.workflow_for_repo(repo_key) do
      {:ok, workflow} ->
        build = BuildInfo.current().sha || "checkout-#{System.pid()}"
        :sha256 |> :crypto.hash(:erlang.term_to_binary({workflow, build}, [:deterministic])) |> Base.encode16(case: :lower) |> binary_part(0, 16)

      {:error, _reason} ->
        nil
    end
  end

  def current_rendering(_repo_key), do: nil

  @doc """
  Holds `repo_key`'s ticket `issue` until its workflow or the running build is another than the one
  `fault` failed on. `:ok` when the reason was written; one that is already out of date (a fix landed
  while the run was failing) is released at once.
  """
  @spec hold(String.t() | nil, Issue.t() | map(), fault()) :: :ok | {:error, term()}
  def hold(repo_key, %{id: issue_id} = issue, %{error: error} = fault) when is_binary(repo_key) and is_binary(issue_id) do
    with rendering when is_binary(rendering) <- Map.get(fault, :rendering) || current_rendering(repo_key),
         {:ok, _pause} <- Pauses.set({:ticket, repo_key, issue_id}, reason(repo_key, error, rendering), set_by: @setter) do
      Logger.warning("Holding for the repository's WORKFLOW.md: issue_id=#{issue_id} issue_identifier=#{Map.get(issue, :identifier)} repo=#{repo_key} error=#{error}")
      release_outdated(repo_key, issue_id)
    else
      nil -> {:error, :workflow_unreadable}
      {:error, _reason} = refused -> refused
    end
  end

  def hold(_repo_key, _issue, _fault), do: {:error, :no_ticket}

  defp reason(repo_key, error, rendering) do
    text = "The WORKFLOW.md of #{repo_key} can't be rendered: #{error}"
    %{kind: :environment, waits_on: %{condition: @condition_prefix <> rendering}, text: String.slice(text, 0, @max_text)}
  end

  @doc "Whether a pause reason is one this hold set."
  @spec reason?(Pauses.reason() | term()) :: boolean()
  def reason?(%{kind: :environment, waits_on: %{condition: @condition_prefix <> _rendering}}), do: true
  def reason?(_reason), do: false

  @doc "Releases each of `issues` (the tickets of `repo_key` dispatch would take) held on another rendering than the current one."
  @spec resolve([Issue.t()], String.t() | nil) :: :ok
  def resolve(issues, repo_key) do
    for %Issue{id: issue_id} = issue when is_binary(issue_id) <- issues,
        ticket_repo_key = issue.repo_key || repo_key,
        do: release_outdated(ticket_repo_key, issue_id)

    :ok
  end

  @doc "`repo_key`'s workflow changed: releases every ticket of the repository held on another rendering than the current one."
  @spec release_repo(String.t()) :: :ok
  def release_repo(repo_key) when is_binary(repo_key) do
    case RunStore.list_ticket_states(repo_key) do
      records when is_list(records) ->
        for record <- records, Enum.any?(TicketState.pause_reasons(record), &reason?/1), do: release_outdated(repo_key, record.issue_id)
        :ok

      {:error, reason} ->
        Logger.warning("Could not read the tickets held for the WORKFLOW.md of repo=#{repo_key}: #{inspect(reason)}; the next dispatch cycle releases them")
    end
  end

  defp release_outdated(repo_key, issue_id) do
    ticket = {:ticket, repo_key, issue_id}

    with {:ok, %{reasons: reasons}} <- Pauses.get(ticket),
         [_ | _] = held <- Enum.filter(reasons, &reason?/1),
         rendering when is_binary(rendering) <- current_rendering(repo_key),
         outdated? = &(reason?(&1) and &1.waits_on.condition != @condition_prefix <> rendering),
         true <- Enum.any?(held, outdated?),
         {:ok, _pause} <- Pauses.clear_reasons(ticket, outdated?, by: @setter) do
      Logger.info("Released from the WORKFLOW.md hold: issue_id=#{issue_id} repo=#{repo_key}")
    end

    :ok
  end
end
