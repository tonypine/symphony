defmodule SymphonyElixir.Infrastructure.HostVmReplace do
  @moduledoc """
  Replaces a host VM with a new one made from its machine's saved copy, losing no ticket's work: Replace… on a VM.

  Its stages, in order, each kept on the host (`vm_replace`: `id`, `stage`, `by`, `at`, `stage_at`, and `waiting` or
  `stopped`, in a person's words) before it acts, so Symphony's restart goes on from where it was (`advance/2` is run at
  each report of the host or its machine, and at Symphony's start):

    1. `stop_new_work`: the VM takes no new run or GitHub job (`draining?/1`);
    2. `wait_for_jobs`: until no run or GitHub job holds a place on it (`SymphonyElixir.RemoteRuns.Places.held/0`);
    3. `save`: until the work of every ticket whose sandbox is on it is saved by the ticket's last run
       (`SymphonyElixir.RemoteRuns.SavedWork`): its next run goes on in another VM of the same system, or in the new one;
    4. `delete`: the VM's recreate (`SymphonyElixir.Infrastructure.HostVm.recover/6`), which deletes it;
    5. `copy`: until the machine made the new VM from its saved copy;
    6. `identity`: until the new VM's agent enrolled and reported;
    7. `proof`: until its checks passed (`SymphonyElixir.Infrastructure.VmCheck`); then the replace ends.

  Refused while a site or its kept data is on the VM: while its recreate would erase anything more than tickets'
  sandboxes (`SymphonyElixir.Infrastructure.HostVm.erasure/1`), or a site's move left its old copy there. The same is
  asked again before `delete`: what came since stops the replace there, with why.
  """

  alias SymphonyElixir.Infrastructure.{Entity, Host, HostVm, Move, Store}
  alias SymphonyElixir.RemoteRuns.{Places, SavedWork}
  alias SymphonyElixir.TicketEvents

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
    case Store.read(fn -> Store.get(Host, host_id) end) do
      %{vm_replace: %{"stage" => stage} = replace} = host when not is_map_key(replace, "stopped") ->
        stage |> step(host, replace, now) |> carry_out(host, replace, now)

      %{} = host ->
        {:ok, host}

      nil ->
        {:error, {:unknown_host, host_id}}
    end
  end

  defp carry_out({:next, changes}, host, replace, now) do
    with {:ok, host} <- move_to(host, next(replace, changes, now), now, :moved), do: advance(host.id, now)
  end

  defp carry_out({:wait, waiting}, host, replace, now), do: wait(host, replace, waiting, now)
  defp carry_out({:stop, why}, host, replace, now), do: move_to(host, Map.put(replace, "stopped", why), now, :stopped)
  defp carry_out(:done, host, replace, now), do: finish(host, replace, now)

  defp next(%{"stage" => stage} = replace, changes, now) do
    following = Enum.at(@stages, Enum.find_index(@stages, &(&1 == stage)) + 1)
    replace |> Map.merge(changes) |> Map.drop(["waiting"]) |> Map.merge(%{"stage" => following, "stage_at" => DateTime.to_iso8601(now)})
  end

  # Each stage says whether the replace goes on (`:next`), waits for something (`:wait`), stops (`:stop`) or is done.
  defp step("stop_new_work", _host, _replace, _now), do: {:next, %{}}

  defp step("wait_for_jobs", host, _replace, _now) do
    case host.id |> held() |> MapSet.size() do
      0 -> {:next, %{}}
      count -> {:wait, "#{count} #{plural(count, "run")} or #{plural(count, "job")} left"}
    end
  end

  defp step("save", host, _replace, _now) do
    case unsaved(host) do
      [] -> {:next, %{}}
      [_one] -> {:wait, "1 ticket's work unsaved"}
      sandboxes -> {:wait, "#{length(sandboxes)} tickets' work unsaved"}
    end
  end

  defp step("delete", host, replace, now) do
    case refusal(host) do
      nil -> recreate(host, replace, now)
      why -> {:stop, why}
    end
  end

  defp step("copy", host, replace, _now), do: if(made_since?(host, replace["recreate_at"]), do: {:next, %{}}, else: {:wait, nil})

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

  defp held(host_id), do: Map.get(Places.held(), host_id, MapSet.new())

  # The ticket sandboxes on the VM whose ticket's last run did not save its work.
  defp unsaved(host) do
    sandboxes = get_in(host, [:last_report, "capacity", "sandboxes"]) || []

    saved =
      for {repo, issue} <- saved_tickets(), saved_by_last_run?(repo, issue), do: Places.ticket_sandbox(repo, issue)

    Enum.reject(sandboxes, &(&1 in saved or String.starts_with?(&1, "run-")))
  end

  defp saved_tickets do
    root = SavedWork.root()

    for repo_key <- ls(root), not String.starts_with?(repo_key, "."), issue_id <- ls(Path.join(root, repo_key)), do: {repo_key, issue_id}
  end

  defp ls(folder) do
    case File.ls(folder) do
      {:ok, names} -> names
      {:error, _none} -> []
    end
  end

  defp saved_by_last_run?(repo_key, issue_id) do
    last_run = issue_id |> TicketEvents.query(types: ["run.dispatched"], limit: :all) |> List.wrap() |> List.last()

    case {SavedWork.latest(repo_key, issue_id), last_run} do
      {%{"run_id" => run_id}, %{payload: %{run_id: run_id}}} -> true
      _older_or_none -> false
    end
  end

  # The recreate is asked once: after Symphony's restart, one asked since the stage began is found on the host, or the
  # VM it made.
  defp recreate(host, %{"stage_at" => since}, now) do
    case Map.get(host, :recovery) do
      %{"step" => "recreate", "id" => step_id, "at" => at} ->
        if later?(at, since), do: {:next, %{"recreate_id" => step_id, "recreate_at" => at}}, else: ask_recreate(host, now)

      _none ->
        if made_since?(host, since), do: {:next, %{"recreate_at" => since}}, else: ask_recreate(host, now)
    end
  end

  defp ask_recreate(host, now) do
    case HostVm.recover(host.id, :recreate, "symphony", now, [], nil) do
      {:ok, %{recovery: %{"id" => step_id, "at" => at}}} -> {:next, %{"recreate_id" => step_id, "recreate_at" => at}}
      {:error, reason} -> {:stop, "its recreate was refused: #{inspect(reason)}"}
    end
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
