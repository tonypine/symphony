defmodule SymphonyElixir.TicketObservation do
  @moduledoc """
  Files a ticket Symphony has not seen from what a read of Linear says of it, into its record
  (`SymphonyElixir.TicketState`): the ticket's state as the record's `phase` (unless a move of
  Symphony's already wrote one), its title, description, team, project, labels, priority, assignee,
  sub-issues (each by id, identifier and state), parent, URL, creation time and Linear's
  `updatedAt`. Linear's blocker links are not read: a ticket's dependencies are Symphony's own
  (`depends_on`, written by `SymphonyElixir.RunStore`).

  Linear is only for creating tickets. Once a ticket is filed (its record was observed once:
  `observed_at` is set), no read of Linear changes its record: its phase, labels, priority,
  assignee, sub-issues and everything else change through Symphony only. An observation of a filed
  ticket writes nothing, records no event, announces nothing and asks for no cycle, whatever Linear
  says, a removal included. A filed parent's sub-issues follow its sub-tickets' records
  (`SymphonyElixir.TicketSignals.sync_parent/1`).

  `observe/3` files the ticket under `repo_key`. A filing writes no ledger event. A new record
  filed by a read other than the poll's or a by-id read is announced as
  `{:ticket_record, repo_key, issue_id, :changed, fields}`
  (`SymphonyElixirWeb.ObservabilityPubSub.subscribe_ticket_records/0`), so the orchestrator asks for
  a cycle of its repo at once; the poll's and the by-id reads' filings tell the situation recorder.

  `observe_delivery/2` takes a verified Linear webhook delivery
  (`SymphonyElixir.Linear.Webhook.parse/1`). A delivery about a ticket Symphony holds a record of is
  `:unchanged`: nothing is written. A ticket with no record yet is filed under the one repo whose
  poll scope takes it (`SymphonyElixir.Routing.PollScope`), from a by-id read of it, and asks for a
  poll of that repo at once (`SymphonyElixir.Orchestrator.request_refresh/3`).

  `reconcile_all/3` is the repo poll's: it files the polled tickets Symphony has not seen, then, in
  a task of its own, projects again what the record marks as failed (`pending_projection`: a move of
  Symphony's whose Linear write failed, the pause's labels, the Linear issue of a ticket created in
  Symphony), files from a by-id read the repo's
  records no read observed yet, and captures again a plan's brief whose capture failed. It never
  decides a phase: it re-projects the record's own.

  What each observation did is counted in a public ETS table owned by this server, for the state
  payload: the counts are diagnostic and start again from zero when Symphony restarts. Without the
  server (some tests), counting is a no-op and the summary is all zeros.
  """

  use GenServer

  require Logger

  alias SymphonyElixir.{
    Config,
    DirectorMoves,
    LinearCopy,
    Orchestrator,
    RunStore,
    TicketIssuer,
    TicketRecord,
    TicketSignals,
    TicketState,
    Tracker
  }

  alias SymphonyElixir.Linear.{Issue, Usage, Webhook}
  alias SymphonyElixir.Pauses.Projector
  alias SymphonyElixir.PlanBrief
  alias SymphonyElixir.Routing.{PollScope, Resolver}
  alias SymphonyElixir.Situation.Recorder, as: SituationRecorder
  alias SymphonyElixirWeb.ObservabilityPubSub

  @table __MODULE__
  @outcomes [:updated, :unchanged]
  # The records no read observed yet that one reconcile reads by id: one Linear page.
  @fill_limit 50
  # Well under Linear's 5 s delivery timeout, which also covers the signature check and the relay.
  @delivery_timeout_ms 2_000

  @typedoc "`:updated` when the observation filed the ticket, `:unchanged` when Symphony already holds it."
  @type outcome :: :updated | :unchanged

  @typedoc """
  What `observe_delivery/2` did with a delivery: an observation's outcome, `:unrouted` (no repo, or
  several, would file the ticket) or `:error` (the store or the by-id read failed, or the
  observation crashed or timed out).
  """
  @type delivery_outcome :: outcome() | :unrouted | :error

  @typedoc "How many observations had each outcome."
  @type counts :: %{updated: non_neg_integer(), unchanged: non_neg_integer(), errors: non_neg_integer()}

  @typedoc """
  What the reconciler did since Symphony started: when it last ran, how many failed projections it
  made again, and how many records no read had observed it filed.
  """
  @type reconcile :: %{
          last_run_at: DateTime.t() | nil,
          reapplied: non_neg_integer(),
          unobserved_filled: non_neg_integer()
        }

  @type summary :: %{
          updated: non_neg_integer(),
          unchanged: non_neg_integer(),
          unrouted: non_neg_integer(),
          errors: non_neg_integer(),
          reconcile: reconcile()
        }

  @spec start_link(keyword()) :: GenServer.on_start()
  def start_link(opts) do
    GenServer.start_link(__MODULE__, :ok, Keyword.put_new(opts, :name, __MODULE__))
  end

  @impl true
  def init(:ok) do
    :ets.new(@table, [:named_table, :public, :set, write_concurrency: true])
    {:ok, nil}
  end

  @doc """
  Observes one `issue` of `repo_key`: files it when Symphony holds no filed record of it. `opts`:

  - `:now` — the observation time, defaulting to now
  - `:source` — the read it came from (`t:SymphonyElixir.TicketState.observation_source/0`),
    defaulting to `:poll`
  - `:identity` — what a ticket with no record yet is filed under: `:issued` (the default for a
    read) gives it a Symphony-issued id and the next identifier of the repo's sequence
    (`SymphonyElixir.TicketIssuer`), Linear's id, key and URL kept in its `linear` reference only,
    in one step with the find (`SymphonyElixir.RunStore.file_ticket/4`), so the same issue read
    twice at once files one ticket; `:linear` files it under Linear's id and key, as a ticket that
    existed before Symphony numbered its own (the default for `source: :filed`, the tickets Symphony
    creates in Linear itself, and the QA seed's existing tickets)
  - `:team_keys` — passed to `SymphonyElixir.TicketIssuer.prefix/2`

  A record that already exists keeps its id and its identifier, whatever `:identity` says: nothing
  is renumbered. A repo whose prefix is refused (`{:error, {:prefix_refused, reason}}`) files
  nothing, and the next read tries again.

  The filed record names its parent and sub-issues by their tickets' own ids and identifiers where
  Symphony holds them (through their `linear` references), so links hold between tickets with a
  Linear-given identifier and tickets with a Symphony one.

  Returns `{:ok, :updated}` when the ticket was filed, `{:ok, :unchanged}` when Symphony already
  holds a filed record of it (nothing is written), and `{:error, reason}` when the store refused the
  read or the write.
  """
  @spec observe(String.t(), Issue.t(), keyword()) :: {:ok, outcome()} | {:error, term()}
  def observe(repo_key, %Issue{id: issue_id} = issue, opts \\ []) when is_binary(issue_id) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    source = Keyword.get(opts, :source, :poll)
    identity = Keyword.get(opts, :identity, if(source == :filed, do: :linear, else: :issued))

    result =
      with {:ok, stored} <- read(held_id(issue_id, opts)) do
        if filed?(stored), do: {:ok, :unchanged}, else: file(repo_key, stored, issue, {now, source, identity, opts})
      end

    count(result)
    result
  end

  @doc """
  Files the ticket Symphony itself just created in Linear under `repo_key`, with no read of Linear:
  its record is built from `created` (`t:SymphonyElixir.Tracker.created_issue/0`: the id, identifier
  and URL, and the issue as the create's answer describes it) and from `sent`, what Symphony asked
  for (`title`, `description`, `priority`, `state`, `assignee_id`, and `labels` it set once the
  ticket existed), the answer winning where it holds a value. `parent` (its `identifier` and
  `title`, nil for a ticket of its own) goes on the record, which brings the new ticket into its
  parent's record (`SymphonyElixir.TicketSignals.sync_parent/1`). The record is filed
  (`source: :filed`), so the ticket's own webhook delivery finds it held and reads nothing.
  Returns what `observe/3` returns, or `{:error, :no_record_key}` without a repo key or an id.
  """
  @spec file_created(String.t(), map(), map(), map() | nil) :: {:ok, outcome()} | {:error, term()}
  def file_created(repo_key, %{id: id, identifier: identifier} = created, sent, parent)
      when is_binary(repo_key) and is_binary(id) and is_map(sent) do
    answer = Map.get(created, :issue) || %Issue{}

    known = %{
      url: Map.get(created, :url),
      title: Map.get(sent, :title),
      description: Map.get(sent, :description),
      priority: Map.get(sent, :priority),
      state: Map.get(sent, :state),
      assignee_id: Map.get(sent, :assignee_id),
      created_at: DateTime.utc_now()
    }

    # What the answer holds wins; what Symphony sent fills what it leaves out.
    issue =
      Enum.reduce(known, answer, fn {field, value}, issue ->
        if is_nil(Map.fetch!(issue, field)), do: Map.put(issue, field, value), else: issue
      end)

    labels = Enum.uniq(answer.labels ++ Enum.map(Map.get(sent, :labels, []), &String.downcase/1))
    issue = %{issue | id: id, identifier: identifier, labels: labels, parent: parent, repo_key: repo_key}
    issue = %{issue | sub_issues: [], comments: []}

    observe(repo_key, issue, source: :filed)
  end

  # With no repo key, or no id, there is no record to file it under.
  def file_created(_repo_key, _created, _sent, _parent), do: {:error, :no_record_key}

  @doc """
  Observes what a verified Linear webhook delivery says (`SymphonyElixir.Linear.Webhook.parse/1`).
  An `Issue` create or update about a ticket a configured repo holds a record of is `:unchanged`:
  nothing is written, whatever it carries. A ticket no configured repo has a record of yet (a new
  one) is filed under the one repo whose poll would return it, as
  `SymphonyElixir.Routing.PollScope.route/3` decides from the delivery's fields. A delivery carries
  no sub-issues, so the record is written from a by-id read of the ticket (`:tracker`'s
  `fetch_issue_states_by_ids/1`, default `SymphonyElixir.Tracker`) with `source: :webhook`: it is
  `:updated`, asks the orchestrator for a poll of that repo at once and is announced, so a new
  ticket dispatches from its first delivery. A ticket no repo's scope or several take, or whose
  scope the delivery can't settle, is `:unrouted` and nothing is written: the next poll files it;
  so is one the read doesn't return, and a failed read is `:error`. Any other delivery (a removal
  or a `Comment` one included) is not observed, and gives nil.

  The work runs in a task bounded by `:timeout_ms` (default two seconds, well under the five Linear
  waits for an answer), so a crash or a hang is logged and returned as `:error`, never raised.
  `opts`: `:repos`, `:timeout_ms`, `:orchestrator` (the server asked for the poll, default
  `SymphonyElixir.Orchestrator`), `:tracker`, `:tracker_settings` and `:viewer_id` (those of
  `SymphonyElixir.Routing.PollScope.route/3`), and those of `observe/3`.
  """
  @spec observe_delivery(Webhook.parsed(), keyword()) :: delivery_outcome() | nil
  def observe_delivery(parsed, opts \\ []) do
    if match?({:issue, _action, %Issue{}, _updated_at}, parsed), do: bounded(parsed, opts)
  end

  @doc """
  Files the tickets of the repo poll's read (`issues`) Symphony has not seen, under `repo_key`, oldest
  first, and returns how many had each outcome. Then, in a task of its own (`:task_supervisor`), so
  the caller never waits on Linear:

  - each projection the record marks as failed (`TicketState.pending_projection`) is made again from
    the record as it is right before the write: a phase Symphony owns is written to Linear
    (`Tracker.update_issue_state/2`), the labels, comments and description the pause projector renders
    applied again (`SymphonyElixir.Pauses.Projector.apply/2`), and that mark dropped (counted under
    `reapplied`); a newer mark written meanwhile stays. A projection the poll's issue already shows
    is dropped with no write; one whose phase is no longer Symphony's, or whose ticket an older
    build marked removed, is dropped too; one whose write fails stays for the next run. A ticket
    created in Symphony whose Linear issue is not created yet (its `:linear_issue` mark) has it
    created now (`SymphonyElixir.LinearCopy.create/2`), so it is tried at every poll, and at the
    first poll after a start, until Linear answers.
  - the repo's records no read observed yet (no `observed_at`, not removed, never found
    missing) and the poll did not return are read by id, at most 50 a run, and filed (counted
    under `unobserved_filled`). One Linear does not return (archived or deleted) is marked
    `not_found_at` and not read again.
  - each record in `Plan Review` whose capture of the plan's brief failed (`plan_brief_error`) is
    captured again (`SymphonyElixir.PlanBrief.retry_failed/3`).

  `opts`: `:tracker` (default `SymphonyElixir.Tracker`), `:task_supervisor` (default
  `SymphonyElixir.TaskSupervisor`), and those of `observe/3`.
  """
  @spec reconcile_all(String.t(), [Issue.t()], keyword()) :: counts()
  def reconcile_all(repo_key, issues, opts) when is_binary(repo_key) and is_list(issues) do
    now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
    counts = observe_each(repo_key, issues, opts)
    remember_reconcile(now)
    follow_up(repo_key, issues, opts)
    counts
  end

  @doc """
  Files `issues` that may belong to several repos, such as the PR and CI watcher's read, which
  covers every repo. Each issue goes to the repo it routes to (`SymphonyElixir.Routing.Resolver.with_repo_key/2`;
  an issue that already has a key keeps it), and an issue no repo takes is skipped. `opts`: `:repos`,
  defaulting to the configured repos, and those of `observe/3`. Returns the outcomes across repos.
  """
  @spec observe_routed([Issue.t()], keyword()) :: counts()
  def observe_routed(issues, opts \\ []) when is_list(issues) do
    {repos, opts} = Keyword.pop_lazy(opts, :repos, &configured_repos/0)

    issues
    |> Enum.flat_map(&route(&1, repos))
    |> Enum.group_by(fn {repo_key, _issue} -> repo_key end, fn {_repo_key, issue} -> issue end)
    |> Enum.reduce(empty_summary(), fn {repo_key, repo_issues}, acc ->
      Map.merge(acc, observe_each(repo_key, repo_issues, opts), fn _outcome, left, right -> left + right end)
    end)
  end

  @doc """
  How many observations had each outcome since Symphony started, how many deliveries no single repo
  would file (`unrouted`), and what the reconciler did.
  """
  @spec summary() :: summary()
  def summary do
    entries = :ets.tab2list(@table)

    [:unrouted, :errors | @outcomes]
    |> Map.new(&{&1, lookup(entries, &1, 0)})
    |> Map.put(:reconcile, %{
      last_run_at: lookup(entries, :reconcile_last_run_at, nil),
      reapplied: lookup(entries, :reconcile_reapplied, 0),
      unobserved_filled: lookup(entries, :reconcile_unobserved_filled, 0)
    })
  rescue
    ArgumentError ->
      empty_summary()
      |> Map.put(:unrouted, 0)
      |> Map.put(:reconcile, %{last_run_at: nil, reapplied: 0, unobserved_filled: 0})
  end

  @doc "Forgets every count."
  @spec reset() :: :ok
  def reset do
    :ets.delete_all_objects(@table)
    :ok
  rescue
    ArgumentError -> :ok
  end

  # Oldest first, then by identifier: the tickets this read shows Symphony for the first time join
  # the dispatch queue in that order (`SymphonyElixir.Dispatch.Queue`). A store error is logged with
  # the issue it was for and counted under `errors`; it never stops the others.
  defp observe_each(repo_key, issues, opts) do
    opts = Keyword.put_new_lazy(opts, :ticket_ids, &ticket_ids/0)

    issues
    |> Enum.sort_by(&created_order/1)
    |> Enum.reduce(empty_summary(), fn issue, acc ->
      case observe_issue(repo_key, issue, opts) do
        {:ok, outcome} ->
          Map.update!(acc, outcome, &(&1 + 1))

        {:error, reason} ->
          log_failure(repo_key, issue, reason)
          Map.update!(acc, :errors, &(&1 + 1))
      end
    end)
  end

  defp observe_issue(repo_key, %Issue{id: issue_id} = issue, opts) when is_binary(issue_id), do: observe(repo_key, issue, opts)

  defp observe_issue(_repo_key, _issue, _opts) do
    bump(:errors)
    {:error, :invalid_issue}
  end

  defp remember_reconcile(now) do
    :ets.insert(@table, {:reconcile_last_run_at, now})
  rescue
    ArgumentError -> :ok
  end

  # The reconcile's Linear writes and by-id read, in a task of its own. One that can't start is left
  # to the next run: the marks and the unobserved records stay as they are.
  defp follow_up(repo_key, issues, opts) do
    supervisor = Keyword.get(opts, :task_supervisor, SymphonyElixir.TaskSupervisor)
    polled = for %Issue{id: issue_id} = issue <- issues, is_binary(issue_id), into: %{}, do: {issue_id, issue}
    {:ok, _pid} = Task.Supervisor.start_child(supervisor, fn -> reconcile_records(repo_key, polled, opts) end)
    :ok
  catch
    kind, reason -> Logger.warning("Ticket reconcile: the follow-up did not start repo_key=#{repo_key}: #{inspect({kind, reason})}")
  end

  defp reconcile_records(repo_key, polled, opts) do
    case RunStore.list_ticket_states(repo_key) do
      records when is_list(records) ->
        tracker = Keyword.get(opts, :tracker, Tracker)
        records = Enum.map(records, &TicketState.normalize/1)

        # A question's request comment is the pause projector's to post, once (its `:pause` mark), so
        # a mark of the comment alone writes nothing here.
        for record <- records,
            mark <- record.pending_projection,
            mark.type != :question_comment,
            do: reproject(repo_key, record.issue_id, TicketState.projection_of(mark), Map.get(polled, record.issue_id), tracker)

        fill_unobserved(repo_key, records, polled, tracker, opts)
        PlanBrief.retry_failed(repo_key, records, [])

      {:error, reason} ->
        Logger.warning("Ticket reconcile: the records could not be read repo_key=#{repo_key}: #{inspect(reason)}")
    end

    :ok
  end

  # Makes a failed projection again from the record's truth, unless the poll already shows it or it
  # no longer applies, and drops its mark once Linear holds it. The record is read again right before
  # the write, so a move or a pause since the run listed the records is the one written; and only that
  # read's mark is dropped, so a mark written while Linear is written stays for the next run.
  defp reproject(repo_key, issue_id, projection, polled, tracker) do
    with %{} = stored <- RunStore.get_ticket_state(issue_id),
         record = TicketState.normalize(stored),
         %{} = mark <- Enum.find(record.pending_projection, &(TicketState.projection_of(&1) == projection)) do
      case projection_write(record, projection, polled) do
        :none -> TicketSignals.clear_projection(repo_key, issue_id, mark)
        write -> project_again(record, mark, write, tracker)
      end
    else
      # The record is gone or can't be read, or another run dropped the mark: nothing to project now.
      _none -> :ok
    end
  end

  defp project_again(record, mark, write, tracker) do
    case project_write(write, record, tracker) do
      :ok ->
        bump(:reconcile_reapplied)
        TicketSignals.clear_projection(record.repo_key, record.issue_id, mark)

      {:error, reason} ->
        Logger.warning(
          "Ticket reconcile: projecting #{inspect(TicketState.projection_of(mark))} again failed issue_id=#{record.issue_id} " <>
            "issue_identifier=#{record.issue_identifier}: #{inspect(reason)}"
        )
    end
  end

  # The write a mark asks for, or `:none` when there is nothing to write.
  defp projection_write(%{removed_at: %DateTime{}}, _projection, _polled), do: :none

  defp projection_write(record, :phase, polled) do
    cond do
      record.phase_owner != :symphony or not is_binary(record.phase) -> :none
      match?(%Issue{state: state} when state == record.phase, polled) -> :none
      true -> {:state, record.phase}
    end
  end

  # The reply to a question the Director answered while Linear refused it, with its Decisions entry
  # (`SymphonyElixir.DirectorMoves.project_answer/5`); a question no longer answered (reopened) has none.
  defp projection_write(record, {:question_answer, question_id, comment_id}, _polled) do
    case Enum.find(record.questions, &(&1.id == question_id)) do
      %{state: :answered} -> {:answer, question_id, comment_id}
      _not_answered -> :none
    end
  end

  # The labels and section the pause projector renders, from the record as it is now.
  defp projection_write(_record, :pause, _polled), do: :projector

  # The Linear issue of a ticket created in Symphony, created from its record (`SymphonyElixir.LinearCopy`).
  defp projection_write(_record, :linear_issue, _polled), do: :linear_issue

  defp project_write(write, %{issue_id: issue_id} = record, tracker) do
    case write do
      {:state, phase} -> tracker.update_issue_state(issue_id, phase)
      {:answer, question_id, comment_id} -> project_answer(record, question_id, comment_id, tracker)
      :projector -> Projector.apply(record, tracker: tracker)
      :linear_issue -> LinearCopy.create(issue_id, tracker: tracker)
    end
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  defp project_answer(record, question_id, comment_id, tracker),
    do: DirectorMoves.project_answer(record.repo_key, record.issue_id, question_id, comment_id, tracker: tracker)

  # The repo's records no read observed yet, read by id at most `@fill_limit` a run: one request when there
  # are any, none otherwise. A record Linear does not return (archived or deleted) is marked not found
  # and not read again, so the next run reads the next ones.
  defp fill_unobserved(repo_key, records, polled, tracker, opts) do
    ids =
      for %{observed_at: nil, removed_at: nil, not_found_at: nil, issue_id: issue_id} <- records,
          not Map.has_key?(polled, issue_id),
          do: issue_id

    with [_ | _] = ids <- Enum.take(ids, @fill_limit),
         {:ok, issues} <- fetch_by_ids(tracker, ids) do
      counts = observe_each(repo_key, issues, Keyword.put(opts, :source, :by_id))
      bump(:reconcile_unobserved_filled, counts.updated)
      returned = MapSet.new(issues, &TicketRecord.ticket_id_for_linear(&1.id))
      now = Keyword.get_lazy(opts, :now, &DateTime.utc_now/0)
      for issue_id <- ids, not MapSet.member?(returned, issue_id), do: mark_not_found(repo_key, issue_id, now)
      :ok
    else
      [] -> :ok
      {:error, reason} -> Logger.warning("Ticket reconcile: reading the unobserved records failed repo_key=#{repo_key}: #{inspect(reason)}")
    end
  end

  defp mark_not_found(repo_key, issue_id, now) do
    case RunStore.update_ticket_state(issue_id, %{not_found_at: now, updated_at: now}) do
      :ok -> :ok
      {:error, reason} -> Logger.warning("Ticket reconcile: marking a record not found failed issue_id=#{issue_id} repo_key=#{repo_key}: #{inspect(reason)}")
    end
  end

  defp fetch_by_ids(tracker, ids) do
    tracker.fetch_issue_states_by_ids(ids)
  catch
    kind, reason -> {:error, {kind, reason}}
  end

  # The ticket id of every record by its `linear` reference's id, read once for a whole read of
  # Linear, so each issue of a poll is not looked for through every record. nil when the store can't
  # be read: each issue is then looked for on its own.
  defp ticket_ids do
    case RunStore.list_all_ticket_states() do
      records when is_list(records) ->
        for record <- records, linear_id = TicketState.linear_id(record), is_binary(linear_id), into: %{} do
          {linear_id, TicketState.normalize(record).issue_id}
        end

      {:error, _reason} ->
        nil
    end
  end

  # The id of the ticket that stands for the Linear issue: from the read's index, else its own find.
  # An issue the index lacks is new (or was filed since the index was read, which the filing's own
  # find catches).
  defp held_id(linear_id, opts) do
    case Keyword.get(opts, :ticket_ids) do
      %{} = ids -> Map.get(ids, linear_id, linear_id)
      nil -> TicketRecord.ticket_id_for_linear(linear_id)
    end
  end

  # A new ticket under a Symphony-issued identity: the find and the create are one step of the
  # store's, so a record another read filed meanwhile is found, not filed twice.
  defp file(repo_key, nil, %Issue{id: linear_id} = issue, {now, source, :issued, opts}) do
    with {:ok, prefix} <- TicketIssuer.prefix(repo_key, Keyword.take(opts, [:team_keys])) do
      issue = own_links(issue)

      build = fn issued ->
        repo_key
        |> TicketState.new(issued.ticket_id, %{issue_identifier: issued.identifier, references: []})
        |> TicketState.observe(issue, now, source)
      end

      repo_key
      |> RunStore.file_ticket(linear_id, {TicketIssuer.new_ticket_id(), prefix}, build)
      |> file_issued(repo_key, issue, {now, source, :linear, opts})
    end
  end

  # Files the ticket under the id it is stored under, or Linear's: the observed fields of a record a
  # move of Symphony's wrote before any read observed the ticket, whose phase it keeps
  # (`TicketState.observe/4`), or a new record under Linear's id and key. A stored record keeps its
  # own id: the issue's id is its `linear` reference's.
  defp file(repo_key, stored, %Issue{id: linear_id} = issue, {now, source, _identity, _opts}) do
    observed = (stored || TicketState.new(repo_key, linear_id)) |> TicketState.observe(own_links(issue), now, source)

    with {:ok, :updated} <- write(stored, observed), do: filed(stored, observed, source)
  end

  defp file_issued({:ok, {:filed, record}}, _repo_key, _issue, {_now, source, _identity, _opts}),
    do: filed(nil, TicketState.normalize(record), source)

  defp file_issued({:ok, {:held, held}}, repo_key, issue, how), do: file_held(repo_key, held, issue, how)
  defp file_issued({:error, _reason} = error, _repo_key, _issue, _how), do: error

  # A record another read filed meanwhile is held; one a move wrote before any read is filed now.
  defp file_held(_repo_key, %{observed_at: %DateTime{}}, _issue, _how), do: {:ok, :unchanged}
  defp file_held(repo_key, held, issue, how), do: file(repo_key, held, issue, how)

  defp filed(stored, observed, source) do
    issue_id = observed.issue_id
    :ok = TicketSignals.sync_parent(issue_id)
    :ok = TicketSignals.adopt_sub_tickets(issue_id)
    announce({:ok, :updated}, {observed.repo_key, issue_id, changed(stored, observed)}, source)
  end

  # The issue's parent and sub-issues named by their tickets' own identifier and id where Symphony
  # holds them: a read names them by Linear's key and id, which a ticket with a Symphony identifier
  # holds only in its `linear` reference.
  defp own_links(%Issue{parent: parent, sub_issues: sub_issues} = issue) do
    with true <- is_map(parent) or (is_list(sub_issues) and sub_issues != []),
         records when is_list(records) <- RunStore.list_all_ticket_states() do
      records = records |> Enum.map(&TicketState.normalize/1) |> Enum.filter(&(&1.removed_at == nil))
      sub_issues = if is_list(sub_issues), do: Enum.map(sub_issues, &own_sub_issue(&1, records)), else: sub_issues
      %{issue | parent: own_parent(parent, records), sub_issues: sub_issues}
    else
      _none -> issue
    end
  end

  defp own_parent(%{identifier: key} = parent, records) when is_binary(key) do
    case Enum.find(records, &(&1.issue_identifier == key)) || Enum.find(records, &TicketState.known_as?(&1, key)) do
      %{issue_identifier: identifier} when is_binary(identifier) -> %{parent | identifier: identifier}
      _none -> parent
    end
  end

  defp own_parent(parent, _records), do: parent

  defp own_sub_issue(sub_issue, records) do
    case held_sub_ticket(records, Map.get(sub_issue, :id)) do
      %{issue_id: id, issue_identifier: identifier} -> Map.merge(sub_issue, %{id: id, identifier: identifier})
      nil -> sub_issue
    end
  end

  # The ticket, held under an id of its own, whose `linear` reference is `linear_id`.
  defp held_sub_ticket(records, linear_id) when is_binary(linear_id),
    do: Enum.find(records, &(&1.issue_id != linear_id and TicketState.linear_id(&1) == linear_id))

  defp held_sub_ticket(_records, _linear_id), do: nil

  defp filed?(nil), do: false
  defp filed?(stored), do: TicketState.normalize(stored).observed_at != nil

  # A new record is announced (`ObservabilityPubSub.subscribe_ticket_records/0`), so dispatch from
  # the record considers it at once; not for the poll's and the by-id reads, which the cycle that
  # made them dispatches from right after.
  defp announce(written, {repo_key, issue_id, fields}, source) when source not in [:poll, :by_id] do
    :ok = ObservabilityPubSub.broadcast_ticket_record_changed(repo_key, issue_id, fields)
    written
  end

  # Nothing else tells the situation recorder of what a read brought, such as a sub-ticket filed.
  defp announce(written, {_repo_key, issue_id, _fields}, _source) do
    SituationRecorder.ticket_changed(issue_id)
    written
  end

  # The observed fields the filing wrote, without the times that say when it was read.
  defp changed(stored, observed) do
    before = if stored, do: TicketState.observation(stored), else: %{}

    for {field, value} <- TicketState.observation(observed),
        field not in [:source_updated_at, :observed_at, :observed_from, :updated_at],
        Map.get(before, field) != value,
        do: field
  end

  defp bounded(parsed, opts) do
    {observe_fun, opts} = Keyword.pop(opts, :observe_fun, &observe_parsed/2)
    {timeout_ms, opts} = Keyword.pop(opts, :timeout_ms, @delivery_timeout_ms)
    # A by-id read it makes for a new ticket is audited as the webhook's.
    observe = fn -> Usage.with_default_caller(:linear_webhook, fn -> observe_fun.(parsed, opts) end) end
    task = Task.Supervisor.async_nolink(SymphonyElixir.TaskSupervisor, observe)

    case Task.yield(task, timeout_ms) || Task.shutdown(task, :brutal_kill) do
      {:ok, outcome} ->
        outcome

      {:exit, reason} ->
        delivery_failed(parsed, {:exit, reason})

      nil ->
        delivery_failed(parsed, :timeout)
    end
  end

  defp delivery_failed(parsed, reason) do
    Logger.warning("Linear webhook observation failed for issue_id=#{parsed_issue_id(parsed)}: #{inspect(reason)}")
    bump(:errors)
    :error
  end

  defp parsed_issue_id({:issue, _action, %Issue{id: id}, _updated_at}), do: id

  # A delivery about a ticket a configured repo holds is `:unchanged`, and nothing is written. One
  # with no record is filed (`file_new/3`), and its repo polled at once.
  defp observe_parsed({:issue, _action, issue, _updated_at}, opts) do
    {repos, opts} = Keyword.pop_lazy(opts, :repos, &configured_repos/0)
    {orchestrator, opts} = Keyword.pop(opts, :orchestrator, Orchestrator)
    opts = Keyword.put(opts, :source, :webhook)

    {outcome, repo_key} =
      case holder(issue, repos) do
        :held -> held()
        :none -> file_new(issue, repos, opts)
        {:error, repo_key, reason} -> held_failed(repo_key, issue, reason)
      end

    if outcome == :updated, do: Orchestrator.request_refresh(orchestrator, repo_key, due: :now)
    outcome
  end

  defp observe_under(repo_key, issue, opts),
    do: {delivered(repo_key, issue, observe(repo_key, %{issue | repo_key: repo_key}, opts)), repo_key}

  # A delivery never carries the ticket's sub-issues, which dispatch reads, so the new
  # record is filed from a by-id read of the ticket (one Linear request) under the repo its delivery
  # routes to. A ticket the read doesn't return is left to the poll.
  defp file_new(issue, repos, opts) do
    {scope_opts, opts} = Keyword.split(opts, [:tracker_settings, :viewer_id])

    case PollScope.route(issue, repos, scope_opts) do
      {:ok, repo_key} -> file_read(repo_key, issue, opts)
      :unrouted -> unrouted()
    end
  end

  defp file_read(repo_key, %Issue{id: issue_id} = issue, opts) do
    case fetch_by_ids(Keyword.get(opts, :tracker, Tracker), [issue_id]) do
      {:ok, issues} ->
        case Enum.find(issues, &match?(%Issue{id: ^issue_id}, &1)) do
          %Issue{} = read -> observe_under(repo_key, read, opts)
          nil -> unrouted()
        end

      {:error, reason} ->
        held_failed(repo_key, issue, {:by_id_read, reason})
    end
  end

  defp unrouted do
    bump(:unrouted)
    {:unrouted, nil}
  end

  defp held_failed(repo_key, issue, reason) do
    bump(:errors)
    {delivered(repo_key, issue, {:error, reason}), repo_key}
  end

  defp held do
    bump(:unchanged)
    {:unchanged, nil}
  end

  # Whether Symphony holds a filed record of the ticket. A record no read observed yet (a move of
  # Symphony's wrote it first) is filed from the delivery like a new ticket.
  defp holder(%Issue{id: linear_id}, repos) do
    case read(TicketRecord.ticket_id_for_linear(linear_id)) do
      {:ok, stored} -> if filed?(stored), do: :held, else: :none
      {:error, reason} -> {:error, repos |> repo_keys() |> List.first(), reason}
    end
  end

  # `observe/3` counts its own error; the holder's read is counted where it fails.
  defp delivered(_repo_key, _issue, {:ok, outcome}), do: outcome

  defp delivered(repo_key, issue, {:error, reason}) do
    log_failure(repo_key, issue, reason)
    :error
  end

  defp log_failure(repo_key, issue, reason) do
    Logger.warning("Ticket observation failed for issue_id=#{issue_id(issue)} issue_identifier=#{identifier(issue)} repo_key=#{repo_key}: #{inspect(reason)}")
  end

  defp lookup(entries, key, default) do
    case List.keyfind(entries, key, 0) do
      {^key, value} -> value
      nil -> default
    end
  end

  defp route(%Issue{} = issue, repos) do
    case Resolver.with_repo_key(issue, repos) do
      %Issue{repo_key: repo_key} = routed when is_binary(repo_key) and repo_key != "" -> [{repo_key, routed}]
      _unrouted -> []
    end
  end

  defp route(_issue, _repos), do: []

  defp repo_keys(repos), do: for(%{name: repo_key} when is_binary(repo_key) <- repos, do: repo_key)

  defp configured_repos do
    case Config.repos() do
      {:ok, repos} -> repos
      {:error, _reason} -> []
    end
  end

  defp read(issue_id) do
    case RunStore.get_ticket_state(issue_id) do
      {:error, reason} -> {:error, reason}
      stored -> {:ok, stored}
    end
  end

  defp write(nil, observed) do
    with :ok <- RunStore.put_ticket_state(observed), do: {:ok, :updated}
  end

  defp write(_stored, observed) do
    with :ok <- RunStore.update_ticket_state(observed.issue_id, Map.put(TicketState.observation(observed), :repo_key, observed.repo_key)),
         do: {:ok, :updated}
  end

  defp created_order(%Issue{created_at: %DateTime{} = at} = issue), do: {0, DateTime.to_unix(at, :microsecond), issue.identifier || ""}
  defp created_order(%Issue{} = issue), do: {1, 0, issue.identifier || ""}
  defp created_order(_other), do: {2, 0, ""}

  defp count({:ok, outcome}), do: bump(outcome)
  defp count({:error, _reason}), do: bump(:errors)

  defp bump(key, by \\ 1) do
    :ets.update_counter(@table, key, by, {key, 0})
    :ok
  rescue
    ArgumentError -> :ok
  end

  defp empty_summary, do: %{updated: 0, unchanged: 0, errors: 0}

  defp issue_id(%Issue{id: id}), do: id
  defp issue_id(_issue), do: nil

  defp identifier(%Issue{identifier: identifier}), do: identifier
  defp identifier(_issue), do: nil
end
