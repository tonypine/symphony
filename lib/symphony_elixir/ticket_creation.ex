defmodule SymphonyElixir.TicketCreation do
  @moduledoc """
  Creates a ticket in Symphony's record (`POST /api/v1/control/tickets`): Symphony is where the
  ticket starts, and its Linear issue is created from the record afterwards
  (`SymphonyElixir.LinearCopy`). It is the one way Symphony creates a ticket: its own filing (a
  Conductor's sub-ticket, a run's sub-ticket, an epic review's follow-up, a self-heal fix ticket)
  comes through `file/2`, the same creation with the fields the filing already checked.

  `create/2` takes the request's fields: `repo` (a configured repository's key), `title`, `ask`
  (what is asked, word for word, at most `SymphonyElixir.TicketPlan.ask_max/0` characters) and
  `priority` (one of Linear's five, by name or number, as `/control/priority` takes it), and
  optionally `parent` (a ticket, by its identifier, its id or an external key), `depends_on` (a list
  of tickets named the same way, each stored as a `done` dependency, as `/control/dependency`
  stores one by default) and one place in the queue: `position` (`top` or `end`), `after` or
  `before` (a ticket of the same scope: the top level, or the parent's sub-tickets), as
  `/control/queue/move` takes it, and `attachments` (files sent before, `SymphonyElixir.TicketFiles.check/1`),
  kept on the ticket before it can be dispatched. With no place the ticket joins the end of its scope, where a new
  ticket joins.

  Everything is checked before anything is written. A request missing a required field, naming an
  unknown repo, parent, dependency or neighbour, with an ask too long, a priority that is not one,
  or for a repo whose identifier prefix is refused (`SymphonyElixir.TicketIssuer`), is refused with
  `{:error, {:invalid, message}}`, the message naming the problem; one whose place breaks the queue
  (a neighbour in another scope, the ticket above one it depends on), or that depends on a ticket
  the new one is under (its parent, or any above it: they wait for their sub-tickets to end), with
  `{:error, {:conflict, message}}`. A refusal writes no record, no event and no dependency.

  Then, in one transaction of the store (`SymphonyElixir.RunStore.create_ticket/4`), the ticket is
  given a Symphony-issued id and identifier (`SY-12`) and its record written: the repo, title,
  description (the ask), priority, phase `Todo` (Symphony's), assignee (the user the repo's route
  polls with, so dispatch takes it as it takes a polled ticket), team and project (the repo's first
  routed ones when the request names none), parent, and a place in the queue;
  `observed_at` is set, so no read of Linear rewrites it, and it holds a `linear` reference with the
  id Symphony chose for its Linear issue (no key yet) and the `:linear_issue` mark: its Linear copy
  is behind (`SymphonyElixir.TicketState.linear_behind?/1`). Its dependencies are stored and its
  place set in the same transaction. Then its ask is recorded (`ask.recorded`, source `control`),
  its parent is announced as changed (`SymphonyElixir.TicketSignals.announce_parent/1`: the new
  record names its parent, which is what makes it that ticket's sub-ticket, and nothing is written
  on the parent), the new record is
  announced (`SymphonyElixirWeb.ObservabilityPubSub.broadcast_ticket_record_changed/3`) and the
  orchestrator walks its candidates again (`SymphonyElixir.Orchestrator.queue_changed/1`), so it
  can dispatch at once. Last, outside the request, the Linear issue is created
  (`SymphonyElixir.LinearCopy.create/2`, in a task), so a slow Linear never delays the answer.

  It answers `{:ok, %{action: "create_ticket", issue_id, issue_identifier, repo_key, linear_behind:
  true}}`.

  `opts`: `:orchestrator` (default `SymphonyElixir.Orchestrator`), `:team_keys` (passed to
  `SymphonyElixir.TicketIssuer.prefix/2`), `:prefix` (the function that finds the repo's identifier
  prefix, default `SymphonyElixir.TicketIssuer.prefix/2`; any failure of it but a refused prefix
  comes back as a `:store` error), `:store` (the module whose `create_ticket/4` writes the
  record, default `SymphonyElixir.RunStore`), `:linear_id` (the id the Linear issue is created under;
  a new UUID by default) and `:linear` (`:async`, the default, runs the Linear create in a task;
  `:sync` runs it in the call; `:later` leaves it to the reconcile), `:task_supervisor` (the async
  create's, default `SymphonyElixir.TaskSupervisor`) and `:linear_opts`, passed to
  `SymphonyElixir.LinearCopy.create/2`, `:repo` and `:routed_teams` (how a ticket that names no team
  finds the repo's, `SymphonyElixir.RepoTeams.filing_target/2`; `:linear_opts`' by default, so the
  record and the copy agree), and `:record_ask` (the function that records the ask, default
  `SymphonyElixir.TicketPlan.record_ask/4`).
  """

  require Logger

  alias SymphonyElixir.{
    Config,
    DirectorPriority,
    ErrorSentence,
    LinearCopy,
    Orchestrator,
    RepoTeams,
    RunStore,
    TicketEvents,
    TicketFiles,
    TicketIssuer,
    TicketPlan,
    TicketRecord,
    TicketSignals,
    TicketState
  }

  alias SymphonyElixir.Dispatch.Queue
  alias SymphonyElixir.Linear.Client
  alias SymphonyElixirWeb.ObservabilityPubSub

  @todo "Todo"
  @filing_defaults %{
    parent: nil,
    depends_on: [],
    after_parent: false,
    dependency_names: %{},
    place: :end,
    labels: [],
    team: nil,
    project: nil,
    ask_opts: [source: "control"],
    filed_from: nil,
    draft: nil,
    attachments: []
  }

  @type error :: {:invalid, String.t()} | {:conflict, String.t()} | {:store, String.t()}

  @doc "Creates the ticket `params` describe (string keys, as the request sends them), as the moduledoc says."
  @spec create(map(), keyword()) :: {:ok, map()} | {:error, error()}
  def create(params, opts \\ []) when is_map(params) do
    with {:ok, request} <- request(params),
         {:ok, record} <- file(fields(request), opts) do
      {:ok, %{action: "create_ticket", issue_id: record.issue_id, issue_identifier: record.issue_identifier, repo_key: request.repo, linear_behind: true}}
    end
  end

  @doc """
  Files a ticket Symphony creates itself, the one way it creates a ticket: the control route
  (`create/2`) and Symphony's own filing (the Conductor's sub-tickets, `SymphonyElixir.Conductor.Tree`
  and `SymphonyElixir.Conductor.Filing`; a run's sub-tickets, `SymphonyElixir.AgentTools.Linear`; the
  self-heal lane's fix tickets, `SymphonyElixir.SelfHeal.Fixer`) all come through here. The record
  is written first, as the moduledoc says, and the Linear issue is created from it afterwards
  (`SymphonyElixir.LinearCopy`), so the filing never waits on Linear and a Linear that fails or is
  slow never fails it.

  `fields`, already checked by the caller: `repo`, `title`, `ask` (the description), `priority`
  (Linear's 0 to 4, or nil), and optionally `parent` (its `identifier` and `title`, nil for a ticket
  of its own), `depends_on` (`{issue_id, kind}` pairs stored with the record), `after_parent` (true
  for a sub-ticket to do once its parent's pull request merged: its dependency on its parent, which
  `depends_on` can't name, is stored with the record), `place` (as `create/2`
  takes it, `:end` by default), `labels` (set on the Linear issue once it exists),
  `assignee` (a Linear user id; the user the repo's route polls with by default), `team` and
  `project` (the Linear team, `%{key: key}`, and project, `%{id | slug_id | name: value}`, the issue
  goes to; the repo's first routed ones by default, `SymphonyElixir.RepoTeams.filing_target/2`,
  stored on the record so it and its Linear copy agree), `ask_opts` (how the ask is recorded,
  `SymphonyElixir.TicketPlan.record_ask/4`'s options, `[source: "control"]` by default; nil records
  none) and `filed_from` (`{payload, opts}`: the new ticket's `ticket.filed_from`, recorded on it
  before its Linear issue is created, so the copy can link a follow-up to the ticket it came from),
  `draft` (`{plan, run_id}`: the first draft of its plan, written by the turn that split its parent,
  `SymphonyElixir.TicketPlan.draft_split_off/4`; it follows the ask, which it answers)
  and `attachments` (`SymphonyElixir.TicketFiles.check/1`'s, written with the record;
  one that could not be kept is said in a note on the ticket).
  Every ticket filed starts in `Todo`, whatever ticket files it: none starts in `Backlog`, and a
  ticket that waits on others is held by its stored dependencies (the `:depends_on` gate).
  `{:ok, record}` (the new ticket's normalized record) or `{:error, reason}` with nothing written.
  """
  @spec file(map(), keyword()) :: {:ok, TicketState.t()} | {:error, error()}
  def file(%{repo: repo} = fields, opts) when is_binary(repo) do
    request = @filing_defaults |> Map.merge(fields) |> targeted(opts)

    with {:ok, prefix} <- prefix(repo, opts),
         ticket_id = TicketIssuer.new_ticket_id(),
         # The bytes first, however long they take: the ticket can be dispatched once its record is written.
         {file_events, unkept} = TicketFiles.keep(repo, ticket_id, request.attachments),
         {:ok, record} <- write(request, {ticket_id, prefix}, file_events, opts) do
      issue_id = record.issue_id
      Enum.each(file_events, &TicketEvents.notify/1)
      Enum.each(unkept, &note_unkept(repo, issue_id, &1))
      recorded_ask(request, issue_id, opts)
      recorded_filed_from(request, issue_id)
      with {plan, run_id} <- request.draft, do: TicketPlan.draft_split_off(repo, issue_id, plan, run_id)
      :ok = TicketSignals.announce_parent(issue_id)
      changed = [:phase, :title, :description, :priority, :parent]
      :ok = ObservabilityPubSub.broadcast_ticket_record_changed(repo, issue_id, changed)
      Orchestrator.queue_changed(Keyword.get(opts, :orchestrator, Orchestrator))
      Logger.info("Ticket created issue_id=#{issue_id} issue_identifier=#{record.issue_identifier} repo_key=#{repo}")
      project(issue_id, opts)
      {:ok, record}
    end
  end

  # A ticket that names no team or no project holds, from its filing, the repo's first routed ones,
  # the ones its Linear copy is created in, so the record and the copy agree (a split of it files its
  # sub-tickets there). A repo with no routed team leaves them nil, and the copy reports it.
  defp targeted(%{team: team, project: project} = request, opts) when is_nil(team) or is_nil(project) do
    linear_opts = Keyword.take(Keyword.get(opts, :linear_opts, []), [:repo, :routed_teams])

    case RepoTeams.filing_target(request.repo, Keyword.merge(linear_opts, Keyword.take(opts, [:repo, :routed_teams]))) do
      {:ok, key, routed} -> %{request | team: team || %{key: key}, project: project || routed}
      :error -> request
    end
  end

  defp targeted(request, _opts), do: request

  # The control route's request as `file/2` takes it.
  defp fields(request) do
    %{
      repo: request.repo,
      title: request.title,
      ask: request.ask,
      priority: request.priority,
      parent: parent_link(request.parent),
      depends_on: Enum.map(request.depends_on, &{&1.issue_id, :done}),
      dependency_names: Map.new(request.depends_on, &{&1.issue_id, label(&1)}),
      place: request.place,
      attachments: request.attachments
    }
  end

  # -- The request --------------------------------------------------------------------------------

  defp request(params) do
    records = records()

    with {:ok, repo} <- required(params, "repo"),
         :ok <- known_repo(repo),
         {:ok, title} <- required(params, "title"),
         {:ok, ask} <- required(params, "ask"),
         :ok <- ask_fits(ask),
         {:ok, priority} <- priority(params["priority"]),
         {:ok, parent} <- parent(params["parent"], records),
         {:ok, depends_on} <- depends_on(params["depends_on"], records),
         {:ok, place} <- place(params, records, parent),
         {:ok, attachments} <- attachments(params["attachments"]) do
      {:ok,
       %{
         repo: repo,
         title: title,
         ask: ask,
         priority: priority,
         parent: parent,
         depends_on: depends_on,
         place: place,
         attachments: attachments
       }}
    end
  end

  defp attachments(params), do: with({:error, message} <- TicketFiles.check(params), do: invalid(message))

  defp required(params, name) do
    case text(params[name]) do
      nil -> invalid("#{name} is required")
      value -> {:ok, value}
    end
  end

  defp known_repo(repo) do
    case Config.repo(repo) do
      {:ok, _repo} -> :ok
      {:error, _reason} -> invalid("Symphony has no repository #{repo}")
    end
  end

  defp ask_fits(ask) do
    if String.length(ask) > TicketPlan.ask_max(),
      do: invalid("ask is longer than #{TicketPlan.ask_max()} characters"),
      else: :ok
  end

  defp priority(nil), do: invalid("priority is required")
  defp priority(priority), do: DirectorPriority.parse(priority)

  defp parent(nil, _records), do: {:ok, nil}

  defp parent(name, records) do
    case find(records, name) do
      {:ok, record} -> {:ok, record}
      :error -> invalid("Symphony doesn't track the parent #{ErrorSentence.quote_value(name)}")
    end
  end

  defp depends_on(nil, _records), do: {:ok, []}

  defp depends_on(names, records) when is_list(names) do
    Enum.reduce_while(names, {:ok, []}, fn name, {:ok, acc} ->
      case find(records, name) do
        {:ok, record} -> {:cont, {:ok, acc ++ [record]}}
        :error -> {:halt, invalid("Symphony doesn't track the dependency #{ErrorSentence.quote_value(name)}")}
      end
    end)
    |> then(fn
      {:ok, found} -> {:ok, Enum.uniq_by(found, & &1.issue_id)}
      error -> error
    end)
  end

  defp depends_on(_names, _records), do: invalid("depends_on must be a list of tickets")

  # Exactly one of `position` (top or end), `after` and `before`, or none.
  defp place(params, records, parent) do
    case {text(params["position"]), text(params["after"]), text(params["before"])} do
      {nil, nil, nil} -> {:ok, :end}
      {"end", nil, nil} -> {:ok, :end}
      {"top", nil, nil} -> {:ok, :top}
      {nil, name, nil} when is_binary(name) -> neighbour(:after, name, records, parent)
      {nil, nil, name} when is_binary(name) -> neighbour(:before, name, records, parent)
      _other -> invalid("name one place: position (top or end), after or before")
    end
  end

  defp neighbour(side, name, records, parent) do
    scope = if parent, do: parent.issue_identifier

    with {:ok, record} <- found_neighbour(records, name),
         :ok <- same_scope(record, scope) do
      {:ok, {side, record.issue_id}}
    end
  end

  defp found_neighbour(records, name) do
    case find(records, name) do
      {:ok, record} -> {:ok, record}
      :error -> invalid("Symphony doesn't track #{name}, so it can't place a ticket next to it")
    end
  end

  defp same_scope(%{sort_key: key} = record, scope) when is_binary(key) do
    if Queue.scope(record) == scope, do: :ok, else: not_in_scope(record, scope)
  end

  defp same_scope(record, scope), do: not_in_scope(record, scope)

  defp not_in_scope(record, nil), do: conflict("#{label(record)} is not queued among the top-level tickets, where the new ticket goes")
  defp not_in_scope(record, parent), do: conflict("#{label(record)} is not queued among the sub-tickets of #{parent}, where the new ticket goes")

  # A ticket by its identifier, its id or an external key, as `TicketRecord.fetch/2` finds it.
  defp find(records, name) when is_binary(name) do
    name = String.trim(name)

    with {:ok, %{id: id}} <- TicketRecord.fetch(name),
         %{} = record <- Enum.find(records, &(&1.issue_id == id)) do
      {:ok, record}
    else
      _none -> :error
    end
  end

  defp find(_records, _name), do: :error

  defp prefix(repo, opts) do
    case Keyword.get(opts, :prefix, &TicketIssuer.prefix/2).(repo, Keyword.take(opts, [:team_keys])) do
      {:ok, prefix} -> {:ok, prefix}
      {:error, {:prefix_refused, reason}} -> invalid("Symphony can't number a ticket of #{repo}: #{reason}")
      # Any other failure (settings that can't be read, a repo they don't name) is a plain error, so
      # every caller gets one of `t:error/0`'s shapes.
      {:error, reason} -> {:error, {:store, ErrorSentence.describe_failure("Symphony can't number a ticket of #{repo}.", reason)}}
    end
  end

  # -- The record ---------------------------------------------------------------------------------

  defp write(request, identity, events, opts) do
    now = DateTime.utc_now()
    linear_id = Keyword.get_lazy(opts, :linear_id, &LinearCopy.new_linear_id/0)
    assignee = if Map.has_key?(request, :assignee), do: request.assignee, else: worker(request.repo)

    build = fn issued ->
      request.repo
      |> TicketState.new(issued.ticket_id, %{
        issue_identifier: issued.identifier,
        references: [%{system: "linear", id: linear_id, key: nil, url: nil}],
        title: request.title,
        description: request.ask,
        priority: request.priority,
        assignee: assignee,
        parent: request.parent,
        labels: Enum.uniq(Enum.map(request.labels, &String.downcase/1)),
        team: request.team,
        project: request.project,
        created_at: now,
        observed_at: now,
        observed_from: :created,
        updated_at: now
      })
      |> TicketState.put_phase(@todo, now, :symphony)
      |> TicketState.mark_projection(:linear_issue, nil, now)
    end

    store_opts = [dependencies: request.depends_on, after_parent: request.after_parent, place: request.place, events: events]

    case Keyword.get(opts, :store, RunStore).create_ticket(request.repo, identity, build, store_opts) do
      {:ok, record} -> {:ok, TicketState.normalize(record)}
      {:error, reason} -> refused(reason, request)
    end
  end

  # The user the repo's route polls with (its `assignee`, else the tracker's; `me` the API key's user
  # once a Linear read learnt its id), so dispatch takes the ticket as the poll would have; nil when
  # the route names none, which any assignee passes.
  # The request named a configured repo, so its settings read.
  defp worker(repo_key) do
    {:ok, repo} = Config.repo(repo_key)
    {:ok, settings} = Config.settings_for_repo(repo_key)

    case String.trim(Map.get(repo, :assignee) || settings.tracker.assignee || "") do
      "" -> nil
      "me" -> Client.known_viewer_id()
      id -> id
    end
  end

  defp parent_link(nil), do: nil
  defp parent_link(parent), do: %{identifier: parent.issue_identifier, title: parent.title}

  defp refused({:dependency_order, _ticket, on}, request),
    do: conflict("the new ticket depends on #{Map.get(request.dependency_names, on, on)} and must stay below it")

  defp refused({:ancestor_dependency, on}, request) do
    above = Map.get(request.dependency_names, on, on)
    conflict("the new ticket can't depend on #{above}, which it is a sub-ticket of: #{above} waits for its sub-tickets to end, so neither could ever end")
  end

  defp refused(reason, _request), do: {:error, {:store, ErrorSentence.describe_failure("Symphony couldn't store the ticket.", reason)}}

  # The ask is on the record as its description too, which Grooming records when this fails.
  defp recorded_ask(%{ask_opts: nil}, _issue_id, _opts), do: :ok

  defp recorded_ask(request, issue_id, opts) do
    case Keyword.get(opts, :record_ask, &TicketPlan.record_ask/4).(request.repo, issue_id, request.ask, request.ask_opts) do
      {:ok, _event} -> :ok
      {:error, reason} -> Logger.warning("Ticket created without its ask recorded issue_id=#{issue_id}: #{inspect(reason)}")
    end
  end

  # What was sent is checked before, so only the store can refuse an attachment: the ticket says which.
  defp note_unkept(repo, issue_id, {name, reason}) do
    Logger.warning("Ticket created without its attachment #{inspect(name)} issue_id=#{issue_id}: #{inspect(reason)}")
    text = ErrorSentence.describe_failure("Symphony could not keep the attachment #{name}, so runs do not have it.", reason)
    _noted = TicketEvents.record(repo, issue_id, "note", %{text: String.slice(text, 0, 4_000), status: true})
  end

  # Where the ticket came from is on it before its Linear issue is created, which reads it to link a
  # follow-up to the ticket it came from (`SymphonyElixir.LinearCopy`).
  defp recorded_filed_from(%{filed_from: {payload, record_opts}} = request, issue_id) do
    with {:error, reason} <- TicketEvents.record(request.repo, issue_id, "ticket.filed_from", payload, record_opts),
         do: Logger.warning("Could not record ticket.filed_from issue_id=#{issue_id}: #{inspect(reason)}")
  end

  defp recorded_filed_from(_request, _issue_id), do: :ok

  defp project(issue_id, opts) do
    linear_opts = Keyword.get(opts, :linear_opts, [])

    case Keyword.get(opts, :linear, :async) do
      :sync -> LinearCopy.create(issue_id, linear_opts)
      :later -> :ok
      :async -> Task.Supervisor.start_child(Keyword.get(opts, :task_supervisor, SymphonyElixir.TaskSupervisor), fn -> LinearCopy.create(issue_id, linear_opts) end)
    end
  end

  defp records do
    with({:error, _reason} <- RunStore.list_all_ticket_states(), do: [])
    |> List.wrap()
    |> Enum.map(&TicketState.normalize/1)
    |> Enum.filter(&(is_binary(&1.issue_id) and is_nil(&1.removed_at)))
  end

  defp label(record), do: record.issue_identifier || record.issue_id

  defp text(value) when is_binary(value) do
    case String.trim(value) do
      "" -> nil
      trimmed -> trimmed
    end
  end

  defp text(_value), do: nil

  defp invalid(message), do: {:error, {:invalid, message}}
  defp conflict(message), do: {:error, {:conflict, message}}
end
