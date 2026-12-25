defmodule SymphonyElixir.AgentTools.Linear.CommentRegistry do
  @moduledoc false

  # Per-run state for the scoped Linear tools: the comment ids this run created (so it may only
  # edit its own comments), the sub-issues it created by identifier (so a later sub-issue may be
  # blocked by an earlier one) and by parent and title (so a looping run can't file one twice), the
  # documents it created (so it may edit them before Linear lists their attachments, and stays
  # under the cap), whether it opened a PR, the heads its push and PR tool calls handed off, and
  # whether it asked a person for a decision, and the keys of the calls a remote run made.

  # A session that lasts the run keeps it in a process (`start_link/1`). A remote run has no such
  # session: each of its tool calls is forwarded on its own
  # (`SymphonyElixir.RemoteRuns.ForwardedTools`), so its registry is kept with the run in the run
  # store, by run id (`for_run/1`), where every step of the run finds it, before and after a pause,
  # and where the run's end is decided from it. Both are used through the same functions.

  use Agent

  alias SymphonyElixir.RunStore

  # How many of a remote run's calls are remembered: a call is sent again within minutes of its first time.
  @calls_kept 50

  @typedoc "A run's registry: the process of a session that lasts the run, or the stored one of a remote run."
  @type t :: pid() | {:run, String.t()}

  defguardp is_registry(registry)
            when is_pid(registry) or (is_tuple(registry) and tuple_size(registry) == 2 and elem(registry, 0) == :run)

  @spec start_link(keyword()) :: Agent.on_start()
  def start_link(opts \\ []) do
    {seed_ids, agent_opts} = Keyword.pop(opts, :seed_ids, [])
    comments = seed_ids |> Enum.filter(&is_binary/1) |> MapSet.new()

    Agent.start_link(fn -> %{new_state() | comments: comments} end, agent_opts)
  end

  @doc "The registry of remote run `run_id`, kept in the run store; none for a run with no id."
  @spec for_run(String.t() | nil) :: t() | nil
  def for_run(run_id) when is_binary(run_id), do: {:run, run_id}
  def for_run(_run_id), do: nil

  @doc "Forgets the stored registry of remote run `run_id` (`for_run/1`) once the run's end is decided."
  @spec forget_run(String.t()) :: :ok
  def forget_run(run_id) when is_binary(run_id) do
    _deleted = RunStore.delete_run_registry(run_id)
    :ok
  end

  @spec record(t() | nil, String.t()) :: :ok
  def record(registry, comment_id) when is_registry(registry) and is_binary(comment_id) do
    update(registry, fn state -> %{state | comments: MapSet.put(state.comments, comment_id)} end)
  end

  def record(_registry, _comment_id), do: :ok

  @spec owned?(t() | nil, String.t()) :: boolean()
  def owned?(registry, comment_id) when is_registry(registry) and is_binary(comment_id) do
    get(registry, &MapSet.member?(&1.comments, comment_id))
  end

  def owned?(_registry, _comment_id), do: false

  @spec remove(t() | nil, String.t()) :: :ok
  def remove(registry, comment_id) when is_registry(registry) and is_binary(comment_id) do
    update(registry, fn state -> %{state | comments: MapSet.delete(state.comments, comment_id)} end)
  end

  def remove(_registry, _comment_id), do: :ok

  @doc """
  Refuses a sub-issue whose title matches, ignoring case and spacing, one this run already filed
  under `parent_id`, naming the earlier one. Without a registry the run has nothing to check
  against, so creation is refused.
  """
  @spec check_subissue_title(t() | nil, String.t(), String.t()) :: :ok | {:error, term()}
  def check_subissue_title(registry, parent_id, title) when is_registry(registry) and is_binary(parent_id) and is_binary(title) do
    case get(registry, &Map.get(&1.subissue_titles, {parent_id, title_key(title)})) do
      nil -> :ok
      identifier -> {:error, {:duplicate_subissue, identifier}}
    end
  end

  def check_subissue_title(_registry, _parent_id, _title), do: {:error, :subissue_registry_unavailable}

  @doc "Records a sub-issue this run created under `parent_id`, by identifier and by title."
  @spec record_subissue(t(), String.t(), String.t(), String.t(), String.t()) :: :ok
  def record_subissue(registry, parent_id, title, identifier, issue_id)
      when is_registry(registry) and is_binary(parent_id) and is_binary(title) and is_binary(identifier) and
             is_binary(issue_id) do
    update(registry, fn state ->
      %{
        state
        | created_subissues: Map.put(state.created_subissues, identifier, issue_id),
          subissue_titles: Map.put(state.subissue_titles, {parent_id, title_key(title)}, identifier)
      }
    end)
  end

  @doc "The sub-issues this run created, as a map of identifier to issue id."
  @spec created_subissues(t()) :: %{String.t() => String.t()}
  def created_subissues(registry) when is_registry(registry), do: get(registry, & &1.created_subissues)

  @doc """
  Atomically claims one of the run's `cap` project-update slots, refusing without a registry like
  `check_subissue_title/3`.
  """
  @spec reserve_project_update(t() | nil, pos_integer()) :: :ok | {:error, term()}
  def reserve_project_update(registry, cap) when is_registry(registry) and is_integer(cap),
    do: reserve(registry, :project_updates, cap, :project_update_cap_reached)

  def reserve_project_update(_registry, _cap), do: {:error, :project_update_registry_unavailable}

  @doc "Gives back a slot claimed by `reserve_project_update/2` when the post did not go through."
  @spec release_project_update(t()) :: :ok
  def release_project_update(registry) when is_registry(registry), do: release(registry, :project_updates)

  @doc """
  Atomically claims one of the run's `cap` document slots, refusing without a registry like
  `check_subissue_title/3`.
  """
  @spec reserve_document(t() | nil, pos_integer()) :: :ok | {:error, term()}
  def reserve_document(registry, cap) when is_registry(registry) and is_integer(cap),
    do: reserve(registry, :documents, cap, :document_cap_reached)

  def reserve_document(_registry, _cap), do: {:error, :document_registry_unavailable}

  @doc "Gives back a slot claimed by `reserve_document/2` when no document was created."
  @spec release_document(t()) :: :ok
  def release_document(registry) when is_registry(registry), do: release(registry, :documents)

  @doc "Records a document this run created, by id."
  @spec record_document(t(), String.t()) :: :ok
  def record_document(registry, document_id) when is_registry(registry) and is_binary(document_id) do
    update(registry, fn state -> %{state | created_documents: MapSet.put(state.created_documents, document_id)} end)
  end

  @doc "The ids of the documents this run created; none without a registry."
  @spec document_ids(t() | nil) :: [String.t()]
  def document_ids(registry) when is_registry(registry), do: get(registry, &MapSet.to_list(&1.created_documents))
  def document_ids(_registry), do: []

  @doc """
  Atomically claims one of the run's `cap` human-action request slots, refusing without a registry
  like `check_subissue_title/3`.
  """
  @spec reserve_human_action(t() | nil, pos_integer()) :: :ok | {:error, term()}
  def reserve_human_action(registry, cap) when is_registry(registry) and is_integer(cap),
    do: reserve(registry, :human_actions, cap, :human_action_cap_reached)

  def reserve_human_action(_registry, _cap), do: {:error, :human_action_registry_unavailable}

  @doc "Gives back a slot claimed by `reserve_human_action/2` when no request was posted."
  @spec release_human_action(t()) :: :ok
  def release_human_action(registry) when is_registry(registry), do: release(registry, :human_actions)

  @doc "Records that the run's issue has an open human-action request, posted now or earlier."
  @spec record_human_action_request(t()) :: :ok
  def record_human_action_request(registry) when is_registry(registry), do: update(registry, &Map.put(&1, :human_action_requested, true))

  @doc "True once `record_human_action_request/1` ran for this run."
  @spec human_action_requested?(t() | nil) :: boolean()
  def human_action_requested?(registry) when is_registry(registry), do: get(registry, & &1.human_action_requested)
  def human_action_requested?(_registry), do: false

  @doc "Records that the run opened a pull request."
  @spec record_pull_request(t() | nil) :: :ok
  def record_pull_request(registry) when is_registry(registry), do: update(registry, &Map.put(&1, :pull_request_created, true))
  def record_pull_request(_registry), do: :ok

  @doc "True once `record_pull_request/1` ran for this run."
  @spec pull_request_created?(t() | nil) :: boolean()
  def pull_request_created?(registry) when is_registry(registry), do: get(registry, & &1.pull_request_created)
  def pull_request_created?(_registry), do: false

  @doc """
  Records that a push or PR tool call of this run handed off `head`. A head the tool could not read
  (`nil`) counts for any head, as the ledger's handoff signal does.
  """
  @spec record_handoff(t() | nil, String.t() | nil) :: :ok
  def record_handoff(registry, head) when is_registry(registry),
    do: update(registry, &Map.update!(&1, :handed_off_heads, fn heads -> MapSet.put(heads, head || :any) end))

  def record_handoff(_registry, _head), do: :ok

  @doc "True once `record_handoff/2` ran for `head`, or for a head the tool could not read."
  @spec handed_off?(t() | nil, String.t() | nil) :: boolean()
  def handed_off?(registry, head) when is_registry(registry) do
    heads = get(registry, & &1.handed_off_heads)
    MapSet.member?(heads, :any) or (is_binary(head) and MapSet.member?(heads, head))
  end

  def handed_off?(_registry, _head), do: false

  @doc """
  Claims the forwarded call `key` of a remote run (`SymphonyElixir.RemoteRuns.ForwardedTools`) before
  it runs: `:new`, or, for a key claimed before, `{:made, result}` with what `keep_call_result/3` kept
  of it, nil when nothing was; `{:error, reason}` when a run's registry could not be written, so
  nothing is claimed. The last #{@calls_kept} keys are kept.
  """
  @spec claim_call(t(), String.t()) :: :new | {:made, map() | nil} | {:error, term()}
  def claim_call(registry, key) when is_registry(registry) and is_binary(key) do
    get_and_update(registry, fn state ->
      calls = Map.get(state, :calls, [])

      case List.keyfind(calls, key, 0) do
        {^key, result} -> {{:made, result}, state}
        nil -> {:new, Map.put(state, :calls, Enum.take([{key, nil} | calls], @calls_kept))}
      end
    end)
  end

  @doc "Keeps the `result` of the claimed call `key` (`claim_call/2`), answered to the same call sent again."
  @spec keep_call_result(t(), String.t(), map()) :: :ok
  def keep_call_result(registry, key, result) when is_registry(registry) and is_binary(key) and is_map(result),
    do: update(registry, fn state -> Map.update!(state, :calls, &List.keyreplace(&1, key, 0, {key, result})) end)

  defp reserve(registry, counter, cap, cap_error) do
    get_and_update(registry, fn state ->
      count = Map.get(state, counter, 0)

      if count < cap,
        do: {:ok, Map.put(state, counter, count + 1)},
        else: {{:error, {cap_error, cap}}, state}
    end)
  end

  defp title_key(title), do: title |> String.split() |> Enum.join(" ") |> String.downcase()

  defp release(registry, counter) do
    update(registry, fn state -> Map.update!(state, counter, &(&1 - 1)) end)
  end

  defp new_state do
    %{
      comments: MapSet.new(),
      created_subissues: %{},
      subissue_titles: %{},
      project_updates: 0,
      documents: 0,
      created_documents: MapSet.new(),
      pull_request_created: false,
      handed_off_heads: MapSet.new(),
      human_action_requested: false,
      calls: []
    }
  end

  defp get(pid, fun) when is_pid(pid), do: Agent.get(pid, fun)

  # A store that cannot be read answers as a registry with nothing in it: the tool refuses.
  defp get({:run, run_id}, fun) do
    case RunStore.get_run_registry(run_id) do
      %{} = state -> fun.(state)
      _none -> fun.(new_state())
    end
  end

  defp update(registry, fun) do
    _reply = get_and_update(registry, &{:ok, fun.(&1)})
    :ok
  end

  defp get_and_update(pid, fun) when is_pid(pid), do: Agent.get_and_update(pid, fun)
  defp get_and_update({:run, run_id}, fun), do: RunStore.update_run_registry(run_id, &fun.(&1 || new_state()))
end
