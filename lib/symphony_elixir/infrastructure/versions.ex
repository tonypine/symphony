defmodule SymphonyElixir.Infrastructure.Versions do
  @moduledoc """
  The versions of a repository an environment can be taken to: the newest commits of its base branch as Symphony's clone has
  them, and the older ones that ran there. Each has its migrations, whether its images are published
  (`SymphonyElixir.Infrastructure.PublishedImages`), what it is here (`state`, `ran`, `latest`), its `status` in one word, the
  workflow run that status is about (`build`) and what can be done with it: `action`, where a newer one is deployed and an
  older one that ran is rolled back to, and `rerun`, whether what failed on it can be run again.

  The `status` is what a version is here while it is the live one or on its way (`live`, `deploying`, `rolling_back`), and
  `deploy_failed` when its last deploy failed; else what is known of its images and builds (`SymphonyElixir.Infrastructure.VersionStatus`).

  A read fetches nothing and waits for nobody: GitHub says when the base branch moved and how a build went, and what a
  commit says of itself is kept (`SymphonyElixir.Infrastructure.RepositoryVersions`).
  """

  alias SymphonyElixir.Config
  alias SymphonyElixir.Infrastructure.{PublishedImages, RepositoryHistory, RepositoryVersions}
  alias SymphonyElixir.Infrastructure.{VersionBuilds, VersionStatus}
  alias SymphonyElixir.RemoteRuns.RepoClone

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
          status: String.t(),
          build: VersionStatus.build() | nil,
          rerun: boolean(),
          action: String.t() | nil
        }

  @doc """
  The versions of the repository for the environment whose deploys are `deploys` and whose saved `revision` says which
  web apps are on, newest first; with what kept the images or the builds from being read. A version needs the images of what runs of
  it, a web app that is off needs none; one that ran here before is deployed again by its digests, and needs the tag of
  a service only when it ran without it (`unpublished` names those whose tag is not there). With `again?: true` GitHub is asked
  anew about every version without its images.
  """
  @spec list(String.t(), [map()], map() | nil, keyword()) :: %{problem: String.t() | nil, list: [version()]}
  def list(repository_id, deploys, revision \\ nil, opts \\ []) do
    with {:ok, clone} <- RepoClone.path(repository_id),
         [latest | _older] = newest <- newest(clone, repository_id) do
      # The newest deploy of each commit: the one a rollback goes back to.
      ran = deploys |> Enum.filter(&(&1.state in ["live", "replaced"] and is_binary(&1.commit))) |> Enum.reverse() |> Enum.uniq_by(& &1.commit)
      commits = newest ++ older(clone, newest, ran)
      facts = RepositoryVersions.read(clone, repository_id, Enum.map(commits, & &1["commit"]))
      # What a version that ran here runs now without a digest of its own needs its tag.
      untagged = Map.new(ran, &{&1.commit, without_digest(&1, facts[&1.commit], revision)})
      runs = VersionBuilds.by_commit(repository_id)

      asked =
        for %{"commit" => commit, "committed_at" => at} <- commits, untagged[commit] != [] do
          %{
            commit: commit,
            committed_at: at,
            images: images(facts[commit], revision, untagged[commit]),
            built_at: (runs[commit] || []) |> VersionStatus.builders(facts[commit].workflow) |> VersionStatus.ended_at()
          }
        end

      images = PublishedImages.read(asked)
      by_digest = for {commit, []} <- untagged, into: %{}, do: {commit, "published"}
      published = Map.merge(images.by_commit, by_digest)
      unbuilt = for %{commit: commit} = version <- asked, facts[commit].services != nil, published[commit] == "none", do: Map.take(version, [:commit, :committed_at])
      # Nobody is asked about a build while every version has its images.
      builds_problem = if unbuilt != [], do: VersionBuilds.ask(repository_id, unbuilt, opts[:again?] == true)
      live = Enum.find(deploys, &(&1.state == "live"))

      at = %{
        live: live,
        live_place: place(commits, live),
        last: List.last(deploys),
        ran: MapSet.new(ran, & &1.commit),
        latest: latest["commit"],
        untagged: untagged,
        facts: facts,
        runs: runs,
        published: published,
        checked_at: images.checked_at,
        unanswered?: images.problem != nil or builds_problem != nil
      }

      list = for {commit, place} <- Enum.with_index(commits), do: version(commit, place, at)
      %{problem: problem(images.problem, builds_problem), list: list}
    else
      _unread -> %{problem: "Symphony has no clone of #{repository_id}.", list: []}
    end
  end

  defp problem(nil, nil), do: nil
  defp problem(nil, builds), do: "The builds could not be read: #{builds}"
  defp problem(images, _builds), do: "The images could not be read: #{images}"

  defp newest(clone, repository_id), do: RepositoryHistory.commits(clone, ["-n", "#{@shown}", "origin/" <> Config.base_branch(repository_id)])

  # The ones that ran and are not among the newest: a commit the clone lost can't be gone back to.
  defp older(clone, newest, ran) do
    shown = MapSet.new(newest, & &1["commit"])
    older = for %{commit: commit} <- ran, commit not in shown, do: commit
    clone |> RepositoryHistory.commits_of(older) |> Enum.sort_by(& &1["committed_at"], :desc)
  end

  # The images of what runs of a version with `revision`; of one that ran here, those of the services it ran without.
  defp images(facts, revision, only), do: for(name <- running(facts, revision), only == nil or name in only, uniq: true, do: facts.services[name])

  # The services of a version that run with `revision`: every one but a web app it has off.
  defp running(%{services: nil}, _revision), do: []
  defp running(%{services: services}, nil), do: Map.keys(services)
  defp running(%{services: services, public: public}, revision), do: Map.keys(services) -- (public -- Map.keys(revision.services || %{}))

  # What would run of the version `ran` deployed and has no digest from it: a service switched on since.
  defp without_digest(_ran, nil, _revision), do: []
  defp without_digest(ran, facts, revision), do: Enum.sort(running(facts, revision) -- for(%{"service" => name} <- ran.plan["images"] || [], do: name))

  defp version(%{"commit" => commit} = read, place, at) do
    images = at.published[commit]
    state = state(commit, at)
    ran? = commit in at.ran
    {status, build} = status(state, commit, at)

    %{
      commit: commit,
      title: read["title"],
      committed_at: read["committed_at"],
      migrations: at.facts[commit].migrations,
      images: images,
      unpublished: if(ran? and images == "none", do: at.untagged[commit] || [], else: []),
      ran: ran?,
      latest: commit == at.latest,
      state: state,
      status: status,
      build: build,
      rerun: status in ["build_failed", "build_cancelled"],
      action: if(images == "published" and state not in ["live", "deploying", "rolling_back"], do: action(place, ran?, at))
    }
  end

  defp status(state, _commit, _at) when state in ["live", "deploying", "rolling_back"], do: {state, nil}

  defp status(state, commit, at) do
    runs = at.runs[commit] || []
    facts = at.facts[commit]

    decided =
      VersionStatus.decide(%{
        deploys?: facts.services != nil,
        images: at.published[commit],
        images_checked_at: at.checked_at[commit],
        runs: runs,
        runs_read?: facts.runs_read_at != nil,
        workflow: facts.workflow,
        unanswered?: at.unanswered?
      })

    if state == "failed" and at.published[commit] == "published", do: {"deploy_failed", nil}, else: decided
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

  @doc """
  The newest version of the repository, how many of them came after the `live` one, and the newest that can be deployed
  (`deployable_commit`) of the versions `list/4` gave: at least as new as the live one, with its images published. Nil for what is
  not known, or is none.
  """
  @spec standing(String.t(), map() | nil, [version()]) :: %{
          latest_commit: String.t() | nil,
          deployable_commit: String.t() | nil,
          behind: non_neg_integer() | nil
        }
  def standing(repository_id, live, versions) do
    with [%{commit: latest} | _older] <- versions, {:ok, clone} <- RepoClone.path(repository_id) do
      deployable = Enum.find(versions, &(&1.action == "deploy" or &1.state == "live"))
      behind = live && live.commit && RepositoryHistory.count_between(clone, live.commit, "origin/" <> Config.base_branch(repository_id))
      %{latest_commit: latest, deployable_commit: deployable && deployable.commit, behind: behind}
    else
      _unread -> %{latest_commit: nil, deployable_commit: nil, behind: nil}
    end
  end

  @doc """
  The newest version of the repository `clone` is of that a deploy with `revision` can take an environment to, no older than the
  `live` one: the registry is asked now for what is not known to be there. Nil when there is none, or the registry gives no answer.
  """
  @spec newest_deployable(Path.t(), String.t(), map() | nil, map() | nil) :: String.t() | nil
  def newest_deployable(clone, repository_id, revision, live) do
    commits = for %{"commit" => commit} <- newest(clone, repository_id) || [], do: commit
    facts = RepositoryVersions.read(clone, repository_id, commits)
    place = live && Enum.find_index(commits, &(&1 == live.commit))
    candidates = for commit <- if(place, do: Enum.take(commits, place + 1), else: commits), facts[commit].services != nil, do: commit

    Enum.reduce_while(candidates, nil, fn commit, nil ->
      case PublishedImages.published_now?(commit, images(facts[commit], revision, nil)) do
        true -> {:halt, commit}
        false -> {:cont, nil}
        {:error, _no_answer} -> {:halt, nil}
      end
    end)
  end
end
