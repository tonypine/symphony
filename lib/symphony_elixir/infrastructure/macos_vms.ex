defmodule SymphonyElixir.Infrastructure.MacosVms do
  @moduledoc """
  The VMs a Mac makes on demand and the saved copy it makes them from, as its machine's agent reports them: `macos_vms`, an
  entry for each ticket's VM (`kind` `ticket`, its `key` the ticket's sandbox name) and each repository's job VM (`job`, its
  `key` the repository), and `macos_image`. Both are kept in the machine's `last_report`; an agent from before them reports
  neither. The host VMs of a Mac are not among them: they are rows of their own (`SymphonyElixir.Infrastructure.HostVm`).

  A person deletes one with `delete/6`. It goes the way it goes by itself, only now: a ticket's as its sandbox does
  (`SymphonyElixir.RemoteRuns.SandboxRemoval.remove_from_host/2`), a job VM by `job_vm.delete` to the Mac's agent. Until
  the Mac's report has no VM of that name made at that time any more, the machine's row keeps who asked and when
  (`macos_vm_deletes`), so a job VM's command is sent again when the Mac's stream connects (`resend_deletes/1`), and never
  meets the VM a later job made. The next job or run makes a new one.
  """

  alias SymphonyElixir.GitHubRunners.Runners
  alias SymphonyElixir.Infrastructure.{CommandStream, DeployPlan, Entity, Host, Store}
  alias SymphonyElixir.RemoteRuns.{HostRun, Placement, Places, SandboxRemoval}
  alias SymphonyElixir.{RunStore, TicketEvents}

  @kinds ~w(ticket job)
  @states ~w(making starting on off deleting)
  @copy_states ~w(ready making failed missing)
  # The most of a failure's words that is kept.
  @failure_max 1_000

  @typedoc "What deleting one asks a person, or why it can't be deleted now (`refused`)."
  @type deletion :: %{title: String.t(), message: String.t(), digest: String.t(), refused: String.t() | nil}

  @typedoc "A VM as a person reads it."
  @type view :: %{
          name: String.t(),
          kind: String.t(),
          key: String.t(),
          state: String.t(),
          since: String.t() | nil,
          made_at: String.t() | nil,
          cpu: pos_integer() | nil,
          memory_mb: pos_integer() | nil,
          disk_gb: pos_integer() | nil,
          failed: String.t() | nil,
          repository: String.t() | nil,
          ticket: %{issue_id: String.t(), identifier: String.t() | nil, title: String.t() | nil} | nil,
          deleting: %{String.t() => String.t()} | nil,
          delete: deletion()
        }

  @doc "The VMs a report's `macos_vms` names, ticket VMs first, each kind by name; nil from an agent that lists none. An entry that does not read is left out."
  @spec read_report(term()) :: [%{String.t() => term()}] | nil
  def read_report(listed) when is_list(listed) do
    vms = for said <- listed, reads?(said), do: read_vm(said)
    Enum.sort_by(vms, &{&1["kind"] != "ticket", &1["name"]})
  end

  def read_report(_none), do: nil

  defp reads?(%{"name" => name, "kind" => kind, "key" => key, "state" => state}),
    do: text?(name) and text?(key) and kind in @kinds and state in @states

  defp reads?(_said), do: false

  defp read_vm(said) do
    texts = for field <- ~w(name kind key state failed since made_at), text?(said[field]), into: %{}, do: {field, String.slice(said[field], 0, @failure_max)}
    for field <- ~w(cpu memory_mb disk_gb), positive?(said[field]), into: texts, do: {field, said[field]}
  end

  @doc "The saved copy a report's `macos_image` tells of; nil for none, or one that does not read."
  @spec read_image(term()) :: %{String.t() => term()} | nil
  def read_image(%{"reference" => reference, "copy" => %{"state" => state} = copy} = said) when state in @copy_states do
    if text?(reference) do
      %{
        "reference" => reference,
        "macos_version" => text(said["macos_version"]),
        "xcode_version" => text(said["xcode_version"]),
        "disk_gb" => if(positive?(said["disk_gb"]), do: said["disk_gb"]),
        "copy" => %{"state" => state, "failed" => text(copy["failed"])}
      }
    end
  end

  def read_image(_none), do: nil

  defp text(value), do: if(text?(value), do: String.slice(value, 0, @failure_max))
  defp text?(value), do: is_binary(value) and value != ""
  defp positive?(value), do: is_integer(value) and value > 0

  @doc "The saved copy of the Mac `machine`, as it last reported it; nil for none."
  @spec image(Entity.record()) :: %{String.t() => term()} | nil
  def image(machine), do: last_report(machine)["macos_image"]

  @doc "The VMs of the Mac `machine` as a person reads them; nil for a machine whose agent lists none."
  @spec views(Entity.record()) :: [view()] | nil
  def views(machine) do
    with vms when is_list(vms) <- last_report(machine)["macos_vms"], do: Enum.map(vms, &view(&1, machine))
  end

  defp view(vm, machine) do
    ticket = if vm["kind"] == "ticket", do: SandboxRemoval.find_ticket(vm["key"])
    asked = asked_for(machine, vm)

    %{
      name: vm["name"],
      kind: vm["kind"],
      key: vm["key"],
      state: vm["state"],
      since: vm["since"],
      made_at: vm["made_at"],
      cpu: vm["cpu"],
      memory_mb: vm["memory_mb"],
      disk_gb: vm["disk_gb"],
      failed: failure(vm, asked),
      repository: if(vm["kind"] == "job", do: vm["key"], else: ticket && ticket.repo_key),
      ticket: ticket && Map.take(ticket, [:issue_id, :identifier, :title]),
      deleting: asked && Map.take(asked, ["by", "at"]),
      delete: deletion(vm, ticket, machine)
    }
  end

  # The delete a person asked of this very VM, not of one of its name before it.
  defp asked_for(machine, vm) do
    with %{"made_at" => made_at} = asked <- (Map.get(machine, :macos_vm_deletes) || %{})[vm["name"]], do: if(made_at == vm["made_at"], do: asked)
  end

  # What its agent says of it, or answered when it was asked to delete it.
  defp failure(vm, asked), do: (asked || %{})["failed"] || vm["failed"]

  defp deletion(vm, ticket, machine) do
    whose = if ticket, do: ticket.identifier || ticket.issue_id, else: vm["key"]
    title = if vm["kind"] == "ticket", do: "Delete #{whose}'s VM on #{machine.name}?", else: "Delete #{whose}'s job VM on #{machine.name}?"

    case refusal(vm, ticket, whose, machine) do
      nil ->
        message = if vm["kind"] == "ticket", do: "What #{whose} did in it and never pushed is deleted with it.", else: ""
        %{title: title, message: message, digest: digest([machine.id, vm["name"], vm["made_at"], message]), refused: nil}

      sentence ->
        %{title: title, message: "", digest: "", refused: sentence}
    end
  end

  defp digest(shown), do: :sha256 |> :crypto.hash(:erlang.term_to_binary(shown)) |> Base.encode16(case: :lower)

  defp refusal(vm, ticket, whose, machine) do
    asked = asked_for(machine, vm)

    cond do
      asked != nil and failure(vm, asked) == nil -> "It is being deleted."
      DeployPlan.silent?(machine) -> "#{machine.name} is offline: delete it once it reports."
      vm["kind"] == "job" -> job_refusal(vm["key"], machine.id)
      ticket == nil -> "Symphony has no record of the ticket it was made for, so it leaves it alone."
      true -> run_refusal(vm["key"], ticket, whose, machine.id)
    end
  end

  defp job_refusal(repository, machine_id) do
    case Runners.fetch_unended() do
      {:ok, runners} ->
        its_runners = Enum.filter(runners, &(&1.host_id == machine_id and &1.repository_id == repository))

        cond do
          Enum.any?(its_runners, &(&1.took_job_at != nil)) -> "A GitHub job runs in it: delete it once the job ended."
          its_runners != [] -> "A GitHub runner waits in it for its job: delete it once it ended."
          true -> nil
        end

      {:error, _reason} ->
        "Symphony could not read its GitHub runners, so it can't tell whether a job runs in it."
    end
  end

  defp run_refusal(sandbox, ticket, whose, machine_id) do
    case RunStore.list_run_specs() do
      specs when is_list(specs) -> run_refusal(sandbox, ticket, whose, machine_id, specs)
      {:error, _reason} -> "Symphony could not read its runs, so it can't tell whether one is in it."
    end
  end

  defp run_refusal(sandbox, %{repo_key: repo_key, issue_id: issue_id}, whose, machine_id, specs) do
    on_mac = for %{host_id: ^machine_id, run_id: run_id, ticket: %{issue_id: ^issue_id}} <- specs, do: run_id
    kept = Enum.filter(on_mac, &in_sandbox?(&1, sandbox))

    cond do
      Enum.any?(kept, &(HostRun.waiting_step(repo_key, issue_id, &1) != nil)) -> "#{whose} waits in it for an answer: delete it once it was answered and the run ended."
      kept != [] -> "A run of #{whose} is in it: delete it once the run ended."
      Enum.any?(Places.reserved_on(machine_id), &(Places.issue_of_run(&1) == issue_id)) -> "A run is about to start in it: delete it once the run ended."
      true -> nil
    end
  end

  # A pull request's run has a sandbox of its own.
  defp in_sandbox?(run_id, "run-" <> own_run_id), do: run_id == own_run_id
  defp in_sandbox?(_run_id, _ticket_sandbox), do: true

  @doc """
  Deletes the VM `name` of the Mac `machine_id` as `by` (a person's name) asks, with `events` in the same transaction as
  who asked. Refused (`{:delete_refused, sentence}`): while a run or a job is in it or about to be, while the Mac is offline,
  when Symphony does not know the ticket it is of, and when the Mac's agent is from before it. `{:delete_changed, deletion}`
  unless `confirmed` is the digest of what the person was shown, `:unknown_vm` for a name the Mac did not report.
  """
  @spec delete(String.t(), String.t(), String.t(), DateTime.t(), [TicketEvents.Event.t()], String.t() | nil) :: {:ok, Entity.record()} | {:error, term()}
  def delete(machine_id, name, by, %DateTime{} = now, events, confirmed) when is_binary(machine_id) and is_binary(name) and is_binary(by) do
    # Placement picks under the same lock: a run is either seen here, or finds the VM gone and makes its own.
    asked = %{by: by, confirmed: confirmed}
    Placement.exclusively(fn -> ask(machine_id, name, asked, now, events) end)
  end

  defp ask(machine_id, name, asked, now, events) do
    written = Store.write(fn -> record_asked(Store.get(Host, machine_id), machine_id, name, asked, now, events) end)
    with {:ok, {machine, vm}, _events} <- written, do: carry_out(machine, vm, now)
  end

  defp record_asked(nil, machine_id, _name, _asked, _now, _events), do: {:error, {:unknown_host, machine_id}}

  defp record_asked(machine, _machine_id, name, asked, now, events) do
    with vms when is_list(vms) <- last_report(machine)["macos_vms"] || {:error, {:delete_refused, "The agent on #{machine.name} is being updated: try again in a few minutes."}},
         %{} = vm <- Enum.find(vms, {:error, {:unknown_vm, name}}, &(&1["name"] == name)),
         :ok <- confirm(view(vm, machine).delete, asked.confirmed) do
      noted = %{"by" => asked.by, "at" => DateTime.to_iso8601(now), "made_at" => vm["made_at"]}
      {:ok, machine} = keep_deletes(machine, Map.put(deletes(machine), name, noted), now)
      {:ok, {machine, vm}, [event(%{host_id: machine.id, name: name, asked_by: asked.by}, now) | events]}
    end
  end

  defp confirm(%{refused: nil, digest: confirmed}, confirmed), do: :ok
  defp confirm(%{refused: nil} = deletion, _not_shown), do: {:error, {:delete_changed, deletion}}
  defp confirm(%{refused: sentence}, _confirmed), do: {:error, {:delete_refused, sentence}}

  defp carry_out(machine, %{"kind" => "job"} = vm, _now) do
    send_delete(machine.id, vm)
    {:ok, machine}
  end

  # The ticket's record holds its removal from then on, and each report that lists the sandbox carries it on.
  defp carry_out(machine, %{"kind" => "ticket", "key" => key, "name" => name}, now) do
    case SandboxRemoval.remove_from_host(key, machine) do
      :ok ->
        {:ok, machine}

      {:error, reason} ->
        why = if reason == :no_run_known, do: "it knows no run that went into it", else: inspect(reason)
        record_failure(machine.id, name, "Symphony could not ask the Mac for it: #{why}.", now)
    end
  end

  # One made before its agent kept when has no `made_at`, and is asked for as such.
  defp send_delete(machine_id, %{"name" => name, "key" => repository} = vm),
    do: {:ok, _id} = CommandStream.send(machine_id, %{type: "job_vm.delete", host_id: machine_id, name: name, repository: repository, made_at: vm["made_at"]})

  @doc "The Mac `machine_id`'s agent did not delete job VM `name`, saying `why`: its row says so, and a person may ask again."
  @spec delete_declined(String.t(), String.t(), String.t(), DateTime.t()) :: :ok
  def delete_declined(machine_id, name, why, %DateTime{} = now) when is_binary(machine_id) and is_binary(name) and is_binary(why) do
    {:ok, _machine} = record_failure(machine_id, name, why, now)
    :ok
  end

  defp record_failure(machine_id, name, why, now) do
    written =
      Store.write(fn ->
        machine = Store.get(Host, machine_id)

        case deletes(machine) do
          %{^name => asked} = deletes ->
            {:ok, machine} = keep_deletes(machine, Map.put(deletes, name, Map.put(asked, "failed", why)), now)
            {:ok, machine, [event(%{host_id: machine_id, name: name, error: why}, now)]}

          _gone_meanwhile ->
            {:ok, machine, []}
        end
      end)

    with {:ok, machine, _events} <- written, do: {:ok, machine}
  end

  @doc """
  What `machine`'s row holds of the deletes a person asked once its new `last_report` came: those of the VMs still there.
  A report that says nothing of its VMs leaves them all.
  """
  @spec deletes_after(Entity.record(), map()) :: %{String.t() => map()} | nil
  def deletes_after(machine, %{"macos_vms" => vms}) do
    left = Map.filter(deletes(machine), fn {name, asked} -> Enum.any?(vms, &(&1["name"] == name and &1["made_at"] == asked["made_at"])) end)
    if left != %{}, do: left
  end

  def deletes_after(machine, _says_nothing), do: Map.get(machine, :macos_vm_deletes)

  @doc "Whether what a person reads of `machine`'s VMs and its saved copy differs in its new `last_report`. The disk a VM uses grows all the time and is no change."
  @spec changed?(Entity.record(), map()) :: boolean()
  def changed?(machine, last_report), do: shown(last_report(machine)) != shown(last_report)

  defp shown(report), do: {report["macos_vms"] && Enum.map(report["macos_vms"], &Map.delete(&1, "disk_gb")), report["macos_image"]}

  @doc "Sends again each delete of a job VM the Mac `machine_id` has not carried out, when its stream connects: the commands are in memory, the asks are not."
  @spec resend_deletes(String.t()) :: :ok
  def resend_deletes(machine_id) when is_binary(machine_id) do
    with %{} = machine <- Store.read(fn -> Store.get(Host, machine_id) end) do
      for %{"kind" => "job"} = vm <- last_report(machine)["macos_vms"] || [],
          asked = asked_for(machine, vm),
          not is_map_key(asked, "failed"),
          do: send_delete(machine_id, vm)
    end

    :ok
  end

  defp deletes(machine), do: Map.get(machine, :macos_vm_deletes) || %{}
  defp keep_deletes(machine, deletes, now), do: Store.update(Host, machine.id, %{macos_vm_deletes: deletes}, now)
  defp last_report(machine), do: Map.get(machine, :last_report) || %{}

  @doc "The event that says the VMs of a Mac changed: `payload`'s `host_id`, and the VM and what of it where it is one's delete."
  @spec event(map(), DateTime.t()) :: TicketEvents.Event.t()
  def event(payload, now) do
    {repo_key, issue_id} = TicketEvents.stream(:infrastructure)
    {:ok, event} = TicketEvents.build(repo_key, issue_id, "infrastructure.macos_vms_changed", payload, at: now)
    event
  end
end
