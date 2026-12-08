defmodule SymphonyElixir.RemoteRuns.CloneFailures do
  @moduledoc """
  Why the last attempt to make a repository's clone failed (`SymphonyElixir.RemoteRuns.RepoClone`),
  by repo key, with the clone folder it was for: the attempt records it, the dispatch gate says it
  while the clone is missing, and the next attempt that finds or makes the clone erases it. A
  repository that leaves the settings has its entry erased by the next poll (`erase_unlisted/1`).

  Kept in an ETS table this server owns, so a reason that changes at every attempt costs one
  write. Kept in memory: after a restart, the gate says Symphony is cloning the repository until the
  first poll's attempt, which boot starts at once.
  """

  use GenServer

  @table __MODULE__

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts \\ []), do: GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, read_concurrency: true])
    {:ok, nil}
  end

  @doc "Records that the attempt to make `repo_key`'s clone at `clone` failed, saying `why`."
  @spec record(String.t(), Path.t(), String.t()) :: :ok
  def record(repo_key, clone, why) when is_binary(repo_key) and is_binary(clone) and is_binary(why) do
    true = :ets.insert(@table, {repo_key, clone, why})
    :ok
  end

  @doc "Erases `repo_key`'s failure: its clone is there."
  @spec erase(String.t()) :: :ok
  def erase(repo_key) when is_binary(repo_key) do
    true = :ets.delete(@table, repo_key)
    :ok
  end

  @doc "Why the last attempt to make `repo_key`'s clone at `clone` failed; nil when none did since."
  @spec get_reason(String.t(), Path.t()) :: String.t() | nil
  def get_reason(repo_key, clone) when is_binary(repo_key) and is_binary(clone) do
    case :ets.lookup(@table, repo_key) do
      [{^repo_key, ^clone, why}] -> why
      _none -> nil
    end
  end

  @doc "Erases the failure of every repository not among `repo_keys`, the ones the settings name."
  @spec erase_unlisted([String.t()]) :: :ok
  def erase_unlisted(repo_keys) when is_list(repo_keys) do
    listed = MapSet.new(repo_keys)
    for {repo_key, _clone, _why} <- :ets.tab2list(@table), not MapSet.member?(listed, repo_key), do: :ets.delete(@table, repo_key)
    :ok
  end
end
