defmodule SymphonyElixir.Infrastructure.RepositoryVersions do
  @moduledoc """
  What each version of a repository says of itself (`SymphonyElixir.Infrastructure.RepositoryVersion`), read from Symphony's
  clone the first time it is asked for and kept: a list of versions is then read from the store, not with several git commands
  for each. A manifest this Symphony refuses is not kept, as a later one may read it.
  """

  alias SymphonyElixir.Infrastructure.{Entity, RepositoryHistory, RepositoryVersion, Store}
  alias SymphonyElixir.RepoManifest

  @readers 8

  @doc "The versions `commits` of `repository_id`, by commit; those not kept yet are read from `clone`."
  @spec read(Path.t(), String.t(), [String.t()]) :: %{String.t() => Entity.record()}
  def read(clone, repository_id, commits) do
    kept = Store.read(fn -> for commit <- commits, %{} = version <- [Store.get(RepositoryVersion, id(repository_id, commit))], into: %{}, do: {commit, version} end)

    learned =
      commits
      |> Enum.reject(&is_map_key(kept, &1))
      |> Task.async_stream(&{&1, learn(clone, repository_id, &1)}, max_concurrency: @readers, timeout: :infinity)
      |> Map.new(fn {:ok, read} -> read end)

    Map.merge(kept, learned)
  end

  defp learn(clone, repository_id, commit) do
    {deploy, keep?} =
      case RepoManifest.read(clone, commit) do
        {:ok, %{deploy: deploy}} -> {deploy, true}
        {:error, :no_manifest} -> {nil, true}
        {:error, _refused_or_unread} -> {nil, false}
      end

    now = DateTime.utc_now()

    version =
      Entity.new(
        RepositoryVersion,
        %{
          id: id(repository_id, commit),
          repository_id: repository_id,
          commit: commit,
          services: deploy && Map.new(deploy.services, fn {name, service} -> {name, service.image} end),
          public: if(deploy, do: deploy.public, else: []),
          workflow: deploy && deploy.workflow,
          migrations: migrations(clone, commit, deploy)
        },
        now
      )

    if keep?, do: keep(version), else: version
  end

  # Two looks may learn it at once: the first one's stays.
  defp keep(version) do
    {:ok, kept, []} = Store.write(fn -> {:ok, Store.get(RepositoryVersion, version.id) || insert(version), []} end)
    kept
  end

  defp insert(version) do
    :ok = Store.insert(RepositoryVersion, version)
    version
  end

  defp migrations(clone, commit, %{migrate: %{files: glob}}) when is_binary(glob), do: RepositoryHistory.added_files(clone, commit, 1, glob)[commit] || []
  defp migrations(_clone, _commit, _deploy), do: []

  @doc "The workflow file that builds the images of `commit`, as its manifest names it; nil when it names none, or the version is not kept."
  @spec workflow(String.t(), String.t()) :: String.t() | nil
  def workflow(repository_id, commit), do: Store.read(fn -> (Store.get(RepositoryVersion, id(repository_id, commit)) || %{})[:workflow] end)

  @doc "GitHub said which workflows ran on `commit`. Runs inside a transaction; a version not kept is left alone."
  @spec put_runs_read(String.t(), String.t(), DateTime.t()) :: :ok
  def put_runs_read(repository_id, commit, now) do
    _updated = Store.update(RepositoryVersion, id(repository_id, commit), %{runs_read_at: DateTime.to_iso8601(now)}, now)
    :ok
  end

  @doc "When GitHub was asked last which workflows ran on `commit`, nil when it never was. Runs inside a transaction."
  @spec runs_read_at(String.t(), String.t()) :: String.t() | nil
  def runs_read_at(repository_id, commit), do: (Store.get(RepositoryVersion, id(repository_id, commit)) || %{})[:runs_read_at]

  defp id(repository_id, commit), do: "#{RepositoryVersion.prefix()}_#{repository_id}_#{commit}"
end
