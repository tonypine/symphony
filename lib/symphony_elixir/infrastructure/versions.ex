defmodule SymphonyElixir.Infrastructure.Versions do
  @moduledoc """
  The versions of a repository an environment can be taken to: the newest commits of its base branch as Symphony's clone has
  them, and the older ones that ran there. Each has its migrations, whether its images are published
  (`SymphonyElixir.Infrastructure.PublishedImages`), what it is here (`state`, `ran`, `latest`) and what can be done with it
  (`action`): a newer one is deployed, an older one that ran is rolled back to.

  A read fetches nothing: GitHub says when the base branch moved.
  """

  alias SymphonyElixir.Config
  alias SymphonyElixir.Infrastructure.{PublishedImages, RepositoryHistory}
  alias SymphonyElixir.RemoteRuns.RepoClone
  alias SymphonyElixir.RepoManifest

  @shown 20

  @typedoc "A version as the page lists it."
  @type version :: %{
          commit: String.t(),
          title: String.t(),
          committed_at: String.t(),
          migrations: [String.t()],
          images: String.t(),
          unpublished: [String.t()],
          ran: boolean(),
          latest: boolean(),
          state: String.t() | nil,
          action: String.t() | nil
        }

  @doc """
  The versions of the repository for the environment whose deploys are `deploys` and whose saved `revision` says which
  web apps are on, newest first; with what kept the images from being read. A version needs the images of what runs of
  it, a web app that is off needs none; one that ran here before is deployed again by its digests, and needs the tag of
  a service only when it ran without it (`unpublished` names those whose tag is not there).
  """
  @spec list(String.t(), [map()], map() | nil) :: %{problem: String.t() | nil, list: [version()]}
  def list(repository_id, deploys, revision \\ nil) do
    with {:ok, clone} <- RepoClone.path(repository_id),
         base = "origin/" <> Config.base_branch(repository_id),
         [latest | _older] = newest <- RepositoryHistory.commits(clone, ["-n", "#{@shown}", base]) do
      # The newest deploy of each commit: the one a rollback goes back to.
      ran = deploys |> Enum.filter(&(&1.state in ["live", "replaced"] and is_binary(&1.commit))) |> Enum.reverse() |> Enum.uniq_by(& &1.commit)
      commits = newest ++ older(clone, newest, ran)
      deploy_blocks = deploy_blocks(clone, base, commits)
      # What a version that ran here runs now without a digest of its own needs its tag.
      untagged = Map.new(ran, &{&1.commit, without_digest(&1, deploy_blocks[&1.commit], revision)})
      asked = for %{"commit" => sha} = one <- commits, untagged[sha] != [], do: wanted(one, deploy_blocks, revision, untagged)
      images = PublishedImages.read(asked)
      by_digest = for {sha, []} <- untagged, into: %{}, do: {sha, "published"}
      images = %{images | by_commit: Map.merge(images.by_commit, by_digest)}
      live = Enum.find(deploys, &(&1.state == "live"))
      at = %{clone: clone, live: live, live_place: place(commits, live), last: List.last(deploys), ran: MapSet.new(ran, & &1.commit), latest: latest["commit"]}
      migrations = migrations(clone, base, commits, deploy_blocks)
      numbered = Enum.with_index(commits)
      at = Map.put(at, :untagged, untagged)
      list = for {commit, place} <- numbered, do: version(commit, place, migrations, images.by_commit, at)
      %{problem: images.problem && "The images could not be read: #{images.problem}", list: list}
    else
      _unread -> %{problem: "Symphony has no clone of #{repository_id}.", list: []}
    end
  end

  # The ones that ran and are not among the newest: a commit the clone lost can't be gone back to.
  defp older(clone, newest, ran) do
    shown = MapSet.new(newest, & &1["commit"])
    for(%{commit: commit} <- ran, commit not in shown, %{} = version <- [RepositoryHistory.commit(clone, commit)], do: version) |> Enum.sort_by(& &1["committed_at"], :desc)
  end

  # The deploy block of each version, its manifest read once for all the commits that did not change it.
  defp deploy_blocks(clone, base, commits) do
    changed = RepositoryHistory.changing(clone, base, @shown, RepoManifest.manifest_path())

    {blocks, _next} =
      commits
      |> Enum.with_index()
      |> Enum.map_reduce(nil, fn {%{"commit" => commit}, place}, kept ->
        block = if kept == nil or place >= @shown, do: deploy_block(clone, commit), else: elem(kept, 0)
        {{commit, block}, if(commit in changed, do: nil, else: {block})}
      end)

    Map.new(blocks)
  end

  defp deploy_block(clone, commit) do
    case RepoManifest.read(clone, commit) do
      {:ok, %{deploy: deploy}} -> deploy
      _none -> nil
    end
  end

  # The images of what runs of the commit's deploy block with `revision`; of a version that ran here, those it ran
  # without.
  defp wanted(%{"commit" => commit, "committed_at" => at}, deploy_blocks, revision, untagged) do
    {deploy, only} = {deploy_blocks[commit], untagged[commit]}
    names = if(deploy, do: running(deploy, revision), else: []) |> Enum.filter(&(only == nil or &1 in only))
    %{commit: commit, committed_at: at, images: names |> Enum.map(&deploy.services[&1].image) |> Enum.uniq()}
  end

  # The services of `deploy` that run with `revision`: every one but a web app it has off.
  defp running(deploy, nil), do: Map.keys(deploy.services)
  defp running(deploy, revision), do: Map.keys(deploy.services) -- (deploy.public -- Map.keys(revision.services || %{}))

  # What would run of the version `ran` deployed and has no digest from it: a service switched on since.
  defp without_digest(_ran, nil, _revision), do: []
  defp without_digest(ran, deploy, revision), do: Enum.sort(running(deploy, revision) -- for(%{"service" => name} <- ran.plan["images"] || [], do: name))

  defp migrations(clone, base, commits, blocks) do
    globs = for {_commit, %{migrate: %{files: glob}}} when is_binary(glob) <- blocks, uniq: true, do: glob

    newest =
      for glob <- globs,
          added <- RepositoryHistory.added_files(clone, base, @shown, glob),
          into: %{},
          do: added

    older = for glob <- globs, %{"commit" => commit} <- Enum.drop(commits, @shown), {^commit, files} <- RepositoryHistory.added_files(clone, commit, 1, glob), into: %{}, do: {commit, files}
    Map.merge(older, newest)
  end

  defp version(%{"commit" => commit} = read, place, migrations, published, at) do
    images = published[commit]
    state = state(commit, at)
    ran? = commit in at.ran
    untagged = at.untagged[commit] || []

    %{
      commit: commit,
      title: read["title"],
      committed_at: read["committed_at"],
      migrations: migrations[commit] || [],
      images: images,
      unpublished: if(ran? and images == "none", do: untagged, else: []),
      ran: ran?,
      latest: commit == at.latest,
      state: state,
      action: if(images == "published" and state not in ["live", "deploying", "rolling_back"], do: action(place, ran?, at))
    }
  end

  # A move deploys the version that is live on another host: it is live all along.
  defp state(commit, %{live: %{commit: commit}, last: %{move_id: "" <> _move}}), do: "live"

  defp state(commit, %{live: live, last: last}) do
    case last do
      %{state: "running", commit: ^commit, plan: %{"kind" => "rollback"}} -> "rolling_back"
      %{state: "running", commit: ^commit} -> "deploying"
      %{state: "failed", commit: ^commit} when live == nil or live.commit != commit -> "failed"
      _other -> if(live && live.commit == commit, do: "live")
    end
  end

  defp action(_place, _ran?, %{live: live}) when live == nil or live.commit == nil, do: "deploy"
  defp action(place, _ran?, %{live_place: live_place}) when place < live_place, do: "deploy"
  defp action(_place, ran?, _at), do: if(ran?, do: "roll_back")

  # A live version the clone lost is older than all there is.
  defp place(_commits, nil), do: nil
  defp place(commits, %{commit: commit}), do: Enum.find_index(commits, &(&1["commit"] == commit)) || length(commits)

  @doc "The newest version of the repository, and how many of them came after the `live` one; nil for what is not known."
  @spec standing(String.t(), map() | nil) :: %{latest_commit: String.t() | nil, behind: non_neg_integer() | nil}
  def standing(repository_id, live) do
    with {:ok, clone} <- RepoClone.path(repository_id),
         base = "origin/" <> Config.base_branch(repository_id),
         %{"commit" => latest} <- RepositoryHistory.commit(clone, base) do
      %{latest_commit: latest, behind: live && live.commit && RepositoryHistory.count_between(clone, live.commit, base)}
    else
      _unread -> %{latest_commit: nil, behind: nil}
    end
  end
end
