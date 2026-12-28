defmodule SymphonyElixir.PrWatch.Snapshot do
  @moduledoc """
  What the ticket read serves of a pull request, as the PR and CI watcher last read it
  (`SymphonyElixir.PrWatch.Fetch.read/2`): no read of its own, so it changes when the watcher reads,
  on the same triggers. Its checks change sooner than that: with a rerun Symphony asks for
  (`rerun/2`), and with GitHub's message that a job was queued, started or ended (`put_check/2`). The
  watcher writes it on the ticket's record (`TicketState.pull_request`),
  which keeps it once the watch ends. `SymphonyElixirWeb.PullRequestPayload` serves it; its shape is
  in `docs/control-api.md`.

  `build/4` takes the checks the watcher decided on, so the checks of superseded runs and earlier
  attempts are already gone (`SymphonyElixir.GitHub.PullRequest.drop_superseded/1`). Every run of a
  workflow cancelled keeps its checks there, so it lists each check of a workflow once, from its
  newest run.

  A check says one of `passed`, `failed`, `running`, `waiting`, `skipped` or `cancelled_no_machine`.
  GitHub says no more than `CANCELLED` of a job that never got a runner, and the watcher counts every
  such check as one (`docs/pr-ci-decisions.md`): it is rerun and never takes a fix run, so it never
  reads as failed.

  GitHub drops the checks of a rerun from its list until the new attempt creates them, one by one as
  the jobs they need end. A check of the same head that waits for that stays listed as `waiting`
  (`keep_unreported/2`).
  """

  alias SymphonyElixir.GitHub.PullRequest

  # The states of a check that is still to end, in the order it goes through them.
  @open_states ["waiting", "running"]
  # The states GitHub's rerun of a run's failed jobs starts again.
  @rerun_states ["failed", "cancelled_no_machine"]

  @typedoc """
  One check: its workflow (nil for a status from outside GitHub Actions), name, state, when it
  started, how long it took once it finished, its log, and whether the base requires it (nil when the
  watcher doesn't know the base's required checks); with the workflow run and the job that report it,
  which a record kept by an earlier release has not, no job while it waits for a new attempt.
  """
  @type check :: %{
          optional(:run_id) => String.t() | nil,
          optional(:job_id) => pos_integer() | nil,
          workflow: String.t() | nil,
          name: String.t() | nil,
          state: String.t(),
          started_at: DateTime.t() | nil,
          duration_ms: non_neg_integer() | nil,
          url: String.t() | nil,
          required: boolean() | nil
        }

  @type t :: %{
          optional(:read_at) => DateTime.t() | nil,
          number: pos_integer() | nil,
          url: String.t(),
          title: String.t() | nil,
          state: String.t(),
          draft: boolean(),
          head_sha: String.t() | nil,
          base: String.t() | nil,
          mergeable: String.t(),
          review_decision: String.t() | nil,
          files_changed: non_neg_integer() | nil,
          additions: non_neg_integer() | nil,
          deletions: non_neg_integer() | nil,
          checks: [check()]
        }

  @doc """
  The snapshot of a pull request: `read` is the watcher's read of it, `pull` GitHub's answer, `checks`
  the head's checks as the watcher kept them and `required` the names the base requires, nil when
  they aren't known.
  """
  @spec build(map(), map(), [PullRequest.ci_check()], [String.t()] | nil) :: t()
  def build(read, pull, checks, required) do
    %{
      number: read.pr_number,
      url: read.pr_url,
      title: read.pr_title,
      state: if(read.pr in [:open, :draft], do: "open", else: Atom.to_string(read.pr)),
      draft: read.pr == :draft,
      head_sha: read.head_sha,
      base: read.base_ref,
      mergeable: Atom.to_string(read.mergeable),
      review_decision: pull["reviewDecision"],
      files_changed: pull["changedFiles"],
      additions: pull["additions"],
      deletions: pull["deletions"],
      checks: checks |> newest() |> Enum.map(&check(&1, required))
    }
  end

  @doc """
  The snapshot once GitHub was asked to run the failed jobs of `run_ids` again: their failed and
  cancelled checks wait for the new attempt.
  """
  @spec rerun(t(), [String.t()]) :: t()
  def rerun(snapshot, run_ids) do
    checks =
      for check <- snapshot.checks do
        if Map.get(check, :run_id) in run_ids and check.state in @rerun_states, do: awaiting_attempt(check), else: check
      end

    %{snapshot | checks: checks}
  end

  @doc """
  The snapshot of an open pull request with the checks `previous`, the last one of the same head,
  lists and this one no longer does, while their workflow run is still to report them: one that
  waited already, or one of a run with a check still to end. A newer run of the workflow ends the
  wait.
  """
  @spec keep_unreported(t(), t() | nil) :: t()
  def keep_unreported(%{state: "open", head_sha: head} = snapshot, %{head_sha: head, checks: previous}) when is_binary(head) do
    listed = MapSet.new(snapshot.checks, &key/1)
    unreported = Enum.filter(previous, &(key(&1) not in listed and unreported?(&1, snapshot.checks)))
    %{snapshot | checks: snapshot.checks ++ Enum.map(unreported, &awaiting_attempt/1)}
  end

  def keep_unreported(snapshot, _previous), do: snapshot

  defp unreported?(%{run_id: "" <> run_id} = check, listed) do
    of_run = Enum.filter(listed, &(&1.run_id == run_id))
    superseded? = Enum.any?(listed, &(&1.workflow == check.workflow and run_number(&1.run_id) > run_number(run_id)))
    not superseded? and Enum.any?([check | of_run], &(&1.state in @open_states))
  end

  defp unreported?(_check, _listed), do: false

  defp awaiting_attempt(check), do: %{check | state: "waiting", started_at: nil, duration_ms: nil, url: nil, job_id: nil}

  @doc """
  The snapshot with what GitHub's message says of `check`: its row, or a new one. A message comes late
  or out of order, so a row only goes forward: an earlier job's, or an earlier state of the same job,
  changes nothing.
  """
  @spec put_check(t(), PullRequest.ci_check()) :: t()
  def put_check(snapshot, check) do
    said = check(check, nil)

    if lists?(snapshot, check),
      do: %{snapshot | checks: Enum.map(snapshot.checks, &if(key(&1) == key(said), do: later(&1, said), else: &1))},
      else: %{snapshot | checks: snapshot.checks ++ [said]}
  end

  @doc "Whether the snapshot lists `check`, from any run of its workflow."
  @spec lists?(t(), PullRequest.ci_check()) :: boolean()
  def lists?(snapshot, check), do: Enum.any?(snapshot.checks, &(key(&1) == {check.workflow_name, check.name}))

  defp later(row, said), do: if(progress(said) >= progress(row), do: %{said | required: row.required}, else: row)

  defp progress(row) do
    {run_number(Map.get(row, :run_id)), Map.get(row, :job_id) || 0, Enum.find_index(@open_states, &(&1 == row.state)) || length(@open_states)}
  end

  defp key(row), do: {row.workflow, row.name}

  # Each check of a workflow once, from its newest run, in the order GitHub lists them.
  defp newest(checks) do
    key = &{&1.workflow_name, &1.name}
    newest = checks |> Enum.group_by(key) |> Map.new(fn {check_key, same} -> {check_key, Enum.max_by(same, &age/1)} end)

    checks |> Enum.map(key) |> Enum.uniq() |> Enum.map(&Map.fetch!(newest, &1))
  end

  # GitHub numbers runs and jobs as it creates them, so a higher number is newer.
  defp age(check), do: {run_number(check.run_id), check.job_id || 0}

  defp run_number(nil), do: 0
  defp run_number(run_id), do: String.to_integer(run_id)

  defp check(check, required) do
    %{
      workflow: check.workflow_name,
      name: check.name,
      state: state(check),
      started_at: check.started_at,
      duration_ms: duration_ms(check),
      url: check.details_url,
      required: if(is_list(required), do: check.name in required),
      run_id: check.run_id,
      job_id: check.job_id
    }
  end

  defp state(check) do
    case PullRequest.check_result(check) do
      :pending -> if(check.status == "IN_PROGRESS", do: "running", else: "waiting")
      :passed -> if(check.conclusion == "SKIPPED", do: "skipped", else: "passed")
      :failed -> if(check.conclusion == "CANCELLED", do: "cancelled_no_machine", else: "failed")
    end
  end

  defp duration_ms(%{started_at: %DateTime{} = started, completed_at: %DateTime{} = completed}) do
    max(DateTime.diff(completed, started, :millisecond), 0)
  end

  defp duration_ms(_check), do: nil
end
