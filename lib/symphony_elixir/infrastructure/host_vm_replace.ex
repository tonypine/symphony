defmodule SymphonyElixir.Infrastructure.HostVmReplace do
  @moduledoc """
  Replaces a host VM with a new one made from its machine's saved copy, losing no ticket's work: Replace… on a VM.

  Its stages, in order, each kept on the host (`vm_replace`: `id`, `stage`, `by`, `at`, `stage_at`, and `waiting` or
  `stopped`, in a person's words) before it acts, so Symphony's restart goes on from where it was (`advance/2` is run at
  each report of the host or its machine, and at Symphony's start):

    1. `stop_new_work`: the VM takes no new run or GitHub job (`draining?/1`);
    2. `wait_for_jobs`: until no run or GitHub job holds a place on it (`SymphonyElixir.RemoteRuns.Places.fetch_holders/0`);
    3. `save`: until the work of every ticket whose sandbox is on it has a save newer than its last change
       (`SymphonyElixir.RemoteRuns.SavedWork`), which a run sent for it makes, whatever its last run was
       (`SymphonyElixir.RemoteRuns.Dispatcher.save_work/3`). A save run takes a place of the VM like any run: as many
       are sent as it has places free, and the rest as those end, at each report of the VM. A save that fails stops
       the replace with the ticket and why; a run the VM declined for want of a place failed nothing and is asked
       again. The ticket's next run goes on in another VM of the same system, or in the new one;
    4. `delete`: the VM's recreate (`SymphonyElixir.Infrastructure.HostVm.recover/7`), which deletes it, marked as the
       replace's (`replace_id`): the old VM's reports until then do not end it;
    5. `copy`: until the machine made the new VM from its saved copy; a recreate that ended before (an agent of the old
       VM started since, a person's Restart or Recreate) stops the replace with why;
    6. `identity`: until the new VM's agent enrolled and reported;
    7. `proof`: until its checks passed (`SymphonyElixir.Infrastructure.VmCheck`); then the replace ends.

  Refused while a site or its kept data is on the VM: while its recreate would erase anything more than tickets'
  sandboxes (`SymphonyElixir.Infrastructure.HostVm.erasure/1`), or a site's move left its old copy there. The same is
  asked again before `delete`: what came since stops the replace there, with why. From `save` on, a person's Stop of the
  VM is refused (`past_its_work?/1`).

  A replace that stopped says why on the host (`stopped`) with what it stopped over (`stopped_over`), and is kept only
  while that holds, asked at each report like a stage: the ticket whose work could not be saved still has its sandbox
  on the VM, or a site or its data is still on it. A recreate that failed goes with the VM's next recreate
  (`SymphonyElixir.Infrastructure.HostVm`).
  """

  require Logger

  alias SymphonyElixir.Infrastructure
  alias SymphonyElixir.Infrastructure.{Entity, Host, HostVm, Move, Store}
  alias SymphonyElixir.RemoteRuns.{HostRun, Places, SavedWork}
  alias SymphonyElixir.{RunStore, TicketEvents}

  @stages ~w(stop_new_work wait_for_jobs save delete copy identity proof)
  @words %{
    "stop_new_work" => "stopping new work",
    "wait_for_jobs" => "waiting for its work",
    "save" => "saving work",
    "delete" => "deleting",
    "copy" => "copying",
    "identity" => "starting",
    "proof" => "checking"
  }

  @typedoc "What a person confirms before Replace: what it does, and the digest that confirms it."
  @type offer :: %{title: String.t(), message: String.t(), digest: String.t(), action: String.t()}

  @doc "The stages of a replace, in order."
  @spec stages() :: [String.t()]
  def stages, do: @stages

  @doc """
  What Replace… asks of a person for host VM `host`, nil for a host that is no VM, is stopped, being made, recovering or
  replaced already. Its message says why it is refused when it is.
  """
  @spec offer(Entity.record()) :: offer() | nil
  def offer(%{machine_id: machine_id} = host) when is_binary(machine_id) do
    if replaceable?(host), do: offer_now(host, refusal(host))
  end

  def offer(_host), do: nil

  defp replaceable?(host) do
    under_way?(host) == false and Map.get(host, :stopped_by) == nil and Map.get(host, :recovery) == nil and
      HostVm.erasure(host) != nil
  end

  defp offer_now(host, nil) do
    sandboxes = length(get_in(host, [:last_report, "capacity", "sandboxes"]) || [])
    tickets = if sandboxes == 0, do: [], else: ["The work of its #{sandboxes} #{plural(sandboxes, "ticket")} is saved first."]
    message = Enum.join(["It takes no new work, finishes what it runs, and is made again from the saved copy." | tickets], "\n")
    %{title: "Replace #{host.name}?", message: message, digest: digest(host, message), action: "Replace"}
  end

  defp offer_now(host, why), do: %{title: "#{host.name} can't be replaced", message: why, digest: "", action: ""}

  defp plural(1, word), do: word
  defp plural(_count, word), do: word <> "s"

  defp digest(host, message), do: :sha256 |> :crypto.hash(:erlang.term_to_binary({host.id, message})) |> Base.encode16(case: :lower)

  # Why the VM can't be replaced now: what its recreate erases besides sandboxes, or a site's old copy kept there.
  defp refusal(host) do
    erasure = HostVm.erasure(host)

    cond do
      erasure.holds != "nothing" -> "A site or its data is on it. Move it first.\n" <> erasure.message
      old_copy = kept_copy(host.id) -> "The old copy of a site's data is still on it, since its move #{old_copy.id}. Remove it first."
      true -> nil
    end
  end

  defp kept_copy(host_id), do: Store.read(fn -> Enum.find(Store.where(Move, :from_host_id, host_id), &(&1.old_copy in ["kept", "removing"])) end)

  @doc """
  Starts replacing host VM `host_id`, as `by` asks, once `confirmed` is the digest of what they were shown (`offer/1`).
  Refused: `{:replace_refused, why}` while it can't be, `{:replace_changed, offer}` when what it asks changed since.
  """
  @spec start(String.t(), String.t(), String.t() | nil, DateTime.t(), [TicketEvents.Event.t()]) :: {:ok, Entity.record()} | {:error, term()}
  def start(host_id, by, confirmed, %DateTime{} = now, events \\ []) when is_binary(host_id) and is_binary(by) do
    host = Store.read(fn -> Store.get(Host, host_id) end)

    with {:ok, %{digest: digest} = offer} <- offered(host, host_id),
         :ok <- if(digest == confirmed, do: :ok, else: {:error, {:replace_changed, offer}}),
         replace = %{"id" => Entity.new_id("vmr", now), "by" => by, "at" => DateTime.to_iso8601(now)},
         {:ok, host} <- move_to(host, Map.put(replace, "stage", "stop_new_work"), now, {:started, events}) do
      advance(host.id, now)
    end
  end

  defp offered(nil, host_id), do: {:error, {:unknown_host, host_id}}

  defp offered(host, _host_id) do
    case offer(host) do
      nil -> {:error, {:replace_refused, "#{host.name} can't be replaced now."}}
      %{action: ""} = refused -> {:error, {:replace_refused, refused.message}}
      offer -> {:ok, offer}
    end
  end

  @doc "Whether `host` takes no new work for its replace: one under way, not one that stopped."
  @spec draining?(map()) :: boolean()
  def draining?(host), do: under_way?(host)

  # A replace that stopped holds nothing back: the VM works again, and Replace… is offered again.
  defp under_way?(host), do: match?(%{} = replace when not is_map_key(replace, "stopped"), Map.get(host, :vm_replace))

  @doc """
  Whether `host`'s replace under way is past waiting for its work: it saves the tickets' work, or deletes and makes the
  VM again, which a person's Stop would undo halfway.
  """
  @spec past_its_work?(map()) :: boolean()
  def past_its_work?(host), do: under_way?(host) and host.vm_replace["stage"] not in ["stop_new_work", "wait_for_jobs"]

  @doc "What a person reads of `host`'s replace: its stage and what it waits for, or why it stopped; nil for none."
  @spec status(map()) :: String.t() | nil
  def status(%{vm_replace: %{"stopped" => why}}), do: "Replace stopped: " <> why
  def status(%{vm_replace: %{"stage" => stage} = replace}), do: "Replacing: " <> (replace["waiting"] || @words[stage])
  def status(_host), do: nil

  @doc "Every replace under way goes on: what Symphony's start runs once, in a task of its own."
  @spec start_advance_all() :: :ok
  def start_advance_all do
    {:ok, _task} = Task.Supervisor.start_child(SymphonyElixir.TaskSupervisor, fn -> advance_all(DateTime.utc_now()) end)
    :ok
  end

  @doc "Every replace under way goes on, as of `now`."
  @spec advance_all(DateTime.t()) :: :ok
  def advance_all(%DateTime{} = now) do
    for %{id: id, vm_replace: %{}} <- Store.read(fn -> Store.all(Host) end), do: _advanced = advance(id, now)
    :ok
  end

  @doc "After `host` reported at `now`: its replace goes on, and for a machine each of its VMs' does."
  @spec after_report(map(), DateTime.t()) :: :ok
  def after_report(%{kind: "machine", id: machine_id}, now) do
    for %{id: id, vm_replace: %{}} <- Store.read(fn -> HostVm.children(machine_id) end), do: _advanced = advance(id, now)
    :ok
  end

  def after_report(%{vm_replace: %{}} = host, now) do
    _advanced = advance(host.id, now)
    :ok
  end

  def after_report(_host, _now), do: :ok

  @doc """
  Takes host `host_id`'s replace as far as it goes now, each stage kept before it acts; a host with none is left as it is.
  Answers the host.
  """
  @spec advance(String.t(), DateTime.t()) :: {:ok, Entity.record()} | {:error, term()}
  def advance(host_id, %DateTime{} = now) do
    # One at a time per host: two advances at once would send a sandbox two saves.
    :global.trans({{__MODULE__, host_id}, self()}, fn -> advance_now(host_id, now) end)
  end

  defp advance_now(host_id, now) do
    case Store.read(fn -> Store.get(Host, host_id) end) do
      %{vm_replace: %{"stage" => stage} = replace} = host when not is_map_key(replace, "stopped") ->
        stage |> step(host, replace, now) |> carry_out(host, replace, now)

      %{vm_replace: %{"stopped" => _why} = replace} = host ->
        if stop_holds?(replace, host), do: {:ok, host}, else: store(host, nil, now, [])

      %{} = host ->
        {:ok, host}

      nil ->
        {:error, {:unknown_host, host_id}}
    end
  end

  defp carry_out({:next, changes}, host, replace, now) do
    with {:ok, host} <- move_to(host, next(replace, changes, now), now, :moved), do: advance_now(host.id, now)
  end

  defp carry_out({:wait, waiting}, host, replace, now), do: wait(host, replace, waiting, now)

  defp carry_out({:stop, why, over}, host, replace, now) do
    move_to(host, Map.merge(replace, %{"stopped" => why, "stopped_over" => over}), now, :stopped)
  end

  defp carry_out(:done, host, replace, now), do: finish(host, replace, now)

  # What stopped a replace holds while the ticket whose work could not be saved has its sandbox on the VM, or while a
  # site or its data is on it. A recreate that failed left the VM as it is: that stop goes with the VM's next
  # recreate. A stop at `save` that names no ticket is an older build's: nothing says what it waits on, so it is
  # dropped.
  defp stop_holds?(%{"stopped_over" => %{"ticket" => [repo_key, issue_id]}}, host), do: Places.ticket_sandbox(repo_key, issue_id) in sandboxes(host)
  defp stop_holds?(%{"stopped_over" => "site"}, host), do: refusal(host) != nil
  defp stop_holds?(%{"stopped_over" => "recreate"}, _host), do: true
  defp stop_holds?(%{"stage" => stage}, _host), do: stage != "save"

  defp sandboxes(host), do: MapSet.new(get_in(host, [:last_report, "capacity", "sandboxes"]) || [])

  defp next(%{"stage" => stage} = replace, changes, now) do
    following = Enum.at(@stages, Enum.find_index(@stages, &(&1 == stage)) + 1)
    replace |> Map.merge(changes) |> Map.drop(["waiting"]) |> Map.merge(%{"stage" => following, "stage_at" => DateTime.to_iso8601(now)})
  end

  # Each stage says whether the replace goes on (`:next`), waits for something (`:wait`), stops (`:stop`) or is done.
  defp step("stop_new_work", _host, _replace, _now), do: {:next, %{}}

  # Runners that can't be read may be on it: it waits for them (the log has why).
  defp step("wait_for_jobs", host, _replace, _now) do
    case Places.fetch_holders() do
      {:ok, held} -> wait_for_jobs(held |> Map.get(host.id, MapSet.new()) |> MapSet.size())
      {:error, _reason} -> {:wait, "Symphony could not read its GitHub runners"}
    end
  end

  defp step("save", host, replace, _now) do
    case unsaved(host) do
      [] -> {:next, %{}}
      tickets -> save_each(tickets, host, replace)
    end
  end

  defp step("delete", host, replace, now) do
    case refusal(host) do
      nil -> recreate(host, replace, now)
      why -> {:stop, why, "site"}
    end
  end

  defp step("copy", host, replace, _now) do
    cond do
      made_since?(host, replace["recreate_at"]) -> {:next, %{}}
      recreating?(host, replace["recreate_id"]) -> {:wait, nil}
      true -> {:stop, "its recreate ended before the machine made the new VM", "recreate"}
    end
  end

  defp step("identity", host, _replace, _now) do
    if Map.get(host, :recovery) == nil and reported_since?(host, host.vm_made["at"]), do: {:next, %{}}, else: {:wait, nil}
  end

  defp step("proof", host, _replace, _now) do
    case get_in(host, [:last_report, "vm_check", "state"]) do
      "failed" -> {:wait, "check failed"}
      "running" -> {:wait, nil}
      _passed_or_none -> :done
    end
  end

  defp wait_for_jobs(0), do: {:next, %{}}
  defp wait_for_jobs(count), do: {:wait, "#{count} #{plural(count, "run")} or #{plural(count, "job")} left"}

  # The tickets whose sandbox is on the VM and has no save newer than its last change: its last run, or the last
  # run sent to save it.
  defp unsaved(host) do
    on_host = sandboxes(host)

    for %{repo_key: repo_key, issue_id: issue_id} = record <- List.wrap(RunStore.list_all_ticket_states()),
        Places.ticket_sandbox(repo_key, issue_id) in on_host,
        not saved_since_last_change?(repo_key, issue_id),
        do: %{repo_key: repo_key, issue_id: issue_id, identifier: Map.get(record, :issue_identifier) || issue_id}
  end

  defp saved_since_last_change?(repo_key, issue_id) do
    last_run = issue_id |> TicketEvents.query(types: ["run.dispatched", "work.save_asked"], limit: :all) |> List.wrap() |> List.last()

    case {SavedWork.latest(repo_key, issue_id), last_run} do
      {%{"run_id" => run_id}, %{payload: %{run_id: run_id}}} -> true
      _older_or_none -> false
    end
  end

  # Each ticket's work is saved by a run sent for it since the stage began (`Dispatcher.save_work/3`), whatever its
  # last run was. A save run takes a place like any run, so as many go at once as the VM has places free, and the rest
  # are asked as those end: each report of the VM advances the stage. A save that failed stops the replace with the
  # ticket and why; a run the VM declined for want of a place failed nothing, and is asked again.
  defp save_each(tickets, host, %{"stage_at" => since}) do
    case Enum.find_value(tickets, &stopping_save(&1, host, since)) do
      nil -> {:wait, saving(length(tickets))}
      stop -> stop
    end
  end

  defp saving(1), do: "saving 1 ticket's work"
  defp saving(count), do: "saving #{count} tickets' work"

  defp stopping_save(ticket, host, since) do
    if why = failed_save(ticket, host, since), do: {:stop, why, %{"ticket" => [ticket.repo_key, ticket.issue_id]}}
  end

  defp failed_save(ticket, host, since) do
    case save_asked_since(ticket.issue_id, host.id, since) do
      nil -> ask_save(ticket, host)
      run_id -> save_failure(ticket, run_id) || unless(going?(run_id), do: ask_save(ticket, host))
    end
  end

  # A save run Symphony keeps the spec of has not ended. While the specs can't be read it may not have.
  defp going?(run_id), do: RunStore.get_run_spec(run_id) != nil

  defp save_asked_since(issue_id, host_id, since) do
    asked = issue_id |> TicketEvents.query(types: ["work.save_asked"], limit: :all) |> List.wrap()
    on_host = for %{payload: %{host_id: ^host_id}} = event <- asked, do: event
    since_stage = for %{payload: payload, at: at} <- on_host, later?(DateTime.to_iso8601(at), since), do: payload.run_id
    List.last(since_stage)
  end

  # Held (the host can't start it yet) waits for the next advance; refused stops the replace.
  defp ask_save(ticket, host) do
    run_id = "#{ticket.issue_id}-save-#{System.system_time(:microsecond)}"

    case HostRun.dispatcher().save_work(ticket, host.id, run_id: run_id) do
      {:ok, ^run_id} -> nil
      {:held, _reason} -> nil
      {:error, reason} -> refused(host, "#{ticket.identifier}'s work could not be saved: ", reason)
    end
  end

  defp save_failure(ticket, run_id) do
    case TicketEvents.query(ticket.issue_id, types: ["work.save_failed"], run_id: run_id, limit: :all) do
      [%{payload: %{error: error}} | _] -> "#{ticket.identifier}'s work could not be saved: #{error}"
      _none -> nil
    end
  end

  # The recreate is asked once: after Symphony's restart, one asked since the stage began is found on the host, or the
  # VM it made.
  defp recreate(host, %{"stage_at" => since} = replace, now) do
    case Map.get(host, :recovery) do
      %{"step" => "recreate", "id" => step_id, "at" => at} ->
        if later?(at, since), do: {:next, %{"recreate_id" => step_id, "recreate_at" => at}}, else: ask_recreate(host, replace, now)

      _none ->
        if made_since?(host, since), do: {:next, %{"recreate_at" => since}}, else: ask_recreate(host, replace, now)
    end
  end

  defp ask_recreate(host, replace, now) do
    case HostVm.recover(host.id, :recreate, "symphony", now, [], nil, replace_id: replace["id"]) do
      {:ok, %{recovery: %{"id" => step_id, "at" => at}}} -> {:next, %{"recreate_id" => step_id, "recreate_at" => at}}
      {:error, reason} -> {:stop, refused(host, "its recreate was refused: ", reason), "recreate"}
    end
  end

  # A person reads the refusal in words; the term behind it is logged, with the host.
  defp refused(host, what, reason) do
    Logger.warning("Host VM replace stopped host_id=#{host.id} outcome=failed reason=#{inspect(what <> inspect(reason))}")
    what <> Infrastructure.refusal_message(reason)
  end

  # The replace's recreate is the VM's step still, or the machine makes the new VM for it.
  defp recreating?(host, step_id) do
    match?(%{"step" => "recreate", "id" => ^step_id}, Map.get(host, :recovery)) or match?(%{"step_id" => ^step_id}, Map.get(host, :vm_making))
  end

  defp made_since?(host, since), do: match?(%{"at" => at} when is_binary(at), Map.get(host, :vm_made)) and later?(host.vm_made["at"], since)

  defp reported_since?(host, since), do: is_binary(Map.get(host, :last_reported_at)) and later?(host.last_reported_at, since)

  defp later?(at, since) do
    {:ok, at, _offset} = DateTime.from_iso8601(at)
    {:ok, since, _offset} = DateTime.from_iso8601(since)
    DateTime.compare(at, since) != :lt
  end

  defp wait(host, replace, waiting, now) do
    if replace["waiting"] == waiting, do: {:ok, host}, else: store(host, Map.put(replace, "waiting", waiting), now, [])
  end

  defp finish(host, replace, now), do: store(host, nil, now, [event("infrastructure.host_vm_replaced", payload(host, replace), now)])

  defp move_to(host, replace, now, kind) do
    events =
      case kind do
        {:started, asked} -> [event("infrastructure.host_vm_replace", payload(host, replace), now) | asked]
        :stopped -> [event("infrastructure.host_vm_replace_stopped", Map.put(payload(host, replace), :why, replace["stopped"]), now)]
        :moved -> []
      end

    store(host, Map.put_new(replace, "stage_at", DateTime.to_iso8601(now)), now, events)
  end

  defp store(host, replace, now, events) do
    with {:ok, host, _events} <- Store.write(fn -> update(host, replace, now, events) end), do: {:ok, host}
  end

  defp update(host, replace, now, events) do
    with {:ok, host} <- Store.update(Host, host.id, %{vm_replace: replace}, now), do: {:ok, host, events}
  end

  defp payload(host, replace), do: %{host_id: host.id, machine_id: host.machine_id, by: replace["by"]}

  defp event(type, payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, type, payload, at: now)
    event
  end
end
