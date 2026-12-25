defmodule SymphonyElixir.Infrastructure.VersionStatus do
  @moduledoc """
  What a version of a repository is, decided from what Symphony keeps of it: whether its images are published
  (`SymphonyElixir.Infrastructure.PublishedImages`) and how GitHub's workflow runs on its commit ended
  (`SymphonyElixir.Infrastructure.WorkflowRun`): the runs of the workflow its manifest names (`deploy.workflow`), or of every one
  when it names none (`builders/2`).

  Published images decide first: such a version can be deployed, whatever else failed. Without them, a run that goes on may
  still publish them, and one that failed or was cancelled is why there are none.

  | Status | |
  |---|---|
  | `published` | its images are in the registry |
  | `building` | a build runs on it |
  | `build_failed` | a build failed on it |
  | `build_cancelled` | none failed, and one was cancelled |
  | `not_published` | its builds passed, and published no image |
  | `never_built` | GitHub lists no build of it |
  | `nothing_to_deploy` | its manifest has no deploy block |
  | `reading` | the registry or GitHub is being asked |
  | `unknown` | neither said, and one of them could not be asked |
  """

  alias SymphonyElixir.Infrastructure.Entity

  @passed ~w(success neutral skipped)
  @cancelled ~w(cancelled stale)

  @typedoc """
  What is known of a version: whether its manifest has a deploy block, whether its `images` are published (`published`,
  `none` or `unknown`) and since when that is known, its workflow `runs`, whether GitHub was asked for them, the `workflow` file its
  manifest names, and whether one of the two can't be asked now.
  """
  @type facts :: %{
          deploys?: boolean(),
          images: String.t(),
          images_checked_at: String.t() | nil,
          runs: [Entity.record()],
          runs_read?: boolean(),
          workflow: String.t() | nil,
          unanswered?: boolean()
        }

  @typedoc "The workflow run a status is about: the jobs that made it fail (`checks`), its page or the first such job's, and its times."
  @type build :: %{
          workflow: String.t() | nil,
          checks: [String.t()],
          url: String.t() | nil,
          started_at: String.t() | nil,
          finished_at: String.t() | nil,
          refusal: String.t() | nil
        }

  @doc "The status of a version with `facts`, and the run it is about, nil when it is about none."
  @spec decide(facts()) :: {String.t(), build() | nil}
  def decide(%{images: "published"}), do: {"published", nil}
  def decide(%{deploys?: false}), do: {"nothing_to_deploy", nil}
  def decide(%{images: "unknown"} = facts), do: {unread(facts), nil}
  def decide(facts), do: decide_by_runs(%{facts | runs: builders(facts.runs, facts.workflow)})

  defp decide_by_runs(%{runs: [], runs_read?: false} = facts), do: {unread(facts), nil}
  defp decide_by_runs(%{runs: []}), do: {"never_built", nil}

  defp decide_by_runs(%{runs: runs} = facts) do
    ended = Enum.group_by(runs, &ending/1)

    cond do
      run = newest(ended["running"], :started_at) -> {"building", build(run)}
      run = newest(ended["failed"], :finished_at) -> {"build_failed", build(run)}
      # The registry was asked before the last run ended: it may have the images since.
      asked_too_early?(facts) -> {unread(facts), nil}
      run = newest(ended["cancelled"], :finished_at) -> {"build_cancelled", build(run)}
      true -> {"not_published", ended["passed"] |> newest(:finished_at) |> build()}
    end
  end

  defp unread(%{unanswered?: true}), do: "unknown"
  defp unread(_facts), do: "reading"

  defp asked_too_early?(%{runs: runs, images_checked_at: checked_at}) do
    heard = ended_at(runs)
    heard != nil and (checked_at == nil or checked_at < heard)
  end

  @doc "The runs of `runs` that build a version's images: those of the `workflow` file its manifest names, every one when it names none."
  @spec builders([Entity.record()], String.t() | nil) :: [Entity.record()]
  def builders(runs, nil), do: runs
  def builders(runs, workflow), do: Enum.filter(runs, &(&1.workflow_path == workflow))

  @doc "When Symphony learned that the last of `runs` ended, nil while none did."
  @spec ended_at([Entity.record()]) :: String.t() | nil
  def ended_at(runs), do: for(%{end_heard_at: at} when is_binary(at) <- runs, do: at) |> Enum.max(fn -> nil end)

  @doc "The runs of `runs` GitHub can run again: those that failed, or were cancelled when none failed; none while one goes on."
  @spec runs_to_rerun([Entity.record()]) :: [Entity.record()]
  def runs_to_rerun(runs) do
    ended = Enum.group_by(runs, &ending/1)
    if ended["running"], do: [], else: ended["failed"] || ended["cancelled"] || []
  end

  @doc "How a run ended: `failed`, `cancelled` or `passed`; `running` while it goes on."
  @spec ending(Entity.record()) :: String.t()
  def ending(%{state: "running"}), do: "running"
  def ending(%{conclusion: conclusion}) when conclusion in @passed, do: "passed"
  def ending(%{conclusion: conclusion}) when conclusion in @cancelled, do: "cancelled"
  def ending(_run), do: "failed"

  defp newest(nil, _at), do: nil
  defp newest(runs, at), do: Enum.max_by(runs, &(Map.get(&1, at) || ""))

  defp build(run) do
    %{
      workflow: run.workflow,
      checks: run.failed_checks || [],
      url: run.failed_check_url || run.url,
      started_at: run.started_at,
      finished_at: run.finished_at,
      refusal: run.rerun_refusal
    }
  end

  @doc """
  Why the images of `services` for `commit` are not in the registry, as a deploy of it is refused: `unanswered` says why GitHub
  could not be asked, nil when it was, and `workflow` is the file its manifest names.
  """
  @spec refusal({String.t(), build() | nil}, String.t(), [String.t()], %{
          unanswered: String.t() | nil,
          workflow: String.t() | nil
        }) :: String.t()
  def refusal({"building", build}, commit, _services, _asked), do: "#{short(commit)} is still being built: #{name(build)} started#{at(build.started_at)}."

  def refusal({"build_failed", build}, commit, _services, _asked), do: "#{short(commit)} was not built: #{failed(build)} failed#{at(build.finished_at)}."
  def refusal({"build_cancelled", build}, commit, _services, _asked), do: "#{short(commit)} was not built: #{name(build)} was cancelled#{at(build.finished_at)}."
  def refusal({"never_built", nil}, commit, _services, %{workflow: nil}), do: "#{short(commit)} was not built: GitHub lists no workflow run on it."
  def refusal({"never_built", nil}, commit, _services, %{workflow: workflow}), do: "#{short(commit)} was not built: GitHub lists no run of #{workflow} on it."
  def refusal({"not_published", build}, commit, services, _asked), do: "#{absent(commit, services)}, though #{name(build)} passed#{at(build.finished_at)}."
  def refusal(_not_known, commit, services, %{unanswered: nil}), do: absent(commit, services) <> "."
  def refusal(_not_known, commit, services, %{unanswered: unanswered}), do: "#{absent(commit, services)}, and whether it is being built is not known: #{unanswered}"

  defp absent(commit, services), do: "The image of #{Enum.join(services, " and ")} for #{short(commit)} is not published"
  defp short(commit), do: String.slice(commit, 0, 7)
  defp name(build), do: build.workflow || "its workflow"
  defp failed(%{checks: []} = build), do: name(build)
  defp failed(%{checks: checks}), do: Enum.join(checks, " and ")
  defp at(nil), do: ""
  defp at(at), do: " at " <> clock(at)

  @doc "The moment `at` (ISO 8601) as a sentence names it: \"14:02 UTC\", with its day when that is not today."
  @spec clock(String.t()) :: String.t()
  def clock(at) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    day = if DateTime.to_date(at) != Date.utc_today(), do: Calendar.strftime(at, " on %b %-d")
    "#{Calendar.strftime(at, "%H:%M UTC")}#{day}"
  end
end
