defmodule SymphonyElixir.GitHubRunners.Demand do
  @moduledoc """
  How many runners are missing: for each repository and set of labels, the jobs that wait less the runners that are on their way or wait for one.

  Never a runner for a job: GitHub hands a waiting runner any queued job its labels fit, so a runner made when one job was queued may
  take another, and the first still needs one.
  """

  alias SymphonyElixir.GitHubRunners.Jobs

  @typedoc "Runners to start: `count` more of `repository_id` with `labels`; a release's wait for nobody."
  @type missing :: %{
          repository_id: String.t(),
          labels: [String.t()],
          count: pos_integer(),
          release?: boolean(),
          since: String.t() | nil
        }

  @doc """
  The runners missing for `jobs` beside `runners` (the rows), the releases' first, then the longest wait. `githubs` are the
  repositories' names on GitHub by key, which a job's code has to come from.
  """
  @spec missing([map()], [map()], %{String.t() => String.t()}) :: [missing()]
  def missing(jobs, runners, githubs) do
    free = runners |> Enum.filter(&(&1.state in ["starting", "waiting"])) |> Enum.frequencies_by(&group/1)

    queued(jobs)
    |> Enum.filter(&Jobs.host_kind(&1.labels))
    |> Enum.group_by(&group/1)
    |> Enum.reject(fn {_group, grouped} -> Enum.any?(grouped, &(find_hold_reason(&1, jobs, githubs) != nil)) end)
    |> Enum.map(fn {{repository_id, labels} = group, grouped} ->
      %{
        repository_id: repository_id,
        labels: labels,
        count: length(grouped) - Map.get(free, group, 0),
        release?: Enum.any?(grouped, &release?/1),
        since: grouped |> Enum.map(& &1.queued_at) |> Enum.min()
      }
    end)
    |> Enum.filter(&(&1.count > 0))
    |> Enum.sort_by(&{!&1.release?, &1.since})
  end

  @doc """
  Why the queued `job` gets no runner among `jobs`, in a sentence: its code is a fork's, or not known yet, or a job like that waits for the same
  runner, one whose labels are all among those of a runner started for `job`; nil when nothing of it does.
  """
  @spec find_hold_reason(map(), [map()], %{String.t() => String.t()}) :: String.t() | nil
  def find_hold_reason(job, jobs, githubs) do
    case outside(job, githubs) do
      nil ->
        runner_labels = Jobs.runner_labels(job.labels)
        other = jobs |> queued() |> Enum.find(&(&1.repository_id == job.repository_id and Jobs.fits?(&1.labels, runner_labels) and outside(&1, githubs) != nil))
        other && "Waits for #{other.name}, which asks for the same runner: #{outside(other, githubs)}"

      why ->
        why
    end
  end

  @doc """
  The repositories and labels of the queued `jobs` whose code is not known to be the repository's own, each with why: the runners
  of each that have no job yet and have those labels, among others or not, must not wait for one, as GitHub would give it to any of them.
  """
  @spec find_outside_groups([map()], %{String.t() => String.t()}) :: [{String.t(), [String.t()], String.t()}]
  def find_outside_groups(jobs, githubs) do
    for job <- queued(jobs), why = outside(job, githubs), uniq: true, do: {job.repository_id, job.labels, why}
  end

  @doc "Whether `job`'s code is known to be another repository's than its own, of the repositories `githubs` (key to name)."
  @spec runs_outside_code?(map(), %{String.t() => String.t()}) :: boolean()
  def runs_outside_code?(%{head_repository: head, repository_id: repository_id}, githubs) when is_binary(head) and is_map_key(githubs, repository_id),
    do: not same?(head, githubs[repository_id])

  def runs_outside_code?(_unread_or_unknown, _githubs), do: false

  defp outside(%{head_repository: nil}, _githubs), do: "Symphony has not read whose code it runs yet."

  defp outside(%{repository_id: repository_id}, githubs) when not is_map_key(githubs, repository_id), do: "Symphony no longer has its repository."

  defp outside(%{head_repository: head, repository_id: repository_id}, githubs) do
    if same?(head, githubs[repository_id]), do: nil, else: "It runs the code of #{head}, not of this repository: cancel it on GitHub."
  end

  # `githubs` may name the GitHub host too.
  defp same?(head, github), do: String.downcase(head) == github |> String.split("/") |> Enum.take(-2) |> Enum.join("/") |> String.downcase()

  @doc "Whether `job` is one of the release workflow's."
  @spec release?(map()) :: boolean()
  def release?(job), do: String.ends_with?(job.workflow_path || "", "/release.yml")

  defp queued(jobs), do: Enum.filter(jobs, &(&1.state == "queued"))

  defp group(%{repository_id: repository_id, labels: labels}), do: {repository_id, labels}
end
