defmodule SymphonyElixir.AgentTools.TicketRepo do
  @moduledoc """
  The repository a tool acting for a run works in, resolved through the run's ticket in Symphony's
  record: run, then ticket, then repo (TP-1708). A pull request's run (`SymphonyElixir.PrRun`) has no
  ticket: its repository is part of its identity, `pr:<repo>:<number>`, and is still checked as
  configured.

  A tool session holds the run's identity, its ticket's issue id, and nothing about the repository.
  The ticket's record (`SymphonyElixir.RunStore.ticket_repo_key/1`) names the repository the ticket
  belongs to, and the repository's configuration (`SymphonyElixir.Config.repo/1`) must know it. A
  repo key carried on the ticket copy in the session, or in its options, is never read, and there is
  no default repository: a ticket whose record names no repository, or one that is not configured,
  is an error the tool logs and returns to the agent.
  """

  require Logger

  alias SymphonyElixir.{Config, PrRun, RunStore}
  alias SymphonyElixir.Config.SystemSchema
  alias SymphonyElixir.Repo.Status

  @type error ::
          :missing_issue_id
          | {:ticket_has_no_repo, String.t()}
          | {:repo_not_configured, String.t()}

  @type ticket :: %{issue_id: String.t(), repo_key: String.t()}

  @type attributes :: %{String.t() => String.t() | nil | %{String.t() => String.t()}}

  @doc """
  The run's ticket, as `%{issue_id, repo_key}`: its issue id from the session `context` (`issue_id`,
  else its issue's `id`) and the repository its record belongs to. Logs and returns the error when
  the session names no ticket, its record names no repository, or that repository is not configured;
  `log: false` returns it without logging.
  """
  @spec ticket(map(), keyword()) :: {:ok, ticket()} | {:error, error()}
  def ticket(context, opts \\ []) when is_map(context) do
    with {:ok, issue_id, repo} <- lookup(context, opts), do: {:ok, %{issue_id: issue_id, repo_key: repo.name}}
  end

  @doc """
  The attributes of the repository the run's ticket belongs to, read through `ticket/2`'s lookup:
  its `key`, its `github_repository` (`owner/repo`, nil when it has none), its `base_branch` and its
  `workflow`, the `WORKFLOW.md` Symphony reads for it (`file`, `source` `ref` or `local`, and
  `read_from`: the remote base branch for `ref`, the file's path for `local`). The `ticket_repo` tool
  returns them and an implementation or rework run's prompt carries them
  (`SymphonyElixir.PromptBuilder`).
  """
  @spec attributes(map(), keyword()) :: {:ok, attributes()} | {:error, error()}
  def attributes(context, opts \\ []) when is_map(context) do
    with {:ok, _issue_id, repo} <- lookup(context, opts) do
      base_branch = Config.base_branch(repo.name)

      {:ok,
       %{
         "key" => repo.name,
         "github_repository" => Status.github_repo(repo),
         "base_branch" => base_branch,
         "workflow" => %{
           "file" => repo.workflow,
           "source" => repo.workflow_source,
           "read_from" => if(repo.workflow_source == "local", do: SystemSchema.repo_workflow_path(repo), else: "origin/" <> base_branch)
         }
       }}
    end
  end

  defp lookup(context, opts) do
    with {:ok, issue_id} <- issue_id(context),
         {:ok, repo_key} <- record_repo(issue_id),
         {:ok, repo} <- configured(repo_key) do
      {:ok, issue_id, repo}
    else
      {:error, reason} = error ->
        if Keyword.get(opts, :log, true),
          do: Logger.error("Agent tool could not resolve the repository of its ticket issue_id=#{inspect(issue_id_or_nil(context))}: #{inspect(reason)}")

        error
    end
  end

  @doc "The repository the run's ticket belongs to (`ticket/1`)."
  @spec resolve(map()) :: {:ok, String.t()} | {:error, error()}
  def resolve(context) do
    with {:ok, %{repo_key: repo_key}} <- ticket(context), do: {:ok, repo_key}
  end

  @doc "The repository the run's ticket belongs to, or nil when `resolve/1` fails (and logs why)."
  @spec repo_key(map()) :: String.t() | nil
  def repo_key(context) do
    case resolve(context) do
      {:ok, repo_key} -> repo_key
      {:error, _reason} -> nil
    end
  end

  @doc "The run's identity: the issue id of its ticket, from the session `context`."
  @spec issue_id(map()) :: {:ok, String.t()} | {:error, :missing_issue_id}
  def issue_id(context) when is_map(context) do
    issue = Map.get(context, :issue) || %{}

    case present(Map.get(context, :issue_id)) || present(issue_field(issue, :id)) do
      nil -> {:error, :missing_issue_id}
      issue_id -> {:ok, issue_id}
    end
  end

  # A pull request's run has no ticket: its repository is part of the run's own identity
  # (`SymphonyElixir.PrRun.issue_id/2`), still checked as configured. Every other run goes through its
  # ticket's record.
  defp record_repo("pr:" <> _rest = issue_id) do
    case PrRun.repo_key_of(issue_id) do
      {:ok, repo_key} -> {:ok, repo_key}
      :error -> {:error, {:ticket_has_no_repo, issue_id}}
    end
  end

  defp record_repo(issue_id) do
    case RunStore.ticket_repo_key(issue_id) do
      nil -> {:error, {:ticket_has_no_repo, issue_id}}
      repo_key -> {:ok, repo_key}
    end
  end

  defp configured(repo_key) do
    case Config.repo(repo_key) do
      {:ok, repo} -> {:ok, repo}
      {:error, _reason} -> {:error, {:repo_not_configured, repo_key}}
    end
  end

  defp issue_id_or_nil(context) do
    case issue_id(context) do
      {:ok, issue_id} -> issue_id
      {:error, _reason} -> nil
    end
  end

  defp issue_field(issue, key) when is_map(issue), do: Map.get(issue, key) || Map.get(issue, Atom.to_string(key))
  defp issue_field(_issue, _key), do: nil

  defp present(value) when is_binary(value) and value != "", do: value
  defp present(_value), do: nil
end
