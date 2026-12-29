defmodule SymphonyElixir.RemoteRuns.Placement do
  @moduledoc """
  Picks the host a ticket's next remote run goes to (`SymphonyElixir.RemoteRuns.Dispatcher`).

  Placement is sticky: the host the ticket's last run was dispatched to (its last `run.dispatched`
  event) comes first while it is still enrolled and takes runs of the kind, since the ticket's
  sandbox lives there. The sandbox is a folder and holds no place, so the run goes back only while
  that host has a free place for it, the ticket's own aside (`Places.free_for/3`). When it has none,
  the run goes to another host of the same system only if the work Symphony keeps saved for that
  system (`SymphonyElixir.RemoteRuns.SavedWork`: the other host puts it back) is the save of the
  latest run that worked in that sandbox (`runs_on/2`; a QA run changes nothing there, and saves
  nothing), or when only QA runs went into it. Otherwise the sandbox holds work no save
  has, and the run waits for a place on that host, which the refusal names (`{:last_host_full,
  name}`): a save older than the sandbox is never what a run goes on from. A full host that no longer
  lists the sandbox, in a report that came after the last run there ended, holds nothing to wait for:
  the ticket is placed like one with no sandbox. A host whose agent counts each sandbox as a place
  held (no `places_by_runs` in its report) takes the run back into the sandbox it lists however full
  it is, since that folder is the ticket's place there. A sandbox removed since
  (a `run.removed` that names that run: the ticket ended or started over) is nowhere any more, so
  the ticket is placed afresh like any other: on the enrolled host of the kind with a free slot where
  an even part of the memory is the largest (`Places.even_memory_part_mb/2`, for Linux VMs), then the one with the most free
  slots, the oldest first on a tie, one that holds the pinned Claude Code before any that is still to
  fetch it. A run with a sandbox of its own (a pull request's run, whose
  sandbox is made for it and removed at its end) has no host to go back to, and is placed afresh too.

  A host takes runs of the kind its agent last reported (`last_report["capacity"]["host_kind"]`,
  `linux` or `macos`) while it reports: a host whose last report is older than three minutes (six
  of the agent's 30-second passes) is silent, and takes no run. Its free places are
  `SymphonyElixir.RemoteRuns.Places`' to count. A dispatch's pick reserves its host's place (`reserve_for`)
  until the run's spec is kept or the dispatch gives up (`Places.release/1`), and the pick and the
  reservation are made under one lock, so dispatches at the same time never take one free place twice.
  A host VM a person stops is stopped under the same lock (`exclusively/1`).

  A host whose agent updates, or runs another build than the one Symphony serves, takes no run
  (`SymphonyElixir.Infrastructure.AgentUpdate.updating?/2`), nor GitHub job. A run is held for it rather than refused:
  `{:updating, name}` when no other host takes the run now and such a host would meet it, and when it is the ticket's
  last host and holds work in its sandbox no save has, as a full last host is waited for.
  """

  alias SymphonyElixir.ClaudeCode.Release
  alias SymphonyElixir.{GitHubRunners, Infrastructure, TicketEvents}
  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{JobVmSettings, VmLimits}
  alias SymphonyElixir.RemoteRuns.{MacQueue, Places, SavedWork}

  # How long a host may go without reporting before it is silent: six of its agent's 30-second passes.
  @silent_after_seconds 180
  # The events that say which runs went into a ticket's sandbox on a host (`runs_on/2`).
  @sandbox_run_types ~w(run.dispatched work.save_asked run.finished)

  @type host_kind :: :linux | :macos

  @doc "How long a host may go without reporting before it is silent, in seconds."
  @spec silent_after_seconds() :: pos_integer()
  def silent_after_seconds, do: @silent_after_seconds

  @type refusal ::
          :no_host
          | full()
          | {:missing, [String.t()]}
          | {:refused, String.t(), String.t()}
          | {:stopped, String.t(), String.t()}
          | {awaited_for(), String.t()}

  @typedoc "What a host that takes no run now is waited for: its agent's update, or its VM's new size."
  @type awaited_for :: :updating | :resizing

  @typedoc """
  Why hosts that would take a run have no place for it now: every place is held; the host that holds the ticket's
  sandbox, and work in it no save has, is full (its name); one host's free places are kept for GitHub jobs; one host's
  memory is low (its name, the MB free and the MB a run needs); the Mac runs as many VMs as it can (its name); or the Mac's
  last place goes to GitHub jobs that stand before the ticket in the queue (its name, `SymphonyElixir.RemoteRuns.MacQueue`).
  """
  @type full ::
          :no_free_slot
          | {:last_host_full, String.t()}
          | {:kept_for_github, String.t()}
          | {:low_memory, String.t(), integer(), pos_integer()}
          | {:mac_full, String.t()}
          | {:mac_place_for_github, String.t()}

  @typedoc "Host capabilities a run needs, each with the least version it needs or `true` for any."
  @type requirements :: %{String.t() => String.t() | true}

  @typedoc "The ticket a run is placed for: its `issue_id`, and its `repo_key` when a place is reserved, with whatever else the caller holds of it."
  @type ticket :: %{required(:issue_id) => String.t(), optional(atom()) => term()}

  @doc """
  The host for the next run of `ticket` (`issue_id`) on a host of `host_kind`: the ticket's last
  host while its sandbox is there, else the host of the kind where it gets the most memory, then the most free slots. `:no_host`
  when no enrolled host that still reports takes runs of the kind (a host VM draining for its
  new size takes none: `{:resizing, name}` when it would have), `:no_free_slot` when every one
  is full. Options: `now` (the time host reports are measured against, now by default) and
  `own_sandbox` (true for a run whose sandbox is its own, which goes back to no host) and `requires`
  (the host capabilities the run needs, such as a UI adapter's `requires` in its `capabilities.json`:
  a host whose reported `capacity.capabilities` lack one is skipped). `{:missing, capabilities}` when
  hosts of the kind report but none has every capability: the ones the nearest host lacks, which
  `missing_status/1` reads.
  """
  @spec pick(ticket(), host_kind(), keyword()) :: {:ok, String.t()} | {:error, refusal()}
  def pick(%{issue_id: issue_id} = ticket, host_kind, opts \\ []) when host_kind in [:linux, :macos] do
    all_hosts = Infrastructure.list_hosts()
    hosts = taking_hosts(host_kind, all_hosts, opts)
    requirements = Keyword.get(opts, :requires, %{})
    capable = Enum.filter(hosts, &(lacking(&1, requirements) == []))
    awaited = host_kind |> awaited_hosts(all_hosts, opts) |> Enum.filter(fn {host, _why} -> lacking(host, requirements) == [] end)
    previous = previous_host(issue_id, opts)

    picked =
      cond do
        last = Enum.find(awaited, fn {host, _why} -> host.id == previous end) -> awaited_refusal(last)
        hosts == [] -> {:error, :no_host}
        capable == [] -> {:error, {:missing, hosts |> Enum.map(&lacking(&1, requirements)) |> Enum.min_by(&length/1)}}
        host = Enum.find(capable, &(&1.id == previous)) -> go_back(host, ticket)
        true -> ready_first([{host_kind, capable}], &host_with_room(&1, issue_id))
      end

    or_awaited(picked, awaited)
  end

  @typedoc "One place a run may go: a host kind and the capabilities a host of it needs (`RepoManifest.placement/2`)."
  @type placement_entry :: {host_kind(), requirements()}

  @doc """
  The host for the next run of `ticket` among `entries`, tried in order
  (`SymphonyElixir.RepoManifest.placement/2`), with the host kind it was found for. The ticket's last
  host comes first while it still meets any entry (its sandbox is there), else the first entry with
  a host that meets it and has a free slot, the one that gives it the most memory; hosts that hold the pinned Claude Code
  (`SymphonyElixir.ClaudeCode.Release.ready_on?/1`) are tried for every entry before the others. A host meets an entry when it takes
  runs of the entry's kind and offers every capability the entry requires, its `vm_platform` (the
  machine's report: `hyperv`, `orbstack` or `none`) counted as one. `:no_free_slot` when hosts meet
  an entry but every one is full, or what else keeps them from taking one more (`t:full/0`); `:no_host` when no host takes runs of any entry's kind, or when
  the entries share no requirement; else `{:missing, capabilities}` when no host meets any: the
  capabilities every entry requires, by name, which `missing_status/1` reads ("No host with
  android-emulator").
  A host whose agent declined a start permanently refuses runs
  (`SymphonyElixir.Infrastructure.run_start_refusal/1`) and meets no entry, the ticket's last host
  included; when it is a host that would have met one and no other host has room, `{:refused,
  host_name, reason}`, rather than send it a run it declines again. A host VM a person stopped takes no run either,
  however recently it reported; when it would have met an entry and no host does, `{:stopped, host_name, who}`.
  Options are `pick/3`'s, `requires` aside, and `reserve_for`, the run a dispatch picks for: the
  host's slot is reserved for it, by the calling process, until `release/1` or the process ends. A run that picks again
  (once to take a place before it starts, once as it is sent) gives up the place it reserved for the one it picks now.
  """
  @spec pick_in_order(ticket(), [placement_entry()], keyword()) :: {:ok, String.t(), host_kind()} | {:error, refusal()}
  def pick_in_order(ticket, [_ | _] = entries, opts \\ []) do
    case Keyword.get(opts, :reserve_for) do
      nil ->
        choose_in_order(ticket, entries, opts)

      run_id ->
        sandbox = sandbox_of(ticket, run_id, opts)

        exclusively(fn ->
          :ok = Places.release(run_id)
          ticket |> choose_in_order(entries, opts) |> reserve(run_id, sandbox)
        end)
    end
  end

  @doc "Runs `fun` while no dispatch picks a host, and answers what it answers."
  @spec exclusively((-> result)) :: result when result: term()
  def exclusively(fun) when is_function(fun, 0), do: :global.trans({__MODULE__, self()}, fun)

  defp reserve({:ok, host_id, _host_kind} = picked, run_id, sandbox) do
    :ok = Places.reserve(run_id, host_id, :ticket, sandbox)
    picked
  end

  defp reserve(refused, _run_id, _sandbox), do: refused

  defp sandbox_of(ticket, run_id, opts),
    do: if(Keyword.get(opts, :own_sandbox, false), do: Places.own_sandbox(run_id), else: Places.ticket_sandbox(ticket.repo_key, ticket.issue_id))

  defp choose_in_order(%{issue_id: issue_id} = ticket, entries, opts) do
    all_hosts = Infrastructure.list_hosts()

    taking_by_entry =
      for {host_kind, requirements} <- entries do
        {host_kind, requirements, taking_hosts(host_kind, all_hosts, opts)}
      end

    {capable_by_entry, refusing} =
      Enum.map_reduce(taking_by_entry, [], fn {host_kind, requirements, taking}, refusing ->
        {refused, open} = taking |> Enum.filter(&(lacking(&1, requirements) == [])) |> Enum.split_with(&Infrastructure.run_start_refusal/1)
        {{host_kind, open}, refusing ++ refused}
      end)

    previous = previous_host(issue_id, opts)
    capable = for {host_kind, hosts} <- capable_by_entry, host <- hosts, do: {host_kind, host}

    # The hosts that would meet an entry but take no run while their agent updates or their VM is resized: never offered
    # a run, but waited for.
    awaited =
      for {host_kind, requirements} <- entries,
          {host, why} <- awaited_hosts(host_kind, all_hosts, opts),
          lacking(host, requirements) == [],
          do: {host_kind, {host, why}}

    anew = fn capable_by_entry ->
      capable_by_entry
      |> ready_first(&first_with_room(&1, issue_id, unmet_refusal(taking_by_entry, entries)))
      |> or_refused(refusing)
      |> or_stopped(stopped_host(all_hosts, entries))
      |> or_awaited(Enum.map(awaited, &elem(&1, 1)))
    end

    case last_host(capable, awaited, previous) do
      {host_kind, host, :taking} ->
        ticket |> go_back_or_on(host, host_kind, go_back(host, ticket)) |> or_anew(anew, capable_by_entry, host)

      # Its last host updates its agent or is resized: the ticket waits for it as for a full one.
      {host_kind, host, why} ->
        ticket |> go_back_or_on(host, host_kind, awaited_refusal({host, why})) |> or_anew(anew, capable_by_entry, host)

      nil ->
        anew.(capable_by_entry)
    end
  end

  # The ticket's last host among those that take runs, else among those waited for, with which; nil when neither
  # holds it.
  defp last_host(capable, awaited, previous) do
    taking = for {host_kind, host} <- capable, do: {host_kind, host, :taking}
    waited_for = for {host_kind, {host, why}} <- awaited, do: {host_kind, host, why}
    Enum.find(taking ++ waited_for, fn {_host_kind, host, _which} -> host.id == previous end)
  end

  # The work in its sandbox there is saved: another VM of the same system goes on from that save, rather than wait for a
  # place or memory here. Work no save has waits for this host, unless the host no longer holds the sandbox: then there
  # is nothing there to wait for, and the ticket is placed like one that has none.
  defp go_back_or_on(ticket, host, host_kind, went_back) do
    case went_back do
      {:ok, host_id} ->
        {:ok, host_id, host_kind}

      {:error, _full} = refused ->
        events = sandbox_run_events(ticket)

        cond do
          sandbox_gone?(ticket, host, events) -> :anew
          latest_work_saved?(ticket, host, host_kind, events) -> :elsewhere
          true -> refused
        end
    end
  end

  # Events that can't be read say nothing of the sandbox: the run waits for its host, as when no save is known.
  defp sandbox_run_events(%{issue_id: issue_id}),
    do: with({:error, _unread} <- TicketEvents.query(issue_id, types: @sandbox_run_types, limit: :all), do: [])

  # Whether `host` no longer holds the ticket's sandbox: its last report lists its sandboxes, not the ticket's, and came
  # after the end of the last run that went into it there. A report from before that end may be older than the sandbox.
  defp sandbox_gone?(ticket, host, events) do
    with listed when is_list(listed) <- get_in(host, [:last_report, "capacity", "sandboxes"]),
         false <- own_sandbox(ticket) in listed,
         [last_run | _earlier] <- runs_on(events, host.id),
         %{at: %DateTime{} = ended_at} <- Enum.find(events, &(&1.type == "run.finished" and field(&1.payload, :run_id) == last_run)),
         {:ok, reported_at, _offset} <- DateTime.from_iso8601(host.last_reported_at) do
      DateTime.compare(reported_at, ended_at) == :gt
    else
      _listed_or_not_known -> false
    end
  end

  # Placed anew among every capable host when its last host holds nothing of it, among the others when its work
  # goes on from the save.
  defp or_anew(:anew, anew, capable_by_entry, _host), do: anew.(capable_by_entry)
  defp or_anew(:elsewhere, anew, capable_by_entry, host), do: anew.(without(capable_by_entry, host))
  defp or_anew(picked_or_refused, _anew, _capable_by_entry, _host), do: picked_or_refused

  defp without(capable_by_entry, host), do: for({kind, hosts} <- capable_by_entry, do: {kind, Enum.reject(hosts, &(&1.id == host.id))})

  # Whether the save Symphony keeps for the system is the one the latest run that worked in the ticket's sandbox on
  # `host` made: an older save would take the ticket back to before what that sandbox holds. A QA run leaves its clone
  # as it was and saves nothing, so a sandbox only QA ran in holds no work.
  defp latest_work_saved?(%{repo_key: repo_key, issue_id: issue_id}, host, host_kind, events) when is_binary(repo_key) do
    kind = to_string(host_kind)

    case SavedWork.latest(repo_key, issue_id) do
      %{"host_kind" => ^kind, "run_id" => saved_by} when is_binary(saved_by) ->
        case events |> Enum.reject(&qa_dispatch?/1) |> runs_on(host.id) do
          [latest | _earlier] -> latest == saved_by
          # Events that can't be read say nothing of the sandbox.
          [] -> events != []
        end

      _none_or_another_system ->
        false
    end
  end

  defp latest_work_saved?(_ticket, _host, _host_kind, _events), do: false

  defp qa_dispatch?(%{type: "run.dispatched", payload: payload}), do: field(payload, :kind) in [:qa, "qa"]
  defp qa_dispatch?(_event), do: false

  @doc """
  The runs of a ticket that went into its sandbox on host `host_id`, newest first, from the ticket's `events` in the
  order they were recorded (its `run.dispatched`, `work.save_asked` and `run.finished`): each run sent there, a run that
  only saved the work included, but one the host declined because it was full (its `run.finished` says `ended_because:
  host_full`), which never reached the sandbox.
  """
  @spec runs_on([map()], String.t()) :: [String.t()]
  def runs_on(events, host_id) when is_list(events) and is_binary(host_id) do
    declined = for %{type: "run.finished", payload: payload} <- events, field(payload, :ended_because) == "host_full", into: MapSet.new(), do: field(payload, :run_id)

    for %{type: type, payload: payload} <- Enum.reverse(events),
        type in ["run.dispatched", "work.save_asked"],
        field(payload, :host_id) == host_id,
        run_id = field(payload, :run_id),
        not MapSet.member?(declined, run_id),
        do: run_id
  end

  defp field(payload, key), do: Map.get(payload, key) || Map.get(payload, Atom.to_string(key))

  @doc """
  The host with the most room for a GitHub job on `host_kind`, as `pick/3` picks a run's: one whose agent has GitHub's runner
  program ready (`last_report["github_runner"]`), and runs on the processor the job asks for (`:architecture`, as the agent
  names it in `agent_arch`), when it asks for one. Else why none takes it, in words that name every host that could have and
  why each did not (its agent updates, it takes a new size, it is full, its memory is low, it refuses jobs): `{:no_room, why, causes}` when there are
  such Linux VMs, `causes` being what stays the same while only the memory free now moves; `{:waits_for_mac, why}` when all it
  waits for is a place of a Mac. For a macOS job, `:ticket_before` is the ticket that waits for a Mac's place and stands before
  it in the queue (`SymphonyElixir.RemoteRuns.MacQueue`), nil for none.
  """
  def place_github_job(host_kind, opts \\ [])

  @spec place_github_job(atom(), keyword()) ::
          {:ok, String.t()} | {:error, String.t()} | {:no_room, String.t(), [term()]} | {:waits_for_mac, String.t()}
  # A macOS job runs in a job VM of its repository (`:repository_id`), which a Mac's own agent makes: the Mac is what
  # takes it.
  def place_github_job(:macos, opts) do
    with {:ok, unended} <- Runners.fetch_unended(),
         {:ok, held} <- Places.fetch_holders() do
      place_on_mac(Keyword.fetch!(opts, :repository_id), unended, held, opts)
    else
      # The log has why (`Runners.fetch_unended/0`).
      {:error, _reason} -> {:error, "Symphony could not read its GitHub runners."}
    end
  end

  def place_github_job(host_kind, opts) do
    case Places.fetch_holders() do
      {:ok, held} -> place_github_job(host_kind, held, opts)
      # The log has why (`Runners.fetch_unended/0`).
      {:error, _reason} -> {:error, "Symphony could not read its GitHub runners."}
    end
  end

  defp place_github_job(host_kind, held, opts) do
    architecture = Keyword.get(opts, :architecture)
    all_hosts = Infrastructure.list_hosts()
    for_job? = &(takes_github_jobs?(&1) and runs_on?(&1, architecture))
    taking = host_kind |> taking_hosts(all_hosts, opts) |> Enum.filter(for_job?)
    {open, refusing} = Enum.split_with(taking, &(github_job_refusal(&1) == nil))
    awaited = for {host, why} <- awaited_hosts(host_kind, all_hosts, opts), for_job?.(host), do: {host, why}
    rooms = Enum.map(open, &{&1, Places.free(&1, :github_job, held)})

    case Enum.max_by(rooms, fn {_host, {free, _reason}} -> free end, fn -> nil end) do
      {host, {free, _reason}} when free > 0 ->
        {:ok, host.id}

      _none_with_room ->
        full = Enum.map(rooms, &describe_no_room(&1, held))
        awaited = Enum.map(awaited, &build_lasting_refusal(describe_awaited(&1)))
        refusing = Enum.map(refusing, &build_lasting_refusal(describe_refusing(&1, github_job_refusal(&1))))
        refuse_linux_job(full ++ awaited ++ refusing, architecture)
    end
  end

  # Why no Linux VM takes the job: each that could have, with why it did not, or that none takes them.
  defp refuse_linux_job([], architecture), do: {:error, "No Linux VM#{if architecture, do: " on #{architecture}"} takes GitHub jobs."}

  defp refuse_linux_job(refusals, _architecture) do
    {sentences, causes} = Enum.unzip(refusals)
    {:no_room, Enum.join(sentences, " "), causes}
  end

  # Why the host has no place for the job, in a sentence, and what of it is the same at the next look: its free memory
  # moves with each report.
  defp describe_no_room({host, {0, {:low_memory, free, needed}}}, _held) do
    {"#{host.name} has #{VmLimits.gigabytes(max(free, 0))} GB of memory free and a job needs #{VmLimits.gigabytes(needed)}.", {:low_memory, host.id}}
  end

  defp describe_no_room({host, _full}, held), do: build_lasting_refusal(Places.describe_full_for_job(host, held))

  defp build_lasting_refusal(sentence), do: {sentence, sentence}

  defp describe_awaited({host, :updating}), do: "#{host.name} is updating its agent."
  defp describe_awaited({host, :resizing}), do: "#{host.name} is taking a new size."
  defp describe_refusing(host, why), do: "#{host.name}: #{String.trim_trailing(why, ".")}."

  # The Mac with a free slot for one more job of the repository: one whose job VM is the repository's already, else
  # one in whose job VM no runner of another repository goes on. A Mac holds one job VM at a time
  # (`SymphonyElixir.Infrastructure.JobVmSettings`).
  defp place_on_mac(repository_id, unended, held, opts) do
    architecture = Keyword.get(opts, :architecture)
    macs = reporting_macs(architecture, opts)
    {open, refusing} = macs |> Enum.reject(&Infrastructure.host_draining?/1) |> Enum.split_with(&(mac_job_refusal(&1) == nil))
    updating = Enum.filter(macs, &Infrastructure.held_for_agent?/1)
    shut = Enum.map(updating, &describe_awaited({&1, :updating})) ++ Enum.map(refusing, &describe_refusing(&1, mac_job_refusal(&1)))

    case Runners.fetch_kept_job_vms(Enum.map(open, & &1.id)) do
      {:ok, kept} ->
        open |> holder_first(repository_id, kept) |> place_on_first(repository_id, unended, held, shut, opts)

      # The log has why. Placed without it, the start could have a Mac delete the job VM another repository's job
      # waits for.
      {:error, _reason} ->
        {:error, "Symphony could not read its GitHub runners."}
    end
  end

  # `shut` says, a sentence each, why the Macs that take no job now take none.
  defp place_on_first(macs, repository_id, unended, held, shut, opts) do
    architecture = Keyword.get(opts, :architecture)
    answers = Enum.map(macs, &{&1, mac_room(&1, repository_id, unended, held, opts[:ticket_before])})

    case Enum.find(answers, &match?({_mac, :room}, &1)) do
      {mac, :room} -> {:ok, mac.id}
      nil -> answers |> Enum.map(fn {mac, full} -> full_mac(mac, full) end) |> refuse_mac_job(shut, architecture)
    end
  end

  # What the job waits for is the first Mac's to say; the words name every Mac.
  defp refuse_mac_job([{waits_for, _why} | _others] = full, shut, _architecture), do: {waits_for, Enum.join(Enum.map(full, &elem(&1, 1)) ++ shut, " ")}
  defp refuse_mac_job([], [], architecture), do: {:error, "No Mac#{if architecture, do: " on #{architecture}"} takes GitHub jobs."}
  defp refuse_mac_job([], shut, _architecture), do: {:error, Enum.join(shut, " ")}

  defp full_mac(mac, {:held_by, github}), do: {:waits_for_mac, "#{mac.name}'s job VM runs the jobs of #{github}, and a Mac holds one job VM at a time."}
  defp full_mac(mac, :no_place), do: {:waits_for_mac, "#{mac.name} runs as many macOS VMs as macOS allows at once."}
  defp full_mac(mac, {:ticket_before, identifier}), do: {:waits_for_mac, "#{identifier} is before it in the queue and takes #{mac.name}'s next place."}
  defp full_mac(mac, :full), do: {:error, "#{mac.name}'s job VM runs as many jobs as it takes at once."}

  # The Mac that has the repository's job VM already comes first, with a runner in it or kept idle for a job that waits
  # (`Runners.fetch_kept_job_vms/1`): another would make a second VM for it. One that keeps another repository's idle
  # job VM comes last: a start there has the Mac delete that VM, which its repository's next job would have to make
  # again.
  defp holder_first(macs, repository_id, kept), do: Enum.sort_by(macs, &job_vm_rank(kept[&1.id], repository_id))

  defp job_vm_rank(kept, repository_id) do
    cond do
      repository_id in kept -> 0
      kept == [] -> 1
      true -> 2
    end
  end

  # The Macs whose agents say whether they can make job VMs, report and run on `architecture`, drained ones among them.
  defp reporting_macs(architecture, opts) do
    reported_since = opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> DateTime.add(-@silent_after_seconds, :second)

    Enum.filter(Infrastructure.list_hosts(), &(takes_mac_jobs?(&1) and reporting?(&1, reported_since) and runs_on?(&1, architecture)))
  end

  # A runner of another repository that has not ended holds the Mac's job VM: the Mac refuses a start beside it. Once
  # the last one ended there is room for any repository, as the Mac then takes the start: it waits for the ended
  # runner's removal, and deletes the idle job VM of the other repository to make this one's. With no runner on it the
  # Mac needs a free place for the job VM, which the tickets' VMs may hold, and leaves its last one to a ticket that
  # stands before the job.
  defp mac_room(mac, repository_id, unended, held, ticket_before) do
    on_mac = Enum.filter(unended, &(&1.host_id == mac.id))

    case Enum.find(on_mac, &(&1.repository_id != repository_id)) do
      nil when on_mac == [] -> room_for_job_vm(Places.count_free_vms(mac, held), ticket_before)
      nil -> if length(on_mac) < JobVmSettings.of(mac).slots, do: :room, else: :full
      other -> {:held_by, other.github}
    end
  end

  defp room_for_job_vm(0, _ticket_before), do: :no_place
  defp room_for_job_vm(1, %{identifier: identifier}), do: {:ticket_before, identifier}
  defp room_for_job_vm(_free_or_not_said, _ticket_before), do: :room

  defp mac_job_refusal(mac) do
    case get_in(mac, [:last_report, "github_runner"]) do
      %{"ready" => true} -> nil
      %{"full" => true} -> nil
      %{"problem" => problem} -> problem
    end
  end

  # A Mac whose own agent says whether it can make job VMs: one older than job VMs says nothing of it, and takes none.
  defp takes_mac_jobs?(%{kind: "machine", agent_arch: "darwin-" <> _processor, last_report: %{"github_runner" => %{}}}), do: true
  defp takes_mac_jobs?(_host), do: false

  # A Mac's agent names its processor with its system: `darwin-arm64`.
  defp runs_on?(_host, nil), do: true
  defp runs_on?(host, architecture), do: String.replace_prefix(Map.get(host, :agent_arch) || "", "darwin-", "") == architecture

  @doc "Whether a person has `host` take GitHub jobs (`SymphonyElixir.Infrastructure.VmLimits`)."
  @spec takes_github_jobs?(map()) :: boolean()
  def takes_github_jobs?(host), do: takes_mac_jobs?(host) or match?(%VmLimits{github_jobs: jobs, places: places} when jobs > 0 and places > 0, VmLimits.of(host))

  @doc "The kinds of VM, of `hosts`, that a person has take GitHub jobs."
  @spec github_job_kinds([map()]) :: [host_kind()]
  def github_job_kinds(hosts) do
    linux = if Enum.any?(hosts, &(takes?(&1, :linux) and takes_github_jobs?(&1))), do: [:linux], else: []
    linux ++ if(Enum.any?(hosts, &takes_mac_jobs?/1), do: [:macos], else: [])
  end

  defp github_job_refusal(host) do
    Infrastructure.run_start_refusal(host) ||
      case get_in(host, [:last_report, "github_runner"]) do
        %{"ready" => true} -> nil
        %{"problem" => problem} -> problem
        _older_agent -> "its agent is older than GitHub jobs"
      end
  end

  # A host VM a person stopped that would meet an entry.
  defp stopped_host(all_hosts, entries) do
    Enum.find(all_hosts, fn host ->
      Map.get(host, :stopped_by) != nil and Enum.any?(entries, fn {host_kind, requirements} -> takes?(host, host_kind) and lacking(host, requirements) == [] end)
    end)
  end

  # A host that would take the run but for its agent's update or its VM's new size is why a run no other host takes now
  # is held: the run goes once the host runs the served build, or with its new size.
  defp or_awaited({:error, {why, _name}} = waits, _awaited) when why in [:updating, :resizing], do: waits
  defp or_awaited({:error, _refusal}, [first | _awaited]), do: awaited_refusal(first)
  defp or_awaited(result, _awaited), do: result

  defp awaited_refusal({host, why}), do: {:error, {why, host.name}}

  # It is why a run no other host could take is held: a start of it lets the run go.
  defp or_stopped({:error, unmet}, %{stopped_by: %{"by" => who}} = host) when unmet == :no_host or elem(unmet, 0) == :missing,
    do: {:error, {:stopped, host.name, who}}

  defp or_stopped(result, _host), do: result

  # A host that refuses runs is why a run that found no room elsewhere is held: it would meet an
  # entry but for its refusal. A full host elsewhere is the nearer cause: a place comes free.
  defp or_refused({:error, refusal}, [host | _refusing]) when refusal == :no_host or elem(refusal, 0) == :missing,
    do: {:error, {:refused, host.name, Infrastructure.run_start_refusal(host)}}

  defp or_refused(result, _refusing), do: result

  # The refusal when no host meets any entry: `:no_host` when no host takes runs of any entry's kind,
  # or the entries require nothing in common (as `pick/3` refuses); else the capabilities they all
  # require.
  defp unmet_refusal(taking_by_entry, entries) do
    no_taking_host = Enum.all?(taking_by_entry, fn {_host_kind, _requirements, taking} -> taking == [] end)

    case required_by_all(entries) do
      _required when no_taking_host -> {:error, :no_host}
      [] -> {:error, :no_host}
      required -> {:error, {:missing, required}}
    end
  end

  # A host that does not hold the pinned Claude Code yet starts no run until it does: any other host with room, a later
  # entry's too, comes before it.
  defp ready_first(capable_by_entry, choose) do
    ready = for {host_kind, hosts} <- capable_by_entry, do: {host_kind, Enum.filter(hosts, &(&1 |> reported_capacity() |> Release.ready_on?()))}

    with {:error, _no_ready_host_has_room} <- choose.(ready), do: choose.(capable_by_entry)
  end

  defp reported_capacity(host), do: get_in(host, [:last_report, "capacity"])

  defp host_with_room([{_host_kind, []}], _issue_id), do: {:error, :no_host}
  defp host_with_room([{_host_kind, hosts}], issue_id), do: roomiest(hosts, issue_id)

  defp first_with_room(capable_by_entry, issue_id, unmet) do
    Enum.reduce_while(capable_by_entry, unmet, fn
      {_host_kind, []}, refusal ->
        {:cont, refusal}

      {host_kind, capable}, _refusal ->
        case roomiest(capable, issue_id) do
          {:ok, host_id} -> {:halt, {:ok, host_id, host_kind}}
          full -> {:cont, full}
        end
    end)
  end

  # The capabilities every entry requires, by name: what no host offers in any form the run takes.
  defp required_by_all(entries) do
    entries
    |> Enum.map(fn {_host_kind, requirements} -> requirements |> Map.keys() |> MapSet.new() end)
    |> Enum.reduce(&MapSet.intersection/2)
    |> Enum.sort()
  end

  # The hosts that take runs of `host_kind` now: enrolled, of the kind, reporting, not draining.
  defp taking_hosts(host_kind, all_hosts, opts) do
    reported_since = opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> DateTime.add(-@silent_after_seconds, :second)
    Enum.filter(all_hosts, &(takes?(&1, host_kind) and reporting?(&1, reported_since) and not Infrastructure.host_draining?(&1)))
  end

  # The hosts of `host_kind` that report and take no run only for now, each with what it is waited for: its agent
  # updates, or is behind the build Symphony serves (`SymphonyElixir.Infrastructure.AgentUpdate.updating?/2`), or its VM
  # takes a new size (`SymphonyElixir.Infrastructure.HostVm.resizing?/1`).
  defp awaited_hosts(host_kind, all_hosts, opts) do
    reported_since = opts |> Keyword.get_lazy(:now, &DateTime.utc_now/0) |> DateTime.add(-@silent_after_seconds, :second)

    for host <- all_hosts,
        takes?(host, host_kind),
        reporting?(host, reported_since),
        why = awaited_for(host),
        do: {host, why}
  end

  defp awaited_for(host) do
    cond do
      Infrastructure.held_for_agent?(host) -> :updating
      Infrastructure.held_for_size?(host) -> :resizing
      true -> nil
    end
  end

  @doc "The status of a run held for host capabilities no host has: \"No host with node 22\"."
  @spec missing_status([String.t()]) :: String.t()
  def missing_status(capabilities), do: "No host with " <> Enum.join(capabilities, ", ")

  # The requirements a host's reported capabilities do not meet, each as "<name> <version>" or
  # "<name>", sorted. The platform its machine runs it on (`vm_platform`) counts as a capability.
  defp lacking(host, requirements) do
    capabilities = offered(host)

    for {name, wanted} <- Enum.sort(requirements), not meets?(capabilities[name], wanted) do
      if wanted == true, do: name, else: "#{name} #{wanted}"
    end
  end

  # Only asked of a host that takes runs, which has a report.
  defp offered(%{last_report: %{} = report}) do
    capabilities = get_in(report, ["capacity", "capabilities"]) || %{}

    case report["vm_platform"] do
      platform when is_binary(platform) -> Map.put(capabilities, "vm_platform", platform)
      _unreported -> capabilities
    end
  end

  defp meets?(nil, _wanted), do: false
  defp meets?(_offered, true), do: true

  defp meets?(offered, wanted) do
    case {version(offered), version(wanted)} do
      {[_ | _] = offered_version, [_ | _] = wanted_version} ->
        offered_version >= pad(wanted_version, length(offered_version))

      _not_versions ->
        offered == wanted
    end
  end

  # A version's numbers: "v24.11.0" is [24, 11, 0]; a value that is no version ("lts") has none.
  # Both sides are text: a host's capabilities are kept as text (`Infrastructure`).
  defp version(value) when is_binary(value) do
    numbers = value |> String.trim_leading("v") |> String.split(".")
    if Enum.all?(numbers, &(&1 =~ ~r/\A\d+\z/)), do: Enum.map(numbers, &String.to_integer/1), else: []
  end

  # "22" asks for 22 or later: [22] against [24, 11, 0] compares as [22, 0, 0].
  defp pad(numbers, size), do: numbers ++ List.duplicate(0, max(size - length(numbers), 0))

  defp takes?(%{enrolled_at: enrolled_at, last_report: %{"capacity" => %{"host_kind" => kind}}}, host_kind) when is_binary(enrolled_at),
    do: kind == Atom.to_string(host_kind)

  defp takes?(_host, _host_kind), do: false

  @doc """
  Where the sandbox of ticket `issue_id` its next run goes back to is: the host and run of its last
  `run.dispatched`, unless a `run.removed` names that run; nil when the ticket has none. The
  sandboxes it left on other hosts are `SymphonyElixir.RemoteRuns.SandboxRemoval`'s to find.
  """
  @spec sandbox(String.t()) :: %{run_id: String.t(), host_id: String.t()} | nil
  def sandbox(issue_id) when is_binary(issue_id) do
    case TicketEvents.query(issue_id, types: ["run.dispatched", "run.removed"], limit: :all) do
      [_ | _] = events -> placed_sandbox(events)
      _none -> nil
    end
  end

  defp placed_sandbox(events) do
    with %{payload: %{run_id: run_id, host_id: host_id}} <- events |> Enum.filter(&(&1.type == "run.dispatched")) |> List.last(),
         false <- Enum.any?(events, &match?(%{type: "run.removed", payload: %{run_id: ^run_id}}, &1)) do
      %{run_id: run_id, host_id: host_id}
    else
      _none_or_removed -> nil
    end
  end

  # Only asked of a host that takes runs, which has reported: Infrastructure stamps every report.
  defp reporting?(%{last_reported_at: reported_at}, reported_since) do
    {:ok, at, _offset} = DateTime.from_iso8601(reported_at)
    DateTime.compare(at, reported_since) != :lt
  end

  # A run with a sandbox of its own has no host to go back to.
  defp previous_host(issue_id, opts) do
    if Keyword.get(opts, :own_sandbox, false), do: nil, else: sandbox_host(issue_id)
  end

  defp sandbox_host(issue_id) do
    case sandbox(issue_id) do
      %{host_id: host_id} -> host_id
      nil -> nil
    end
  end

  # A ticket's sandbox is a folder, which holds no place: its run goes back while the host has a free place for it, the
  # one the ticket itself holds there aside. A full one is named: the run waits for that host. The GitHub runners hold
  # places too: while they can't be read, none is free.
  #
  # An agent that does not say it counts places by runs counts each sandbox as a place held, and takes a run into a
  # sandbox it lists however many it holds: for such a host the ticket's folder there is its place, so its run goes
  # back whatever the count, though not while the host's memory is low.
  defp go_back(host, ticket) do
    if folder_is_place?(host, ticket), do: go_back_into_folder(host), else: go_back_to_free_place(host, ticket)
  end

  defp folder_is_place?(host, ticket) do
    capacity = get_in(host, [:last_report, "capacity"]) || %{}
    capacity["places_by_runs"] != true and own_sandbox(ticket) in (capacity["sandboxes"] || [])
  end

  defp go_back_into_folder(host) do
    case Places.low_memory(host) do
      nil -> {:ok, host.id}
      low -> {:error, named(low, host)}
    end
  end

  defp go_back_to_free_place(host, ticket) do
    with {:ok, held} <- Places.fetch_holders(),
         room = Places.free_for(host, own_sandbox(ticket), held),
         {free, _reason} when free > 0 <- less_job_before(room, host, held, ticket.issue_id) do
      {:ok, host.id}
    else
      {0, :no_free_slot} -> {:error, if(mac?(host), do: {:mac_full, host.name}, else: {:last_host_full, host.name})}
      {0, reason} -> {:error, named(reason, host)}
      {:error, _unread} -> {:error, :no_free_slot}
    end
  end

  defp own_sandbox(%{repo_key: repo_key, issue_id: issue_id}) when is_binary(repo_key), do: Places.ticket_sandbox(repo_key, issue_id)
  defp own_sandbox(_ticket), do: nil

  # The GitHub runners hold places too: while they can't be read, no host has room.
  defp roomiest(hosts, issue_id) do
    case Places.fetch_holders() do
      {:ok, held} -> roomiest(hosts, issue_id, held)
      {:error, _reason} -> {:error, :no_free_slot}
    end
  end

  defp roomiest(hosts, issue_id, held) do
    {host, {free, reason}} =
      hosts
      |> Enum.map(&{&1, &1 |> Places.free(:ticket, held) |> less_job_before(&1, held, issue_id)})
      |> Enum.max_by(&room_rank(&1, held))

    if free > 0, do: {:ok, host.id}, else: {:error, named(reason, host)}
  end

  defp room_rank({host, {free, _}}, held) when free > 0, do: {1, memory_rank(host, held), free}
  defp room_rank({_host, {_full, reason}}, _held), do: {0, nearness(reason), 0}

  # The runs of a Linux VM share its memory, so the one with fewer tickets on it leaves a run more. A ticket's VM on a
  # Mac has a size of its own whatever else runs there: the free slots alone tell those hosts apart.
  defp memory_rank(%{last_report: %{"capacity" => %{"host_kind" => "linux"}}} = host, held),
    do: Places.even_memory_part_mb(host, held)

  defp memory_rank(_mac, _held), do: 0

  # A Mac's free places less the one of the job VM that jobs before the ticket in the queue wait for. The Mac holds
  # one job VM, so with one there they wait for no place.
  defp less_job_before({free, nil} = room, host, held, issue_id) when free > 0 do
    with true <- mac?(host) and takes_mac_jobs?(host) and mac_job_refusal(host) == nil,
         false <- held |> Map.get(host.id, MapSet.new()) |> Enum.any?(&match?({:github_job, _job_vm}, &1)),
         %{} <- MacQueue.find_job_before(GitHubRunners.waiting_for_mac(), issue_id) do
      if free > 1, do: {free - 1, nil}, else: {0, :mac_place_for_github}
    else
      _none_before -> room
    end
  end

  defp less_job_before(full, _host, _held, _issue_id), do: full

  defp mac?(host), do: Map.get(host, :kind) == "machine"

  # Of several hosts with no place for a run, the one that has a place but for its memory is told first.
  defp nearness({:low_memory, _free, _needed}), do: 2
  defp nearness(:kept_for_github), do: 1
  defp nearness(:mac_place_for_github), do: 1
  defp nearness(_full_or_free), do: 0

  defp named({:low_memory, free, needed}, host), do: {:low_memory, host.name, free, needed}
  defp named(:kept_for_github, host), do: {:kept_for_github, host.name}
  defp named(:mac_place_for_github, host), do: {:mac_place_for_github, host.name}
  defp named(:no_free_slot, host), do: if(mac?(host), do: {:mac_full, host.name}, else: :no_free_slot)
end
