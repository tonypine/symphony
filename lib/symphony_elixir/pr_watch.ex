defmodule SymphonyElixir.PrWatch do
  @moduledoc """
  The PR and CI watcher (`docs/pr-ci-decisions.md`): one `SymphonyElixir.PrWatch.Repo` per
  repository whose pull requests are polled (`pull_requests` polling on). Each tick it reads its
  watched tickets' PRs, decides what each one's phase and PR facts call for
  (`SymphonyElixir.PrDecision.decide/1`), applies it (`SymphonyElixir.PrDecision.Apply`) and keeps
  the facts, the decision and the attempts on the ticket's state record (`TicketState.pr_watch`).

  The rest of Symphony reads that record through this module: the orchestrator's dispatch gates
  (`dispatch_reason/2`), a CI Fix run's prompt (`pending_ci_failure/2`, `pending_pr_conflict/2`),
  an agent's view of the open PRs that share its files (`open_pr_overlap/2`), and the state API's
  landing waits, auto-merge list, red base branches (`red_bases/1`), silent waits
  (`silent_waits/1`) and rate limit (`rate_limit/1`). Check Now (`check/2`) makes a ticket's
  watcher read and decide at once.
  """

  use Supervisor

  alias SymphonyElixir.{CiFix, Config, IdlePark, LandingOrder, RunStore, TicketJourney, TicketState}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.PrWatch.{Attempts, Competitors, Repo, SilentWait}

  @registry SymphonyElixir.Repo.Registry

  @doc """
  Starts a watcher for each repository in `opts[:repo_keys]`; the first one also reads the app
  repository's newest release (`SymphonyElixir.PrWatch.Release`). The other `opts` go to each
  `SymphonyElixir.PrWatch.Repo`.
  """
  @spec start_link(keyword()) :: Supervisor.on_start()
  def start_link(opts) do
    Supervisor.start_link(__MODULE__, opts, name: Keyword.get(opts, :name, __MODULE__))
  end

  @impl true
  def init(opts) do
    repo_opts = Keyword.drop(opts, [:name, :repo_keys])

    # One watcher reads the app repository's newest release, on its own timed tick.
    opts
    |> Keyword.fetch!(:repo_keys)
    |> Enum.with_index()
    |> Enum.map(fn {repo_key, index} -> {Repo, Keyword.merge(repo_opts, repo_key: repo_key, app_release: index == 0)} end)
    |> Supervisor.init(strategy: :one_for_one)
  end

  @doc """
  Asks every running watcher to tick now, so a ticket that just entered `Merging` lands, or a base
  branch that moved updates the PRs behind it, without waiting for the timer.
  """
  @spec poll_now() :: :ok
  def poll_now, do: Enum.each(running_watchers(), &Repo.poll_now/1)

  @doc """
  Asks the watcher of `repo_key` to read the ticket's PR now, as a confirm read does, because
  Symphony itself changed something its decision reads and no GitHub event will report it: a move,
  or a run's end. A no-op without a watcher, or for a ticket it doesn't follow.
  """
  @spec read_ticket(String.t() | nil, String.t()) :: :ok
  def read_ticket(repo_key, issue_id) when is_binary(repo_key) and repo_key != "" do
    if Process.whereis(@registry), do: Repo.read_ticket(Repo.name(repo_key), issue_id), else: :ok
  end

  def read_ticket(_repo_key, _issue_id), do: :ok

  @doc """
  Check Now: makes the watcher of `issue_identifier`'s repository read and decide at once, and
  returns the ticket's state record with the new decision. A ticket the watcher has no record of yet
  (it just entered a watched phase) is looked for after every running watcher ticks.
  `{:error, :not_watched}` when the watcher still doesn't watch it, `{:error, :watcher_not_running}`
  when its repository's watcher isn't running, and the tick's error when it failed. `opts`:
  `:run_store`, `:repo_key` and `:timeout`.
  """
  @spec check(String.t(), keyword()) :: {:ok, TicketState.t()} | {:error, term()}
  def check(issue_identifier, opts \\ []) when is_binary(issue_identifier) do
    timeout = Keyword.get(opts, :timeout, 120_000)

    case find_record(issue_identifier, opts) do
      %{repo_key: repo_key} ->
        with {:ok, _summary} <- poll(GenServer.whereis(Repo.name(repo_key)), timeout), do: found(issue_identifier, opts)

      nil ->
        Enum.each(running_watchers(), &Repo.poll(&1, timeout))
        found(issue_identifier, opts)
    end
  end

  defp poll(nil, _timeout), do: {:error, :watcher_not_running}
  defp poll(pid, timeout), do: Repo.poll(pid, timeout)

  defp found(issue_identifier, opts) do
    case find_record(issue_identifier, opts) do
      %{} = record -> {:ok, record}
      nil -> {:error, :not_watched}
    end
  end

  defp find_record(issue_identifier, opts), do: opts |> records() |> Enum.find(&(&1.issue_identifier == issue_identifier))

  defp running_watchers do
    if Process.whereis(@registry), do: Registry.select(@registry, [{{{:pr_watch, :_}, :"$1", :_}, [], [:"$1"]}]), else: []
  end

  @doc """
  Every watched ticket that waits silently (`SymphonyElixir.PrWatch.SilentWait`): its phase, since
  when, the watcher's last rule, the bound that passed (nil when it is only quiet) and why. A ticket
  an idle run held in its phase (`SymphonyElixir.IdlePark`) is listed too, with the hold's reason and
  since when it is held: nothing is under way on it and it may wait on a person. That goes for a held
  ticket the watcher doesn't watch, such as a plan parent with no PR, whose entry gives its record's
  phase and no PR or rule, while it is not terminal.
  """
  @spec silent_waits(keyword()) :: [map()]
  def silent_waits(opts \\ []) do
    records = all_records(opts)

    silent =
      for %{pr_watch: %{silent: silent}} = record <- records, SilentWait.listed?(silent) do
        silent_entry(record, silent.since, silent.bound, silent.reason)
      end

    held =
      for record <- records, %{set_at: %DateTime{} = since, text: text} <- [IdlePark.reason(record)], not terminal?(record) do
        silent_entry(record, since, IdlePark.silent_bound(), text)
      end

    Enum.sort_by(silent ++ held, &{DateTime.to_unix(&1.since, :microsecond), &1.issue_identifier || &1.issue_id || ""})
  end

  defp silent_entry(record, since, bound, reason) do
    {phase, pr_url, rule} = silent_place(record)

    %{
      issue_id: record.issue_id,
      issue_identifier: record.issue_identifier,
      repo_key: record.repo_key,
      phase: phase,
      pr_url: pr_url,
      since: since,
      rule: rule,
      bound: bound,
      reason: reason
    }
  end

  defp silent_place(%{pr_watch: nil, phase: phase}), do: {phase_key(phase), nil, nil}
  defp silent_place(%{pr_watch: watch}), do: {watch.stay || watch.facts.phase, watch.pr_url, watch.decision && watch.decision.rule}

  # The record's phase in the words of the watcher's: `In Progress` is `in_progress`.
  defp phase_key(nil), do: nil
  defp phase_key(phase), do: phase |> normalize() |> String.replace(" ", "_")

  # A ticket closed while it was held keeps its reason, and nobody is left to act on it.
  defp terminal?(%{repo_key: repo_key, phase: phase}) do
    case Config.settings_for_repo(repo_key) do
      {:ok, settings} -> Enum.any?(settings.tracker.terminal_states, &same_state?(phase, &1))
      {:error, _reason} -> false
    end
  end

  @doc """
  GitHub's rate limit as the newest read that reported it left it: requests remaining, the window's
  limit and when it resets. Nil before any read reported one.
  """
  @spec rate_limit(keyword()) :: map() | nil
  def rate_limit(opts \\ []) do
    opts
    |> records()
    |> Enum.filter(&match?(%{pr_watch: %{rate_limit: %{}, read_at: %DateTime{}}}, &1))
    |> Enum.max_by(& &1.pr_watch.read_at, DateTime, fn -> nil end)
    |> case do
      nil -> nil
      %{pr_watch: watch} -> watch.rate_limit
    end
  end

  @doc """
  The watcher's record of the issue's PR (`TicketState.pr_watch`), read from the ticket's one
  record, or nil when it doesn't watch it. `opts`: `:run_store`.
  """
  @spec watch(String.t() | nil, keyword()) :: TicketState.pr_watch() | nil
  def watch(issue_id, opts \\ []), do: if(is_binary(issue_id), do: find_watch(issue_id, opts))

  defp find_watch(issue_id, opts) do
    case store(opts).get_ticket_state(issue_id) do
      %{} = record -> TicketState.pr_watch(record)
      _none -> nil
    end
  end

  @doc """
  Why the orchestrator must not start a run for `issue` now, from the watcher's decision on it, or
  nil when it may. Only the phases whose run waits on the PR are gated: `Code Review` and `QA` run
  on a decision to `dispatch` (a conflict-free PR, whatever CI says; a head red on a failure of its own is rerun or fixed before QA), and `Merging`, with auto-merge on,
  runs only the landing agent the decision hands it to (`land_agent`); one with no PR waits for a
  person's answer (R6). A ticket the watcher hasn't decided on yet waits for it. `CI Fix` runs unless
  the decision waits on CI or reruns a check (R19, R22, R23, R24, U2), or the only failure is
  Symphony's runner's (R19c): with its checks still to report there is nothing to repair yet, and the next decision returns the ticket (R25) or sends a fix run
  (R14, R21). Nor on a decision made while the ticket was paused (R4), which says nothing of its PR: the pause may have
  ended because the checks went green. Nor while GitHub has yet to say whether the PR can merge (R16) with no fix pending on
  it: the next read says whether there is a conflict to fix. A fix pending on the head (decided, its
  run not ended) still starts its run, but once that run ended the decision is older than its end: the watcher's next read
  settles it first. With no decision on it, a CI Fix run still starts. In every
  one of these phases a decision that waits for a slot (`waits_for_slot?/1`) holds the run back.
  A review or QA run doesn't start either on a decision older than the plan the code is behind
  (`SymphonyElixir.TicketJourney.outdated/1`): the watcher's next read sends the ticket to Rework (R9a).
  """
  @spec dispatch_reason(Issue.t(), map()) :: String.t() | nil
  def dispatch_reason(%Issue{} = issue, settings) do
    case gated_phase(issue.state, settings) do
      nil -> nil
      phase -> gate(phase, watch(issue.id, repo_opts(issue))) || ended_fix_gate(phase, issue) || outdated_gate(phase, issue)
    end
  end

  defp ended_fix_gate(:ci_fix, %Issue{id: issue_id} = issue) do
    with %{} = record <- store(repo_opts(issue)).get_ticket_state(issue_id),
         %{attempts: attempts} <- TicketState.pr_watch(record),
         true <- Attempts.pending_run_ended?(attempts, TicketState.fix_runs(record)) do
      "its last CI Fix run ended; the PR watcher reads its PR first"
    else
      _no_ended_run -> nil
    end
  end

  defp ended_fix_gate(_phase, _issue), do: nil

  defp outdated_gate(:review, %Issue{id: issue_id}) do
    if TicketJourney.outdated(issue_id), do: "what is asked changed since the code was written; the PR watcher reads it first"
  end

  defp outdated_gate(_phase, _issue), do: nil

  defp gated_phase(state, settings) when is_binary(state) do
    cond do
      same_state?(state, settings.tracker.code_review_state) -> :review
      same_state?(state, settings.tracker.qa_state) -> :review
      CiFix.in_state?(state, settings) -> :ci_fix
      same_state?(state, "Merging") and SymphonyElixir.AutoMerge.enabled?(settings) -> :landing
      true -> nil
    end
  end

  defp gated_phase(_state, _settings), do: nil

  # Made under a pause, the decision says nothing of the PR: once the pause is off, the watcher reads the PR first.
  defp gate(:ci_fix, %{decision: %{rule: "R4"}}), do: "its pause just ended; the PR watcher reads its PR first"

  # A decision the watcher holds back for a slot holds the run back in every gated phase: the
  # orchestrator gives the ticket its slot first, and the watcher acts on its next read.
  defp gate(_phase, %{decision: %{args: %{withheld: _kind}, reason: reason, rule: rule}}), do: "the PR watcher (#{rule}): #{reason}"

  defp gate(:ci_fix, %{decision: %{reason: reason, rule: rule} = decision} = watch) do
    fix_pending? = not is_nil(Attempts.normalize(watch[:attempts]).pending)
    waits? = CiFix.waits_on_ci?(decision) or rule == "R19c" or (rule == "R16" and not fix_pending?)
    if waits?, do: "the PR watcher (#{rule}): #{reason}"
  end

  defp gate(:ci_fix, _watch), do: nil
  defp gate(_phase, nil), do: "the PR watcher hasn't read its PR yet"
  defp gate(_phase, %{decision: nil}), do: "the PR watcher hasn't decided on its PR yet"
  defp gate(:review, %{decision: %{kind: :dispatch}}), do: nil
  defp gate(:landing, %{decision: %{kind: :land_agent}}), do: nil
  defp gate(_phase, %{decision: %{reason: reason, rule: rule}}), do: "the PR watcher (#{rule}): #{reason}"

  @doc """
  Whether the watcher's decision on a ticket (`watch/2`) waits for the ticket to take a slot: the
  ticket holds none, and the decision holds back what the watcher would do on its PR
  (`SymphonyElixir.PrWatch.Repo`).
  """
  @spec waits_for_slot?(map() | nil) :: boolean()
  def waits_for_slot?(%{decision: %{args: %{withheld: _kind}}}), do: true
  def waits_for_slot?(_watch), do: false

  @doc """
  Whether `head` still has its one rerun to come after the CI Fix run sent on it: the run was sent for
  tests that failed for the first time on the PR, with no rerun first
  (`SymphonyElixir.PrDecision.Facts`, `new_test_failure`). A record of another head, or no record, has none.
  """
  @spec rerun_after_fix?(String.t() | nil, String.t() | nil, keyword()) :: boolean()
  def rerun_after_fix?(issue_id, head, opts \\ []) do
    watch = watch(issue_id, opts)
    is_binary(head) and match?(%{head_sha: ^head, facts: %{new_test_failure: true, rerun_done: false}}, watch)
  end

  @doc """
  Whether the watcher's newest read of the issue's PR found `head` red on a failure of its own
  (`red_kind: :failure`), which is rerun or fixed before QA walks it (`SymphonyElixir.PrDecision`). Any
  other red (a cancelled run, a check red on the base too, a workflow run still going) is not. A record
  of another head, or no record, says nothing about it.
  """
  @spec failed_on?(String.t() | nil, String.t() | nil, keyword()) :: boolean()
  def failed_on?(issue_id, head, opts \\ []) do
    is_binary(head) and match?(%{head_sha: ^head, facts: %{ci: :red, red_kind: :failure}}, watch(issue_id, opts))
  end

  @doc """
  The red head's failure a CI Fix run was sent for, as its prompt renders it (the failed checks,
  their log and whether the PR was approved), or nil once the head is green or the watcher doesn't
  watch the ticket.
  """
  @spec pending_ci_failure(String.t() | nil, keyword()) :: map() | nil
  def pending_ci_failure(issue_id, opts \\ []), do: fix(issue_id, :ci_failure, opts)

  @doc """
  The CI failure a run on the ticket is told: the one a CI Fix run was sent for
  (`pending_ci_failure/2`), else, for a Rework run answering a QA fail, the failure of the head QA
  failed when CI rejected that head too: one run answers both.
  """
  @spec ci_failure_for_run(String.t() | nil, keyword()) :: map() | nil
  def ci_failure_for_run(issue_id, opts \\ []), do: pending_ci_failure(issue_id, opts) || failure_with_qa_fail(issue_id, opts)

  defp failure_with_qa_fail(issue_id, opts) do
    with true <- is_binary(issue_id),
         %{} = record <- store(opts).get_ticket_state(issue_id),
         true <- same_state?(record.phase, "Rework"),
         %{head_sha: head, qa_head_failure: %{commit_sha: head} = failure} <- TicketState.pr_watch(record),
         true <- TicketState.qa_failed?(record, head) do
      failure
    else
      _none -> nil
    end
  end

  @doc "The conflict a CI Fix run was sent for, as its prompt renders it, or nil once it is resolved."
  @spec pending_pr_conflict(String.t() | nil, keyword()) :: map() | nil
  def pending_pr_conflict(issue_id, opts \\ []), do: fix(issue_id, :pr_conflict, opts)

  defp fix(issue_id, kind, opts) do
    case watch(issue_id, opts) do
      %{fix: fix} -> Map.get(fix, kind)
      nil -> nil
    end
  end

  @doc """
  Whether the rerun the watcher started on `head` has not reported yet, so a read of that head
  that looks green is still running (`SymphonyElixir.PrWatch.Attempts.rerun_pending?/2`).
  `check_names` are the checks the read shows.
  """
  @spec rerun_pending?(String.t() | nil, String.t() | nil, [String.t()], keyword()) :: boolean()
  def rerun_pending?(issue_id, head, check_names, opts \\ []) do
    case watch(issue_id, opts) do
      %{attempts: attempts} -> Attempts.rerun_pending?(attempts, %{head_sha: head, check_names: check_names})
      nil -> false
    end
  end

  @doc """
  The other open PRs the watcher reads, for an agent's first prompt: with the issue's own PR read,
  the ones that share files with it (`shared`) and the one it waits for; without it (no PR yet),
  every other open PR and the files it changes (`open`). Nil when there are none.
  """
  @spec open_pr_overlap(String.t(), keyword()) :: map() | nil
  def open_pr_overlap(issue_id, opts \\ []) when is_binary(issue_id) do
    {own, others} =
      opts
      |> landing_records()
      |> Enum.filter(&match?(%{landing: %{files: [_ | _]}}, &1))
      |> Enum.split_with(&(&1.issue_id == issue_id))

    case {own, others} do
      {_own, []} -> nil
      {[%{landing: landing} | _], others} -> overlap_with(landing, others)
      {[], others} -> %{waits_for: nil, shared: [], open: Enum.map(others, &overlap_entry(&1, &1.landing.files))}
    end
  end

  defp overlap_with(landing, others) do
    shared =
      for record <- others, files = LandingOrder.shared_files(landing.files, record.landing.files), files != [] do
        overlap_entry(record, files)
      end

    if shared == [], do: nil, else: %{waits_for: landing.waits_for, shared: shared, open: []}
  end

  defp overlap_entry(record, files) do
    %{issue_identifier: record.issue_identifier, state: record.landing.state, pr_url: record.pr_url, files: files}
  end

  @doc """
  Every watched PR that waits for another to land first (`SymphonyElixir.LandingOrder`), or waits on
  its competitors (`SymphonyElixir.PrWatch.Competitors`), with the PR it waits for (the first
  competitor, for that wait), how many files they share, and the reason: that wait's, else the one
  the watcher recorded.
  """
  @spec landing_waits(keyword()) :: [map()]
  def landing_waits(opts \\ []) do
    opts
    |> landing_records()
    |> Enum.flat_map(&landing_wait/1)
    |> Enum.sort_by(&(&1.issue_identifier || &1.issue_id || ""))
  end

  defp landing_wait(%{landing: landing, waiting: waiting} = record) do
    case landing.waits_for || held_wait(waiting, record.links) do
      %{} = wait ->
        [
          %{
            issue_id: record.issue_id,
            issue_identifier: record.issue_identifier,
            pr_url: record.pr_url,
            state: landing.state,
            waits_for: Map.take(wait, [:issue_id, :issue_identifier, :pr_url, :state]),
            shared_files: wait.shared_files,
            files: wait.files,
            reason: landing_reason(waiting, record.decision, wait),
            since: landing.waits_since || (waiting && waiting.set_at)
          }
        ]

      nil ->
        []
    end
  end

  # A wait on competitors waits on the ones it recorded, the first of them named.
  defp held_wait(waiting, links) do
    with %{} <- waiting,
         [link | _] <- for(%{released: false} = link <- links, do: link) do
      %{issue_id: link.issue_id, issue_identifier: link.issue_identifier || "PR ##{link.pr_number}", pr_url: link.pr_url, state: nil, shared_files: length(link.files), files: link.files}
    else
      _none -> nil
    end
  end

  # The wait's words when the ticket waits on its competitors; the decision's own words when it is the
  # landing wait; else how the landing order reads.
  defp landing_reason(waiting, decision, wait) do
    cond do
      waiting != nil -> waiting.reason
      match?(%{kind: kind, reason: reason} when kind in [:wait_for_competitors, :wait] and is_binary(reason), decision) -> decision.reason
      true -> LandingOrder.reason(wait)
    end
  end

  @doc """
  The competitors the issue waits on to land, for the state API (`watch.waits_on`): each
  one's ticket (else its PR), its PR, how many files they share and which. Empty without a wait.
  """
  @spec competitor_waits(TicketState.pr_watch() | nil) :: [map()]
  def competitor_waits(%{links: links}) do
    for %{released: false} = link <- links do
      %{identifier: link.issue_identifier || "PR ##{link.pr_number}", kind: "competitor", pr_url: link.pr_url, shared_files: length(link.files), files: link.files}
    end
  end

  def competitor_waits(_watch), do: []

  @doc """
  A person's `Unblock` of the issue's wait on its competitors: the PR watcher of `repo_key` removes the links
  Symphony added and stops waiting on those PRs (`SymphonyElixir.PrWatch.Competitors.release/3`),
  in its own process when it runs. `opts` go to the release when it doesn't.
  """
  @spec release_competitors(String.t(), String.t(), keyword()) :: :ok | {:error, term()}
  def release_competitors(repo_key, issue_id, opts \\ []) do
    if Process.whereis(@registry) && GenServer.whereis(Repo.name(repo_key)),
      do: Repo.release(Repo.name(repo_key), issue_id),
      else: Competitors.release(repo_key, issue_id, opts)
  end

  @doc """
  Every check red on a base branch that holds watched PRs (R23), once per base and check: the base,
  the check and the tickets waiting for it to go green, for the state API. It clears by itself once
  the base is green and no PR waits on it.
  """
  @spec red_bases(keyword()) :: [map()]
  def red_bases(opts \\ []) do
    opts
    |> records()
    |> Enum.filter(&match?(%{pr_watch: %{decision: %{rule: "R23"}}}, &1))
    |> Enum.group_by(fn %{pr_watch: %{facts: facts}} -> {facts.base_ref, facts.failing_check} end)
    |> Enum.map(fn {{base, check}, records} ->
      %{base: base, check: check, issue_identifiers: records |> Enum.map(&(&1.issue_identifier || &1.issue_id)) |> Enum.sort()}
    end)
    |> Enum.sort_by(&{&1.base || "", &1.check || ""})
  end

  @doc """
  Every watched `Merging` PR, with whether GitHub auto-merge is on and what the watcher decided, for
  the dashboard.
  """
  @spec auto_merge_statuses(keyword()) :: [map()]
  def auto_merge_statuses(opts \\ []) do
    opts
    |> records()
    |> Enum.filter(&match?(%{pr_watch: %{facts: %{phase: :merging}}}, &1))
    |> Enum.map(fn %{pr_watch: watch} = record ->
      %{
        issue_id: record.issue_id,
        issue_identifier: record.issue_identifier,
        pr_url: watch.pr_url,
        state: Atom.to_string(watch.facts.auto_merge),
        head_sha: watch.head_sha,
        status: watch.decision && watch.decision.reason,
        updated_at: watch.read_at
      }
    end)
    |> Enum.sort_by(&(&1.issue_identifier || &1.issue_id || ""))
  end

  defp landing_records(opts) do
    for %{pr_watch: %{landing: %{} = landing} = watch} = record <- records(opts) do
      %{
        issue_id: record.issue_id,
        issue_identifier: record.issue_identifier,
        pr_url: watch.pr_url,
        landing: landing,
        decision: watch.decision,
        waiting: Competitors.waiting(record),
        links: watch.links
      }
    end
  end

  # The watched records: the store hands out only the ones that hold the watcher's facts.
  defp records(opts), do: opts |> read_records(:list_watched_ticket_states) |> Enum.filter(& &1.pr_watch)

  defp all_records(opts), do: read_records(opts, :list_ticket_states)

  defp read_records(opts, read) do
    store = store(opts)

    Enum.flat_map(repo_keys(opts), fn repo_key ->
      case apply(store, read, [repo_key]) do
        records when is_list(records) -> Enum.map(records, &TicketState.normalize/1)
        {:error, _reason} -> []
      end
    end)
  end

  defp repo_keys(opts) do
    case Keyword.fetch(opts, :repo_key) do
      {:ok, repo_key} when is_binary(repo_key) and repo_key != "" ->
        [repo_key]

      # A configuration that can't be read has no repository to search.
      _none ->
        for {:ok, repos} <- [Config.repos()], %{name: name} <- repos, name not in [nil, ""], do: name
    end
  end

  defp repo_opts(%Issue{repo_key: repo_key}) when is_binary(repo_key) and repo_key != "", do: [repo_key: repo_key]
  defp repo_opts(_issue), do: []

  defp store(opts), do: Keyword.get(opts, :run_store, RunStore)

  defp same_state?(state, name), do: normalize(state) == normalize(name)

  defp normalize(name), do: name |> to_string() |> String.trim() |> String.downcase()
end
