defmodule SymphonyElixir.Conductor.Filing do
  @moduledoc """
  The Conductor's `ticket` route (`SymphonyElixir.Conductor.Answer`): a ticket Symphony files for a
  problem that is not the current ticket's to solve, because it lives in another repo or in
  Symphony's own QA tooling, or because solving it here would add a separate piece of work to
  review and QA.

  The turn names the ticket's content (`title`, `problem`, `wanted`, `acceptance`, `walkthrough`,
  the `evidence` event ids it rests on), the repo it belongs to (`repo`, any repo Symphony
  manages) and how it relates to the current ticket (`relation`):

    * `blocks`: the ticket is filed as a **sub-ticket** of the current one and holds it until it is
      terminal (`SymphonyElixir.SelfHeal.hold/3`): it runs through the current ticket's slot
      (`SymphonyElixir.Dispatch.Slots`), and the current ticket then continues from the stage it
      was held in;
    * `follow_up`: the two are linked as related, and the current ticket goes on at once.

  On a groomed ticket (`SymphonyElixir.TicketPlan`) the ticket is filed as a **sub-ticket** of the
  current one, and the relation says where it points:

    * `before`: the current ticket is held on it, as `blocks` holds it;
    * `after`: the current ticket goes on at once, and the sub-ticket is created in `Todo` with a
      stored dependency on the current ticket (`:done`, written with its record in one transaction,
      `SymphonyElixir.TicketCreation.file/2`; no Linear blocker link), so the `:depends_on` dispatch
      gate holds it until the current ticket is done. It is the one dependency on a parent Symphony
      stores: the current ticket's own pull request ends it before the current ticket waits on its
      sub-tickets. A ticket whose plan is a split has no pull request of its own, so there each would
      wait for the other: `after` is refused on it.

  A sub-ticket holds the current ticket's close (`SymphonyElixir.Conductor.Tree`). Its description
  is recorded on it as its ask (`ask.recorded`, `source: parent`). `blocks` and `follow_up` read as `before` and `after` there, and on a ticket with no
  plan `before` and `after` are refused, so such a ticket keeps what it had. A follow-up on a ticket
  with no plan is the one ticket filed with no parent.

  Symphony assembles the description in the house format (Problem, Wanted behaviour, Acceptance
  criteria, User walkthrough, and the evidence from the current ticket's events, naming the ticket
  it came from) and files it through the self-heal lane's filer (`SymphonyElixir.SelfHeal.file_ticket/3`),
  which creates it in Symphony's record, the one way Symphony creates a ticket
  (`SymphonyElixir.TicketCreation.file/2`): in Todo, Urgent, with a Symphony identifier, its parent,
  its dependency and its ask from the start; its Linear issue, labelled `tech debt`, assigned to the
  owner the target repo polls for, in that repo's project, is created from the record afterwards.

  The bounds, read from the ticket's events: `conductor.file_tickets` on; at most
  `conductor.max_filed_tickets` tickets filed per ticket over its whole life (a link to an open
  ticket that already covers the problem is not a filing); and a ticket the Conductor filed
  (`ticket.filed_from`) files none of its own, which holds for a sub-ticket a split or a tree
  operation created too. A sub-ticket also counts against what its parent may get
  (`SymphonyElixir.Conductor.Tree.room/3`: 20 sub-tickets over its life, none 3 levels below its
  root). Before filing, an open ticket the turn names as
  covering the problem (`existing`), an open one it already filed from this ticket in the same repo
  under the same title, or an open ticket already linked as blocking this one under the same title,
  is linked instead of a duplicate.

  What a filing records: a `ticket.filed` on the current ticket (`by: conductor`, the relation as
  its `kind`: `split_off` for `blocks`, `follow_up`; `failing_tests` when the route names the failing tests it is for, which the
  ticket then owns, `SymphonyElixir.FailingTests`), and a `ticket.filed_from` on the new one,
  recorded with it before its Linear issue is created, which links a follow-up to this ticket as
  related (`SymphonyElixir.LinearCopy`). A
  route past a bound, naming a repo Symphony does not manage, or missing a section is refused
  (`{:error, why}`), and the turn takes no route.
  """

  require Logger

  alias SymphonyElixir.Conductor.{Facts, Tree}
  alias SymphonyElixir.{Config, RunStore, SelfHeal, TicketEvents, TicketPlan, TicketRecord}
  alias SymphonyElixir.Config.Schema
  alias SymphonyElixir.{FailingTests, FailureCause}
  alias SymphonyElixir.Linear.Issue
  alias SymphonyElixir.TicketEvents.{Event, Summary}

  @label "tech debt"
  @urgent 1
  # Each relation: the kind its `ticket.filed` records, and the self-heal lane's relation it is filed with.
  @relations %{
    "blocks" => {"split_off", "blocks"},
    "follow_up" => {"follow_up", "follow_up"},
    "before" => {"split_off", "blocks"},
    "after" => {"follow_up", "follow_up"}
  }
  @plain ["blocks", "follow_up"]
  # The one relation filed with no parent: a follow-up on a ticket with no plan holds nothing.
  @unparented "follow_up"
  @child %{"blocks" => "before", "follow_up" => "after", "before" => "before", "after" => "after"}
  @sections [
    title: "a title",
    problem: "its problem",
    wanted: "its wanted behaviour",
    acceptance: "its acceptance criteria",
    walkthrough: "its walkthrough"
  ]
  @reason_max 600
  @evidence_max 6

  @typedoc """
  A ticket the route filed or linked: its identifier, URL, relation, title, and whether it existed
  already; `unheld` says why a `blocks` ticket that exists could not hold the current one.
  """
  @type filed :: %{
          optional(:unheld) => String.t(),
          identifier: String.t(),
          url: String.t() | nil,
          relation: String.t(),
          title: String.t(),
          existing: boolean(),
          repo: String.t()
        }

  @doc """
  What the turn's facts say about the route (`filings`): whether it is `open` now and, when it is
  not, why (`closed`); the tickets the Conductor already filed or linked for this ticket (`filed`);
  how many filings remain (`left`); the relations it takes on this ticket (`relations`: `before` and
  `after` on a groomed ticket, `before` alone on one whose plan is a split, `blocks` and `follow_up` on any other); and the repos a ticket may be
  filed in (`repos`). `opts`:
  `repos` (the managed repo keys, default `Config.repos/0`'s).
  """
  @spec facts([Event.t()], Schema.Conductor.t(), keyword()) :: map()
  def facts(events, %Schema.Conductor{} = settings, opts \\ []) when is_list(events) do
    groomed? = TicketPlan.groomed?(events)
    # What a groomed ticket filed is a sub-ticket: it reads as pointing before or after.
    filed = for ticket <- filed(events), do: if(groomed?, do: %{ticket | relation: Map.fetch!(@child, ticket.relation)}, else: ticket)

    %{
      relations: relations(events, groomed?),
      open: closed(events, settings) == nil,
      closed: closed(events, settings),
      filed: Enum.map(filed, &Map.take(&1, [:identifier, :relation, :repo, :title, :existing, :event_id])),
      left: left(events, settings),
      repos: repo_keys(opts)
    }
  end

  @doc """
  Files or links the ticket `route` names for the current ticket (`context`: its `issue`, its
  `repo_key`, the Conductor's `run_id` and the ticket's `events`, oldest first), within the bounds
  of `settings` (the `conductor` section). `{:ok, filed}` once the ticket exists and is linked (and,
  for `blocks`, the current ticket is held on it); `{:error, why}`, in plain words, when the route is
  refused or no ticket was filed. A ticket created whose hold could not be set is still recorded and
  returned with `unheld`, which says why, so the update names it and the current ticket goes on. `opts`: the injectable `:tracker`, `:store` (the records an existing ticket is read from,
  default `SymphonyElixir.RunStore`), `:fixer`, `:hold` (`SymphonyElixir.SelfHeal.file_ticket/3`'s),
  `:repo` (`(key -> {:ok, repo} | {:error, term})`, default `Config.repo/1`) and `:terminal_states`.
  """
  @spec file(map(), map(), Schema.Conductor.t(), keyword()) :: {:ok, filed()} | {:error, String.t()}
  def file(%{to: "ticket"} = route, %{issue: %Issue{} = issue, events: events} = context, %Schema.Conductor{} = settings, opts \\ []) do
    with nil <- closed(events, settings),
         {:ok, relation} <- relation(route, TicketPlan.groomed?(events)),
         :ok <- ends_before_its_sub_tickets(relation, events),
         :ok <- managed(route.repo, opts),
         :ok <- sections(route),
         existing = existing(route, issue, events, opts),
         :ok <- room(relation, existing, context, route) do
      route |> file_ticket(relation, existing, context, opts) |> filed(route, relation, context)
    else
      why when is_binary(why) -> {:error, why}
    end
  end

  # A ticket that exists is recorded (`ticket.filed`, `ticket.filed_from`) whether or not its hold
  # could be set, so the limit and the dedupe count it and the next turn never files it again.
  defp filed({:ok, ticket}, route, relation, context) do
    {:ok, record_filed(ticket, route, relation, context)}
  end

  defp filed({:error, {:hold_failed, reason}, ticket}, route, relation, context) do
    {:ok, ticket |> record_filed(route, relation, context) |> Map.put(:unheld, FailureCause.describe(reason))}
  end

  defp filed({:error, reason}, _route, _relation, _context), do: {:error, "the ticket could not be filed: #{FailureCause.describe(reason)}"}

  @doc """
  The sentence the Conductor's update on the current ticket carries about `filed`: the ticket, its
  relation and why it was split off (`reason`, the route's problem).
  """
  @spec message(filed(), String.t() | nil) :: String.t()
  def message(%{identifier: identifier, relation: relation, title: title} = filed, reason) do
    verb = if filed.existing, do: "I linked `#{identifier}`, which was already open,", else: "I filed `#{identifier}`"
    because = if is_binary(reason), do: " " <> fit(reason, 300), else: ""
    title = String.trim_trailing(title, ".")

    case {relation, filed[:unheld]} do
      {"blocks", nil} -> "#{verb} as blocking this ticket: #{title}.#{because} This ticket waits for it to be Done, then continues where it stopped."
      {"blocks", why} -> "#{verb} as blocking this ticket: #{title}.#{because} This ticket could not be held on it (#{why}), so it goes on for now."
      {"follow_up", _unheld} -> "#{verb} as a follow-up: #{title}.#{because} This ticket goes on without it."
      {"before", nil} -> "#{verb} as a sub-ticket to do first: #{title}.#{because} This ticket waits for it to be Done, then continues where it stopped."
      {"before", why} -> "#{verb} as a sub-ticket to do first: #{title}.#{because} This ticket could not be held on it (#{why}), so it goes on for now."
      {"after", _unheld} -> "#{verb} as a sub-ticket to do after: #{title}.#{because} This ticket goes on, and the sub-ticket starts once this ticket's pull request has merged."
    end
  end

  # Why the route is closed on this ticket, or nil when it is open.
  defp closed(events, settings) do
    cond do
      not settings.file_tickets -> "filing tickets is switched off (conductor.file_tickets)"
      from(events) -> "this ticket was itself filed by the Conductor (from #{from(events)}), and a ticket it filed files none of its own"
      left(events, settings) == 0 -> "this ticket already filed #{settings.max_filed_tickets}, its limit (conductor.max_filed_tickets)"
      true -> nil
    end
  end

  defp left(events, settings) do
    filings = events |> filed() |> Enum.count(&(not &1.existing))
    max(settings.max_filed_tickets - filings, 0)
  end

  # The tickets the Conductor filed or linked from this ticket, oldest first.
  defp filed(events) do
    for %Event{type: "ticket.filed"} = event <- events, field(event, :by) == "conductor" do
      %{
        identifier: field(event, :identifier),
        relation: if(field(event, :kind) == "follow_up", do: "follow_up", else: "blocks"),
        repo: field(event, :repo),
        title: field(event, :title),
        existing: field(event, :existing) == true,
        event_id: event.id
      }
    end
  end

  defp from(events) do
    Enum.find_value(events, fn event -> if event.type == "ticket.filed_from", do: field(event, :from) end)
  end

  # On a groomed ticket the ticket is a sub-ticket, pointing before or after; elsewhere it blocks or follows up.
  defp relation(%{relation: relation}, true) when is_map_key(@child, relation), do: {:ok, Map.fetch!(@child, relation)}
  defp relation(_route, true), do: "the ticket route's relation must be before or after"
  defp relation(%{relation: relation}, false) when relation in @plain, do: {:ok, relation}
  defp relation(_route, false), do: "the ticket route's relation must be blocks or follow_up"

  defp relations(_events, false), do: @plain
  defp relations(events, true), do: if(split?(events), do: ["before"], else: ["before", "after"])

  # A split's work is its sub-tickets: one that waited for it would keep it open for ever.
  defp ends_before_its_sub_tickets("after", events),
    do: if(split?(events), do: "this ticket's work is its sub-tickets, so none of them can wait for it to be done: the relation must be before", else: :ok)

  defp ends_before_its_sub_tickets(_relation, _events), do: :ok

  defp split?(events), do: match?(%{shape: "split"}, TicketPlan.current(events))

  # A sub-ticket counts against what its parent may get (`Tree.room/3`), from whatever source.
  # A link to a ticket that exists creates nothing. A blocking ticket on a ticket with no plan is
  # its sub-ticket too, but never refused for the tree's bounds: the ticket waits on it to go on.
  defp room(relation, existing, _context, _route) when relation in @plain or existing != nil, do: :ok

  defp room(_relation, nil, %{issue: issue, repo_key: repo_key}, route) do
    with {:error, why} <- Tree.room(repo_key, issue.id, route.title), do: why
  end

  defp managed(repo, opts) when is_binary(repo) do
    case Keyword.get(opts, :repo, &Config.repo/1).(repo) do
      {:ok, _repo} -> :ok
      {:error, _reason} -> "the ticket route names the repo #{inspect(repo)}, which Symphony does not manage"
    end
  end

  defp managed(_repo, _opts), do: "the ticket route names no repo"

  defp sections(route) do
    case Enum.find(@sections, fn {key, _words} -> Map.get(route, key) in [nil, []] end) do
      nil -> :ok
      {_key, words} -> "the ticket route misses #{words}"
    end
  end

  # The open ticket that already covers the problem: the one the turn named, else one it already
  # filed from this ticket in the same repo under the same title, else an open ticket this one
  # already depends on (stored by Symphony: a split, the Director or the self-heal lane) under the
  # same title. Each is read from its record. A named ticket that is terminal, has no record or is the
  # current one covers nothing, and a new ticket is filed.
  defp existing(route, issue, events, opts) do
    named = route.existing && open_ticket(route.existing, issue, opts)
    named || already_filed(route, issue, events, opts) || linked_blocker(route, issue, opts)
  end

  defp linked_blocker(route, issue, opts) do
    issue
    |> blockers(opts)
    |> Enum.reject(&(is_binary(&1[:state]) and terminal?(&1.state, opts)))
    |> Enum.find_value(fn %{identifier: id} ->
      with %Issue{title: title, url: url} <- open_issue(id, issue, opts),
           true <- same_title?(title, route.title),
           do: %{identifier: id, url: url}
    end)
  end

  # The tickets `issue` depends on, as Symphony stores them (`SymphonyElixir.RunStore.dependencies/1`),
  # each with its identifier and the phase its record holds.
  defp blockers(%Issue{id: issue_id}, _opts) do
    for {%{} = entry, record} <- List.wrap(RunStore.dependencies(issue_id)),
        identifier = entry.identifier || record_field(record, :issue_identifier),
        is_binary(identifier),
        do: %{identifier: identifier, state: record_field(record, :phase)}
  end

  defp record_field(%{} = record, key), do: Map.get(record, key)
  defp record_field(nil, _key), do: nil

  defp already_filed(route, issue, events, opts) do
    events
    |> filed()
    |> Enum.find_value(fn ticket ->
      if ticket.repo == route.repo and same_title?(ticket.title, route.title), do: open_ticket(ticket.identifier, issue, opts)
    end)
  end

  defp same_title?(a, b) when is_binary(a) and is_binary(b), do: normalize(a) == normalize(b)
  defp same_title?(_a, _b), do: false

  defp normalize(text), do: text |> String.downcase() |> String.replace(~r/\s+/, " ") |> String.trim()

  defp open_ticket(identifier, issue, opts) do
    case open_issue(identifier, issue, opts) do
      %Issue{url: url} ->
        %{identifier: identifier, url: url}

      nil ->
        Logger.info("Conductor cannot link #{identifier} from #{issue.identifier}: it is not an open ticket of its own")
        nil
    end
  end

  # The ticket `identifier` names when its record holds it open and it is not `issue` itself, else
  # nil: a ticket Symphony holds no record of is not found.
  defp open_issue(identifier, issue, opts) do
    case TicketRecord.fetch(identifier, Keyword.take(opts, [:store])) do
      {:ok, %Issue{id: id, state: state} = found} when id != issue.id -> if terminal?(state, opts), do: nil, else: found
      _other -> nil
    end
  end

  defp file_ticket(route, relation, existing, %{issue: issue, repo_key: repo_key} = context, opts) do
    {kind, lane} = Map.fetch!(@relations, relation)
    description = description(route, relation, context)
    from = issue.identifier || issue.id
    parented? = relation != @unparented

    ticket = %{
      scope: route.repo,
      relation: lane,
      title: route.title,
      description: description,
      labels: [@label],
      existing: existing && existing.identifier,
      parent_id: if(parented?, do: issue.id),
      # One that comes after waits on its parent's merge from the start: its dependency is stored with it.
      after_parent: relation == "after",
      # A sub-ticket's ask is recorded on it from its parent, so its own Grooming plans from it.
      ask_opts: if(parented?, do: [source: "parent", from: from, idempotency: "ask.recorded:parent"]),
      filed_from: {%{from: from, by: "conductor", kind: kind}, run_id: context.run_id, idempotency: "ticket.filed_from:#{context.run_id}"}
    }

    case SelfHeal.file_ticket(issue, ticket, [repo_key: repo_key, priority: @urgent] ++ Keyword.take(opts, [:fixer, :hold, :creation])) do
      {:ok, filed} -> {:ok, with_url(filed, existing)}
      {:error, reason, filed} -> {:error, reason, with_url(filed, existing)}
      {:error, _reason} = error -> error
    end
  end

  defp with_url(filed, existing), do: Map.merge(%{url: existing && existing.url}, filed)

  @doc """
  The description Symphony writes for the ticket `route` names, filed from `context`'s issue: the
  house format's sections from the route, the ticket it came from and how it relates to it, and the
  evidence the route names, one line per event the ticket holds.
  """
  @spec description(map(), String.t(), map()) :: String.t()
  def description(route, relation, %{issue: issue, events: events}) do
    from = issue.identifier || issue.id

    origin =
      case relation do
        "blocks" -> "The Conductor filed this ticket from #{from}, which waits for it to be Done and then continues."
        "follow_up" -> "The Conductor filed this ticket from #{from} as a follow-up; #{from} goes on without it."
        "before" -> "The Conductor filed this sub-ticket of #{from}, which waits for it to be Done and then continues."
        "after" -> "The Conductor filed this sub-ticket of #{from} to do after it: it starts once #{from}'s pull request has merged."
      end

    [
      "## Problem\n\n" <> route.problem <> "\n\n" <> origin,
      "## Wanted behaviour\n\n" <> route.wanted,
      "## Acceptance criteria\n\n" <> Enum.map_join(route.acceptance, "\n", &("- " <> &1)),
      "## User walkthrough\n\n" <> (route.walkthrough |> Enum.with_index(1) |> Enum.map_join("\n", fn {step, n} -> "#{n}. #{step}" end)),
      evidence(route.evidence, events, from)
    ]
    |> Enum.reject(&is_nil/1)
    |> Enum.join("\n\n")
  end

  defp evidence(ids, events, from) do
    by_id = Map.new(events, &{&1.id, &1})

    case ids |> Enum.flat_map(&List.wrap(Map.get(by_id, &1))) |> Enum.take(@evidence_max) do
      [] -> nil
      found -> "## Evidence from #{from}\n\n" <> Enum.map_join(found, "\n", &evidence_line/1)
    end
  end

  defp evidence_line(%Event{} = event) do
    %{title: title, detail: detail} = Summary.render(event)
    line = if is_binary(detail), do: "#{title}: #{fit(detail, 300)}", else: title
    "- #{line} (event #{event.id})"
  end

  defp record_filed(ticket, route, relation, %{issue: issue, repo_key: repo_key, run_id: run_id}) do
    filed = %{identifier: ticket.identifier, url: Map.get(ticket, :url), relation: relation, title: route.title, existing: ticket.existing, repo: route.repo}
    {kind, _lane} = Map.fetch!(@relations, relation)

    payload =
      %{identifier: filed.identifier, kind: kind, title: String.slice(filed.title, 0, 300), by: "conductor", repo: filed.repo, url: filed.url, existing: filed.existing}
      |> Map.put(:reason, route.problem && fit(route.problem, @reason_max))
      |> put_failing_tests(own_failing_tests(route, repo_key))

    record(repo_key, issue.id, "ticket.filed", payload, run_id)
    filed
  end

  # The tests the ticket is for, as Symphony knows them (`SymphonyElixir.FailingTests`), which it owns from now on.
  # A test is a repository's
  # own, so a ticket in another repo owns none here, and a name the facts did not give is left out.
  defp own_failing_tests(%{failing_tests: [_ | _] = names, repo: repo_key}, repo_key) do
    known = repo_key |> FailingTests.list() |> Enum.map(& &1.test)
    {tests, unknown} = Enum.split_with(names, &(&1 in known))
    if unknown != [], do: Logger.warning("The Conductor's ticket route names failing tests Symphony does not know in #{repo_key}: #{inspect(unknown)}")
    tests
  end

  defp own_failing_tests(_route, _repo_key), do: []

  defp put_failing_tests(payload, []), do: payload

  defp put_failing_tests(%{identifier: identifier, repo: repo_key} = payload, tests) do
    :ok = FailingTests.filed(repo_key, Enum.map(tests, &%{name: &1}), identifier)
    Map.put(payload, :failing_tests, tests)
  end

  # Best-effort: a filing already made is never undone because its record could not be written.
  defp record(repo_key, issue_id, type, payload, run_id) do
    result = TicketEvents.record(repo_key, issue_id, type, payload, run_id: run_id, idempotency: "#{type}:#{run_id}")
    with {:error, reason} <- result, do: Logger.warning("Conductor could not record #{type} issue_id=#{issue_id}: #{inspect(reason)}")
  end

  # An unreadable config lists no repos.
  defp repo_keys(opts), do: Keyword.get_lazy(opts, :repos, fn -> for {:ok, repos} <- [Config.repos()], repo <- repos, do: repo.name end)

  defp terminal?(state, opts) do
    terminal = Keyword.get_lazy(opts, :terminal_states, fn -> Config.settings!().tracker.terminal_states end)
    normalize(to_string(state)) in Enum.map(terminal, &normalize/1)
  end

  defp fit(text, max), do: Facts.fit(text, max)

  defp field(%Event{payload: payload}, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))
end
