defmodule SymphonyElixir.Infrastructure.RunRecords do
  @moduledoc """
  What runs on Symphony's VMs and what waits for them, read from what Symphony keeps: the Runs tab.

  Every process Symphony runs on a VM has one record (`t:record/0`): a ticket's or a pull request's run (its spec,
  `SymphonyElixir.RunStore.list_run_specs/0`, and its steps on the ticket's ledger) and a GitHub job (its row and the
  runner that took it, `SymphonyElixir.Infrastructure.GitHubJob`, `SymphonyElixir.Infrastructure.Runner`). A record
  names its owner, its VM (a Mac's job VM for a GitHub job on a Mac, `job_vm`, which has no agent of Symphony's in it) and that VM's system, the step it is on and how long it has been on it, its total, and each step with its time and
  its usual time: the median of the last #{20} of the same step for the same repository and system, read from its
  #{50} most recently updated tickets, so a page read costs the same however long the repository's past (a GitHub job is
  one step: its job). A step is slow at 1.5 times its usual time.

  The waiting list (`t:waiting/0`) is the tickets the dispatch holds for a place on a VM, as the orchestrator published
  them (`slot_waiting`, and `dispatch_skipped` on a host's gate, `SymphonyElixir.Dispatch.HostHold`), with the ticket
  ahead of each in the dispatch order, and the GitHub jobs queued for a runner, with why (`SymphonyElixir.GitHubRunners.waits/1`).
  """

  alias SymphonyElixir.{Artifacts, GitHubRunners, Infrastructure, Orchestrator, RunStore, TicketEvents}
  alias SymphonyElixir.Dispatch.HostHold
  alias SymphonyElixir.GitHubRunners.Jobs
  alias SymphonyElixir.Infrastructure.{GitHubJob, Host, Runner, Store}

  @usual_of 20
  @usual_from_tickets 50
  @slow_at 1.5
  @step_types ~w(run.dispatched step.started step.completed)
  @setup "Set up"
  @kind_words %{"qa" => "QA", "code_review" => "Review", "landing" => "Landing", "epic_review" => "Review", "save_work" => "Save"}

  @typedoc "One step of a record: its title, its seconds so far (nil before it started), its usual seconds, and where it is."
  @type step :: %{
          title: String.t(),
          seconds: non_neg_integer() | nil,
          usual_seconds: non_neg_integer() | nil,
          state: String.t(),
          slow: boolean()
        }

  @typedoc "A process Symphony runs on a VM (see the moduledoc)."
  @type record :: %{
          id: String.t(),
          by: String.t(),
          name: String.t(),
          what: String.t(),
          title: String.t() | nil,
          repository: String.t() | nil,
          host_id: String.t(),
          vm: String.t() | nil,
          system: String.t() | nil,
          job_vm: boolean(),
          step: String.t(),
          step_seconds: non_neg_integer(),
          usual_seconds: non_neg_integer() | nil,
          slow: boolean(),
          total_seconds: non_neg_integer(),
          steps: [step()],
          issue_id: String.t() | nil,
          url: String.t() | nil
        }

  @typedoc "A ticket or a GitHub job waiting for a VM: why, behind whom, and for how long."
  @type waiting :: %{
          id: String.t(),
          by: String.t(),
          name: String.t(),
          what: String.t(),
          title: String.t() | nil,
          why: String.t(),
          behind: String.t() | nil,
          waiting_seconds: non_neg_integer()
        }

  @doc """
  The records running and the waiting list, as of `now`. Options: `snapshot`, the orchestrator's (its published one by
  default, none when it does not answer), and `job_waits`, why each queued GitHub job waits (`GitHubRunners.waits/1`).
  """
  @spec read(DateTime.t(), keyword()) :: %{running: [record()], waiting: [waiting()]}
  def read(%DateTime{} = now, opts \\ []) do
    hosts = Store.read(fn -> Map.new(Store.all(Host), &{&1.id, &1}) end)
    snapshot = opts |> Keyword.get_lazy(:snapshot, &Orchestrator.snapshot/0) |> snapshot_or_none()
    job_waits = Keyword.get_lazy(opts, :job_waits, &GitHubRunners.waits/0)

    %{
      running: Enum.sort_by(runs(hosts, now) ++ jobs(hosts, now), &(-&1.total_seconds)),
      waiting: Enum.sort_by(tickets_waiting(snapshot, now) ++ jobs_waiting(job_waits, now), &(-&1.waiting_seconds))
    }
  end

  # An orchestrator that does not answer (`:timeout`, `:unavailable`) says nothing waits.
  defp snapshot_or_none(%{} = snapshot), do: snapshot
  defp snapshot_or_none(_none), do: %{}

  # ---------- Runs of tickets and pull requests ----------

  defp runs(hosts, now) do
    specs =
      for %{run_id: run_id, host_id: host_id, ticket: %{issue_id: _issue}} = spec <- List.wrap(RunStore.list_run_specs()),
          is_binary(run_id) and is_binary(host_id),
          do: spec

    usual = specs |> Enum.map(&{&1.ticket.repo_key, host_kind(hosts[&1.host_id])}) |> Enum.uniq() |> Map.new(&{&1, usual_steps(&1, hosts)})

    for spec <- specs do
      host = hosts[spec.host_id]
      events = run_events(spec.ticket.issue_id, spec.run_id)
      steps = steps(spec, events, Map.get(usual, {spec.ticket.repo_key, host_kind(host)}, %{}), now)
      now_step = current_step(steps)

      %{
        id: spec.run_id,
        by: "symphony",
        name: spec.ticket[:identifier] || spec.ticket.issue_id,
        what: Map.get(@kind_words, to_string(spec[:kind]), "Coding"),
        title: ticket_title(spec.ticket.issue_id),
        repository: spec.ticket.repo_key,
        host_id: spec.host_id,
        vm: host && host.name,
        system: host && Infrastructure.run_system(host, Map.values(hosts)),
        job_vm: false,
        step: now_step.title,
        step_seconds: now_step.seconds || 0,
        usual_seconds: now_step.usual_seconds,
        slow: now_step.slow,
        total_seconds: since(dispatched_at(events), now),
        steps: steps,
        issue_id: spec.ticket.issue_id,
        url: nil
      }
    end
  end

  # The step under way, else the next to come, else the last one done.
  defp current_step(steps), do: Enum.find(steps, &(&1.state == "now")) || Enum.find(steps, &(&1.state == "next")) || List.last(steps)

  defp run_events(issue_id, run_id), do: List.wrap(TicketEvents.query(issue_id, types: @step_types, run_id: run_id, limit: :all))

  defp dispatched_at(events), do: Enum.find_value(events, &(&1.type == "run.dispatched" && &1.at))

  defp ticket_title(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      %{} = record -> Map.get(record, :title)
      _none -> nil
    end
  end

  # The run's set-up (from its dispatch to its first step), then each step of its list, done, under way or to come. The
  # step the run's newest event names is where it is: the ones before it are done, and the ones after it are to come,
  # also when they ran before a check sent the run back.
  defp steps(spec, events, usual, now) do
    listed = listed_steps(spec)
    spans = spans(events)
    newest = Enum.find_value(Enum.reverse(events), &(&1.type != "run.dispatched" && &1.payload.step_id))
    reached = Enum.find_index(listed, fn {id, _title} -> id == newest end) || -1
    dispatched = dispatched_at(events)

    steps =
      for {{id, title}, index} <- Enum.with_index(listed) do
        span = if index <= reached, do: Map.get(spans, id, {nil, nil})
        step(title, span, usual[id], now)
      end

    [step(@setup, dispatched && {dispatched, first_start(events)}, usual[@setup], now) | steps]
  end

  defp listed_steps(spec) do
    for step <- List.wrap(spec[:steps]), id = step[:id] || step["id"], do: {id, step[:title] || step["title"] || id}
  end

  # When each step last started and ended, by its id: no end while it is under way. A step that ended without a start of
  # its own (skipped, or with nothing to run) keeps the time it took when it last ran, and has none (`{nil, nil}`) when
  # it never did.
  defp spans(events) do
    Enum.reduce(events, %{}, fn
      %{type: "step.started", payload: %{step_id: id}, at: at}, spans ->
        Map.put(spans, id, {at, nil})

      %{type: "step.completed", payload: %{step_id: id}, at: at}, spans ->
        Map.update(spans, id, {nil, nil}, &ended(&1, at))

      _dispatched, spans ->
        spans
    end)
  end

  defp ended({%DateTime{} = started, nil}, at), do: {started, at}
  defp ended(span, _at), do: span

  defp first_start(events), do: Enum.find_value(events, &(&1.type == "step.started" && &1.at))

  defp step(title, nil, usual, _now), do: untimed_step(title, usual, "next")
  defp step(title, {nil, nil}, usual, _now), do: untimed_step(title, usual, "done")

  defp step(title, {started, ended}, usual, now) do
    seconds = since(started, ended || now)
    state = if ended, do: "done", else: "now"
    %{title: title, seconds: seconds, usual_seconds: usual, state: state, slow: slow?(seconds, usual)}
  end

  defp untimed_step(title, usual, state) do
    %{title: title, seconds: nil, usual_seconds: usual, state: state, slow: false}
  end

  defp slow?(_seconds, nil), do: false
  defp slow?(seconds, usual), do: seconds > usual * @slow_at

  # The usual seconds of each step of `repo_key`'s runs on a host of `kind`: the median of the last of each, by its id
  # (the set-up by its title), from the repository's most recently updated tickets, the only ones read out of the store.
  defp usual_steps({repo_key, kind}, hosts) do
    durations =
      for %{issue_id: issue_id} <- repo_key |> RunStore.list_recent_ticket_states(@usual_from_tickets) |> List.wrap(),
          {_run_id, events} <- issue_id |> TicketEvents.query(types: @step_types, limit: :all) |> List.wrap() |> Enum.group_by(& &1.run_id),
          run_kind(events, hosts) == kind,
          duration <- run_durations(events),
          do: duration

    durations
    |> Enum.group_by(&elem(&1, 0), &Tuple.delete_at(&1, 0))
    |> Map.new(fn {id, ended} -> {id, ended |> Enum.sort_by(&elem(&1, 0), DateTime) |> Enum.take(-@usual_of) |> Enum.map(&elem(&1, 1)) |> median()} end)
  end

  defp run_kind(events, hosts) do
    case Enum.find(events, &(&1.type == "run.dispatched")) do
      %{payload: %{host_id: host_id}} -> host_kind(hosts[host_id])
      _none -> nil
    end
  end

  # Each time a run ended a step it had started, and its set-up once its first step started: `{id, ended at, seconds}`.
  defp run_durations(events) do
    {steps, _under_way} =
      Enum.flat_map_reduce(events, %{}, fn
        %{type: "step.started", payload: %{step_id: id}, at: at}, under_way ->
          {[], Map.put(under_way, id, at)}

        %{type: "step.completed", payload: %{step_id: id}, at: at}, under_way ->
          {started, under_way} = Map.pop(under_way, id)
          {if(started, do: [{id, at, since(started, at)}], else: []), under_way}

        _dispatched, under_way ->
          {[], under_way}
      end)

    case {dispatched_at(events), first_start(events)} do
      {%DateTime{} = dispatched, %DateTime{} = first} -> [{@setup, first, since(dispatched, first)} | steps]
      _not_both -> steps
    end
  end

  @doc """
  The newest picture run `run_id`'s QA pass kept (a `screenshot` artifact of the run), nil when it kept none or
  Symphony keeps no spec of the run: what a Linux VM's Watch window shows, the VM having no desktop to watch live.
  """
  @spec latest_picture(String.t()) :: %{artifact_id: String.t(), captured_at: DateTime.t()} | nil
  def latest_picture(run_id) when is_binary(run_id) do
    with %{ticket: %{repo_key: repo_key, issue_id: issue_id}} <- RunStore.get_run_spec(run_id),
         [_one | _more] = pictures <- run_pictures(repo_key, issue_id, run_id) do
      newest = Enum.max_by(pictures, & &1.captured_at, DateTime)
      %{artifact_id: newest.id, captured_at: newest.captured_at}
    else
      _none -> nil
    end
  end

  # A list that could not be read (an error, wrapped in a list) holds no picture.
  defp run_pictures(repo_key, issue_id, run_id) do
    artifacts = List.wrap(Artifacts.list(repo_key: repo_key, issue_id: issue_id, expired: false))
    for %{kind: "screenshot", run_id: ^run_id} = picture <- artifacts, do: picture
  end

  @doc "The median of `seconds`, nil for none."
  @spec median([number()]) :: non_neg_integer() | nil
  def median([]), do: nil

  def median(seconds) do
    sorted = Enum.sort(seconds)
    middle = div(length(sorted), 2)
    if rem(length(sorted), 2) == 1, do: Enum.at(sorted, middle), else: div(Enum.at(sorted, middle - 1) + Enum.at(sorted, middle), 2)
  end

  defp host_kind(%{last_report: %{"capacity" => %{"host_kind" => kind}}}), do: kind
  defp host_kind(_host), do: nil

  # ---------- GitHub jobs ----------

  defp jobs(hosts, now) do
    {jobs, runners} = Store.read(fn -> {Store.all(GitHubJob), Store.all(Runner)} end)
    on = for %{github_job_id: job_id} = runner <- runners, job_id != nil, into: %{}, do: {job_id, runner}

    for %{state: "in_progress"} = job <- jobs, %{host_id: host_id} = runner <- List.wrap(on[job.github_job_id]), is_binary(host_id) do
      seconds = since(parse(job.started_at), now)
      usual = jobs |> past_jobs(job) |> Enum.take(-@usual_of) |> Enum.map(&since(parse(&1.started_at), parse(&1.completed_at))) |> median()
      step = %{title: job.name, seconds: seconds, usual_seconds: usual, state: "now", slow: slow?(seconds, usual)}

      %{
        id: job.id,
        by: "github",
        name: job.workflow || job.name,
        what: "Job",
        title: job.head_branch,
        repository: job.repository_id,
        host_id: host_id,
        vm: job_vm(hosts[host_id], runner) || (hosts[host_id] && hosts[host_id].name),
        system: hosts[host_id] && Infrastructure.run_system(hosts[host_id], Map.values(hosts)),
        job_vm: job_vm(hosts[host_id], runner) != nil,
        step: job.name,
        step_seconds: seconds,
        usual_seconds: usual,
        slow: step.slow,
        total_seconds: seconds,
        steps: [step],
        issue_id: nil,
        url: job.url
      }
    end
  end

  # A Mac runs a job in the job VM of its repository, which its own agent names (`symphony-job-<repository>`): no
  # agent of Symphony's is in it.
  defp job_vm(%{kind: "machine"}, %{repository_id: repository}) when is_binary(repository), do: "symphony-job-" <> repository
  defp job_vm(_host, _runner), do: nil

  # The same job ended before, on a runner of the same labels: oldest first.
  defp past_jobs(jobs, job) do
    jobs
    |> Enum.filter(&(&1.state == "completed" and same_job?(&1, job) and is_binary(&1.started_at) and is_binary(&1.completed_at)))
    |> Enum.sort_by(& &1.completed_at)
  end

  defp same_job?(past, job), do: past.repository_id == job.repository_id and past.name == job.name and past.labels == job.labels

  defp jobs_waiting(job_waits, now) do
    # A job kept only because a runner of Symphony's would fit it, as a fork's asking for `self-hosted`, waits for
    # none here.
    for %{state: "queued"} = job <- Store.read(fn -> Store.all(GitHubJob) end), Jobs.host_kind(job.labels) do
      %{
        id: job.id,
        by: "github",
        name: job.workflow || job.name,
        what: "Job",
        title: job.head_branch,
        why: Map.get(job_waits, job.id) || "A runner is on its way",
        behind: nil,
        waiting_seconds: since(parse(job.queued_at), now)
      }
    end
  end

  # ---------- Tickets waiting ----------

  defp tickets_waiting(snapshot, now) do
    behind = behind_by_issue(Map.get(snapshot, :dispatch_order))
    slot = snapshot |> Map.get(:slot_waiting) |> entries()
    held = snapshot |> Map.get(:dispatch_skipped) |> entries() |> Enum.filter(&(Map.get(&1, :gate) in HostHold.gates()))

    for entry <- slot ++ held do
      %{
        id: entry.issue_id,
        by: "symphony",
        name: Map.get(entry, :identifier) || entry.issue_id,
        what: "Ticket",
        title: Map.get(entry, :title),
        why: entry.reason,
        behind: behind[entry.issue_id],
        waiting_seconds: since(Map.get(entry, :since), now)
      }
    end
  end

  # The orchestrator keeps them by issue; its published snapshot lists them, each with its issue.
  defp entries(%{} = by_issue), do: for({issue_id, entry} <- by_issue, do: Map.put(entry, :issue_id, issue_id))
  defp entries(list) when is_list(list), do: list
  defp entries(_none), do: []

  defp behind_by_issue(%{entries: entries}) when is_list(entries) do
    for %{issue_id: issue_id, behind: behind} <- entries, is_binary(behind), into: %{}, do: {issue_id, behind}
  end

  defp behind_by_issue(_none), do: %{}

  # ---------- Times ----------

  defp parse(nil), do: nil

  # GitHub's and the store's times are ISO 8601.
  defp parse(at) when is_binary(at), do: at |> DateTime.from_iso8601() |> elem(1)

  defp since(%DateTime{} = from, %DateTime{} = to), do: max(DateTime.diff(to, from), 0)
  defp since(_unknown, _to), do: 0
end
