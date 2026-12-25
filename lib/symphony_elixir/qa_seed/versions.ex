defmodule SymphonyElixir.QaSeed.Versions do
  @moduledoc """
  The versions of the repository a QA server starts with (`versions` in the seed, `SymphonyElixir.QaSeed`), oldest first, so
  its Releases page shows a version in each state from what Symphony keeps, as it does on a person's own server.

  Each is a commit of the clone the repository's settings name (`workspaces.repo`), made here: the first holds the files of
  the seed's `repository/` folder, its `.symphony/manifest.yml` among them, and each one those it `adds`, empty. A version has a
  `name` the seed's other rows call its commit by (`{version:<name>}`), a `title`, how long ago it was merged (`minutes_ago`),
  whether its images are `published`, and GitHub's workflow `runs` on it, whose `minutes_ago` holds when each started and finished.

  Nobody is asked for any of it. The images published here are all the ones there are (`SymphonyElixir.Infrastructure.Registry`,
  `published`), GitHub was asked about every version's runs already, the clone's origin takes no connection, and the QA server's
  `gh` is a stand-in that lists no run and answers a rerun (`scripts/qa-server-gh.sh`).
  """

  alias SymphonyElixir.{Config, RepoManifest, Workspace}
  alias SymphonyElixir.Infrastructure.{RepositoryHistory, RepositoryVersions, Store, WorkflowRun}
  alias SymphonyElixir.RemoteRuns.RepoClone

  @github "https://github.com/symphony-qa/seed"

  @doc """
  Makes the clone with the `versions` of the seed in `dir` when it is not there, and states their images. Answers the commit of
  each by its name, and the rows of their workflow runs as `SymphonyElixir.Infrastructure.Seed.write/2` takes them.
  """
  @spec write(Path.t(), String.t(), [map()], DateTime.t()) ::
          {:ok, %{commits: %{String.t() => String.t()}, workflow_runs: [map()]}} | {:error, term()}
  def write(_dir, _repo_key, [], _now), do: {:ok, %{commits: %{}, workflow_runs: []}}

  def write(dir, repo_key, versions, now) do
    with {:ok, clone} <- clone(dir, repo_key, versions, now) do
      made = RepositoryHistory.commits(clone, ["origin/" <> Config.base_branch(repo_key)])
      by_title = Map.new(made, &{&1["title"], &1["commit"]})
      commits = Map.new(versions, &{&1["name"], Map.fetch!(by_title, &1["title"])})
      state_images(clone, for(%{"published" => true, "name" => name} <- versions, do: commits[name]))
      RepositoryVersions.read(clone, repo_key, Map.values(commits))
      :ok = put_runs_read(repo_key, Map.values(commits), now)

      runs =
        for %{"name" => name} = version <- versions,
            run <- version["runs"] || [],
            do: workflow_run(run, repo_key, commits[name], now)

      {:ok, %{commits: commits, workflow_runs: runs}}
    end
  end

  defp put_runs_read(repo_key, commits, now) do
    {:ok, :ok, []} = Store.write(fn -> {:ok, Enum.each(commits, &RepositoryVersions.put_runs_read(repo_key, &1, now)), []} end)
    :ok
  end

  @doc "`rows` with the commit of a version in place of each `{version:<name>}`."
  @spec name_commits(term(), %{String.t() => String.t()}) :: term()
  def name_commits(rows, commits) when is_map(rows), do: Map.new(rows, fn {key, value} -> {key, name_commits(value, commits)} end)
  def name_commits(rows, commits) when is_list(rows), do: Enum.map(rows, &name_commits(&1, commits))
  def name_commits("{version:" <> name, commits), do: Map.fetch!(commits, String.trim_trailing(name, "}"))
  def name_commits(value, _commits), do: value

  defp clone(dir, repo_key, versions, now) do
    case RepoClone.path(repo_key) do
      {:ok, clone} -> {:ok, clone}
      {:error, {:clone_missing, folder, _why}} -> make(folder, dir, Config.base_branch(repo_key), versions, now)
      {:error, :no_clone} -> {:error, {:versions, "the repository's settings name no clone to make them in"}}
    end
  end

  defp make(folder, dir, base, versions, now) do
    File.mkdir_p!(folder)
    File.cp_r!(Path.join(dir, "repository"), folder)
    git!(folder, ["init", "--quiet", "--initial-branch", base])
    git!(folder, ["remote", "add", "origin", @github])
    git!(folder, ["config", "protocol.allow", "never"])
    Enum.each(versions, &commit!(folder, &1, now))
    git!(folder, ["update-ref", "refs/remotes/origin/" <> base, "HEAD"])
    {:ok, folder}
  end

  defp commit!(folder, version, now) do
    for file <- version["adds"] || [] do
      File.mkdir_p!(Path.dirname(Path.join(folder, file)))
      File.write!(Path.join(folder, file), "")
    end

    at = minutes_before(now, version["minutes_ago"])
    who = for role <- ~w(AUTHOR COMMITTER), {field, value} <- [{"NAME", "Symphony QA"}, {"EMAIL", "qa@symphony-qa.dev"}, {"DATE", at}], do: {"GIT_#{role}_#{field}", value}
    git!(folder, ["add", "--all"])
    git!(folder, ["-c", "commit.gpgsign=false", "commit", "--quiet", "--no-verify", "--allow-empty", "--message", version["title"]], env: who)
  end

  defp git!(folder, arguments, opts \\ []) do
    {_said, 0} = Workspace.safe_git(["-C", folder | arguments], [stderr_to_stdout: true] ++ opts)
  end

  defp state_images(clone, published) do
    images =
      for commit <- published,
          {:ok, %{deploy: %{services: services}}} <- [RepoManifest.read(clone, commit)],
          {_name, service} <- services,
          do: {service.image, commit}

    Application.put_env(:symphony_elixir, :image_registry, published: images)
  end

  defp workflow_run(run, repo_key, commit, now) do
    times = Map.new(run["minutes_ago"], fn {field, minutes} -> {field, minutes_before(now, minutes)} end)

    run
    |> Map.merge(times)
    |> Map.merge(%{
      "id" => "#{WorkflowRun.prefix()}_#{repo_key}_#{run["run_id"]}",
      "repository_id" => repo_key,
      "commit" => commit,
      "run_attempt" => 1,
      "url" => "#{@github}/actions/runs/#{run["run_id"]}",
      "state" => if(times["finished_at"], do: "completed", else: "running"),
      "end_heard_at" => times["finished_at"],
      "checked_at" => DateTime.to_iso8601(now)
    })
  end

  defp minutes_before(now, minutes), do: now |> DateTime.add(-minutes * 60) |> DateTime.truncate(:second) |> DateTime.to_iso8601()
end
