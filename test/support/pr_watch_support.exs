defmodule SymphonyElixir.PrWatchSupport do
  @moduledoc """
  Writes the PR and CI watcher's record of a ticket (`TicketState.pr_watch`) the way
  `SymphonyElixir.PrWatch.Repo` leaves it, for tests of what reads it: the orchestrator's dispatch
  gates read the decision, a CI Fix run's prompt reads the fix context, an agent's prompt reads the
  landing files.
  """

  alias SymphonyElixir.GitHubRunners.Jobs
  alias SymphonyElixir.Infrastructure.{Entity, Runner, Store}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PrDecision.Facts
  alias SymphonyElixir.PrWatch.Attempts
  alias SymphonyElixir.{RunStore, TicketState}

  @doc """
  Writes the record of `issue_id` in `repo_key`. `attrs`: `:phase` (default `:code_review`),
  `:facts` (overrides), `:decision` (a kind such as `:dispatch` or `:wait`, or a full decision map),
  `:ci_failure`, `:pr_conflict`, `:attempts`, `:landing`, `:links`, `:pr_url`, `:head_sha` and
  `:identifier`.
  """
  def put_watch!(repo_key, issue_id, attrs \\ []) do
    phase = Keyword.get(attrs, :phase, :code_review)
    head = Keyword.get(attrs, :head_sha, "sha-head")
    facts = Facts.new(Map.merge(%{phase: phase, pr: :open, pr_number: 1, ci: :green, mergeable: :clean}, Map.new(Keyword.get(attrs, :facts, %{}))))

    watch = %{
      facts: facts,
      pr_url: Keyword.get(attrs, :pr_url, "https://github.com/acme/app/pull/1"),
      head_sha: head,
      source: :poll,
      read_at: ~U[2026-10-16 12:00:00Z],
      github: :ok,
      rate_limit: nil,
      landing: Keyword.get(attrs, :landing),
      decision: decision(Keyword.get(attrs, :decision, :dispatch), head),
      applied: [],
      attempts: Keyword.get(attrs, :attempts, Attempts.new()),
      fix: %{ci_failure: Keyword.get(attrs, :ci_failure), pr_conflict: Keyword.get(attrs, :pr_conflict)},
      links: Keyword.get(attrs, :links, [])
    }

    :ok = RunStore.put_ticket_pr_watch(repo_key, issue_id, Keyword.get(attrs, :identifier), watch)
  end

  @doc "Keeps the failed job `github_job_id`, of the head `head_sha`, whose runner broke, as GitHub's delivery and the VM's report leave it."
  def put_broken_job!(github_job_id, run_attempt, head_sha) do
    at = ~U[2026-12-24 12:00:00Z]
    place = %{host_id: "hst_1", repository_id: "app", github: "acme/app", labels: ["symphony-linux"]}
    runner = Entity.new(Runner, Map.merge(place, %{state: "ended", state_at: DateTime.to_iso8601(at), lost: true}), at)
    {:ok, _runner, []} = Store.write(fn -> with(:ok <- Store.insert(Runner, runner), do: {:ok, runner, []}) end)

    said = %{
      "id" => github_job_id,
      "run_id" => 100,
      "run_attempt" => run_attempt,
      "name" => "images",
      "labels" => ["symphony-linux"],
      "status" => "completed",
      "conclusion" => "failure",
      "head_sha" => head_sha,
      "runner_name" => runner.id
    }

    :ok = said |> Jobs.read() |> Jobs.record("app")
  end

  @doc """
  Sets one part of the fix context (`:ci_failure` or `:pr_conflict`) on the record of `issue_id`,
  keeping the rest; a ticket with no record gets one with `attrs`.
  """
  def put_fix!(repo_key, issue_id, kind, fix, attrs \\ []) when kind in [:ci_failure, :pr_conflict] do
    case RunStore.get_ticket_state(issue_id) |> TicketState.pr_watch() do
      nil ->
        put_watch!(repo_key, issue_id, Keyword.put(attrs, kind, fix))

      watch ->
        :ok = RunStore.put_ticket_pr_watch(repo_key, issue_id, Keyword.get(attrs, :identifier), %{watch | fix: Map.put(watch.fix, kind, fix)})
    end
  end

  @doc "Changes the record of `issue_id` with `fun`, which gets and returns the watch map."
  def update_watch!(repo_key, issue_id, fun) do
    watch = RunStore.get_ticket_state(issue_id) |> TicketState.pr_watch()
    :ok = RunStore.put_ticket_pr_watch(repo_key, issue_id, nil, fun.(watch))
  end

  defp decision(nil, _head), do: nil
  defp decision(%{} = decision, _head), do: decision

  defp decision(kind, head) when is_atom(kind) do
    %{
      rule: "R0",
      kind: kind,
      reason: "test decision #{kind}",
      owner: nil,
      clears_when: nil,
      args: %{},
      waits_on: nil,
      head_sha: head,
      outcome: :recorded,
      error: nil
    }
  end

  @doc """
  Writes Symphony's record of each of `issues` as the test's Linear holds it, which is what the
  watcher reads its tickets from: the issue's state as the record's phase, and its title,
  description, labels and the rest. Each of its sub-issues is a record of its own that names it as
  parent, which is the one place Symphony keeps that: a sub-issue with no record yet gets one, in
  the state the issue lists it in. An issue with no repo key is filed under
  `repo_key`. A record already there keeps everything else (its PR watch, its pause). Each ticket
  of `gone` (ids) leaves the watched set as a ticket Linear removed: its record is marked removed.
  """
  def mirror_tickets!(repo_key, issues, gone \\ []) do
    now = DateTime.utc_now()

    for %Issue{} = issue <- issues do
      fields = %{
        issue_identifier: issue.identifier,
        title: issue.title,
        description: issue.description,
        team: issue.team,
        project: issue.project,
        phase: issue.state,
        labels: issue.labels || [],
        priority: issue.priority,
        assignee: issue.assignee_id,
        parent: issue.parent,
        url: issue.url,
        created_at: issue.created_at,
        source_updated_at: issue.updated_at,
        observed_at: now,
        removed_at: nil
      }

      case RunStore.get_ticket_state(issue.id) do
        nil -> :ok = RunStore.put_ticket_state(Map.merge(%{repo_key: issue.repo_key || repo_key, issue_id: issue.id}, fields))
        _record -> :ok = RunStore.update_ticket_state(issue.id, fields)
      end
    end

    for %Issue{identifier: identifier, sub_issues: [_ | _] = sub_issues} = issue when is_binary(identifier) <- issues,
        %{id: sub_id} = sub when is_binary(sub_id) <- sub_issues do
      # One mirrored as an issue of its own keeps the state that issue has.
      mirrored? = Enum.any?(issues, &match?(%Issue{id: ^sub_id}, &1))
      mirror_sub_ticket!(issue.repo_key || repo_key, sub, %{identifier: identifier, title: issue.title}, mirrored?, now)
    end

    for issue_id <- gone, RunStore.get_ticket_state(issue_id) != nil do
      :ok = RunStore.update_ticket_state(issue_id, %{removed_at: now})
    end

    :ok
  end

  defp mirror_sub_ticket!(repo_key, %{id: sub_id} = sub, parent, mirrored?, now) do
    state = Map.get(sub, :state)

    case RunStore.get_ticket_state(sub_id) do
      nil ->
        filed = %{repo_key: repo_key, issue_id: sub_id, issue_identifier: Map.get(sub, :identifier), phase: state, parent: parent}
        :ok = RunStore.put_ticket_state(Map.put(filed, :observed_at, now))

      _record ->
        moved = if mirrored? or not is_binary(state), do: %{}, else: %{phase: state}
        :ok = RunStore.update_ticket_state(sub_id, Map.put(moved, :parent, parent))
    end
  end
end
