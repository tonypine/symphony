defmodule SymphonyElixir.WorkspaceRemoval do
  @moduledoc """
  The one place that decides whether a ticket's workspace is removed. Removing a workspace is an
  allow list, not a deny list: a workspace is removed only for one of the reasons below, and in
  every other case it stays as it is, uncommitted changes included.

    * `:terminal` - the ticket ended: it reached one of the workflow's terminal states (Done,
      Canceled and their configured synonyms).
    * `:restart` - a person asked for it: Start over removes the workspace so the ticket starts
      again from its base branch.
    * `:age_gc` - the age collector found a workspace older than `workspaces.cleanup.max_age_days`
      whose ticket has ended or no longer exists (`removable_ticket?/2`).
    * `:orphan` - the startup sweep found a workspace no tracked ticket names, whose ticket has
      ended or no longer exists, and `workspaces.cleanup.orphan_action` is `delete` or `trash`.

  A person's Stop, a run displaced by a Start, a run that times out, fails, is refused or is
  interrupted by an app update, and a pull request closed while its ticket is still open name no
  reason here, so they keep the workspace, and the ticket's next run continues in it.

  A ticket's remote runs keep its workspace in a sandbox on each host it ran on (`SymphonyElixir.RemoteRuns`).
  `SymphonyElixir.RemoteRuns.SandboxRemoval` alone decides when one of them goes: the ticket's end (`:terminal`)
  is handed to it, and it takes them only from a ticket whose record holds a terminal state; Start over (`:restart`)
  has it remove the ticket's sandbox from every host
  (`SymphonyElixir.RemoteRuns.Dispatcher.remove_sandbox/1`), with the saved work Symphony keeps for the ticket. The age
  collector's and the startup sweep's folders are the Mac's alone.

  Every remover asks `check/1` first: `remove/3` (the orchestrator's removals, queued with
  `SymphonyElixir.WorkspaceCleanup`), `remove_now/3` (Start over), `remove_path/4` (the PR review
  poller) and the age collector and startup sweep in `SymphonyElixir.Workspace`. A reason outside the
  list is refused: nothing is removed and nothing is recorded.
  """

  require Logger

  alias SymphonyElixir.{Config, TicketRecord, Workspace, WorkspaceCleanup, WorkspaceRebuild}
  alias SymphonyElixir.RemoteRuns.{Dispatcher, SandboxRemoval}

  @reasons [:terminal, :restart, :age_gc, :orphan]
  # The reasons that end a ticket's sandbox on a host as well as its folder on the Mac.
  @sandbox_reasons [:terminal, :restart]

  @typedoc "A reason the allow list holds."
  @type reason :: :terminal | :restart | :age_gc | :orphan

  @typedoc "What Symphony knows of a workspace's ticket: `:unknown` when it could not be read."
  @type ticket_status :: :ended | :missing | :open | :unknown

  @doc "The reasons a workspace may be removed for."
  @spec reasons() :: [reason()]
  def reasons, do: @reasons

  @doc """
  `:ok` when `reason` is on the allow list, `{:error, {:removal_not_allowed, reason}}` for anything
  else (a former `:stop`, a boolean, `nil`).
  """
  @spec check(term()) :: :ok | {:error, {:removal_not_allowed, term()}}
  def check(reason) when reason in @reasons, do: :ok
  def check(reason), do: {:error, {:removal_not_allowed, reason}}

  @doc """
  Queues the removal of the issue's workspaces on `worker_host` (every host when `nil`) for
  `reason`, and records it on the ticket as a `workspace.removed` event. The removal runs the repo's
  `before_remove` hook, which closes the pull request only for `:terminal`. A reason outside the list
  is refused: nothing is queued and nothing is recorded.
  """
  @spec remove(map(), Workspace.worker_host(), term(), GenServer.server()) :: :ok | {:error, {:removal_not_allowed, term()}}
  def remove(%{identifier: identifier} = issue, worker_host, reason, server \\ WorkspaceCleanup) when is_binary(identifier) do
    with :ok <- refuse_unless_allowed(check(reason), issue) do
      WorkspaceRebuild.record_removal(Map.get(issue, :repo_key), Map.get(issue, :id), reason)

      with {:error, why} <- remove_sandbox(issue, reason) do
        Logger.warning("Couldn't remove the sandbox of #{issue.identifier} from its host: #{inspect(why)}")
      end

      WorkspaceCleanup.remove(Map.put(issue, :remove_reason, reason), worker_host, server)
    end
  end

  @doc """
  Removes the issue's workspaces at once for `reason`, with `workspace` (`SymphonyElixir.Workspace`
  by default) reporting a removal that failed. Start over waits on it, so its move is not made when
  the folder, or the ticket's sandbox on a host, could not be removed.
  """
  @spec remove_now(map(), term(), module()) :: :ok | {:error, term()}
  def remove_now(%{identifier: identifier} = issue, reason, workspace \\ Workspace) when is_binary(identifier) do
    with :ok <- refuse_unless_allowed(check(reason), issue),
         :ok <- workspace.remove_issue_workspaces_checked(issue) do
      remove_sandbox(issue, reason)
    end
  end

  defp remove_sandbox(%{id: issue_id, repo_key: repo_key}, :terminal) when is_binary(issue_id) and is_binary(repo_key),
    do: SandboxRemoval.after_ticket_ended(repo_key, issue_id)

  defp remove_sandbox(%{id: issue_id, repo_key: repo_key}, :restart) when is_binary(issue_id) and is_binary(repo_key),
    do: Dispatcher.remove_sandbox(%{repo_key: repo_key, issue_id: issue_id})

  # A ticket that names no id or repository can't be placed, so no sandbox is looked for; say so, as
  # a sandbox left on a host would otherwise go unnoticed.
  defp remove_sandbox(issue, reason) when reason in @sandbox_reasons do
    Logger.warning(
      "Sandbox removal skipped issue_id=#{inspect(Map.get(issue, :id))} issue_identifier=#{issue.identifier} repo_key=#{inspect(Map.get(issue, :repo_key))}: the ticket names no id or repository"
    )

    :ok
  end

  defp remove_sandbox(_issue, _reason), do: :ok

  @doc """
  Removes the workspace at `path` for `reason`, with `workspace` (`SymphonyElixir.Workspace` by
  default), and returns what its `remove/2` returns; a reason outside the list is refused.
  """
  @spec remove_path(Path.t(), Workspace.worker_host(), term(), module()) ::
          {:ok, [String.t()]} | {:error, term(), String.t()} | {:error, {:removal_not_allowed, term()}}
  def remove_path(path, worker_host, reason, workspace \\ Workspace) do
    with :ok <- refuse_unless_allowed(check(reason), %{identifier: Path.basename(to_string(path))}) do
      workspace.remove(path, worker_host)
    end
  end

  @doc """
  What Symphony's record says of the ticket a workspace folder is named after
  (`SymphonyElixir.TicketRecord`): `:ended` in a terminal phase, `:missing` when Symphony has no
  record of it, `:open` in any other phase, and `:unknown` when the record could not be read.

  Options: `:store` (the run store the record is read from, `SymphonyElixir.RunStore` by default)
  and `:terminal_states` (the workflow's by default).
  """
  @spec ticket_status(String.t(), keyword()) :: ticket_status()
  def ticket_status(identifier, opts \\ []) when is_binary(identifier) do
    case TicketRecord.fetch(identifier, Keyword.take(opts, [:store])) do
      {:ok, %{state: state}} -> if ended_state?(state, terminal_states(opts)), do: :ended, else: :open
      {:error, reason} -> if TicketRecord.not_found?(reason), do: :missing, else: :unknown
    end
  rescue
    error ->
      Logger.warning("Couldn't read the ticket of workspace #{identifier}: #{Exception.message(error)}; keeping the workspace")
      :unknown
  end

  @doc """
  True when the ticket a workspace is named after has ended or no longer exists: the only tickets
  whose workspaces the age collector and the startup sweep may remove. An open ticket keeps its
  workspace however old it is, and so does one whose state could not be read.
  """
  @spec removable_ticket?(String.t(), keyword()) :: boolean()
  def removable_ticket?(identifier, opts \\ []), do: ticket_status(identifier, opts) in [:ended, :missing]

  @doc "True when `state` is one of `terminal_states`, compared trimmed and case-insensitively."
  @spec ended_state?(term(), [String.t()]) :: boolean()
  def ended_state?(state, terminal_states) when is_binary(state), do: normalize(state) in Enum.map(terminal_states, &normalize/1)
  def ended_state?(_state, _terminal_states), do: false

  defp terminal_states(opts), do: Keyword.get_lazy(opts, :terminal_states, fn -> Config.settings!().tracker.terminal_states end)

  defp normalize(state), do: state |> to_string() |> String.trim() |> String.downcase()

  defp refuse_unless_allowed(:ok, _issue), do: :ok

  defp refuse_unless_allowed({:error, {:removal_not_allowed, reason}} = refused, issue) do
    Logger.warning("Refused to remove the workspace of #{Map.get(issue, :identifier)}: #{inspect(reason)} is not a removal reason; keeping it")
    refused
  end
end
