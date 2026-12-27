defmodule SymphonyElixir.TicketPlan do
  @moduledoc """
  A groomed ticket's ask and plan, read from its events (`SymphonyElixir.TicketEvents`).

  The ask is what a person wrote, never rewritten: every `ask.recorded` of the ticket, oldest first
  (`ask/1`, `record_ask/4`): the description at Grooming, what a person typed there before the
  first projection, a parent's new ask, and a person's message (or edit of the Linear description)
  that the Conductor read as a change to what is asked (`SymphonyElixir.Conductor.Message`). A
  parent's new ask replaces the parent's earlier ones, and what a person wrote always stands, so what
  is asked now is `standing_ask/1`, which every prompt carries. The plan is a versioned document: each `plan.written` is one version
  (`versions/1`), the newest is the ticket's plan (`current/1`), and `write/4` records the next one
  with the version it assigns. A ticket is groomed exactly when it holds a `plan.written`
  (`groomed?/1`); a ticket that holds none keeps the behaviour it had before plans.

  The plan's checks and where each stands are `SymphonyElixir.TicketChecks`'s. The notes a run
  tagged (`discovery`, `base_fault`) are `notes/1`, and `parent_id/1` finds the ticket whose plan
  and notes a sub-ticket reads next to its own.

  Each plan version and each ask written is shown in Linear at once: the ticket's description is
  projected again (`SymphonyElixir.TicketProjection`).

  Every read takes the ticket's issue id, or the events a caller already holds (oldest first, as
  `SymphonyElixir.RunStore.list_ticket_events/2` reads them), so a caller that read the events once
  reads the store no more.
  """

  require Logger

  alias SymphonyElixir.{CheckType, FailureCause, PrWatch, RepoManifest, RunStore, TicketEvents, TicketProjection}
  alias SymphonyElixir.QaPages
  alias SymphonyElixir.RepoManifest.{Part, Reach}
  alias SymphonyElixir.TicketEvents.{Event, Types}
  alias SymphonyElixir.TicketPlan.Opening

  @machine_fields [:signal, :signal_details]
  # Where a `qa` check is walked and the state it is walked on.
  @placed_fields [:setting, :walked_on]
  @placed_why %{setting: " (its `source`, its `place` (of a client that lists `places`), its `window` and `appearance`)", walked_on: " (each seed or fixture `path` and what it `holds`)"}
  # What a check kept by its id keeps across versions, its statement reworded or not (`carried/2`).
  @surrounding_fields @placed_fields ++ [:kind, :state, :size, :story]
  # What a version keeps of the one before it when it leaves them out: the parts of the map it
  # touches and the limits it states.
  @kept_fields [:parts, :limits]
  @ask_max 100_000
  @max_checks 30
  @max_sub_tickets 12
  # The most parts of the map one plan names (the `plan.written` schema holds as many).
  @max_parts 30
  @limits [{:checks, @max_checks, "checks"}, {:sub_tickets, @max_sub_tickets, "sub-tickets"}, {:parts, @max_parts, "parts"}]

  @typedoc "A ticket: its issue id, or its events, oldest first."
  @type ticket :: String.t() | [Event.t()]

  @typedoc "One `ask.recorded`: the words, where they came from and the event that holds them."
  @type ask :: %{
          text: String.t() | nil,
          source: String.t() | nil,
          from: String.t() | nil,
          at: DateTime.t() | nil,
          event_id: String.t() | nil
        }

  @typedoc "A note a run tagged: its words, its tag and the event that holds it."
  @type note :: %{text: String.t() | nil, tag: String.t(), at: DateTime.t() | nil, event_id: String.t() | nil}

  @doc "Whether the ticket is groomed: it holds a `plan.written`."
  @spec groomed?(ticket()) :: boolean()
  def groomed?(ticket), do: events(ticket, "plan.written") != []

  @doc """
  The ticket's plan: the payload of its newest `plan.written` (its keys as atoms), with the event's
  id as `:event_id` and its time as `:at`. Nil for a ticket that is not groomed.
  """
  @spec current(ticket()) :: map() | nil
  def current(ticket), do: ticket |> versions() |> List.last()

  @doc "Every version of the ticket's plan, oldest first, each as `current/1` gives the newest."
  @spec versions(ticket()) :: [map()]
  def versions(ticket) do
    for %Event{} = event <- events(ticket, "plan.written"), do: version_read(event)
  end

  @doc "The draft of a plan that `event` (a `plan.drafted`) holds, as `current/1` gives a plan."
  @spec draft_read(Event.t()) :: map()
  def draft_read(%Event{type: "plan.drafted"} = event), do: event |> version_read() |> Map.drop([:began_at, :answers, :update, :services]) |> without_sub_ticket_plans()

  @doc "The `draft` of a split without the plans it holds for its sub-tickets: those are their tickets' own."
  @spec without_sub_ticket_plans(map()) :: map()
  def without_sub_ticket_plans(draft), do: Map.replace_lazy(draft, :sub_tickets, fn entries -> Enum.map(entries, &Map.delete(&1, :plan)) end)

  defp version_read(event), do: event.payload |> Map.drop(@machine_fields) |> Map.merge(%{event_id: event.id, at: event.at}) |> typed()

  # Each check with its type (a plan with no checks, such as a split, reads as stored): a plan
  # written before checks had types reads with the one its
  # `kind` and `proof` derive to, and without the checks that derive to none
  # (`SymphonyElixir.CheckType.typed/1`).
  defp typed(%{checks: checks} = plan), do: %{plan | checks: for(check <- checks, typed = CheckType.typed(check), do: typed)}
  defp typed(plan), do: plan

  # The versions as stored, with every check a version ever held: an id is never given twice.
  defp stored_versions(history), do: for(%Event{type: "plan.written", payload: payload} <- history, do: payload)

  @doc """
  Records `plan` as the next version of the plan of `repo_key`'s ticket `issue_id`: a
  `plan.written` whose `version` is one more than the newest (1 for the first), whatever version
  `plan` names. `opts` are `SymphonyElixir.TicketEvents.record/5`'s, and `new_ask` (below).

  It names the checks: a check that comes with the id a check of an earlier version had keeps it,
  and with it what was recorded for that check; any other (no id, or one no version used) gets a
  new id that no version of the ticket ever used (`c1`, `c2`, and on from the highest ever used).
  A check that keeps an id and its type keeps what it leaves out of what the newest version holding
  that id recorded, so a later turn that writes the checks again never drops it: its `kind` and
  `statement`, where it is walked
  (`setting`, `walked_on`), the app `state` it needs, its `size` and `story`, the client it drives
  (`part` with its `platform`) and, while its `statement` is the same, what proves it (`action`,
  `expect`, and `search` with its `path`: a check that gives another `search` gives its `path` too). A
  check reworded says what proves it again. Neither `setting` nor `walked_on` is
  required: a plan written before them stays valid. A kept setting whose
  `page` is free text, from a plan written before the start place was data, is carried as the data
  it reads as (`SymphonyElixir.QaPages.started/1`).

  Besides what the type's schema refuses (`{:invalid_payload, fields}`), a plan is refused, with
  what is wrong in plain words (`{:invalid_plan, reasons}`), when it holds more than
  `max_checks/0` checks or `max_sub_tickets/0` sub-tickets, two checks share an id, a `qa`
  check names no `action` or nothing to `expect`, two sub-tickets share a key, or a sub-ticket
  waits `after` itself or a key the plan does not hold. With `qa_setting: true` (a later Conductor
  turn's plan), a `qa` check new to the plan that names no `setting` or no `walked_on` is refused
  too. Nothing is written then.

  With `map:` (the repository's architecture map, `SymphonyElixir.RepoManifest`), the plan is
  checked against it too: every id of its `parts` is a part of the map, and a `qa` check new to the
  plan names the client it drives (`part`, a part of kind `client` that the plan's parts reach,
  `SymphonyElixir.RepoManifest.Reach.trace_parts/2`) and the `platform` it is driven on, one of the
  client's (none for a client on no platform, a command line); a `part` or `platform` a kept check
  gives is checked the same way. A plan that names no parts is refused, whoever writes it: a version
  that leaves out `parts` or `limits` keeps the ones of the version before it, so only a plan
  written before plans named parts must name them when it is written again. A stored plan is read
  as it was written. Without a map neither is checked: a repository with no map plans as before,
  and so do Symphony's own writes of the stored plan (its sub-tickets' identifiers, the QA state
  check's correction), which change no part and no check.

  A check new to the plan whose `setting` names no `window` or no `appearance` is refused, with the
  sizes and appearances its client declares on the map (`SymphonyElixir.TicketPlan.Opening`): neither
  has a default. Of a client that declares places on the map, a new check whose `setting` names no
  `place` is refused too, and so is any check that names a place or a param the client does not declare,
  or a new one that names a fixture folder that is neither in the repository nor added by the change, each with the valid
  ones (`SymphonyElixir.TicketPlan.Opening.unknown_starts/4`; `folders:` lists a directory's, the base
  branch's when left out). A window of a declared size is stored with its name. A stored plan whose checks name
  none still runs: the QA pass reads them as the size the app opens at (`SymphonyElixir.Runner.QaTarget`).

  Outcomes bind: a version that removes an `outcome` check of the version before it, or changes
  its statement, is refused the same way, unless an `ask.recorded` was written after that version.
  A new ask is what permits changing what the ticket must reach. The first version is free. A
  caller that records the new ask right after the version it permits says so with `new_ask: true`,
  and one whose version states its own reason for changing them (the Conductor's, at any turn) with
  `change_outcomes: true`. A draft published as the plan (`draft/4`) keeps the ids its checks have
  (`ids_kept: true`).

  A version written asks the PR and CI watcher to read the ticket now
  (`SymphonyElixir.PrWatch.read_ticket/2`): the code on its pull request is behind the new plan,
  so a merge GitHub would make on its own is held on that read, not on the next timer.
  """
  @spec write(String.t() | nil, String.t(), map(), keyword()) :: {:ok, Event.t()} | {:error, term()}
  def write(repo_key, issue_id, plan, opts \\ []) when is_binary(issue_id) and is_map(plan) do
    history = issue_id |> RunStore.list_ticket_events(types: ["plan.written", "ask.recorded"]) |> List.wrap() |> Enum.filter(&is_struct(&1, Event))
    earlier = stored_versions(history)
    {ids_kept?, opts} = Keyword.pop(opts, :ids_kept, false)
    payload = versioned(plan, earlier, ids_kept?)

    {new_ask?, opts} = Keyword.pop(opts, :new_ask, false)
    {change?, opts} = Keyword.pop(opts, :change_outcomes, false)
    {qa_setting?, opts} = Keyword.pop(opts, :qa_setting, false)
    binding = if new_ask? or change?, do: [], else: history

    {map, opts} = Keyword.pop(opts, :map)
    {folders, opts} = Keyword.pop(opts, :folders, folders_at_base(repo_key))

    {payload, unstated} = stated(payload, plan, earlier)

    with :ok <- sized(payload),
         {:ok, valid} <- Types.validate("plan.written", payload, :machine, nil),
         valid = Opening.with_window_names(valid, map),
         refused = reasons(unstated) ++ unplaced(valid, earlier, qa_setting?) ++ unmapped(valid, earlier, map),
         refused = changed_outcomes(valid, binding, unstated) ++ refused ++ unopened(valid, earlier, map, folders),
         :ok <- coherent(valid, refused),
         {:ok, event} <- TicketEvents.record(repo_key, issue_id, "plan.written", valid, opts) do
      TicketProjection.changed(repo_key, issue_id)
      # A new version holds a merge the code is behind (`SymphonyElixir.PrDecision`'s R9a): the
      # watcher reads the ticket at once, so auto-merge goes off before GitHub can land the old code.
      :ok = PrWatch.read_ticket(repo_key, issue_id)
      {:ok, event}
    end
  end

  @doc """
  Records `plan` as the next draft of the first plan of `repo_key`'s ticket `issue_id`: a
  `plan.drafted` with the version it assigns, its checks named and refused as `write/4` does, so a
  draft can be published as it stands. A check keeps the id an earlier draft gave it. No outcome of
  an earlier draft binds. `plan` also holds the draft's own fields (`began_at`, `answers`, `update`,
  `services`). A draft is no plan: only `write/4` makes one. With `opts[:map]` it is checked against
  the map as `write/4` checks a plan.

  The `plan` a split's draft holds for a sub-ticket is checked and its checks named the same way, against
  the map of that sub-ticket's repository, and the reasons it is refused for name the sub-ticket. With
  `ids_kept: true` the checks keep the ids they come with (such a plan, drafted on its own ticket:
  `draft_split_off/4`).
  """
  @spec draft(String.t(), String.t(), map(), keyword()) :: {:ok, Event.t()} | {:error, term()}
  def draft(repo_key, issue_id, plan, opts) when is_binary(issue_id) and is_map(plan) do
    earlier = for %Event{payload: payload} <- events(issue_id, "plan.drafted"), do: payload
    {ids_kept?, opts} = Keyword.pop(opts, :ids_kept, false)
    payload = versioned(plan, earlier, ids_kept?)
    {map, opts} = Keyword.pop(opts, :map)
    {folders, opts} = Keyword.pop(opts, :folders, folders_at_base(repo_key))
    {payload, unstated} = stated(payload, plan, earlier)
    {payload, sub_unstated} = with_sub_ticket_plans(payload, earlier)

    with :ok <- sized(payload),
         {:ok, valid} <- Types.validate("plan.drafted", payload, :machine, nil),
         valid = Opening.with_window_names(valid, map),
         {valid, sub_faults} = checked_sub_ticket_plans(valid, earlier, sub_unstated, {repo_key, map, folders}),
         unreachable = unmapped(valid, earlier, map) ++ unopened(valid, earlier, map, folders),
         :ok <- coherent(valid, reasons(unstated) ++ unreachable ++ sub_faults),
         do: TicketEvents.record(repo_key, issue_id, "plan.drafted", valid, opts)
  end

  @doc """
  Records the `plan` a split wrote for a sub-ticket as the first draft of that ticket, `issue_id` of
  `repo_key`, its checks under the ids they have. `run_id` is the parent's Grooming turn that wrote it. The
  ticket's loop then starts with the trace, when the ticket is about to start
  (`SymphonyElixir.Conductor.PlanTrace`). A plan refused by now is said in a note on the ticket, which is groomed from its ask.
  """
  @spec draft_split_off(String.t(), String.t(), map(), String.t() | nil) :: :ok
  def draft_split_off(repo_key, issue_id, plan, run_id) do
    drafted = Map.merge(plan, %{reason: "Grooming", by: "grooming", began_at: DateTime.to_iso8601(DateTime.utc_now())})
    opts = [ids_kept: true, map: RepoManifest.read_at_base(repo_key), run_id: run_id, idempotency: "plan.drafted:split"]

    with {:error, reason} <- draft(repo_key, issue_id, drafted, opts) do
      why = refusal_text(reason)

      Logger.warning("The plan a split wrote was not drafted on its sub-ticket issue_id=#{issue_id} repo_key=#{repo_key} run_id=#{run_id}: #{why}")
      text = "The plan written for this ticket when its parent was split could not be taken, so it gets one of its own: #{why}."
      _noted = TicketEvents.record(repo_key, issue_id, "note", %{text: String.slice(text, 0, 4_000), status: true}, idempotency: "grooming.split_plan")
    end

    :ok
  end

  defp refusal_text({:invalid_plan, reasons}), do: Enum.join(reasons, "; ")
  defp refusal_text(reason), do: FailureCause.describe(reason)

  # Each sub-ticket's plan with its checks named, against the plans earlier drafts held under its key,
  # and what its checks leave unsaid, by that key.
  defp with_sub_ticket_plans(%{sub_tickets: [_ | _] = entries} = plan, earlier) do
    {entries, unstated} =
      Enum.map_reduce(entries, %{}, fn
        %{key: key, plan: %{} = given} = entry, unstated ->
          before = sub_ticket_plans(earlier, key)
          {named, missing} = given |> versioned(before, false) |> Map.delete(:version) |> stated(given, before)
          {%{entry | plan: named}, Map.put(unstated, key, reasons(missing))}

        entry, unstated ->
          {entry, unstated}
      end)

    {%{plan | sub_tickets: entries}, unstated}
  end

  defp with_sub_ticket_plans(plan, _earlier), do: {plan, %{}}

  defp sub_ticket_plans(drafts, key), do: for(draft <- drafts, %{key: ^key, plan: %{} = plan} <- field(draft, :sub_tickets) || [], do: plan)

  # Each sub-ticket's plan read as a plan of its own ticket's is, with the reasons it is refused for.
  defp checked_sub_ticket_plans(plan, earlier, unstated, own) do
    {entries, faults} =
      plan
      |> Map.get(:sub_tickets, [])
      |> Enum.map(fn
        %{key: key, plan: %{} = given} = entry ->
          {map, folders} = map_of(entry, own)
          given = Opening.with_window_names(given, map)
          before = sub_ticket_plans(earlier, key)
          unreachable = unmapped(given, before, map) ++ unopened(given, before, map, folders)
          {%{entry | plan: given}, in_sub_ticket(unstated[key] ++ incoherent(given) ++ unreachable, key)}

        entry ->
          {entry, []}
      end)
      |> Enum.unzip()

    {if(entries == [], do: plan, else: %{plan | sub_tickets: entries}), List.flatten(faults)}
  end

  defp in_sub_ticket(faults, key), do: Enum.map(faults, &"in the `plan` of sub-ticket #{key}, #{&1}")

  defp map_of(%{repo: repo}, {repo_key, _map, _folders}) when is_binary(repo) and repo != repo_key,
    do: {RepoManifest.read_at_base(repo), folders_at_base(repo)}

  defp map_of(_entry, {_repo_key, map, folders}), do: {map, folders}

  # Reads the folders of a directory on the repository's base branch, by name.
  defp folders_at_base(repo_key), do: &RepoManifest.folders_at_base(repo_key, &1)

  # The plan with the version after `earlier`, and its checks' ids: the ones it comes with, or the
  # ones the earlier versions leave it.
  defp versioned(plan, earlier, ids_kept?) do
    plan = plan |> Map.drop([:version, "version"]) |> Map.put(:version, length(earlier) + 1) |> kept(List.last(earlier))
    if ids_kept?, do: plan, else: plan |> identified(earlier) |> carried(earlier)
  end

  # Only a check kept by its id and its type takes its kind and statement from the stored one. What
  # another left out is stood in for, so the rest of the plan `given` is read too, and refused with it.
  # The reasons are under the id of the check each is about, `:plan` for the plan's own.
  defp stated(plan, given, earlier) do
    used = used_ids(earlier)
    checks = checks_of(plan)
    unstated = for {check, as_given} <- Enum.zip(checks, checks_of(given)), reason <- unstated(check, check_id(as_given), used), do: {check_id(check), reason}
    kinds_left_out? = Enum.any?(checks_of(given), &is_nil(field(&1, :kind)))
    outcome? = unstated != [] or not kinds_left_out? or Enum.any?(checks, &(field(&1, :kind) == "outcome"))

    case unstated ++ if(outcome?, do: [], else: [plan: "the plan holds no check of kind `outcome`"]) do
      [] -> {plan, []}
      unstated -> {put_field(plan, :checks, Enum.map(checks, &stood_in/1)), unstated}
    end
  end

  defp reasons(unstated), do: Enum.map(unstated, &elem(&1, 1))

  defp unstated(check, given_id, used) do
    case for(name <- [:kind, :statement], is_nil(field(check, name)), do: "`#{name}`") do
      [] -> []
      missing -> ["#{unkept(check_id(check), given_id, used)}: it says its #{Enum.join(missing, " and its ")}"]
    end
  end

  defp unkept(id, given_id, used) do
    cond do
      id in used -> "check #{id} is given another type"
      given_id in [nil, id] -> "check #{id} is new"
      true -> "the plan holds no check #{given_id}, so it is a new one, #{id}"
    end
  end

  defp stood_in(check), do: for({name, value} <- [kind: "evidence", statement: "(none)"], is_nil(field(check, name)), reduce: check, do: (check -> put_field(check, name, value)))

  defp checks_of(plan), do: for(%{} = check <- List.wrap(field(plan, :checks)), do: check)

  # The parts and limits of the version before, for a version that leaves them out.
  defp kept(plan, nil), do: plan

  defp kept(plan, before) do
    for name <- @kept_fields, is_nil(field(plan, name)), value = field(before, name), not is_nil(value), reduce: plan do
      plan -> put_field(plan, name, value)
    end
  end

  # A check new to the plan that QA opens an app for names the window's size and the appearance it
  # opens in, by the rule QA opens it by (`Opening.unnamed/3`), and starts from a place and on data the
  # app has (`Opening.unknown_starts/4`). Symphony's own writes of a drafted or
  # stored plan name no map and no new check.
  defp unopened(plan, earlier, map, folders) do
    checks = Enum.filter(plan.checks, &CheckType.placed?/1)
    {kept_ids, clients} = {kept_ids(plan, earlier), Opening.clients(plan, map)}
    Opening.unnamed(checks, kept_ids, clients) ++ Opening.unknown_starts(checks, kept_ids, clients, folders)
  end

  # Against the repository's map: the plan names parts, all the map's, and each QA check names a
  # client the parts reach and one of its platforms (required of a check new to the plan). A map
  # that places no change (`RepoManifest.places_changes?/1`) asks for none: QA runs every playbook
  # on such a change, routing no check by client. Nor does one Symphony cannot read: a plan is never
  # held on it (the ticket fixing the manifest included); the repository's runs are, at the
  # dispatch gate, which shows it as "Invalid manifest".
  defp unmapped(_plan, _earlier, nil), do: []
  defp unmapped(_plan, _earlier, :unreadable), do: []

  defp unmapped(plan, earlier, %RepoManifest{} = map) do
    if RepoManifest.places_changes?(map), do: placed_parts(plan, earlier, map), else: []
  end

  defp placed_parts(plan, earlier, map) do
    case Map.get(plan, :parts) || [] do
      [] -> ["the plan names no `parts`: name the parts of the repository's map it touches" | mapped(plan, earlier, map, [])]
      parts -> mapped(plan, earlier, map, parts)
    end
  end

  defp mapped(plan, earlier, map, parts) do
    by_id = Map.new(map.parts, &{&1.id, &1})
    # With no parts named, what they reach is not known: the rest of each check is still read.
    reached = if parts == [], do: Enum.map(map.parts, & &1.id), else: map |> Reach.trace_parts(parts) |> Map.fetch!(:parts)
    kept = kept_ids(plan, earlier)

    unknown = for id <- parts, not Map.has_key?(by_id, id), do: "part #{id} is not on the repository's map"
    unknown ++ for(check <- plan.checks, CheckType.walked?(check), reason <- driven(check, check.id in kept, by_id, reached), do: reason)
  end

  defp driven(%{id: id} = check, kept?, by_id, reached) do
    part = Map.get(check, :part)
    platform = Map.get(check, :platform)

    case by_id[part] do
      nil when is_nil(part) -> if kept?, do: [], else: ["QA check #{id} names no `part`: the client of the map it drives"]
      nil -> ["QA check #{id} drives #{part}, which is not on the repository's map"]
      %Part{kind: :client} = client -> client_driven(id, client, platform, reached)
      %Part{kind: kind} -> ["QA check #{id} drives #{part}, a #{kind}: QA drives a client"]
    end
  end

  defp client_driven(id, %Part{id: part, platforms: platforms}, platform, reached) do
    names = Enum.map(platforms, &Atom.to_string/1)

    unreached = if part in reached, do: [], else: ["QA check #{id} drives #{part}, which the plan's parts do not reach"]

    unreached ++
      cond do
        names == [] and not is_nil(platform) -> ["QA check #{id} names platform #{platform}, and #{part} runs on none"]
        names != [] and platform not in names -> ["QA check #{id} must name the `platform` it drives #{part} on: one of #{Enum.join(names, ", ")}"]
        true -> []
      end
  end

  # A plan a person can read: no more checks or sub-tickets than the limits.
  defp sized(plan) do
    own = for %{key: key, plan: %{} = given} <- List.wrap(field(plan, :sub_tickets)), fault <- in_sub_ticket(oversized(given), key), do: fault
    reasons = oversized(plan) ++ own
    if reasons == [], do: :ok, else: {:error, {:invalid_plan, reasons}}
  end

  defp oversized(plan) do
    for {key, max, what} <- @limits,
        entries = field(plan, key),
        is_list(entries) and length(entries) > max,
        do: "a plan holds at most #{max} #{what}, and this one holds #{length(entries)}"
  end

  # Each check under an id of its own: the one it kept from an earlier version, else a new one no
  # version of the ticket ever used, so a new check never meets what was recorded for an old one.
  defp identified(plan, earlier) do
    key = if is_map_key(plan, "checks"), do: "checks", else: :checks

    case Map.get(plan, key) do
      checks when is_list(checks) -> Map.put(plan, key, identify(checks, used_ids(earlier)))
      _not_a_list -> plan
    end
  end

  defp identify(checks, used) do
    newest = used |> Enum.flat_map(&number/1) |> Enum.max(fn -> 0 end)

    {checks, _newest} =
      Enum.map_reduce(checks, newest, fn check, newest ->
        if is_map(check) and check_id(check) not in used, do: {put_id(check, "c#{newest + 1}"), newest + 1}, else: {check, newest}
      end)

    checks
  end

  # A check that keeps the id and the type of a stored one keeps what it leaves out of it: a later
  # turn never drops it. What proves a check is carried only while its statement is the same.
  defp carried(plan, earlier) do
    key = if is_map_key(plan, "checks"), do: "checks", else: :checks
    stored = stored_checks(earlier)

    case Map.get(plan, key) do
      checks when is_list(checks) -> Map.put(plan, key, Enum.map(checks, &carry(&1, stored)))
      _not_a_list -> plan
    end
  end

  defp carry(check, stored) do
    with %{} <- check, %{} = before <- Map.get(stored, check_id(check)), true <- same_type?(check, before) do
      Enum.reduce(carried_fields(check, before), check, &keep_stored(&2, before, &1))
    else
      _new_or_other_type -> check
    end
  end

  defp carried_fields(check, before) do
    [:statement | @surrounding_fields] ++
      if(CheckType.of(check) == CheckType.of(before), do: driven_fields(check, before) ++ proving_fields(check, before), else: [])
  end

  # A client given anew takes no stored platform.
  defp driven_fields(check, before), do: if(field(check, :part) in [nil, field(before, :part)], do: [:part, :platform], else: [])

  # A text given anew is never searched under the stored path.
  defp proving_fields(check, before) do
    searched = if field(check, :search) in [nil, field(before, :search)], do: [:search, :path], else: []
    if same_statement?(check, before), do: [:action, :expect | searched], else: []
  end

  # The type of a check written before types is the one it reads as. A `qa_step` and a
  # `design_match` are both looked at on a screen, so one rewritten as the other keeps where.
  defp same_type?(check, before) do
    types = [CheckType.of(check), CheckType.of(before)]
    Enum.uniq(types) == [hd(types)] or Enum.sort(types) == ["design_match", "qa_step"]
  end

  # A check that leaves its statement out keeps it.
  defp same_statement?(check, before) do
    is_nil(field(check, :statement)) or String.trim(to_string(field(check, :statement))) == String.trim(to_string(field(before, :statement)))
  end

  defp keep_stored(check, before, name) do
    if is_nil(field(check, name)) and not is_nil(field(before, name)),
      do: put_field(check, name, stored(name, field(before, name))),
      else: check
  end

  # A stored setting whose page is a plan's free text from before it is carried as data.
  defp stored(:setting, setting), do: QaPages.started(setting)
  # `qa` was a kind before checks had types: such a check supports an outcome and is none.
  defp stored(:kind, "qa"), do: "evidence"
  defp stored(_name, value), do: value

  # With `qa_setting: true` a `qa` check new to the plan says where it is walked and on what state;
  # one kept from a version that had neither may still go without (a plan from before them).
  defp unplaced(_plan, _earlier, false), do: []

  defp unplaced(plan, earlier, true) do
    kept = kept_ids(plan, earlier)
    for %{id: id} = check <- plan.checks, CheckType.walked?(check), id not in kept, name <- @placed_fields, not Map.has_key?(check, name), do: "QA check #{id} has no #{name}#{@placed_why[name]}"
  end

  # The checks of `plan` that stand as they were proved before: one given another type is new to it,
  # and says what that type asks of a new check.
  defp kept_ids(plan, earlier) do
    stored = stored_checks(earlier)
    for %{id: id} = check <- plan.checks, %{} = before <- [stored[id]], CheckType.of(check) == CheckType.of(before), do: id
  end

  defp stored_checks(versions), do: for(%{checks: checks} <- versions, %{} = check <- checks, into: %{}, do: {check_id(check), check})

  defp used_ids(versions), do: for(%{checks: checks} <- versions, check <- checks, uniq: true, do: check_id(check))

  defp number("c" <> digits) do
    case Integer.parse(digits) do
      {number, ""} -> [number]
      _other -> []
    end
  end

  defp number(_id), do: []

  defp check_id(check), do: field(check, :id)
  defp put_field(check, name, value), do: Map.put(check, if(Enum.any?(Map.keys(check), &is_binary/1), do: Atom.to_string(name), else: name), value)
  defp put_id(check, id), do: check |> Map.drop([:id, "id"]) |> Map.put(if(Enum.any?(Map.keys(check), &is_binary/1), do: "id", else: :id), id)

  # Outcomes bind: a version that drops an outcome check of the one before it, or rewords it, is
  # refused, unless the person asked for something since that version was written.
  # A check that says no kind or statement is refused for that, and not as an outcome changed.
  defp changed_outcomes(plan, history, unstated) do
    {newer, older} = history |> Enum.reverse() |> Enum.split_while(&(&1.type != "plan.written"))
    unstated = Enum.map(unstated, &elem(&1, 0))

    case older do
      [%Event{payload: previous} | _rest] when newer == [] ->
        for %{} = check <- field(previous, :checks),
            field(check, :kind) == "outcome",
            field(check, :id) not in unstated,
            CheckType.typed(check),
            change = outcome_change(check, plan.checks),
            do: change

      _first_version_or_new_ask ->
        []
    end
  end

  defp outcome_change(check, checks) do
    id = field(check, :id)

    case Enum.find(checks, &(&1.id == id)) do
      %{kind: "outcome", statement: statement} ->
        if String.trim(statement) == String.trim(to_string(field(check, :statement))), do: nil, else: "outcome check #{id} was reworded, and no new ask says so"

      _dropped ->
        "outcome check #{id} was removed, and no new ask says so"
    end
  end

  defp coherent(plan, refused) do
    reasons = refused ++ incoherent(plan)
    if reasons == [], do: :ok, else: {:error, {:invalid_plan, reasons}}
  end

  defp incoherent(plan) do
    checks = plan.checks
    sub_tickets = Map.get(plan, :sub_tickets, [])
    keys = Enum.map(sub_tickets, & &1.key)

    repeated("check id", Enum.map(checks, & &1.id)) ++
      for(check <- checks, CheckType.walked?(check), field <- [:action, :expect], not Map.has_key?(check, field), do: "QA check #{check.id} has no #{field}") ++
      for(%{type: "removed"} = check <- checks, not Map.has_key?(check, :search), do: "check #{check.id} is of type `removed` and names no `search`") ++
      repeated("sub-ticket key", keys) ++
      for(%{key: key} = entry <- sub_tickets, after_key <- Map.get(entry, :after, []), after_key == key or after_key not in keys, do: "sub-ticket #{key} waits after #{after_key}")
  end

  defp repeated(what, values), do: for(value <- Enum.uniq(values -- Enum.uniq(values)), do: "#{what} #{value} is used twice")

  @doc "The most characters one ask holds (`ask.recorded`'s `text`). A longer one is never cut: it is not recorded."
  @spec ask_max() :: pos_integer()
  def ask_max, do: @ask_max

  @doc "The most checks one plan version holds."
  @spec max_checks() :: pos_integer()
  def max_checks, do: @max_checks

  @doc "The most parts of the repository's map one plan version names."
  @spec max_parts() :: pos_integer()
  def max_parts, do: @max_parts

  @doc "The most sub-tickets one plan version holds."
  @spec max_sub_tickets() :: pos_integer()
  def max_sub_tickets, do: @max_sub_tickets

  @doc "Every ask of the ticket, oldest first (`t:ask/0`)."
  @spec ask(ticket()) :: [ask()]
  def ask(ticket) do
    for %Event{payload: payload} = event <- events(ticket, "ask.recorded") do
      %{text: field(payload, :text), source: field(payload, :source), from: field(payload, :from), at: event.at, event_id: event.id}
    end
  end

  @doc """
  What is asked now, oldest first. What a person wrote always stands: the ask as filed (`linear`,
  `control`) and each `message` added to it. A `parent` ask is the whole ask as the parent's
  Conductor writes it (`SymphonyElixir.Conductor.Tree`'s `rewrite`), so it replaces the parent's
  earlier ones, and nothing else. The replaced ones stay in `ask/1`.
  """
  @spec standing_ask(ticket()) :: [ask()]
  def standing_ask(ticket) do
    asks = ask(ticket)
    newest = parent_ask(asks)
    Enum.filter(asks, &(&1.source != "parent" or &1 == newest))
  end

  @doc """
  `standing_ask/1` for a text that shows no sources: when both a person's words and a parent's ask
  stand, each one's text opens with a line that says whose it is.
  """
  @spec labelled_ask(ticket()) :: [ask()]
  def labelled_ask(ticket) do
    standing = standing_ask(ticket)
    {parents, persons} = Enum.split_with(standing, &(&1.source == "parent"))
    if parents == [] or persons == [], do: standing, else: Enum.map(standing, &%{&1 | text: "#{whose(&1)}\n\n#{&1.text}"})
  end

  defp whose(%{source: "parent", from: from}) when is_binary(from), do: "[The newest version of the ask from the parent ticket, #{from}:]"
  defp whose(%{source: "parent"}), do: "[The newest version of the ask from the parent ticket:]"
  defp whose(%{source: "message"}), do: "[Added to the ask by the person:]"
  defp whose(_filed), do: "[The ask as the person filed it:]"

  @doc """
  The whole ask a parent's Conductor last gave the ticket, else the one it was filed with; nil for a
  ticket with neither. A person's message is no whole ask, so it is never this one.
  """
  @spec whole_ask(ticket()) :: ask() | nil
  def whole_ask(ticket) do
    asks = ask(ticket)
    parent_ask(asks) || asks |> Enum.reject(&(&1.source == "message")) |> List.last()
  end

  defp parent_ask(asks), do: asks |> Enum.filter(&(&1.source == "parent")) |> List.last()

  @doc "The ids of the messages the ticket's ask holds word for word: a text that writes the ask writes them there."
  @spec messages_in_ask(ticket()) :: MapSet.t(String.t())
  def messages_in_ask(ticket), do: for(%{source: "message", from: id} <- ask(ticket), is_binary(id), into: MapSet.new(), do: id)

  @doc """
  Records what a person asked for on `repo_key`'s ticket `issue_id`, word for word, as an
  `ask.recorded`. `opts[:source]` says where it came from (`linear`, the default, `message`,
  `parent` or `control`) and `opts[:from]` the parent ticket or the message event; the other `opts` are
  `SymphonyElixir.TicketEvents.record/5`'s.
  """
  @spec record_ask(String.t() | nil, String.t(), String.t(), keyword()) :: {:ok, Event.t()} | {:error, term()}
  def record_ask(repo_key, issue_id, text, opts \\ []) when is_binary(issue_id) do
    {ask, opts} = Keyword.split(opts, [:source, :from])
    payload = %{text: text, source: Keyword.get(ask, :source, "linear"), from: Keyword.get(ask, :from)}

    with {:ok, event} <- TicketEvents.record(repo_key, issue_id, "ask.recorded", payload, opts) do
      TicketProjection.changed(repo_key, issue_id)
      {:ok, event}
    end
  end

  @doc "The notes of the ticket that carry a tag (`discovery`, `base_fault`), oldest first (`t:note/0`)."
  @spec notes(ticket()) :: [note()]
  def notes(ticket) do
    for %Event{payload: payload} = event <- events(ticket, "note"), tag = field(payload, :tag), is_binary(tag) do
      %{text: field(payload, :text), tag: tag, at: event.at, event_id: event.id}
    end
  end

  @doc """
  The issue id of the parent of the ticket `issue_id`: the ticket whose identifier its record names
  as its parent. Nil when the ticket has no parent, or Symphony holds no record of it.
  """
  @spec parent_id(String.t()) :: String.t() | nil
  def parent_id(issue_id) when is_binary(issue_id) do
    with %{parent: %{identifier: identifier}} when is_binary(identifier) <- RunStore.get_ticket_state(issue_id),
         records when is_list(records) <- RunStore.list_all_ticket_states(),
         %{issue_id: parent_id} <- Enum.find(records, &(Map.get(&1, :issue_identifier) == identifier)) do
      parent_id
    else
      _none -> nil
    end
  end

  defp events(issue_id, type) when is_binary(issue_id), do: issue_id |> RunStore.list_ticket_events(types: [type]) |> List.wrap() |> events(type)
  defp events(events, type) when is_list(events), do: Enum.filter(events, &match?(%Event{type: ^type}, &1))

  # A payload validated on write has atom keys; a stored record may have kept strings.
  defp field(payload, key), do: Map.get(payload, key, Map.get(payload, Atom.to_string(key)))
end
