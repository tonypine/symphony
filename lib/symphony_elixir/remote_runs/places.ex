defmodule SymphonyElixir.RemoteRuns.Places do
  @moduledoc """
  How many of a host's places are free: the one count of what it holds, for tickets and GitHub jobs alike, against the
  limits it works by (`SymphonyElixir.Infrastructure.VmLimits`), and no more than the memory promised to the sites on it
  leaves (`SymphonyElixir.Infrastructure.HostMemory`).

  It stores nothing. A place is held by work that is going, or by a ticket state that keeps it, never by a sandbox folder.
  For a host whose agent counts places by runs (`capacity.places_by_runs` in its last report) it is anything in the union,
  by what holds it (a ticket's sandbox, a GitHub job), of:

  - the run specs Symphony keeps (`SymphonyElixir.RunStore.list_run_specs/0`): a spec lives until its run finished, so a
    run paused on a person's answer, whose runner waits in its sandbox, keeps its place;
  - the GitHub runners Symphony started that have not ended (`SymphonyElixir.GitHubRunners.Runners.list_unended/0`), whatever
    GitHub says of their jobs: a place is free once the host's agent said that its runner is gone;
  - the dispatches on their way, which reserve their place until the spec is kept (`reserve/4`). A reservation goes
    with the process that made it;
  - the runs the host's agent reports as going (`runs`: one it is starting, or one whose runner is not gone), by the
    ticket of each.

  A sandbox the agent lists (`capacity.sandboxes`) with no run going in it holds nothing: it is a folder, which
  `SymphonyElixir.RemoteRuns.SandboxRemoval` removes once nothing goes on from it.

  An agent that does not say it counts places by runs counts a sandbox as a place held, and declines a start when its
  sandboxes fill its places. For such a host the sandboxes it lists hold a place too, whether or not a run is in them, so
  Symphony never places what that agent would decline; and an agent from before it listed its sandboxes says how many it
  holds (`slots_used`): the larger of that and what Symphony knows of is taken then, which counts too few when they are
  not the same tickets.

  The same ticket in two of them holds one place, and two tickets hold two, though only one of them is in each.

  A Mac's places (its own agent's report, a machine of kind `machine`) are for macOS VMs, as macOS runs two at once: a
  ticket's VM holds one, and so does the job VM of a repository, however many of its GitHub jobs run in it
  (`count_free_vms/2`).

  A host whose limits a person set also takes nothing while its memory is low: the memory its agent reports available,
  less a place's reserve for each place held whose memory the report does not count yet, has to hold one more reserve and
  the memory to be kept free. The report counts the memory of a runner that is up: a run it lists as no longer starting
  with its runner not gone, and a GitHub runner it said runs. A sandbox it lists with no such run is a folder that uses none, so a run
  just sent into it (a dispatch on its way, a spec kept, a run the host is still starting) is charged its reserve. An
  agent that does not count places by runs says nothing of which sandbox a runner is up in: every sandbox it lists is
  taken as counted.
  """

  require Logger

  alias SymphonyElixir.GitHubRunners.{Jobs, Runners}
  alias SymphonyElixir.Infrastructure.{HostMemory, Store, VmLimits}
  alias SymphonyElixir.RunStore

  # The registry the remote runs' tasks register in, whose entries go with the process that made them.
  @reservations SymphonyElixir.RemoteRuns.HostRun

  @type kind :: :ticket | :github_job
  @typedoc "What holds the places of each host, by host id: the kind of work, and which."
  @type holders :: %{String.t() => MapSet.t({kind(), term()})}
  @typedoc "Why a host has no free place: every one is held, the free ones are kept for GitHub, or too little memory is free (in MB: what is, and what is needed)."
  @type reason :: :no_free_slot | :kept_for_github | {:low_memory, integer(), pos_integer()}

  @doc """
  How many more of `kind` `host` takes now, and why none when it is none. `held` is `list_holders/0`'s answer, read once for
  several hosts. A host whose agent reported no capacity takes none.
  """
  @spec free(map(), kind(), holders()) :: {non_neg_integer(), reason() | nil}
  def free(host, kind, held \\ list_holders()) when kind in [:ticket, :github_job], do: free_but_for(host, kind, held, nil)

  @doc """
  How many more tickets `host` takes now when the ticket whose sandbox is `sandbox` asks: as `free/3`, but the place that
  ticket itself holds there is not counted against it (its sandbox on a host whose agent counts folders, a run of it).
  """
  @spec free_for(map(), String.t() | nil, holders()) :: {non_neg_integer(), reason() | nil}
  def free_for(host, sandbox, held), do: free_but_for(host, :ticket, held, sandbox)

  defp free_but_for(host, kind, held, own) do
    with %VmLimits{} = limits <- limits(host),
         {:room, places} <- room(limits, kind, taken(host, held, own)),
         nil <- low_memory(host, held) do
      {places, nil}
    else
      nil -> {0, :no_free_slot}
      reason -> {0, reason}
    end
  end

  @doc """
  The even part of its memory the Linux VM `host` has for one more ticket's run, its app services included, in MB, which
  placement compares VMs by: the room the host has for its tickets' sandboxes
  (`SymphonyElixir.Infrastructure.HostMemory.sandboxes_room_mb/3`), less the reserve of each GitHub job beyond the places
  kept for them, over the tickets `held` says are there and this one, and never less than a run's own reserve. It limits no
  run: one is guaranteed its reserve and may use whatever the others, GitHub jobs among them, leave. A host nobody set limits on, or
  whose memory is not known, has for each run what one place holds.
  """
  @spec even_memory_part_mb(map(), holders()) :: pos_integer()
  def even_memory_part_mb(host, held) do
    with %VmLimits{} = limits <- VmLimits.read(host),
         promises when is_list(promises) <- read_promises(host),
         room_mb when is_integer(room_mb) <- HostMemory.sandboxes_room_mb(host, limits, promises) do
      %{ticket: tickets, github_job: github_jobs} = taken(host, held, nil)
      unkept_jobs_mb = max(github_jobs - limits.kept_for_github, 0) * limits.place_reserve_mb
      max(div(room_mb - unkept_jobs_mb, tickets + 1), limits.place_reserve_mb)
    else
      _not_set_or_known -> VmLimits.of(host).place_max_mb
    end
  end

  @doc """
  How many more macOS VMs the Mac `mac` runs now, whether a ticket's or a repository's job VM; nil for one whose agent takes
  no ticket, which says nothing of its places.
  """
  @spec count_free_vms(map(), holders()) :: non_neg_integer() | nil
  def count_free_vms(mac, held) do
    with %VmLimits{places: places} <- limits(mac) do
      %{ticket: tickets, github_job: job_vms} = taken(mac, held, nil)
      max(places - tickets - job_vms, 0)
    end
  end

  # The host's limits, its places no more than the memory promised to the sites on it leaves.
  defp limits(host) do
    with %VmLimits{} = limits <- VmLimits.of(host) do
      case read_promises(host) do
        promises when is_list(promises) -> %{limits | places: HostMemory.places_at_once(host, limits, promises)}
        {:error, _unread} -> limits
      end
    end
  end

  defp read_promises(host), do: Store.read(fn -> HostMemory.promises(host.id) end)

  @doc """
  Why `host` holds fewer tickets and GitHub jobs at once than a person set it to, with the numbers
  (`SymphonyElixir.Infrastructure.HostMemory.describe_fewer_places/3`); nil when it holds as many, and for a host that takes none.
  """
  @spec describe_fewer_places(map()) :: String.t() | nil
  def describe_fewer_places(host) do
    with %VmLimits{} = limits <- VmLimits.of(host),
         promises when is_list(promises) <- read_promises(host) do
      HostMemory.describe_fewer_places(host, limits, promises)
    else
      _no_limits_or_unread -> nil
    end
  end

  @doc "Why `host`, which has no free place for a GitHub job beside what `held` says it holds, has none, in a sentence."
  @spec describe_full_for_job(map(), holders()) :: String.t()
  def describe_full_for_job(host, held) do
    %{ticket: tickets, github_job: github_jobs} = taken(host, held, nil)
    limits = limits(host)
    fewer = describe_fewer_places(host)

    cond do
      tickets + github_jobs < limits.places -> "#{host.name} runs as many GitHub jobs as it takes at once (#{limits.github_jobs})."
      fewer -> "#{host.name} is full (#{fewer})."
      true -> "#{host.name} is full."
    end
  end

  defp room(limits, kind, %{ticket: tickets, github_job: github_jobs}) do
    free = limits.places - tickets - github_jobs
    unkept = limits.places - limits.kept_for_github - tickets

    case kind do
      _any when free <= 0 -> :no_free_slot
      :ticket when unkept <= 0 -> :kept_for_github
      :ticket when limits.tickets <= tickets -> :no_free_slot
      :ticket -> {:room, Enum.min([free, unkept, limits.tickets - tickets])}
      :github_job when limits.github_jobs <= github_jobs -> :no_free_slot
      :github_job -> {:room, min(free, limits.github_jobs - github_jobs)}
    end
  end

  # How many tickets and GitHub jobs hold a place of the host, the ticket that asks (`own`, its sandbox) aside.
  defp taken(host, held, own) do
    known = held |> Map.get(host.id, MapSet.new()) |> MapSet.delete({:ticket, own})

    case capacity(host) do
      %{"places_by_runs" => true} ->
        all = known |> MapSet.union(going_runs(host, known)) |> MapSet.delete({:ticket, own})
        %{ticket: count(all, :ticket), github_job: count(all, :github_job)}

      %{"sandboxes" => _listed} ->
        all = known |> MapSet.union(sandboxes(host)) |> MapSet.delete({:ticket, own})
        %{ticket: count(all, :ticket), github_job: count(all, :github_job)}

      # An agent that only says how many it holds counts the asking ticket's sandbox among them.
      capacity ->
        used = (capacity["slots_used"] || 0) - if(own, do: 1, else: 0)
        %{ticket: max(used, count(known, :ticket)), github_job: count(known, :github_job)}
    end
  end

  # The runs the host's agent reports as going, each by its ticket's sandbox: the one the report lists for it, else
  # the one Symphony knows it by, else the run's own.
  defp going_runs(host, known), do: reported_runs(host, known, &going?/1)

  defp reported_runs(host, known, counted?) do
    names = (capacity(host)["sandboxes"] || []) ++ for({:ticket, name} when is_binary(name) <- known, do: name)

    for %{"run_id" => run_id} = run <- get_in(host, [:last_report, "runs"]) || [], counted?.(run), into: MapSet.new() do
      {:ticket, sandbox_of_run(run_id, names)}
    end
  end

  defp going?(run), do: run["starting"] == true or runner_up?(run)
  # A run the host is still starting has no runner up yet, whatever it says of one: its memory is not in the report.
  defp runner_up?(run), do: run["runner_gone"] == false and run["starting"] != true

  defp sandbox_of_run(run_id, names) do
    own = own_sandbox(run_id)
    issue_id = issue_of_run(run_id)
    Enum.find(names, run_id, &(&1 == own or (issue_id != nil and String.ends_with?(&1, "-" <> issue_id))))
  end

  @doc """
  The ticket of run `run_id`, which a run id starts with (`<issue id>-<digits>-<digits>`, or `<issue id>-save-<digits>`
  for a run that only saves the ticket's work); nil for an id that is not one.
  """
  @spec issue_of_run(String.t()) :: String.t() | nil
  def issue_of_run(run_id) when is_binary(run_id) do
    case Regex.run(~r/\A(.+)-(?:\d+-\d+|save-\d+)\z/, run_id) do
      [_run_id, issue_id] -> issue_id
      nil -> nil
    end
  end

  defp count(holders, kind), do: Enum.count(holders, &(elem(&1, 0) == kind))

  defp sandboxes(host), do: for(key <- capacity(host)["sandboxes"] || [], into: MapSet.new(), do: {:ticket, key})

  defp capacity(host), do: get_in(host, [:last_report, "capacity"]) || %{}

  @doc "The memory `host` has for one more place and the memory that needs, in MB, when it is too little; nil when it is enough, or is not known, or nobody set the host's limits."
  @spec low_memory(map(), holders()) :: {:low_memory, integer(), pos_integer()} | nil
  def low_memory(host, held \\ list_holders()) do
    with %VmLimits{} = limits <- VmLimits.read(host),
         available when is_integer(available) <- capacity(host)["memory_available_mb"] do
      known = Map.get(held, host.id, MapSet.new())
      reported = MapSet.union(with_runner_up(host, known), list_running_runners(host))
      unreported = known |> MapSet.difference(reported) |> MapSet.size()
      free = available - unreported * limits.place_reserve_mb
      needed = limits.place_reserve_mb + limits.free_memory_floor_mb
      if free < needed, do: {:low_memory, free, needed}
    else
      _not_set_or_known -> nil
    end
  end

  # The sandboxes whose memory the report counts: the ones a runner is up in, for an agent that says which; every one
  # it lists, for an agent that does not.
  defp with_runner_up(host, known) do
    case capacity(host) do
      %{"places_by_runs" => true} -> reported_runs(host, known, &runner_up?/1)
      _counts_folders -> sandboxes(host)
    end
  end

  # The runners the host's agent said run: their memory is out of what it reports available. One that can't be read is
  # not known to run.
  defp list_running_runners(host) do
    for %{host_id: host_id, state: state, id: id} <- Runners.list_unended(), host_id == host.id, state in ["waiting", "busy"], into: MapSet.new(), do: {:github_job, id}
  end

  @doc """
  What holds the places of each host, as Symphony knows it: the runs it keeps a spec for, the dispatches on their way and
  the GitHub runners. Runners that can't be read count none: placement asks `fetch_holders/0`, which says so.
  """
  @spec list_holders() :: holders()
  def list_holders, do: build_holders(Runners.list_unended())

  @doc "`list_holders/0`'s answer, or why the GitHub runners, which hold places, could not be read: then nothing is placed."
  @spec fetch_holders() :: {:ok, holders()} | {:error, term()}
  def fetch_holders do
    with {:ok, runners} <- Runners.fetch_unended(), do: {:ok, build_holders(runners)}
  end

  defp build_holders(runners) do
    reserved = for {_id, {host_id, kind, key}} <- reservations(), do: {host_id, {kind, key}}
    runners = for %{host_id: host_id} = runner <- runners, do: {host_id, {:github_job, github_job_holder(runner)}}

    for {host_id, holder} <- reserved ++ held_by_specs() ++ runners, reduce: %{} do
      held -> Map.update(held, host_id, MapSet.new([holder]), &MapSet.put(&1, holder))
    end
  end

  # A Linux host makes a place for each job; a Mac one VM for all of a repository's.
  defp github_job_holder(%{id: id, repository_id: repository_id, labels: labels}),
    do: if(Jobs.host_kind(labels) == :macos, do: {:job_vm, repository_id}, else: id)

  # A run store that can't be read counts no spec: what each host reports still holds.
  defp held_by_specs do
    case RunStore.list_run_specs() do
      {:error, reason} ->
        Logger.warning("Placement could not read the runs on hosts; counting what each host reports only reason=#{inspect(reason)}")
        []

      specs ->
        for %{host_id: host_id} = spec when is_binary(host_id) <- specs, do: {host_id, {:ticket, spec_sandbox(spec)}}
    end
  end

  # A spec that names no run still holds its place, under a key of its own.
  defp spec_sandbox(%{subject: %{type: "pull_request"}, run_id: run_id}), do: own_sandbox(run_id)
  defp spec_sandbox(%{ticket: %{repo_key: repo_key, issue_id: issue_id}}), do: ticket_sandbox(repo_key, issue_id)
  defp spec_sandbox(spec), do: Map.get(spec, :run_id) || make_ref()

  @doc "The name a host's agent gives the sandbox of ticket `issue_id` of `repo_key`, which the ticket's runs share (`sandbox.Spec.SandboxKey` in the agent)."
  @spec ticket_sandbox(String.t(), String.t()) :: String.t()
  def ticket_sandbox(repo_key, issue_id), do: "#{repo_key}-#{issue_id}"

  @doc "The name a host's agent gives the sandbox made for run `run_id` alone, a pull request's."
  @spec own_sandbox(String.t()) :: String.t()
  def own_sandbox(run_id), do: "run-#{run_id}"

  @doc "Whether `host`'s report freed a place that `before`, the host as its last report left it, held: a run no longer goes, or it takes more."
  @spec freed?(map() | nil, map()) :: boolean()
  def freed?(nil, _host), do: true

  def freed?(before, host) do
    going = fn host -> for run <- get_in(host, [:last_report, "runs"]) || [], going?(run), into: MapSet.new(), do: run["run_id"] end
    total = &(capacity(&1)["slots_total"] || 0)
    not MapSet.subset?(going.(before), going.(host)) or total.(host) > total.(before)
  end

  @doc """
  Reserves a place of host `host_id` for `holder` (the kind of work, and which), under `id`, by the calling process:
  until `release/1` or the process ends.
  """
  @spec reserve(String.t(), String.t(), kind(), String.t()) :: :ok
  def reserve(id, host_id, kind, holder) do
    {:ok, _owner} = Registry.register(@reservations, {:placing, id}, {host_id, kind, holder})
    :ok
  end

  @doc "Releases the place reserved under `id` (its run's spec is kept, or its dispatch gave up)."
  @spec release(String.t()) :: :ok
  def release(id) when is_binary(id), do: Registry.unregister(@reservations, {:placing, id})

  @doc "The runs whose dispatch reserved a place of host `host_id` and whose spec is not kept yet."
  @spec reserved_on(String.t()) :: [String.t()]
  def reserved_on(host_id) when is_binary(host_id), do: for({id, {^host_id, _kind, _holder}} <- reservations(), do: id)

  # The registry drops the entries of a process that ended a moment after it did.
  defp reservations do
    for {id, pid, reserved} <- Registry.select(@reservations, [{{{:placing, :"$1"}, :"$2", :"$3"}, [], [{{:"$1", :"$2", :"$3"}}]}]), Process.alive?(pid), do: {id, reserved}
  end
end
