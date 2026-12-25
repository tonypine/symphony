defmodule SymphonyElixir.GitHubRunners.Jobs do
  @moduledoc """
  The GitHub jobs that ask for one of Symphony's runners (`SymphonyElixir.Infrastructure.GitHubJob`): what GitHub's
  deliveries say of each (`record/3`), and what GitHub itself says when asked (`refresh/3`), for the deliveries that were lost
  while Symphony was away.

  A job asks for one by its labels: `symphony-linux` or `symphony-macos`, alone or beside labels every runner of
  that system has (`self-hosted`, the system and the processor). GitHub gives a job to any runner that has all of its labels,
  so a job whose labels are only some of a runner's, such as `self-hosted` alone, is kept too: no runner starts for it, but one
  that waits could take it (`SymphonyElixir.GitHubRunners.OutsideCode`). Any other job is GitHub's own business and is not kept.

  Deliveries come late and out of order, so a job only goes forward: a `queued` that arrives after its `completed` changes
  nothing.

  Each job added or changed sends a notice (`infrastructure.github_job_changed`, `build_changed_event/2`) on the live
  channel once written, and keeps no event: an open Runs tab reads again. A write that changes nothing sends none.
  """

  require Logger

  alias SymphonyElixir.GitHubRunners.Api
  alias SymphonyElixir.Infrastructure.{Entity, GitHubJob, Store}
  alias SymphonyElixir.TicketEvents
  alias SymphonyElixir.TicketEvents.Event

  @host_labels %{"symphony-linux" => :linux, "symphony-macos" => :macos}
  @order %{"queued" => 0, "in_progress" => 1, "completed" => 2}
  # Finished jobs stay for a week: the pages show the latest, and a late delivery finds its job.
  @kept_days 7

  @typedoc "A job as GitHub says it: `GitHubJob`'s fields that it knows, `repository` (`owner/name`) beside them in a delivery."
  @type job :: %{
          required(:github_job_id) => pos_integer(),
          required(:labels) => [String.t()],
          required(:state) => String.t(),
          optional(atom()) => term()
        }

  @doc "The label that asks for a runner on a VM of `host_kind`."
  @spec label(:linux | :macos) :: String.t()
  def label(host_kind), do: Enum.find_value(@host_labels, fn {label, kind} -> if kind == host_kind, do: label end)

  @doc "The kind of VM that `labels` ask a runner of: nil when they ask for none of Symphony's, or for both."
  @spec host_kind([String.t()]) :: :linux | :macos | nil
  def host_kind(labels) do
    asked = Enum.map(labels, &String.downcase/1)

    with [{own, kind}] <- Enum.filter(@host_labels, fn {label, _kind} -> label in asked end),
         [] <- asked -- [own | system_labels(kind)] do
      kind
    else
      _other -> nil
    end
  end

  @doc "The processor `labels` ask for, by the name a host's agent gives it (`agent_arch`): nil when they ask for none."
  @spec find_architecture([String.t()]) :: String.t() | nil
  def find_architecture(labels) do
    asked = Enum.map(labels, &String.downcase/1)

    cond do
      "arm64" in asked -> "arm64"
      "x64" in asked -> "amd64"
      true -> nil
    end
  end

  defp system_labels(:linux), do: ~w(self-hosted linux x64 arm64)
  defp system_labels(:macos), do: ~w(self-hosted macos arm64)

  @doc """
  The labels a runner Symphony starts for `labels` has at GitHub, in lower case: those, and the ones GitHub gives every runner of
  its system, with both processors' when `labels` name neither.
  """
  @spec runner_labels([String.t()]) :: [String.t()]
  def runner_labels(labels) do
    asked = Enum.map(labels, &String.downcase/1)

    added =
      case {host_kind(labels), find_architecture(labels)} do
        {nil, _architecture} -> []
        {kind, nil} -> system_labels(kind)
        {kind, _architecture} -> system_labels(kind) -- ~w(x64 arm64)
      end

    Enum.uniq(asked ++ added)
  end

  @doc "Whether GitHub may give a job that asks for `job_labels` to a runner with `runner_labels`: one that has each of them, in any case."
  @spec fits?([String.t()], [String.t()]) :: boolean()
  def fits?(job_labels, runner_labels) do
    has = MapSet.new(runner_labels, &String.downcase/1)
    Enum.all?(job_labels, &MapSet.member?(has, String.downcase(&1)))
  end

  # A job GitHub may give one of Symphony's runners, whatever it asks for: `self-hosted` alone fits each.
  defp reaches_a_runner?([]), do: false
  defp reaches_a_runner?(labels), do: Enum.any?(Map.keys(@host_labels), &fits?(labels, runner_labels([&1])))

  @doc """
  A job GitHub's API or a delivery describes, as `record/3` takes it; nil for one GitHub would give none of Symphony's runners, or
  that does not read. One that fits a runner without asking for one (`host_kind/1` is nil), as a fork's that asks only for
  `self-hosted`, is kept all the same: its runner is withdrawn while it waits, though none starts for it.
  """
  @spec read(term()) :: job() | nil
  def read(%{"id" => id, "run_id" => run_id, "labels" => labels} = said) when is_integer(id) and is_integer(run_id) and is_list(labels) do
    labels = Enum.filter(labels, &is_binary/1)

    if reaches_a_runner?(labels) do
      %{
        github_job_id: id,
        run_id: run_id,
        run_attempt: said["run_attempt"],
        workflow: said["workflow_name"],
        name: said["name"],
        url: said["html_url"],
        labels: Enum.sort(labels),
        head_branch: said["head_branch"],
        head_sha: said["head_sha"],
        # `waiting`, `pending` and `requested` are GitHub's own waits, before the job asks for a runner.
        state: if(is_map_key(@order, said["status"]), do: said["status"], else: "held"),
        conclusion: said["conclusion"],
        runner_name: if(said["runner_name"] in [nil, ""], do: nil, else: said["runner_name"]),
        queued_at: said["created_at"],
        started_at: said["started_at"],
        completed_at: said["completed_at"]
      }
    end
  end

  def read(_other), do: nil

  @doc "Keeps what GitHub says of `job`, of the repository `repository_id`. One still held by GitHub is not kept yet."
  def record(job, repository_id, now \\ DateTime.utc_now())

  @spec record(job(), String.t(), DateTime.t()) :: :ok | {:error, term()}
  def record(%{state: "held"}, _repository_id, _now), do: :ok

  def record(%{state: state} = job, repository_id, now) when is_map_key(@order, state) do
    written =
      Store.write_with_notices(fn ->
        kept = Enum.find(Store.where(GitHubJob, :github_job_id, job.github_job_id), &(&1.repository_id == repository_id))
        keep(kept, Map.put(job, :repository_id, repository_id), now)
      end)

    with {:ok, _job} <- written, do: :ok
  end

  defp keep(nil, job, now) do
    kept = Entity.new(GitHubJob, job, now)
    with :ok <- Store.insert(GitHubJob, kept), do: {:ok, kept, [build_changed_event(kept, now)]}
  end

  defp keep(kept, job, now) do
    said = if @order[job.state] < @order[kept.state], do: %{}, else: Map.reject(job, fn {_field, value} -> value == nil end)
    with {:ok, updated} <- Store.update(GitHubJob, kept.id, said, now), do: {:ok, updated, notices(kept, updated, now)}
  end

  @doc "The notice that the row of `job` was added or changed (`infrastructure.github_job_changed`), kept on no stream."
  @spec build_changed_event(Entity.record(), DateTime.t()) :: Event.t()
  def build_changed_event(job, now) do
    payload = %{github_job_id: job.github_job_id, repository_id: job.repository_id, state: job.state}
    {:ok, event} = TicketEvents.build_subject(:infrastructure, "infrastructure.github_job_changed", payload, at: now)
    event
  end

  @doc "The notices of the write of `job` as `updated`: one when it changed, none when it did not."
  @spec notices(Entity.record(), Entity.record(), DateTime.t()) :: [Event.t()]
  def notices(job, updated, now), do: if(Store.changed?(job, updated), do: [build_changed_event(updated, now)], else: [])

  @doc "The jobs kept, oldest first: those of `state`, or all with none."
  @spec list(String.t() | nil) :: [Entity.record()]
  def list(state \\ nil), do: Store.read(fn -> if(state, do: Store.where(GitHubJob, :state, state), else: Store.all(GitHubJob)) end)

  @doc "Every job kept, oldest first, or why they could not be read: what acts on them holds while it can't."
  @spec fetch() :: {:ok, [Entity.record()]} | {:error, term()}
  def fetch do
    with {:error, reason} = unread <- Store.read(fn -> {:ok, Store.all(GitHubJob)} end) do
      Logger.warning("The GitHub jobs could not be read reason=#{inspect(reason)}")
      unread
    end
  end

  @doc """
  Asks GitHub for the jobs of `repository` (its `key` and `github` name) that wait or run now, and keeps what it says;
  one Symphony has as not finished and GitHub no longer lists is asked for by itself. `opts` go to
  `SymphonyElixir.GitHubRunners.Api.call/4`.
  """
  @spec refresh(%{key: String.t(), github: String.t()}, DateTime.t(), keyword()) :: :ok | {:error, term()}
  def refresh(%{key: key, github: github}, now, opts) do
    with {:ok, queued} <- runs(github, "queued", opts),
         {:ok, running} <- runs(github, "in_progress", opts),
         {:ok, listed} <- each(Enum.uniq(queued ++ running), &jobs(github, &1, opts)),
         listed = List.flatten(listed),
         ids = Enum.map(listed, & &1.github_job_id),
         unlisted = Enum.filter(list(), &(&1.repository_id == key and &1.state != "completed" and &1.github_job_id not in ids)),
         {:ok, ended} <- each(unlisted, &job(github, &1, opts)) do
      (listed ++ ended) |> Enum.map(&record(&1, key, now)) |> Enum.find(:ok, &(&1 != :ok))
    end
  end

  defp runs(github, status, opts) do
    with {:ok, %{"workflow_runs" => runs}} <- get(github, "actions/runs?status=#{status}&per_page=100", opts), do: {:ok, Enum.map(runs, & &1["id"])}
  end

  defp jobs(github, run_id, opts) do
    with {:ok, %{"jobs" => jobs}} <- get(github, "actions/runs/#{run_id}/jobs?per_page=100", opts),
         do: {:ok, for(said <- jobs, job = read(said), do: job)}
  end

  # A job GitHub no longer knows went with its run.
  defp job(github, kept, opts) do
    case get(github, "actions/jobs/#{kept.github_job_id}", opts) do
      {:ok, said} -> {:ok, read(said) || gone(kept)}
      {:error, {:gh_failed, _args, _status, output}} = error -> if output =~ "HTTP 404", do: {:ok, gone(kept)}, else: error
      error -> error
    end
  end

  defp gone(kept), do: %{github_job_id: kept.github_job_id, labels: kept.labels, state: "completed", conclusion: "gone"}

  @doc """
  Reads whose code the queued and running jobs of `repository` run, for those it is not known of yet: the head repository of
  each one's workflow run. A queued job it could not be read of stays without, and so without a runner; a running one is read
  again at the next look.
  """
  @spec read_heads(%{key: String.t(), github: String.t()}, keyword()) :: :ok | {:error, term()}
  def read_heads(%{key: key, github: github}, opts) do
    unread = for %{repository_id: ^key, head_repository: nil} = job <- list("queued") ++ list("in_progress"), do: job
    read_runs(github, unread, opts)
  end

  @doc """
  Reads the workflow run of each of `jobs` (rows of the repository named `github` on GitHub): whose code it runs
  (`head_repository`) and its workflow (`workflow_path`).
  """
  @spec read_runs(String.t(), [map()], keyword()) :: :ok | {:error, term()}
  def read_runs(github, jobs, opts) do
    with {:ok, _read} <- each(Enum.uniq_by(jobs, & &1.run_id), &read_head(&1, jobs, github, opts)), do: :ok
  end

  defp read_head(%{run_id: run_id}, unread, github, opts) do
    with {:ok, run} <- get(github, "actions/runs/#{run_id}", opts) do
      # A fork that was deleted names no repository: its code is a stranger's all the same.
      head = get_in(run, ["head_repository", "full_name"]) || "deleted"
      jobs = Enum.filter(unread, &(&1.run_id == run_id))
      {:ok, updated} = Store.write_with_notices(fn -> keep_heads(jobs, head, run["path"], DateTime.utc_now()) end)

      for {job, {:error, reason}} <- Enum.zip(jobs, updated),
          do: Logger.warning("Whose code a GitHub job runs could not be kept github_job_id=#{job.github_job_id} reason=#{inspect(reason)}")

      {:ok, head}
    end
  end

  defp keep_heads(jobs, head, workflow_path, now) do
    updated = Enum.map(jobs, &Store.update(GitHubJob, &1.id, %{head_repository: head, workflow_path: workflow_path}, now))
    {:ok, updated, for({job, {:ok, written}} <- Enum.zip(jobs, updated), event <- notices(job, written, now), do: event)}
  end

  @doc "Forgets the jobs that ended more than #{@kept_days} days before `now`."
  @spec forget_old(DateTime.t()) :: :ok
  def forget_old(now) do
    before = now |> DateTime.add(-@kept_days, :day) |> DateTime.to_iso8601()
    old = for %{state: "completed", updated_at: at} = job when at < before <- list(), do: job
    if old != [], do: {:ok, _ids, _events} = Store.write(fn -> {:ok, Enum.map(old, &Store.delete(GitHubJob, &1.id)), []} end)
    :ok
  end

  defp get(github, path, opts), do: Api.call(github, path, [], opts)

  defp each(list, fun) do
    Enum.reduce_while(list, {:ok, []}, fn item, {:ok, done} ->
      case fun.(item) do
        {:ok, result} -> {:cont, {:ok, done ++ [result]}}
        error -> {:halt, error}
      end
    end)
  end
end
